#!/bin/zsh
set -euo pipefail

# AutoVisionProxy PKG Builder
# Builds a universal (Intel + Apple Silicon) installer package.
# Usage: ./build-pkg.sh
# Output: dist/AutoVisionProxy.pkg

SCRIPT_DIR="${0:A:h}"
cd "$SCRIPT_DIR"

VERSION="0.1.0"
IDENTIFIER="com.autovision.proxy"
INSTALL_LOCATION="/Applications/auto-vision-proxy"
DIST_DIR="$SCRIPT_DIR/dist"
STAGING_DIR="$DIST_DIR/staging"
PKG_SCRIPTS_DIR="$DIST_DIR/pkg-scripts"
APP_BUNDLE="$STAGING_DIR/AutoVisionProxy.app"

echo "=== AutoVisionProxy PKG Builder v$VERSION ==="
echo ""

# Clean previous build
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR" "$STAGING_DIR" "$PKG_SCRIPTS_DIR" "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

# ─── Step 1: Compile Swift source as Universal Binary ───────────────────
echo "[1/6] Compiling universal binary (arm64 + x86_64)..."

SWIFT_SRC="$SCRIPT_DIR/macapp/AutoVisionProxy.swift"
BUILD_DIR="$DIST_DIR/build"
mkdir -p "$BUILD_DIR"

# Compile for arm64
swiftc "$SWIFT_SRC" \
  -parse-as-library \
  -target arm64-apple-macosx12.0 \
  -O \
  -module-cache-path "$BUILD_DIR/module-cache-arm64" \
  -o "$BUILD_DIR/AutoVisionProxy-arm64"

# Compile for x86_64
swiftc "$SWIFT_SRC" \
  -parse-as-library \
  -target x86_64-apple-macosx12.0 \
  -O \
  -module-cache-path "$BUILD_DIR/module-cache-x86_64" \
  -o "$BUILD_DIR/AutoVisionProxy-x86_64"

# Create universal binary with lipo
lipo -create \
  "$BUILD_DIR/AutoVisionProxy-arm64" \
  "$BUILD_DIR/AutoVisionProxy-x86_64" \
  -output "$BUILD_DIR/AutoVisionProxy"

echo "  Binary architectures: $(lipo -archs "$BUILD_DIR/AutoVisionProxy")"

# ─── Step 2: Assemble .app bundle ──────────────────────────────────────
echo "[2/6] Assembling app bundle..."

cp "$BUILD_DIR/AutoVisionProxy" "$APP_BUNDLE/Contents/MacOS/AutoVisionProxy"
chmod 755 "$APP_BUNDLE/Contents/MacOS/AutoVisionProxy"

cp "$SCRIPT_DIR/AutoVisionProxy.app/Contents/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$SCRIPT_DIR/AutoVisionProxy.app/Contents/Resources/AutoVisionProxy.icns" "$APP_BUNDLE/Contents/Resources/AutoVisionProxy.icns"

# Ad-hoc codesign (avoids "damaged" warning on first launch)
codesign --force --sign - "$APP_BUNDLE" 2>/dev/null || true

# ─── Step 3: Bundle Node.js ────────────────────────────────────────────
echo "[3/7] Bundling Node.js runtime..."

NODE_VERSION="22.16.0"
NODE_DIR="$BUILD_DIR/node-bundle"
mkdir -p "$NODE_DIR"

# Download Node.js universal binary
NODE_URL="https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-darwin-arm64.tar.gz"
NODE_URL_X64="https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-darwin-x64.tar.gz"

echo "  Downloading Node.js v${NODE_VERSION} (arm64)..."
curl -sL "$NODE_URL" | tar xz -C "$NODE_DIR" 2>/dev/null
mv "$NODE_DIR/node-v${NODE_VERSION}-darwin-arm64" "$NODE_DIR/arm64"

echo "  Downloading Node.js v${NODE_VERSION} (x64)..."
curl -sL "$NODE_URL_X64" | tar xz -C "$NODE_DIR" 2>/dev/null
mv "$NODE_DIR/node-v${NODE_VERSION}-darwin-x64" "$NODE_DIR/x64"

# Create universal binary with lipo
mkdir -p "$STAGING_DIR/bin"
lipo -create \
  "$NODE_DIR/arm64/bin/node" \
  "$NODE_DIR/x64/bin/node" \
  -output "$STAGING_DIR/bin/node"
chmod 755 "$STAGING_DIR/bin/node"
echo "  Bundled Node.js: $(lipo -archs "$STAGING_DIR/bin/node")"

# ─── Step 4: Assemble payload ──────────────────────────────────────────
echo "[4/7] Assembling installation payload..."

cp "$SCRIPT_DIR/server.js" "$STAGING_DIR/"
cp "$SCRIPT_DIR/package.json" "$STAGING_DIR/"
cp "$SCRIPT_DIR/.env.example" "$STAGING_DIR/"

mkdir -p "$STAGING_DIR/scripts"
for script in "$SCRIPT_DIR/scripts/"*.sh; do
  cp "$script" "$STAGING_DIR/scripts/"
  chmod 755 "$STAGING_DIR/scripts/$(basename "$script")"
done

