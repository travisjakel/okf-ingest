// Bundle reading — mirrors py/okf/okf.py::read_bundle.
//
// Parity rules: hidden directories skipped; only *.md files not starting with
// '.'; concepts sorted by bundle-relative forward-slash path in byte order.

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <sstream>

#include "okf.hpp"

namespace fs = std::filesystem;

namespace okf {
namespace {

std::string slashify(const fs::path& p) {
    std::string s = p.generic_string();  // forward slashes
    // Strip the Windows extended-length prefix if canonicalization added it.
    if (s.rfind("//?/", 0) == 0) s = s.substr(4);
    return s;
}

void walk_md(const fs::path& dir, std::vector<fs::path>& out, std::vector<fs::path>& all) {
    for (const fs::directory_entry& entry : fs::directory_iterator(dir)) {
        std::string name = entry.path().filename().string();
        if (entry.is_directory()) {
            if (!name.empty() && name[0] != '.') walk_md(entry.path(), out, all);
        } else if (!name.empty() && name[0] != '.') {
            all.push_back(entry.path());
            if (name.size() > 3 && name.compare(name.size() - 3, 3, ".md") == 0) {
                out.push_back(entry.path());
            }
        }
    }
}

std::optional<std::string> scalar(const json& fm, const char* key) {
    if (!fm.is_object()) return std::nullopt;
    auto it = fm.find(key);
    if (it == fm.end() || it->is_null() || it->is_array() || it->is_object()) {
        return std::nullopt;
    }
    if (it->is_string()) return it->get<std::string>();
    return it->dump();
}

// The run of ASCII digits that starts at s[i], as a number; i moves past it.
// Only the order against small numbers matters, so the value saturates.
long long digit_run(const std::string& s, std::size_t& i) {
    long long v = 0;
    for (; i < s.size() && s[i] >= '0' && s[i] <= '9'; ++i) {
        if (v < 1000000000LL) v = v * 10 + (s[i] - '0');
    }
    return v;
}

}  // namespace

// ^([0-9]+)(?:[.]([0-9]+))? on the value with its outer space, tab, CR and LF
// removed: "0.3.1" and "1.0-rc1" read as 0.3 and 1.0, a missing minor counts
// as 0, and a value that does not start with a digit counts as undeclared.
bool root_fallback(const std::optional<std::string>& okf_version) {
    if (!okf_version) return true;
    const std::string& raw = *okf_version;
    const char* const outer = " \t\r\n";
    const std::size_t a = raw.find_first_not_of(outer);
    if (a == std::string::npos) return true;
    const std::string v = raw.substr(a, raw.find_last_not_of(outer) - a + 1);
    std::size_t i = 0;
    const long long major = digit_run(v, i);
    if (i == 0) return true;  // no leading digit
    long long minor = 0;
    if (i + 1 < v.size() && v[i] == '.' && v[i + 1] >= '0' && v[i + 1] <= '9') {
        ++i;
        minor = digit_run(v, i);
    }
    // (major, minor) <= (0, 2)
    return major == 0 && minor <= 2;
}

bool Bundle::root_fallback() const { return okf::root_fallback(okf_version); }

Bundle read_bundle(const std::string& root, const std::string& source_kind) {
    fs::path root_path = fs::canonical(fs::path(root));
    std::string root_str = slashify(root_path);
    std::vector<fs::path> files, all_paths;
    walk_md(root_path, files, all_paths);

    Bundle b;
    for (const fs::path& f : all_paths) {
        b.files.insert(slashify(fs::relative(f, root_path)));
    }
    b.root = root_str;
    b.source_kind = source_kind;
    // `.okfignore` drops files from the CONCEPT set only; they stay in
    // b.files, so a reference to one still resolves -- as a non-concept file.
    std::vector<IgnoreRule> irules = ignore_rules(root_str);
    if (!irules.empty()) {
        std::vector<fs::path> keep;
        keep.reserve(files.size());
        for (const fs::path& f : files) {
            std::string rel = slashify(fs::relative(f, root_path));
            if (is_ignored(rel, irules)) {
                b.ignored.push_back(rel);
            } else {
                keep.push_back(f);
            }
        }
        files = std::move(keep);
        std::sort(b.ignored.begin(), b.ignored.end());
    }

    b.concepts.reserve(files.size());
    for (const fs::path& f : files) {
        std::string rel = slashify(fs::relative(f, root_path));
        std::ifstream in(f, std::ios::binary);
        if (!in) throw OkfError("cannot read " + f.string());
        std::ostringstream ss;
        ss << in.rdbuf();
        Parsed p = parse_text(ss.str());

        Concept c;
        c.path = rel;
        std::size_t slash = rel.rfind('/');
        std::string base = slash == std::string::npos ? rel : rel.substr(slash + 1);
        c.reserved = RESERVED.count(base) > 0;
        c.type = scalar(p.meta, "type");
        // A list or a mapping is not a type, and neither is a value that is
        // empty once its whitespace is trimmed.
        if (c.type && detail::strip(*c.type).empty()) c.type.reset();
        // SPEC 3.2: a .md file with no frontmatter, or with no non-empty
        // `type`, is not a concept. It is skipped -- it stays in b.files, so a
        // link to it still resolves -- and it does not affect conformance. A
        // block that is present but does not parse is a different thing: that
        // is a conformance error (SPEC 11.1) and stays in, carrying its error.
        if (!c.reserved && !c.type &&
            (!p.parse_error || *p.parse_error == "no_frontmatter")) {
            b.not_concepts.push_back(rel);
            continue;
        }
        c.title = scalar(p.meta, "title");
        c.description = scalar(p.meta, "description");
        c.resource = scalar(p.meta, "resource");
        c.tags = p.meta.is_object() && p.meta.contains("tags") ? p.meta["tags"] : json(nullptr);
        c.timestamp = scalar(p.meta, "timestamp");
        // OKF v0.2: fall back to `generated: {by, at}` when the legacy
        // `timestamp` is absent (spec section 13).
        if (!c.timestamp && p.meta.is_object() && p.meta.contains("generated")) {
            c.timestamp = scalar(p.meta["generated"], "at");
        }
        c.frontmatter = p.meta;
        c.parse_error = p.parse_error;
        c.links_raw = extract_links(p.body);
        c.wikilinks_raw = extract_wikilinks(p.body);
        c.content_hash = content_hash(p.body);
        c.body = std::move(p.body);
        b.concepts.push_back(std::move(c));
    }
    std::sort(b.concepts.begin(), b.concepts.end(),
              [](const Concept& a, const Concept& c2) { return a.path < c2.path; });
    for (const Concept& c : b.concepts) b.known.insert(c.path);
    // Byte order, like the concepts: "README.md" sorts before "notype.md".
    std::sort(b.not_concepts.begin(), b.not_concepts.end());
    // Every ancestor directory of every file: a/b/c.md gives "a" and "a/b".
    for (const std::string& f : b.files) {
        for (std::size_t sl = f.find('/'); sl != std::string::npos; sl = f.find('/', sl + 1)) {
            b.dirs.insert(f.substr(0, sl));
        }
    }
    for (const Concept& c : b.concepts) {
        if (c.path == "index.md") {
            b.okf_version = scalar(c.frontmatter, "okf_version");
            break;
        }
    }
    b.bundle_id = content_hash(root_str);
    return b;
}

}  // namespace okf
