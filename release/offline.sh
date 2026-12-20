#!/bin/sh
# Run from an extracted release. Verify SHA256SUMS.txt from GitHub before use.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
if test "$#" -gt 1 || { test "$#" -eq 1 && test "$1" != --verify; }; then
    echo 'Only --verify is supported.' >&2
    exit 64
fi
test "$(id -u)" != 0 || { echo 'Run as your normal user, without sudo.' >&2; exit 1; }
test "$(uname -s)" = Darwin && test "$(uname -m)" = arm64 &&
    test "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ||
    { echo 'Requires a native Apple Silicon shell and macOS 26 or newer.' >&2; exit 1; }
cd -P "$(dirname "$0")"
shasum -a 256 -c SHA256SUMS.txt
for binary in bg3-installer runtime/bg3-metalfx runtime/libBG3Temporal.dylib; do
    test -f "$binary" && test ! -L "$binary" || exit 1
    codesign --verify --strict "$binary"
done
if test "$#" -eq 1; then
    echo "Package verified. No changes made."
    exit 0
fi
exec ./bg3-installer @ACTION@
