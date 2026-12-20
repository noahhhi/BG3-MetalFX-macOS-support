#pragma once
// Use Steam's own library list. The target argument can confirm a candidate,
// but can never introduce a new directory, application, or executable.
#include "../../installer/SteamVDF.h"
#include <cerrno>
#include <cstdlib>
#include <filesystem>
#include <fcntl.h>
#include <limits.h>
#include <set>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace playerSteam {
namespace fs = std::filesystem;
using bg3vdf::Node;

inline bool canonical(const fs::path &path) {
    char resolved[PATH_MAX];
    return path.is_absolute() && realpath(path.c_str(), resolved) && path == fs::path(resolved);
}

inline Node readVdf(const fs::path &path) {
    if (!playerSteam::canonical(path)) throw std::runtime_error("Noncanonical Steam file.");
    const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) throw std::runtime_error("Cannot open Steam metadata.");
    struct Close {
        int fd;
        ~Close() { close(fd); }
    } guard{fd};
    struct stat st{};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 32 * 1024 * 1024)
        throw std::runtime_error("Invalid size or type for Steam metadata.");
    std::string data(static_cast<size_t>(st.st_size), '\0');
    for (size_t offset = 0; offset < data.size();) {
        ssize_t n = read(fd, data.data() + offset, data.size() - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) throw std::runtime_error("Cannot read Steam metadata.");
        offset += size_t(n);
    }
    return bg3vdf::parse(data);
}

inline const Node &field(const Node &node, const char *key, bool group = false) {
    const Node *child = node.find(key);
    if (!child || child->group != group) throw std::runtime_error("Incomplete Steam metadata.");
    return *child;
}

inline fs::path locate(const fs::path &steam) {
    std::set<fs::path> libraries{steam};
    for (const auto &list : {steam / "steamapps/libraryfolders.vdf", steam / "config/libraryfolders.vdf"}) {
        if (!fs::exists(list)) continue;
        const Node root = readVdf(list);
        for (const Node &item : field(root, "libraryfolders", true).children) {
            if (item.name.empty() || item.name.find_first_not_of("0123456789") != std::string::npos) continue;
            fs::path dir(item.group ? field(item, "path").value : item.value);
            if (!dir.is_absolute()) throw std::runtime_error("Invalid Steam library path.");
            libraries.insert(dir.lexically_normal());
        }
    }
    std::set<fs::path> results;
    for (const auto &lib : libraries) {
        const auto apps = lib / "steamapps";
        const auto manifest = apps / "appmanifest_1086940.acf";
        if (!fs::exists(manifest)) continue;
        const Node root = readVdf(manifest);
        const Node &state = field(root, "AppState", true);
        if (field(state, "appid").value != "1086940" || field(state, "installdir").value != "Baldurs Gate 3")
            throw std::runtime_error("Mismatched Steam manifest for Baldur's Gate 3.");
        results.insert(apps / "common/Baldurs Gate 3/Baldur's Gate 3.app");
    }
    if (results.size() != 1) throw std::runtime_error("Expected one copy of Baldur's Gate 3 in Steam.");
    return *results.begin();
}
} // namespace playerSteam
