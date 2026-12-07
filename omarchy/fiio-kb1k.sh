#!/usr/bin/env bash
set -euo pipefail

# Set up udev rules for the FiiO KB1K macro keypad so Chromium/Chrome
# can access it over WebHID (https://keyboard.jadeaudio.com/device).
#
# Usage:
#   ./fiio-kb1k.sh              # Auto-detect plugged-in KB1K, or fall back to FiiO VID (2972)
#   ./fiio-kb1k.sh 2972:1234    # Pin a specific VID:PID

RULE_FILE="/etc/udev/rules.d/99-fiio-kb1k.rules"
VID=""
PID=""

detect_device() {
  local d dir vid pid mfg prod
  for d in /sys/bus/usb/devices/*/idVendor; do
    [[ -f "$d" ]] || continue
    dir="$(dirname "$d")"
    vid="$(<"$dir/idVendor")"
    pid="$(<"$dir/idProduct")"
    mfg="$(cat "$dir/manufacturer" 2>/dev/null || true)"
    prod="$(cat "$dir/product" 2>/dev/null || true)"

    if [[ "${vid,,}" == "2972" ]] || [[ "${mfg,,} ${prod,,}" =~ (fiio|jade|kb1k) ]]; then
      VID="${vid,,}"
      PID="${pid,,}"
      echo "Detected device: ${VID}:${PID} (${mfg} ${prod})"
      return 0
    fi
  done
  return 1
}

if [[ "${1:-}" =~ ^([0-9a-fA-F]{4}):([0-9a-fA-F]{4})$ ]]; then
  VID="${BASH_REMATCH[1],,}"
  PID="${BASH_REMATCH[2],,}"
elif [[ -n "${1:-}" ]]; then
  echo "Usage: $0 [VID:PID]" >&2
  echo "Example: $0 2972:0001" >&2
  exit 1
elif ! detect_device; then
  VID="2972"
  echo "FiiO KB1K not currently detected over USB."
  echo "Falling back to generic FiiO vendor rule (idVendor==2972)."
  echo "Re-run with the device plugged in (or pass VID:PID) to pin idProduct."
fi

if [[ -n "$PID" ]]; then
  RULE_CONTENT="# FiiO KB1K WebHID access
KERNEL==\"hidraw*\", SUBSYSTEM==\"hidraw\", ATTRS{idVendor}==\"${VID}\", ATTRS{idProduct}==\"${PID}\", MODE=\"0666\", TAG+=\"uaccess\""
else
  RULE_CONTENT="# FiiO KB1K WebHID access (all FiiO HID devices)
KERNEL==\"hidraw*\", SUBSYSTEM==\"hidraw\", ATTRS{idVendor}==\"${VID}\", MODE=\"0666\", TAG+=\"uaccess\""
fi

if [[ -f "$RULE_FILE" ]] && [[ "$(cat "$RULE_FILE")" == "$RULE_CONTENT" ]]; then
  echo "$RULE_FILE is already up to date — skipping write."
else
  printf '%s\n' "$RULE_CONTENT" | sudo tee "$RULE_FILE" >/dev/null
  echo "Wrote $RULE_FILE"
fi

sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=hidraw

echo
echo "Done! Next steps:"
echo "  1. Unplug and replug your FiiO KB1K (if already connected)."
echo "  2. Open Chrome/Chromium and visit: https://keyboard.jadeaudio.com/device"
echo "  3. Click 'Search FiiO device' to remap keys, knob, or RGB."
