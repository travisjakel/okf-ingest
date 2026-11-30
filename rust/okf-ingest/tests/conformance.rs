//! Conformance check: Rust binding vs conformance/expected/*.json.
//! Mirrors conformance/check_py.py — collects every failure, then asserts.
//! Run: cargo test --test conformance

use std::collections::BTreeMap;
use std::fmt::Debug;
use std::fs::File;
use std::path::{Path, PathBuf};

use okf_ingest::{diff, ingest, ppr, round_dec, seeds, DiffSide, Ingested, PprOptions, Severity};
use serde_json::Value;

/// A JSON array of strings.
fn str_list(v: &Value) -> Vec<String> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|x| x.as_str().unwrap().to_string())
        .collect()
}

/// A JSON object of counts (`_note` keys are commentary, not data).
fn count_map(v: &Value) -> BTreeMap<String, u64> {
    v.as_object()
        .unwrap()
        .iter()
        .filter(|(k, _)| !k.starts_with('_'))
        .map(|(k, n)| (k.clone(), n.as_u64().unwrap()))
        .collect()
}

/// How often each value occurs: the `GROUP BY` of the reference checker.
fn tally<'a>(it: impl Iterator<Item = &'a str>) -> BTreeMap<String, u64> {
    let mut m = BTreeMap::new();
    for k in it {
        *m.entry(k.to_string()).or_insert(0) += 1;
    }
    m
}

/// One field of the ingest summary by its name in `expected/*.json`. An
/// unknown name comes back as a marker string, so a key added to an expected
/// file fails here instead of passing unread.
fn summary_value(ing: &Ingested, key: &str) -> Value {
    let s = &ing.summary;
    match key {
        "okf_version" => ing
            .bundle
            .okf_version
            .clone()
            .map_or(Value::Null, Value::from),
        "n_files" => Value::from(s.n_files as u64),
        "n_concepts" => Value::from(s.n_concepts as u64),
        "n_conformant" => Value::from(s.n_conformant as u64),
        "conformant" => Value::from(s.conformant),
        "errors" => Value::from(s.errors as u64),
        "warnings" => Value::from(s.warnings as u64),
        "links_total" => Value::from(s.links_total as u64),
        "links_broken" => Value::from(s.links_broken as u64),
        "not_concepts" => Value::from(s.not_concepts as u64),
        other => Value::String(format!("<no summary field named {other}>")),
    }
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let dst = to.join(entry.file_name());
        if entry.path().is_dir() {
            copy_dir(&entry.path(), &dst);
        } else {
            std::fs::copy(entry.path(), &dst).unwrap();
        }
    }
}

fn here() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../conformance")
}

fn load(rel: &str) -> Value {
    let p = here().join(rel);
    let f = File::open(&p).unwrap_or_else(|e| panic!("cannot open {}: {e}", p.display()));
    serde_json::from_reader(f).unwrap_or_else(|e| panic!("bad JSON {}: {e}", p.display()))
}

#[derive(Default)]
struct Checker {
    fails: Vec<String>,
}

impl Checker {
    fn check<T: PartialEq + Debug>(&mut self, name: &str, got: T, want: T) {
        if got != want {
            self.fails
                .push(format!("{name}: got {got:?} want {want:?}"));
        }
    }
}

