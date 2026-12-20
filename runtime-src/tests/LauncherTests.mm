// Local fixtures only. Neither the launcher entry point nor Steam is run.
#define PLAYER_LIBRARY_SHA256 "not-a-release"
#define main unusedPlayerEntry
#include "../player/Launcher.mm"
#undef main
#include <cassert>
#include <fstream>

namespace fs = std::filesystem;
using std::string;
using bg3vdf::quote;

static void writeFile(const fs::path &path, const string &data) {
    fs::create_directories(path.parent_path());
    std::ofstream stream(path);
    stream << data;
    stream.close();
    assert(stream);
}

static bool matchesTarget(const fs::path &app, std::vector<string> args, bool expectedResume) {
    std::vector<char *> argv;
    for (string &part : args) argv.push_back(part.data());
    bool resume = !expectedResume;
    NSString *bundle = @(app.c_str());
    NSString *exe = [bundle stringByAppendingPathComponent:@"Contents/MacOS/Baldur's Gate 3"];
    return steamTarget(int(argv.size()), argv.data(), 1, bundle, exe, resume) && resume == expectedResume;
}

template <typename F> static void expectRefusal(F task) {
    bool refused = false;
    try { task(); } catch (const std::runtime_error &) { refused = true; }
    assert(refused);
}

static void testLibrary(const fs::path &temp) {
    const auto steam = temp / "Steam";
    const auto extra = temp / "测试盘" / "Steam Library";
    const auto app = fs::path("steamapps/common/Baldurs Gate 3/Baldur's Gate 3.app");
    const auto manifest = fs::path("steamapps/appmanifest_1086940.acf");
    const auto list = steam / "steamapps/libraryfolders.vdf";
    const string identity = R"("AppState" { "appid" "1086940" "installdir" "Baldurs Gate 3" })";
    auto locate = [&] { return playerSteam::locate(steam); };
    expectRefusal(locate);
    writeFile(steam / manifest, identity);
    assert(locate() == steam / app);
    writeFile(extra / manifest, identity);
    writeFile(list, R"("libraryfolders" { "1" { "path" )" + quote(extra.string()) + " } }");
    expectRefusal(locate); // ambiguous installation
    fs::remove(steam / manifest);
    assert(locate() == extra / app);
    writeFile(list, R"("LibraryFolders" { "1" )" + quote(extra.string()) + " }");
    assert(locate() == extra / app); // legacy scalar entry
    writeFile(extra / manifest, R"("AppState" { "appid" "1" "installdir" "Baldurs Gate 3" })");
    expectRefusal(locate);
    writeFile(extra / manifest, R"("AppState" { "appid" "1086940" "installdir" "../elsewhere" })");
    expectRefusal(locate);
    writeFile(extra / manifest, identity);
    writeFile(list, R"("LibraryFolders" { "1" "relative" })");
    expectRefusal(locate);
    fs::remove(list);
    writeFile(steam / "config/libraryfolders.vdf", R"("libraryfolders" { "1" )" + quote(extra.string()) + " }");
    assert(locate() == extra / app);
    fs::rename(extra / manifest, temp / "target");
    fs::create_symlink(temp / "target", extra / manifest);
    expectRefusal(locate);
}

static void testArguments(const fs::path &temp) {
    const auto app = temp / "Game Library" / "Baldur's Gate 3.app";
    const string bundle = app.string(), exe = bundle + "/Contents/MacOS/Baldur's Gate 3";
    assert(matchesTarget(app, {"--steam", bundle, "-NoLauncher", "YES"}, false));
    assert(matchesTarget(app, {"--steam", exe, "-NoLauncher", "YES", "-continueGame"}, true));
    const auto cut = bundle.find_last_of(' ');
    assert(matchesTarget(app, {"--steam", bundle.substr(0, cut), bundle.substr(cut + 1), "-NoLauncher", "YES"}, false));
    assert(!matchesTarget(app, {"--steam", "-NoLauncher", "YES"}, false));
    assert(!matchesTarget(app, {"--steam", exe + ".bak", "-NoLauncher", "YES"}, false));
    assert(!matchesTarget(app, {"--steam", bundle, "-NoLauncher", "NO"}, false));
    assert(!matchesTarget(app, {"--steam", exe, "-NoLauncher", "YES", "-other"}, false));
    assert(!matchesTarget(app, {"--steam", exe, "-NoLauncher", "YES", "-other", "-continueGame"}, true));
}

static void testSettings(const fs::path &home) {
    const auto path = home / "Documents/Larian Studios/Baldur's Gate 3/graphicSettings.lsx";
    auto entry = [](const string &key, const string &value) {
        return "<node id='ConfigEntry'><attribute id='MapKey' value='" + key +
               "'/><attribute id='Value' value='" + value + "'/></node>";
    };
    auto valid = [&](const string &fields) {
        writeFile(path, "<save><region id='Config'><node id='root'><children>" + fields +
                        "</children></node></region></save>");
        return readSharpening(@(home.c_str()));
    };
    const string off = entry("CASEnabled", "0"), zero = entry("CASSharpness", "0.0");
    assert(!readSharpening(@(home.c_str())));
    assert(valid(off + zero));
    assert(valid(off + zero + entry("UpscaleSharpness", "0")));
    assert(!valid(off));
    assert(!valid(zero));
    assert(!valid(off + zero + zero));
    assert(!valid(entry("CASEnabled", "1") + zero));
    assert(!valid(off + entry("CASSharpness", "0.5")));
    assert(!valid(off + zero + entry("UpscaleSharpness", "0.1")));
    assert(!valid(off + zero + entry("UpscaleSharpness", "NaN")));
    assert(!valid(off + zero + entry("UpscaleSharpness", "1e-1000")));
    assert(!valid(off + zero + entry("UpscaleSharpness", "0junk")));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        auto root = fs::canonical(argv[1]) / "fixtures";
        assert(fs::create_directory(root));
        testLibrary(root);
        testArguments(root);
        testSettings(root);
        puts("Steam library, launch option and sharpening checks passed.");
        return 0;
    }
}
