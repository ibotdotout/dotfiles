#!/usr/bin/env bash
# ollama.sh — Ollama on the Ryzen 5 8500G / Radeon 740M, in one idempotent script.
#
#   1) Setup / repair : install ollama + ollama-rocm, apply full tuning (9 env vars +
#                       GTT kernel param for 24.5 GiB iGPU VRAM), pull model, restart
#                       and verify the GPU backend
#   2) Benchmark      : timed generation, prints tokens/s
#   3) Status         : service, packages, override, models, active backend,
#                       post-boot GTT verification (pages_limit, dmesg, gttsize)
#
# Safe to run any option any number of times.
# Usage: ollama.sh [-y] [1-3]     (-y skips all confirmation prompts)

set -euo pipefail

OVERRIDE=/etc/systemd/system/ollama.service.d/override.conf
API=http://127.0.0.1:11434
PULL_MODEL=qwen3.5:35b-a3b
# iGPU VRAM boost — extend GTT so the Radeon 740M can use ~24.5 GiB of system RAM
GTT_PARAM_NAME=amd-gpu-memory
GTT_PAGES_LIMIT=6411701   # GTT 24.46 GiB (= 25045M), OS keeps 6 GiB

ASSUME_YES=false
if [[ "${1:-}" == "-y" ]]; then ASSUME_YES=true; shift; fi

# ---- pretty output ----------------------------------------------------------
g=$'\e[32m' r=$'\e[31m' y=$'\e[33m' b=$'\e[36m' n=$'\e[0m'
info() { echo "${b}==>${n} $*"; }
ok()   { echo "  ${g}✔${n} $*"; }
warn() { echo "  ${y}⚠${n} $*"; }
die()  { echo "  ${r}✗${n} $*" >&2; exit 1; }
ask() {
    if $ASSUME_YES; then
        echo "$1 [auto-yes]"
        REPLY=y
    else
        read -rp "$1"
    fi
}

# ---- preflight --------------------------------------------------------------
command -v pacman >/dev/null || die "this script targets Arch-based systems (pacman not found)"

# ---- helpers ------------------------------------------------------------------
pkg_installed() { pacman -Q "$1" &>/dev/null; }

# idempotently ensure Environment="KEY=VAL" exists in the override
add_env() {
    local key="$1" val="$2"
    sudo mkdir -p "$(dirname "$OVERRIDE")"
    [[ -f $OVERRIDE ]] || echo "[Service]" | sudo tee "$OVERRIDE" >/dev/null
    if sudo grep -Fq "$key=$val" "$OVERRIDE" 2>/dev/null; then
        ok "$key=$val already set"
    else
        echo "Environment=\"$key=$val\"" | sudo tee -a "$OVERRIDE" >/dev/null
        ok "added $key=$val"
    fi
}

ensure_service() {
    if systemctl is-active --quiet ollama; then
        ok "ollama service is running"
    else
        info "enabling ollama service…"
        sudo systemctl enable --now ollama
        sleep 2
    fi
}

