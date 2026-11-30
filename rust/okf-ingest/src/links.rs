//! Link extraction + resolution — mirrors `py/okf/okf.py` (`extract_links`,
//! `extract_wikilinks`, `_wiki_index`, `resolve_wiki`, `_norm`, `_unquote`,
//! `_target_path`, `_classify`, `resolve_link`, `fm_paths`, `resolve_path`,
//! `links`).

use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

use regex::Regex;

use crate::model::{Bundle, Concept, Link};

fn re_link() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\]\(\s*([^)\s]+)").unwrap())
}

/// A link reference definition, `[label]: target` (CommonMark). The label may
/// not start with `^`: that is a footnote definition (SPEC 5.1), not a link.
fn re_refdef() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^ {0,3}\[([^\]^][^\]]*)\]:[ \t]*<?([^\s<>]+)>?").unwrap())
}

fn re_wsrun() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[ \t\n]+").unwrap())
}

fn re_wikilink() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\[\[([^\]]+)\]\]").unwrap())
}

fn re_scheme() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[a-zA-Z][a-zA-Z0-9+.-]*:").unwrap())
}

/// Markdown link targets: `](target)`.
/// Blank out fenced code blocks before extracting references.
///
/// Markdown does not linkify fenced content, so neither do we -- but this only
/// became consequential with SPEC 10, which makes code in the body the NORMAL
/// case for an Attested Computation. Measured on a real `runtime: r` bundle:
/// R's `flat[[paste0("knock_on_", src)]]` indexing syntax is literally
/// `[[...]]`, so three phantom wikilinks came out of one computation. Phantom
/// BROKEN references are only noise; the real hazard is a reference in code
/// that happens to match a concept, which becomes a silently false edge.
///
/// Fenced blocks only. Indented (4-space) blocks are NOT masked -- that
/// indentation is also ordinary nested-list continuation. Inline code spans are
/// NOT masked either: authors put backticks around a reference for emphasis and
/// mean it, and masking spans would have dropped 8 resolving edges in a
/// 219-concept wiki.
///
/// Simplified CommonMark, chosen so five bindings implement it identically: a
/// line of three-or-more backticks or tildes (indented up to 3 spaces) opens;
/// a line of at least that many of the SAME character, with nothing else on
/// it, closes. An unclosed fence masks to the end of the body.
///
/// (Worded to avoid starting a doc line with a comparison operator: clippy's
/// `doc_lazy_continuation` reads a leading `>` as a blockquote.)
pub(crate) fn mask_fences(body: &str) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut open: Option<(char, usize)> = None;
    for line in body.split('\n') {
        let trimmed = line.trim_start_matches(' ');
        let indent = line.len() - trimmed.len();
        let first = trimmed.chars().next();
        let mut handled = false;
        if indent <= 3 && (first == Some('`') || first == Some('~')) {
            let ch = first.unwrap();
            let run = trimmed.chars().take_while(|c| *c == ch).count();
            if run >= 3 {
                let rest = &trimmed[run..];
                match open {
                    None => {
                        open = Some((ch, run));
                        out.push(String::new());
                        handled = true;
                    }
                    Some((och, olen)) if ch == och && run >= olen && rest.trim().is_empty() => {
                        open = None;
                        out.push(String::new());
                        handled = true;
                    }
                    _ => {}
                }
            }
        }
        if handled {
            continue;
        }
        out.push(if open.is_some() {
            String::new()
        } else {
            line.to_string()
        });
    }
    out.join("\n")
}

/// A reference label as it is compared: each run of space, tab or newline is
/// one space, the ends are trimmed of spaces, and A-Z is lowercased. ASCII
/// only, on purpose: Unicode case folding differs between the five bindings'
/// standard libraries, and ASCII folding is the part they share.
fn label(s: &str) -> String {
    re_wsrun()
        .replace_all(s, " ")
        .trim_matches(' ')
        .to_ascii_lowercase()
}

