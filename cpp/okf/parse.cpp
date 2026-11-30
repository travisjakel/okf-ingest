// Frontmatter parsing + body normalization — mirrors py/okf/okf.py::parse_file.
//
// Parity notes:
// - Lines split like Python splitlines() / R readLines(): EOL stripped
//   (including a trailing newline, and the CR of CRLF), so the body — and
//   therefore content_hash — is byte-identical across bindings.
// - YAML via rapidyaml: scalars are raw text (no implicit typing at parse
//   time), so `timestamp: 2026-06-22T00:00:00Z` stays a verbatim string with
//   no custom-loader work, and `okf_version: 0.1` keeps its "0.1" text.
//   Frontmatter scalars therefore land in JSON as strings (semantically
//   equal, not byte-locked — see docs/ARCHITECTURE.md).
// - OKF v0.3: a leading byte order mark is dropped, an empty block is an empty
//   mapping, and a mapping that repeats a key at any level is refused
//   ("duplicate_key", SPEC 4). rapidyaml keeps both entries of a repeated key,
//   so the parsed tree is walked and the keys of each mapping are compared.
// - Text that is not valid UTF-8 is decoded lossily (U+FFFD), never refused.

#include <mutex>
#include <set>
#include <string>
#include <vector>

#include <ryml.hpp>
#include <ryml_std.hpp>

#include "okf.hpp"
#include "sha1.hpp"

