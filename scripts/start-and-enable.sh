#!/bin/zsh
set -euo pipefail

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
CC_SWITCH_DB="$HOME/.cc-switch/cc-switch.db"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
ACTIVE_SETTINGS_BACKUP="$BACKUP_DIR/claude-settings-active-before-autovision.json"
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
# Search common version manager locations (nvm/fnm/volta/mise/asdf)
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
# Last resort: use zsh login shell to find node
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  NODE_BIN="$(zsh -lc 'command -v node' 2>/dev/null || true)"
fi

if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  echo "node executable not found. Please install Node.js: brew install node" >&2
  exit 1
fi

HAS_CC_SWITCH=1
if [[ ! -f "$CC_SWITCH_DB" ]]; then
  echo "[info] cc-switch not found ($CC_SWITCH_DB), skipping provider sync"
  HAS_CC_SWITCH=0
fi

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

mkdir -p "$BACKUP_DIR" "$HOME/.claude" "$CONFIG_DIR"
if [[ ! -f "$ENV_FILE" ]]; then
  if [[ -f "$ROOT/.env" ]]; then
    cp "$ROOT/.env" "$ENV_FILE"
  elif [[ -f "$ROOT/.env.example" ]]; then
    cp "$ROOT/.env.example" "$ENV_FILE"
  else
    : > "$ENV_FILE"
  fi
fi

if [[ "$HAS_CC_SWITCH" == "1" ]]; then
  restore_cc_switch_provider_configs

  provider_json=$(/usr/bin/sqlite3 -json "$CC_SWITCH_DB" "select id,name,settings_config from providers where app_type='claude' and is_current=1 limit 1;" 2>/dev/null || true)
  if [[ -z "$provider_json" ]]; then
    echo "[warn] no current cc-switch Claude provider, skipping provider sync" >&2
  else

PROVIDER_JSON="$provider_json" ENV_FILE="$ENV_FILE" CLAUDE_SETTINGS="$CLAUDE_SETTINGS" "$NODE_BIN" <<'NODE'
const fs = require("fs");

const rows = JSON.parse(process.env.PROVIDER_JSON || "[]");
const provider = rows[0] || {};
const settingsConfig = JSON.parse(provider.settings_config || "{}");
const providerEnv = settingsConfig.env || {};
const baseUrl = String(providerEnv.ANTHROPIC_BASE_URL || "");
const token = String(providerEnv.ANTHROPIC_AUTH_TOKEN || "");

if (!baseUrl || baseUrl.includes("127.0.0.1:8787") || token === "local-any-token") {
  throw new Error("Current cc-switch provider is not a safe real upstream.");
}

const model = providerEnv.ANTHROPIC_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_SONNET_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_OPUS_MODEL ||
  providerEnv.ANTHROPIC_DEFAULT_HAIKU_MODEL ||
  "";

function readEnvFile(path) {
  return fs.existsSync(path) ? fs.readFileSync(path, "utf8").split(/\r?\n/) : [];
}

function upsertEnv(lines, updates) {
  const seen = new Set();
  const next = lines.map((line) => {
    const match = line.match(/^([A-Za-z_][A-Za-z0-9_]*)=/);
    if (!match || !(match[1] in updates)) return line;
    seen.add(match[1]);
    return `${match[1]}=${updates[match[1]] ?? ""}`;
  });
  for (const [key, value] of Object.entries(updates)) {
    if (!seen.has(key)) next.push(`${key}=${value ?? ""}`);
  }
  return next.join("\n").replace(/\n*$/, "\n");
}

const envUpdates = {
  UPSTREAM_PROVIDER_ID: provider.id || "",
  UPSTREAM_PROVIDER_NAME: provider.name || "",
  UPSTREAM_MODEL: model,
  TEST_MODEL: model,
  UPSTREAM_ANTHROPIC_BASE_URL: baseUrl,
  UPSTREAM_ANTHROPIC_AUTH_TOKEN: token,
};

