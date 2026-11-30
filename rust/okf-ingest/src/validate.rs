//! OKF validation rules — mirrors `py/okf/okf.py::validate` verbatim.
//!
//! Errors are exactly the conformance failures SPEC 11.1 names: a frontmatter
//! block that is not a YAML mapping with unique keys, and a reserved file that
//! breaks section 8 or 9. Everything else is a warning or an info note.

use std::collections::BTreeSet;
use std::sync::OnceLock;

use regex::Regex;

use crate::links::{fm_paths, is_external, is_scope, links, mask_fences, resolve_path, PathRes};
use crate::model::{Bundle, Concept, Finding, Severity};

// SPEC 5: every timestamp-valued key is an ISO 8601 datetime with an explicit
// UTC offset. Upstream made this literal on 2026-08-21 and the reference
// bundles now emit "+00:00", so a trailing-Z-only pattern rejected 44 of 44
// conformant concepts. A bare local datetime still fails: the offset is the point.
fn re_iso() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$").unwrap()
    })
}

// SPEC 5 (v0.3): the other valid form is an RFC 3339 full-date, which means
// the start of that day in UTC. Also the only valid text of a `log.md` date
// heading (SPEC 9).
fn re_date_only() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^\d{4}-\d{2}-\d{2}$").unwrap())
}

fn ts_ok(ts: &str) -> bool {
    re_iso().is_match(ts) || re_date_only().is_match(ts)
}

fn add(out: &mut Vec<Finding>, path: &str, sev: Severity, rule: &str, msg: String) {
    out.push(Finding {
        path: path.to_string(),
        severity: sev,
        rule: rule.to_string(),
        message: msg,
    });
}

/// SPEC 11.1 rule 2: a reserved file agrees with section 8 or 9.
fn validate_reserved(c: &Concept, out: &mut Vec<Finding>) {
    let name = c.path.rsplit('/').next().unwrap_or(&c.path);
    let err = c.parse_error.as_deref();
    // A frontmatter block is present whenever the text opens with one, whether
    // or not it parses.
    let has_fm = err != Some("no_frontmatter");
    if name == "index.md" {
        if c.path.contains('/') {
            if has_fm {
                add(
                    out,
                    &c.path,
                    Severity::Error,
                    "index_frontmatter",
                    "an index.md below the bundle root has no frontmatter (SPEC 8)".to_string(),
                );
            }
        } else if err == Some("duplicate_key") {
            add(
                out,
                &c.path,
                Severity::Error,
                "duplicate_key",
                "frontmatter repeats a key; keys must be unique (SPEC 4)".to_string(),
            );
        } else if let Some(e) = err.filter(|e| *e != "no_frontmatter") {
            add(
                out,
                &c.path,
                Severity::Error,
                "frontmatter_unparseable",
                format!("frontmatter does not parse as a YAML mapping ({e})"),
            );
        }
        return;
    }
    if has_fm {
        add(
            out,
            &c.path,
            Severity::Error,
            "log_frontmatter",
            "log.md has no frontmatter (SPEC 9)".to_string(),
        );
    }
    // Fences are masked first: a `## ` line inside a code block is not a
    // heading. One finding for the file, however many headings are wrong.
    let masked = mask_fences(&c.body);
    let bad: Vec<&str> = masked
        .split('\n')
        .filter_map(|line| line.strip_prefix("## "))
        .map(str::trim)
        .filter(|text| !re_date_only().is_match(text))
        .collect();
    if let Some(first) = bad.first() {
        let shown: String = first.chars().take(60).collect();
        add(
            out,
            &c.path,
            Severity::Error,
            "log_heading_not_date",
            format!(
                "{} log.md date heading(s) are not YYYY-MM-DD (SPEC 9); first: {shown}",
                bad.len()
            ),
        );
    }
}

