#!/usr/bin/env bash
# Builds from source and installs to ~/Applications. To just use the driver, download the DMG instead.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/TNTGoDriver.app"
LABEL=com.ray.tnt-go-driver
LOG="$HOME/Library/Logs/tnt-go-driver.log"

"$DIR/build.sh"

echo "==> Installing to $APP"
# Stop first and replace the whole app: overwriting a running binary in place crashes it
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
sleep 0.6
mkdir -p "$HOME/Applications" "$HOME/Library/Logs"
rm -rf "$APP"
cp -R "$DIR/dist/TNTGoDriver.app" "$APP"
# macOS puts non-square app icons on a grey rounded tile; a Finder custom icon keeps the round shape.
# Must run after signing (--strict then reports "detritus"; the normal signature check still passes).
osascript -l JavaScript - "$DIR/AppIcon.icns" "$APP" <<'EOF' || echo "(round icon skipped)"
ObjC.import('AppKit');
function run(a) {
  const ok = $.NSWorkspace.sharedWorkspace.setIconForFileOptions($.NSImage.alloc.initWithContentsOfFile(a[0]), a[1], 0);
  if (!ok) throw new Error('setIcon failed');
}
EOF
codesign --verify "$APP"

: > "$LOG"
"$APP/Contents/MacOS/tnt_trackpad" --install-agent
sleep 1.5
launchctl print "gui/$(id -u)/$LABEL" | grep -E "state =|pid =|last exit" || true
echo "==> Log ($LOG):"
cat "$LOG"
