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

# Sign with a stable local certificate. An ad-hoc signature changes with every
# build, so macOS treats each rebuild as a new app and forgets its
# Accessibility permission. A fixed certificate keeps the grant across builds.
IDENTITY="Tuck Local Signing"
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  echo "Creating the '$IDENTITY' certificate in your login keychain (one time)"
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -subj "/CN=$IDENTITY" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  openssl pkcs12 -export -legacy -passout pass:tuck \
    -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" 2>/dev/null \
  || openssl pkcs12 -export -passout pass:tuck \
    -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12"
  security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db \
    -P tuck -T /usr/bin/codesign
fi
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Tuck || true
  rm -rf /Applications/Tuck.app
  cp -R "$APP" /Applications/Tuck.app
  echo "Installed /Applications/Tuck.app"
fi
