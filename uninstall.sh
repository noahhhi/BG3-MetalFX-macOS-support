#!/bin/sh
# Download a specific release and verify the exact ZIP before extraction.
# All work is in a private, disposable directory. Run as the Steam user.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
umask 077

main() {
    if test "$#" -gt 1 || { test "$#" -eq 1 && test "$1" != --verify; }; then
        echo 'Only --verify is supported.' >&2
        exit 64
    fi
    test "$(id -u)" != 0 || { echo 'Run as your normal user, without sudo.' >&2; exit 1; }
    test "$(uname -s)" = Darwin && test "$(uname -m)" = arm64 &&
        test "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ||
        { echo 'Requires a native Apple Silicon shell and macOS 26 or newer.' >&2; exit 1; }
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/bg3-metalfx.XXXXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    base='https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/v1.1.0'
    name='BG3-MetalFX-v1.1.0-arm64'
    curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
        --connect-timeout 20 --max-time 180 --retry 3 -o "$tmp/archive.zip" "$base/$name.zip"
    (
        cd "$tmp"
        printf '%s  archive.zip\n' '9dbd995fff4026292db73278a8b12c1e7ee58c0825205185d984b2196a6fe0a5' | shasum -a 256 -c -
        ditto -x -k archive.zip extracted
        if test "$#" -eq 1; then
            /bin/sh "extracted/$name/uninstall.sh" --verify
        else
            /bin/sh "extracted/$name/uninstall.sh"
        fi
    )
}

main "$@"
