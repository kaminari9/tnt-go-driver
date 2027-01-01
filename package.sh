#!/usr/bin/env bash
# Makes dist/TNTGoDriver-<version>.dmg and its checksum.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
"$DIR/tests/run.sh"
"$DIR/build.sh"
VER="$("$DIR/dist/TNTGoDriver.app/Contents/MacOS/tnt_trackpad" --version)"
DMG="$DIR/dist/TNTGoDriver-$VER.dmg"
if grep -rqaE "/Users/[a-z]+/" "$DIR/dist/TNTGoDriver.app"; then echo "Build contains a home path"; exit 1; fi
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp -R "$DIR/dist/TNTGoDriver.app" "$T/"
ln -s /Applications "$T/Applications"
cp "$DIR/docs/INSTALL.txt" "$T/安装说明 Read me.txt"
rm -f "$DMG"
hdiutil create -quiet -fs HFS+ -format UDZO -volname "TNT Go Driver $VER" -srcfolder "$T" "$DMG"
(cd "$DIR/dist" && shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256")
