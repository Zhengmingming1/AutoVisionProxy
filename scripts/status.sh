#!/bin/zsh
set -euo pipefail

LABEL="com.autovision.proxy"
SCRIPT_DIR="${0:A:h}"
ROOT="${SCRIPT_DIR:h}"

resolve_config_dir() {
  local preferred="$HOME/Library/Application Support/AutoVisionProxy"
  local fallback="$HOME/.autovision-proxy"

  if [[ -e "$preferred" && ! -w "$preferred" ]]; then
    echo "$fallback"
    return 0
  fi
  if [[ -e "$preferred/.env" && ! -w "$preferred/.env" ]]; then
    echo "$fallback"
    return 0
  fi
  echo "$preferred"
}

CONFIG_DIR="$(resolve_config_dir)"
LOG_DIR="$CONFIG_DIR/logs"

echo "launchd:"
launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | sed -n '1,35p' || echo "not loaded"

echo
echo "health:"
curl --noproxy '*' -sS --max-time 2 http://127.0.0.1:8787/health || true
echo

echo
echo "recent logs:"
tail -n 20 "$LOG_DIR/proxy.log" 2>/dev/null || true
tail -n 20 "$LOG_DIR/proxy.err.log" 2>/dev/null || true
