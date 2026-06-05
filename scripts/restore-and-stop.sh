#!/bin/zsh
set -euo pipefail

LABEL="com.autovision.proxy"
PLIST_DST="$HOME/Library/LaunchAgents/$LABEL.plist"
ROOT="${0:A:h:h}"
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
BACKUP_DIR="$CONFIG_DIR/backups"
RUNTIME_CLAUDE_CONFIG_DIR="$CONFIG_DIR/runtime/claude-config"
SETTINGS_FILE="$HOME/.claude/settings.json"
ACTIVE_SETTINGS_BACKUP="$BACKUP_DIR/claude-settings-active-before-autovision.json"
CC_SWITCH_DB="$HOME/.cc-switch/cc-switch.db"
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

restore_cli_wrappers() {
  rm -f "$HOME/.local/bin/claude-autovision" "$HOME/.local/bin/claude-autovision-raw"
  local wrapper="$ROOT/scripts/claude-autovision.sh"

  if [[ -f "$HOME/.local/bin/claude" ]] && /usr/bin/grep -F -q "$wrapper" "$HOME/.local/bin/claude" 2>/dev/null; then
    rm -f "$HOME/.local/bin/claude"
    echo "Removed legacy AutoVision Claude wrapper: $HOME/.local/bin/claude"
  fi
  if [[ -f "$HOME/.local/bin/claude-raw" ]]; then
    rm -f "$HOME/.local/bin/claude-raw"
    echo "Removed legacy AutoVision raw wrapper: $HOME/.local/bin/claude-raw"
  fi

  for target in "/opt/homebrew/bin/claude" "/usr/local/bin/claude"; do
    local backup="${target}-autovision-original"
    local link_backup="${backup}.symlink"
    local target_dir="$(dirname "$target")"

    # Skip if we don't have write permission to the target directory
    if [[ ! -w "$target_dir" ]]; then
      echo "Skip $target: no write permission to $target_dir (may need sudo)"
      continue
    fi

    if [[ -L "$backup" ]]; then
      local link_value
      link_value="$(readlink "$backup")"
      if [[ "$link_value" = /* ]]; then
        echo "$link_value" > "$link_backup"
      else
        (cd "$(dirname "$backup")" && cd "$(dirname "$link_value")" && echo "$(pwd -P)/$(basename "$link_value")") > "$link_backup" 2>/dev/null || true
      fi
      rm -f "$backup" 2>/dev/null || true
    fi

    if [[ -e "$backup" ]]; then
      if [[ -f "$target" ]] && /usr/bin/grep -F -q "$wrapper" "$target" 2>/dev/null; then
        rm -f "$target" 2>/dev/null || true
      fi
      if [[ ! -e "$target" ]]; then
        mv "$backup" "$target" 2>/dev/null || echo "Warning: cannot restore $target"
        echo "Restored original Claude command: $target"
      else
        echo "Skip restoring $target: target exists and is not AutoVision wrapper."
      fi
    elif [[ -e "$link_backup" ]]; then
      if [[ -f "$target" ]] && /usr/bin/grep -F -q "$wrapper" "$target" 2>/dev/null; then
        rm -f "$target" 2>/dev/null || true
      fi
      if [[ ! -e "$target" ]]; then
        ln -s "$(cat "$link_backup")" "$target" 2>/dev/null || echo "Warning: cannot create symlink $target"
        rm -f "$link_backup"
        echo "Restored original Claude symlink: $target"
      else
        echo "Skip restoring $target symlink: target exists and is not AutoVision wrapper."
      fi
    elif [[ -f "$target" ]] && /usr/bin/grep -F -q "$wrapper" "$target" 2>/dev/null; then
      rm -f "$target"
      echo "Removed AutoVision Claude wrapper: $target"
    fi
  done
}

restore_cli_wrappers
rm -rf "$RUNTIME_CLAUDE_CONFIG_DIR"

restore_cc_switch_provider_configs() {
  local backup="$BACKUP_DIR/cc-switch-before-autovision.db"
  if [[ ! -f "$backup" && -f "$ROOT/backups/cc-switch-before-autovision.db" ]]; then
    backup="$ROOT/backups/cc-switch-before-autovision.db"
  fi
  if [[ ! -f "$CC_SWITCH_DB" || ! -f "$backup" ]]; then
    return 0
  fi

  /usr/bin/sqlite3 "$CC_SWITCH_DB" "
    attach database '$backup' as backup;
    update providers
       set settings_config = (
             select b.settings_config
               from backup.providers b
              where b.id = providers.id
       )
     where app_type = 'claude'
       and (
         json_extract(settings_config, '$.env.ANTHROPIC_BASE_URL') like '%127.0.0.1:8787%'
         or json_extract(settings_config, '$.env.ANTHROPIC_AUTH_TOKEN') = 'local-any-token'
       )
       and exists (
         select 1
           from backup.providers b
          where b.id = providers.id
            and json_extract(b.settings_config, '$.env.ANTHROPIC_BASE_URL') not like '%127.0.0.1:8787%'
            and coalesce(json_extract(b.settings_config, '$.env.ANTHROPIC_AUTH_TOKEN'), '') <> 'local-any-token'
       );
    detach database backup;
  " >/dev/null 2>&1 || true
}

restore_cc_switch_provider_configs

restore_claude_from_current_cc_switch() {
  local needs_restore=0
  if [[ -f "$SETTINGS_FILE" ]] && /usr/bin/grep -q "127.0.0.1:8787\\|local-any-token" "$SETTINGS_FILE"; then
    needs_restore=1
  fi

  if [[ "$needs_restore" != "1" ]]; then
    echo "Claude settings are already non-AutoVision; leaving them unchanged."
    rm -f "$ACTIVE_SETTINGS_BACKUP"
    return 0
  fi

  # Try 1: Restore from cc-switch current provider (only ANTHROPIC_* fields)
  if [[ -f "$CC_SWITCH_DB" && -n "$NODE_BIN" && -x "$NODE_BIN" ]]; then
    local provider_json
    provider_json=$(/usr/bin/sqlite3 "$CC_SWITCH_DB" "select settings_config from providers where app_type='claude' and is_current=1 limit 1;" 2>/dev/null || true)
    if [[ -n "$provider_json" ]]; then
      mkdir -p "$HOME/.claude"
      local tmp
      tmp="$(mktemp /tmp/autovision-restore-settings.XXXXXX)"

      set +e
      PROVIDER_JSON="$provider_json" SETTINGS_FILE="$SETTINGS_FILE" "$NODE_BIN" > "$tmp" <<'NODE'
const fs = require("fs");

const settingsPath = process.env.SETTINGS_FILE;
const provider = JSON.parse(process.env.PROVIDER_JSON || "{}");
const providerEnv = provider.env || {};
const baseUrl = String(providerEnv.ANTHROPIC_BASE_URL || "");
const token = String(providerEnv.ANTHROPIC_AUTH_TOKEN || "");
const model = providerEnv.ANTHROPIC_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_SONNET_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_OPUS_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_HAIKU_MODEL ||
  "";

if (!baseUrl || baseUrl.includes("127.0.0.1:8787") || token === "local-any-token") {
  console.error("Current cc-switch provider is not a safe real upstream; leaving Claude settings unchanged.");
  process.exit(20);
}

let settings = {};
try {
  settings = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
} catch {}

// Only copy ANTHROPIC_* fields from provider, not all env fields
// (prevents VISION_*, HTTP_PROXY, and other unrelated config from leaking in)
const safeEnv = {};
for (const [k, v] of Object.entries(providerEnv)) {
  if (k.startsWith("ANTHROPIC_")) {
    safeEnv[k] = v;
  }
}
settings.env = {
  ...(settings.env || {}),
  ...safeEnv,
};
if (model) settings.model = model;
delete settings.env.CLAUDE_CODE_API_BASE_URL;
delete settings.env.BASE_API_URL;
delete settings.env.CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY;
delete settings.env.CLAUDE_CODE_DISABLE_1M_CONTEXT;
delete settings.env.NO_PROXY;
delete settings.env.no_proxy;

fs.writeFileSync(1, JSON.stringify(settings, null, 2) + "\n");
NODE
      local code=$?
      set -e

      if [[ "$code" -eq 0 ]]; then
        cp "$tmp" "$SETTINGS_FILE"
        rm -f "$tmp"
        rm -f "$ACTIVE_SETTINGS_BACKUP"
        echo "Restored Claude settings from current cc-switch provider."
        return 0
      fi
      rm -f "$tmp"
      echo "cc-switch provider restore failed (code=$code), trying backups..."
    fi
  fi

  # Try 2: Restore from active backup (created by runtime patches)
  if [[ -f "$ACTIVE_SETTINGS_BACKUP" ]]; then
    cp "$ACTIVE_SETTINGS_BACKUP" "$SETTINGS_FILE"
    rm -f "$ACTIVE_SETTINGS_BACKUP"
    echo "Restored Claude settings from AutoVision active backup."
    return 0
  fi

  # Try 3: Restore from startup backup (created before first patching)
  local startup_backup="$BACKUP_DIR/claude-settings-before-autovision.json"
  if [[ -f "$startup_backup" ]]; then
    cp "$startup_backup" "$SETTINGS_FILE"
    echo "Restored Claude settings from startup backup ($startup_backup)."
    return 0
  fi

  # Last resort: remove AutoVision proxy settings so Claude Code can at least prompt for login
  echo "Warning: No backup available. Removing AutoVision proxy settings from Claude config."
  if [[ -n "$NODE_BIN" && -x "$NODE_BIN" ]]; then
    SETTINGS_FILE="$SETTINGS_FILE" "$NODE_BIN" <<'CLEANUP'
const fs = require("fs");
const p = process.env.SETTINGS_FILE;
try {
  const s = JSON.parse(fs.readFileSync(p, "utf8"));
  if (s.env) {
    for (const k of [
      "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN",
      "CLAUDE_CODE_API_BASE_URL", "BASE_API_URL",
      "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY",
      "CLAUDE_CODE_DISABLE_1M_CONTEXT",
      "NO_PROXY", "no_proxy",
    ]) {
      delete s.env[k];
    }
    if (Object.keys(s.env).length === 0) delete s.env;
  }
  fs.writeFileSync(p, JSON.stringify(s, null, 2) + "\n");
  console.log("Removed AutoVision proxy settings from Claude settings.");
} catch(e) { console.error("Failed to clean settings:", e.message); }
CLEANUP
  fi
  return 0
}

restore_claude_from_current_cc_switch

launchctl bootout "gui/$(id -u)" "$PLIST_DST" >/dev/null 2>&1 || true
rm -f "$PLIST_DST"

echo "AutoVision service stopped, launch agent removed, CLI wrappers restored."
