#!/usr/bin/env bash
# ==============================================================================
# Wi-Fi, Driver & DNS Optimization Script for Broadcom BCM43602 on Omarchy / Linux
# Targets: MacBookPro14,3 (and 13,*) running brcmfmac on mesh Wi-Fi networks
# ==============================================================================

set -euo pipefail

usage() {
  echo "Usage: sudo $0 [PROFILE] [--allow-5ghz]"
  echo "  PROFILE        NetworkManager Wi-Fi profile to tune (default: bot-mesh)"
  echo "  --allow-5ghz   Do not pin the profile to 2.4 GHz. Only use this after confirming"
  echo "                 5 GHz associations actually succeed on this card (see journalctl)."
}

TARGET_PROFILE="bot-mesh"
ALLOW_5GHZ=0
for arg in "$@"; do
  case "$arg" in
    --allow-5ghz) ALLOW_5GHZ=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "[-] Unknown option: $arg"; usage; exit 1 ;;
    *) TARGET_PROFILE="$arg" ;;
  esac
done

# Ensure script is run with root privileges
if [ "${EUID}" -ne 0 ]; then
  echo "[-] This script requires root privileges to update systemd-resolved and network settings."
  echo "    Please run with sudo: sudo bash $0"
  exit 1
fi

# Dynamically detect active Wi-Fi interface
WIFI_IFACE=$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}' || true)
if [ -z "$WIFI_IFACE" ]; then
  WIFI_IFACE=$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}' || true)
fi
WIFI_IFACE="${WIFI_IFACE:-wlp3s0}"

# Dynamically detect Apple DMI model info
DMI_VENDOR=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo "Apple Inc.")
DMI_PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo "MacBookPro14,3")

echo "========================================================"
echo " Starting Wi-Fi, Driver & DNS Resilience Optimization"
echo " Detected Device: ${DMI_VENDOR} ${DMI_PRODUCT}"
echo " Wireless Interface: ${WIFI_IFACE}"
echo " Target Profile: ${TARGET_PROFILE}"
echo "========================================================"

# ------------------------------------------------------------------------------
# 1. FIX DNS TIMEOUTS & STALLS (Via Clean Systemd Drop-in)
# ------------------------------------------------------------------------------
echo "[+] 1/6 Configuring Fast Cloudflare IPv4 DNS (eliminating unreachable IPv6 & TLS delay)..."

mkdir -p /etc/systemd/resolved.conf.d
cat > /etc/systemd/resolved.conf.d/30-omarchy-dns.conf << 'EOF'
[Resolve]
DNS=1.1.1.1 1.0.0.1
FallbackDNS=8.8.8.8 9.9.9.9
DNSOverTLS=no
MulticastDNS=no
LLMNR=no
EOF
chmod 644 /etc/systemd/resolved.conf.d/30-omarchy-dns.conf

NM_DNS_CONF="/etc/NetworkManager/conf.d/20-omarchy-dns.conf"
if [ -d /etc/NetworkManager/conf.d ]; then
  cat > "$NM_DNS_CONF" << 'EOF'
# Managed by omarchy-dns - Optimized IPv4 DNS
[global-dns]

[global-dns-domain-*]
servers=1.1.1.1,1.0.0.1
EOF
  chmod 644 "$NM_DNS_CONF"
fi

# ------------------------------------------------------------------------------
# 2. SET REGULATORY DOMAIN (Unlocks full 5 GHz channels for Broadcom card)
# ------------------------------------------------------------------------------
echo "[+] 2/6 Setting Wi-Fi regulatory domain to TH (Thailand) to unlock 5 GHz channels..."
iw reg set TH 2>/dev/null || true

cat > /etc/systemd/system/set-wifi-regdom.service << 'EOF'
[Unit]
Description=Set Wireless Regulatory Domain
After=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/bin/iw reg set TH
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/set-wifi-regdom.service

systemctl daemon-reload
systemctl enable set-wifi-regdom.service >/dev/null 2>&1 || true

# ------------------------------------------------------------------------------
# 3. OPTIMIZE NETWORK PROFILE IN NETWORKMANAGER
# ------------------------------------------------------------------------------
echo "[+] 3/6 Optimizing NetworkManager connection profile for '${TARGET_PROFILE}'..."

