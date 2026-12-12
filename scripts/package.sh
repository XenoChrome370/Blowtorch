#!/usr/bin/env bash
# Build, sign, and archive a Developer ID distribution of Blowtorch.
#
# What you provide:
#   - The 10-character Apple Developer Team ID: BLOWTORCH_TEAM_ID=ABCDE12345
#   - A "Developer ID Application" certificate in your login keychain
#
# Output: dist/Blowtorch-<version>.dmg containing bt and blowtorchd.app.
# Notarize it with:
#   ./scripts/notarize.sh dist/Blowtorch-<version>.dmg
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEAM_ID="${BLOWTORCH_TEAM_ID:-}"
DIST_DIR="$ROOT/dist"
STAGE="$ROOT/build/dist-root"

if [[ ! "$TEAM_ID" =~ ^[A-Za-z0-9]{10}$ ]]; then
  cat >&2 <<'EOF'
error: BLOWTORCH_TEAM_ID is missing or not a 10-character Apple Developer Team ID.

  BLOWTORCH_TEAM_ID=ABCDE12345 ./scripts/package.sh

There is no team ID in this repository; use the one from your Apple Developer
account.
EOF
  exit 2
fi

VERSION="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' "$ROOT/Sources/BlowtorchProtocol/Wire.swift" | head -1)"
if [[ -z "$VERSION" ]]; then
  echo "error: could not read the version from BlowtorchProtocol" >&2
  exit 1
fi

DMG="$DIST_DIR/Blowtorch-$VERSION.dmg"

echo "→ Building universal binaries and the daemon bundle"
BLOWTORCH_CONFIG=release \
BLOWTORCH_UNIVERSAL=1 \
BLOWTORCH_SIGN_IDENTITY="Developer ID Application" \
  "$ROOT/scripts/bundle-daemon.sh"

rm -rf "$STAGE"
mkdir -p "$STAGE"
cp "$ROOT/build/bin/bt" "$STAGE/bt"
cp -R "$ROOT/build/blowtorchd.app" "$STAGE/blowtorchd.app"
cp "$ROOT/README.md" "$STAGE/README.md"

echo "→ Creating $DMG"
mkdir -p "$DIST_DIR"
rm -f "$DMG"
hdiutil create \
  -volname "Blowtorch" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "$DMG" >/dev/null
codesign --force --sign "Developer ID Application" --timestamp "$DMG"

echo "✓ $DMG"
echo "Next: ./scripts/notarize.sh \"$DMG\""
