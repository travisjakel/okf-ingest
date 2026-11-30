#!/usr/bin/env python3
"""Conformance check: Python binding vs conformance/expected/*.json.
Run: python conformance/check_py.py  (exit 0 = pass)."""
import os, sys, json, shutil, tempfile
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "py"))
import okf.okf as okf

HERE = os.path.dirname(__file__)
fails = []

def check(name, got, want):
    if got != want:
        fails.append(f"{name}: got {got!r} want {want!r}")

# --- store (conformant) ---
con, s = okf.ingest(os.path.join(HERE, "bundles", "store"))
exp = json.load(open(os.path.join(HERE, "expected", "store.json")))["bundle"]
ver = con.execute("SELECT okf_version FROM okf_bundle").fetchone()[0]
check("store.okf_version", ver, exp["okf_version"])
check("store.n_concepts", s["n_concepts"], exp["n_concepts"])
check("store.n_conformant", s["n_conformant"], exp["n_conformant"])
check("store.conformant", s["conformant"], exp["conformant"])
check("store.errors", s["errors"], 0)
check("store.links_total", s["links_total"], 8)
check("store.links_broken", s["links_broken"], 1)

# cross-language content-hash parity lock
exp_h = json.load(open(os.path.join(HERE, "expected", "store.json")))["content_hashes"]
got_h = con.execute(
    "SELECT content_hash FROM okf_concept WHERE path='customers.md'").fetchone()[0]
check("store.content_hash[customers.md]", got_h, exp_h["customers.md"])
con.close()

# --- fetch path: ingest the same bundle from a tar archive (offline) ---
_tmp = tempfile.mkdtemp()
_tar = shutil.make_archive(os.path.join(_tmp, "store"), "gztar",
                           os.path.join(HERE, "bundles"), "store")
con3, s3 = okf.ingest(_tar)
check("fetch.tar.n_concepts", s3["n_concepts"], 3)
check("fetch.tar.conformant", s3["conformant"], True)
con3.close()
shutil.rmtree(_tmp, ignore_errors=True)

# --- negative ---
con2, s2 = okf.ingest(os.path.join(HERE, "bundles", "negative"))
expn = json.load(open(os.path.join(HERE, "expected", "negative.json")))
check("negative.conformant", s2["conformant"], expn["bundle"]["conformant"])
check("negative.errors", s2["errors"], expn["validation"]["errors"])
check("negative.n_concepts", s2["n_concepts"], expn["bundle"]["n_concepts"])
check("negative.n_conformant", s2["n_conformant"], expn["bundle"]["n_conformant"])
check("negative.not_concepts", s2["not_concepts"], expn["bundle"]["not_concepts"])
# One file can break two rules (log.md does), so compare path|rule pairs.
check("negative.error_rules", sorted(f"{p}|{r}" for p, r in con2.execute(
    "SELECT path, rule FROM okf_validation WHERE severity='error'").fetchall()),
    sorted(f"{e['path']}|{e['rule']}" for e in expn["validation"]["error_rules"]))
wn = dict(con2.execute("SELECT rule, COUNT(*) FROM okf_validation WHERE severity='warn' "
                       "GROUP BY rule").fetchall())
check("negative.warn_rule_counts", wn, expn["validation"]["warn_rule_counts"])
check("negative.not_concepts_list",
      okf.read_bundle(os.path.join(HERE, "bundles", "negative")).not_concepts,
      expn["not_concepts"])
con2.close()

# --- wikilinks ([[name]] resolved by id/alias/title/stem; markdown unchanged) ---
conw, sw = okf.ingest(os.path.join(HERE, "bundles", "wikilinks"))
expw = json.load(open(os.path.join(HERE, "expected", "wikilinks.json")))
check("wikilinks.n_concepts", sw["n_concepts"], expw["bundle"]["n_concepts"])
check("wikilinks.conformant", sw["conformant"], expw["bundle"]["conformant"])
check("wikilinks.links_total", sw["links_total"], expw["links"]["total"])
check("wikilinks.links_broken", sw["links_broken"], expw["links"]["broken"])
wl = {(s, r): d for s, r, d in conw.execute(
    "SELECT src_path, dst_raw, dst_path FROM okf_link").fetchall()}
