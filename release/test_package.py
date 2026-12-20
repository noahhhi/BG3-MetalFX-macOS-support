#!/usr/bin/env python3
"""Exercise the download/ZIP path without a network, real Steam writes or a game launch."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import build


def check(argv, *, expect=True, **options):
    result = subprocess.run(argv, text=True, capture_output=True, **options)
    if (result.returncode == 0) != expect:
        raise RuntimeError("Unexpected exit status for " + str(argv[0]) + " " + result.stderr)
    return result.stdout


def test_assets(dist):
    expected = {build.NAME + ".zip", "install.sh", "uninstall.sh", "SHA256SUMS.txt"}
    assert {p.name for p in dist.iterdir()} == expected
    check(["shasum", "-a", "256", "-c", "SHA256SUMS.txt"], cwd=dist)
    bundle = dist / (build.NAME + ".zip")
    check([sys.executable, "-B", build.REPO / "release/audit.py", "--zip", bundle])
    with tempfile.TemporaryDirectory(prefix="bg3 delivery ") as tmp:
        root = Path(tmp).resolve()
        extracted = root / "bundle"
        check(["ditto", "-x", "-k", bundle, extracted])
        tree = extracted / build.NAME
        scratch = root / "scratch"
        scratch.mkdir()
        # Only the transport is substituted. The exact packaged programs run
        # in --verify mode. No native installer is invoked by these tests.
        mock = """
curl() {
    while test "$1" != -o; do shift; done
    test "$3" = "$EXPECTED_URL" || exit 65
    cp "$ARCHIVE" "$2"
}
"""
        corrupt = root / "bad.zip"
        corrupt.write_bytes(bundle.read_bytes() + b"damage")
        for action in build.ACTIONS:
            script = action + ".sh"
            bootstrap = (dist / script).read_text()
            assert build.sha(bundle) in bootstrap
            assert (build.REPO / script).read_text() == bootstrap
            env = dict(os.environ, TMPDIR=str(scratch),
                       EXPECTED_URL="https://github.com/noahhhi/BG3-MetalFX-macOS-support/releases/download/"
                                    + build.TAG + "/" + bundle.name)
            for asset in (bundle, corrupt):
                result = check(["/bin/sh", "-s", "--", "--verify"], input=mock + bootstrap,
                               cwd=root, env=dict(env, ARCHIVE=str(asset)), expect=asset == bundle)
                assert ("Package verified." in result) == (asset == bundle)
                assert not list(scratch.iterdir())
            check(["/bin/sh", str(tree / script), "--verify"], cwd=root)
            check(["/bin/sh", str(tree / script), "bogus"], cwd=root, expect=False)
        binary = tree / "runtime/bg3-metalfx"
        binary.write_bytes(binary.read_bytes() + b"damage")
        for action in build.ACTIONS:
            check(["/bin/sh", tree / (action + ".sh"), "--verify"], cwd=root, expect=False)
    print("Install and uninstall downloads, local verification, cleanup and tamper tests passed.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 release/test_package.py DISTRIBUTION_DIR")
    test_assets(Path(sys.argv[1]).resolve(strict=True))
