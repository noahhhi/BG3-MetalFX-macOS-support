// Per-user Steam integration for Baldur's Gate 3. No sudo, game bundle edits,
// script evaluation, game launches, or changes to the player's save data.
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <copyfile.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <map>
#include <optional>
#include "../runtime-src/player/SteamPaths.h"

namespace {
namespace fs = std::filesystem;
using namespace std::string_literals;
using std::string;

constexpr const char *program = "bg3-metalfx";
constexpr const char *library = "libBG3Temporal.dylib";
constexpr const char *license = "LICENSE-bg3mfx.txt";
constexpr const char *receipt = "installation.json";
constexpr const char *game = "Baldur's Gate 3";
constexpr const char *version = "4.1.1.7854485";
constexpr const char *gameSHA =
#ifdef BG3_INSTALLER_TESTING
    BG3_TEST_SHA;
#else
    "043b073a3586bbf806da0dc2bee53a582f8c18306dedbba1221a14eef836cd59";
#endif
using Digests = std::map<string, string>;
const Digests release = {
    {program, BG3_LAUNCHER_SHA256}, {library, BG3_LIBRARY_SHA256}, {license, BG3_LICENSE_SHA256}};

void require(bool ok, const char *message) {
    if (!ok)
        throw std::runtime_error(message);
}

struct FD {
    int value;
    explicit FD(int fd) : value(fd) { require(fd >= 0, "Cannot open file or directory."); }
    FD(const FD &) = delete;
    FD &operator=(const FD &) = delete;
    ~FD() { close(value); }
};

bool present(const fs::path &p) {
    struct stat st{};
    if (!lstat(p.c_str(), &st))
        return true;
    require(errno == ENOENT, "Cannot check path.");
    return false;
}

void canonicalOnly(const fs::path &p) {
    require(p.is_absolute() && fs::canonical(p) == p, "Refusing a redirected path.");
}

void directory(const fs::path &p, bool create = false, bool confidential = false) {
    if (create && !present(p))
        require(mkdir(p.c_str(), 0700) == 0, "Cannot create private directory.");
    canonicalOnly(p);
    struct stat st{};
    require(lstat(p.c_str(), &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid() &&
                !(st.st_mode & (confidential ? 0077 : 0022)),
            "Unexpected directory ownership or permissions.");
}

struct stat regular(const fs::path &p, bool owned = true) {
    canonicalOnly(p);
    struct stat st{};
    require(lstat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode) &&
                (!owned || (st.st_uid == getuid() && st.st_nlink == 1)),
            "Expected a regular, unlinked file.");
    return st;
}

bool unchanged(const struct stat &a, const struct stat &b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
           a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec &&
           a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}

string hex(const unsigned char *bytes) {
    char out[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        snprintf(out + i * 2, 3, "%02x", bytes[i]);
    return out;
}

bool digestString(const string &value) {
    return value.size() == 64 && value.find_first_not_of("abcdef0123456789") == string::npos;
}

string digest(const string &bytes) {
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), out);
    return hex(out);
}

string readOrHash(const fs::path &path, bool hash, bool owned) {
    auto before = regular(path, owned);
    require(hash || before.st_size <= 32 * 1024 * 1024, "Settings file too large.");
    FD f(open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC));
    struct stat st{};
    require(!fstat(f.value, &st) && unchanged(st, before), "File changed on open.");
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    std::array<unsigned char, 65536> buf;
    string bytes;
    off_t total = 0;
    for (;;) {
        ssize_t n = read(f.value, buf.data(), buf.size());
        if (n < 0 && errno == EINTR)
            continue;
        if (!n)
            break;
        require(n > 0 && total + n <= before.st_size, "File changed during read.");
        total += n;
        if (hash)
            CC_SHA256_Update(&context, buf.data(), static_cast<CC_LONG>(n));
        else
            bytes.append(reinterpret_cast<const char *>(buf.data()), n);
    }
    require(total == before.st_size && unchanged(before, regular(path, owned)), "Unstable file.");
    if (!hash)
        return bytes;
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(out, &context);
    return hex(out);
}

