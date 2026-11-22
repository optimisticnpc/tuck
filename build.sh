#!/bin/bash
# Builds Tuck.app into ./build and, with --install, copies it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Tuck.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O \
  -target arm64-apple-macos13.0 \
  -o "$APP/Contents/MacOS/Tuck" \
  Sources/*.swift

# Ad-hoc signature: enough for a personal app on this Mac.
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Tuck || true
  rm -rf /Applications/Tuck.app
  cp -R "$APP" /Applications/Tuck.app
  echo "Installed /Applications/Tuck.app"
fi
