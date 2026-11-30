//! Core data model — mirrors `py/okf/okf.py` dataclasses / `r/okf/R/okf.R` lists.

use std::collections::BTreeSet;
use std::fmt;

/// Reserved bundle documents: catalogued (`reserved = true`) but never counted
/// as concepts. They are validated against SPEC 8 and 9 instead of the concept
/// rules.
pub const RESERVED: [&str; 2] = ["index.md", "log.md"];

/// SPEC 6.2 / 12.1: a bundle that declares `okf_version` 0.2 or earlier, or no
/// version, may have a bare path field resolved from the bundle root. A bundle
/// that declares 0.3 or later may not: there a bare path is relative to its
/// own file, and one that does not resolve that way is missing.
///
/// Reads the leading `<major>` or `<major>.<minor>` digits, so `0.3.1` and
/// `1.0-rc1` are 0.3 and 1.0. A missing minor counts as 0. A value that does
/// not start with a digit counts as undeclared.
pub fn root_fallback(okf_version: Option<&str>) -> bool {
    let Some(v) = okf_version else { return true };
    let v = v.trim_matches(|c| c == ' ' || c == '\t' || c == '\r' || c == '\n');
    let digits = |s: &str| s.chars().take_while(|c| c.is_ascii_digit()).count();
    let n_major = digits(v);
    if n_major == 0 {
        return true;
    }
    let rest = &v[n_major..];
    let n_minor = rest.strip_prefix('.').map(digits).unwrap_or(0);
    let minor_txt = if n_minor > 0 {
        &rest[1..1 + n_minor]
    } else {
        "0"
    };
    // A run of digits too long for u64 is a version far past 0.2.
    match (v[..n_major].parse::<u64>(), minor_txt.parse::<u64>()) {
        (Ok(major), Ok(minor)) => (major, minor) <= (0, 2),
        _ => false,
    }
}

/// How a bundle was materialized (mirrors the `source_kind` catalog column).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceKind {
    Dir,
    Git,
    Tar,
    Zip,
}

impl SourceKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            SourceKind::Dir => "dir",
            SourceKind::Git => "git",
            SourceKind::Tar => "tar",
            SourceKind::Zip => "zip",
        }
    }
}

/// One parsed bundle document.
#[derive(Debug, Clone)]
pub struct Concept {
    /// Bundle-relative path, forward slashes.
    pub path: String,
    pub reserved: bool,
    pub kind: Option<String>, // frontmatter `type` (renamed: `type` is a keyword)
    pub title: Option<String>,
    pub description: Option<String>,
    pub resource: Option<String>,
    /// Frontmatter `tags`, JSON-shaped (serialized for catalog/seed matching).
    pub tags: Option<serde_json::Value>,
    /// Verbatim string — never coerced to a date type (parity rule).
    pub timestamp: Option<String>,
    pub body: String,
    pub frontmatter: Option<serde_json::Map<String, serde_json::Value>>,
    /// `no_frontmatter` | `unclosed_frontmatter` | `yaml_parse_error` |
    /// `duplicate_key`.
    pub parse_error: Option<String>,
    pub links_raw: Vec<String>,
    pub wikilinks_raw: Vec<String>,
    /// sha1 hex of the normalized body (cross-language parity lock).
    pub content_hash: String,
}

#[derive(Debug, Clone)]
pub struct Bundle {
    pub bundle_id: String,
    pub root: String,
    pub okf_version: Option<String>,
    pub source_kind: SourceKind,
    /// Sorted by `path` (byte order) — load-bearing for PPR determinism.
    pub concepts: Vec<Concept>,
    pub known: BTreeSet<String>,
    /// Every file in the tree, not only concepts: SPEC 6.2 path-valued fields
    /// and SPEC 6.3 `references/` point at non-markdown artifacts (an attester
    /// .py, a computation .sql). Those are real targets, not broken links.
    pub files: BTreeSet<String>,
    /// Bundle-relative `.md` paths excluded by `.okfignore` (see
    /// `ignore::IGNORE_FILE`). Reported so an over-broad pattern cannot
    /// quietly shrink a bundle: an ignored file produces no findings at
    /// all, which is indistinguishable from a clean one unless something
    /// counts it.
    pub ignored: Vec<String>,
    /// Bundle-relative `.md` paths that are not concepts under SPEC 3.2: no
    /// frontmatter, or no non-empty `type`. Sorted in byte order. Skipped,
    /// reported as `not_a_concept`, never an error; each stays in `files`, so
    /// a link to one resolves as a non-concept file.
    pub not_concepts: Vec<String>,
    /// Every directory that holds a file, at any depth (`a/b/c.md` gives `a`
    /// and `a/b`). A link to one is valid (SPEC 6.1). The bundle root itself
    /// is the empty path and is not stored here.
    pub dirs: BTreeSet<String>,
}

