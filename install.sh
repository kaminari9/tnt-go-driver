#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$HOME/Applications/TNTGoDriver.app"
PLIST="$HOME/Library/LaunchAgents/com.ray.tnt-go-driver.plist"
LOG="$HOME/Library/Logs/tnt-go-driver.log"
UID_NUM="$(id -u)"

echo "==> Compiling TNTGoDriver v6.2 (Cocoa + IOKit + CoreAudio Bridge)..."
clang -O2 -Wall -Wextra -fobjc-arc \
  -framework Cocoa -framework AVFoundation -framework CoreAudio -framework CoreFoundation -framework IOKit -framework ApplicationServices \
  "$DIR/tnt_trackpad.m" -o "$DIR/tnt_trackpad"

echo "==> Packaging $APP_DIR..."
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
# Stop first and replace the file: overwriting a running binary in place crashed it once (2026-12-26 22:34)
launchctl bootout "gui/$UID_NUM/com.ray.tnt-go-driver" 2>/dev/null || true
sleep 0.6
rm -f "$APP_DIR/Contents/MacOS/tnt_trackpad"
cp "$DIR/tnt_trackpad" "$APP_DIR/Contents/MacOS/tnt_trackpad"

cp "$DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
# Menu bar icon: keep the user's own logo.png if there is one
SUPPORT="$HOME/Library/Application Support/TNTGoDriver"
mkdir -p "$SUPPORT"
[ -f "$SUPPORT/logo.png" ] || cp "$DIR/smartisan_logo.png" "$SUPPORT/logo.png"
# A Finder custom icon from a previous install makes codesign fail; it is re-applied after signing
rm -f "$APP_DIR/"$'Icon\r'
xattr -d com.apple.FinderInfo "$APP_DIR" 2>/dev/null || true

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.ray.tnt-go-driver</string>
    <key>CFBundleName</key>
    <string>TNTGoDriver</string>
    <key>CFBundleDisplayName</key>
    <string>TNT Go Driver</string>
    <key>CFBundleExecutable</key>
    <string>tnt_trackpad</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>6.2</string>
    <key>CFBundleShortVersionString</key>
    <string>6.2</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>用于把系统声音经 BlackHole 转送到 TNT Go 扬声器，从而支持音量调节。不会录音。</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

# Stable self-signed identity: privacy grants are tied to this certificate, so rebuilds keep them.
SIGN_DIR="$HOME/Library/Application Support/TNTGoDriver/signing"
KC="$SIGN_DIR/signing.keychain-db"
if [ ! -f "$KC" ]; then
  echo "==> Creating local signing identity (first run only)..."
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
codesign --force --keychain "$KC" --sign "$SIGN_ID" "$APP_DIR"
codesign --verify --strict "$APP_DIR"
# macOS puts non-square app icons on a grey rounded tile; a Finder custom icon keeps the round shape.
# Must run after signing (--strict then reports "detritus"; the normal signature check still passes).
osascript -l JavaScript - "$DIR/AppIcon.icns" "$APP_DIR" <<'EOF'
ObjC.import('AppKit');
function run(a) {
  const ok = $.NSWorkspace.sharedWorkspace.setIconForFileOptions($.NSImage.alloc.initWithContentsOfFile(a[0]), a[1], 0);
  if (!ok) throw new Error('setIcon failed');
}
EOF
codesign --verify "$APP_DIR"

echo "==> Installing LaunchAgent $PLIST..."
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.ray.tnt-go-driver</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_DIR/Contents/MacOS/tnt_trackpad</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF

echo "==> Reloading LaunchAgent..."
launchctl bootout "gui/$UID_NUM/com.ray.tnt-go-driver" 2>/dev/null || true
sleep 0.6
: > "$LOG"
launchctl bootstrap "gui/$UID_NUM" "$PLIST"
sleep 1.5
echo "==> Service status:"
launchctl print "gui/$UID_NUM/com.ray.tnt-go-driver" 2>/dev/null | grep -E "state =|pid =|last exit" || true
echo "==> Log ($LOG):"
cat "$LOG"
