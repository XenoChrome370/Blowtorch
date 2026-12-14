#!/usr/bin/env bash
# Double-clickable installer for the Blowtorch disk image (or ZIP).
#
# It installs:
#   blowtorchd.app  ->  ~/Library/Application Support/Blowtorch/
#   bt              ->  /usr/local/bin (default), ~/.local/bin (--user), or --bin-dir DIR
#
# Double-click install.sh on the mounted disk image, or run it from Terminal:
#   bash /Volumes/Blowtorch/install.sh
# From a source checkout it installs the artifacts built by
# ./scripts/bundle-daemon.sh.
#
# Usage:
#   install.sh [--user] [--bin-dir DIR] [--app-dir DIR] [--help]
#
#   --user          install bt into ~/.local/bin without sudo
#   --bin-dir DIR   install bt into DIR
#   --app-dir DIR   install blowtorchd.app into DIR
#   --help          print this message
set -euo pipefail

APP_DIR=""
BIN_DIR=""

usage() {
  cat <<'USAGE'
Usage: install.sh [--user] [--bin-dir DIR] [--app-dir DIR] [--help]

  --user          install bt into ~/.local/bin without sudo
  --bin-dir DIR   install bt into DIR
  --app-dir DIR   install blowtorchd.app into DIR
                  (default: ~/Library/Application Support/Blowtorch)
  --help          print this message
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      BIN_DIR="$HOME/.local/bin"
      shift
      ;;
    --bin-dir)
      [[ $# -ge 2 ]] || { echo "error: --bin-dir needs a value" >&2; exit 1; }
      BIN_DIR="$2"
      shift 2
      ;;
    --app-dir)
      [[ $# -ge 2 ]] || { echo "error: --app-dir needs a value" >&2; exit 1; }
      APP_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

APP_DIR="${APP_DIR:-$HOME/Library/Application Support/Blowtorch}"
BIN_DIR="${BIN_DIR:-/usr/local/bin}"

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "error: Blowtorch supports Apple Silicon (arm64) Macs only; this Mac reports $(uname -m)." >&2
  exit 1
fi

# Keep the Terminal window open after a double-click run, success or failure.
on_exit() {
  local status=$?
  if [[ -t 0 ]]; then
    if [[ $status -eq 0 ]]; then
      read -r -p "Press Return to close this window..." _
    else
      read -r -p "Install failed. Press Return to close this window..." _
    fi
  fi
}
trap on_exit EXIT

on_path() {
  case ":$PATH:" in
    *":$1:*") return 0 ;;
    *) return 1 ;;
  esac
}

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"

# Sets APP_SRC and BT_SRC from a directory that holds the payloads, either
# directly (disk image / extracted ZIP next to the script) or under build/
# (source checkout whose script lives in scripts/).
find_payloads() {
  if [[ -d "$1/blowtorchd.app" && -f "$1/bt" ]]; then
    APP_SRC="$1/blowtorchd.app"
    BT_SRC="$1/bt"
  elif [[ -d "$1/build/blowtorchd.app" && -f "$1/build/bin/bt" ]]; then
    APP_SRC="$1/build/blowtorchd.app"
    BT_SRC="$1/build/bin/bt"
  else
    return 1
  fi
}

APP_SRC=""
BT_SRC=""
find_payloads "$SELF_DIR" || find_payloads "$SELF_DIR/.." || {
  echo "error: blowtorchd.app and bt were not found next to install.sh." >&2
  echo "  Open the downloaded disk image and run install.sh from it, or build" >&2
  echo "  first with ./scripts/bundle-daemon.sh" >&2
  exit 1
}

if pgrep -x blowtorchd >/dev/null 2>&1; then
  echo "→ Stopping the running blowtorchd"
  pkill -x blowtorchd
  for _ in {1..30}; do
    pgrep -x blowtorchd >/dev/null 2>&1 || break
    sleep 0.1
  done
  if pgrep -x blowtorchd >/dev/null 2>&1; then
    echo "error: blowtorchd did not stop; close it and run install.sh again" >&2
    exit 1
  fi
fi

echo "→ Installing blowtorchd.app into $APP_DIR"
mkdir -p "$APP_DIR"
rm -rf "$APP_DIR/blowtorchd.app"
cp -R "$APP_SRC" "$APP_DIR/blowtorchd.app"

# mkdir -p succeeds on an existing directory regardless of its permissions,
# hence the -w recheck; a chain that needs unavailable privileges fails outright
# and takes the sudo path.
if mkdir -p "$BIN_DIR" 2>/dev/null && [[ -w "$BIN_DIR" ]]; then
  echo "→ Installing bt into $BIN_DIR"
  cp "$BT_SRC" "$BIN_DIR/bt"
else
  echo "→ Installing bt into $BIN_DIR (an administrator password may be asked)"
  sudo mkdir -p "$BIN_DIR"
  sudo cp "$BT_SRC" "$BIN_DIR/bt"
fi

echo "→ Verifying"
if [[ "$(lipo -archs "$APP_DIR/blowtorchd.app/Contents/MacOS/blowtorchd")" != "arm64" ]]; then
  echo "error: installed blowtorchd is not arm64-only" >&2
  exit 1
fi
if [[ "$(lipo -archs "$BIN_DIR/bt")" != "arm64" ]]; then
  echo "error: installed bt is not arm64-only" >&2
  exit 1
fi
INSTALLED_VERSION="$($BIN_DIR/bt --version)"
echo "✓ $INSTALLED_VERSION"

echo "✓ Installed"
echo "    $APP_DIR/blowtorchd.app"
echo "    $BIN_DIR/bt"
if ! on_path "$BIN_DIR"; then
  echo ""
  echo "$BIN_DIR is not on your PATH. Add it to your shell profile (~/.zshrc):"
  echo "    export PATH=\"$BIN_DIR:\$PATH\""
fi
echo ""
echo "Next: start the daemon and open a page"
echo "    bt up"
echo "    bt ignite https://example.com"