pub fn validate(b: &Bundle) -> Vec<Finding> {
    let mut out: Vec<Finding> = Vec::new();

    for p in &b.not_concepts {
        add(
            &mut out,
            p,
            Severity::Warn,
            "not_a_concept",
            "no frontmatter or no non-empty type, so not a concept (SPEC 3.2); skipped. \
             List it in .okfignore to say so on purpose"
                .to_string(),
        );
    }

    for c in &b.concepts {
        if c.reserved {
            validate_reserved(c, &mut out);
            continue;
        }
        match c.parse_error.as_deref() {
            Some("duplicate_key") => {
                add(
                    &mut out,
                    &c.path,
                    Severity::Error,
                    "duplicate_key",
                    "frontmatter repeats a key; keys must be unique (SPEC 4)".to_string(),
                );
                continue;
            }
            Some(err) => {
                add(
                    &mut out,
                    &c.path,
                    Severity::Error,
                    "frontmatter_unparseable",
                    format!("frontmatter does not parse as a YAML mapping ({err})"),
                );
                continue;
            }
            None => {}
        }
        // `read_bundle` never yields a typeless concept (SPEC 3.2 makes such a
        // file not a concept), so this fires only for a bundle built by hand.
        // The reference reports the same rule for its `untyped = "keep"` mode.
        if c.kind.is_none() {
            add(
                &mut out,
                &c.path,
                Severity::Warn,
                "untyped_concept",
                "no non-empty type; not a concept under SPEC 3.2".to_string(),
            );
        }
        if c.title.is_none() {
            add(
                &mut out,
                &c.path,
                Severity::Warn,
                "missing_title",
                "recommended field title absent".to_string(),
            );
        }
        if c.description.is_none() {
            add(
                &mut out,
                &c.path,
                Severity::Warn,
                "missing_description",
                "recommended field description absent".to_string(),
            );
        }
        match &c.timestamp {
            None => add(
                &mut out,
                &c.path,
                Severity::Warn,
                "missing_timestamp",
                "recommended field timestamp absent".to_string(),
            ),
            Some(ts) if !ts_ok(ts) => add(
                &mut out,
                &c.path,
                Severity::Warn,
                "timestamp_not_iso8601",
                format!("timestamp not ISO-8601: {ts}"),
            ),
            _ => {}
        }
    }

    let lk_all = links(b);
    for lk in &lk_all {
        match lk.target.as_str() {
            "concept" | "scope" | "dir" => {}
            // The target exists, it is simply not a concept (an attester .py, a
            // computation .sql, a README). SPEC 3.2 and 6.1 expect exactly this.
            "file" => add(
                &mut out,
                &lk.src_path,
                Severity::Info,
                "non_concept_target",
                format!("reference resolves to a non-concept file: {}", lk.dst_raw),
            ),
            _ if lk.kind == "body" || lk.kind == "wikilink" => add(
                &mut out,
                &lk.src_path,
                Severity::Warn,
                "broken_link",
                format!("unresolved link: {}", lk.dst_raw),
            ),
            _ => add(
                &mut out,
                &lk.src_path,
                Severity::Warn,
                "broken_reference",
                format!("unresolved {} path: {}", lk.kind, lk.dst_raw),
            ),
        }
    }

    // A path field that resolves only against the bundle root. Only a bundle
    // that declares 0.2 or earlier (or nothing) gets here: SPEC 6.2 keeps that
    // reading as a fallback for it, and a 0.3 bundle's bare path is simply
    // missing.
    if b.root_fallback() {
        let targets = if b.files.is_empty() {
            &b.known
        } else {
            &b.files
        };
        for c in &b.concepts {
            for (kind, raw) in fm_paths(&c.frontmatter) {
                if is_external(&raw) || (kind == "source" && is_scope(&raw)) || raw.starts_with('/')
                {
                    continue;
                }
                if let PathRes::Root(_) = resolve_path(&raw, &c.path, targets, &b.dirs, true) {
                    add(
                        &mut out,
                        &c.path,
                        Severity::Info,
                        "path_root_relative",
                        format!(
                            "{kind} path resolves only from the bundle root, through the \
                             v0.2 fallback; write it as /{raw} (SPEC 6.2)"
                        ),
                    );
                }
            }
        }
    }

    // orphan concepts (Karpathy-style lint): non-reserved, parseable, no inbound link
    let inbound: BTreeSet<&str> = lk_all
        .iter()
        .filter_map(|l| l.dst_path.as_deref())
        .collect();
    for c in &b.concepts {
        if c.reserved || c.parse_error.is_some() {
            continue;
        }
        if !inbound.contains(c.path.as_str()) {
            add(
                &mut out,
                &c.path,
                Severity::Warn,
                "orphan",
                "no inbound links (orphan concept)".to_string(),
            );
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timestamp_forms() {
        assert!(ts_ok("2026-06-22T00:00:00Z"));
        assert!(ts_ok("2026-06-22T00:00:00.5+00:00"));
        assert!(ts_ok("2026-06-22"));
        // A local date-time carries no offset, and the offset is the point.
        assert!(!ts_ok("2026-06-22T00:00:00"));
        assert!(!ts_ok("2026-06-22 00:00:00Z"));
        assert!(!ts_ok("22/06/2026"));
    }
}