if nmcli connection show "${TARGET_PROFILE}" >/dev/null 2>&1; then
  # Clear existing IPv6 DNS and disable IPv6 on this connection (since upstream router doesn't route IPv6)
  nmcli connection modify "${TARGET_PROFILE}" ipv6.dns "" ipv6.ignore-auto-dns yes ipv6.method "disabled"

  # Pin fast IPv4 DNS
  nmcli connection modify "${TARGET_PROFILE}" ipv4.dns "1.1.1.1,1.0.0.1"
  nmcli connection modify "${TARGET_PROFILE}" ipv4.ignore-auto-dns yes

  # Ensure Wi-Fi power save remains disabled
  nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless.powersave 2

  # Configure PMF (Protected Management Frames) compatibility for Broadcom BCM43602:
  # Value 1 = disable (prevents ASSOC-REJECT status 16 on Broadcom chips)
  nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless-security.pmf 1

  # Band selection. On this machine every logged 5 GHz association attempt has failed
  # ("Authentication ... timed out" / ASSOC-REJECT status 16), and a failed 5 GHz roam
  # leaves the brcmfmac firmware unable to join ANY network for several minutes.
  # wpa_supplicant's bgscan triggers those roams whenever signal drops below -65 dBm and
  # it sees a stronger 5 GHz node, so pinning to 2.4 GHz ("bg") stops the drop cycle.
  if [ "$ALLOW_5GHZ" -eq 1 ]; then
    nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless.band ""
    echo "    [i] Band: automatic (2.4 + 5 GHz) because --allow-5ghz was given"
  else
    nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless.band "bg"
    echo "    [i] Band: pinned to 2.4 GHz (pass --allow-5ghz once 5 GHz is proven to work)"
  fi

  # Do not pin a BSSID or keep a denylist: nodes move between channels, and a pinned
  # BSSID that goes away leaves the profile unable to connect at all.
  nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless.bssid ""
  nmcli connection modify "${TARGET_PROFILE}" 802-11-wireless.mac-address-denylist ""
  echo "    [✓] Profile '${TARGET_PROFILE}' optimized."
else
  echo "[!] Notice: Connection profile '${TARGET_PROFILE}' not found. Skipping profile modification."
fi

# ------------------------------------------------------------------------------
# 4. CONFIGURE BROADCOM DRIVER OPTIONS & APPLE NVRAM (Bugzilla 193121 Fix)
# ------------------------------------------------------------------------------
echo "[+] 4/6 Setting brcmfmac driver options (roamoff=1 to prevent mesh association drops)..."

cat > /etc/modprobe.d/brcmfmac.conf << 'EOF'
# feature_disable=0x82000: Disables firmware supplicant/authenticator to prevent WPA 4-way handshake failures
# roamoff=1: Disables Broadcom internal firmware roaming engine (which crashes on 802.11k/v/r mesh networks with
# ASSOC-REJECT status 16) and hands roaming decision authority back to Linux user-space (wpa_supplicant / NetworkManager).
options brcmfmac feature_disable=0x82000 roamoff=1
EOF
chmod 644 /etc/modprobe.d/brcmfmac.conf

echo "[+] 5/6 Restoring the original Apple NVRAM country/revision (ccode/regrev)..."
NVRAM_TXT="/usr/lib/firmware/brcm/brcmfmac43602-pcie.txt"
NVRAM_BAK="${NVRAM_TXT}.bak"
DMI_TXT="/usr/lib/firmware/brcm/brcmfmac43602-pcie.${DMI_VENDOR}-${DMI_PRODUCT}.txt"
LEGACY_DMI_TXT="/usr/lib/firmware/brcm/brcmfmac43602-pcie.Apple Inc.-MacBookPro14,3.txt"
NVRAM_CHANGED=0

# Earlier versions of this script rewrote ccode=00 -> ALL and regrev=245 -> 1 to "unlock"
# 5 GHz. "ALL" is a Broadcom test locale, and since that edit not a single 5 GHz
# association has succeeded, so put back the values Apple shipped.
if [ -f "$NVRAM_TXT" ]; then
  if [ -f "$NVRAM_BAK" ]; then
    if ! cmp -s "$NVRAM_BAK" "$NVRAM_TXT"; then
      cp -f "$NVRAM_TXT" "${NVRAM_TXT}.modified"
      cp -f "$NVRAM_BAK" "$NVRAM_TXT"
      NVRAM_CHANGED=1
      echo "    [✓] Restored ${NVRAM_TXT} from .bak (previous version saved as .modified)"
    else
      echo "    [✓] NVRAM already matches the original"
    fi
  elif grep -q '^ccode=ALL' "$NVRAM_TXT"; then
    echo "    [!] ccode=ALL found but no .bak to restore from; leaving the file untouched"
  fi
  # Point the model-specific name at the same file so the kernel picks it unambiguously
  ln -sf "brcmfmac43602-pcie.txt" "$DMI_TXT"
  if [ "$DMI_TXT" != "$LEGACY_DMI_TXT" ]; then
    ln -sf "brcmfmac43602-pcie.txt" "$LEGACY_DMI_TXT"
  fi