for key, want in expw["resolutions"].items():
    src, raw = key.split("|", 1)
    check(f"wikilinks.{key}", wl.get((src, raw)), want)
conw.close()

# --- v0.2 (generated/sources/verified families; generated.at timestamp fallback) ---
conv, sv = okf.ingest(os.path.join(HERE, "bundles", "v02"))
expv = json.load(open(os.path.join(HERE, "expected", "v02.json")))
ver_v = conv.execute("SELECT okf_version FROM okf_bundle").fetchone()[0]
check("v02.okf_version", ver_v, expv["bundle"]["okf_version"])
check("v02.n_concepts", sv["n_concepts"], expv["bundle"]["n_concepts"])
check("v02.n_conformant", sv["n_conformant"], expv["bundle"]["n_conformant"])
check("v02.conformant", sv["conformant"], expv["bundle"]["conformant"])
check("v02.errors", sv["errors"], expv["validation"]["errors"])
check("v02.warnings", sv["warnings"], expv["validation"]["warnings"])
check("v02.links_total", sv["links_total"], expv["links"]["total"])
check("v02.links_broken", sv["links_broken"], expv["links"]["broken"])
rules_v = {r[0] for r in conv.execute("SELECT DISTINCT rule FROM okf_validation").fetchall()}
for fr in expv["validation"]["forbidden_rules"]:
    check(f"v02.no_{fr}", fr in rules_v, False)
ts_v = dict(conv.execute("SELECT path, timestamp FROM okf_concept").fetchall())
for pth, want in expv["timestamps"].items():
    if pth.startswith("_"):
        continue
    check(f"v02.timestamp[{pth}]", ts_v.get(pth), want)
conv.close()

# --- rank (Personalized PageRank: exact, deterministic, parity-locked) ---
from okf.graph import ppr as okf_ppr  # noqa: E402
conr, _ = okf.ingest(os.path.join(HERE, "bundles", "store"))
expr = json.load(open(os.path.join(HERE, "expected", "rank.json")))
got_rank = [{"path": r["path"], "score": round(r["score"], 8)}
            for r in okf_ppr(conr, expr["start"], damping=expr["damping"], k=10)]
check("rank.ranking", got_rank, expr["ranking"])
conr.close()

# --- query seeding (lexical seeds -> multi-seed PPR, parity-locked) ---
from okf.graph import seeds as okf_seeds  # noqa: E402
conq, _ = okf.ingest(os.path.join(HERE, "bundles", "store"))
expq = json.load(open(os.path.join(HERE, "expected", "query.json")))
got_seeds = [{"path": x["path"], "score": x["score"]} for x in okf_seeds(conq, expq["query"])]
check("query.seeds", got_seeds, expq["seeds"])
got_qr = [{"path": x["path"], "score": round(x["score"], 8)}
          for x in okf_ppr(conq, [x["path"] for x in got_seeds],
                           weights=[x["score"] for x in got_seeds], k=10)]
check("query.ranking", got_qr, expq["ranking"])
conq.close()

# --- diff (deterministic concept-level changelog between two bundle states) ---
from okf.diff import diff as okf_diff  # noqa: E402
dd = okf_diff(os.path.join(HERE, "bundles", "diff_a"), os.path.join(HERE, "bundles", "diff_b"))
expd = json.load(open(os.path.join(HERE, "expected", "diff.json")))
check("diff.identical", dd["identical"], expd["identical"])
for k in ("added", "removed", "changed"):
    check(f"diff.{k}", dd[k], expd[k])
check("diff.type_changed", [f"{t['path']}|{t['from']}|{t['to']}" for t in dd["type_changed"]],
      expd["type_changed"])
check("diff.retitled", [f"{t['path']}|{t['from']}|{t['to']}" for t in dd["retitled"]],
      expd["retitled"])