/// Link targets in a body, fenced code masked: inline `[text](target)` links
/// in document order, then reference-style links (SPEC 6.1: "reference-style
/// links" are links) in definition order.
///
/// A reference-style link is counted once per DEFINITION that the body uses,
/// not once per use: `[text][label]`, `[label][]` and `[label]` all point at
/// the one `[label]: target` line. A definition is used when `[label]` occurs
/// anywhere outside the definition lines, labels compared case-insensitively
/// (ASCII) with whitespace collapsed. The first definition of a label wins.
pub fn extract_links(body: &str) -> Vec<String> {
    let masked = mask_fences(body);
    let mut out: Vec<String> = re_link()
        .captures_iter(&masked)
        .map(|c| c[1].to_string())
        .collect();
    let mut defs: Vec<(String, String)> = Vec::new();
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let mut rest: Vec<&str> = Vec::new();
    for line in masked.split('\n') {
        match re_refdef().captures(line) {
            Some(m) => {
                let lab = label(&m[1]);
                if !lab.is_empty() && seen.insert(lab.clone()) {
                    defs.push((lab, m[2].to_string()));
                }
            }
            None => rest.push(line),
        }
    }
    if !defs.is_empty() {
        let hay = re_wsrun()
            .replace_all(&rest.join("\n"), " ")
            .to_ascii_lowercase();
        for (lab, target) in defs {
            if hay.contains(&format!("[{lab}]")) {
                out.push(target);
            }
        }
    }
    out
}

/// `[[wikilink]]` / `[[target|display]]` references (display stripped).
/// Resolved by name (id/alias/title/stem), not path — see [`links`].
pub fn extract_wikilinks(body: &str) -> Vec<String> {
    re_wikilink()
        .captures_iter(&mask_fences(body))
        .map(|c| c[1].split('|').next().unwrap_or("").trim().to_string())
        .collect()
}

/// lowercased id/alias/title/stem -> path, per kind. Keys mapping to >1
/// concept are ambiguous and dropped (a wikilink to an ambiguous name resolves
/// to nothing, deterministically). Precedence is applied at resolution.
#[derive(Debug, Default)]
pub struct WikiIndex {
    id: BTreeMap<String, String>,
    alias: BTreeMap<String, String>,
    title: BTreeMap<String, String>,
    stem: BTreeMap<String, String>,
}

fn json_scalar_str(v: &serde_json::Value) -> String {
    match v {
        serde_json::Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

pub fn wiki_index(concepts: &[Concept]) -> WikiIndex {
    let mut maps = WikiIndex::default();
    let mut amb: [BTreeSet<String>; 4] = Default::default();

    fn add(map: &mut BTreeMap<String, String>, amb: &mut BTreeSet<String>, key: &str, path: &str) {
        let key = key.trim().to_lowercase();
        if key.is_empty() {
            return;
        }
        if map.get(&key).map(String::as_str).unwrap_or(path) != path {
            amb.insert(key.clone());
        }
        map.insert(key, path.to_string());
    }

    for c in concepts {
        if let Some(fm) = &c.frontmatter {
            if let Some(id) = fm.get("id") {
                if !id.is_null() {
                    add(&mut maps.id, &mut amb[0], &json_scalar_str(id), &c.path);
                }
            }
            if let Some(serde_json::Value::Array(aliases)) = fm.get("aliases") {
                for a in aliases {
                    add(&mut maps.alias, &mut amb[1], &json_scalar_str(a), &c.path);
                }
            }
        }
        if let Some(title) = &c.title {
            if !title.is_empty() {
                add(&mut maps.title, &mut amb[2], title, &c.path);
            }
        }
        let base = c.path.rsplit('/').next().unwrap_or(&c.path);
        let stem = base.rsplit_once('.').map(|(s, _)| s).unwrap_or(base);
        add(&mut maps.stem, &mut amb[3], stem, &c.path);
    }
    for (map, dropped) in [
        (&mut maps.id, &amb[0]),
        (&mut maps.alias, &amb[1]),
        (&mut maps.title, &amb[2]),
        (&mut maps.stem, &amb[3]),
    ] {
        for k in dropped.iter() {
            map.remove(k);
        }
    }
    maps
}

/// Resolve a wikilink reference by exact path, then id/alias/title/stem.
pub fn resolve_wiki(reference: &str, idx: &WikiIndex, known: &BTreeSet<String>) -> Option<String> {
    let reference = reference.split('#').next().unwrap_or("").trim();
    if reference.is_empty() {
        return None;
    }
    if known.contains(reference) {
        return Some(reference.to_string());
    }
    let cand = if reference.ends_with(".md") {
        reference.to_string()
    } else {
        format!("{reference}.md")
    };
    if known.contains(&cand) {
        return Some(cand);
    }
    let lref = reference.to_lowercase();
    for map in [&idx.id, &idx.alias, &idx.title, &idx.stem] {
        if let Some(v) = map.get(&lref) {
            return Some(v.clone());
        }
    }
    None
}

/// Normalise a bundle-relative path: drop empty and `.` segments, apply `..`.
/// `None` when `..` climbs out of the bundle root: SPEC 6 calls such a target
/// external, and a consumer must not read it from the local file system.
fn norm(p: &str) -> Option<String> {
    let mut out: Vec<&str> = Vec::new();
    let slashed = p.replace('\\', "/");
    for seg in slashed.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                out.pop()?;
            }
            _ => out.push(seg),
        }
    }
    Some(out.join("/"))
}