fi

# ------------------------------------------------------------------------------
# 5. KERNEL TCP KEEPALIVE SETTINGS (Prevents SSH / Tailscale WireGuard freezes)
# ------------------------------------------------------------------------------
cat > /etc/sysctl.d/99-wifi-resilience.conf << 'EOF'
# Faster detection and recovery from Wi-Fi dropouts / packet loss for SSH and WireGuard
net.ipv4.tcp_keepalive_time = 30
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 3
EOF
chmod 644 /etc/sysctl.d/99-wifi-resilience.conf
sysctl --system >/dev/null 2>&1 || true

# ------------------------------------------------------------------------------
# 6. RESTART SERVICES & REAPPLY CONFIGURATION
# ------------------------------------------------------------------------------
echo "[+] 6/6 Reloading NetworkManager and systemd-resolved..."

systemctl restart systemd-resolved
nmcli general reload conf >/dev/null 2>&1 || systemctl reload NetworkManager || true
nmcli general reload dns-full >/dev/null 2>&1 || true

# Check active Wi-Fi connection
ACTIVE_CONN=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v dev="$WIFI_IFACE" '$2==dev{print $1}' || true)
if [ "$ACTIVE_CONN" = "${TARGET_PROFILE}" ]; then
  echo "[+] Reactivating '${TARGET_PROFILE}' with updated settings..."
  nmcli connection up "${TARGET_PROFILE}" >/dev/null 2>&1 || true
else
  echo "[+] Current active Wi-Fi connection is '${ACTIVE_CONN:-none}'."
  echo "    To connect to '${TARGET_PROFILE}' with the new settings, run: nmcli connection up \"${TARGET_PROFILE}\""
fi

# Optional live module reload prompt (if interactive)
if [ -t 0 ] || [ -c /dev/tty ]; then
  echo ""
  if [ "$NVRAM_CHANGED" -eq 1 ]; then
    echo "[i] NVRAM changed: the driver must be reloaded (or the machine rebooted) to use it."
  fi
  echo -n "[?] Would you like to reload the brcmfmac kernel module live now? [y/N]: "
  read -r RELOAD_MOD < /dev/tty || RELOAD_MOD="N"
  if [[ "$RELOAD_MOD" =~ ^[Yy]$ ]]; then
    echo "[+] Reloading brcmfmac kernel module..."
    modprobe -r brcmfmac_wcc brcmfmac 2>/dev/null || modprobe -r brcmfmac 2>/dev/null || true
    sleep 1
    modprobe brcmfmac 2>/dev/null || true
    sleep 2
    echo "[+] brcmfmac reloaded."
    if [ -n "$ACTIVE_CONN" ]; then
      nmcli connection up "$ACTIVE_CONN" >/dev/null 2>&1 || true
    fi
  fi
fi

echo "========================================================"
echo " Wi-Fi, Driver & DNS Optimization Complete!"
echo " Current Link Status on ${WIFI_IFACE}:"
echo "--------------------------------------------------------"
iw dev "${WIFI_IFACE}" link 2>/dev/null || echo "Interface ${WIFI_IFACE} not connected"
echo "--------------------------------------------------------"
echo " Regulatory Domain: $(iw reg get 2>/dev/null | awk '$1=="country"{print $0; exit}')"
echo " Profile band: $(nmcli -g 802-11-wireless.band connection show "${TARGET_PROFILE}" 2>/dev/null || echo 'N/A') (bg = 2.4 GHz only, empty = auto)"
echo " NVRAM: $(grep -E '^(ccode|regrev)=' "$NVRAM_TXT" 2>/dev/null | tr '\n' ' ')"
if [ -f /sys/module/brcmfmac/parameters/roamoff ]; then
  echo " Loaded brcmfmac roamoff parameter: $(cat /sys/module/brcmfmac/parameters/roamoff 2>/dev/null || echo 'N/A')"
fi
echo "========================================================"
