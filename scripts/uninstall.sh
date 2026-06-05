#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT="${SCRIPT_DIR:h}"

echo "=== AutoVisionProxy Uninstaller ==="
echo ""

# Step 1: Restore CLI and stop service
echo "[1/4] Restoring original CLI and stopping service..."
"$SCRIPT_DIR/restore-and-stop.sh" 2>&1 || true

# Step 2: Uninstall LaunchAgent
echo "[2/4] Removing LaunchAgent..."
"$SCRIPT_DIR/uninstall-service.sh" 2>&1 || true

# Step 3: Remove CLI wrappers
echo "[3/4] Removing CLI wrappers..."
"$SCRIPT_DIR/uninstall-cli.sh" 2>&1 || true

# Step 4: Clean up files
echo "[4/4] Cleaning up installation files..."

PKG_INSTALL_DIR="/Applications/auto-vision-proxy"
CONFIG_DIR="$HOME/Library/Application Support/AutoVisionProxy"
FALLBACK_CONFIG="$HOME/.autovision-proxy"

echo ""
echo "The following directories can be manually removed:"
echo ""
if [[ -d "$PKG_INSTALL_DIR" ]]; then
  echo "  Installation:  $PKG_INSTALL_DIR"
fi
if [[ -d "$CONFIG_DIR" ]]; then
  echo "  Config/data:   $CONFIG_DIR"
fi
if [[ -d "$FALLBACK_CONFIG" ]]; then
  echo "  Config/data:   $FALLBACK_CONFIG"
fi
if [[ -d "$ROOT" && "$ROOT" != "$PKG_INSTALL_DIR" ]]; then
  echo "  Dev install:   $ROOT"
fi

echo ""
echo "To remove them now, run:"
echo "  rm -rf \"$PKG_INSTALL_DIR\" \"$CONFIG_DIR\" \"$FALLBACK_CONFIG\""
echo ""
echo "To forget the pkg receipt:"
echo "  sudo pkgutil --forget com.autovision.proxy"
echo ""
echo "Uninstall complete. Open a new terminal for changes to take effect."