string fileHash(const fs::path &path, bool owned = true) { return readOrHash(path, true, owned); }
string text(const fs::path &path, bool owned = true) { return readOrHash(path, false, owned); }

void writeFile(const fs::path &p, const string &data, bool create = true) {
    FD f(open(p.c_str(),
              O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT | O_EXCL : O_TRUNC),
              0600));
    for (size_t offset = 0; offset < data.size();) {
        ssize_t n = write(f.value, data.data() + offset, data.size() - offset);
        if (n < 0 && errno == EINTR)
            continue;
        require(n > 0, "Write failed.");
        offset += n;
    }
    require(!fsync(f.value) && text(p) == data, "File verification failed.");
}

void move(const fs::path &a, const fs::path &b, bool exchange = false) {
    require(renamex_np(a.c_str(), b.c_str(), exchange ? RENAME_SWAP : RENAME_EXCL) == 0,
            "Atomic move failed. Use an APFS volume.");
}

struct Temp {
    fs::path root;
    bool keep = false;
    explicit Temp(const fs::path &dir) {
        string path = (dir / ".bg3mf-XXXXXXXX").string();
        require(mkdtemp(path.data()) != nullptr, "Cannot create staging directory.");
        root = path;
    }
    Temp(const Temp &) = delete;
    ~Temp() {
        if (!keep) {
            std::error_code error;
            fs::remove_all(root, error);
        }
    }
};

void stopped() {
#ifdef BG3_INSTALLER_TESTING
    require(!getenv("FIXTURE_RUNNING"), "Quit Steam and BG3 first.");
#else
    int n = proc_listpids(PROC_UID_ONLY, getuid(), nullptr, 0);
    require(n > 0, "Cannot check Steam process state.");
    std::vector<pid_t> list(n / sizeof(pid_t) + 128);
    int capacity = static_cast<int>(list.size() * sizeof(pid_t));
    n = proc_listpids(PROC_UID_ONLY, getuid(), list.data(), capacity);
    require(n > 0 && n < capacity, "Cannot check Steam process state.");
    for (int i = 0; i < n / static_cast<int>(sizeof(pid_t)); i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (list[i] <= 0 || proc_pidpath(list[i], path, sizeof(path)) <= 0)
            continue;
        auto name = fs::path(path).filename();
        require(name != "steam_osx" && name != game && name != program &&
                    name != "bg3mf_steam_launcher",
                "Quit Steam and Baldur's Gate 3 completely, then try again.");
    }
#endif
}

bool numeric(const string &s) {
    return !s.empty() && s.find_first_not_of("0123456789") == string::npos;
}

const bg3vdf::Node *section(const bg3vdf::Node &root, const string &name) {
    auto p = root.find(name);
    require(!p || p->group, "Expected a Steam VDF object.");
    return p;
}

fs::path locateGame(const fs::path &steam) {
    auto app = playerSteam::locate(steam);
    auto plist = app / "Contents/Info.plist", binary = app / "Contents/MacOS" / game;
    regular(plist, false);
    auto info = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:@(plist.c_str())]
                                                    error:nil];
    require([info[@"CFBundleIdentifier"] isEqual:@"com.larian.bg3"] &&
                [info[@"CFBundleExecutable"] isEqual:@(game)] &&
                [info[@"CFBundleVersion"] isEqual:@(version)] && access(binary.c_str(), X_OK) == 0 &&
                fileHash(binary, false) == gameSHA,
            "Unsupported game version or executable. This release requires the original 4.1.1.7854485 "
            "Steam build.");
    return app;
}