namespace okf {
namespace {

std::vector<std::string> split_lines(const std::string& text) {
    std::vector<std::string> lines;
    std::size_t start = 0;
    while (start <= text.size()) {
        std::size_t nl = text.find('\n', start);
        if (nl == std::string::npos) {
            if (start < text.size()) lines.push_back(text.substr(start));
            break;
        }
        std::string line = text.substr(start, nl - start);
        if (!line.empty() && line.back() == '\r') line.pop_back();
        lines.push_back(std::move(line));
        start = nl + 1;
    }
    return lines;
}

bool is_fence(const std::string& line) {  // ^---\s*$
    if (line.rfind("---", 0) != 0) return false;
    return line.find_first_not_of(" \t\f\v\r", 3) == std::string::npos;
}

bool is_blank(const std::string& line) {
    return line.find_first_not_of(" \t\f\v\r") == std::string::npos;
}

std::string join(const std::vector<std::string>& lines, std::size_t from, std::size_t to) {
    std::string out;
    for (std::size_t i = from; i < to; ++i) {
        if (i > from) out.push_back('\n');
        out += lines[i];
    }
    return out;
}

// rapidyaml aborts on parse errors by default; route errors into exceptions
// once, process-wide.
void install_ryml_error_handler() {
    static std::once_flag flag;
    std::call_once(flag, [] {
        ryml::Callbacks cb = ryml::get_callbacks();
        cb.m_error = [](const char* msg, std::size_t len, ryml::Location, void*) {
            throw std::runtime_error(std::string(msg, len));
        };
        ryml::set_callbacks(cb);
    });
}

std::string text_of(c4::csubstr s) {
    return s.str == nullptr ? std::string() : std::string(s.str, s.len);
}

// True when any mapping in the tree repeats a key. Keys are compared inside
// ONE mapping only: the same key in two different mappings is fine. The
// comparison is on text, after rapidyaml has removed any quotes (`a` and "a"
// collide). Iterative, so a deeply nested block cannot exhaust the stack here.
bool has_duplicate_key(ryml::ConstNodeRef top) {
    std::vector<ryml::ConstNodeRef> todo;
    todo.push_back(top);
    while (!todo.empty()) {
        ryml::ConstNodeRef n = todo.back();
        todo.pop_back();
        const bool is_map = n.is_map();
        if (!is_map && !n.is_seq()) continue;
        std::set<std::string> seen;
        for (ryml::ConstNodeRef ch : n.children()) {
            if (is_map && ch.has_key() && !seen.insert(text_of(ch.key())).second) {
                return true;
            }
            if (ch.is_map() || ch.is_seq()) todo.push_back(ch);
        }
    }
    return false;
}

// A document with no content: nothing at all, only comments, or a bare null.
// PyYAML loads each of these as None, which the reference reads as {}.
bool is_empty_doc(ryml::ConstNodeRef n) {
    if (n.is_map() || n.is_seq()) return false;
    return !n.has_val() || n.val_is_null();
}

json yaml_to_json(ryml::ConstNodeRef n) {
    if (n.is_map()) {
        json obj = json::object();
        for (ryml::ConstNodeRef ch : n.children()) {
            obj[text_of(ch.key())] = yaml_to_json(ch);
        }
        return obj;
    }
    if (n.is_seq()) {
        json arr = json::array();
        for (ryml::ConstNodeRef ch : n.children()) arr.push_back(yaml_to_json(ch));
        return arr;
    }
    if (!n.has_val() || n.val_is_null()) return nullptr;
    return text_of(n.val());
}

}  // namespace

std::string utf8_lossy(const std::string& bytes) {
    static const char kReplacement[] = "\xEF\xBF\xBD";  // U+FFFD
    const std::size_t n = bytes.size();
    std::string out;
    out.reserve(n);
    std::size_t i = 0;
    while (i < n) {
        const unsigned char b = static_cast<unsigned char>(bytes[i]);
        if (b < 0x80) {
            out.push_back(bytes[i]);
            ++i;
            continue;
        }
        // Well-formed UTF-8 (Unicode table 3-7): the lead byte fixes the
        // length and the range of the FIRST continuation byte, which is what
        // excludes overlong forms, surrogates and values above U+10FFFF.
        std::size_t need = 0;
        unsigned char lo = 0x80, hi = 0xBF;
        if (b >= 0xC2 && b <= 0xDF) {
            need = 1;
        } else if (b >= 0xE0 && b <= 0xEF) {
            need = 2;
            if (b == 0xE0) lo = 0xA0;
            if (b == 0xED) hi = 0x9F;
        } else if (b >= 0xF0 && b <= 0xF4) {
            need = 3;
            if (b == 0xF0) lo = 0x90;
            if (b == 0xF4) hi = 0x8F;
        }
        std::size_t j = i + 1;
        bool ok = need > 0;
        for (std::size_t k = 0; ok && k < need; ++k) {
            if (j >= n) {
                ok = false;
                break;
            }
            const unsigned char c = static_cast<unsigned char>(bytes[j]);
            if (c < (k == 0 ? lo : 0x80) || c > (k == 0 ? hi : 0xBF)) {
                ok = false;
                break;
            }
            ++j;
        }
        if (ok) {
            out.append(bytes, i, j - i);
        } else {
            // One replacement for the maximal ill-formed prefix [i, j); the
            // byte at j, if any, starts over.
            out += kReplacement;
        }
        i = j;
    }
    return out;
}

namespace detail {

std::size_t space_len(const std::string& s, std::size_t i) {
    const std::size_t n = s.size();
    if (i >= n) return 0;
    auto at = [&](std::size_t k) { return static_cast<unsigned char>(s[k]); };
    const unsigned char b = at(i);
    if (b == 0x20 || (b >= 0x09 && b <= 0x0D) || (b >= 0x1C && b <= 0x1F)) return 1;
    if (b == 0xC2 && i + 1 < n && (at(i + 1) == 0x85 || at(i + 1) == 0xA0)) return 2;
    if (i + 2 >= n) return 0;
    const unsigned char c = at(i + 1), d = at(i + 2);
    if (b == 0xE1 && c == 0x9A && d == 0x80) return 3;  // U+1680
    if (b == 0xE2 && c == 0x80 &&
        ((d >= 0x80 && d <= 0x8A) || d == 0xA8 || d == 0xA9 || d == 0xAF)) {
        return 3;  // U+2000..U+200A, U+2028, U+2029, U+202F
    }
    if (b == 0xE2 && c == 0x81 && d == 0x9F) return 3;  // U+205F
    if (b == 0xE3 && c == 0x80 && d == 0x80) return 3;  // U+3000
    return 0;
}

std::string strip(const std::string& s) {
    std::size_t a = 0, z = s.size();
    for (std::size_t len = space_len(s, a); len > 0; len = space_len(s, a)) a += len;
    while (z > a) {
        std::size_t len = 0;
        for (std::size_t w = 1; w <= 3 && w <= z - a; ++w) {
            if (space_len(s, z - w) == w) len = w;
        }
        if (len == 0) break;
        z -= len;
    }
    return s.substr(a, z - a);
}

}  // namespace detail

Parsed parse_text(const std::string& text_bytes) {
    install_ryml_error_handler();
    // One file that is not valid UTF-8 must not stop the read of a whole
    // bundle: its bad bytes become U+FFFD and it is read like any other.
    const std::string text = utf8_lossy(text_bytes);
    std::vector<std::string> raw = split_lines(text);
    // A UTF-8 byte order mark is not content. Left in, it hides the opening
    // `---`, so a file with real frontmatter reads as having none.
    if (!raw.empty() && raw[0].compare(0, 3, "\xEF\xBB\xBF") == 0) raw[0].erase(0, 3);
    std::string txt = join(raw, 0, raw.size());
    std::size_t i = 0;
    while (i < raw.size() && is_blank(raw[i])) ++i;
    if (i >= raw.size() || !is_fence(raw[i])) {
        return Parsed{nullptr, txt, std::string("no_frontmatter")};
    }
    std::size_t opn = i, close = raw.size();
    for (std::size_t j = opn + 1; j < raw.size(); ++j) {
        if (is_fence(raw[j])) { close = j; break; }
    }
    if (close == raw.size()) {
        return Parsed{nullptr, txt, std::string("unclosed_frontmatter")};
    }
    std::string fm = join(raw, opn + 1, close);
    std::string body = close + 1 < raw.size() ? join(raw, close + 1, raw.size()) : "";

    // An empty block (an opening `---` directly followed by the closing one,
    // or only blank lines between them) is an empty mapping: no type, so not
    // a concept, and no error. Decided here, without asking the YAML parser.
    bool blank = true;
    for (std::size_t j = opn + 1; j < close; ++j) blank = blank && is_blank(raw[j]);
    if (blank) return Parsed{json::object(), std::move(body), std::nullopt};

    json meta = nullptr;
    const char* err = nullptr;
    try {
        ryml::Tree tree = ryml::parse_in_arena(ryml::to_csubstr(fm));
        ryml::ConstNodeRef root = tree.rootref();
        if (root.is_stream() && root.num_children() > 1) {
            err = "yaml_parse_error";  // more than one YAML document
        } else {
            if (root.is_stream() && root.num_children() == 1) root = root.first_child();
            if (has_duplicate_key(root)) {
                err = "duplicate_key";
            } else if (root.is_map()) {
                meta = yaml_to_json(root);
            } else if (is_empty_doc(root)) {
                meta = json::object();  // only comments, or a bare null
            } else {
                err = "yaml_parse_error";  // a sequence or a scalar
            }
        }
    } catch (const std::exception&) {
        meta = nullptr;
        err = "yaml_parse_error";
    }
    if (err != nullptr || !meta.is_object()) {
        return Parsed{nullptr, std::move(body),
                      std::string(err != nullptr ? err : "yaml_parse_error")};
    }
    return Parsed{std::move(meta), std::move(body), std::nullopt};
}

std::string content_hash(const std::string& body) { return detail::sha1_hex(body); }

}  // namespace okf
