#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
BIN_DIR="$HOME/.local/bin"
BREW_CLAUDE="/opt/homebrew/bin/claude"
LOCAL_CLAUDE="/usr/local/bin/claude"
CONFIG_DIR="$HOME/Library/Application Support/AutoVisionProxy"
if [[ -e "$CONFIG_DIR" && ! -w "$CONFIG_DIR" ]]; then
  CONFIG_DIR="$HOME/.autovision-proxy"
fi
if [[ -e "$CONFIG_DIR/.env" && ! -w "$CONFIG_DIR/.env" ]]; then
  CONFIG_DIR="$HOME/.autovision-proxy"
fi
RAW_CLAUDE_FILE="$CONFIG_DIR/raw-claude-path"

export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.volta/bin:$HOME/.bun/bin:$HOME/Library/pnpm:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

is_autovision_wrapper() {
  local candidate="$1"
  [[ -f "$candidate" ]] && /usr/bin/grep -F -q "$ROOT/scripts/claude-autovision.sh" "$candidate" 2>/dev/null
}

emit_candidate() {
  local candidate="$1"
  if [[ -n "$candidate" && -x "$candidate" ]] && ! is_autovision_wrapper "$candidate"; then
    echo "$candidate"
    return 0
  fi
  return 1
}

find_system_claude() {
  if [[ -n "${CLAUDE_BIN:-}" ]] && emit_candidate "$CLAUDE_BIN"; then
    return 0
  fi

  local resolved
  resolved="$(command -v claude 2>/dev/null || true)"
  if emit_candidate "$resolved"; then
    return 0
  fi

  for candidate in \
    "$BREW_CLAUDE" \
    "$LOCAL_CLAUDE" \
    "$HOME/.local/bin/claude" \
    "$HOME/.npm-global/bin/claude" \
    "$HOME/.volta/bin/claude" \
    "$HOME/.bun/bin/claude" \
    "$HOME/Library/pnpm/claude" \
    "/usr/bin/claude"; do
    if emit_candidate "$candidate"; then
      return 0
    fi
  done

  if command -v npm >/dev/null 2>&1; then
    local npm_prefix
    npm_prefix="$(npm prefix -g 2>/dev/null || true)"
    if emit_candidate "$npm_prefix/bin/claude"; then
      return 0
    fi
  fi

  local found
  for root in \
    "$HOME/.nvm/versions/node" \
    "$HOME/.fnm/node-versions" \
    "$HOME/.asdf/installs/nodejs" \
    "$HOME/.local/share/mise/installs/node"; do
    if [[ -d "$root" ]]; then
      found="$(/usr/bin/find "$root" -path '*/bin/claude' \( -type f -o -type l \) -perm +111 2>/dev/null | /usr/bin/sort -r | /usr/bin/head -n 1 || true)"
      if emit_candidate "$found"; then
        return 0
      fi
    fi
  done

  if [[ -f "$RAW_CLAUDE_FILE" ]]; then
    emit_candidate "$(/bin/cat "$RAW_CLAUDE_FILE")" && return 0
  fi

  return 1
}

resolve_link_target() {
  local target="$1"
  local link_value="$2"
  if [[ "$link_value" = /* ]]; then
    echo "$link_value"
  else
    cd "$(dirname "$target")"
    cd "$(dirname "$link_value")"
    echo "$(pwd -P)/$(basename "$link_value")"
  fi
}

install_user_wrappers() {
  local raw_claude="$1"
  mkdir -p "$BIN_DIR"
  cat > "$BIN_DIR/claude-autovision" <<EOF
#!/bin/zsh
set -euo pipefail
exec "$ROOT/scripts/claude-autovision.sh" "\$@"
EOF
  cat > "$BIN_DIR/claude-autovision-raw" <<EOF
#!/bin/zsh
set -euo pipefail
exec "$raw_claude" "\$@"
EOF
  chmod +x "$BIN_DIR/claude-autovision" "$BIN_DIR/claude-autovision-raw"
}

restore_legacy_target() {
  local target="$1"
  local backup="${target}-autovision-original"
  local wrapper="$ROOT/scripts/claude-autovision.sh"
  local link_backup="${backup}.symlink"

  if [[ -L "$backup" ]]; then
    resolve_link_target "$backup" "$(readlink "$backup")" > "$link_backup" 2>/dev/null || true
    rm -f "$backup" 2>/dev/null || true
  fi

  if [[ -f "$target" ]] && /usr/bin/grep -F -q "$wrapper" "$target" 2>/dev/null; then
    rm -f "$target" 2>/dev/null || { echo "Warning: cannot remove $target (permission denied)"; return 0; }
  fi

  if [[ ! -e "$target" && -e "$link_backup" ]]; then
    ln -s "$(cat "$link_backup")" "$target" 2>/dev/null && rm -f "$link_backup"
    echo "Restored original Claude symlink: $target"
  elif [[ ! -e "$target" && -e "$backup" ]]; then
    mv "$backup" "$target" 2>/dev/null && echo "Restored original Claude command: $target"
  fi
}

restore_legacy_wrappers() {
  local wrapper="$ROOT/scripts/claude-autovision.sh"
  if [[ -f "$HOME/.local/bin/claude" ]] && /usr/bin/grep -F -q "$wrapper" "$HOME/.local/bin/claude" 2>/dev/null; then
    rm -f "$HOME/.local/bin/claude"
    echo "Removed legacy ~/.local/bin/claude AutoVision wrapper."
  fi
  if [[ -f "$HOME/.local/bin/claude-raw" ]]; then
    rm -f "$HOME/.local/bin/claude-raw"
    echo "Removed legacy ~/.local/bin/claude-raw wrapper."
  fi
  restore_legacy_target "$BREW_CLAUDE"
  restore_legacy_target "$LOCAL_CLAUDE"
}

restore_legacy_wrappers

RAW_CLAUDE="$(find_system_claude || true)"
if [[ -z "$RAW_CLAUDE" ]]; then
  echo "Claude executable not found. Install Claude Code first, or set CLAUDE_BIN=/full/path/to/claude before starting AutoVision." >&2
  exit 1
fi

mkdir -p "$CONFIG_DIR"
echo "$RAW_CLAUDE" > "$RAW_CLAUDE_FILE"
install_user_wrappers "$RAW_CLAUDE"
echo "Detected Claude: $RAW_CLAUDE"
echo "Installed isolated AutoVision command: $BIN_DIR/claude-autovision"
echo "Original claude command is left untouched."
