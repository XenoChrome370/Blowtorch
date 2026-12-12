#!/usr/bin/env bash
# Download EasyList and EasyPrivacy and write the WKContentRuleList shipped with
# BlowtorchCore. A normal Swift build does not run this. Commit the compressed
# artifact it produces.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Raw DEFLATE (RFC 1951), the format Foundation's .zlib decompressor expects.
# The JSON is decoded in-process for WebKit's one-time compile.
OUT="$ROOT/Sources/BlowtorchCore/Resources/Blocker/blocker.deflate"
OUT_JSON="$ROOT/Sources/BlowtorchCore/Resources/Blocker/blocker.json"
TMP="$(mktemp)"
EASY="$(mktemp)"
PRIV="$(mktemp)"
trap 'rm -f "$TMP" "$EASY" "$PRIV"' EXIT

fetch() {
  local dest="$1"
  shift
  local url
  for url in "$@"; do
    echo "→ $url"
    if curl -fsSL --connect-timeout 15 --max-time 90 "$url" -o "$dest" && [[ -s "$dest" ]]; then
      return 0
    fi
    rm -f "$dest"
    echo "  failed, trying the next mirror" >&2
  done
  echo "error: could not download a filter list" >&2
  exit 1
}

echo "→ Downloading EasyList"
fetch "$EASY" \
  "${EASYLIST_URL:-https://easylist-downloads.adblockplus.org/easylist.txt}" \
  "https://easylist.to/easylist/easylist.txt"
echo "→ Downloading EasyPrivacy"
fetch "$PRIV" \
  "${EASYPRIVACY_URL:-https://easylist-downloads.adblockplus.org/easyprivacy.txt}" \
  "https://easylist.to/easylist/easyprivacy.txt"
cat "$EASY" "$PRIV" > "$TMP"

mkdir -p "$(dirname "$OUT")"
export PATH="${HOME}/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if [[ -f "${HOME}/.cargo/env" ]]; then
  # shellcheck source=/dev/null
  source "${HOME}/.cargo/env"
fi

COMPILED="$(mktemp)"
trap 'rm -f "$TMP" "$EASY" "$PRIV" "$COMPILED"' EXIT
cargo run --release --manifest-path "$ROOT/rust/Cargo.toml" --bin compile_blocklist -- "$TMP" "$COMPILED"
python3 - "$COMPILED" "$OUT" <<'PY'
import json, sys, zlib
source, destination = sys.argv[1], sys.argv[2]
rules = json.load(open(source))
if not isinstance(rules, list) or len(rules) < 1000:
    raise SystemExit(f"refusing to replace the blocklist ({len(rules) if isinstance(rules, list) else 'not a list'} rules)")
if any(r["action"]["type"] == "block" and not r["trigger"].get("resource-type") for r in rules):
    raise SystemExit("unscoped block: the bundled rules must be ready for WebKit without a runtime rewrite")
raw = open(source, "rb").read()
compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
blob = compressor.compress(raw) + compressor.flush()
open(destination, "wb").write(blob)
print(f"{len(rules)} rules, {len(raw)} → {len(blob)} bytes")
PY
rm -f "$OUT_JSON"
echo "✓ $OUT"
