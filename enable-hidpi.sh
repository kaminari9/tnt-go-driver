#!/usr/bin/env bash
set -euo pipefail

# Inject native macOS HiDPI scaled resolutions for Smartisan TNT go (RTK FHD)
# VendorID = 0x4a8b (19083), ProductID = 0x1bf (447)
# Usage:
#   sudo bash enable-hidpi.sh           # Install native HiDPI override
#   sudo bash enable-hidpi.sh --remove  # Remove override and restore defaults

TARGET_DIR="/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-4a8b"
TARGET_FILE="$TARGET_DIR/DisplayProductID-1bf"

if [[ "${1:-}" == "--remove" ]]; then
    rm -f "$TARGET_FILE"
    rmdir "$TARGET_DIR" 2>/dev/null || true
    echo "Removed $TARGET_FILE. Replug TNT go or reboot to restore defaults."
    exit 0
fi

if [[ "$EUID" -ne 0 ]]; then
    echo "Please run with sudo: sudo bash $0"
    exit 1
fi

mkdir -p "$TARGET_DIR"

python3 - "$TARGET_FILE" <<'PY'
import plistlib, struct, sys

# 3:2 HiDPI target logical sizes -> 2x framebuffer entries (width, height, flags=1, HiDPI=0x00200000)
# Standard macOS scale-resolutions entries (both 1x logical and 2x pixel HiDPI pairs)
modes_3_2 = [
    (1080, 720),
    (1280, 854),
    (1344, 896),
    (1440, 960),
    (1536, 1024),
    (1600, 1066),
    (1800, 1200),
]

scale_res = []
for w, h in modes_3_2:
    # 2x HiDPI entry (16-byte format: 2*w, 2*h, 0x00000001, 0x00200000)
    scale_res.append(struct.pack(">IIII", w * 2, h * 2, 0x00000001, 0x00200000))
    # Logical entry (8-byte format)
    scale_res.append(struct.pack(">II", w, h))

plist = {
    "DisplayProductName": "Smartisan TNT go",
    "DisplayVendorID": 0x4a8b,
    "DisplayProductID": 0x01bf,
    "scale-resolutions": scale_res,
}

out_path = sys.argv[1]
with open(out_path, "wb") as f:
    plistlib.dump(plist, f, fmt=plistlib.FMT_XML)
print(f"Wrote native HiDPI override: {out_path}")
PY

chmod 644 "$TARGET_FILE"
echo "Done! Replug TNT go (or reboot) and pick 1344x896 / 1440x960 HiDPI in System Settings -> Displays."
