#!/usr/bin/env bash
# Toggle, enable, or disable the Omarchy dock.
# Usage: dock-toggle.sh [enable|on|disable|off|toggle|status]

set -euo pipefail

ENABLE_MODE="hidden"

current_visibility() {
  omarchy dock visibility
}

set_visibility() {
  local mode="$1"
  omarchy dock visibility "$mode"
  echo "Omarchy dock visibility set to: $mode"
}

action="${1:-toggle}"

case "$action" in
  enable|on)
    set_visibility "$ENABLE_MODE"
    ;;
  disable|off)
    set_visibility "off"
    ;;
  status)
    current_visibility
    ;;
  toggle)
    if [[ "$(current_visibility)" == "off" ]]; then
      set_visibility "$ENABLE_MODE"
    else
      set_visibility "off"
    fi
    ;;
  -h|--help)
    echo "Usage: $(basename "$0") [enable|on|disable|off|toggle|status]"
    echo "  enable, on    Set dock visibility to '$ENABLE_MODE'"
    echo "  disable, off  Turn dock off completely"
    echo "  toggle        Switch between '$ENABLE_MODE' and 'off' (default)"
    echo "  status        Print current dock visibility"
    ;;
  *)
    echo "Unknown argument: $action" >&2
    echo "Usage: $(basename "$0") [enable|on|disable|off|toggle|status]" >&2
    exit 1
    ;;
esac