void preflight(const fs::path &runtime, const fs::path &app, bool resume) {
    const auto exe = runtime / program;
    require(access(exe.c_str(), X_OK) == 0, "The bundled launcher is not executable.");
    const char *args[] = {exe.c_str(),
                          "--dry-run",
                          "--steam",
                          app.c_str(),
                          "-NoLauncher",
                          "YES",
                          resume ? "-continueGame" : nullptr,
                          nullptr};
    pid_t child = fork();
    require(child >= 0, "Cannot start launcher checks.");
    if (!child) {
        execv(args[0], const_cast<char *const *>(args));
        _exit(127);
    }
    int status = 0;
    pid_t result;
    do {
        result = waitpid(child, &status, 0);
    } while (result < 0 && errno == EINTR);
    require(
        result == child && WIFEXITED(status) && WEXITSTATUS(status) == 0,
        "Launcher preflight failed. Check system requirements, game files and sharpening settings.");
}

struct Options {
    bool found = false;
    size_t open = 0, key = 0, start = 0, end = 0;
    std::optional<string> value;
};

Options options(const string &bytes) {
    const auto root = bg3vdf::parse(bytes);
    const auto *node = &root;
    for (const char *key : {"UserLocalConfigStore", "Software", "Valve", "Steam", "apps", "1086940"}) {
        node = section(*node, key);
        if (!node)
            return {};
    }
    Options o;
    o.found = true;
    o.open = node->data + 1;
    auto *leaf = node->find("LaunchOptions");
    if (leaf) {
        require(!leaf->group, "Invalid LaunchOptions value.");
        o.key = leaf->begin;
        o.start = leaf->data;
        o.end = leaf->end;
        o.value = leaf->value;
    }
    return o;
}

fs::path accountConfig(const fs::path &steam, const string &account) {
    std::vector<fs::path> matches;
    auto users = steam / "userdata";
    directory(users);
    for (const auto &entry : fs::directory_iterator(users)) {
        const auto &user = entry.path();
        if (!numeric(user.filename().string()))
            continue;
        if (!account.empty() && digest(user.filename().string()) != account)
            continue;
        auto config = user / "config/localconfig.vdf";
        if (!present(config))
            continue;
        directory(config.parent_path());
        if (options(text(config)).found)
            matches.push_back(config);
    }
    require(matches.size() == 1,
            "Need exactly one eligible Steam account. Launch BG3 once, then quit the game and Steam.");
    return matches.front();
}

string launchLine(const fs::path &dest, const Options &original) {
    const string binary = (dest / program).string();
    require(binary.find_first_of("\"\\\n\r$%\x60:") == string::npos,
            "Unsupported path to the Steam launcher.");
    const string old = original.value.value_or("");
    require(old.empty() || old == "-NoLauncher YES" || old == "-NoLauncher YES -continueGame",
            "Custom BG3 launch options detected. Save and clear them first. Other wrappers cannot be "
            "combined.");
    return bg3vdf::quote(binary) + " --steam %command% " + (old.empty() ? "-NoLauncher YES" : old);
}

string inserted(const string &key, const string &bytes) {
    const char *newline = bytes.find("\r\n") != string::npos ? "\r\n" : "\n";
    return newline + "\t\t\t\t\t\t\t\"LaunchOptions\"\t\t"s + bg3vdf::quote(key);
}

string edit(const string &current, const string &backup, const string &wrapper, bool uninstall) {
    const auto old = options(backup), now = options(current);
    require(old.found && now.found, "Missing BG3 configuration.");
    const bool reset = now.value == old.value || !now.value || now.value->empty();
    require(reset || now.value == wrapper, "BG3 LaunchOptions changed. Remove the custom wrapper or "
                                           "restore the previous value before retrying.");
    if ((uninstall && reset) || (!uninstall && now.value == wrapper))
        return current;
    string next = current;
    if (!uninstall && !now.value) {
        next.insert(now.open, inserted(wrapper, current));
    } else if (uninstall && !old.value) {
        const auto added = inserted(wrapper, current);
        if (current.compare(now.open, added.size(), added) == 0)
            next.erase(now.open, added.size());
        else
            next.erase(now.key, now.end - now.key);
    } else {
        const string value =
            uninstall ? backup.substr(old.start, old.end - old.start) : bg3vdf::quote(wrapper);
        next.replace(now.start, now.end - now.start, value);
    }
    const auto check = options(next);
    require(check.found && check.value == (uninstall ? old.value : std::optional<string>(wrapper)),
            "Updated launch options did not round-trip.");
    return next;
}

