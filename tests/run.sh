#!/usr/bin/env bash
# Runs without a TNT go and without any permission: nothing is sent to the system.
set -euo pipefail
cd "$(dirname "$0")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
clang -O1 -Wall -Wextra -fsanitize=address,undefined test_core.c -o "$T/core" && "$T/core"
clang -O1 -Wall -Wextra -Wno-unused-function -fobjc-arc -fsanitize=address,undefined \
  -framework Cocoa -framework AVFoundation -framework CoreAudio -framework CoreFoundation -framework IOKit \
  -framework ApplicationServices test_driver.m -o "$T/driver" && "$T/driver"
