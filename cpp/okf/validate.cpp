// OKF validation rules — mirrors py/okf/okf.py::validate verbatim.
// Errors are exactly the conformance failures SPEC 11.1 names: a frontmatter
// block that is not a YAML mapping with unique keys, and a reserved file that
// breaks section 8 or 9. Everything else is a warning or an info note.

#include <regex>

#include "okf.hpp"

namespace okf {
namespace {

// SPEC 5 (v0.3): an RFC 3339 full-date, ^\d{4}-\d{2}-\d{2}$ (ASCII digits).
bool is_date_only(const std::string& s) {
    if (s.size() != 10) return false;
    for (std::size_t i = 0; i < 10; ++i) {
        if (i == 4 || i == 7) {
            if (s[i] != '-') return false;
        } else if (s[i] < '0' || s[i] > '9') {
            return false;
        }
    }
    return true;
}

// The first `n` code points of valid UTF-8 text.
std::string head_chars(const std::string& s, std::size_t n) {
    std::size_t i = 0;
    for (std::size_t seen = 0; i < s.size(); ++i) {
        if ((static_cast<unsigned char>(s[i]) & 0xC0) == 0x80) continue;  // continuation
        if (seen == n) break;
        ++seen;
    }
    return s.substr(0, i);
}

template <typename Add>
void validate_reserved(const Concept& c, Add& add) {
    // SPEC 11.1 rule 2: a reserved file agrees with section 8 or 9.
    const std::size_t slash = c.path.rfind('/');
    const std::string name = slash == std::string::npos ? c.path : c.path.substr(slash + 1);
    const std::string err = c.parse_error.value_or("");
    const bool has_fm = err != "no_frontmatter";
    if (name == "index.md") {
        if (slash != std::string::npos) {
            if (has_fm) {
                add(c.path, "error", "index_frontmatter",
                    "an index.md below the bundle root has no frontmatter (SPEC 8)");
            }
        } else if (err == "duplicate_key") {
            add(c.path, "error", "duplicate_key",
                "frontmatter repeats a key; keys must be unique (SPEC 4)");
        } else if (!err.empty() && err != "no_frontmatter") {
            add(c.path, "error", "frontmatter_unparseable",
                "frontmatter does not parse as a YAML mapping (" + err + ")");
        }
        return;
    }
    if (has_fm) add(c.path, "error", "log_frontmatter", "log.md has no frontmatter (SPEC 9)");
    // Every `## ` heading of the body is a date. Fenced code is masked first:
    // a line inside a fence is not a heading.
    std::vector<std::string> bad;
    const std::string masked = mask_fences(c.body);
    std::size_t pos = 0;
    while (true) {
        const std::size_t nl = masked.find('\n', pos);
        const std::string line =
            masked.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
        if (line.compare(0, 3, "## ") == 0) {
            std::string text = detail::strip(line.substr(3));
            if (!is_date_only(text)) bad.push_back(text);
        }
        if (nl == std::string::npos) break;
        pos = nl + 1;
    }
    if (!bad.empty()) {
        add(c.path, "error", "log_heading_not_date",
            std::to_string(bad.size()) +
                " log.md date heading(s) are not YYYY-MM-DD (SPEC 9); first: " +
                head_chars(bad[0], 60));
    }
}

}  // namespace

std::vector<Finding> validate(const Bundle& b) {
    // SPEC 5: every timestamp-valued key is an ISO 8601 datetime with an
    // explicit UTC offset. Upstream made this literal on 2026-08-21 and the
    // reference bundles now emit "+00:00", so a trailing-Z-only pattern
    // rejected 44 of 44 conformant concepts. A bare local datetime still
    // fails: the offset is the point of the rule. The other valid form (v0.3)
    // is a date only, which means the start of that day in UTC.
    static const std::regex re_iso(R"(^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$)");
    std::vector<Finding> out;
    auto add = [&out](const std::string& path, const char* sev, const char* rule,
                      const std::string& msg) {
        out.push_back(Finding{path, sev, rule, msg});
    };

    for (const std::string& p : b.not_concepts) {
        add(p, "warn", "not_a_concept",
            "no frontmatter or no non-empty type, so not a concept (SPEC 3.2); "
            "skipped. List it in .okfignore to say so on purpose");
    }
    for (const Concept& c : b.concepts) {
        if (c.reserved) {
            validate_reserved(c, add);
            continue;
        }
        if (c.parse_error && *c.parse_error == "duplicate_key") {
            add(c.path, "error", "duplicate_key",
                "frontmatter repeats a key; keys must be unique (SPEC 4)");
            continue;
        }
        if (c.parse_error) {
            add(c.path, "error", "frontmatter_unparseable",
                "frontmatter does not parse as a YAML mapping (" + *c.parse_error + ")");
            continue;
        }
        if (!c.title) add(c.path, "warn", "missing_title", "recommended field title absent");
        if (!c.description) {
            add(c.path, "warn", "missing_description", "recommended field description absent");
        }
        if (!c.timestamp) {
            add(c.path, "warn", "missing_timestamp", "recommended field timestamp absent");
        } else if (!std::regex_match(*c.timestamp, re_iso) && !is_date_only(*c.timestamp)) {
            add(c.path, "warn", "timestamp_not_iso8601",
                "timestamp not ISO-8601: " + *c.timestamp);
        }
    }

    std::vector<Link> lk_all = links(b);
    for (const Link& lk : lk_all) {
        if (lk.target == "concept" || lk.target == "scope" || lk.target == "dir") continue;
        if (lk.target == "file") {
            // The target exists, it is simply not a concept (an attester .py, a
            // computation .sql, a README). SPEC 3.2 and 6.1 expect exactly this.
            add(lk.src_path, "info", "non_concept_target",
                "reference resolves to a non-concept file: " + lk.dst_raw);
        } else if (lk.kind == "body" || lk.kind == "wikilink") {
            add(lk.src_path, "warn", "broken_link", "unresolved link: " + lk.dst_raw);
        } else {
            add(lk.src_path, "warn", "broken_reference",
                "unresolved " + lk.kind + " path: " + lk.dst_raw);
        }
    }

    // A path field that resolves only against the bundle root. Only a bundle
    // that declares 0.2 or earlier (or nothing) gets here: SPEC 6.2 keeps that
    // reading as a fallback for it, and a 0.3 bundle's bare path is simply
    // missing.
    if (b.root_fallback()) {
        const std::set<std::string>& targets = b.files.empty() ? b.known : b.files;
        for (const Concept& c : b.concepts) {
            for (const auto& fp : fm_paths(c.frontmatter)) {
                const std::string& kind = fp.first;
                const std::string& raw = fp.second;
                if (is_external(raw) || (kind == "source" && is_scope(raw))) continue;
                if (!raw.empty() && raw[0] == '/') continue;
                if (resolve_path(raw, c.path, targets, true, b.dirs).how == "root") {
                    add(c.path, "info", "path_root_relative",
                        kind + " path resolves only from the bundle root, through the " +
                            "v0.2 fallback; write it as /" + raw + " (SPEC 6.2)");
                }
            }
        }
    }

    // orphan concepts: non-reserved, parseable, no inbound link
    std::set<std::string> inbound;
    for (const Link& lk : lk_all) {
        if (lk.resolved && lk.dst_path) inbound.insert(*lk.dst_path);
    }
    for (const Concept& c : b.concepts) {
        if (c.reserved || c.parse_error) continue;
        if (!inbound.count(c.path)) {
            add(c.path, "warn", "orphan", "no inbound links (orphan concept)");
        }
    }
    return out;
}

}  // namespace okf