# Copy macapp source and icon for test-vision feature
mkdir -p "$STAGING_DIR/macapp"
if [[ -f "$SCRIPT_DIR/macapp/AutoVisionProxy-1024.png" ]]; then
  cp "$SCRIPT_DIR/macapp/AutoVisionProxy-1024.png" "$STAGING_DIR/macapp/"
fi

# Create placeholder dirs (runtime uses ~/Library/Application Support/AutoVisionProxy/)
mkdir -p "$STAGING_DIR/data" "$STAGING_DIR/logs" "$STAGING_DIR/backups"

echo "  Payload size: $(du -sh "$STAGING_DIR" | cut -f1)"

# ─── Step 4: Create postinstall script ─────────────────────────────────
echo "[5/7] Creating installer scripts..."

cat > "$PKG_SCRIPTS_DIR/postinstall" <<'POSTINSTALL'
#!/bin/bash

INSTALL_DIR="/Applications/auto-vision-proxy"
LOG="/tmp/autovision-postinstall.log"
echo "$(date): postinstall start" > "$LOG"

# Determine the real logged-in user (postinstall runs as root)
REAL_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || echo '')}"
echo "REAL_USER=$REAL_USER" >> "$LOG"

# Fix ownership — pkg installs as root, but user needs write access
if [ -n "$REAL_USER" ] && [ "$REAL_USER" != "root" ]; then
  chown -R "$REAL_USER:staff" "$INSTALL_DIR" >> "$LOG" 2>&1 || true
fi

# Remove quarantine attribute to avoid Gatekeeper blocks
xattr -rd com.apple.quarantine "$INSTALL_DIR" >> "$LOG" 2>&1 || true

# Ensure scripts are executable
chmod -R +x "$INSTALL_DIR/scripts/" >> "$LOG" 2>&1 || true
chmod +x "$INSTALL_DIR/AutoVisionProxy.app/Contents/MacOS/AutoVisionProxy" >> "$LOG" 2>&1 || true

echo "$(date): postinstall done" >> "$LOG"
exit 0
POSTINSTALL
chmod 755 "$PKG_SCRIPTS_DIR/postinstall"

# ─── Step 5: Build component package ──────────────────────────────────
echo "[6/7] Building component package..."

# Generate component plist to disable version checking (allows reinstall/upgrade)
COMPONENT_PLIST="$DIST_DIR/component.plist"
pkgbuild --analyze --root "$STAGING_DIR" "$COMPONENT_PLIST"
# Disable version checking, strict identifier, and relocation — force overwrite
/usr/libexec/PlistBuddy -c "Set :0:BundleIsVersionChecked false" "$COMPONENT_PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :0:BundleOverwriteAction upgrade" "$COMPONENT_PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$COMPONENT_PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :0:BundleHasStrictIdentifier false" "$COMPONENT_PLIST" 2>/dev/null || true

pkgbuild \
  --root "$STAGING_DIR" \
  --identifier "$IDENTIFIER" \
  --version "$VERSION" \
  --install-location "$INSTALL_LOCATION" \
  --scripts "$PKG_SCRIPTS_DIR" \
  --component-plist "$COMPONENT_PLIST" \
  "$DIST_DIR/AutoVisionProxy-component.pkg"

# ─── Step 6: Build distribution package ───────────────────────────────
echo "[7/7] Building distribution package..."

cat > "$DIST_DIR/Distribution.xml" <<DISTXML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>AutoVisionProxy</title>
    <welcome mime-type="text/plain"><![CDATA[AutoVision Proxy v$VERSION

为 Claude Code 自动补充视觉能力的本地代理工具。
支持 Intel 和 Apple Silicon Mac。

安装位置: /Applications/auto-vision-proxy/
]]></welcome>
    <os-version min="12.0"/>
    <options customize="never" require-scripts="false"/>
    <choices-outline>
        <line choice="default"/>
    </choices-outline>
    <choice id="default" title="AutoVisionProxy">
        <pkg-ref id="$IDENTIFIER"/>
    </choice>
    <pkg-ref id="$IDENTIFIER" version="$VERSION">AutoVisionProxy-component.pkg</pkg-ref>
</installer-gui-script>
DISTXML

productbuild \
  --distribution "$DIST_DIR/Distribution.xml" \
  --package-path "$DIST_DIR" \
  "$DIST_DIR/AutoVisionProxy.pkg"

# ─── Done ─────────────────────────────────────────────────────────────
rm -f "$DIST_DIR/AutoVisionProxy-component.pkg"
rm -f "$DIST_DIR/Distribution.xml"
rm -f "$DIST_DIR/component.plist"
rm -rf "$DIST_DIR/staging" "$DIST_DIR/pkg-scripts" "$DIST_DIR/build"

PKG_SIZE="$(du -sh "$DIST_DIR/AutoVisionProxy.pkg" | cut -f1)"
echo ""
echo "=== Build complete ==="
echo "  Output: $DIST_DIR/AutoVisionProxy.pkg ($PKG_SIZE)"
echo "  Install target: $INSTALL_LOCATION"
echo "  Architectures: arm64, x86_64"
echo ""
echo "To install: open $DIST_DIR/AutoVisionProxy.pkg"
echo "Or: sudo installer -pkg $DIST_DIR/AutoVisionProxy.pkg -target /"