// Persist verified, owner-only snapshots. The original is used solely to
// recover this title's option. Never write a stale full VDF over the latest.
void preserve(const fs::path &backups, const string &bytes) {
    directory(backups, true, true);
    auto dest = backups / (digest(bytes) + ".vdf");
    if (!present(dest)) {
        Temp staging(backups);
        auto file = staging.root / "snapshot";
        writeFile(file, bytes);
        move(file, dest);
    }
    require(!(regular(dest).st_mode & 0077) && text(dest) == bytes, "Backup validation failed.");
}

void writeOptions(const fs::path &p, const string &before, const string &next) {
    if (before == next) {
        stopped();
        require(text(p) == before, "Steam settings changed during installation.");
        return;
    }
    auto st = regular(p);
    require((st.st_mode & 07000) == 0, "Unsupported Steam file mode.");
    Temp tx(p.parent_path());
    auto tmp = tx.root / "staged";
    require(copyfile(p.c_str(), tmp.c_str(), nullptr,
                     COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW) == 0 &&
                text(tmp) == before,
            "Unable to stage the current Steam configuration.");
    writeFile(tmp, next, false);
    require(chmod(tmp.c_str(), st.st_mode & 0777) == 0,
            "Cannot preserve Steam configuration permissions.");
    auto newStat = regular(tmp);
    require(newStat.st_mode == st.st_mode && unchanged(st, regular(p)) && text(p) == before,
            "Steam settings changed while preparing the edit.");
    stopped();
    move(tmp, p, true);
    try {
#ifdef BG3_INSTALLER_TESTING
        require(!getenv("FIXTURE_INTERRUPT"), "Simulated failure after exchange.");
#endif
        stopped();
        require(regular(tmp).st_ino == st.st_ino && regular(p).st_ino == newStat.st_ino &&
                    text(tmp) == before && text(p) == next,
                "Steam settings changed during exchange.");
    } catch (...) {
        tx.keep = true;
        if (regular(p).st_ino == newStat.st_ino && text(p) == next &&
            regular(tmp).st_ino == st.st_ino) {
            move(tmp, p, true);
            tx.keep = false;
        }
        throw;
    }
}

struct State {
    string account, original;
    Digests files;
};

string encode(const State &state) {
    NSMutableDictionary *files = [NSMutableDictionary new];
    for (const auto &[name, hash] : state.files)
        files[@(name.c_str())] = @(hash.c_str());
    NSDictionary *record = @{
        @"format" : @"BG3MetalFX-SteamPlayer-v1",
        @"account" : @(state.account.c_str()),
        @"original" : @(state.original.c_str()),
        @"files" : files
    };
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:record
                                                    options:NSJSONWritingSortedKeys
                                                      error:nil];
    require(bytes != nil, "Cannot encode the installation receipt.");
    return string(static_cast<const char *>(bytes.bytes), bytes.length);
}

State decode(const fs::path &dest) {
    directory(dest, false, true);
    require(present(dest / receipt),
            "Unmanaged SteamPlayer installation. Use its original rollback first.");
    string raw = text(dest / receipt);
    NSData *bytes = [NSData dataWithBytes:raw.data() length:raw.size()];
    id record = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    require([record isKindOfClass:NSDictionary.class] &&
                [record[@"format"] isEqual:@"BG3MetalFX-SteamPlayer-v1"] &&
                [record[@"files"] isKindOfClass:NSDictionary.class],
            "Unexpected installation receipt.");
    auto hash = [](id key) {
        require([key isKindOfClass:NSString.class] && [key length] == 64, "Invalid receipt field.");
        string result = [key UTF8String];
        require(digestString(result), "Invalid receipt digest.");
        return result;
    };
    State state{hash(record[@"account"]), hash(record[@"original"]), {}};
    for (const auto &item : release)
        state.files[item.first] = hash(record[@"files"][@(item.first.c_str())]);
    require(encode(state) == raw, "Noncanonical installation receipt.");
    return state;
}