for k, c2 in (("links_added", "dst_path"), ("links_removed", "dst_path"),
              ("broken_added", "dst_raw"), ("broken_fixed", "dst_raw")):
    check(f"diff.{k}", [f"{l['src_path']}|{l[c2]}" for l in dd[k]], expd[k])
# drift mode: a catalog diffed against its own source directory is identical
cond, _ = okf.ingest(os.path.join(HERE, "bundles", "diff_a"))
d0 = okf_diff(cond, os.path.join(HERE, "bundles", "diff_a"))
check("diff.drift_identical", d0["identical"], True)
cond.close()

# v0.2 Attested Computation: SPEC 6.2 path-valued frontmatter fields as graph
# edges, non-concept targets, scope descriptors, both computation forms.
cona, sa = okf.ingest(os.path.join(HERE, "bundles", "v02_attested"))
expa = json.load(open(os.path.join(HERE, "expected", "v02_attested.json")))
check("v02a.n_files", sa["n_files"], expa["bundle"]["n_files"])
check("v02a.n_concepts", sa["n_concepts"], expa["bundle"]["n_concepts"])
check("v02a.n_conformant", sa["n_conformant"], expa["bundle"]["n_conformant"])
check("v02a.conformant", sa["conformant"], expa["bundle"]["conformant"])
check("v02a.errors", sa["errors"], expa["validation"]["errors"])
check("v02a.warnings", sa["warnings"], expa["validation"]["warnings"])
check("v02a.links_total", sa["links_total"], expa["links"]["total"])
check("v02a.links_broken", sa["links_broken"], expa["links"]["broken"])
rules_a = {r[0] for r in cona.execute("SELECT DISTINCT rule FROM okf_validation").fetchall()}
for fr in expa["validation"]["forbidden_rules"]:
    check("v02a.no_" + fr, fr in rules_a, False)
rc = dict(cona.execute("SELECT rule, COUNT(*) FROM okf_validation GROUP BY rule").fetchall())
for rl, n in expa["validation"]["rule_counts"].items():
    check("v02a.rule[" + rl + "]", rc.get(rl, 0), n)
bk = dict(cona.execute("SELECT kind, COUNT(*) FROM okf_link GROUP BY kind").fetchall())
for kd, n in expa["links"]["by_kind"].items():
    check("v02a.kind[" + kd + "]", bk.get(kd, 0), n)
bt = dict(cona.execute("SELECT target, COUNT(*) FROM okf_link GROUP BY target").fetchall())
for tg, n in expa["links"]["by_target"].items():
    check("v02a.target[" + tg + "]", bt.get(tg, 0), n)
la = {r[0] + "|" + r[1]: r[2] for r in
      cona.execute("SELECT src_path, dst_raw, dst_path FROM okf_link").fetchall()}
for key, want in expa["resolutions"].items():
    if key.startswith("_"):
        continue
    check("v02a." + key, la.get(key), want)
ts_a = dict(cona.execute("SELECT path, timestamp FROM okf_concept").fetchall())
for pth, want in expa["timestamps"].items():
    if pth.startswith("_"):
        continue
    check("v02a.timestamp[" + pth + "]", ts_a.get(pth), want)
cona.close()

# yaml_scalars: YAML 1.2 core-schema booleans, identical in every binding.
cony, sy = okf.ingest(os.path.join(HERE, "bundles", "yaml_scalars"))
expy = json.load(open(os.path.join(HERE, "expected", "yaml_scalars.json")))
check("ys.n_concepts", sy["n_concepts"], expy["bundle"]["n_concepts"])
check("ys.conformant", sy["conformant"], expy["bundle"]["conformant"])
fmy = json.loads(cony.execute(
    "SELECT frontmatter FROM okf_concept WHERE path='scalars.md'").fetchone()[0])
for k, want in expy["strings_every_binding"].items():
    check("ys.str[" + k + "]", fmy.get(k), want)
for k, want in expy["booleans_typed_bindings"].items():
    check("ys.bool[" + k + "]", fmy.get(k), want)
for k, want in expy["integers_typed_bindings"].items():
    check("ys.int[" + k + "]", fmy.get(k), want)