# ---- 1. setup / repair -----------------------------------------------------------
do_setup() {
    command -v ollama >/dev/null || true
    if pkg_installed ollama; then
        ok "ollama already installed"
    else
        info "installing ollama…"
        sudo pacman -S --needed --noconfirm ollama
    fi
    command -v ollama >/dev/null || die "ollama install failed"

    if pkg_installed ollama-rocm; then
        ok "ollama-rocm already installed"
    else
        info "installing ollama-rocm (pulls ROCm libs, may take a while)…"
        sudo pacman -S --needed --noconfirm ollama-rocm
    fi

    ensure_service

    info "applying tuning…"
    # performance
    add_env OLLAMA_FLASH_ATTENTION 1
    add_env OLLAMA_KV_CACHE_TYPE   q8_0
    add_env OLLAMA_NUM_PARALLEL    1
    add_env OLLAMA_CONTEXT_LENGTH  8192
    # iGPU (Radeon 740M, gfx1103)
    add_env OLLAMA_IGPU_ENABLE 1
    add_env HSA_OVERRIDE_GFX_VERSION 11.0.0
    # residency policy
    add_env OLLAMA_KEEP_ALIVE 1h
    add_env OLLAMA_MAX_LOADED_MODELS 1
    # CPU-mode threads (only affects CPU runs)
    add_env OLLAMA_NUM_THREAD 6

    # iGPU VRAM boost — kernel cmdline (takes effect next boot)
    local NEED_REBOOT=false
    if [[ $(omarchy-boot-cmdline get "$GTT_PARAM_NAME" 2>/dev/null || true) == "ttm.pages_limit=$GTT_PAGES_LIMIT" ]]; then
        ok "kernel param $GTT_PARAM_NAME=ttm.pages_limit=$GTT_PAGES_LIMIT already set"
    else
        info "setting kernel param $GTT_PARAM_NAME=ttm.pages_limit=$GTT_PAGES_LIMIT…"
        sudo omarchy-boot-cmdline set "$GTT_PARAM_NAME" "ttm.pages_limit=$GTT_PAGES_LIMIT"
        sudo omarchy-boot-rebuild
        NEED_REBOOT=true
    fi

    if ollama list 2>/dev/null | grep -q "$PULL_MODEL"; then
        ok "$PULL_MODEL already pulled"
    else
        ask "pull $PULL_MODEL (~22 GB download)? [y/N] "
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            ollama pull "$PULL_MODEL"
        else
            warn "skipped pull — run 'ollama pull $PULL_MODEL' later"
        fi
    fi

    ask "restart ollama now? (unloads any loaded model) [y/N] "
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        sudo systemctl daemon-reload
        sudo systemctl restart ollama
        sleep 4
    else
        warn "skipped restart — run 'sudo systemctl restart ollama' manually"
        ollama list
        return 0
    fi

    info "checking what compute device ollama picked…"
    local LOG DEVICE
    LOG=$(sudo journalctl -u ollama --since "-15 seconds" --no-pager || true)
    DEVICE=$(echo "$LOG" | grep -oP 'library=\K\w+' | head -1 || true)
    case "${DEVICE:-}" in
        rocm|hip)
            ok "ollama is running on the iGPU via ROCm (library=$DEVICE)"
            echo "$LOG" | grep 'inference compute' | head -1
            ;;
        vulkan)
            warn "ollama fell back to Vulkan — still GPU-accelerated, slightly slower"
            ;;
        cpu|"")
            die "still CPU-only. Fallback:  sudo pacman -S ollama-vulkan  &&  sudo systemctl restart ollama"
            ;;
    esac

    ollama list
    echo
    ok "Setup done. Chat with:  ollama run $PULL_MODEL"

    if $NEED_REBOOT; then
        ask "reboot now to activate the enlarged GTT? [y/N] "
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            sudo reboot
        else
            warn "GTT stays small until you reboot — verify afterwards with:  ollama.sh 3"
        fi
    fi
}

# ---- 2. benchmark ------------------------------------------------------------------
do_bench() {
    command -v ollama >/dev/null || die "ollama is not installed"
    local MODEL
    MODEL=$(ollama ps 2>/dev/null | awk 'NR==2{print $1; exit}')
    [[ -n ${MODEL:-} ]] || MODEL=$(ollama list 2>/dev/null | awk 'NR==2{print $1; exit}')
    [[ -n ${MODEL:-} ]] || die "no models installed — pull one first"
    command -v curl >/dev/null || die "curl not found"

    info "benchmarking '$MODEL' (loads it if not resident, first time can be slow)…"
    local RESP
    RESP=$(curl -s --max-time 600 "$API/api/generate" \
        -d "{\"model\":\"$MODEL\",\"prompt\":\"Say hello\",\"stream\":false,\"options\":{\"num_predict\":32}}") || true
    [[ -n ${RESP:-} ]] || die "no response from ollama API — is the service running?"

    python3 - "$RESP" <<'PY' || warn "could not parse benchmark response"
import json, sys
r = json.loads(sys.argv[1])
if r.get("eval_duration"):
    tps = r["eval_count"] / (r["eval_duration"] / 1e9)
    load = r.get("load_duration", 0) / 1e9
    print(f"  ✔ {tps:.1f} tokens/s   (load: {load:.1f}s)")
else:
    print("  ⚠ no eval data in response")
PY
    ollama ps | awk 'NR==1 || NR==2'
}

