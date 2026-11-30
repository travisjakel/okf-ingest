// Link extraction + resolution — mirrors py/okf/okf.py (extract_links,
// extract_wikilinks, _wiki_index, resolve_wiki, _norm, _is_external, _unquote,
// _target_path, _classify, fm_paths, resolve_path, links). OKF v0.3, SPEC 6.

#include <algorithm>
#include <cctype>
#include <map>
#include <regex>

#include "okf.hpp"

namespace okf {
namespace {

const std::regex& re_link() {
    static const std::regex re(R"(\]\(\s*([^)\s]+))");
    return re;
}
const std::regex& re_wikilink() {
    static const std::regex re(R"(\[\[([^\]]+)\]\])");
    return re;
}
const std::regex& re_scheme() {
    static const std::regex re(R"(^[a-zA-Z][a-zA-Z0-9+.-]*:)");
    return re;
}

std::string lower_ascii(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return s;
}

// Lowercase A-Z only, whatever the C locale says. Unicode case folding
// differs between the five bindings' standard libraries; ASCII folding is the
// part they share.
std::string ascii_lower(std::string s) {
    for (char& ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

std::string trim(const std::string& s) {
    std::size_t a = s.find_first_not_of(" \t\f\v\r\n");
    if (a == std::string::npos) return "";
    std::size_t b = s.find_last_not_of(" \t\f\v\r\n");
    return s.substr(a, b - a + 1);
}

std::string before_hash(const std::string& s) { return s.substr(0, s.find('#')); }

// str(scalar) on a JSON value from frontmatter (scalars are strings already
// under the rapidyaml mapping; keep a fallback for completeness).
std::string json_scalar_str(const json& v) {
    if (v.is_string()) return v.get<std::string>();
    return v.dump();
}

struct WikiIndex {
    // kind order: id, alias, title, stem (resolution precedence)
    std::map<std::string, std::string> maps[4];
};

void wiki_add(std::map<std::string, std::string>& map, std::set<std::string>& amb,
              const std::string& raw_key, const std::string& path) {
    std::string key = lower_ascii(trim(raw_key));
    if (key.empty()) return;
    auto it = map.find(key);
    if (it != map.end() && it->second != path) amb.insert(key);
    map[key] = path;
}

WikiIndex wiki_index(const std::vector<Concept>& concepts) {
    WikiIndex idx;
    std::set<std::string> amb[4];
    for (const Concept& c : concepts) {
        if (c.frontmatter.is_object()) {
            auto id = c.frontmatter.find("id");
            if (id != c.frontmatter.end() && !id->is_null()) {
                wiki_add(idx.maps[0], amb[0], json_scalar_str(*id), c.path);
            }
            auto aliases = c.frontmatter.find("aliases");
            if (aliases != c.frontmatter.end() && aliases->is_array()) {
                for (const json& a : *aliases) {
                    wiki_add(idx.maps[1], amb[1], json_scalar_str(a), c.path);
                }
            }
        }
        if (c.title && !c.title->empty()) wiki_add(idx.maps[2], amb[2], *c.title, c.path);
        std::size_t slash = c.path.rfind('/');
        std::string base = slash == std::string::npos ? c.path : c.path.substr(slash + 1);
        std::size_t dot = base.rfind('.');
        std::string stem = dot == std::string::npos ? base : base.substr(0, dot);
        wiki_add(idx.maps[3], amb[3], stem, c.path);
    }
    for (int k = 0; k < 4; ++k) {
        for (const std::string& key : amb[k]) idx.maps[k].erase(key);
    }
    return idx;
}

std::optional<std::string> resolve_wiki(const std::string& raw, const WikiIndex& idx,
                                        const std::set<std::string>& known) {
    std::string ref = trim(before_hash(raw));
    if (ref.empty()) return std::nullopt;
    if (known.count(ref)) return ref;
    std::string cand = ref.size() >= 3 && ref.compare(ref.size() - 3, 3, ".md") == 0
                           ? ref
                           : ref + ".md";
    if (known.count(cand)) return cand;
    std::string lref = lower_ascii(ref);
    for (int k = 0; k < 4; ++k) {
        auto it = idx.maps[k].find(lref);
        if (it != idx.maps[k].end()) return it->second;
    }
    return std::nullopt;
}

// Normalize a bundle-relative slash path: drop empty/"." segments, apply "..".
// nullopt when ".." climbs out of the bundle root: SPEC 6 calls such a target
// external, and a consumer must not read it from the local file system.
std::optional<std::string> norm(const std::string& p) {
    std::string slashed = p;
    std::replace(slashed.begin(), slashed.end(), '\\', '/');
    std::vector<std::string> out;
    std::size_t start = 0;
    while (start <= slashed.size()) {
        std::size_t sl = slashed.find('/', start);
        std::string seg =
            sl == std::string::npos ? slashed.substr(start) : slashed.substr(start, sl - start);
        if (seg == "..") {
            if (out.empty()) return std::nullopt;
            out.pop_back();
        } else if (!seg.empty() && seg != ".") {
            out.push_back(seg);
        }
        if (sl == std::string::npos) break;
        start = sl + 1;
    }
    std::string joined;
    for (std::size_t i = 0; i < out.size(); ++i) {
        if (i) joined.push_back('/');
        joined += out[i];
    }
    return joined;
}

int hex_val(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

// Percent-decode a URI reference (SPEC 6: targets are RFC 3986 references, so
// `my%20concept.md` names the file `my concept.md`). The decoded bytes are
// read as UTF-8; a `%` not followed by two hex digits is left as written.
std::string unquote(const std::string& t) {
    if (t.find('%') == std::string::npos) return t;
    std::string bytes;
    bytes.reserve(t.size());
    std::size_t i = 0;
    while (i < t.size()) {
        if (t[i] == '%' && i + 2 < t.size() && hex_val(t[i + 1]) >= 0 &&
            hex_val(t[i + 2]) >= 0) {
            bytes.push_back(static_cast<char>(hex_val(t[i + 1]) * 16 + hex_val(t[i + 2])));
            i += 3;
        } else {
            bytes.push_back(t[i]);
            ++i;
        }
    }
    return utf8_lossy(bytes);
}

enum class TargetState { Path, Self, External };

struct TargetPath {
    std::string path;  // meaningful for TargetState::Path; "" is the bundle root
    TargetState state = TargetState::Path;
};

// Where a link target or path field value points, by the one rule of SPEC 6:
// a leading `/` resolves from the bundle root, anything else from the
// directory of the file that contains it. Self for a bare `#fragment`,
// External when the value leaves the bundle root.
TargetPath target_path(const std::string& raw, const std::string& src_rel) {
    std::string t = unquote(before_hash(raw));
    if (t.empty()) return TargetPath{"", TargetState::Self};
    std::string cand;
    if (t[0] == '/') {
        cand = t.substr(1);
    } else {
        std::size_t slash = src_rel.rfind('/');
        cand = slash == std::string::npos ? t : src_rel.substr(0, slash) + "/" + t;
    }
    std::optional<std::string> p = norm(cand);
    if (!p) return TargetPath{"", TargetState::External};
    return TargetPath{*p, TargetState::Path};
}

const char* classify(const std::string& path, const std::set<std::string>& known,
                     const std::set<std::string>& files, const std::set<std::string>& dirs) {
    if (known.count(path)) return "concept";
    if (files.count(path)) return "file";
    if (path.empty() || dirs.count(path)) return "dir";
    return "missing";
}

// A link reference definition, `[label]: target` (CommonMark), i.e. one line
// matching  ^ {0,3}\[([^\]^][^\]]*)\]:[ \t]*<?([^\s<>]+)>?
// The label may not start with `^`: that is a footnote definition (SPEC 5.1),
// not a link. Written out by hand rather than as a std::regex: it runs once
// per body line, and std::regex recurses per repeated character.
// On a match, fills (label as written, target).
bool match_refdef(const std::string& line, std::string& label, std::string& target) {
    const std::size_t n = line.size();
    std::size_t i = 0;
    while (i < 3 && i < n && line[i] == ' ') ++i;
    if (i >= n || line[i] != '[') return false;
    const std::size_t lab0 = i + 1;
    if (lab0 >= n || line[lab0] == ']' || line[lab0] == '^') return false;
    const std::size_t lab1 = line.find(']', lab0);
    if (lab1 == std::string::npos) return false;
    i = lab1 + 1;
    if (i >= n || line[i] != ':') return false;
    ++i;
    while (i < n && (line[i] == ' ' || line[i] == '\t')) ++i;
    // [^\s<>], where \s is the reference's whitespace (detail::space_len).
    // Neither bracket is a target character, so `[x]: <>` defines nothing
    // and `[x]: <a.md>` defines a.md.
    auto target_char = [&](std::size_t k) {
        return k < n && detail::space_len(line, k) == 0 && line[k] != '<' && line[k] != '>';
    };
    if (i < n && line[i] == '<') ++i;  // `<?`
    const std::size_t t0 = i;
    while (target_char(i)) ++i;
    if (i == t0) return false;
    label = line.substr(lab0, lab1 - lab0);
    target = line.substr(t0, i - t0);
    return true;
}

// Each run of space / tab / newline becomes one space.
std::string collapse_ws(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    bool in_run = false;
    for (char ch : s) {
        if (ch == ' ' || ch == '\t' || ch == '\n') {
            if (!in_run) out.push_back(' ');
            in_run = true;
        } else {
            out.push_back(ch);
            in_run = false;
        }
    }
    return out;
}

// Reference labels compare case-insensitively (ASCII) with whitespace
// collapsed and the outer spaces removed.
std::string label_key(const std::string& s) {
    std::string c = collapse_ws(s);
    std::size_t a = c.find_first_not_of(' ');
    if (a == std::string::npos) return "";
    return ascii_lower(c.substr(a, c.find_last_not_of(' ') - a + 1));
}

}  // namespace

// A URI with a scheme, or a network-path reference (`//host/...`), judged
// after cutting the `#fragment`. Such a value produces no link row.
bool is_external(const std::string& raw) {
    std::string t = before_hash(raw);
    return std::regex_search(t, re_scheme()) || t.compare(0, 2, "//") == 0;
}

// Blank out fenced code blocks before extracting references.
//
// Markdown does not linkify fenced content, so neither do we -- but this only
// became consequential with SPEC 10, which makes code in the body the NORMAL
// case for an Attested Computation. Measured on a real runtime: r bundle: R's
// flat[[paste0("knock_on_", src)]] indexing syntax is literally [[...]], so
// three phantom wikilinks came out of one computation. Phantom BROKEN
// references are only noise; the real hazard is a reference in code that
// happens to match a concept, which becomes a silently false edge.
//
// Fenced blocks only. Indented (4-space) blocks are NOT masked -- that is also
// ordinary nested-list continuation. Inline code spans are NOT masked either:
// authors put backticks around a reference for emphasis and mean it, and
// masking spans would have dropped 8 resolving edges in a 219-concept wiki.
//
// Simplified CommonMark, chosen so five bindings implement it identically: a
// line of >=3 backticks or tildes (indented up to 3 spaces) opens; a line of
// >=N of the SAME character with nothing else on it closes. An unclosed fence
// masks to the end of the body.
std::string mask_fences(const std::string& body) {
    std::vector<std::string> out;
    char open_ch = 0;
    std::size_t open_len = 0;
    std::size_t pos = 0;
    while (true) {
        std::size_t nl = body.find('\n', pos);
        std::string line = body.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);

        std::size_t indent = line.find_first_not_of(' ');
        if (indent == std::string::npos) indent = line.size();
        bool handled = false;
        if (indent <= 3 && indent < line.size() &&
            (line[indent] == '`' || line[indent] == '~')) {
            char ch = line[indent];
            std::size_t run = 0;
            while (indent + run < line.size() && line[indent + run] == ch) ++run;
            if (run >= 3) {
                std::string rest = line.substr(indent + run);
                std::string trimmed = trim(rest);
                if (open_ch == 0) {
                    open_ch = ch;
                    open_len = run;
                    out.emplace_back();
                    handled = true;
                } else if (ch == open_ch && run >= open_len && trimmed.empty()) {
                    open_ch = 0;
                    open_len = 0;
                    out.emplace_back();
                    handled = true;
                }
            }
        }
        if (!handled) out.push_back(open_ch != 0 ? std::string() : line);

        if (nl == std::string::npos) break;
        pos = nl + 1;
    }
    std::string joined;
    for (std::size_t i = 0; i < out.size(); ++i) {
        if (i) joined += "\n";
        joined += out[i];
    }
    return joined;
}

// Inline `[text](target)` links in document order, then reference-style links
// (SPEC 6.1: "reference-style links" are links) in definition order.
//
// A reference-style link is counted once per DEFINITION that the body uses,
// not once per use: `[text][label]`, `[label][]` and `[label]` all point at
// the one `[label]: target` line. A definition is used when `[label]` occurs
// anywhere outside the definition lines. The first definition of a label wins.
std::vector<std::string> extract_links(const std::string& body) {
    std::vector<std::string> out;
    const std::string masked = mask_fences(body);
    for (auto it = std::sregex_iterator(masked.begin(), masked.end(), re_link());
         it != std::sregex_iterator(); ++it) {
        out.push_back((*it)[1].str());
    }

    std::vector<std::pair<std::string, std::string>> defs;  // (label key, target)
    std::set<std::string> seen;
    std::string rest;  // every line that is not a definition, joined by "\n"
    bool rest_empty = true;
    std::string label, target;
    std::size_t pos = 0;
    while (true) {
        std::size_t nl = masked.find('\n', pos);
        std::string line =
            masked.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
        if (match_refdef(line, label, target)) {
            std::string key = label_key(label);
            if (!key.empty() && seen.insert(key).second) defs.emplace_back(key, target);
        } else {
            if (!rest_empty) rest.push_back('\n');
            rest += line;
            rest_empty = false;
        }
        if (nl == std::string::npos) break;
        pos = nl + 1;
    }
    if (!defs.empty()) {
        const std::string hay = ascii_lower(collapse_ws(rest));
        for (const auto& d : defs) {
            if (hay.find("[" + d.first + "]") != std::string::npos) out.push_back(d.second);
        }
    }
    return out;
}

std::vector<std::string> extract_wikilinks(const std::string& body) {
    std::vector<std::string> out;
    const std::string masked = mask_fences(body);
    for (auto it = std::sregex_iterator(masked.begin(), masked.end(), re_wikilink());
         it != std::sregex_iterator(); ++it) {
        std::string m = (*it)[1].str();
        out.push_back(trim(m.substr(0, m.find('|'))));
    }
    return out;
}

std::vector<std::pair<std::string, std::string>> fm_paths(const json& fm) {
    std::vector<std::pair<std::string, std::string>> out;
    if (!fm.is_object()) return out;
    auto push = [&out](const char* kind, const json& v) {
        if (v.is_string()) {
            std::string s = v.get<std::string>();
            if (!s.empty()) out.emplace_back(kind, s);
        }
    };
    auto at = [&fm](const char* k) -> json {
        auto it = fm.find(k);
        return it == fm.end() ? json(nullptr) : *it;
    };
    push("resource", at("resource"));
    push("computation", at("computation"));
    json ex = at("executor");
    if (ex.is_object()) push("executor", ex.contains("resource") ? ex["resource"] : json(nullptr));
    json at_ = at("attester");
    if (at_.is_object()) push("attester", at_.contains("resource") ? at_["resource"] : json(nullptr));
    json ss = at("sources");
    if (ss.is_array()) {
        for (const json& s : ss) {
            if (s.is_object() && s.contains("resource")) push("source", s["resource"]);
        }
    } else if (ss.is_object() && ss.contains("resource")) {
        push("source", ss["resource"]);
    }
    // v0.3, SPEC 5.4: the replacement of a deprecated concept is a graph edge.
    push("superseded_by", at("superseded_by"));
    return out;
}

bool is_scope(const std::string& raw) {
    for (unsigned char ch : raw) {
        if (std::isspace(ch)) return true;
    }
    return false;
}

// Resolve a path field. SPEC 6 first: a leading "/" is from the bundle root,
// anything else from the directory of the concept's own file. If that names
// nothing and `fallback` is set, try the bundle root.
//
// The fallback is the v0.2 reading. Upstream's v0.2 reference bundles wrote
// root-relative paths WITHOUT the leading slash (12 of 12 in acme_retail), so
// v0.3 keeps it for a bundle that declares okf_version 0.2 or earlier, or no
// version, and for no other (SPEC 6.2, 12.1).
PathResolution resolve_path(const std::string& raw, const std::string& src_rel,
                            const std::set<std::string>& targets, bool fallback,
                            const std::set<std::string>& dirs) {
    auto found = [&](const std::string& p) {
        return targets.count(p) > 0 || p.empty() || dirs.count(p) > 0;
    };
    TargetPath spec = target_path(raw, src_rel);
    if (spec.state == TargetState::Self) return PathResolution{std::nullopt, ""};
    if (spec.state == TargetState::External) return PathResolution{std::nullopt, "external"};
    if (found(spec.path)) return PathResolution{spec.path, "spec"};
    std::string t = unquote(before_hash(raw));
    if (fallback && !(!t.empty() && t[0] == '/')) {
        std::optional<std::string> root = norm(t);
        if (root && found(*root)) return PathResolution{*root, "root"};
    }
    return PathResolution{std::nullopt, ""};
}

std::optional<std::pair<std::string, std::string>> resolve_path(
    const std::string& raw, const std::string& src_rel, const std::set<std::string>& targets) {
    PathResolution r = resolve_path(raw, src_rel, targets, true, std::set<std::string>());
    if (!r.path) return std::nullopt;
    return std::make_pair(*r.path, r.how);
}

// Three edge sources, in this order: markdown links (inline and
// reference-style), [[wikilink]] references, and the path fields of SPEC 6.2.
// Wikilinks are an okf-ingest extension -- SPEC 6.1 says they "are not links
// in OKF" -- and carry kind "wikilink" so a consumer can leave them out. The
// last group carries the derivation and execution edges, which appear nowhere
// in the body.
//
// `target` says what the reference points at: "concept" (the only case that
// forms a graph edge), "file" (a real non-concept file in the bundle, such as
// an attester .py -- present, so not broken), "dir" (a directory of the
// bundle, which an index entry links to on purpose), "scope" (a SPEC 5.1
// scope descriptor, not a path at all), or "missing".
std::vector<Link> links(const Bundle& b) {
    WikiIndex idx = wiki_index(b.concepts);
    const std::set<std::string>& targets = b.files.empty() ? b.known : b.files;
    std::vector<Link> out;
    for (const Concept& c : b.concepts) {
        for (const std::string& raw : c.links_raw) {
            if (is_external(raw)) continue;
            TargetPath tp = target_path(raw, c.path);
            // A bare `#fragment` points at its own page, and a target that
            // leaves the bundle root is external (SPEC 6): neither is an
            // edge, and neither is broken.
            if (tp.state != TargetState::Path) continue;
            std::string tgt = classify(tp.path, b.known, targets, b.dirs);
            bool is_concept = tgt == "concept";
            out.push_back(Link{c.path, raw,
                               is_concept ? std::optional<std::string>(tp.path) : std::nullopt,
                               is_concept, "body", tgt});
        }
        for (const std::string& raw : c.wikilinks_raw) {
            std::optional<std::string> dst = resolve_wiki(raw, idx, b.known);
            out.push_back(Link{c.path, raw, dst, dst.has_value(), "wikilink",
                               dst ? "concept" : "missing"});
        }
    }
    // Frontmatter edges are appended last, so body-link ordering is untouched.
    const bool fb = b.root_fallback();
    for (const Concept& c : b.concepts) {
        for (const auto& fp : fm_paths(c.frontmatter)) {
            const std::string& kind = fp.first;
            const std::string& raw = fp.second;
            if (is_external(raw)) continue;
            if (kind == "source" && is_scope(raw)) {
                out.push_back(Link{c.path, raw, std::nullopt, false, kind, "scope"});
                continue;
            }
            PathResolution r = resolve_path(raw, c.path, targets, fb, b.dirs);
            if (r.how == "external") continue;
            if (!r.path) {
                out.push_back(Link{c.path, raw, std::nullopt, false, kind, "missing"});
                continue;
            }
            std::string tgt = classify(*r.path, b.known, targets, b.dirs);
            bool is_concept = tgt == "concept";
            out.push_back(Link{c.path, raw, is_concept ? r.path : std::nullopt, is_concept, kind,
                               tgt});
        }
    }
    return out;
}
}  // namespace okf