check("ys.parameter_names", [p["name"] for p in fmy["parameters"]], expy["parameter_names"])
check("ys.parameter_required", [p["required"] for p in fmy["parameters"]],
      expy["parameter_required_typed"])
cony.close()

# code_fences: references inside fenced code blocks are not extracted.
conf, sf = okf.ingest(os.path.join(HERE, "bundles", "code_fences"))
expf = json.load(open(os.path.join(HERE, "expected", "code_fences.json")))
check("cf.n_concepts", sf["n_concepts"], expf["bundle"]["n_concepts"])
check("cf.conformant", sf["conformant"], expf["bundle"]["conformant"])
check("cf.links_total", sf["links_total"], expf["links"]["total"])
check("cf.links_broken", sf["links_broken"], expf["links"]["broken"])
lf = conf.execute("SELECT src_path, dst_raw, dst_path FROM okf_link").fetchall()
raws = {r[1] for r in lf}
for bad in expf["must_not_extract"]:
    check("cf.absent[" + bad + "]", bad in raws, False)
resolved = {r[0] + "|" + r[1]: r[2] for r in lf}
for key, want in expf["must_extract"].items():
    if key.startswith("_"):
        continue
    check("cf." + key, resolved.get(key), want)
conf.close()

# okfignore: `.okfignore` excludes files from the CONCEPT set, not from the tree.
# Every path in `ignored` carries no frontmatter at all, so `errors == 0` is only
# reachable if each rule of the grammar actually matched.
coni, si = okf.ingest(os.path.join(HERE, "bundles", "okfignore"))
expi = json.load(open(os.path.join(HERE, "expected", "okfignore.json")))
for k, want in expi["bundle"].items():
    check("ign." + k, si[k], want)
bdi = okf.read_bundle(os.path.join(HERE, "bundles", "okfignore"))
check("ign.ignored", bdi.ignored, expi["ignored"])
check("ign.okf_ignored", okf.ignored(os.path.join(HERE, "bundles", "okfignore")),
      expi["ignored"])
check("ign.concepts", [r[0] for r in coni.execute(
    "SELECT path FROM okf_concept WHERE reserved = FALSE ORDER BY path").fetchall()],
    expi["concepts"])
check("ign.reserved_still_read", [r[0] for r in coni.execute(
    "SELECT path FROM okf_concept WHERE reserved = TRUE ORDER BY path").fetchall()],
    expi["reserved_still_read"])
# An ignored file stays an ordinary file in the tree, so a reference to it
# resolves (as a non-concept) instead of breaking.
check("ign.files_contains", expi["files_contains"] in bdi.files, True)
check("ign.files_excludes", expi["files_excludes"] in bdi.files, False)
check("ign.info_rules", [{"path": r[0], "rule": r[1]} for r in coni.execute(
    "SELECT path, rule FROM okf_validation WHERE severity='info' "
    "ORDER BY path, rule").fetchall()], expi["info_rules"])
coni.close()

# --- v0.2 trust + doctor (R/Python surface only): date-only timestamps -------
from okf.trust import trust as _trust
from okf.doctor import doctor as _doctor
expt = json.load(open(os.path.join(HERE, "expected", "v02_trust.json")))
bdt = okf.read_bundle(os.path.join(HERE, "bundles", expt["bundle"]))
for st in expt["stale"]:
    got = {r["path"]: r["is_stale"] for r in _trust(bdt, now=st["now"])}
    check(f"trust.is_stale[{st['path']}@{st['now']}]", got.get(st["path"]), st["is_stale"])
cont, _ = okf.ingest(os.path.join(HERE, "bundles", expt["bundle"]))
dd = _doctor(cont, now=expt["doctor"]["now"])
check("doctor.score", dd["score"], expt["doctor"]["score"])
check("doctor.rule_counts", dd["by_rule"], expt["doctor"]["rule_counts"])
for fr in expt["doctor"]["forbidden_rules"]:
    check("doctor.no_" + fr, fr in dd["by_rule"], False)
cont.close()