impl Bundle {
    /// Whether a bare path field may be resolved from the bundle root: true
    /// for a bundle that declares `okf_version` 0.2 or earlier, or none. See
    /// [`root_fallback`].
    pub fn root_fallback(&self) -> bool {
        root_fallback(self.okf_version.as_deref())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub src_path: String,
    /// The reference as written, before the fragment is cut and before
    /// percent-decoding.
    pub dst_raw: String,
    /// Set only when the reference resolves to a concept.
    pub dst_path: Option<String>,
    /// True only when the reference resolves to a concept.
    pub resolved: bool,
    /// body | wikilink | resource | source | computation | executor | attester
    /// | superseded_by
    pub kind: String,
    /// concept | file | dir | scope | missing
    pub target: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Severity {
    Error,
    Warn,
    Info,
}

impl Severity {
    pub fn as_str(&self) -> &'static str {
        match self {
            Severity::Error => "error",
            Severity::Warn => "warn",
            Severity::Info => "info",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Finding {
    pub path: String,
    pub severity: Severity,
    pub rule: String,
    pub message: String,
}

/// The ingest summary — the fixture-locked fields of `check_py.py`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Summary {
    pub n_files: usize,
    pub n_concepts: usize,
    pub n_conformant: usize,
    pub conformant: bool,
    pub errors: usize,
    pub warnings: usize,
    pub links_total: usize,
    /// Links whose target names nothing (`target == "missing"`). A reference
    /// to a real file, a directory or a scope descriptor is not broken.
    pub links_broken: usize,
    /// How many `.md` files were skipped as not concepts (SPEC 3.2). They are
    /// not in `n_files`.
    pub not_concepts: usize,
}

/// The in-memory "catalog": everything the conformance contract reads back.
#[derive(Debug, Clone)]
pub struct Ingested {
    pub bundle: Bundle,
    pub links: Vec<Link>,
    pub findings: Vec<Finding>,
    pub summary: Summary,
}

#[derive(Debug)]
pub enum OkfError {
    Io(std::io::Error),
    Msg(String),
}

impl fmt::Display for OkfError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            OkfError::Io(e) => write!(f, "{e}"),
            OkfError::Msg(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for OkfError {}

impl From<std::io::Error> for OkfError {
    fn from(e: std::io::Error) -> Self {
        OkfError::Io(e)
    }
}

impl OkfError {
    pub fn msg(m: impl Into<String>) -> Self {
        OkfError::Msg(m.into())
    }
}

#[cfg(test)]
mod tests {
    use super::root_fallback;

    #[test]
    fn root_fallback_reads_the_declared_version() {
        // Undeclared, or 0.2 and earlier: the v0.2 reading is allowed.
        assert!(root_fallback(None));
        for v in [
            "0.1", "0.2", "0.2.9", "0", " 0.2 ", "0.02", "0.x", "0.2-rc1",
        ] {
            assert!(root_fallback(Some(v)), "{v}");
        }
        // 0.3 and later: a bare path is relative to its own file, full stop.
        // A suffix after the digits does not hide the version.
        for v in ["0.3", "0.3.0", "0.10", "1", "1.0", "0.3-rc1", "1.0-rc1"] {
            assert!(!root_fallback(Some(v)), "{v}");
        }
        // A value that does not start with a digit counts as undeclared.
        for v in ["", "draft", "v0.3", ".3"] {
            assert!(root_fallback(Some(v)), "{v}");
        }
    }
}
