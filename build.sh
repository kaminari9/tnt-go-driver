#!/usr/bin/env bash
# Builds dist/TNTGoDriver.app (Apple silicon + Intel, macOS 13+), signed with a certificate that lives
# only on this Mac. Privacy permissions are tied to that certificate, so updates keep them.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-$DIR/dist/TNTGoDriver.app}"
VER="$(sed -n 's/^#define TNT_VERSION "\(.*\)"/\1/p' "$DIR/tnt_trackpad.m")"
LABEL="${TNT_LABEL:-com.ray.tnt-go-driver}"

echo "==> Building TNTGoDriver v$VER"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
clang -O2 -Wall -Wextra -fobjc-arc -mmacosx-version-min=13.0 -arch arm64 -arch x86_64 \
  "-DTNT_LABEL=\"$LABEL\"" ${TNT_CFLAGS:-} \
  -framework Cocoa -framework AVFoundation -framework CoreAudio -framework CoreFoundation -framework IOKit -framework ApplicationServices \
  "$DIR/tnt_trackpad.m" -o "$APP/Contents/MacOS/tnt_trackpad"
cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$DIR/smartisan_logo.png" "$APP/Contents/Resources/logo.png"
cp "$DIR/LICENSE" "$APP/Contents/Resources/LICENSE"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$LABEL</string>
    <key>CFBundleName</key>
    <string>TNTGoDriver</string>
    <key>CFBundleDisplayName</key>
    <string>TNT Go Driver</string>
    <key>CFBundleExecutable</key>
    <string>tnt_trackpad</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>$VER</string>
    <key>CFBundleShortVersionString</key>
    <string>$VER</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Passes system sound from BlackHole to the TNT Go speakers so their volume can be adjusted. Nothing is recorded.</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
echo 'CFBundleDisplayName = "TNT Go Driver";' > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
echo 'NSMicrophoneUsageDescription = "用于把系统声音经 BlackHole 转送到 TNT Go 扬声器，从而支持音量调节。不会录音。";' \
  > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"

if [ "${TNT_ADHOC:-}" = 1 ]; then # CI: only checks that the bundle is well formed
  codesign --force --sign - "$APP"
else
  SIGN_DIR="$HOME/Library/Application Support/TNTGoDriver/signing"
  KC="$SIGN_DIR/signing.keychain-db"
  if [ ! -f "$KC" ]; then
    echo "==> Creating local signing identity (first run only)"
    mkdir -p "$SIGN_DIR"; chmod 700 "$SIGN_DIR"
    (umask 077; openssl rand -hex 24 > "$SIGN_DIR/.pw")
    T="$(mktemp -d)"
    cat > "$T/cs.cnf" <<'EOF'
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=TNTGoDriver Local Signing
[v3]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$T/k.pem" -out "$T/c.pem" -config "$T/cs.cnf" 2>/dev/null
    openssl pkcs12 -export -inkey "$T/k.pem" -in "$T/c.pem" -out "$T/c.p12" -passout file:"$SIGN_DIR/.pw"
    security create-keychain -p "$(cat "$SIGN_DIR/.pw")" "$KC"
    security import "$T/c.p12" -k "$KC" -P "$(cat "$SIGN_DIR/.pw")" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "$(cat "$SIGN_DIR/.pw")" "$KC" >/dev/null 2>&1
    cp "$T/c.pem" "$SIGN_DIR/cert.pem"
    rm -rf "$T"
  fi
  security unlock-keychain -p "$(cat "$SIGN_DIR/.pw")" "$KC"
  SIGN_ID="$(openssl x509 -in "$SIGN_DIR/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//;s/://g')"
  codesign --force --keychain "$KC" --sign "$SIGN_ID" "$APP"
fi
codesign --verify --strict "$APP"
echo "==> $APP"
