#!/bin/zsh
set -euo pipefail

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
ENV_FILE="$CONFIG_DIR/.env"
RAW_CLAUDE_FILE="$CONFIG_DIR/raw-claude-path"
RAW_CLAUDE=""

# Priority: saved path > legacy symlinks > legacy originals > system paths
if [[ -f "$RAW_CLAUDE_FILE" ]]; then
  RAW_CLAUDE="$(cat "$RAW_CLAUDE_FILE")"
fi
if [[ -z "$RAW_CLAUDE" || ! -x "$RAW_CLAUDE" ]]; then
  if [[ -f "/opt/homebrew/bin/claude-autovision-original.symlink" ]]; then
    RAW_CLAUDE="$(cat /opt/homebrew/bin/claude-autovision-original.symlink)"
  elif [[ -f "/usr/local/bin/claude-autovision-original.symlink" ]]; then
    RAW_CLAUDE="$(cat /usr/local/bin/claude-autovision-original.symlink)"
  fi
fi
if [[ -z "$RAW_CLAUDE" || ! -x "$RAW_CLAUDE" ]]; then
  if [[ -x "/opt/homebrew/bin/claude-autovision-original" ]]; then
    RAW_CLAUDE="/opt/homebrew/bin/claude-autovision-original"
  elif [[ -x "/usr/local/bin/claude-autovision-original" ]]; then
    RAW_CLAUDE="/usr/local/bin/claude-autovision-original"
  fi
fi
if [[ -z "$RAW_CLAUDE" || ! -x "$RAW_CLAUDE" ]]; then
  for candidate in "/opt/homebrew/bin/claude" "/usr/local/bin/claude" "/usr/bin/claude"; do
    if [[ -x "$candidate" ]]; then
      RAW_CLAUDE="$candidate"
      break
    fi
  done
fi

if [[ ! -f "$ENV_FILE" ]]; then
  mkdir -p "$CONFIG_DIR"
  if [[ -f "$ROOT/.env" ]]; then
    cp "$ROOT/.env" "$ENV_FILE"
  elif [[ -f "$ROOT/.env.example" ]]; then
    cp "$ROOT/.env.example" "$ENV_FILE"
  else
    echo "Missing $ENV_FILE" >&2
    exit 1
  fi
fi
if [[ ! -x "$RAW_CLAUDE" ]]; then
  echo "Missing raw Claude executable: $RAW_CLAUDE" >&2
  exit 1
fi

get_env() {
  /usr/bin/awk -F= -v key="$1" '$1 == key {print substr($0, length(key) + 2)}' "$ENV_FILE" | tail -n 1
}

UPSTREAM_MODEL="$(get_env UPSTREAM_MODEL)"
if [[ -z "$UPSTREAM_MODEL" ]]; then
  UPSTREAM_MODEL="$(get_env TEST_MODEL)"
fi
if [[ -z "$UPSTREAM_MODEL" ]]; then
  UPSTREAM_MODEL="mimo-v2.5-pro"
fi
CLAUDE_VISIBLE_MODEL="$(get_env CLAUDE_VISIBLE_MODEL)"
if [[ -z "$CLAUDE_VISIBLE_MODEL" ]]; then
  CLAUDE_VISIBLE_MODEL="claude-sonnet-4-6"
fi
export CLAUDE_VISIBLE_MODEL

export ANTHROPIC_BASE_URL="http://127.0.0.1:8787/anthropic"
export CLAUDE_CODE_API_BASE_URL="$ANTHROPIC_BASE_URL"
export BASE_API_URL="$ANTHROPIC_BASE_URL"
export ANTHROPIC_AUTH_TOKEN="local-any-token"
unset ANTHROPIC_API_KEY
export NO_PROXY="127.0.0.1,localhost,::1${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
export ANTHROPIC_MODEL="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_SONNET_MODEL="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_SONNET_MODEL_NAME="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_OPUS_MODEL="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_OPUS_MODEL_NAME="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="$CLAUDE_VISIBLE_MODEL"
export ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME="$CLAUDE_VISIBLE_MODEL"
export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
export CLAUDE_CODE_DISABLE_1M_CONTEXT=1
export CLAUDE_CODE_ATTRIBUTION_HEADER=0