/// A target that is not a path in this bundle: one with a URI scheme
/// (`https:`, `mailto:`) or a network-path reference (`//host/path`). The
/// fragment is cut first.
pub(crate) fn is_external(raw: &str) -> bool {
    let t = raw.split('#').next().unwrap_or("");
    re_scheme().is_match(t) || t.starts_with("//")
}

fn hex_val(b: u8) -> Option<u8> {
    (b as char).to_digit(16).map(|d| d as u8)
}

/// Percent-decode a URI reference (SPEC 6: targets are RFC 3986 references, so
/// `my%20concept.md` names the file `my concept.md`). The decoded bytes are
/// read as UTF-8, invalid sequences becoming U+FFFD; a `%` not followed by two
/// hex digits is left as written.
fn unquote(t: &str) -> String {
    if !t.contains('%') {
        return t.to_string();
    }
    let raw = t.as_bytes();
    let mut bytes: Vec<u8> = Vec::with_capacity(raw.len());
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == b'%' && i + 2 < raw.len() {
            if let (Some(hi), Some(lo)) = (hex_val(raw[i + 1]), hex_val(raw[i + 2])) {
                bytes.push(hi * 16 + lo);
                i += 3;
                continue;
            }
        }
        bytes.push(raw[i]);
        i += 1;
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Where a link target or path field value points, by the one rule of SPEC 6,
/// before it is checked against what the bundle holds.
enum Target {
    /// A bare `#fragment`: the page itself.
    Page,
    /// The value leaves the bundle root.
    External,
    /// A normalised bundle-relative path. The empty path is the bundle root.
    Path(String),
}

/// SPEC 6: cut the fragment, percent-decode, then a leading `/` resolves from
/// the bundle root and anything else from the directory of the file that
/// contains it.
fn target_path(raw: &str, src_rel: &str) -> Target {
    let t = unquote(raw.split('#').next().unwrap_or(""));
    if t.is_empty() {
        return Target::Page;
    }
    let cand = match t.strip_prefix('/') {
        Some(stripped) => stripped.to_string(),
        None => match src_rel.rsplit_once('/') {
            Some((dir, _)) => format!("{dir}/{t}"),
            None => t,
        },
    };
    match norm(&cand) {
        Some(p) => Target::Path(p),
        None => Target::External,
    }
}

/// What a resolved path is: `concept` (the only case that forms a graph edge),
/// `file` (a real non-concept file, such as an attester .py or a README),
/// `dir` (a directory of the bundle, which an index entry links to on
/// purpose), or `missing`.
fn classify(path: &str, b: &Bundle, targets: &BTreeSet<String>) -> &'static str {
    if b.known.contains(path) {
        "concept"
    } else if targets.contains(path) {
        "file"
    } else if path.is_empty() || b.dirs.contains(path) {
        "dir"
    } else {
        "missing"
    }
}

