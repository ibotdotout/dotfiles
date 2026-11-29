#!/usr/bin/env bash
set -euo pipefail

TARGET_FILE="$HOME/.config/hypr/bindings.lua"
BINDING='o.bind("SUPER + ALT + C", "Screenshot", "omarchy-capture-screenshot")'

mkdir -p "$(dirname "$TARGET_FILE")"
touch "$TARGET_FILE"

if grep -qF "SUPER + ALT + C" "$TARGET_FILE"; then
  echo "SUPER + ALT + C is already configured in $TARGET_FILE — skipping."
else
  cp "$TARGET_FILE" "${TARGET_FILE}.bak.$(date +%s)"
  cat << EOF >> "$TARGET_FILE"

-- Left-hand screenshot shortcut (same as PRINT)
$BINDING
EOF
  echo "Added SUPER + ALT + C screenshot binding to $TARGET_FILE."
fi

if command -v hyprctl >/dev/null 2>&1; then
  if [[ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
    HYPRLAND_INSTANCE_SIGNATURE="$(hyprctl instances -j 2>/dev/null | sed -n 's/.*"instance": *"\([^"]*\)".*/\1/p' | head -n 1 || true)"
    export HYPRLAND_INSTANCE_SIGNATURE
  fi

  if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
    hyprctl reload
    ERRORS="$(hyprctl configerrors 2>&1 || true)"
    if [[ -n "$ERRORS" ]]; then
      echo "Hyprland config errors:" >&2
      echo "$ERRORS" >&2
      exit 1
    fi
    echo "Hyprland reloaded with no config errors."
  else
    echo "Hyprland not running — skipped reload."
  fi
else
  echo "hyprctl unavailable — skipped reload."
fi