# ---- 3. status -----------------------------------------------------------------------
do_status() {
    echo "${b}── service ─────────────────────────────${n}"
    systemctl is-active ollama >/dev/null && ok "ollama: active" || warn "ollama: inactive"
    echo "${b}── packages ────────────────────────────${n}"
    pkg_installed ollama       && ok "ollama"       || warn "ollama missing"
    pkg_installed ollama-rocm  && ok "ollama-rocm"  || warn "ollama-rocm missing (CPU-only build)"
    echo "${b}── override ────────────────────────────${n}"
    if [[ -f $OVERRIDE ]]; then grep Environment "$OVERRIDE" | sed 's/^/  /'; else warn "no override at $OVERRIDE"; fi
    echo "${b}── models ──────────────────────────────${n}"
    ollama list 2>/dev/null | sed 's/^/  /' || warn "ollama list failed"
    echo "${b}── loaded ──────────────────────────────${n}"
    ollama ps 2>/dev/null | sed 's/^/  /' || true
    echo "${b}── kernel (GTT / iGPU VRAM) ─────────────${n}"
    local PARAM LIVE GTTLINE GTTSIZE
    PARAM=$(omarchy-boot-cmdline get "$GTT_PARAM_NAME" 2>/dev/null || true)
    if [[ -n $PARAM ]]; then
        ok "boot param: $GTT_PARAM_NAME=\"$PARAM\""
    else
        warn "boot param $GTT_PARAM_NAME not set — iGPU limited to default GTT"
    fi
    LIVE=$(cat /sys/module/ttm/parameters/pages_limit 2>/dev/null || true)
    if [[ $LIVE == "$GTT_PAGES_LIMIT" ]]; then
        ok "pages_limit=$LIVE (24.46 GiB GTT active; was 5887413)"
    else
        warn "pages_limit=${LIVE:-unknown} — expected $GTT_PAGES_LIMIT${PARAM:+; reboot to apply}"
    fi
    GTTLINE=$( (sudo dmesg 2>/dev/null || true) | grep "GTT memory ready" | tail -1 || true)
    if [[ -n $GTTLINE ]]; then
        ok "$GTTLINE"
    else
        warn "no \"GTT memory ready\" in dmesg — expected 25045M (was 22997M)"
    fi
    GTTSIZE=$(sudo cat /sys/module/amdgpu/parameters/gttsize 2>/dev/null || true)
    if [[ $GTTSIZE == -1 ]]; then
        ok "gttsize=$GTTSIZE (auto — correct, not a failure)"
    elif [[ -n $GTTSIZE ]]; then
        warn "gttsize=$GTTSIZE — manually pinned, overrides pages_limit"
    else
        warn "could not read gttsize"
    fi
    echo "${b}── backend ─────────────────────────────${n}"
    sudo journalctl -u ollama -n 200 --no-pager 2>/dev/null | grep 'inference compute' | tail -1 | sed 's/^/  /' || true
}

# ---- menu / entry ----------------------------------------------------------------------
run() {
    case "$1" in
        1) do_setup ;;
        2) do_bench ;;
        3) do_status ;;
    esac
}

if [[ "${1:-}" =~ ^[1-3]$ ]]; then
    run "$1"
else
    while true; do
        echo
        echo "${b}Ollama setup — Ryzen 5 8500G / Radeon 740M${n}"
        echo "  ${g}1${n}) Setup / repair  (install + ROCm + tuning + verify)"
        echo "  ${g}2${n}) Benchmark       (tokens/s)"
        echo "  ${g}3${n}) Status"
        echo "  ${g}q${n}) quit"
        echo
        read -rp "choose [1-3]: " CHOICE
        case "$CHOICE" in
            1|2|3) run "$CHOICE" ;;
            q|Q) exit 0 ;;
            *) warn "invalid choice" ;;
        esac
        $ASSUME_YES && break
        read -rp "run another option? [y/N] " REPLY
        [[ $REPLY =~ ^[Yy]$ ]] || break
    done
fi