#[test]
fn conformance() {
    let here = here();
    let mut c = Checker::default();

    // --- store (conformant) ---
    let ing = ingest(here.join("bundles/store").to_str().unwrap()).unwrap();
    let exp = load("expected/store.json");
    let expb = &exp["bundle"];
    c.check(
        "store.okf_version",
        ing.bundle.okf_version.clone().unwrap_or_default(),
        expb["okf_version"].as_str().unwrap().to_string(),
    );
    c.check(
        "store.n_concepts",
        ing.summary.n_concepts as u64,
        expb["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "store.n_conformant",
        ing.summary.n_conformant as u64,
        expb["n_conformant"].as_u64().unwrap(),
    );
    c.check(
        "store.conformant",
        ing.summary.conformant,
        expb["conformant"].as_bool().unwrap(),
    );
    c.check("store.errors", ing.summary.errors, 0);
    c.check("store.links_total", ing.summary.links_total, 8);
    c.check("store.links_broken", ing.summary.links_broken, 1);
    let got_h = ing
        .bundle
        .concepts
        .iter()
        .find(|x| x.path == "customers.md")
        .map(|x| x.content_hash.clone())
        .unwrap_or_default();
    c.check(
        "store.content_hash[customers.md]",
        got_h,
        exp["content_hashes"]["customers.md"]
            .as_str()
            .unwrap()
            .to_string(),
    );

    // --- fetch path: ingest the same bundle from a tar archive (offline) ---
    {
        let tmp = tempfile::tempdir().unwrap();
        let tar_path = tmp.path().join("store.tar.gz");
        let f = File::create(&tar_path).unwrap();
        let enc = flate2::write::GzEncoder::new(f, flate2::Compression::default());
        let mut b = tar::Builder::new(enc);
        b.append_dir_all("store", here.join("bundles/store"))
            .unwrap();
        b.into_inner().unwrap().finish().unwrap();
        let ing3 = ingest(tar_path.to_str().unwrap()).unwrap();
        c.check("fetch.tar.n_concepts", ing3.summary.n_concepts, 3);
        c.check("fetch.tar.conformant", ing3.summary.conformant, true);
    }

    // --- negative ---
    let ing2 = ingest(here.join("bundles/negative").to_str().unwrap()).unwrap();
    let expn = load("expected/negative.json");
    c.check(
        "negative.conformant",
        ing2.summary.conformant,
        expn["bundle"]["conformant"].as_bool().unwrap(),
    );
    c.check(
        "negative.errors",
        ing2.summary.errors as u64,
        expn["validation"]["errors"].as_u64().unwrap(),
    );
    c.check(
        "negative.n_concepts",
        ing2.summary.n_concepts as u64,
        expn["bundle"]["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "negative.n_conformant",
        ing2.summary.n_conformant as u64,
        expn["bundle"]["n_conformant"].as_u64().unwrap(),
    );
    c.check(
        "negative.not_concepts",
        ing2.summary.not_concepts as u64,
        expn["bundle"]["not_concepts"].as_u64().unwrap(),
    );
    // One file can break two rules (log.md does), so compare path|rule pairs.
    let mut got_err: Vec<String> = ing2
        .findings
        .iter()
        .filter(|f| f.severity == Severity::Error)
        .map(|f| format!("{}|{}", f.path, f.rule))
        .collect();
    got_err.sort();
    let mut want_err: Vec<String> = expn["validation"]["error_rules"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| {
            format!(
                "{}|{}",
                e["path"].as_str().unwrap(),
                e["rule"].as_str().unwrap()
            )
        })
        .collect();
    want_err.sort();
    c.check("negative.error_rules", got_err, want_err);
    c.check(
        "negative.warn_rule_counts",
        tally(
            ing2.findings
                .iter()
                .filter(|f| f.severity == Severity::Warn)
                .map(|f| f.rule.as_str()),
        ),
        count_map(&expn["validation"]["warn_rule_counts"]),
    );
    c.check(
        "negative.not_concepts_list",
        ing2.bundle.not_concepts.clone(),
        str_list(&expn["not_concepts"]),
    );

    // --- wikilinks ---
    let ingw = ingest(here.join("bundles/wikilinks").to_str().unwrap()).unwrap();
    let expw = load("expected/wikilinks.json");
    c.check(
        "wikilinks.n_concepts",
        ingw.summary.n_concepts as u64,
        expw["bundle"]["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "wikilinks.conformant",
        ingw.summary.conformant,
        expw["bundle"]["conformant"].as_bool().unwrap(),
    );
    c.check(
        "wikilinks.links_total",
        ingw.summary.links_total as u64,
        expw["links"]["total"].as_u64().unwrap(),
    );
    c.check(
        "wikilinks.links_broken",
        ingw.summary.links_broken as u64,
        expw["links"]["broken"].as_u64().unwrap(),
    );
    for (key, want) in expw["resolutions"].as_object().unwrap() {
        let (src, raw) = key.split_once('|').unwrap();
        let got = ingw
            .links
            .iter()
            .find(|l| l.src_path == src && l.dst_raw == raw)
            .map(|l| l.dst_path.clone())
            .unwrap_or(None);
        let want_s = want.as_str().map(str::to_string);
        c.check(&format!("wikilinks.{key}"), got, want_s);
    }

    // --- v0.2 (generated/sources/verified; generated.at timestamp fallback) ---
    let ingv = ingest(here.join("bundles/v02").to_str().unwrap()).unwrap();
    let expv = load("expected/v02.json");
    c.check(
        "v02.okf_version",
        ingv.bundle.okf_version.clone().unwrap_or_default(),
        expv["bundle"]["okf_version"].as_str().unwrap().to_string(),
    );
    c.check(
        "v02.n_concepts",
        ingv.summary.n_concepts as u64,
        expv["bundle"]["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "v02.conformant",
        ingv.summary.conformant,
        expv["bundle"]["conformant"].as_bool().unwrap(),
    );
    c.check(
        "v02.errors",
        ingv.summary.errors as u64,
        expv["validation"]["errors"].as_u64().unwrap(),
    );
    c.check(
        "v02.warnings",
        ingv.summary.warnings as u64,
        expv["validation"]["warnings"].as_u64().unwrap(),
    );
    c.check(
        "v02.links_total",
        ingv.summary.links_total as u64,
        expv["links"]["total"].as_u64().unwrap(),
    );
    c.check(
        "v02.links_broken",
        ingv.summary.links_broken as u64,
        expv["links"]["broken"].as_u64().unwrap(),
    );
    for fr in expv["validation"]["forbidden_rules"].as_array().unwrap() {
        let fr = fr.as_str().unwrap();
        let present = ingv.findings.iter().any(|f| f.rule == fr);
        c.check(&format!("v02.no_{fr}"), present, false);
    }
    for (pth, want) in expv["timestamps"].as_object().unwrap() {
        if pth.starts_with('_') {
            continue;
        }
        let got = ingv
            .bundle
            .concepts
            .iter()
            .find(|x| &x.path == pth)
            .and_then(|x| x.timestamp.clone());
        c.check(
            &format!("v02.timestamp[{pth}]"),
            got,
            want.as_str().map(str::to_string),
        );
    }

    // --- v0.2 Attested Computation: SPEC 6.2 frontmatter path fields as edges ---
    let inga = ingest(here.join("bundles/v02_attested").to_str().unwrap()).unwrap();
    let expa = load("expected/v02_attested.json");
    for (key, got) in [
        ("n_files", inga.summary.n_files as u64),
        ("n_concepts", inga.summary.n_concepts as u64),
        ("n_conformant", inga.summary.n_conformant as u64),
    ] {
        c.check(
            &format!("v02a.{key}"),
            got,
            expa["bundle"][key].as_u64().unwrap(),
        );
    }
    c.check(
        "v02a.conformant",
        inga.summary.conformant,
        expa["bundle"]["conformant"].as_bool().unwrap(),
    );
    for (key, got) in [
        ("errors", inga.summary.errors as u64),
        ("warnings", inga.summary.warnings as u64),
    ] {
        c.check(
            &format!("v02a.{key}"),
            got,
            expa["validation"][key].as_u64().unwrap(),
        );
    }
    c.check(
        "v02a.links_total",
        inga.summary.links_total as u64,
        expa["links"]["total"].as_u64().unwrap(),
    );
    c.check(
        "v02a.links_broken",
        inga.summary.links_broken as u64,
        expa["links"]["broken"].as_u64().unwrap(),
    );
    for fr in expa["validation"]["forbidden_rules"].as_array().unwrap() {
        let fr = fr.as_str().unwrap();
        let present = inga.findings.iter().any(|f| f.rule == fr);
        c.check(&format!("v02a.no_{fr}"), present, false);
    }
    for (rl, want) in expa["validation"]["rule_counts"].as_object().unwrap() {
        let got = inga.findings.iter().filter(|f| &f.rule == rl).count() as u64;
        c.check(&format!("v02a.rule[{rl}]"), got, want.as_u64().unwrap());
    }
    for (kd, want) in expa["links"]["by_kind"].as_object().unwrap() {
        let got = inga.links.iter().filter(|l| &l.kind == kd).count() as u64;
        c.check(&format!("v02a.kind[{kd}]"), got, want.as_u64().unwrap());
    }
    for (tg, want) in expa["links"]["by_target"].as_object().unwrap() {
        let got = inga.links.iter().filter(|l| &l.target == tg).count() as u64;
        c.check(&format!("v02a.target[{tg}]"), got, want.as_u64().unwrap());
    }
    for (key, want) in expa["resolutions"].as_object().unwrap() {
        if key.starts_with('_') {
            continue;
        }
        let (src, raw) = key.split_once('|').unwrap();
        let got = inga
            .links
            .iter()
            .find(|l| l.src_path == src && l.dst_raw == raw)
            .and_then(|l| l.dst_path.clone());
        c.check(
            &format!("v02a.{key}"),
            got,
            want.as_str().map(str::to_string),
        );
    }
    for (pth, want) in expa["timestamps"].as_object().unwrap() {
        if pth.starts_with('_') {
            continue;
        }
        let got = inga
            .bundle
            .concepts
            .iter()
            .find(|x| &x.path == pth)
            .and_then(|x| x.timestamp.clone());
        c.check(
            &format!("v02a.timestamp[{pth}]"),
            got,
            want.as_str().map(str::to_string),
        );
    }

    // --- yaml_scalars: YAML 1.2 core-schema booleans, identical everywhere ---
    let ingy = ingest(here.join("bundles/yaml_scalars").to_str().unwrap()).unwrap();
    let expy = load("expected/yaml_scalars.json");
    let fmy = ingy
        .bundle
        .concepts
        .iter()
        .find(|c| c.path == "scalars.md")
        .and_then(|c| c.frontmatter.clone())
        .expect("scalars.md frontmatter");
    for (k, want) in expy["strings_every_binding"].as_object().unwrap() {
        c.check(
            &format!("ys.str[{k}]"),
            fmy.get(k).and_then(|v| v.as_str()).map(str::to_string),
            want.as_str().map(str::to_string),
        );
    }
    for (k, want) in expy["integers_typed_bindings"].as_object().unwrap() {
        c.check(
            &format!("ys.int[{k}]"),
            fmy.get(k).and_then(|v| v.as_i64()),
            want.as_i64(),
        );
    }
    for (k, want) in expy["booleans_typed_bindings"].as_object().unwrap() {
        c.check(
            &format!("ys.bool[{k}]"),
            fmy.get(k).and_then(|v| v.as_bool()),
            want.as_bool(),
        );
    }
    let names: Vec<String> = fmy["parameters"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["name"].as_str().unwrap().to_string())
        .collect();
    let want_names: Vec<String> = expy["parameter_names"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    c.check("ys.parameter_names", names, want_names);

    // --- code_fences: references inside fenced code are not extracted ---
    let ingf = ingest(here.join("bundles/code_fences").to_str().unwrap()).unwrap();
    let expf = load("expected/code_fences.json");
    c.check(
        "cf.n_concepts",
        ingf.summary.n_concepts as u64,
        expf["bundle"]["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "cf.links_total",
        ingf.summary.links_total as u64,
        expf["links"]["total"].as_u64().unwrap(),
    );
    c.check(
        "cf.links_broken",
        ingf.summary.links_broken as u64,
        expf["links"]["broken"].as_u64().unwrap(),
    );
    for bad in expf["must_not_extract"].as_array().unwrap() {
        let bad = bad.as_str().unwrap();
        let present = ingf.links.iter().any(|l| l.dst_raw == bad);
        c.check(&format!("cf.absent[{bad}]"), present, false);
    }
    for (key, want) in expf["must_extract"].as_object().unwrap() {
        if key.starts_with('_') {
            continue;
        }
        let (src, raw) = key.split_once('|').unwrap();
        let got = ingf
            .links
            .iter()
            .find(|l| l.src_path == src && l.dst_raw == raw)
            .and_then(|l| l.dst_path.clone());
        c.check(&format!("cf.{key}"), got, want.as_str().map(str::to_string));
    }

    // --- rank (Personalized PageRank: exact, deterministic, parity-locked) ---
    let ingr = ingest(here.join("bundles/store").to_str().unwrap()).unwrap();
    let expr = load("expected/rank.json");
    let ranked = ppr(
        &ingr,
        &[expr["start"].as_str().unwrap()],
        &PprOptions {
            damping: expr["damping"].as_f64().unwrap(),
            ..Default::default()
        },
    )
    .unwrap();
    let got_rank: Vec<(String, f64)> = ranked
        .iter()
        .take(10)
        .map(|r| (r.path.clone(), round_dec(r.score, 8)))
        .collect();
    let want_rank: Vec<(String, f64)> = expr["ranking"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| {
            (
                r["path"].as_str().unwrap().to_string(),
                r["score"].as_f64().unwrap(),
            )
        })
        .collect();
    c.check("rank.ranking", got_rank, want_rank);

    // --- query seeding (lexical seeds -> multi-seed PPR, parity-locked) ---
    let expq = load("expected/query.json");
    let got_seeds = seeds(&ingr, expq["query"].as_str().unwrap(), 5);
    let got_seed_pairs: Vec<(String, f64)> = got_seeds
        .iter()
        .map(|s| (s.path.clone(), s.score))
        .collect();
    let want_seed_pairs: Vec<(String, f64)> = expq["seeds"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| {
            (
                r["path"].as_str().unwrap().to_string(),
                r["score"].as_f64().unwrap(),
            )
        })
        .collect();
    c.check("query.seeds", got_seed_pairs, want_seed_pairs);
    let starts: Vec<&str> = got_seeds.iter().map(|s| s.path.as_str()).collect();
    let weights: Vec<f64> = got_seeds.iter().map(|s| s.score).collect();
    let qr = ppr(
        &ingr,
        &starts,
        &PprOptions {
            weights: Some(weights),
            ..Default::default()
        },
    )
    .unwrap();
    let got_qr: Vec<(String, f64)> = qr
        .iter()
        .take(10)
        .map(|r| (r.path.clone(), round_dec(r.score, 8)))
        .collect();
    let want_qr: Vec<(String, f64)> = expq["ranking"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| {
            (
                r["path"].as_str().unwrap().to_string(),
                r["score"].as_f64().unwrap(),
            )
        })
        .collect();
    c.check("query.ranking", got_qr, want_qr);

    // --- diff (deterministic concept-level changelog) ---
    let da = here.join("bundles/diff_a");
    let db = here.join("bundles/diff_b");
    let dd = diff(DiffSide::Dir(&da), DiffSide::Dir(&db)).unwrap();
    let expd = load("expected/diff.json");
    let want_list = |k: &str| -> Vec<String> {
        expd[k]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect()
    };
    c.check(
        "diff.identical",
        dd.identical,
        expd["identical"].as_bool().unwrap(),
    );
    c.check("diff.added", dd.added.clone(), want_list("added"));
    c.check("diff.removed", dd.removed.clone(), want_list("removed"));
    c.check("diff.changed", dd.changed.clone(), want_list("changed"));
    let fmt_field = |xs: &[okf_ingest::FieldChange]| -> Vec<String> {
        xs.iter()
            .map(|t| {
                format!(
                    "{}|{}|{}",
                    t.path,
                    t.from.as_deref().unwrap_or("None"),
                    t.to.as_deref().unwrap_or("None")
                )
            })
            .collect()
    };
    c.check(
        "diff.type_changed",
        fmt_field(&dd.type_changed),
        want_list("type_changed"),
    );
    c.check(
        "diff.retitled",
        fmt_field(&dd.retitled),
        want_list("retitled"),
    );
    let fmt_edge = |xs: &[okf_ingest::EdgeDelta]| -> Vec<String> {
        xs.iter()
            .map(|l| format!("{}|{}", l.src_path, l.dst))
            .collect()
    };
    c.check(
        "diff.links_added",
        fmt_edge(&dd.links_added),
        want_list("links_added"),
    );
    c.check(
        "diff.links_removed",
        fmt_edge(&dd.links_removed),
        want_list("links_removed"),
    );
    c.check(
        "diff.broken_added",
        fmt_edge(&dd.broken_added),
        want_list("broken_added"),
    );
    c.check(
        "diff.broken_fixed",
        fmt_edge(&dd.broken_fixed),
        want_list("broken_fixed"),
    );
    // drift mode: an ingest diffed against its own source directory is identical
    let ingd = ingest(da.to_str().unwrap()).unwrap();
    let d0 = diff(DiffSide::Ingested(&ingd), DiffSide::Dir(&da)).unwrap();
    c.check("diff.drift_identical", d0.identical, true);

    // --- okfignore: `.okfignore` excludes files from the CONCEPT set, not from
    // the tree. Every path in `ignored` carries no frontmatter at all, so
    // `errors == 0` is only reachable if each rule of the grammar matched.
    let ingi = ingest(here.join("bundles/okfignore").to_str().unwrap()).unwrap();
    let expi = load("expected/okfignore.json");
    let strs = |v: &serde_json::Value, k: &str| -> Vec<String> {
        v[k].as_array()
            .unwrap()
            .iter()
            .map(|x| x.as_str().unwrap().to_string())
            .collect()
    };
    c.check(
        "ign.n_files",
        ingi.summary.n_files as u64,
        expi["bundle"]["n_files"].as_u64().unwrap(),
    );
    c.check(
        "ign.n_concepts",
        ingi.summary.n_concepts as u64,
        expi["bundle"]["n_concepts"].as_u64().unwrap(),
    );
    c.check(
        "ign.conformant",
        ingi.summary.conformant,
        expi["bundle"]["conformant"].as_bool().unwrap(),
    );
    c.check(
        "ign.errors",
        ingi.summary.errors as u64,
        expi["bundle"]["errors"].as_u64().unwrap(),
    );
    c.check(
        "ign.links_total",
        ingi.summary.links_total as u64,
        expi["bundle"]["links_total"].as_u64().unwrap(),
    );
    c.check(
        "ign.links_broken",
        ingi.summary.links_broken as u64,
        expi["bundle"]["links_broken"].as_u64().unwrap(),
    );
    // Every ignored file carries no frontmatter, so each one a pattern failed
    // to cover would be counted here (it is no longer an error: SPEC 3.2).
    c.check(
        "ign.not_concepts",
        ingi.summary.not_concepts as u64,
        expi["bundle"]["not_concepts"].as_u64().unwrap(),
    );
    c.check(
        "ign.ignored",
        ingi.bundle.ignored.clone(),
        strs(&expi, "ignored"),
    );
    let mut got_c: Vec<String> = ingi
        .bundle
        .concepts
        .iter()
        .filter(|x| !x.reserved)
        .map(|x| x.path.clone())
        .collect();
    got_c.sort();
    c.check("ign.concepts", got_c, strs(&expi, "concepts"));
    let mut got_r: Vec<String> = ingi
        .bundle
        .concepts
        .iter()
        .filter(|x| x.reserved)
        .map(|x| x.path.clone())
        .collect();
    got_r.sort();
    c.check(
        "ign.reserved_still_read",
        got_r,
        strs(&expi, "reserved_still_read"),
    );
    // An ignored file stays an ordinary file in the tree, so a reference to it
    // resolves (as a non-concept) instead of breaking.
    c.check(
        "ign.files_contains",
        ingi.bundle
            .files
            .contains(expi["files_contains"].as_str().unwrap()),
        true,
    );
    c.check(
        "ign.files_excludes",
        ingi.bundle
            .files
            .contains(expi["files_excludes"].as_str().unwrap()),
        false,
    );
    let mut infos: Vec<String> = ingi
        .findings
        .iter()
        .filter(|f| f.severity == Severity::Info)
        .map(|f| format!("{}|{}", f.path, f.rule))
        .collect();
    infos.sort();
    let want_infos: Vec<String> = expi["info_rules"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| {
            format!(
                "{}|{}",
                v["path"].as_str().unwrap(),
                v["rule"].as_str().unwrap()
            )
        })
        .collect();
    c.check("ign.info_rules", infos, want_infos);

    // --- OKF v0.3: one fixture, one concept per rule that v0.3 changed. The
    // core part only: the `r_python_only` block (catalog metadata, trust,
    // computations, doctor, context, untyped = "keep") is the R and Python
    // surface.
    let ing3 = ingest(here.join("bundles/v03").to_str().unwrap()).unwrap();
    let exv = load("expected/v03.json");
    for (k, want) in exv["bundle"].as_object().unwrap() {
        if k.starts_with('_') {
            continue;
        }
        c.check(&format!("v03.{k}"), summary_value(&ing3, k), want.clone());
    }
    c.check(
        "v03.root_fallback",
        ing3.bundle.root_fallback(),
        exv["root_fallback"].as_bool().unwrap(),
    );
    c.check(
        "v03.not_concepts",
        ing3.bundle.not_concepts.clone(),
        str_list(&exv["not_concepts"]),
    );
    let mut got_c3: Vec<String> = ing3
        .bundle
        .concepts
        .iter()
        .filter(|x| !x.reserved)
        .map(|x| x.path.clone())
        .collect();
    got_c3.sort();
    c.check("v03.concepts", got_c3, str_list(&exv["concepts"]));
    // Exact maps over ALL findings and ALL link rows: a rule, kind or target
    // that the expected file does not name is a failure too.
    let rc3 = tally(ing3.findings.iter().map(|f| f.rule.as_str()));
    c.check(
        "v03.rule_counts",
        rc3.clone(),
        count_map(&exv["validation"]["rule_counts"]),
    );
    for fr in str_list(&exv["validation"]["forbidden_rules"]) {
        c.check(&format!("v03.no_{fr}"), rc3.contains_key(&fr), false);
    }
    c.check(
        "v03.by_kind",
        tally(ing3.links.iter().map(|l| l.kind.as_str())),
        count_map(&exv["links"]["by_kind"]),
    );
    c.check(
        "v03.by_target",
        tally(ing3.links.iter().map(|l| l.target.as_str())),
        count_map(&exv["links"]["by_target"]),
    );
    // src|raw -> dst_path. The row must exist AND map to the expected value:
    // a null that is expected is a row that resolves to no concept, not a row
    // that is absent.
    let r3: BTreeMap<String, Option<String>> = ing3
        .links
        .iter()
        .map(|l| (format!("{}|{}", l.src_path, l.dst_raw), l.dst_path.clone()))
        .collect();
    for (key, want) in exv["resolutions"].as_object().unwrap() {
        if key.starts_with('_') {
            continue;
        }
        c.check(&format!("v03.has[{key}]"), r3.contains_key(key), true);
        c.check(
            &format!("v03.{key}"),
            r3.get(key).cloned().flatten(),
            want.as_str().map(str::to_string),
        );
    }
    for (src, n) in exv["link_rows_from"].as_object().unwrap() {
        if src.starts_with('_') {
            continue;
        }
        c.check(
            &format!("v03.rows_from[{src}]"),
            ing3.links.iter().filter(|l| &l.src_path == src).count() as u64,
            n.as_u64().unwrap(),
        );
    }
    for bad in str_list(&exv["must_not_extract"]) {
        let present = ing3.links.iter().any(|l| l.dst_raw == bad);
        c.check(&format!("v03.absent[{bad}]"), present, false);
    }

    // --- The root fallback is gated on the DECLARED version (SPEC 6.2, 12.1).
    // The v02_attested bundle declares none, so its six bare root-relative
    // paths resolve and are reported as path_root_relative. Declare 0.3 on a
    // copy of the same files and every one of them is a broken reference.
    c.check("v02a.root_fallback", inga.bundle.root_fallback(), true);
    {
        let tmp = tempfile::tempdir().unwrap();
        let cp = tmp.path().join("v02_attested");
        copy_dir(&here.join("bundles/v02_attested"), &cp);
        let ix = cp.join("index.md");
        let tx = std::fs::read_to_string(&ix).unwrap();
        c.check(
            "fallback_gate.fixture_declares_no_version",
            tx.starts_with("---"),
            false,
        );
        std::fs::write(&ix, format!("---\nokf_version: \"0.3\"\n---\n\n{tx}")).unwrap();
        let ingg = ingest(cp.to_str().unwrap()).unwrap();
        c.check(
            "fallback_gate.root_fallback",
            ingg.bundle.root_fallback(),
            false,
        );
        let rcg = tally(ingg.findings.iter().map(|f| f.rule.as_str()));
        let exp_rc = &expa["validation"]["rule_counts"];
        c.check(
            "fallback_gate.path_root_relative",
            rcg.get("path_root_relative").copied().unwrap_or(0),
            0,
        );
        c.check(
            "fallback_gate.broken_reference",
            rcg.get("broken_reference").copied().unwrap_or(0),
            exp_rc["broken_reference"].as_u64().unwrap()
                + exp_rc["path_root_relative"].as_u64().unwrap(),
        );
    }

    assert!(c.fails.is_empty(), "FAIL\n  {}", c.fails.join("\n  "));
    println!("PASS — Rust binding conformant on all fixtures");
}

/// Cross-binding aid, not a gate: writes every link row and every finding of
/// one bundle as sorted JSON, to compare with another binding's rows.
///
/// Run: `OKF_DUMP_BUNDLE=<dir> OKF_DUMP_OUT=<file> cargo test --test
/// conformance dump_rows -- --ignored`. Without `OKF_DUMP_BUNDLE` it reads the
/// v03 fixture; without `OKF_DUMP_OUT` it prints.
#[test]
#[ignore = "a dump for cross-binding comparison, not an assertion"]
fn dump_rows() {
    let dir = std::env::var("OKF_DUMP_BUNDLE")
        .map(PathBuf::from)
        .unwrap_or_else(|_| here().join("bundles/v03"));
    let ing = ingest(dir.to_str().unwrap()).unwrap();
    let mut links: Vec<Value> = ing
        .links
        .iter()
        .map(|l| serde_json::json!([l.src_path, l.dst_raw, l.dst_path, l.kind, l.target]))
        .collect();
    links.sort_by_key(|v| v.to_string());
    let mut findings: Vec<Value> = ing
        .findings
        .iter()
        .map(|f| serde_json::json!([f.path, f.severity.as_str(), f.rule]))
        .collect();
    findings.sort_by_key(|v| v.to_string());
    let concepts: Vec<Value> = ing
        .bundle
        .concepts
        .iter()
        .map(|x| {
            serde_json::json!([
                x.path,
                x.reserved,
                x.kind,
                x.title,
                x.timestamp,
                x.parse_error,
                x.content_hash
            ])
        })
        .collect();
    let doc = serde_json::json!({
        "links": links,
        "findings": findings,
        "not_concepts": ing.bundle.not_concepts,
        "dirs": ing.bundle.dirs,
        "concepts": concepts,
        "root_fallback": ing.bundle.root_fallback(),
        "okf_version": ing.bundle.okf_version,
    });
    let text = serde_json::to_string_pretty(&doc).unwrap();
    match std::env::var("OKF_DUMP_OUT") {
        Ok(out) => std::fs::write(out, text).unwrap(),
        Err(_) => println!("{text}"),
    }
}
