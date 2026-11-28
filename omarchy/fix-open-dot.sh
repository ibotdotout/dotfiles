#!/usr/bin/env bash
set -euo pipefail

TARGET_FILE="$HOME/.bashrc"
MARKER="# Fix open . open browser instead of file explorer"

touch "$TARGET_FILE"

if grep -qE '^[[:space:]]*(function[[:space:]]+)?open[[:space:]]*\(\)' "$TARGET_FILE" || grep -qF "$MARKER" "$TARGET_FILE"; then
  echo "Already configured in $TARGET_FILE — skipping."
else
  cat << 'EOF' >> "$TARGET_FILE"

# Fix open . open browser instead of file explorer
open() {
  if [[ "$1" =~ ^https?:// ]]; then
    xdg-open "$@"
  else
    gio open "${@:-.}"
  fi
}
EOF
  echo "Added open() function to $TARGET_FILE."
fi
