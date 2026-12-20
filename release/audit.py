#!/usr/bin/env python3
"""Read the staged tree and/or distribution files without extracting or executing them.

Python 3.9+, standard library only. Findings use 1-based entry numbers in Git
index / ZIP central-directory order. Never print a matching string or path.
"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import pwd
import re
import socket
import stat
import struct
import subprocess
import sys
import unicodedata
from urllib.parse import unquote
import zipfile
import zlib


MIB = 1024 * 1024
MAX_TEXT = MIB
MAX_BINARY = 8 * MIB
MAX_ARCHIVE = 32 * MIB
MAX_TOTAL = 48 * MIB
MAX_ENTRIES = 1024
LIMITS = {"file": MAX_TEXT, "binary": MAX_BINARY, "zip": MAX_ARCHIVE, "source-zip": MAX_ARCHIVE}
BINARIES = {"bg3-installer": 2, "runtime/bg3-metalfx": 2, "runtime/libBG3Temporal.dylib": 6}
PACKAGE_TEXT = {
    "README.md", "README.zh-CN.md", "LICENSE", "LICENSE-bg3mfx.txt",
    "runtime/LICENSE-bg3mfx.txt", "runtime/README.md", "install.sh", "uninstall.sh",
    "SHA256SUMS", "SHA256SUMS.txt", "NOTICE", "NOTICE.md", "CHANGELOG.md",
}
SOURCE_NAMES = {
    ".gitignore", ".gitattributes", "Makefile", "LICENSE", "NOTICE", "REVISION",
    "VERSION", "SHA256SUMS", "CMakeLists.txt",
}
SOURCE_SUFFIXES = {
    ".h", ".hpp", ".m", ".mm", ".c", ".cpp", ".cc", ".s", ".swift", ".metal",
    ".py", ".sh", ".zsh", ".md", ".txt", ".toml", ".yaml", ".yml", ".json",
}
FORBIDDEN_PARTS = {
    ".git", ".env", ".ssh", ".aws", ".ds_store", "__macosx", "__pycache__",
    "evidence", "userdata", "savegames", "lab-sessions", "lab-build", "private-test",
    "logs", "traces", "captures", "screenshots", "playerprofiles", "levelcache",
}
MACH = b"\xcf\xfa\xed\xfe"
# Include filenames and metadata in checks. Accept the public repository
# owner's handle even when a local short name is a prefix of it.
RULES = {
    "user-path": r"(?:/(?:Users|home)/[^\s/*$<>]+|/(?:private/)?var/folders/)",
    "private-host": r"\b[\w-]+\.(?:local|lan|home\.arpa|ts\.net)\b",
    "private-network": r"(?<![\d.])(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))(?:\.\d{1,3}){2}(?![\d.])",
    "steam-id": r"(?<!\d)76561\d{12}(?!\d)|\bSTEAM_[0-5]:[01]:\d+|\[U:\d+:\d+\]"
                r"|(?:/userdata/|\b(?:steamid(?:64)?|accountid)[\"'\s:=]+)\d{5,12}\b",
    "save-data": r"\b(?:AutoSave|QuickSave|ManualSave)_\d+|[-_]\d{7,}__[^\s/]+"
                 r"|\b[\w-]{1,256}\.lsv\b|<node\s+id=[\"']Savegame",
    "email": r"(?<![a-z0-9.+_%-])[a-z0-9.+_%-]{1,64}@[a-z0-9.-]{1,200}\.[a-z]{2,}\b",
    "private-key": r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----",
    "provider-secret": r"(?:gh[pousr]_[a-z0-9]{30,}|github_pat_[\w]{30,}|sk-[a-z0-9_-]{24,}"
                       r"|(?:AKIA|ASIA)[A-Z0-9]{16}\b|xox[baprs]-[\w-]{15,}|AIza[\w-]{35})",
    "credential": r"\b(?:password|passphrase|api[_-]?key|access[_-]?token|client[_-]?secret|"
                  r"auth[_-]?token|github_token|gh_token|secret[_-]?key)[\"']?\s*[:=]\s*"
                  r"[\"']?[a-z0-9_+/.-]{8,}|\bauthorization\s*:\s*(?:bearer|basic)\s+[\w.+/=-]{8,}"
                  r"|(?:https?|ssh)://[^\s/@:]+:[^\s/@]+@",
    "embedded-data": r"\bdata:[a-z\d+./_-]+;base64,|(?m:^GIT binary patch$)"
                     r"|(?m:^version https://git-lfs\.github\.com/spec/v1$)",
    "private-artifact": r"\b(?:lab-sessions|private-test)/\d{8}[-/]|\b\d{8}-\d{6}-[0-9a-f]{8}\b"
                        r"|\bBG3LAB_RUN=/(?:[^\s/]+/)+|\b(?:localconfig\.vdf|loginusers\.vdf)\.bak\.[0-9]{6,}",
    "private-log": r"(?m)^\[(?:\d{4}-\d\d-\d\d [0-9:]{8}\]|BG3Lab\] installed pid=)"
                   r"|(?m:^[ \t]*(?:; ModuleID = |target triple = \"air))",
}
RULES = {key: re.compile(pattern, re.IGNORECASE) for key, pattern in RULES.items()}


def machine_identifiers():
    account = pwd.getpwuid(os.getuid())
    names = {account.pw_name, account.pw_gecos.split(",")[0], Path.home().name,
             os.environ.get("USER", ""), os.environ.get("LOGNAME", ""), socket.gethostname()}
    if sys.platform == "darwin":
        for setting in ("LocalHostName", "ComputerName", "HostName"):
            raw = subprocess.run(["/usr/sbin/scutil", "--get", setting], stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, check=False)
            if raw.returncode == 0:
                names.add(raw.stdout.decode().strip())
    return {s for name in names for s in (name, name.partition(".")[0])
            if len(s) >= 3 and s.casefold() not in {"root", "user", "admin", "localhost", "noahhhi"}}


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], stderr=subprocess.DEVNULL)


def safe_path(name):
    norm = unicodedata.normalize("NFKC", name)
    parts = norm.split("/")
    return bool(name) and not re.search(r"[\\:\x00-\x1f\x7f]", norm) and all(
        part not in {"", ".", ".."} and not part.endswith((" ", ".")) and
        part.casefold() not in FORBIDDEN_PARTS and not part.startswith(("._", ".env.")) and
        not part.casefold().endswith((".trace", ".dsym", ".app", ".atrc"))
        for part in parts
    )


def no_hidden_payload(blob, entries, directory):
    """Require one contiguous, ordinary (non-ZIP64) sequence of local records."""
    records = sorted(entries, key=lambda info: info.header_offset)
    if records[0].header_offset:
        return False
    for i, info in enumerate(records):
        end = records[i+1].header_offset if i+1 < len(records) else directory
        off = info.header_offset
        flags = struct.unpack_from("<H", blob, off+6)[0]
        ln, le = struct.unpack_from("<HH", blob, off+26)
        start = off + 30 + ln
        if flags != info.flag_bits or not valid_extra(blob[start:start+le]):
            return False
        after = start+le+info.compress_size
        if flags & 8:  # streaming ZIP data descriptor, with optional signature
            descriptor = struct.pack("<III", info.CRC, info.compress_size, info.file_size)
            if blob[after:end] not in (descriptor, b"PK\x07\x08" + descriptor):
                return False
        elif after != end:
            return False
    return True


def valid_extra(extra):
    # git archive may set an extended timestamp. Reject ownership, resource
    # forks, alternate path encodings and unrelated metadata.
    return not extra or (len(extra) in (5, 9, 13, 17) and
                         struct.unpack_from("<HH", extra) == (0x5455, len(extra) - 4))


class Audit:
    def __init__(self, identifiers=None):
        names = machine_identifiers() if identifiers is None else identifiers
        self.identifiers = [re.compile(r"(?<![\da-z])" + re.escape(name) + r"(?![\da-z])", re.I)
                            for name in sorted(names) if name]
        self.findings = []
        self.scans = []

    def begin(self, kind):
        self.current = dict(scope=kind, entries=0, bytes=0, machO=0)
        self.scans.append(self.current)
        self.paths = {}
        self.folders = set()

    def reject(self, rule):
        issue = dict(scan=len(self.scans), entry=self.current["entries"], rule=rule)
        if issue not in self.findings[-24:]:
            self.findings.append(issue)

    def inspect(self, text):
        text = unicodedata.normalize("NFKC", text)
        if "%" in text:
            text = unquote(text)
        text = text.replace("\\/", "/").replace("\\\\", "/").replace("\\", "/")
        if any(r.search(text) for r in self.identifiers):
            self.reject("local-identity")
        for rule, pattern in RULES.items():
            if pattern.search(text):
                self.reject(rule)

    def path(self, name, directory=False):
        self.current["entries"] += 1
        self.inspect(name)
        if not safe_path(name):
            self.reject("disallowed-path")
        key = unicodedata.normalize("NFKC", name).casefold()
        parts = key.split("/")
        if key in self.paths or (key in self.folders and not directory):
            self.reject("path-collision")
        for i in range(1, len(parts)):
            parent = "/".join(parts[:i])
            if self.paths.get(parent) is False:
                self.reject("path-collision")
            self.folders.add(parent)
        self.paths[key] = directory

    def payload(self, name, data, package=False):
        self.current["bytes"] += len(data)
        base = name.rsplit("/", 1)[-1]
        if package and name in BINARIES:
            self.current["machO"] += 1
            # Thin little-endian arm64 Mach-O. Check file type and bound
            # load-command sizes before scanning the complete byte stream.
            if (len(data) < 32 or data[:4] != MACH or
                    struct.unpack_from("<I", data, 4)[0] != 0x0100000C or
                    struct.unpack_from("<I", data, 12)[0] != BINARIES[name] or
                    struct.unpack_from("<I", data, 20)[0] > len(data) - 32):
                self.reject("unexpected-mach-o")
            if b"__DWARF" in data or b"__debug_info" in data:
                self.reject("debug-information")
            self.inspect(data.decode("utf8", "replace"))
            for start in (0, 1):
                for encoding in ("utf-16-le", "utf-16-be"):
                    self.inspect(data[start:].decode(encoding, "replace"))
            return
        if package:
            if name not in PACKAGE_TEXT:
                self.reject("unknown-release-file")
        elif base not in SOURCE_NAMES and Path(base).suffix.lower() not in SOURCE_SUFFIXES:
            self.reject("unknown-source-file")
        if data.startswith((b"LSPK", b"LSOF", b"MTLB", b"bplist00", b"PK\x03\x04", MACH)) or b"\0" in data:
            self.reject("binary-in-text")
        try:
            self.inspect(data.decode("utf-8"))
        except UnicodeError:
            self.reject("non-utf8-text")

    def index(self):
        self.begin("index")
        staged = git("ls-files", "--stage", "-z", "--full-name", "--", ":/")
        self.current["sha256"] = hashlib.sha256(staged).hexdigest()
        entries = staged.rstrip(b"\0").split(b"\0")
        if not staged or len(entries) > MAX_ENTRIES:
            self.reject("entry-count")
            return
        for row in entries:
            header, raw = row.split(b"\t", 1)
            mode, oid, stage = header.split()
            name = raw.decode("utf-8")
            self.path(name)
            if mode not in (b"100644", b"100755") or stage != b"0":
                self.reject("non-regular-index-entry")
                continue
            size = int(git("cat-file", "-s", oid))
            if size > MAX_TEXT or self.current["bytes"] + size > MAX_TOTAL:
                self.reject("too-large")
                continue
            data = git("cat-file", "blob", oid)
            if len(data) != size:
                self.reject("object-size")
            self.payload(name, data)
        if git("ls-files", "--stage", "-z", "--full-name", "--", ":/") != staged:
            self.reject("changed-index")

    def archive(self, blob, package):
        with zipfile.ZipFile(io.BytesIO(blob)) as z:
            entries = z.infolist()
            if not entries or len(entries) > MAX_ENTRIES:
                self.reject("entry-count")
                return
            if z.comment and (package or not re.fullmatch(b"[0-9a-f]{40}(?:[0-9a-f]{24})?", z.comment)):
                self.reject("zip-comment")
            end = len(blob) - 22 - len(z.comment)
            if blob[end:end + 4] != b"PK\x05\x06" or sum(struct.unpack_from("<II", blob, end+12)) != end:
                self.reject("zip-envelope")
            if not no_hidden_payload(blob, entries, z.start_dir):
                self.reject("zip-local-metadata")
            root = entries[0].filename.split("/", 1)[0]
            if package and not re.fullmatch(r"BG3-MetalFX-v\d+\.\d+\.\d+-arm64", root):
                self.reject("release-root")
            found = set()
            for info in entries:
                directory = info.is_dir()
                name = info.filename[:-1] if directory else info.filename
                self.path(name, directory)
                mode = info.external_attr >> 16
                kind = stat.S_IFMT(mode)
                if (info.filename != info.orig_filename or info.flag_bits & 1 or
                        info.compress_type not in (zipfile.ZIP_DEFLATED, zipfile.ZIP_STORED) or
                        info.comment or not valid_extra(info.extra) or mode & 0o7000 or
                        kind not in (0, stat.S_IFDIR if directory else stat.S_IFREG)):
                    self.reject("zip-type-or-metadata")
                if package:
                    prefix, _, name = name.partition("/")
                    if prefix != root or (directory and name not in ("", "runtime")):
                        self.reject("release-layout")
                    if name in BINARIES and not directory:
                        found.add(name)
                        if not mode & 0o111:
                            self.reject("missing-executable-mode")
                limit = MAX_BINARY if package and name in BINARIES else MAX_TEXT
                if (info.file_size > limit or self.current["bytes"] + info.file_size > MAX_TOTAL or
                        (directory and info.file_size)):
                    self.reject("too-large")
                    continue
                data = z.read(info)
                if len(data) != info.file_size:
                    self.reject("zip-size")
                if not directory:
                    self.payload(name, data, package)
            if package and found != BINARIES.keys():
                self.reject("missing-native-program")

    def run(self, kind, path=None):
        try:
            if kind == "index":
                self.index()
                return
            self.begin(kind)
            path = Path(path)
            st = path.lstat()
            limit = LIMITS[kind]
            if not stat.S_ISREG(st.st_mode) or st.st_size > limit:
                self.reject("not-regular-or-too-large")
                return
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
                if not os.path.samestat(st, os.fstat(f.fileno())):
                    self.reject("changed-input")
                    return
                data = f.read(limit + 1)
            if st.st_size != len(data) or st.st_mtime_ns != path.lstat().st_mtime_ns:
                self.reject("changed-input")
                return
            self.current["sha256"] = hashlib.sha256(data).hexdigest()
            if kind == "file":
                self.path(path.name)
                self.payload(path.name, data)
            elif kind == "binary":
                self.path(path.name)
                match = next((k for k in BINARIES if k.rsplit("/", 1)[-1] == path.name), None)
                if match is None:
                    self.reject("unexpected-program-name")
                else:
                    self.payload(match, data, package=True)
            else:
                self.inspect(path.name)
                self.archive(data, kind == "zip")
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError,
                zipfile.BadZipFile, struct.error, zlib.error, EOFError, IndexError, OverflowError):
            self.reject("invalid-or-unreadable-input")

    def report(self):
        return dict(ok=not self.findings, scans=self.scans, findings=self.findings)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--index", action="store_true", help="scan all staged files, including unchanged entries")
    parser.add_argument("--source-zip", action="append", default=[], metavar="ZIP")
    parser.add_argument("--zip", action="append", default=[], metavar="ZIP", help="scan a release archive")
    parser.add_argument("--file", action="append", default=[], metavar="FILE", help="scan an extra text attachment")
    parser.add_argument("--binary", action="append", default=[], metavar="FILE", help="check a standalone native program")
    parser.add_argument("--report", help="also save a new evidence file")
    args = parser.parse_args()
    if not any((args.index, args.source_zip, args.zip, args.file, args.binary)):
        parser.error("select --index, --source-zip, --zip, --file or --binary")
    os.umask(0o077)
    audit = Audit()
    if args.index:
        audit.run("index")
    for kind in ("source-zip", "zip", "file", "binary"):
        for path in getattr(args, kind.replace("-", "_")):
            audit.run(kind, path)
    result = json.dumps(audit.report(), indent=2, sort_keys=True) + "\n"
    if args.report:
        try:
            with open(args.report, "x", encoding="utf-8") as f:
                f.write(result)
        except OSError:
            parser.exit(2, "Could not create new evidence file.\n")
    sys.stdout.write(result)
    return int(bool(audit.findings))


if __name__ == "__main__":
    sys.exit(main())