# Temporarily patch settings.json to remove ANTHROPIC_MODEL and related fields
# that cc-switch writes. Claude Code does client-side model validation and rejects
# non-Claude model names before the proxy can intercept.
SETTINGS_FILE="$HOME/.claude/settings.json"
SETTINGS_BACKUP=""
if [[ -f "$SETTINGS_FILE" ]]; then
  SETTINGS_BACKUP="$(mktemp /tmp/autovision-settings.XXXXXX)"
  cp "$SETTINGS_FILE" "$SETTINGS_BACKUP"
  # Use node to surgically remove model-related env keys (no python3 dependency)
  SETTINGS_FILE="$SETTINGS_FILE" "$RAW_CLAUDE" --version >/dev/null 2>&1 || true
  /usr/bin/env node -e "
    const fs = require('fs');
    const p = process.env.SETTINGS_FILE || '';
    if (!p || !fs.existsSync(p)) process.exit(0);
    try {
      const s = JSON.parse(fs.readFileSync(p, 'utf8'));
      const env = s.env || {};
      for (const k of ['ANTHROPIC_MODEL','ANTHROPIC_DEFAULT_SONNET_MODEL','ANTHROPIC_DEFAULT_SONNET_MODEL_NAME','ANTHROPIC_DEFAULT_OPUS_MODEL','ANTHROPIC_DEFAULT_OPUS_MODEL_NAME','ANTHROPIC_DEFAULT_HAIKU_MODEL','ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME']) {
        delete env[k];
      }
      s.env = env;
      fs.writeFileSync(p, JSON.stringify(s, null, 2) + '\n');
    } catch {}
  " 2>/dev/null || true
fi

# Restore settings.json on exit
cleanup() {
  if [[ -n "$SETTINGS_BACKUP" && -f "$SETTINGS_BACKUP" ]]; then
    cp "$SETTINGS_BACKUP" "$SETTINGS_FILE" 2>/dev/null || true
    rm -f "$SETTINGS_BACKUP"
  fi
}
trap cleanup EXIT

# Build settings JSON without python3 dependency (python3 may be a CLT shim on fresh macOS)
_json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}
CLAUDE_AUTOVISION_SETTINGS=$(printf '{"model":"sonnet","env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_AUTH_TOKEN":"%s","ANTHROPIC_MODEL":"%s","ANTHROPIC_DEFAULT_SONNET_MODEL":"%s","ANTHROPIC_DEFAULT_SONNET_MODEL_NAME":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL_NAME":"%s","ANTHROPIC_DEFAULT_HAIKU_MODEL":"%s","ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME":"%s","CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY":"1","CLAUDE_CODE_DISABLE_1M_CONTEXT":"1"}}' \
  "$(_json_escape "$ANTHROPIC_BASE_URL")" \
  "$(_json_escape "$ANTHROPIC_AUTH_TOKEN")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")" \
  "$(_json_escape "$CLAUDE_VISIBLE_MODEL")"
)

HAS_MODEL_ARG=0
HAS_SETTINGS_ARG=0
for arg in "$@"; do
  if [[ "$arg" == "--model" || "$arg" == "-m" || "$arg" == --model=* ]]; then
    HAS_MODEL_ARG=1
  fi
  if [[ "$arg" == "--settings" || "$arg" == --settings=* ]]; then
    HAS_SETTINGS_ARG=1
  fi
done

SETTINGS_ARGS=()
if [[ "$HAS_SETTINGS_ARG" != "1" ]]; then
  SETTINGS_ARGS=(--settings "$CLAUDE_AUTOVISION_SETTINGS")
fi

if [[ "$HAS_MODEL_ARG" == "1" ]]; then
  exec "$RAW_CLAUDE" "$@" "${SETTINGS_ARGS[@]}"
fi

exec "$RAW_CLAUDE" "${SETTINGS_ARGS[@]}" --model "$CLAUDE_VISIBLE_MODEL" "$@"