# --- .okfstatus producer aliases (R/Python surface only) ----------------------
exs = json.load(open(os.path.join(HERE, "expected", "status_alias.json")))
bsa = okf.read_bundle(os.path.join(HERE, "bundles", exs["bundle"]))
tsa = {r["path"]: r for r in _trust(bsa)}
for pth, want in exs["status"].items():
    check(f"status_alias.status[{pth}]", tsa[pth]["status"], want)
for pth, want in exs["status_raw"].items():
    check(f"status_alias.status_raw[{pth}]", tsa[pth]["status_raw"], want)
csa, _ = okf.ingest(os.path.join(HERE, "bundles", exs["bundle"]))
dsa = _doctor(csa)
check("status_alias.doctor.not_spec_paths",
      sorted(i["path"] for i in dsa["issues"] if i["rule"] == "status_not_spec_vocabulary"),
      exs["doctor_status_not_spec_paths"])

# --- OKF v0.3: one fixture, one concept per rule that v0.3 changed ------------
exv = json.load(open(os.path.join(HERE, "expected", "v03.json"), encoding="utf-8"))
v03_dir = os.path.join(HERE, "bundles", "v03")
bv = okf.read_bundle(v03_dir)
NOW = exv["r_python_only"]["now"]
c3, s3v = okf.ingest(v03_dir, ingested_at=NOW)
check("v03.okf_version", bv.okf_version, exv["bundle"]["okf_version"])
for k, want in exv["bundle"].items():
    if k != "okf_version":
        check("v03." + k, s3v[k], want)
check("v03.root_fallback", bv.root_fallback, exv["root_fallback"])
check("v03.not_concepts", bv.not_concepts, exv["not_concepts"])
check("v03.concepts", sorted(c.path for c in bv.concepts if not c.reserved), exv["concepts"])
rc3 = dict(c3.execute("SELECT rule, COUNT(*) FROM okf_validation GROUP BY rule").fetchall())
check("v03.rule_counts", rc3, exv["validation"]["rule_counts"])
for fr in exv["validation"]["forbidden_rules"]:
    check("v03.no_" + fr, fr in rc3, False)
check("v03.by_kind", dict(c3.execute(
    "SELECT kind, COUNT(*) FROM okf_link GROUP BY kind").fetchall()), exv["links"]["by_kind"])
check("v03.by_target", dict(c3.execute(
    "SELECT target, COUNT(*) FROM okf_link GROUP BY target").fetchall()), exv["links"]["by_target"])
l3 = c3.execute("SELECT src_path, dst_raw, dst_path FROM okf_link").fetchall()
r3 = {r[0] + "|" + r[1]: r[2] for r in l3}
for key, want in exv["resolutions"].items():
    if key.startswith("_"):
        continue
    check("v03.has[" + key + "]", key in r3, True)
    check("v03." + key, r3.get(key), want)
for src, n in exv["link_rows_from"].items():
    if src.startswith("_"):
        continue
    check("v03.rows_from[" + src + "]", sum(1 for r in l3 if r[0] == src), n)
raws3 = {r[1] for r in l3}
for bad in exv["must_not_extract"]:
    check("v03.absent[" + bad + "]", bad in raws3, False)

# R/Python surface: catalog metadata, trust, computations, doctor, context.
rp = exv["r_python_only"]
check("v03.metadata", dict(zip(("title", "description", "license"), c3.execute(
    "SELECT title, description, license FROM okf_bundle").fetchone())), rp["metadata"])
from okf.trust import computations as _computations  # noqa: E402
t3 = {t["path"]: t for t in _trust(bv, now=NOW)}
for pth, want in rp["trust"].items():
    for k, w in want.items():
        check(f"v03.trust[{pth}].{k}", t3[pth][k], w)
cm3 = {c["path"]: c for c in _computations(bv, now=NOW)}
for pth, want in rp["computations"].items():
    for k, w in want.items():
        check(f"v03.computation[{pth}].{k}", cm3[pth][k], w)
