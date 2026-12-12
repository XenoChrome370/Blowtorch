#!/usr/bin/env bash
# Build and sign a Developer ID distribution of Blowtorch.
#
# What you provide:
#   - The 10-character Apple Developer Team ID:  BLOWTORCH_TEAM_ID=ABCDE12345
#     (or uncomment DEVELOPMENT_TEAM in project.yml)
#   - A "Developer ID Application" certificate in your login keychain
#
# This produces dist/Blowtorch-<version>.dmg. Notarize it with:
#   ./scripts/notarize.sh dist/Blowtorch-<version>.dmg
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEAM_ID="${BLOWTORCH_TEAM_ID:-}"
BUILD_DIR="$ROOT/build"
DIST_DIR="$ROOT/dist"
ARCHIVE="$BUILD_DIR/Blowtorch.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
EXPORT_PLIST="$BUILD_DIR/ExportOptions.plist"

if [[ ! "$TEAM_ID" =~ ^[A-Za-z0-9]{10}$ ]]; then
  cat >&2 <<'EOF'
error: BLOWTORCH_TEAM_ID is missing or not a 10-character Apple Developer Team ID.

  BLOWTORCH_TEAM_ID=ABCDE12345 ./scripts/package.sh

You can also set DEVELOPMENT_TEAM in project.yml. There is no team ID in this
repository; use the one from your Apple Developer account.
EOF
  exit 2
fi

VERSION="$(cd "$ROOT" && xcodebuild -project Blowtorch.xcodeproj -target Blowtorch -configuration Release -showBuildSettings 2>/dev/null | awk -F' = ' '/^[[:space:]]*MARKETING_VERSION = / { print $2; exit }')"
if [[ -z "$VERSION" ]]; then
  echo "error: could not read MARKETING_VERSION from the project" >&2
  exit 1
fi

DMG="$DIST_DIR/Blowtorch-$VERSION.dmg"

rm -rf "$ARCHIVE" "$EXPORT_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>signingCertificate</key>
	<string>Developer ID Application</string>
	<key>destination</key>
	<string>export</string>
</dict>
</plist>
PLIST

echo "→ Archiving Blowtorch $VERSION"
xcodebuild archive \
  -project "$ROOT/Blowtorch.xcodeproj" \
  -scheme Blowtorch \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="Developer ID Application" \
  OTHER_CODE_SIGN_FLAGS="--timestamp"

if [[ ! -d "$EXPORT_DIR/Blowtorch.app" ]]; then
  echo "→ Exporting Developer ID app"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_PLIST"
fi

APP="$EXPORT_DIR/Blowtorch.app"
if [[ ! -d "$APP" ]]; then
  echo "error: $APP was not produced" >&2
  exit 1
fi

echo "→ Verifying signature and Hardened Runtime"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=2 "$APP" 2>&1 | grep -q "flags=.*runtime" \
  || echo "warning: Hardened Runtime flag was not reported by codesign" >&2

echo "→ Creating $DMG"
rm -f "$DMG"
hdiutil create \
  -volname "Blowtorch" \
  -srcfolder "$APP" \
  -ov -format UDZO \
  "$DMG" >/dev/null
codesign --force --sign "Developer ID Application" --timestamp "$DMG"

echo "✓ $DMG"
echo "Next: ./scripts/notarize.sh \"$DMG\""
