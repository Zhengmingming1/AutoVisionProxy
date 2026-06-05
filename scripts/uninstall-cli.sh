#!/bin/zsh
set -euo pipefail
ROOT="${0:A:h:h}"
rm -f "$HOME/.local/bin/claude-autovision" "$HOME/.local/bin/claude-autovision-raw"
# Match both pkg-installed and dev paths
if [[ -f "$HOME/.local/bin/claude" ]] && /usr/bin/grep -F -q "claude-autovision.sh" "$HOME/.local/bin/claude" 2>/dev/null; then
  rm -f "$HOME/.local/bin/claude"
fi
rm -f "$HOME/.local/bin/claude-raw"
echo "Removed AutoVision CLI wrappers. Open a new terminal or run: hash -r"
