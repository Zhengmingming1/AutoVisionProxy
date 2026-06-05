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
ENV_FILE="$CONFIG_DIR/.env"
BACKUP_DIR="$CONFIG_DIR/backups"
LOG_DIR="$CONFIG_DIR/logs"
PLIST_DST="$HOME/Library/LaunchAgents/$LABEL.plist"
NODE_BIN="${NODE_BIN:-}"
# Prefer bundled Node.js
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  NODE_BIN="$ROOT/bin/node"
fi
if [[ ! -x "$NODE_BIN" ]]; then
  NODE_BIN="/Applications/auto-vision-proxy/bin/node"
fi
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  NODE_BIN="/opt/homebrew/bin/node"
fi
if [[ ! -x "$NODE_BIN" ]]; then
  NODE_BIN="/usr/local/bin/node"
fi
if [[ ! -x "$NODE_BIN" ]]; then
  NODE_BIN="$(command -v node 2>/dev/null || true)"
fi
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  for candidate in \
    "$HOME/.volta/bin/node" \
    "$HOME/.bun/bin/node" \
    "$HOME/.local/share/mise/installs/node"/*/bin/node \
    "$HOME/.nvm/versions/node"/*/bin/node \
    "$HOME/.fnm/node-versions"/*/installation/bin/node \
    "$HOME/.asdf/installs/nodejs"/*/bin/node; do
    if [[ -x "$candidate" ]]; then
      NODE_BIN="$candidate"
      break
    fi
  done
fi
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  NODE_BIN="$(zsh -lc 'command -v node' 2>/dev/null || true)"
fi
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  echo "Node.js not found. Please install Node.js: brew install node" >&2
  exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents" "$LOG_DIR" "$BACKUP_DIR" "$CONFIG_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  if [[ -f "$ROOT/.env" ]]; then
    cp "$ROOT/.env" "$ENV_FILE"
  elif [[ -f "$ROOT/.env.example" ]]; then
    cp "$ROOT/.env.example" "$ENV_FILE"
  else
    : > "$ENV_FILE"
  fi
fi

if [[ -f "$HOME/.claude/settings.json" && ! -f "$BACKUP_DIR/claude-settings-before-autovision.json" ]]; then
  cp "$HOME/.claude/settings.json" "$BACKUP_DIR/claude-settings-before-autovision.json"
fi

if [[ -f "$HOME/.cc-switch/cc-switch.db" && ! -f "$BACKUP_DIR/cc-switch-before-autovision.db" ]]; then
  cp "$HOME/.cc-switch/cc-switch.db" "$BACKUP_DIR/cc-switch-before-autovision.db"
fi

if [[ -f "$HOME/.cc-switch/cc-switch.db" && ! -f "$BACKUP_DIR/restore-defaults.json" ]]; then
  CURRENT_PROVIDER=$(/usr/bin/sqlite3 "$HOME/.cc-switch/cc-switch.db" "select id from providers where app_type='claude' and is_current=1 limit 1;" 2>/dev/null || true)
  cat > "$BACKUP_DIR/restore-defaults.json" <<JSON
{
  "ccSwitchCurrentProviderId": "$CURRENT_PROVIDER",
  "claudeSettingsBackup": "$BACKUP_DIR/claude-settings-before-autovision.json"
}
JSON
fi

# XML-escape paths for plist (handles &, <, >, ", ')
xml_escape() {
  printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

X_NODE_BIN="$(xml_escape "$NODE_BIN")"
X_ROOT="$(xml_escape "$ROOT")"
X_LOG_DIR="$(xml_escape "$LOG_DIR")"
X_CONFIG_DIR="$(xml_escape "$CONFIG_DIR")"
X_ENV_FILE="$(xml_escape "$ENV_FILE")"
X_NODE_DIR="$(xml_escape "$(dirname "$NODE_BIN")")"

cat > "$PLIST_DST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$X_NODE_BIN</string>
    <string>$X_ROOT/server.js</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$X_ROOT</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>$X_LOG_DIR/proxy.log</string>
  <key>StandardErrorPath</key>
  <string>$X_LOG_DIR/proxy.err.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$X_NODE_DIR:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>AUTOVISION_CONFIG_DIR</key>
    <string>$X_CONFIG_DIR</string>
    <key>AUTOVISION_ENV_FILE</key>
    <string>$X_ENV_FILE</string>
    <key>AUTOVISION_RUNTIME_DIR</key>
    <string>$X_CONFIG_DIR</string>
  </dict>
</dict>
</plist>
PLIST

launchctl bootout "gui/$(id -u)" "$PLIST_DST" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_DST"
launchctl enable "gui/$(id -u)/$LABEL"
launchctl kickstart -k "gui/$(id -u)/$LABEL"

echo "Installed and started $LABEL"
echo "Health: http://127.0.0.1:8787/health"
