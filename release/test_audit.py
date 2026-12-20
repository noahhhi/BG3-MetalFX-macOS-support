"""Offline privacy-gate tests. All names, IDs, and binaries are synthetic."""
import hashlib
import io
import json
from pathlib import Path
import stat
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile

if __package__:
    from . import audit
else:
    import audit


ROOT = "BG3-MetalFX-v1.1.0-arm64/"
LABEL = "fixture" + "owner"
ACCOUNT = "76561" + "1" * 12
HOME = "/" + "Users" + "/" + LABEL
KEY = "gh" + "p_" + "0" * 36


def archive(entries, *, comment=b""):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        z.comment = comment
        for path, data, mode in entries:
            info = zipfile.ZipInfo(path)
            info.create_system = 3
            info.external_attr = mode << 16
            z.writestr(info, data)
    return out.getvalue()


def source(name="README.md", data=b"Read me", mode=0o100644, **kwargs):
    return archive([(name, data, mode)], **kwargs)


def programs(extra=b""):
    return [
        (ROOT + path, struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, kind, 0, 0, 0, 0)
         + b"\x00" + extra + b"\0", 0o100755)
        for path, kind in audit.BINARIES.items()
    ]


def mock_git(blob, name="README.md", *, mode=b"100644", changed=False):
    counter = []
    oid = b"f" * 40

    def read(*args):
        if args[0] == "ls-files":
            counter.append(1)
            if changed and len(counter) > 1:
                return b""
            return mode + b" " + oid + b" 0\t" + name.encode() + b"\0"
        if args == ("cat-file", "-s", oid):
            return str(len(blob)).encode()
        if args == ("cat-file", "blob", oid):
            return blob
        raise AssertionError("Expected a read of the staged snapshot")

    return read


