//! Bundle reading — mirrors `py/okf/okf.py::read_bundle`.
//!
//! Parity rules: hidden directories (`.git`, `.github`, …) are skipped; only
//! `*.md` files not starting with `.`; concepts sorted by bundle-relative
//! forward-slash path in byte order (== code-point order == the catalog's
//! `ORDER BY path`).

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf, MAIN_SEPARATOR as MAIN_SEP};

use crate::ignore;
use crate::links::{extract_links, extract_wikilinks};
use crate::model::{Bundle, Concept, OkfError, SourceKind, RESERVED};
use crate::parse::{content_hash, meta_get, parse_text, scalar_str, yaml_to_json};

/// Canonicalize to a forward-slash string, stripping the Windows `\\?\` prefix.
fn canon_str(root: &Path) -> std::io::Result<String> {
    let c = fs::canonicalize(root)?;
    let s = c.to_string_lossy().replace('\\', "/");
    Ok(s.strip_prefix("//?/").map(str::to_string).unwrap_or(s))
}

fn walk_md(dir: &Path, out: &mut Vec<PathBuf>, all: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().to_string();
        let path = entry.path();
        if path.is_dir() {
            if !name.starts_with('.') {
                walk_md(&path, out, all)?;
            }
        } else if !name.starts_with('.') {
            all.push(path.clone());
            if name.ends_with(".md") {
                out.push(path);
            }
        }
    }
    Ok(())
}

/// Read an OKF bundle directory into memory.
pub fn read_bundle(
    root: &Path,
    bundle_id: Option<&str>,
    source_kind: SourceKind,
) -> Result<Bundle, OkfError> {
    let root_str = canon_str(root)?;
    let root_path = PathBuf::from(&root_str);
    let mut files: Vec<PathBuf> = Vec::new();
    let mut all_paths = Vec::new();
    walk_md(&root_path, &mut files, &mut all_paths)?;
    let mut all_files: BTreeSet<String> = BTreeSet::new();
    for f in &all_paths {
        if let Ok(r) = f.strip_prefix(&root_path) {
            all_files.insert(r.to_string_lossy().replace(MAIN_SEP, "/"));
        }
    }

    // `.okfignore` drops files from the CONCEPT set only; they stay in
    // `all_files`, so a reference to one still resolves — as a non-concept file.
    let irules = ignore::rules(&root_path);
    let mut ignored: Vec<String> = Vec::new();
    if !irules.is_empty() {
        let mut keep = Vec::with_capacity(files.len());
        for f in files {
            let rel = match f.strip_prefix(&root_path) {
                Ok(r) => r.to_string_lossy().replace(MAIN_SEP, "/"),
                Err(_) => {
                    keep.push(f);
                    continue;
                }
            };
            if ignore::is_ignored(&rel, &irules) {
                ignored.push(rel);
            } else {
                keep.push(f);
            }
        }
        files = keep;
        ignored.sort();
    }

    let mut concepts: Vec<Concept> = Vec::with_capacity(files.len());
    let mut not_concepts: Vec<String> = Vec::new();
    for f in &files {
        let rel = f
            .strip_prefix(&root_path)
            .map_err(|e| OkfError::msg(e.to_string()))?
            .to_string_lossy()
            .replace('\\', "/");
        // Lossy on purpose: one file that is not valid UTF-8 must not stop the
        // read of a whole bundle. Its bad bytes become U+FFFD and it is read
        // like any other.
        let text = String::from_utf8_lossy(&fs::read(f)?).into_owned();
        let p = parse_text(&text);
        let basename = rel.rsplit('/').next().unwrap_or(&rel);
        let reserved = RESERVED.contains(&basename);
        let (kind, title, description, resource, tags, timestamp, frontmatter) = match &p.meta {
            Some(h) => (
                // A list or mapping is not a type, and neither is a value that
                // is empty once trimmed (SPEC 3.2: "a non-empty `type`").
                meta_get(h, "type")
                    .and_then(scalar_str)
                    .filter(|t| !t.trim().is_empty()),
                meta_get(h, "title").and_then(scalar_str),
                meta_get(h, "description").and_then(scalar_str),
                meta_get(h, "resource").and_then(scalar_str),
                meta_get(h, "tags").map(yaml_to_json),
                // OKF v0.2: fall back to `generated: {by, at}` when the
                // legacy `timestamp` is absent (spec section 13).
                meta_get(h, "timestamp").and_then(scalar_str).or_else(|| {
                    meta_get(h, "generated").and_then(|g| match g {
                        yaml_rust2::Yaml::Hash(gh) => meta_get(gh, "at").and_then(scalar_str),
                        _ => None,
                    })
                }),
                {
                    let mut m = serde_json::Map::new();
                    for (k, v) in h.iter() {
                        m.insert(scalar_str(k).unwrap_or_default(), yaml_to_json(v));
                    }
                    Some(m)
                },
            ),
            None => (None, None, None, None, None, None, None),
        };
        // SPEC 3.2: a `.md` file with no frontmatter, or with no non-empty
        // `type`, is not a concept. It is skipped (it stays in the file set, so
        // a link to it still resolves) and it does not affect conformance. A
        // block that is present but does not parse is a different thing: that
        // is a conformance error (SPEC 11.1) and stays in, carrying its error.
        if !reserved && kind.is_none() && matches!(p.err, None | Some("no_frontmatter")) {
            not_concepts.push(rel);
            continue;
        }
        concepts.push(Concept {
            reserved,
            path: rel,
            kind,
            title,
            description,
            resource,
            tags,
            timestamp,
            links_raw: extract_links(&p.body),
            wikilinks_raw: extract_wikilinks(&p.body),
            content_hash: content_hash(&p.body),
            body: p.body,
            frontmatter,
            parse_error: p.err.map(str::to_string),
        });
    }
    concepts.sort_by(|a, b| a.path.cmp(&b.path));
    not_concepts.sort();

    let known: BTreeSet<String> = concepts.iter().map(|c| c.path.clone()).collect();
    // Every ancestor directory of every file in the tree.
    let mut dirs: BTreeSet<String> = BTreeSet::new();
    for fp in &all_files {
        let mut end = 0;
        while let Some(i) = fp[end..].find('/') {
            dirs.insert(fp[..end + i].to_string());
            end += i + 1;
        }
    }
    let okf_version = concepts
        .iter()
        .find(|c| c.path == "index.md")
        .and_then(|c| c.frontmatter.as_ref())
        .and_then(|fm| fm.get("okf_version"))
        .and_then(json_scalar);
    let bundle_id = match bundle_id {
        Some(b) => b.to_string(),
        None => content_hash(&root_str),
    };
    Ok(Bundle {
        bundle_id,
        root: root_str,
        okf_version,
        source_kind,
        concepts,
        known,
        files: all_files,
        ignored,
        not_concepts,
        dirs,
    })
}

