#pragma once

// Steam's text KeyValues files. Keep byte offsets to change one value without
// normalizing line endings, comments, Unicode or any other game's settings.
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace bg3vdf {
inline bool equal(const std::string &a, const std::string &b) {
    auto lower = [](unsigned char c) { return c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : int(c); };
    if (a.size() != b.size())
        return false;
    for (size_t i = 0; i < a.size(); ++i)
        if (lower(a[i]) != lower(b[i]))
            return false;
    return true;
}

struct Node {
    std::string name, value;
    bool group = false;
    std::vector<Node> children;
    size_t begin = 0, data = 0, end = 0; // key start, value start and one past its end

    const Node *find(const std::string &key) const {
        if (!group)
            throw std::runtime_error("Expected a Steam settings section.");
        const Node *result = nullptr;
        for (const auto &entry : children) {
            if (!equal(entry.name, key))
                continue;
            if (result)
                throw std::runtime_error("Duplicate entry in Steam settings.");
            result = &entry;
        }
        return result;
    }
};

inline std::string quote(const std::string &text) {
    std::string out(1, '"');
    for (char c : text) {
        if (c == '"' || c == '\\')
            out += '\\';
        if (static_cast<unsigned char>(c) < 32)
            throw std::runtime_error("Unsafe launch option.");
        out += c;
    }
    out += '"';
    return out;
}

inline Node parse(const std::string &input) {
    struct Parser {
        const std::string &s;
        size_t pos = 0, count = 0;
        static void check(bool ok) {
            if (!ok)
                throw std::runtime_error("Unsupported or malformed Steam VDF.");
        }
        void skip() {
            for (;;) {
                pos = s.find_first_not_of(" \t\r\n\v\f", pos);
                if (pos == std::string::npos) {
                    pos = s.size();
                    return;
                }
                if (s.compare(pos, 2, "//") != 0)
                    return;
                pos = s.find_first_of("\r\n", pos);
                if (pos == std::string::npos) {
                    pos = s.size();
                    return;
                }
            }
        }
        std::string token() {
            check(pos < s.size() && s[pos++] == '"');
            std::string value;
            while (pos < s.size()) {
                char c = s[pos++];
                if (c == '"')
                    return value;
                if (c == '\\') {
                    check(pos < s.size());
                    c = s[pos++];
                    switch (c) {
                    case 'n':
                        c = '\n';
                        break;
                    case 'r':
                        c = '\r';
                        break;
                    case 't':
                        c = '\t';
                        break;
                    case '"':
                    case '\\':
                        break;
                    default:
                        value += '\\';
                        break;
                    }
                }
                value += c;
            }
            throw std::runtime_error("Unterminated Steam VDF string.");
        }
        void section(Node &parent, unsigned depth) {
            check(depth <= 128);
            parent.group = true;
            for (;;) {
                skip();
                if (pos == s.size()) {
                    check(depth == 0);
                    return;
                }
                if (s[pos] == '}') {
                    check(depth > 0);
                    ++pos;
                    return;
                }
                check(++count <= 500000);
                Node n;
                n.begin = pos;
                n.name = token();
                skip();
                check(pos < s.size());
                n.data = pos;
                if (s[pos] == '{') {
                    ++pos;
                    section(n, depth + 1);
                } else
                    n.value = token();
                n.end = pos;
                parent.children.push_back(std::move(n));
            }
        }
    };
    Parser::check(!input.empty() && input.size() <= 32 * 1024 * 1024 &&
                  input.find('\0') == std::string::npos);
    Parser p{input};
    if (input.compare(0, 3, "\xef\xbb\xbf") == 0)
        p.pos = 3;
    Node root;
    p.section(root, 0);
    Parser::check(!root.children.empty());
    root.end = input.size();
    return root;
}
} // namespace bg3vdf