class Gate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name)

    def scan(self, blob, kind="source-zip"):
        p = self.d / ("payload.txt" if kind == "file" else "release.zip")
        p.write_bytes(blob)
        a = audit.Audit([LABEL])
        a.run(kind, p)
        report = a.report()
        self.assertEqual(report["scans"][0]["sha256"], hashlib.sha256(blob).hexdigest())
        for secret in [KEY, HOME, LABEL, ACCOUNT]:
            self.assertNotIn(secret, json.dumps(report))
        return report

    def failed(self, blob, rule, kind="source-zip"):
        r = self.scan(blob, kind)
        self.assertFalse(r["ok"])
        self.assertIn(rule, {item["rule"] for item in r["findings"]})

    def test_staged_data_only(self):
        a = audit.Audit([LABEL])
        with patch.object(audit, "git", side_effect=mock_git(KEY.encode(), LABEL+"/safe.txt")):
            a.run("index")
        self.assertEqual({i["rule"] for i in a.findings}, {"provider-secret", "local-identity"})
        self.assertNotIn(LABEL, json.dumps(a.report()))

    def test_index_link_and_concurrent_edit(self):
        for opts in (dict(mode=b"120000"), dict(mode=b"160000"), dict(changed=True)):
            a = audit.Audit([])
            with patch.object(audit, "git", side_effect=mock_git(b"text", **opts)):
                a.run("index")
            self.assertFalse(a.report()["ok"])

    def test_public_text_and_executable_archive(self):
        self.assertTrue(self.scan(source("runtime-src/upstream/LICENSE",
                                         b"MIT License\nCopyright AndrewTriesToCode"))["ok"])
        a = audit.Audit(["prefix"])
        a.begin("file")
        a.inspect("https://github.com/prefixpublic/BG3-MetalFX")
        self.assertTrue(a.report()["ok"])
        z = archive([(ROOT, b"", 0o40755), (ROOT+"runtime/", b"", 0o40755),
                     (ROOT+"README.zh-CN.md", "安装".encode(), 0o100644)] + programs())
        result = self.scan(z, "zip")
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["scans"][0]["machO"], 3)

    def test_release_requires_only_expected_programs(self):
        self.failed(archive(programs()[1:]), "missing-native-program", "zip")
        self.failed(archive(programs() + [(ROOT+"lab", b"x", 0o100755)]),
                    "unknown-release-file", "zip")
        self.failed(archive([(ROOT+"bg3-installer", b"fake", 0o100755)] + programs()[1:]),
                    "unexpected-mach-o", "zip")
        self.failed(archive(programs(b"__DWARF")), "debug-information", "zip")

    def test_mach_o_utf8_utf16_unaligned_and_nul_delimited(self):
        for encoding in ("utf-8", "utf-16-le", "utf-16-be"):
            for pad in (b"", b"\0"):
                z = archive(programs(pad + (HOME+"/Library").encode(encoding)))
                self.failed(z, "user-path", "zip")
        self.failed(archive(programs(ACCOUNT.encode())), "steam-id", "zip")
        self.failed(archive(programs(KEY.encode())), "provider-secret", "zip")

    def test_redacted_private_data(self):
        for txt, rule in (
            (HOME.replace("/", "%2F"), "user-path"),
            (HOME.replace("/", "\\/"), "user-path"),
            ("\\" + "Users" + "\\other", "user-path"),
            (LABEL.upper() + "-machine", "local-identity"),
            ("sample" + ".local", "private-host"),
            ("192." + "168." + "3.8", "private-network"),
            ("data:image/" + "png;base64," + "eA==", "embedded-data"),
            ("person" + "@" + "example.invalid", "email"),
            (ACCOUNT, "steam-id"),
            ("[U:" + "1:899001]", "steam-id"),
            ("some-" + "1"*9 + "__example", "save-data"),
            ("test" + ".lsv", "save-data"),
            ("-----BEGIN " + "PRIVATE KEY-----", "private-key"),
            ("Authorization:" + " Bearer " + "Q"*20, "credential"),
            ("password" + "=" + "test"*4, "credential"),
            ("[2000" + "-01-01 01:02:03] test", "private-log"),
        ):
            self.failed(txt.encode(), rule, "file")

    def test_source_blocks_artifacts_and_oversize_files(self):
        for ext in ("trace", "pak", "lsv", "zip", "mov", "dylib", "log", "exr", "bin", "png"):
            self.failed(source("test."+ext), "unknown-source-file")
        self.failed(source("notes.md", b"LSPKexample"), "binary-in-text")
        self.failed(source("notes.md", b"ab\0cd"), "binary-in-text")
        self.failed(source("notes.md", b"A" * (audit.MAX_TEXT+1)), "too-large")
        self.failed(source(LABEL+"/ok.txt"), "local-identity")

    def test_traversal_links_duplicates_comments_and_hidden_data(self):
        for name in ("../bad.md", "a/b/../x.md", "/abs.md", "x\\y.md", "a//ok.md",
                     ".git/config", "dir/.DS_Store", "folder.trace/a.txt", "C:/bad.md"):
            self.failed(source(name), "disallowed-path")
        for mode in (stat.S_IFLNK | 0o777, stat.S_IFSOCK, 0o104755):
            self.failed(source(mode=mode), "zip-type-or-metadata")
        self.failed(archive([("n.md", b"", 0o100644), ("N.md", b"", 0o100644)]),
                    "path-collision")
        self.failed(archive([("n.md/a.txt", b"", 0o100644), ("n.md", b"", 0o100644)]),
                    "path-collision")
        self.failed(source(comment=KEY.encode()), "zip-comment")
        self.failed(source() + b"trailer", "zip-envelope")
        self.failed(b"prefix" + source(), "zip-envelope")
        self.failed(source().replace(b"Read me", b"Corrupt"), "invalid-or-unreadable-input")

    def test_standalone_native_program(self):
        a = audit.Audit([])
        target = self.d / "bg3-installer"
        target.write_bytes(programs()[0][1])
        a.run("binary", target)
        self.assertTrue(a.report()["ok"])
        target.write_bytes(programs(KEY.encode("utf-16-le"))[0][1])
        a.run("binary", target)
        self.assertEqual(a.findings[0]["rule"], "provider-secret")

    def test_cli_redaction_and_exit_codes(self):
        bad = self.d / (LABEL + ".txt")
        bad.write_text(KEY)
        report = self.d / "safe.json"
        stdout = io.StringIO()
        with patch.object(audit.sys, "argv", ["audit", "--file", str(bad), "--report", str(report)]), \
                patch.object(audit.sys, "stdout", stdout), patch.object(audit.os, "umask"):
            self.assertEqual(audit.main(), 1)
        self.assertEqual(report.read_text(), stdout.getvalue())
        self.assertNotIn(KEY, stdout.getvalue())
        self.assertNotIn(LABEL, stdout.getvalue())
        self.assertNotIn(str(self.d), stdout.getvalue())
        self.assertEqual(json.loads(stdout.getvalue())["findings"][0]["rule"], "provider-secret")

    def test_extra_ownership_metadata_and_unscanned_prefix(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            entry = zipfile.ZipInfo("README.md")
            entry.extra = struct.pack("<HHI", 0x7875, 4, 1)
            z.writestr(entry, b"readme")
        self.failed(buf.getvalue(), "zip-type-or-metadata")
        self.failed(KEY.encode()+source(), "zip-local-metadata")

    def test_rejects_outer_symlink(self):
        dst = self.d / "file.md"
        link = self.d / "alias.md"
        dst.write_bytes(b"yes")
        link.symlink_to(dst)
        a = audit.Audit([])
        a.run("file", link)
        self.assertEqual(a.findings[0]["rule"], "not-regular-or-too-large")


if __name__ == "__main__":
    unittest.main()
