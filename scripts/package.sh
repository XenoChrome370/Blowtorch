#!/usr/bin/env bash
# Build, ad-hoc sign, and archive an Apple Silicon-only GitHub Release DMG.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT/dist"
STAGE="$ROOT/build/dist-root"

VERSION="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' "$ROOT/Sources/BlowtorchProtocol/Wire.swift" | head -1)"
if [[ -z "$VERSION" ]]; then
  echo "error: could not read the version from BlowtorchProtocol" >&2
  exit 1
fi

DMG="$DIST_DIR/Blowtorch-$VERSION.dmg"

echo "→ Building arm64 binaries and the daemon bundle"
BLOWTORCH_CONFIG=release "$ROOT/scripts/bundle-daemon.sh"

rm -rf "$STAGE"
mkdir -p "$STAGE"
cp "$ROOT/build/bin/bt" "$STAGE/bt"
cp -R "$ROOT/build/blowtorchd.app" "$STAGE/blowtorchd.app"
cp "$ROOT/scripts/install.sh" "$STAGE/install.sh"
chmod +x "$STAGE/install.sh"
cp "$ROOT/README.md" "$STAGE/README.md"

echo "→ Creating $DMG"
mkdir -p "$DIST_DIR"
rm -f "$DMG"
hdiutil create \
  -volname "Blowtorch" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "$DMG" >/dev/null
codesign --force --sign - "$DMG"
codesign --verify --deep --strict --verbose=2 "$ROOT/build/blowtorchd.app"
codesign --verify --deep --strict --verbose=2 "$ROOT/build/bin/bt"
SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256" "$(basename "$DMG")" > "$DMG.sha256"

echo "✓ $DMG"
echo "  sha256: $SHA256"