fs.writeFileSync(process.env.ENV_FILE, upsertEnv(readEnvFile(process.env.ENV_FILE), envUpdates));

try {
  const settingsPath = process.env.CLAUDE_SETTINGS;
  const settings = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
  const settingsEnv = settings.env || {};
  const polluted = String(settingsEnv.ANTHROPIC_BASE_URL || "").includes("127.0.0.1:8787") ||
    String(settingsEnv.ANTHROPIC_AUTH_TOKEN || "") === "local-any-token";
  if (polluted) {
    settings.env = { ...settingsEnv, ...providerEnv };
    if (model) settings.model = model;
    delete settings.env.CLAUDE_CODE_API_BASE_URL;
    delete settings.env.BASE_API_URL;
    delete settings.env.CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY;
    delete settings.env.CLAUDE_CODE_DISABLE_1M_CONTEXT;
    delete settings.env.NO_PROXY;
    delete settings.env.no_proxy;
    fs.writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n");
  }
} catch {}

console.log("Synced cc-switch provider: " + (provider.name || "current provider") + ", model=" + (model || "(default)"));
NODE
  fi
fi

# Patch settings.json to point to proxy (so `claude` works directly without wrapper)
CLAUDE_VISIBLE_MODEL="$(awk -F= '$1=="CLAUDE_VISIBLE_MODEL"{print substr($0,length($1)+2)}' "$ENV_FILE" | tail -n 1)"
CLAUDE_VISIBLE_MODEL="${CLAUDE_VISIBLE_MODEL:-claude-sonnet-4-6}"

if [[ -f "$CLAUDE_SETTINGS" ]]; then
  SETTINGS_BACKUP="$BACKUP_DIR/claude-settings-before-autovision.json"
  if [[ ! -f "$SETTINGS_BACKUP" ]]; then
    cp "$CLAUDE_SETTINGS" "$SETTINGS_BACKUP"
  fi

  CLAUDE_SETTINGS="$CLAUDE_SETTINGS" CLAUDE_VISIBLE_MODEL="$CLAUDE_VISIBLE_MODEL" "$NODE_BIN" <<'NODE'
const fs = require("fs");
const p = process.env.CLAUDE_SETTINGS;
const visibleModel = process.env.CLAUDE_VISIBLE_MODEL || "claude-sonnet-4-6";
try {
  const s = JSON.parse(fs.readFileSync(p, "utf8"));
  s.env = s.env || {};
  s.env.ANTHROPIC_BASE_URL = "http://127.0.0.1:8787/anthropic";
  s.env.ANTHROPIC_AUTH_TOKEN = "local-any-token";
  // Remove model fields that Claude Code validates client-side
  for (const k of ["ANTHROPIC_MODEL","ANTHROPIC_DEFAULT_SONNET_MODEL","ANTHROPIC_DEFAULT_SONNET_MODEL_NAME","ANTHROPIC_DEFAULT_OPUS_MODEL","ANTHROPIC_DEFAULT_OPUS_MODEL_NAME","ANTHROPIC_DEFAULT_HAIKU_MODEL","ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"]) {
    delete s.env[k];
  }
  delete s.env.CLAUDE_CODE_API_BASE_URL;
  delete s.env.BASE_API_URL;
  fs.writeFileSync(p, JSON.stringify(s, null, 2) + "\n");
  console.log("Patched settings.json: ANTHROPIC_BASE_URL -> proxy, removed model overrides");
} catch(e) { console.error("Failed to patch settings.json:", e.message); }
NODE
fi

"$SCRIPT_DIR/install-service.sh"
"$SCRIPT_DIR/install-cli.sh"

echo ""
echo "AutoVision service enabled."
echo "  - 'claude' command now routes through proxy (image fallback active)"
echo "  - Original settings backed up to: $BACKUP_DIR/claude-settings-before-autovision.json"
echo "  - Run './scripts/restore-and-stop.sh' to restore original settings"