d3 = _doctor(c3, now=NOW)
check("v03.doctor.rule_counts", d3["by_rule"], rp["doctor_rule_counts"])
check("v03.doctor.score", d3["score"], rp["doctor_score"])
for pth, want in rp["tags"].items():
    check(f"v03.tags[{pth}]", [c.tags for c in bv.concepts if c.path == pth][0], want)
cx = okf.context(c3, current_only=True, max_tokens=10 ** 6, now=NOW)
check("v03.context.replaced", cx["replaced"], rp["context_current_only"]["replaced"])
check("v03.context.excluded", cx["excluded"], rp["context_current_only"]["excluded"])
check("v03.context.n_included", len(cx["included"]), rp["context_current_only"]["n_included"])
check("v03.context.default_keeps_all", len(okf.context(c3, max_tokens=10 ** 6)["included"]),
      exv["bundle"]["n_concepts"])
sco = rp["search_current_only"]
got_sco = [r[0] for r in okf.search(c3, sco["term"], current_only=True)]
check("v03.search.current_only.excludes", [p for p in sco["must_exclude"] if p in got_sco], [])
check("v03.search.current_only.includes", [p for p in sco["must_include"] if p not in got_sco], [])
check("v03.search.default_finds_deprecated",
      "metrics/old.md" in [r[0] for r in okf.search(c3, "Retired")], True)
c3.close()
# untyped = "keep": the okf-ingest extension that reads a file with no type as a
# concept anyway (a notes vault). Off by default; the spec reading is "skip".
ck3, sk3 = okf.ingest(v03_dir, ingested_at=NOW, untyped="keep")
check("v03.keep.n_concepts", sk3["n_concepts"], rp["untyped_keep"]["n_concepts"])
check("v03.keep.not_concepts", sk3["not_concepts"], rp["untyped_keep"]["not_concepts"])
check("v03.keep.errors", sk3["errors"], rp["untyped_keep"]["errors"])
check("v03.keep.untyped_concept", ck3.execute(
    "SELECT COUNT(*) FROM okf_validation WHERE rule='untyped_concept'").fetchone()[0],
    rp["untyped_keep"]["untyped_concept"])
ck3.close()

# The root fallback is gated on the DECLARED version (SPEC 6.2, 12.1). The
# v02_attested bundle declares none, so its six bare root-relative paths
# resolve and are reported as path_root_relative. Declare 0.3 on a copy of the
# same files and every one of them is a broken reference instead.
_t2 = tempfile.mkdtemp()
_cp = os.path.join(_t2, "v02_attested")
shutil.copytree(os.path.join(HERE, "bundles", "v02_attested"), _cp)
_ix = os.path.join(_cp, "index.md")
_tx = open(_ix, encoding="utf-8").read()
check("fallback_gate.fixture_declares_no_version", _tx.startswith("---"), False)
with open(_ix, "w", encoding="utf-8", newline="\n") as _fh:
    _fh.write('---\nokf_version: "0.3"\n---\n\n' + _tx)
cf, _sf = okf.ingest(_cp)
rcf = dict(cf.execute("SELECT rule, COUNT(*) FROM okf_validation GROUP BY rule").fetchall())
check("fallback_gate.path_root_relative", rcf.get("path_root_relative", 0), 0)
check("fallback_gate.broken_reference", rcf.get("broken_reference", 0),
      expa["validation"]["rule_counts"]["broken_reference"]
      + expa["validation"]["rule_counts"]["path_root_relative"])
cf.close()
shutil.rmtree(_t2, ignore_errors=True)

# A path that is not a directory is an error, never an empty conformant bundle.
try:
    okf.read_bundle(os.path.join(HERE, "bundles", "no_such_bundle"))
    check("missing_dir.raises", False, True)
except NotADirectoryError:
    pass
from okf.cli import main as _cli_main  # noqa: E402
check("missing_dir.validate_exit_code",
      _cli_main(["validate", os.path.join(HERE, "bundles", "no_such_bundle")]), 2)

if fails:
    print("FAIL\n  " + "\n  ".join(fails)); sys.exit(1)
print("PASS — Python binding conformant on all fixtures")