bool verify(const fs::path &dir, const Digests &expected, bool managed) {
    directory(dir, false, managed);
    bool complete = true;
    for (const auto &entry : fs::directory_iterator(dir)) {
        const auto name = entry.path().filename().string();
        require(expected.count(name) || (managed && name == receipt),
                "Unexpected file in the runtime directory. No third-party files will be replaced.");
    }
    for (const auto &[name, hash] : expected) {
        if (managed && !present(dir / name)) {
            complete = false;
            continue;
        }
        require(digestString(hash) && fileHash(dir / name) == hash,
                "Runtime hash mismatch. Check the download or move modified files aside.");
    }
    return complete;
}

void stage(const fs::path &source, const fs::path &dest, const State &state) {
    directory(dest, true, true);
    for (const auto &[name, hash] : state.files) {
        const auto target = dest / name;
        require(copyfile((source / name).c_str(), target.c_str(), nullptr,
                         COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_EXCL | COPYFILE_NOFOLLOW) == 0 &&
                    chmod(target.c_str(), name == program ? 0700 : 0600) == 0 &&
                    fileHash(target) == hash,
                "Failed to stage the runtime.");
    }
    writeFile(dest / receipt, encode(state));
    require(verify(dest, state.files, true) && encode(decode(dest)) == encode(state),
            "Staged runtime is incomplete.");
}

