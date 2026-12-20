"""Synthetic Steam homes. Never reads the actual user's Steam data or launches BG3."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
FLAG = "-NoLauncher YES"
CONTINUE = FLAG + " -continueGame"
GAME = "Baldur's Gate 3"
BINARY = b"fixture game"
LIBRARY = "libBG3Temporal.dylib"
PROGRAM = "bg3-metalfx"
LICENSE = "LICENSE-bg3mfx.txt"
# A tiny synthetic launcher only accepts dry-run instructions. It rejects
# malformed arguments and never reaches another program or any real game.
LAUNCHER = b"""#!/bin/sh
set -eu
test "$1" = --dry-run
test "$2" = --steam
test -d "$3/Contents"
test "$4" = -NoLauncher
test "$5" = YES
if [ "$#" = 6 ]; then test "$6" = -continueGame; else test "$#" = 5; fi
test -z "${FIXTURE_PREFLIGHT_FAIL:-}"
"""


def sha(data):
    return hashlib.sha256(data).hexdigest()


def store(path, data, mode=0o600):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(mode)
    return path


def quoted(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def fixture(option=None):
    content = ('\ufeff"UserLocalConfigStore" { // fixture\r\n'
               '"Software" {"Valve"{"sTeam" {"Apps" {\r\n'
               '"1234"{"LaunchOptions" "untouched"} // "1086940"{}\r\n'
               '"1086940"\r\n\t{\r\n\t\t"name" "fixture // { } \\"escaped\\""\r\n'
               + ('' if option is None else '\t\t"launchoptions"  ' + quoted(option) + '\r\n')
               + '\t\t"Nest" { "LaunchOptions" "other" }\r\n'
               '\t} }}}} "Elsewhere" { "1086940" {"LaunchOptions" "保留"} }}')
    return content.encode()


def snapshot(path):
    return {str(p.relative_to(path)): (p.read_bytes(), stat.S_IMODE(p.stat().st_mode))
            for p in path.rglob("*") if p.is_file() and not p.is_symlink()}


def compile_installer(folder, library, testing=True):
    runtime = folder / "runtime"
    files = {PROGRAM: LAUNCHER, LIBRARY: library, LICENSE: b"fixture license"}
    for name, data in files.items():
        store(runtime / name, data, 0o755 if name == PROGRAM else 0o644)
    exe = folder / "bg3-installer"
    definitions = ['-DBG3_LAUNCHER_SHA256="' + sha(LAUNCHER) + '"',
                   '-DBG3_LIBRARY_SHA256="' + sha(library) + '"',
                   '-DBG3_LICENSE_SHA256="' + sha(files[LICENSE]) + '"']
    if testing:
        definitions += ['-DBG3_INSTALLER_TESTING=1', '-DBG3_TEST_SHA="' + sha(BINARY) + '"']
    subprocess.run(["xcrun", "clang++", "-arch", "arm64", "-std=c++17", "-fobjc-arc",
                    "-mmacosx-version-min=26.0", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-framework", "Foundation", *definitions, "Installer.mm", "-o", exe],
                   cwd=HERE, check=True)
    return exe


class Installer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name).resolve()
        cls.v1 = compile_installer(cls.root / "one", b"runtime one")
        cls.v2 = compile_installer(cls.root / "two", b"runtime two")
        cls.dist = compile_installer(cls.root / "production", b"runtime one", testing=False)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.home = self.folder / "测试 空格" / ".bg3-fixture"
        store(self.home / "fixture-marker", b"test-only")
        self.support = self.home / "Library/Application Support"
        self.steam = self.support / "Steam"
        self.managed = self.support / "BG3MetalFX"
        self.dest = self.managed / "SteamPlayer"
        self.backups = self.managed / "SteamBackups"
        self.config = store(self.steam / "userdata/7/config/localconfig.vdf", fixture(), 0o640)
        self.settings = store(self.home / "Documents/Larian Studios" / GAME / "graphicSettings.lsx",
                              b"original preferences")
        self.save = store(self.settings.parent / "PlayerProfiles/Public/Savegames/Story/test.sav",
                          b"original save")
        self.apps = self.steam / "steamapps"
        self.manifest = store(self.apps / "appmanifest_1086940.acf",
                              b'"AppState"{"appid" "1086940" "installdir" "Baldurs Gate 3"}')
        self.contents = self.apps / "common/Baldurs Gate 3" / (GAME + ".app") / "Contents"
        self.plist = store(self.contents / "Info.plist", plistlib.dumps({
            "CFBundleVersion": "4.1.1.7854485", "CFBundleExecutable": GAME,
            "CFBundleIdentifier": "com.larian.bg3"}))
        self.binary = store(self.contents / "MacOS" / GAME, BINARY, 0o755)
        self.other = store(self.steam / "userdata/9/config/localconfig.vdf",
                           fixture('untouched').replace(b'"1086940"\r\n', b'"42"\r\n'))
        self.initial_other = self.other.read_bytes()
        self.assertFalse(self.managed.exists())

    def tearDown(self):
        self.assertEqual(self.settings.read_bytes(), b"original preferences")
        self.assertEqual(self.save.read_bytes(), b"original save")
        self.assertEqual(self.other.read_bytes(), self.initial_other)

    def cmd(self, action="install", ok=True, exe=None, **env):
        # Production only tested with an invalid argument count. All filesystem
        # operations go through the separate fixture-only executable.
        result = subprocess.run([exe or self.v1, action, self.home], cwd=self.folder,
                                capture_output=True, text=True, env={**os.environ, **env})
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def expected(self, option=None):
        suffix = CONTINUE if option == CONTINUE else FLAG
        return quoted(quoted(str(self.dest / PROGRAM)) + " --steam %command% " + suffix).encode()

    def cycle(self, option):
        src = fixture(option)
        self.config.write_bytes(src)
        game = snapshot(self.apps)
        self.cmd()
        self.assertIn(self.expected(option), self.config.read_bytes())
        self.assertIn(b'"LaunchOptions" "untouched"', self.config.read_bytes())
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o640)
        backup = self.backups / (sha(src) + ".vdf")
        self.assertEqual(backup.read_bytes(), src)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.backups.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.dest / LIBRARY).read_bytes(), b"runtime one")
        self.assertTrue(os.access(self.dest / PROGRAM, os.X_OK))
        self.cmd('status')
        same = snapshot(self.home)
        self.cmd()
        self.assertEqual(snapshot(self.home), same)
        self.cmd('uninstall')
        self.assertFalse(self.dest.exists())
        self.assertEqual(self.config.read_bytes(), src)
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o640)
        self.assertEqual(snapshot(self.apps), game)
        left = snapshot(self.home)
        self.cmd('uninstall')
        self.assertEqual(snapshot(self.home), left)

    def test_absent(self): self.cycle(None)
    def test_empty(self): self.cycle("")
    def test_skip_launcher(self): self.cycle(FLAG)
    def test_continue(self): self.cycle(CONTINUE)

    def test_foreign_options(self):
        for value in ('custom', '"different runtime" %command%', CONTINUE + ' -other', ' -NoLauncher YES'):
            with self.subTest(value=value):
                original = fixture(value)
                self.config.write_bytes(original)
                self.cmd(ok=False)
                self.assertEqual(self.config.read_bytes(), original)
                self.assertFalse(self.dest.exists())

    def test_preserve_later_edits(self):
        self.cmd()
        self.config.write_bytes(self.config.read_bytes().replace(b'untouched', b'updated'))
        self.cmd('uninstall')
        self.assertEqual(self.config.read_bytes(), fixture().replace(b'untouched', b'updated'))

    def test_conflicting_edit(self):
        self.cmd()
        self.config.write_bytes(fixture('different user setting'))
        before = snapshot(self.home)
        self.cmd('uninstall', ok=False)
        self.cmd(ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_reinstall_after_client_reset(self):
        self.config.write_bytes(fixture(CONTINUE))
        self.cmd()
        self.config.write_bytes(fixture())
        self.cmd()
        self.assertIn(self.expected(CONTINUE), self.config.read_bytes())
        self.cmd('uninstall')
        self.assertIn(quoted(CONTINUE).encode(), self.config.read_bytes())

    def test_upgrade_and_rollback(self):
        self.cmd()
        before = self.config.read_bytes()
        self.cmd(exe=self.v2)
        self.assertEqual(self.config.read_bytes(), before)
        self.assertEqual((self.dest / LIBRARY).read_bytes(), b"runtime two")
        self.cmd('uninstall', exe=self.v2)
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_restore_missing_managed_file(self):
        self.cmd()
        (self.dest / LIBRARY).unlink()
        self.cmd('status', ok=False)
        self.cmd()
        self.assertEqual((self.dest / LIBRARY).read_bytes(), b"runtime one")

    def test_foreign_runtime(self):
        store(self.dest / PROGRAM, b'foreign launcher')
        before = snapshot(self.home)
        self.cmd(ok=False)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_foreign_pak(self):
        store(self.settings.parent / "Mods/BG3MetalFX.pak", b'older mod')
        before = snapshot(self.home)
        self.cmd(ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_modified_managed_runtime(self):
        self.cmd()
        (self.dest / LIBRARY).write_bytes(b'new user contents')
        before = snapshot(self.home)
        self.cmd(ok=False)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_unknown_runtime_file(self):
        self.cmd()
        store(self.dest / "keep", b'user file')
        before = snapshot(self.home)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_unknown_game_update(self):
        self.cmd()
        self.binary.write_bytes(b'future version')
        self.cmd(ok=False)
        self.cmd('uninstall')
        self.assertEqual(self.config.read_bytes(), fixture())
        self.assertEqual(self.binary.read_bytes(), b'future version')

    def test_library_variants(self):
        disk = self.folder / 'other drive'
        disk.mkdir()
        shutil.move(self.apps, disk / 'steamapps')
        for style in ('"1" { "path" %s }', '"1" %s'):
            store(self.apps / "libraryfolders.vdf",
                  ('"libraryfolders" { ' + style % quoted(str(disk)) + ' }').encode())
            self.cmd()
            self.cmd('uninstall')
            self.assertEqual(self.config.read_bytes(), fixture())

    def test_ambiguous_users(self):
        store(self.steam / 'userdata/8/config/localconfig.vdf', fixture())
        self.cmd(ok=False)
        self.assertEqual(self.config.read_bytes(), fixture())
        self.assertFalse(self.dest.exists())

    def test_later_second_user_does_not_block_original_restore(self):
        self.cmd()
        second = store(self.steam / 'userdata/8/config/localconfig.vdf', fixture('other'))
        self.cmd('uninstall')
        self.assertEqual(self.config.read_bytes(), fixture())
        self.assertEqual(second.read_bytes(), fixture('other'))

    def test_corrupted_backup(self):
        self.cmd()
        doc = json.loads((self.dest / 'installation.json').read_text())
        (self.backups / (doc["original"] + '.vdf')).write_bytes(b'corrupt')
        before = snapshot(self.home)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_running_process(self):
        self.cmd(ok=False, FIXTURE_RUNNING="1")
        self.assertFalse(self.dest.exists())
        self.cmd()
        self.cmd('uninstall', ok=False, FIXTURE_RUNNING="1")
        self.assertTrue(self.dest.exists())

    def test_failed_preflight(self):
        self.cmd(ok=False, FIXTURE_PREFLIGHT_FAIL="1")
        self.assertFalse(self.dest.exists())
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_atomic_rollback(self):
        self.cmd(ok=False, FIXTURE_INTERRUPT="1")
        self.assertFalse(self.dest.exists())
        self.assertEqual(self.config.read_bytes(), fixture())
        self.cmd()
        before = snapshot(self.dest)
        active = self.config.read_bytes()
        self.cmd('uninstall', ok=False, FIXTURE_INTERRUPT="1")
        self.assertEqual(snapshot(self.dest), before)
        self.assertEqual(self.config.read_bytes(), active)

    def test_malformed_input(self):
        src = fixture('')
        for broken in (src + b'garbage', src[:-1], src + b'\0', src.replace(b'"1086940"\r\n', b'"1086940"{}"1086940"\r\n'),
                       src.replace(b'"launchoptions"', b'"LaunchOptions" "" "launchoptions"'),
                       src.replace(b'"launchoptions"  ""', b'"LaunchOptions" {}')):
            self.config.write_bytes(broken)
            self.cmd(ok=False)
            self.assertEqual(self.config.read_bytes(), broken)
            self.assertFalse(self.dest.exists())

    def test_symlink_config(self):
        actual = self.config.rename(self.folder / 'outside')
        self.config.symlink_to(actual)
        self.cmd(ok=False)
        self.assertEqual(actual.read_bytes(), fixture())

    def test_symlink_parent(self):
        foreign = self.folder / "redirect"
        foreign.mkdir()
        self.managed.symlink_to(foreign, target_is_directory=True)
        self.cmd(ok=False)
        self.assertEqual(list(foreign.iterdir()), [])

    def test_hardlink_config(self):
        os.link(self.config, self.folder / 'outside')
        self.cmd(ok=False)
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_payload_hash(self):
        fake = self.folder / "bad runtime"
        shutil.copytree(self.v1.parent, fake)
        (fake / "runtime" / LIBRARY).write_bytes(b'changed data')
        self.cmd(exe=fake / 'bg3-installer', ok=False)
        self.assertFalse(self.dest.exists())

    def test_unsupported_manifest(self):
        self.manifest.write_bytes(b'"AppState" {"appid" "2" "installdir" "Baldurs Gate 3"}')
        self.cmd(ok=False)
        self.assertFalse(self.dest.exists())

    def test_uninstall_without_game_or_source(self):
        self.cmd()
        shutil.rmtree(self.apps)
        solo = self.folder / 'standalone-installer'
        shutil.copy2(self.v1, solo)
        self.cmd('uninstall', exe=solo)
        self.assertEqual(self.config.read_bytes(), fixture())
        self.assertFalse(self.dest.exists())

    def test_duplicate_libraries(self):
        root = self.folder / 'other drive'
        store(root / "steamapps" / self.manifest.name, self.manifest.read_bytes())
        store(self.apps / "libraryfolders.vdf",
              ('"libraryfolders" { "2" { "path" ' + quoted(str(root)) + ' } }').encode())
        self.cmd(ok=False)
        self.assertFalse(self.managed.exists())
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_duplicate_reference_to_same_library(self):
        store(self.apps / "libraryfolders.vdf",
              ('"libraryfolders" { "0" { "path" ' + quoted(str(self.steam)) + ' } }').encode())
        self.cmd()
        self.cmd('uninstall')
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_client_changes_during_install(self):
        self.cmd(ok=False, FIXTURE_EDIT='1')
        self.assertEqual(self.config.read_bytes(), fixture() + b"\n// concurrent client update")
        self.assertFalse(self.dest.exists())

    def test_lost_game_manifest_on_upgrade(self):
        self.cmd()
        self.manifest.unlink()
        saved = snapshot(self.home)
        self.cmd(exe=self.v2, ok=False)
        self.assertEqual(snapshot(self.home), saved)
        self.cmd('uninstall', exe=self.v2)
        self.assertFalse(self.dest.exists())
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_game_path_no_longer_present(self):
        self.cmd()
        shutil.rmtree(self.contents.parent)
        self.cmd(ok=False)
        self.cmd('uninstall')
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_renamed_account(self):
        self.cmd()
        self.config.parents[1].rename(self.config.parents[2] / '8')
        before = snapshot(self.home)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_unsafe_backup_reference(self):
        self.cmd()
        path = self.dest / 'installation.json'
        record = json.loads(path.read_text())
        record['original'] = '../../../other'
        path.write_text(json.dumps(record, sort_keys=True))
        before = snapshot(self.home)
        self.cmd('uninstall', ok=False)
        self.assertEqual(snapshot(self.home), before)

    def test_incompatible_bundle(self):
        doc = plistlib.loads(self.plist.read_bytes())
        doc['CFBundleVersion'] = 'future version'
        self.plist.write_bytes(plistlib.dumps(doc))
        self.cmd(ok=False)
        self.assertFalse(self.dest.exists())

    def test_upgrade_transaction_with_client_reset(self):
        self.cmd()
        self.config.write_bytes(fixture())
        before = snapshot(self.dest)
        self.cmd(exe=self.v2, ok=False, FIXTURE_INTERRUPT="1")
        self.assertEqual(snapshot(self.dest), before)
        self.assertEqual(self.config.read_bytes(), fixture())

    def test_production_rejects_test_root(self):
        self.cmd(exe=self.dist, ok=False)
        self.assertNotIn(b'fixture-marker', self.dist.read_bytes())
        self.assertFalse(self.managed.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
