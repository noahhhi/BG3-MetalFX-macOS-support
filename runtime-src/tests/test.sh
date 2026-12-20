#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")/.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bg3-runtime-test.XXXXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
xcrun clang++ -arch arm64 -std=c++17 -fobjc-arc -O1 -Wall -Wextra -Werror \
    -mmacosx-version-min=26.0 -Iupstream -Isrc -framework Foundation -framework AppKit \
    -framework CoreGraphics -framework Metal -framework MetalFX tests/LauncherTests.mm -o "$tmp/check"
"$tmp/check" "$tmp"