void run(const string &action, const fs::path &home, const fs::path &runtime) {
    const bool remove = action == "uninstall", status = action == "status";
    require(remove || status || action == "install", "Usage: bg3-installer install|uninstall|status");
    auto support = home / "Library/Application Support";
    auto steam = support / "Steam", root = support / "BG3MetalFX", dest = root / "SteamPlayer",
         backups = root / "SteamBackups";
    directory(support);
    if (!status)
        stopped();
    // Serialize before inspecting or publishing our runtime. Lock the parent
    // even on first use, without creating a persistent lock file.
    FD lock(open(support.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    require(!flock(lock.value, LOCK_EX | LOCK_NB), "Another installation is running.");
    const bool installed = present(dest);
    if (!installed && (remove || status)) {
        puts("No managed installation.");
        return;
    }
    State previous;
    bool complete = false;
    if (installed) {
        directory(root);
        previous = decode(dest);
        complete = verify(dest, previous.files, true);
        directory(backups, false, true);
    }
    const auto config = accountConfig(steam, previous.account);
    const auto current = text(config);
    const auto original = installed ? text(backups / (previous.original + ".vdf")) : current;
    require(!installed || previous.original == digest(original),
            "Original Steam backup hash mismatch.");
    const auto old = options(original);
    const auto wrapper = launchLine(dest, old);
    const auto next = edit(current, original, wrapper, remove);
    const State wanted{digest(config.parent_path().parent_path().filename().string()), digest(original),
                       release};
    const bool upgrade =
        !installed || !complete || previous.files != release || access((dest / program).c_str(), X_OK);
    if (status) {
        require(complete && next == current && access((dest / program).c_str(), X_OK) == 0,
                "Installation needs repair.");
        puts("Managed runtime and Steam option verified.");
        return;
    }
    if (!remove) {
        require(!present(home / "Documents/Larian Studios/Baldur's Gate 3/Mods/BG3MetalFX.pak"),
                "An older BG3MetalFX.pak is installed. Use its original uninstaller first.");
        verify(runtime, release, false);
        auto app = locateGame(steam);
        preflight(runtime, app, old.value == "-NoLauncher YES -continueGame");
        if (!upgrade && next == current) {
            puts("Already installed and verified.");
            return;
        }
    }
    stopped();
    directory(root, true);
    preserve(backups, current);
    Temp staging(root);
    auto staged = staging.root / "SteamPlayer";
    if (!remove && upgrade)
        stage(runtime, staged, wanted);
#ifdef BG3_INSTALLER_TESTING
    if (getenv("FIXTURE_EDIT"))
        writeFile(config, current + "\n// concurrent client update", false);
#endif
    require(text(config) == current, "Steam changed the launch configuration.");
    if (installed) {
        require(encode(decode(dest)) == encode(previous) &&
                    verify(dest, previous.files, true) == complete,
                "The installation changed while staging.");
    }
    stopped();
    if (remove) {
        // A crash between these steps leaves an inert managed directory.
        // A second uninstall completes the move without replaying an old VDF.
        writeOptions(config, current, next);
        try {
            stopped();
            move(dest, staged);
            staging.keep = true;
            try {
                require(encode(decode(staged)) == encode(previous) &&
                            verify(staged, previous.files, true) == complete,
                        "Files changed during removal.");
                stopped();
                require(text(config) == next, "Steam settings changed during removal.");
            } catch (...) {
                move(staged, dest);
                throw;
            }
            staging.keep = false;
        } catch (...) {
            if (present(dest) && text(config) == next)
                writeOptions(config, next, current);
            throw;
        }
        puts("Removed BG3 MetalFX. Original Steam launch settings restored where still managed.");
    } else {
        // Publish a verified runtime before enabling its Steam launch option.
        // If interrupted after the first move, the next install can finish it.
        if (upgrade) {
            move(staged, dest, installed);
            staging.keep = true;
        }
        try {
            if (upgrade && installed)
                require(encode(decode(staged)) == encode(previous) &&
                            verify(staged, previous.files, true) == complete,
                        "Files changed during replacement.");
            require(encode(decode(dest)) == encode(wanted) && verify(dest, release, true),
                    "Unable to verify the published runtime.");
            writeOptions(config, current, next);
        } catch (...) {
            if (upgrade && encode(decode(dest)) == encode(wanted) && verify(dest, release, true)) {
                // Leave an intact runtime if a concurrent writer activated it.
                if (installed || options(text(config)).value != wrapper) {
                    move(dest, staged, installed);
                    staging.keep = false;
                }
            }
            throw;
        }
        staging.keep = false;
        puts("Installed BG3 MetalFX. Start Baldur's Gate 3 from Steam.");
    }
    puts("Verified backups: ~/Library/Application Support/BG3MetalFX/SteamBackups");
}
} // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            umask(0077);
            require(getuid() != 0 && geteuid() == getuid(),
                    "Run as your normal macOS account, without sudo.");
            char image[PATH_MAX];
            uint32_t capacity = sizeof(image);
            require(_NSGetExecutablePath(image, &capacity) == 0, "Cannot locate the installer.");
            auto runtime = fs::canonical(image).parent_path() / "runtime";
#ifdef BG3_INSTALLER_TESTING
            require(argc == 3, "Expected a synthetic test home.");
            auto home = fs::canonical(argv[2]);
            require(home.filename() == ".bg3-fixture" && text(home / "fixture-marker") == "test-only",
                    "Invalid fixture.");
#else
            require(argc == 2, "Usage: bg3-installer install|uninstall|status");
            int translated = 0;
            size_t size = sizeof(translated);
            require(!sysctlbyname("sysctl.proc_translated", &translated, &size, nullptr, 0) &&
                        !translated,
                    "Use a native Apple Silicon terminal.");
            if (@available(macOS 26, *)) {
            } else {
                throw std::runtime_error("macOS 26 or later required.");
            }
            auto *account = getpwuid(getuid());
            require(account && account->pw_dir &&
                        [NSHomeDirectory() isEqualToString:@(account->pw_dir)],
                    "Unexpected home directory.");
            fs::path home = account->pw_dir;
#endif
            run(argv[1], home, runtime);
            return 0;
        } catch (const fs::filesystem_error &) {
            fputs("BG3 MetalFX: Cannot read the expected local files. Check Steam installation and "
                  "permissions.\n",
                  stderr);
        } catch (const std::exception &e) {
            fprintf(stderr, "BG3 MetalFX: %s\n", e.what());
        }
    }
    return 1;
}
