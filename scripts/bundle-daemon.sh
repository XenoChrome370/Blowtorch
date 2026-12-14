#!/usr/bin/env bash
# Build an arm64 daemon app bundle for macOS 14+, plus the arm64 `bt` client.
# Local and distribution builds use ad-hoc signing; package.sh creates the
# GitHub Release artifact.
#
#   ./scripts/bundle-daemon.sh
#
# Output:
#   build/blowtorchd.app          LSUIElement app wrapping the daemon binary
#   build/bin/bt                  the CLI client
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${BLOWTORCH_CONFIG:-release}"
APP="$ROOT/build/blowtorchd.app"
BIN_DIR="$ROOT/build/bin"

BUILD_ARGS=(-c "$CONFIG" --arch arm64)

echo "→ Building Blowtorch arm64 ($CONFIG)"
swift build "${BUILD_ARGS[@]}"
BIN_PATH="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
VERSION="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' "$ROOT/Sources/BlowtorchProtocol/Wire.swift" | head -1)"
VERSION="${VERSION:-0.1.0}"

if [[ ! -x "$BIN_PATH/blowtorchd" || ! -x "$BIN_PATH/bt" ]]; then
  echo "error: expected blowtorchd and bt in $BIN_PATH" >&2
  exit 1
fi
for binary in "$BIN_PATH/blowtorchd" "$BIN_PATH/bt"; do
  ARCHES="$(lipo -archs "$binary")"
  if [[ " $ARCHES " != " arm64 " ]]; then
    echo "error: $binary is not arm64-only: $ARCHES" >&2
    exit 1
  fi
done

echo "→ Wrapping the daemon"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BIN_DIR"
cp "$BIN_PATH/blowtorchd" "$APP/Contents/MacOS/blowtorchd"
cp "$BIN_PATH/bt" "$BIN_DIR/bt"

# SwiftPM puts resources in a sibling bundle; Bundle.module finds it in the
# app's Resources directory once copied here.
for resource_bundle in "$BIN_PATH"/*.bundle; do
  [[ -e "$resource_bundle" ]] || continue
  cp -R "$resource_bundle" "$APP/Contents/Resources/"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>blowtorchd</string>
    <key>CFBundleIdentifier</key>
    <string>app.blowtorch.daemon</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>blowtorchd</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "→ Ad-hoc signing"
codesign --force --sign - "$APP"
codesign --force --sign - "$BIN_DIR/bt"

codesign --verify --deep --strict "$APP"
echo "✓ $APP"
echo "✓ $BIN_DIR/bt"
echo "  try: BLOWTORCH_DAEMON=$APP/Contents/MacOS/blowtorchd $BIN_DIR/bt up"
