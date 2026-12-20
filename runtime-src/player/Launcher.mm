// One fixed Steam title, one embedded game identity, one adjacent runtime.
// No installer, arbitrary library or game paths, configuration writes, or IPC.
#import <Foundation/Foundation.h>
#import <MetalFX/MetalFX.h>
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <sysexits.h>
#include <cstdio>
#include <cstring>
#include <vector>
#include "common/native/SupportedBuild.h"
#import "../src/SafeScreen.h"
#include "SteamPaths.h"

#ifndef PLAYER_LIBRARY_SHA256
#error Use runtime-src/build.sh to bind this launcher to its runtime
#endif

static int refuse(const char *why) {
    fprintf(stderr, "[BG3 MetalFX] %s\n", why);
    return 1;
}

static bool matches(NSString *file, const char *expected) {
    int fd = open(file.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd == -1)
        return false;
    struct stat st{};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) {
        close(fd);
        return false;
    }
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    std::vector<uint8_t> buffer(1024 * 1024);
    ssize_t n;
    for (;;) {
        n = read(fd, buffer.data(), buffer.size());
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            break;
        CC_SHA256_Update(&ctx, buffer.data(), CC_LONG(n));
    }
    close(fd);
    if (n)
        return false;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (size_t i = 0; i < sizeof digest; ++i)
        snprintf(hex + 2 * i, 3, "%02x", digest[i]);
    return !strcmp(hex, expected);
}

// Read all screens while the launcher still sees the original desktop. An
// active full-screen Space may mask the camera safe area from the game.
static NSString *screenSnapshot() {
    NSArray<NSDictionary *> *screens = safeScreen::preflight();
    if (screens.count == 0 || screens.count > 64)
        return nil;
    const auto primary = CGMainDisplayID();
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:screens.count];
    for (NSDictionary *entry in screens) {
        NSMutableDictionary *row = [entry mutableCopy];
        const auto identifier = [row[@"displayID"] unsignedIntValue];
        row[@"main"] = @(identifier == primary);
        for (NSScreen *screen in NSScreen.screens)
            if (screen.CGDirectDisplayID == identifier) {
                row[@"maximumFPS"] = @(screen.maximumFramesPerSecond);
                break;
            }
        [result addObject:row];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    if (!json.length || json.length > 64 * 1024)
        return nil;
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

static bool idleAndSteamActive(NSString *home) {
    NSString *steam =
        [home stringByAppendingPathComponent:
                  @"Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx"];
    int capacity = proc_listpids(PROC_UID_ONLY, getuid(), nullptr, 0);
    if (capacity <= 0)
        return false;
    std::vector<pid_t> ids(capacity / sizeof(pid_t) + 128);
    int size = int(ids.size() * sizeof(pid_t));
    int count = proc_listpids(PROC_UID_ONLY, getuid(), ids.data(), size);
    if (count <= 0 || count >= size)
        return false;
    bool active = false;
    for (size_t i = 0; i < size_t(count) / sizeof(pid_t); ++i) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (ids[i] <= 0 || proc_pidpath(ids[i], path, sizeof path) <= 0)
            continue;
        NSString *exe = @(path);
        if ([exe hasSuffix:@"/Baldur's Gate 3.app/Contents/MacOS/Baldur's Gate 3"])
            return false;
        if ([exe isEqualToString:steam] ||
            [exe isEqualToString:@"/Applications/Steam.app/Contents/MacOS/steam_osx"])
            active = true;
    }
    return active;
}