/// Resolve a markdown link target relative to its source document. `Some`
/// only when it names a concept. The target is percent-decoded first, and one
/// that climbs out of the bundle root resolves to nothing.
pub fn resolve_link(raw: &str, src_rel: &str, known: &BTreeSet<String>) -> Option<String> {
    match target_path(raw, src_rel) {
        Target::Path(p) if known.contains(&p) => Some(p),
        _ => None,
    }
}

/// Path fields (SPEC 6.2): `resource`, `computation`, `executor.resource`,
/// `attester.resource`, `sources[].resource` and, since v0.3, `superseded_by`
/// (SPEC 5.4). Fixed order, so the edge list stays deterministic.
pub fn fm_paths(fm: &Option<serde_json::Map<String, serde_json::Value>>) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let Some(v) = fm else { return out };
    let mut push = |kind: &str, val: Option<&serde_json::Value>| {
        if let Some(s) = val.and_then(|x| x.as_str()) {
            if !s.is_empty() {
                out.push((kind.to_string(), s.to_string()));
            }
        }
    };
    push("resource", v.get("resource"));
    push("computation", v.get("computation"));
    push(
        "executor",
        v.get("executor").and_then(|e| e.get("resource")),
    );
    push(
        "attester",
        v.get("attester").and_then(|e| e.get("resource")),
    );
    match v.get("sources") {
        Some(serde_json::Value::Array(a)) => {
            for s in a {
                push("source", s.get("resource"));
            }
        }
        Some(o @ serde_json::Value::Object(_)) => push("source", o.get("resource")),
        _ => {}
    }
    push("superseded_by", v.get("superseded_by"));
    out
}

/// A `sources[].resource` MAY be a scope descriptor rather than a path (SPEC
/// 5.1), e.g. "all queries in BigQuery project X". A path never contains
/// whitespace, which is the only signal the spec gives.
pub fn is_scope(raw: &str) -> bool {
    raw.chars().any(char::is_whitespace)
}

/// How a path field resolved.
pub enum PathRes {
    /// By SPEC 6: from the bundle root for a leading `/`, otherwise from the
    /// directory of the concept's own file.
    Spec(String),
    /// Only from the bundle root, through the v0.2 fallback.
    Root(String),
    /// The value leaves the bundle root: not a reference into this bundle.
    External,
    /// It names nothing.
    Missing,
}

/// Resolve a path field. SPEC 6 first: a leading `/` is from the bundle root,
/// anything else from the directory of the concept's own file. If that names
/// nothing and `fallback` is set, try the bundle root.
///
/// The fallback is the v0.2 reading. Upstream's v0.2 reference bundles wrote
/// root-relative paths WITHOUT the leading slash (12 of 12 in `acme_retail`),
/// so v0.3 keeps it for a bundle that declares `okf_version` 0.2 or earlier, or
/// no version, and for no other (SPEC 6.2, 12.1). Pass
/// `fallback = bundle.root_fallback()`.
///
/// A path is found when it is a file of the bundle (`targets`), one of its
/// directories (`dirs`), or the bundle root itself.
pub fn resolve_path(
    raw: &str,
    src_rel: &str,
    targets: &BTreeSet<String>,
    dirs: &BTreeSet<String>,
    fallback: bool,
) -> PathRes {
    let found = |p: &str| targets.contains(p) || p.is_empty() || dirs.contains(p);
    let spec = match target_path(raw, src_rel) {
        Target::Page => return PathRes::Missing,
        Target::External => return PathRes::External,
        Target::Path(p) => p,
    };
    if found(&spec) {
        return PathRes::Spec(spec);
    }
    if fallback {
        let t = unquote(raw.split('#').next().unwrap_or(""));
        if !t.starts_with('/') {
            if let Some(root) = norm(&t) {
                if found(&root) {
                    return PathRes::Root(root);
                }
            }
        }
    }
    PathRes::Missing
}