/// JSON value -> string, mirroring `_s` on the frontmatter map (`None` for
/// arrays/objects/null). Kept private to `okf_version` lookup; scalar fields
/// come straight from YAML via [`scalar_str`].
fn json_scalar(v: &serde_json::Value) -> Option<String> {
    match v {
        serde_json::Value::String(s) => Some(s.clone()),
        serde_json::Value::Number(n) => Some(n.to_string()),
        serde_json::Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(root: &Path, rel: &str, data: &[u8]) {
        let p = root.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, data).unwrap();
    }

    #[test]
    fn concept_discovery_and_dirs() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(root, "index.md", b"# Index\n");
        write(
            root,
            "a/b/typed.md",
            b"---\ntype: Note\n---\nx [r](../../README.md)\n",
        );
        write(
            root,
            "notype.md",
            b"---\ntitle: no type\n---\n[t](a/b/typed.md)\n",
        );
        write(root, "README.md", b"# plain\n");
        write(root, "blank.md", b"---\ntype: \"  \"\n---\nx\n");
        write(root, "list.md", b"---\ntype: [A, B]\n---\nx\n");
        write(root, "empty.md", b"---\n---\nx\n");
        write(root, "broken.md", b"---\ntype: Note\n");
        write(root, "dup.md", b"---\ntype: A\ntype: B\n---\nx\n");
        write(root, "a/data.sql", b"select 1\n");
        let b = read_bundle(root, None, SourceKind::Dir).unwrap();
        // Byte order: "README.md" sorts before every lowercase name.
        assert_eq!(
            b.not_concepts,
            ["README.md", "blank.md", "empty.md", "list.md", "notype.md"]
        );
        // A block that is present and does not parse stays a concept
        // candidate, so its error has a path.
        let paths: Vec<&str> = b.concepts.iter().map(|c| c.path.as_str()).collect();
        assert_eq!(paths, ["a/b/typed.md", "broken.md", "dup.md", "index.md"]);
        let err = |p: &str| {
            b.concepts
                .iter()
                .find(|c| c.path == p)
                .and_then(|c| c.parse_error.clone())
        };
        assert_eq!(err("broken.md").as_deref(), Some("unclosed_frontmatter"));
        assert_eq!(err("dup.md").as_deref(), Some("duplicate_key"));
        // A file that is not a concept is still a file of the bundle.
        assert!(b.files.contains("README.md") && b.files.contains("notype.md"));
        assert!(!b.known.contains("notype.md"));
        let dirs: Vec<&str> = b.dirs.iter().map(String::as_str).collect();
        assert_eq!(dirs, ["a", "a/b"]);
    }

    #[test]
    fn invalid_utf8_does_not_stop_the_read() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        write(root, "good.md", b"---\ntype: Note\n---\nfine\n");
        write(
            root,
            "bad.md",
            b"---\ntype: Note\ntitle: a \xff byte\n---\nbody \xc3\x28 end\n",
        );
        let b = read_bundle(root, None, SourceKind::Dir).unwrap();
        assert_eq!(b.concepts.len(), 2);
        let bad = b.concepts.iter().find(|c| c.path == "bad.md").unwrap();
        assert_eq!(bad.parse_error, None);
        assert_eq!(bad.title.as_deref(), Some("a \u{fffd} byte"));
        assert_eq!(bad.body, "body \u{fffd}( end");
    }
}