// Check all three fields even when the normal temporal path suppresses RCAS.
// The game sometimes omits the disabled UpscaleSharpness key on exit.
// This release also enforces the disabled state in each game view.
// Do not touch the user's saved settings, and still reject malformed values.
static bool noSharpening(NSData *bytes) {
    if (bytes.length == 0 || bytes.length > 1024 * 1024)
        return false;
    NSString *xml = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    if (!xml || [xml containsString:@"<!DOCTYPE"] || [xml containsString:@"<!ENTITY"])
        return false;
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xml
                                            options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    NSArray *entries = [doc nodesForXPath:
        @"/save/region[@id='Config']/node[@id='root']/children/node[@id='ConfigEntry']" error:nil];
    NSSet *keys = [NSSet setWithArray:@[@"CASEnabled", @"CASSharpness", @"UpscaleSharpness"]];
    NSMutableSet *seen = [NSMutableSet set];
    bool valid = true;
    for (NSXMLElement *entry in entries) {
        NSArray *names = [entry nodesForXPath:@"attribute[@id='MapKey']/@value" error:nil];
        if (names.count != 1)
            return false;
        NSString *key = [names.firstObject stringValue];
        if (![keys containsObject:key])
            continue;
        NSArray *values = [entry nodesForXPath:@"attribute[@id='Value']/@value" error:nil];
        if (values.count != 1 || [seen containsObject:key])
            return false;
        [seen addObject:key];
        NSString *raw = [values.firstObject stringValue];
        NSScanner *scan = [NSScanner scannerWithString:raw];
        scan.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        double value = 0;
        if (![scan scanDouble:&value] || !scan.isAtEnd || !std::isfinite(value))
            return false;
        fprintf(stderr, "[BG3 MetalFX] %s=%.9g\n", key.UTF8String, value);
        // scanDouble can underflow a tiny nonzero mantissa to zero.
        NSString *grammar = [key isEqual:@"CASEnabled"] ? @"^[+-]?0+$"
                                                       : @"^[+-]?0+(?:[.]0+)?(?:[eE][+-]?[0-9]+)?$";
        auto range = [raw rangeOfString:grammar options:NSRegularExpressionSearch];
        if (value != 0 || range.location != 0 || range.length != raw.length)
            valid = false;
    }
    if (valid && [seen count]==2 && [seen containsObject:@"CASEnabled"] && [seen containsObject:@"CASSharpness"]) {
        fprintf(stderr,"[BG3 MetalFX] UpscaleSharpness omitted by game. Runtime zero check required.\n");
        return true;
    }
    return valid && [seen isEqualToSet:keys];
}

static bool readSharpening(NSString *home) {
    NSString *path = [home stringByAppendingPathComponent:@"Documents/Larian Studios/Baldur's Gate 3/graphicSettings.lsx"];
    if (!playerSteam::canonical(path.fileSystemRepresentation))
        return false;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return false;
    struct stat st{};
    bool ok = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= 1024 * 1024;
    NSMutableData *data = ok ? [NSMutableData dataWithLength:NSUInteger(st.st_size)] : nil;
    if (ok)
        ok = read(fd, data.mutableBytes, data.length) == st.st_size;
    close(fd);
    return ok && noSharpening(data);
}

// Steam on macOS may give us the bundle path, the executable, or space-
// separated fragments. Accept only the exact expected path and option list.
static bool steamTarget(int argc, char **argv, int first, NSString *app, NSString *game, bool &resume) {
    if (first < 1 || argc - first < 3 || argc - first > 128) return false;
    resume = !strcmp(argv[argc - 1], "-continueGame");
    const int tail = argc - (resume ? 3 : 2);
    if (tail <= first || strcmp(argv[tail], "-NoLauncher") || strcmp(argv[tail + 1], "YES"))
        return false;
    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    for (int i = first; i < tail; ++i) {
        NSString *part = [NSString stringWithUTF8String:argv[i]];
        if (!part.length || part.length >= PATH_MAX) return false;
        [parts addObject:part];
    }
    NSString *path = [parts componentsJoinedByString:@" "];
    return [app isEqualToString:path] || [game isEqualToString:path];
}