/// The concept graph. Three edge sources, in this order: markdown links
/// (inline and reference-style), wikilinks, and the path fields of SPEC 6.2.
/// Wikilinks are an okf-ingest extension (SPEC 6.1 says they "are not links in
/// OKF") and carry `kind = "wikilink"` so a consumer can leave them out. The
/// last group carries the derivation and execution edges, which appear nowhere
/// in the body.
///
/// `target` says what the reference points at: `concept` (the only case that
/// forms a graph edge), `file` (a real non-concept file in the bundle),
/// `dir` (a directory of the bundle), `scope` (a SPEC 5.1 scope descriptor,
/// not a path at all), or `missing`.
pub fn links(b: &Bundle) -> Vec<Link> {
    let idx = wiki_index(&b.concepts);
    let targets = if b.files.is_empty() {
        &b.known
    } else {
        &b.files
    };
    let mut out = Vec::new();
    for c in &b.concepts {
        for raw in &c.links_raw {
            if is_external(raw) {
                continue;
            }
            // A bare `#fragment` points at its own page, and a target that
            // leaves the bundle root is external (SPEC 6): neither is an
            // edge, and neither is broken. Body links never use the root
            // fallback.
            let Target::Path(p) = target_path(raw, &c.path) else {
                continue;
            };
            let target = classify(&p, b, targets);
            let dst = (target == "concept").then_some(p);
            out.push(Link {
                src_path: c.path.clone(),
                dst_raw: raw.clone(),
                resolved: dst.is_some(),
                dst_path: dst,
                kind: "body".to_string(),
                target: target.to_string(),
            });
        }
        for raw in &c.wikilinks_raw {
            let dst = resolve_wiki(raw, &idx, &b.known);
            let target = if dst.is_some() { "concept" } else { "missing" };
            out.push(Link {
                src_path: c.path.clone(),
                dst_raw: raw.clone(),
                resolved: dst.is_some(),
                dst_path: dst,
                kind: "wikilink".to_string(),
                target: target.to_string(),
            });
        }
    }
    // Frontmatter edges are appended last, so body-link ordering is untouched.
    let fallback = b.root_fallback();
    for c in &b.concepts {
        for (kind, raw) in fm_paths(&c.frontmatter) {
            if is_external(&raw) {
                continue;
            }
            let (dst, target) = if kind == "source" && is_scope(&raw) {
                (None, "scope")
            } else {
                match resolve_path(&raw, &c.path, targets, &b.dirs, fallback) {
                    PathRes::External => continue,
                    PathRes::Missing => (None, "missing"),
                    PathRes::Spec(p) | PathRes::Root(p) => {
                        let target = classify(&p, b, targets);
                        ((target == "concept").then_some(p), target)
                    }
                }
            };
            out.push(Link {
                src_path: c.path.clone(),
                dst_raw: raw,
                resolved: dst.is_some(),
                dst_path: dst,
                kind,
                target: target.to_string(),
            });
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn link_extraction() {
        let body =
            "see [Orders](orders.md) and [ext](https://x.com) plus [[Concept B|B]] [[b#sec]]";
        assert_eq!(extract_links(body), vec!["orders.md", "https://x.com"]);
        assert_eq!(extract_wikilinks(body), vec!["Concept B", "b#sec"]);
    }

    #[test]
    fn reference_style_links() {
        let body = "See [the new one][NM], the [Spaced][] page, [old] and [in](in.md).\n\
                    A claim.[^fn]\n\
                    \n\
                    [nm]: new.md\n\
                    [spaced]: <my%20concept.md>\n\
                    [old]:old.md \"a title\"\n\
                    [nm]: second-definition-loses.md\n\
                    [unused]: unused.md\n\
                    [^fn]: fn.md\n\
                    ```\n\
                    [old]: fenced.md\n\
                    ```\n";
        // Inline links first, then one row per USED definition, in definition
        // order; the first definition of a label wins.
        assert_eq!(
            extract_links(body),
            vec!["in.md", "new.md", "my%20concept.md", "old.md"]
        );
        // A definition nothing uses produces nothing, and a definition line is
        // not a use of itself.
        assert!(extract_links("[a]: a.md\n[b]: b.md\n").is_empty());
        // Labels fold whitespace runs and ASCII case only.
        assert_eq!(
            extract_links("[Two  Words]\n\n[two words]: t.md"),
            vec!["t.md"]
        );
        assert!(extract_links("[\u{c9}t\u{e9}]\n\n[\u{e9}t\u{e9}]: t.md").is_empty());
        // A label may be used across a line break.
        assert_eq!(
            extract_links("[two\nwords]\n\n[two words]: t.md"),
            vec!["t.md"]
        );
    }

    #[test]
    fn norm_and_resolve() {
        let known: BTreeSet<String> = ["a.md", "sub/b.md", "sub/my file.md"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert_eq!(
            resolve_link("../a.md", "sub/b.md", &known).as_deref(),
            Some("a.md")
        );
        assert_eq!(
            resolve_link("/sub/b.md", "a.md", &known).as_deref(),
            Some("sub/b.md")
        );
        assert_eq!(
            resolve_link("b.md", "sub/x.md", &known).as_deref(),
            Some("sub/b.md")
        );
        assert_eq!(resolve_link("nope.md", "a.md", &known), None);
        // percent-decoded, fragment cut
        assert_eq!(
            resolve_link("sub/my%20file.md#top", "a.md", &known).as_deref(),
            Some("sub/my file.md")
        );
        // `..` past the bundle root is external, not clamped to the root.
        assert_eq!(resolve_link("../a.md", "a.md", &known), None);
        assert_eq!(norm("a/./b//../c"), Some("a/c".to_string()));
        assert_eq!(norm("a/.."), Some(String::new()));
        assert_eq!(norm("a/../.."), None);
    }

    #[test]
    fn percent_decoding() {
        assert_eq!(unquote("my%20concept.md"), "my concept.md");
        assert_eq!(unquote("caf%C3%A9.md"), "caf\u{e9}.md");
        assert_eq!(unquote("%2e%2E/x"), "../x");
        // Not two hex digits: left as written.
        assert_eq!(unquote("100%.md"), "100%.md");
        assert_eq!(unquote("a%2"), "a%2");
        assert_eq!(unquote("a%zz%41"), "a%zzA");
        // Bytes that are not UTF-8 become U+FFFD instead of failing.
        assert_eq!(unquote("%ff.md"), "\u{fffd}.md");
    }

    #[test]
    fn target_states() {
        assert!(matches!(target_path("#top", "a/b.md"), Target::Page));
        assert!(matches!(
            target_path("../../x.md", "a/b.md"),
            Target::External
        ));
        assert!(matches!(
            target_path("%2e%2e/%2e%2e/x.md", "a/b.md"),
            Target::External
        ));
        assert!(matches!(target_path("..", "a/b.md"), Target::Path(p) if p.is_empty()));
        assert!(matches!(target_path("/", "a/b.md"), Target::Path(p) if p.is_empty()));
        assert!(matches!(target_path("c/", "a/b.md"), Target::Path(p) if p == "a/c"));
    }

    #[test]
    fn external_scheme() {
        assert!(is_external("https://x.com"));
        assert!(is_external("mailto:a@b.c"));
        assert!(is_external("//cdn.example.com/x.md"));
        assert!(!is_external("orders.md"));
        assert!(!is_external("metrics/revenue.md"));
        // The scheme test reads only what is before the fragment.
        assert!(!is_external("a.md#see:this"));
    }

    #[test]
    fn path_field_fallback_is_gated() {
        let targets: BTreeSet<String> = ["lib/q.sql", "m/c.md"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let dirs: BTreeSet<String> = ["lib", "m"].iter().map(|s| s.to_string()).collect();
        let res =
            |raw: &str, fallback: bool| resolve_path(raw, "m/c.md", &targets, &dirs, fallback);
        assert!(matches!(res("/lib/q.sql", false), PathRes::Spec(p) if p == "lib/q.sql"));
        assert!(matches!(res("lib/q.sql", true), PathRes::Root(p) if p == "lib/q.sql"));
        assert!(matches!(res("lib/q.sql", false), PathRes::Missing));
        assert!(matches!(res("../lib/", false), PathRes::Spec(p) if p == "lib"));
        assert!(matches!(res("../../q.sql", true), PathRes::External));
        assert!(matches!(res("/nope.sql", true), PathRes::Missing));
    }
}
