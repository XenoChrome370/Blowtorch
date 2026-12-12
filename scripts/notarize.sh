#!/usr/bin/env bash
# Submit a signed app or disk image to Apple's notary service, then staple it.
#
# Credentials (pick one):
#   1. Store them once in the keychain:
#        xcrun notarytool store-credentials "blowtorch-notary" \
#          --apple-id "you@example.com" \
#          --team-id "ABCDE12345" \
#          --password "app-specific-password"
#      Then run: BLOWTORCH_NOTARY_PROFILE=blowtorch-notary ./scripts/notarize.sh <path>
#
#   2. Pass them through the environment:
#        APPLE_ID=... APPLE_TEAM_ID=... APPLE_APP_PASSWORD=... ./scripts/notarize.sh <path>
#
# The password is an app-specific password from appleid.apple.com, never your
# Apple ID password. No credentials are stored in this repository.
set -euo pipefail

TARGET="${1:-}"
PROFILE="${BLOWTORCH_NOTARY_PROFILE:-blowtorch-notary}"

if [[ -z "$TARGET" ]]; then
  echo "usage: $0 <Blowtorch.app|Blowtorch.dmg|Blowtorch.zip|Blowtorch.pkg>" >&2
  exit 2
fi
if [[ ! -e "$TARGET" ]]; then
  echo "error: $TARGET does not exist" >&2
  exit 2
fi

submit_args=(--wait)
if [[ -n "${APPLE_ID:-}" || -n "${APPLE_TEAM_ID:-}" || -n "${APPLE_APP_PASSWORD:-}" ]]; then
  if [[ -z "${APPLE_ID:-}" || -z "${APPLE_TEAM_ID:-}" || -z "${APPLE_APP_PASSWORD:-}" ]]; then
    cat >&2 <<'EOF'
error: set all three notarization variables, or none of them.

  APPLE_ID=you@example.com \
  APPLE_TEAM_ID=ABCDE12345 \
  APPLE_APP_PASSWORD=xxxx-xxxx-xxxx-xxxx \
  ./scripts/notarize.sh <path>

Or store a keychain profile with `xcrun notarytool store-credentials`.
EOF
    exit 2
  fi
  submit_args+=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD")
else
  submit_args+=(--keychain-profile "$PROFILE")
fi

echo "→ Submitting $TARGET"
if ! xcrun notarytool submit "$TARGET" "${submit_args[@]}"; then
  cat >&2 <<EOF

Notarization failed. If the profile "$PROFILE" is missing, store it once:

  xcrun notarytool store-credentials "$PROFILE" \\
    --apple-id "you@example.com" \\
    --team-id "ABCDE12345" \\
    --password "app-specific-password"

If the submission was rejected, inspect the log with:

  xcrun notarytool log <submission-id> --keychain-profile "$PROFILE"
EOF
  exit 1
fi

case "$TARGET" in
  *.app|*.dmg|*.pkg)
    echo "→ Stapling $TARGET"
    xcrun stapler staple "$TARGET"
    xcrun stapler validate "$TARGET"
    ;;
  *.zip)
    echo "note: a zip cannot be stapled; staple the .app before zipping, or distribute a DMG." >&2
    ;;
esac

if [[ "$TARGET" == *.app ]]; then
  spctl -a -vvv -t exec "$TARGET"
elif [[ "$TARGET" == *.dmg ]]; then
  spctl -a -vvv -t open --context context:primary-signature "$TARGET" || true
fi

echo "✓ Notarized and stapled: $TARGET"