static int launch(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--screens-json")) {
        NSString *json = screenSnapshot();
        if (!json) return refuse("Cannot read the current displays.");
        return puts(json.UTF8String) < 0 ? EX_IOERR : 0;
    }
    const bool check = argc >= 2 && !strcmp(argv[1], "--dry-run");
    const int marker = check ? 2 : 1;
    const bool steamArgs = argc > marker && !strcmp(argv[marker], "--steam");
    if (!steamArgs && !(check && argc == marker)) {
        fprintf(stderr, "Usage: bg3-metalfx --dry-run | --screens-json\n"
                        "Start the game from its Steam library entry.\n");
        return EX_USAGE;
    }

    struct passwd *user = getpwuid(getuid());
    if (!user || !getuid() || geteuid() != getuid())
        return refuse("Run from your normal macOS account.");
    NSString *home = @(user->pw_dir);
    if (![NSHomeDirectory() isEqualToString:home])
        return refuse("Unexpected user home. Use a normal Terminal session.");

    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    std::vector<char> exe(size);
    char full[PATH_MAX];
    if (!size || _NSGetExecutablePath(exe.data(), &size) || !realpath(exe.data(), full))
        return refuse("Cannot locate this launcher.");
    NSString *library = [[@(full) stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:@"libBG3Temporal.dylib"];
    if ([library containsString:@":"] || !matches(library, PLAYER_LIBRARY_SHA256))
        return refuse("Missing or modified runtime. Reinstall the complete release.");

    const auto &supported = BG3MFXBuild::Steam_4_1_1_7854485;
    const auto root = playerSteam::locate(std::filesystem::path(user->pw_dir) / "Library/Application Support/Steam");
    NSString *app = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:root.c_str()
                                                                              length:root.native().size()];
    NSString *game = [app stringByAppendingPathComponent:@"Contents/MacOS/Baldur's Gate 3"];
    bool resume = false;
    if (!app || (steamArgs && !steamTarget(argc, argv, marker + 1, app, game, resume)))
        return refuse("Unexpected Steam target or launch options.");

    NSString *path = [app stringByAppendingPathComponent:@"Contents/Info.plist"];
    if (!playerSteam::canonical(path.fileSystemRepresentation) || !playerSteam::canonical(game.fileSystemRepresentation))
        return refuse("Expected an unmodified Steam app in a real library directory.");
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil];
    if (![info[@"CFBundleIdentifier"] isEqual:@"com.larian.bg3"] ||
        ![info[@"CFBundleVersion"] isEqual:@(supported.Version)] ||
        ![info[@"CFBundleExecutable"] isEqual:@"Baldur's Gate 3"] ||
        ![NSFileManager.defaultManager isExecutableFileAtPath:game] || !matches(game, supported.SHA256))
        return refuse("Expected the original 4.1.1.7854485 macOS Steam build. Check for a compatible mod update.");
    if (![MTLFXTemporalScalerDescriptor supportsMetal4FX:MTLCreateSystemDefaultDevice()])
        return refuse("This Mac does not support Metal 4 temporal scaling.");
    if (!readSharpening(home)) {
        fprintf(stderr, "[BG3 MetalFX] Missing, invalid, or nonzero sharpening settings. Launch the original game "
                        "once, set sharpening and upscaling sharpness to zero, turn off CAS, and quit. "
                        "Check CASEnabled and CASSharpness in graphicSettings.lsx. If present, UpscaleSharpness "
                        "must also be zero. No settings changed.\n");
        return EX_CONFIG;
    }
    NSString *screens = screenSnapshot();
    if (!screens) return refuse("Cannot obtain a fresh display snapshot. No game launched.");
    fprintf(stderr, "[BG3 MetalFX] Verified Steam BG3 %s, game and runtime SHA-256, and Metal 4 support.\n",
                    supported.Version);
    if (check) {
        puts("Dry run complete. No game process started.");
        return 0;
    }

    // Prevent competing launchers from starting two game instances. The
    // file descriptor closes at exec without adding files to the game.
    int lock = open(game.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return refuse("Could not reserve this launch.");
    if (!idleAndSteamActive(home)) return refuse("Start Steam and make sure the game is closed.");

    // Do not forward caller-selected loaders, features or alternate homes.
    NSMutableArray<NSString *> *values =
        [NSMutableArray arrayWithObjects:[@"HOME=" stringByAppendingString:home],
                                         [@"BG3_SCREEN_PREFLIGHT=" stringByAppendingString:screens],
                                         [@"DYLD_INSERT_LIBRARIES=" stringByAppendingString:library],
                                         @"SteamAppId=1086940", @"SteamGameId=1086940",
                                         @"BG3MFX_ENABLE=1", @"BG3MFX_FEATURE_PLAYER=1", @"LC_NUMERIC=C",
                                         @"BG3MFX_RENDER_PROFILE=standard", @"BG3MFX_SINGLE_SHADOW=1",
                                         @"PATH=/usr/bin:/bin:/usr/sbin:/sbin", nil];
    for (NSString *name in @[@"LANG", @"USER", @"LOGNAME", @"TMPDIR", @"__CF_USER_TEXT_ENCODING"]) {
        NSString *value = NSProcessInfo.processInfo.environment[name];
        if (value.length) [values addObject:[NSString stringWithFormat:@"%@=%@", name, value]];
    }
    std::vector<char *> env;
    for (NSString *s in values) env.push_back((char *)s.UTF8String);
    env.push_back(nullptr);

    const char *target = game.fileSystemRepresentation;
    char *arguments[] = {(char *)target, (char *)"-NoLauncher", (char *)"YES",
                         (char *)"-HDR", (char *)"YES", resume ? (char *)"-continueGame" : nullptr, nullptr};
    if (chdir(game.stringByDeletingLastPathComponent.fileSystemRepresentation))
        return refuse("Cannot enter the game directory.");
    execve(target, arguments, env.data());
    return refuse("Could not start BG3.");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            return launch(argc, argv);
        } catch (const std::filesystem::filesystem_error &) {
            return refuse("Cannot read Steam libraries. Check connected drives and folder access.");
        } catch (const std::runtime_error &error) {
            return refuse(error.what());
        }
    }
}
