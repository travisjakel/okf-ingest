// okf — Open Knowledge Format ingestion (C++ binding).
//
// The fixture-locked core, byte-identical with the R / Python / Rust bindings
// on the shared conformance fixtures (conformance/): frontmatter parsing +
// body normalization (content_hash), markdown-link and [[wikilink]]
// extraction/resolution, OKF validation, ingest summaries, exact
// Personalized-PageRank ranking, lexical query seeding, concept-level diff,
// and bundle fetch (dir / tar via the system `tar` / git subprocess).
//
// Out of scope by design (use the R or Python binding): HTML render, doctor,
// graph exports, RAG/embeddings, CLI, DuckDB catalog, zip + remote-archive
// fetch. Every conformance-asserted value is available on the in-memory
// Ingested struct.
#pragma once

#include <optional>
#include <regex>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include <nlohmann/json.hpp>

namespace okf {

using json = nlohmann::json;

inline const std::set<std::string> RESERVED = {"index.md", "log.md"};

// `.okfignore` -- a producer's declaration that some .md files in its tree
// are not concept documents. An ignored file leaves the CONCEPT set and
// stays in the FILE set, so a reference to it resolves as
// non_concept_target (info, SPEC 6.2/6.3) rather than as a broken link.
// Grammar and rationale: okf/ignore.cpp.
inline const char* IGNORE_FILE = ".okfignore";

struct IgnoreRule {
    std::regex rx;
    bool neg = false, dir_only = false, anchored = false;
};

std::string glob_rx(const std::string& g);
std::vector<IgnoreRule> ignore_rules(const std::string& root);
bool is_ignored(const std::string& path, const std::vector<IgnoreRule>& rules);

struct OkfError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

// ---- model ----------------------------------------------------------------

struct Concept {
    std::string path;  // bundle-relative, forward slashes
    bool reserved = false;
    std::optional<std::string> type, title, description, resource;
    json tags = nullptr;  // JSON-shaped; serialized text is what seeds match
    std::optional<std::string> timestamp;  // verbatim string, never coerced
    std::string body;
    json frontmatter = nullptr;  // object, or null when unparseable
    // "no_frontmatter" | "unclosed_frontmatter" | "yaml_parse_error" |
    // "duplicate_key"
    std::optional<std::string> parse_error;
    std::vector<std::string> links_raw, wikilinks_raw;
    std::string content_hash;  // sha1 hex of the normalized body
};

struct Bundle {
    std::string bundle_id, root;
    std::optional<std::string> okf_version;
    std::string source_kind = "dir";  // dir | git | tar
    std::vector<Concept> concepts;    // sorted by path (byte order)
    std::set<std::string> known;
    // Every file in the tree, not only concepts: SPEC 6.2 path-valued fields
    // and SPEC 6.3 references/ point at non-markdown artifacts (an attester
    // .py, a computation .sql). Those are real targets, not broken links.
    std::set<std::string> files;
    // Bundle-relative .md paths excluded by .okfignore. Reported so an
    // over-broad pattern cannot quietly shrink a bundle: an ignored file
    // produces no findings at all, which is indistinguishable from a clean
    // one unless something counts it.
    std::vector<std::string> ignored;
    // .md files that are not concepts under SPEC 3.2: no frontmatter, or no
    // non-empty `type`. Skipped, reported as not_a_concept, never an error.
    // Sorted in byte order. They stay in `files`, so a link to one resolves.
    std::vector<std::string> not_concepts;
    // Every directory that holds a file (each ancestor of each file in
    // `files`). A link to one is valid (SPEC 6.1).
    std::set<std::string> dirs;
    // SPEC 6.2 / 12.1: true when a bare path field may also be resolved from
    // the bundle root (okf_version absent, unparseable, or <= 0.2).
    bool root_fallback() const;
};

// The rule behind Bundle::root_fallback(): reads the leading `<major>` or
// `<major>.<minor>` ASCII digits of `okf_version`, so "0.3.1" and "1.0-rc1"
// are 0.3 and 1.0. A missing minor counts as 0. A value that does not start
// with a digit counts as undeclared.
bool root_fallback(const std::optional<std::string>& okf_version);

struct Link {
    std::string src_path, dst_raw;
    std::optional<std::string> dst_path;
    bool resolved = false;
    // body | wikilink | resource | source | computation | executor | attester
    // | superseded_by
    std::string kind;
    // concept | file | dir | scope | missing
    std::string target;
};

struct Finding {
    // severity: "error" | "warn" | "info"
    std::string path, severity, rule, message;
};

struct Summary {
    std::size_t n_files = 0, n_concepts = 0, n_conformant = 0;
    bool conformant = false;
    std::size_t errors = 0, warnings = 0, links_total = 0, links_broken = 0;
    std::size_t not_concepts = 0;  // .md files skipped under SPEC 3.2
};

// The in-memory "catalog": everything the conformance contract reads back.
struct Ingested {
    Bundle bundle;
    std::vector<Link> links;
    std::vector<Finding> findings;
    Summary summary;
};

// ---- parse ----------------------------------------------------------------

struct Parsed {
    json meta = nullptr;  // object, or null
    std::string body;
    std::optional<std::string> parse_error;
};

// Frontmatter + body from raw text (splitlines-style normalization). The text
// is decoded lossily first (utf8_lossy) and a leading byte order mark is
// dropped, so no input can stop the read of a bundle.
Parsed parse_text(const std::string& text);
// Bytes -> valid UTF-8: every maximal ill-formed subsequence becomes U+FFFD
// (what Python's errors="replace" does). Valid input comes back unchanged.
std::string utf8_lossy(const std::string& bytes);

namespace detail {
// Byte length of the whitespace character that starts at s[i]; 0 when none
// does. Whitespace here is what the reference's `\s` and str.strip() accept:
// the ASCII set, U+001C..U+001F, and U+0085, U+00A0, U+1680, U+2000..U+200A,
// U+2028, U+2029, U+202F, U+205F, U+3000 as UTF-8.
std::size_t space_len(const std::string& s, std::size_t i);
// That whitespace removed from both ends (Python str.strip()).
std::string strip(const std::string& s);
}  // namespace detail
// sha1 hex of the normalized body (cross-language parity lock).
std::string content_hash(const std::string& body);

// ---- links ----------------------------------------------------------------

// Fenced code blocks blanked line by line (line count preserved).
std::string mask_fences(const std::string& body);
// Link targets in a body, fenced code masked: inline links in document order,
// then one target per reference definition the body uses, in definition order.
std::vector<std::string> extract_links(const std::string& body);
std::vector<std::string> extract_wikilinks(const std::string& body);
std::vector<Link> links(const Bundle& b);
// Path fields (SPEC 6.2), in a fixed order: (kind, raw). resource,
// computation, executor.resource, attester.resource, sources[].resource,
// superseded_by.
std::vector<std::pair<std::string, std::string>> fm_paths(const json& fm);
// A sources[].resource MAY be a scope descriptor, not a path (SPEC 5.1).
bool is_scope(const std::string& raw);
// A URI with a scheme, or a `//host/...` network-path reference: not a
// bundle path, so neither a link row nor a finding.
bool is_external(const std::string& raw);

// Where a path field points. `how` is "spec" (SPEC 6: a leading "/" is from
// the bundle root, anything else from the directory of the concept's own
// file), "root" (found only through the v0.2 bundle-root fallback),
// "external" (the value leaves the bundle root) or "" (it names nothing).
// `path` is set for "spec" and "root" only; "" is the bundle root itself.
struct PathResolution {
    std::optional<std::string> path;
    std::string how;
};
// `targets` is the file set, `dirs` the directory set; pass
// fallback = bundle.root_fallback().
PathResolution resolve_path(const std::string& raw, const std::string& src_rel,
                            const std::set<std::string>& targets, bool fallback,
                            const std::set<std::string>& dirs);
// The pre-0.3 form: fallback on, no directory set. (path, how) with how
// "spec" or "root"; nullopt when nothing resolves.
std::optional<std::pair<std::string, std::string>> resolve_path(
    const std::string& raw, const std::string& src_rel, const std::set<std::string>& targets);

// ---- validate / read / ingest --------------------------------------------

std::vector<Finding> validate(const Bundle& b);
Bundle read_bundle(const std::string& root, const std::string& source_kind = "dir");
Ingested ingest_bundle(Bundle b);
// Source: bundle directory, local tar archive, or git URL.
Ingested ingest(const std::string& source);

// ---- graph ----------------------------------------------------------------

struct Seed {
    std::string path;
    double score = 0.0;
    std::optional<std::string> title;
};

struct RankRow {
    std::string path;
    double score = 0.0;
    std::optional<std::string> title;
    bool reserved = false;
};

struct PprOptions {
    double damping = 0.85, tol = 1e-12;
    int max_iter = 200;
    int k = 20;  // <= 0: return all positive-score rows
    std::vector<double> weights;  // empty: 1.0 per start
};

// Decimal round-half-even (Python round()) via fixed-precision formatting.
double round_dec(double x, int digits);
std::vector<Seed> seeds(const Ingested& ing, const std::string& query, std::size_t k = 5);
std::vector<RankRow> ppr(const Ingested& ing, const std::vector<std::string>& starts,
                         const PprOptions& opts = {});

// ---- diff -----------------------------------------------------------------

struct FieldChange {
    std::string path;
    std::optional<std::string> from, to;
};

struct EdgeDelta {
    std::string src_path, dst;  // dst = dst_path (edges) or dst_raw (broken)
};

struct Diff {
    bool identical = false;
    std::vector<std::string> added, removed, changed;
    std::vector<FieldChange> type_changed, retitled;
    std::vector<EdgeDelta> links_added, links_removed, broken_added, broken_fixed;
};

// One side of a diff: a bundle directory path, a Bundle, or an Ingested
// (the latter is drift mode — "what changed since this ingest").
struct DiffSide {
    const std::string* dir = nullptr;
    const Bundle* bundle = nullptr;
    const Ingested* ingested = nullptr;
    static DiffSide from_dir(const std::string& d) { return {&d, nullptr, nullptr}; }
    static DiffSide from_bundle(const Bundle& b) { return {nullptr, &b, nullptr}; }
    static DiffSide from_ingested(const Ingested& i) { return {nullptr, nullptr, &i}; }
};

Diff diff(const DiffSide& a, const DiffSide& b);

// ---- fetch ----------------------------------------------------------------

struct Fetched {
    std::string dir, kind;
    std::string tmp;  // temp root to remove when done ("" = none)
    Fetched() = default;
    Fetched(const Fetched&) = delete;
    Fetched& operator=(const Fetched&) = delete;
    Fetched(Fetched&& o) noexcept { *this = std::move(o); }
    Fetched& operator=(Fetched&& o) noexcept {
        dir = std::move(o.dir); kind = std::move(o.kind); tmp = std::move(o.tmp);
        o.tmp.clear();
        return *this;
    }
    ~Fetched();  // removes tmp (the Python binding's cleanup())
};

Fetched fetch(const std::string& source, const std::string& subdir = "",
              const std::string& branch = "");

}  // namespace okf
