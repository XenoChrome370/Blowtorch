#!/usr/bin/env bash
# Build the daemon as the accessory app bundle WebKit expects, plus the `bt`
# client next to it. Local builds are ad-hoc signed; package.sh supplies a
# Developer ID identity.
#
#   ./scripts/bundle-daemon.sh                 release build, build/blowtorchd.app
#   BLOWTORCH_UNIVERSAL=1 ./scripts/bundle-daemon.sh
#
# Output:
#   build/blowtorchd.app          LSUIElement app wrapping the daemon binary
#   build/bin/bt                  the CLI client
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${BLOWTORCH_CONFIG:-release}"
APP="$ROOT/build/blowtorchd.app"
BIN_DIR="$ROOT/build/bin"

BUILD_ARGS=(-c "$CONFIG")
UNIVERSAL_NOTE=""
if [[ "${BLOWTORCH_UNIVERSAL:-0}" == "1" ]]; then
  BUILD_ARGS+=(--arch arm64 --arch x86_64)
  UNIVERSAL_NOTE=", universal"
fi

echo "→ Building Blowtorch ($CONFIG$UNIVERSAL_NOTE)"
swift build "${BUILD_ARGS[@]}"
BIN_PATH="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
VERSION="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' "$ROOT/Sources/BlowtorchProtocol/Wire.swift" | head -1)"
VERSION="${VERSION:-0.1.0}"

if [[ ! -x "$BIN_PATH/blowtorchd" || ! -x "$BIN_PATH/bt" ]]; then
  echo "error: expected blowtorchd and bt in $BIN_PATH" >&2
  exit 1
fi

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

IDENTITY="${BLOWTORCH_SIGN_IDENTITY:--}"
if [[ "$IDENTITY" == "-" ]]; then
  echo "→ Ad-hoc signing (no BLOWTORCH_SIGN_IDENTITY)"
  codesign --force --sign - "$APP"
  codesign --force --sign - "$BIN_DIR/bt"
else
  echo "→ Signing with $IDENTITY"
  codesign --force --options runtime --timestamp --sign "$IDENTITY" \
    --identifier app.blowtorch.daemon "$APP"
  codesign --force --options runtime --timestamp --sign "$IDENTITY" \
    --identifier app.blowtorch.bt "$BIN_DIR/bt"
fi

codesign --verify --deep --strict "$APP"
echo "✓ $APP"
echo "✓ $BIN_DIR/bt"
echo "  try: BLOWTORCH_DAEMON=$APP/Contents/MacOS/blowtorchd $BIN_DIR/bt up"
