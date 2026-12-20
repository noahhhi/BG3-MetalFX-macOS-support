#!/usr/bin/env python3
"""Build the arm64 distribution from source. No game, Steam session or network needed."""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import tempfile
import zipfile

REPO = Path(__file__).resolve().parents[1]
TAG = "v1.1.0"
NAME = f"BG3-MetalFX-{TAG}-arm64"
ACTIONS = ("install", "uninstall")
FILES = ("README.md", "README.zh-CN.md", "LICENSE")
RUNTIME = {"LAUNCHER": "bg3-metalfx", "LIBRARY": "libBG3Temporal.dylib", "LICENSE": "LICENSE-bg3mfx.txt"}


def run(*args):
    subprocess.run(args, cwd=REPO, check=True)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def manifest(files, base):
    return "".join(f"{sha(p)}  {p.relative_to(base).as_posix()}\n" for p in sorted(files))


def script(path, source, **values):
    template = (REPO / "release" / (source + ".sh")).read_text()
    for key, value in values.items():
        template = template.replace("@" + key + "@", value)
    path.write_text(template)
    path.chmod(0o755)
    run("/bin/sh", "-n", path)


def archive(tree, target):
    # ZIP_STORED avoids compressor version drift. Omit local timestamps, xattrs and UID/GID.
    with zipfile.ZipFile(target, "x") as z:
        for path in sorted(tree.rglob("*")):
            if path.is_symlink():
                raise ValueError("No symlinks allowed")
            if path.is_dir():
                continue
            row = zipfile.ZipInfo(path.relative_to(tree.parent).as_posix())
            row.create_system = 3
            executable = path.name in ("bg3-installer", "bg3-metalfx") or path.suffix in (".sh", ".dylib")
            row.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
            z.writestr(row, path.read_bytes())
    with zipfile.ZipFile(target) as z:
        if z.testzip() is not None:
            raise ValueError("ZIP failed integrity check")


def build(out, refresh):
    if platform.system() != "Darwin" or platform.machine() != "arm64" or not os.getuid():
        raise SystemExit("Use a normal Apple Silicon macOS account and Xcode.")
    out = out.resolve()
    out.mkdir(mode=0o755, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(dir=out) as work:
        tree = Path(work) / NAME
        tree.mkdir()
        runtime = tree / "runtime"
        run("bash", "runtime-src/build.sh", runtime)
        if {p.name for p in runtime.iterdir()} != set(RUNTIME.values()):
            raise RuntimeError("Unexpected runtime inventory")
        hashes = [f'-DBG3_{key}_SHA256="{sha(runtime / name)}"' for key, name in RUNTIME.items()]
        installer = tree / "bg3-installer"
        run("xcrun", "clang++", "-arch", "arm64", "-std=c++17", "-fobjc-arc", "-O2", "-g0",
            "-mmacosx-version-min=26.0", "-Werror", "-Wall", "-Wextra", "-framework", "Foundation",
            "-ffile-prefix-map=" + str(REPO) + "=.", *hashes, "installer/Installer.mm", "-o", installer)
        run("xcrun", "strip", "-S", "-x", installer)
        run("codesign", "-f", "-s", "-", "--timestamp=none", "--identifier", "io.github.noahhhi.bg3-installer", installer)
        for binary in (installer, runtime / RUNTIME["LIBRARY"], runtime / RUNTIME["LAUNCHER"]):
            run("codesign", "--verify", "--strict", binary)
            if subprocess.check_output(["xcrun", "lipo", "-archs", binary]).strip() != b"arm64":
                raise ValueError("Unexpected architecture")
        for name in FILES:
            shutil.copyfile(REPO / name, tree / name)
        for action in ACTIONS:
            script(tree / (action + ".sh"), "offline", ACTION=action)
        members = [p for p in tree.rglob("*") if p.is_file()]
        (tree / "SHA256SUMS.txt").write_text(manifest(members, tree))
        package = out / (NAME + ".zip")
        archive(tree, package)
    for action in ACTIONS:
        path = out / (action + ".sh")
        script(path, "online", ACTION=action, TAG=TAG, PACKAGE=NAME, ZIP_SHA=sha(package))
        if refresh:
            shutil.copyfile(path, REPO / path.name)
            (REPO / path.name).chmod(0o755)
    (out / "SHA256SUMS.txt").write_text(manifest(list(out.iterdir()), out))
    print((out / "SHA256SUMS.txt").read_text(), end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new output directory")
    parser.add_argument("--refresh", action="store_true", help="also update the public scripts in the checkout")
    cli = parser.parse_args()
    build(cli.out, cli.refresh)
