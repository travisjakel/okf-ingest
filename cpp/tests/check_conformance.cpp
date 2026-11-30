// Conformance check: C++ binding vs conformance/expected/*.json.
// Mirrors conformance/check_py.py — collects every failure, then exits 1.
// Usage: check_cpp <path-to-conformance-dir>

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>

#include "../okf/okf.hpp"
#include "../okf/sha1.hpp"

namespace fs = std::filesystem;
using okf::json;

static std::vector<std::string> fails;

template <typename T>
static void check(const std::string& name, const T& got, const T& want) {
    if (!(got == want)) {
        std::ostringstream ss;
        ss << name << ": got " << json(got).dump() << " want " << json(want).dump();
        fails.push_back(ss.str());
    }
}

static json load(const fs::path& p) {
    std::ifstream in(p);
    if (!in) {
        std::cerr << "cannot open " << p << "\n";
        std::exit(2);
    }
    return json::parse(in);
}

static std::string opt_str(const std::optional<std::string>& o) {
    return o.value_or("");
}

static std::vector<std::string> str_list(const json& a) {
    std::vector<std::string> v;
    for (const json& x : a) v.push_back(x.get<std::string>());
    return v;
}

// rule -> number of findings; severity "" counts every finding.
static json rule_counts(const std::vector<okf::Finding>& findings, const std::string& severity) {
    json out = json::object();
    for (const okf::Finding& f : findings) {
        if (!severity.empty() && f.severity != severity) continue;
        out[f.rule] = out.value(f.rule, 0) + 1;
    }
    return out;
}

// Every summary value an expected "bundle" block can name. A key that is not
// here fails the check instead of being skipped.
static json summary_json(const okf::Summary& s) {
    return json{{"n_files", s.n_files},           {"n_concepts", s.n_concepts},
                {"n_conformant", s.n_conformant}, {"conformant", s.conformant},
                {"errors", s.errors},             {"warnings", s.warnings},
                {"links_total", s.links_total},   {"links_broken", s.links_broken},
                {"not_concepts", s.not_concepts}};
}

static void check_bundle_block(const std::string& prefix, const okf::Summary& s,
                               const json& want) {
    json got = summary_json(s);
    for (auto it = want.begin(); it != want.end(); ++it) {
        if (it.key().empty() || it.key()[0] == '_' || it.key() == "okf_version") continue;
        if (!got.contains(it.key())) {
            fails.push_back(prefix + "." + it.key() + ": the checker does not know this key");
            continue;
        }
        check<json>(prefix + "." + it.key(), got[it.key()], it.value());
    }
}

// The whole file, as bytes.
static std::string read_bytes(const fs::path& p) {
    std::ifstream in(p, std::ios::binary);
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

static int run(int argc, char** argv) {
    if (argc != 2) {
        std::cerr << "usage: check_cpp <conformance-dir>\n";
        return 2;
    }
    fs::path here = argv[1];

    // sha1 self-test (vendored implementation) against FIPS 180-1 vectors.
    check<std::string>("sha1.abc", okf::detail::sha1_hex("abc"),
                       "a9993e364706816aba3e25717850c26c9cd0d89d");
    check<std::string>("sha1.empty", okf::detail::sha1_hex(""),
                       "da39a3ee5e6b4b0d3255bfef95601890afd80709");

    // root_fallback unit checks (SPEC 6.2, 12.1): the v0.2 bundle-root reading
    // of a bare path field is kept for a declared version <= 0.2, or none.
    check<bool>("root_fallback[<absent>]", okf::root_fallback(std::nullopt), true);
    for (const char* v : {"0.1", "0.2", "0.2.9", "0", " 0.2 ", "0.02", "0.x", "0.2-rc1", "",
                          "draft", "v0.3", ".3"}) {
        check<bool>(std::string("root_fallback[") + v + "]", okf::root_fallback(std::string(v)),
                    true);
    }
    for (const char* v : {"0.3", "0.3.0", "0.10", "1", "1.0", "0.3-rc1", "1.0-rc1"}) {
        check<bool>(std::string("root_fallback[") + v + "]", okf::root_fallback(std::string(v)),
                    false);
    }
    // Reference definitions: neither angle bracket is a target character.
    check<std::vector<std::string>>("refdef[<>]", okf::extract_links("[x]\n\n[x]: <>"), {});
    check<std::vector<std::string>>("refdef[<a.md>]", okf::extract_links("[x]\n\n[x]: <a.md>"),
                                    {"a.md"});

    // --- store (conformant) ---
    okf::Ingested ing = okf::ingest((here / "bundles/store").string());
    json exp = load(here / "expected/store.json");
    check<std::string>("store.okf_version", opt_str(ing.bundle.okf_version),
                       exp["bundle"]["okf_version"].get<std::string>());
    check<std::size_t>("store.n_concepts", ing.summary.n_concepts,
                       exp["bundle"]["n_concepts"].get<std::size_t>());
    check<std::size_t>("store.n_conformant", ing.summary.n_conformant,
                       exp["bundle"]["n_conformant"].get<std::size_t>());
    check<bool>("store.conformant", ing.summary.conformant,
                exp["bundle"]["conformant"].get<bool>());
    check<std::size_t>("store.errors", ing.summary.errors, 0);
    check<std::size_t>("store.links_total", ing.summary.links_total, 8);
    check<std::size_t>("store.links_broken", ing.summary.links_broken, 1);
    std::string got_h;
    for (const okf::Concept& c : ing.bundle.concepts) {
        if (c.path == "customers.md") got_h = c.content_hash;
    }
    check<std::string>("store.content_hash[customers.md]", got_h,
                       exp["content_hashes"]["customers.md"].get<std::string>());

    // --- fetch path: ingest the same bundle from a tar archive (offline) ---
    {
        auto ticks = std::chrono::steady_clock::now().time_since_epoch().count();
        fs::path tmp = fs::temp_directory_path() /
                       ("okf_chk_" + std::to_string(static_cast<long long>(ticks)));
        fs::create_directories(tmp);
        fs::path tarp = tmp / "store.tar.gz";
        // GNU tar reads "C:\..." -f args as remote host:path; cd to the temp
        // dir and use a relative archive name (mirrors okf/fetch.cpp).
#ifdef _WIN32
        std::string cmd = "cd /d \"" + tmp.string() + "\" && ";
#else
        std::string cmd = "cd \"" + tmp.string() + "\" && ";
#endif
        cmd += "tar -czf store.tar.gz -C \"" + (here / "bundles").string() + "\" store";
        if (std::system(cmd.c_str()) != 0) {
            fails.push_back("fetch.tar: could not create archive via system tar");
        } else {
            try {
                okf::Ingested ing3 = okf::ingest(tarp.string());
                check<std::size_t>("fetch.tar.n_concepts", ing3.summary.n_concepts, 3);
                check<bool>("fetch.tar.conformant", ing3.summary.conformant, true);
            } catch (const std::exception& e) {
                fails.push_back(std::string("fetch.tar: ") + e.what());
            }
        }
        std::error_code ec;
        fs::remove_all(tmp, ec);
    }

    // --- negative ---
    okf::Ingested ing2 = okf::ingest((here / "bundles/negative").string());
    json expn = load(here / "expected/negative.json");
    check<bool>("negative.conformant", ing2.summary.conformant,
                expn["bundle"]["conformant"].get<bool>());
    check<std::size_t>("negative.errors", ing2.summary.errors,
                       expn["validation"]["errors"].get<std::size_t>());
    check<std::size_t>("negative.n_concepts", ing2.summary.n_concepts,
                       expn["bundle"]["n_concepts"].get<std::size_t>());
    check<std::size_t>("negative.n_conformant", ing2.summary.n_conformant,
                       expn["bundle"]["n_conformant"].get<std::size_t>());
    check<std::size_t>("negative.not_concepts", ing2.summary.not_concepts,
                       expn["bundle"]["not_concepts"].get<std::size_t>());
    {
        // One file can break two rules (log.md does), so compare path|rule pairs.
        std::vector<std::string> got_pairs, want_pairs;
        for (const okf::Finding& f : ing2.findings) {
            if (f.severity == "error") got_pairs.push_back(f.path + "|" + f.rule);
        }
        for (const json& er : expn["validation"]["error_rules"]) {
            want_pairs.push_back(er["path"].get<std::string>() + "|" +
                                 er["rule"].get<std::string>());
        }
        std::sort(got_pairs.begin(), got_pairs.end());
        std::sort(want_pairs.begin(), want_pairs.end());
        check<std::vector<std::string>>("negative.error_rules", got_pairs, want_pairs);
        check<json>("negative.warn_rule_counts", rule_counts(ing2.findings, "warn"),
                    expn["validation"]["warn_rule_counts"]);
        check<std::vector<std::string>>("negative.not_concepts_list", ing2.bundle.not_concepts,
                                        str_list(expn["not_concepts"]));
    }

    // --- wikilinks ---
    okf::Ingested ingw = okf::ingest((here / "bundles/wikilinks").string());
    json expw = load(here / "expected/wikilinks.json");
    check<std::size_t>("wikilinks.n_concepts", ingw.summary.n_concepts,
                       expw["bundle"]["n_concepts"].get<std::size_t>());
    check<bool>("wikilinks.conformant", ingw.summary.conformant,
                expw["bundle"]["conformant"].get<bool>());
    check<std::size_t>("wikilinks.links_total", ingw.summary.links_total,
                       expw["links"]["total"].get<std::size_t>());
    check<std::size_t>("wikilinks.links_broken", ingw.summary.links_broken,
                       expw["links"]["broken"].get<std::size_t>());
    for (auto it = expw["resolutions"].begin(); it != expw["resolutions"].end(); ++it) {
        std::string key = it.key();
        std::size_t bar = key.find('|');
        std::string src = key.substr(0, bar), raw = key.substr(bar + 1);
        json got = nullptr;
        for (const okf::Link& l : ingw.links) {
            if (l.src_path == src && l.dst_raw == raw) {
                got = l.dst_path ? json(*l.dst_path) : json(nullptr);
            }
        }
        check<json>("wikilinks." + key, got, it.value());
    }

    // --- v0.2 (generated/sources/verified; generated.at timestamp fallback) ---
    okf::Ingested ingv = okf::ingest((here / "bundles/v02").string());
    json expv = load(here / "expected/v02.json");
    check<std::string>("v02.okf_version", opt_str(ingv.bundle.okf_version),
                       expv["bundle"]["okf_version"].get<std::string>());
    check<std::size_t>("v02.n_concepts", ingv.summary.n_concepts,
                       expv["bundle"]["n_concepts"].get<std::size_t>());
    check<bool>("v02.conformant", ingv.summary.conformant,
                expv["bundle"]["conformant"].get<bool>());
    check<std::size_t>("v02.errors", ingv.summary.errors,
                       expv["validation"]["errors"].get<std::size_t>());
    check<std::size_t>("v02.warnings", ingv.summary.warnings,
                       expv["validation"]["warnings"].get<std::size_t>());
    check<std::size_t>("v02.links_total", ingv.summary.links_total,
                       expv["links"]["total"].get<std::size_t>());
    check<std::size_t>("v02.links_broken", ingv.summary.links_broken,
                       expv["links"]["broken"].get<std::size_t>());
    for (const json& fr : expv["validation"]["forbidden_rules"]) {
        std::string rule = fr.get<std::string>();
        bool present = false;
        for (const okf::Finding& f : ingv.findings) {
            if (f.rule == rule) present = true;
        }
        check<bool>("v02.no_" + rule, present, false);
    }
    for (auto it = expv["timestamps"].begin(); it != expv["timestamps"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::string got;
        for (const okf::Concept& cc : ingv.bundle.concepts) {
            if (cc.path == it.key()) got = cc.timestamp.value_or("");
        }
        check<std::string>("v02.timestamp[" + it.key() + "]", got,
                           it.value().get<std::string>());
    }

    // --- rank (Personalized PageRank: exact, deterministic, parity-locked) ---
    okf::Ingested ingr = okf::ingest((here / "bundles/store").string());
    json expr = load(here / "expected/rank.json");
    okf::PprOptions ro;
    ro.damping = expr["damping"].get<double>();
    ro.k = 10;
    std::vector<okf::RankRow> ranked =
        okf::ppr(ingr, {expr["start"].get<std::string>()}, ro);
    json got_rank = json::array();
    for (const okf::RankRow& r : ranked) {
        got_rank.push_back({{"path", r.path}, {"score", okf::round_dec(r.score, 8)}});
    }
    check<json>("rank.ranking", got_rank, expr["ranking"]);

    // --- query seeding (lexical seeds -> multi-seed PPR, parity-locked) ---
    json expq = load(here / "expected/query.json");
    std::vector<okf::Seed> got_seeds = okf::seeds(ingr, expq["query"].get<std::string>(), 5);
    json got_seed_pairs = json::array();
    std::vector<std::string> starts;
    okf::PprOptions qo;
    qo.k = 10;
    for (const okf::Seed& s : got_seeds) {
        got_seed_pairs.push_back({{"path", s.path}, {"score", s.score}});
        starts.push_back(s.path);
        qo.weights.push_back(s.score);
    }
    json want_seed_pairs = json::array();
    for (const json& s : expq["seeds"]) {
        want_seed_pairs.push_back({{"path", s["path"]}, {"score", s["score"]}});
    }
    check<json>("query.seeds", got_seed_pairs, want_seed_pairs);
    std::vector<okf::RankRow> qr = okf::ppr(ingr, starts, qo);
    json got_qr = json::array();
    for (const okf::RankRow& r : qr) {
        got_qr.push_back({{"path", r.path}, {"score", okf::round_dec(r.score, 8)}});
    }
    check<json>("query.ranking", got_qr, expq["ranking"]);

    // --- diff (deterministic concept-level changelog) ---
    std::string da = (here / "bundles/diff_a").string();
    std::string db = (here / "bundles/diff_b").string();
    okf::Diff dd = okf::diff(okf::DiffSide::from_dir(da), okf::DiffSide::from_dir(db));
    json expd = load(here / "expected/diff.json");
    check<bool>("diff.identical", dd.identical, expd["identical"].get<bool>());
    check<json>("diff.added", json(dd.added), expd["added"]);
    check<json>("diff.removed", json(dd.removed), expd["removed"]);
    check<json>("diff.changed", json(dd.changed), expd["changed"]);
    auto fmt_field = [](const std::vector<okf::FieldChange>& xs) {
        json out = json::array();
        for (const okf::FieldChange& t : xs) {
            out.push_back(t.path + "|" + t.from.value_or("None") + "|" + t.to.value_or("None"));
        }
        return out;
    };
    check<json>("diff.type_changed", fmt_field(dd.type_changed), expd["type_changed"]);
    check<json>("diff.retitled", fmt_field(dd.retitled), expd["retitled"]);
    auto fmt_edge = [](const std::vector<okf::EdgeDelta>& xs) {
        json out = json::array();
        for (const okf::EdgeDelta& l : xs) out.push_back(l.src_path + "|" + l.dst);
        return out;
    };
    check<json>("diff.links_added", fmt_edge(dd.links_added), expd["links_added"]);
    check<json>("diff.links_removed", fmt_edge(dd.links_removed), expd["links_removed"]);
    check<json>("diff.broken_added", fmt_edge(dd.broken_added), expd["broken_added"]);
    check<json>("diff.broken_fixed", fmt_edge(dd.broken_fixed), expd["broken_fixed"]);
    // drift mode: an ingest diffed against its own source directory is identical
    okf::Ingested ingd = okf::ingest(da);
    okf::Diff d0 = okf::diff(okf::DiffSide::from_ingested(ingd), okf::DiffSide::from_dir(da));
    check<bool>("diff.drift_identical", d0.identical, true);

    // --- v0.2 Attested Computation: SPEC 6.2 frontmatter path fields as edges ---
    okf::Ingested inga = okf::ingest((here / "bundles/v02_attested").string());
    json expa = load(here / "expected/v02_attested.json");
    check<std::size_t>("v02a.n_files", inga.summary.n_files,
                       expa["bundle"]["n_files"].get<std::size_t>());
    check<std::size_t>("v02a.n_concepts", inga.summary.n_concepts,
                       expa["bundle"]["n_concepts"].get<std::size_t>());
    check<std::size_t>("v02a.n_conformant", inga.summary.n_conformant,
                       expa["bundle"]["n_conformant"].get<std::size_t>());
    check<bool>("v02a.conformant", inga.summary.conformant,
                expa["bundle"]["conformant"].get<bool>());
    check<std::size_t>("v02a.errors", inga.summary.errors,
                       expa["validation"]["errors"].get<std::size_t>());
    check<std::size_t>("v02a.warnings", inga.summary.warnings,
                       expa["validation"]["warnings"].get<std::size_t>());
    check<std::size_t>("v02a.links_total", inga.summary.links_total,
                       expa["links"]["total"].get<std::size_t>());
    check<std::size_t>("v02a.links_broken", inga.summary.links_broken,
                       expa["links"]["broken"].get<std::size_t>());
    for (const json& r : expa["validation"]["forbidden_rules"]) {
        std::string rule = r.get<std::string>();
        bool present = false;
        for (const okf::Finding& f : inga.findings) {
            if (f.rule == rule) present = true;
        }
        check<bool>("v02a.no_" + rule, present, false);
    }
    for (auto it = expa["validation"]["rule_counts"].begin();
         it != expa["validation"]["rule_counts"].end(); ++it) {
        std::size_t got = 0;
        for (const okf::Finding& f : inga.findings) {
            if (f.rule == it.key()) ++got;
        }
        check<std::size_t>("v02a.rule[" + it.key() + "]", got, it.value().get<std::size_t>());
    }
    for (auto it = expa["links"]["by_kind"].begin(); it != expa["links"]["by_kind"].end(); ++it) {
        std::size_t got = 0;
        for (const okf::Link& l : inga.links) {
            if (l.kind == it.key()) ++got;
        }
        check<std::size_t>("v02a.kind[" + it.key() + "]", got, it.value().get<std::size_t>());
    }
    for (auto it = expa["links"]["by_target"].begin(); it != expa["links"]["by_target"].end();
         ++it) {
        std::size_t got = 0;
        for (const okf::Link& l : inga.links) {
            if (l.target == it.key()) ++got;
        }
        check<std::size_t>("v02a.target[" + it.key() + "]", got, it.value().get<std::size_t>());
    }
    for (auto it = expa["resolutions"].begin(); it != expa["resolutions"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::size_t bar = it.key().find('|');
        std::string src = it.key().substr(0, bar), raw = it.key().substr(bar + 1);
        std::string got;
        for (const okf::Link& l : inga.links) {
            if (l.src_path == src && l.dst_raw == raw) got = opt_str(l.dst_path);
        }
        check<std::string>("v02a." + it.key(), got, it.value().get<std::string>());
    }
    for (auto it = expa["timestamps"].begin(); it != expa["timestamps"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::string got;
        for (const okf::Concept& c : inga.bundle.concepts) {
            if (c.path == it.key()) got = opt_str(c.timestamp);
        }
        check<std::string>("v02a.timestamp[" + it.key() + "]", got,
                           it.value().get<std::string>());
    }

    // --- yaml_scalars: YAML 1.2 core-schema booleans, identical everywhere ---
    okf::Ingested ingy = okf::ingest((here / "bundles/yaml_scalars").string());
    json expy = load(here / "expected/yaml_scalars.json");
    json fmy;
    for (const okf::Concept& cc : ingy.bundle.concepts) {
        if (cc.path == "scalars.md") fmy = cc.frontmatter;
    }
    for (auto it = expy["strings_every_binding"].begin(); it != expy["strings_every_binding"].end(); ++it) {
        std::string got = fmy.contains(it.key()) && fmy[it.key()].is_string()
                              ? fmy[it.key()].get<std::string>() : std::string("<not a string>");
        check<std::string>("ys.str[" + it.key() + "]", got, it.value().get<std::string>());
    }
    // rapidyaml keeps every scalar as raw text, so true/false arrive as strings
    // here. That is by design (it is what makes timestamps verbatim for free)
    // and is asserted as such rather than papered over.
    for (auto it = expy["booleans_as_text_rawtext_bindings"].begin();
         it != expy["booleans_as_text_rawtext_bindings"].end(); ++it) {
        std::string got = fmy.contains(it.key()) && fmy[it.key()].is_string()
                              ? fmy[it.key()].get<std::string>() : std::string("<not a string>");
        check<std::string>("ys.rawbool[" + it.key() + "]", got, it.value().get<std::string>());
    }
    {
        std::vector<std::string> names;
        for (const json& prm : fmy["parameters"]) names.push_back(prm["name"].get<std::string>());
        std::vector<std::string> want;
        for (const json& v : expy["parameter_names"]) want.push_back(v.get<std::string>());
        check<std::vector<std::string>>("ys.parameter_names", names, want);
    }

    // --- code_fences: references inside fenced code are not extracted ---
    okf::Ingested ingf = okf::ingest((here / "bundles/code_fences").string());
    json expf = load(here / "expected/code_fences.json");
    check<std::size_t>("cf.n_concepts", ingf.summary.n_concepts,
                       expf["bundle"]["n_concepts"].get<std::size_t>());
    check<std::size_t>("cf.links_total", ingf.summary.links_total,
                       expf["links"]["total"].get<std::size_t>());
    check<std::size_t>("cf.links_broken", ingf.summary.links_broken,
                       expf["links"]["broken"].get<std::size_t>());
    for (const json& b : expf["must_not_extract"]) {
        std::string bad = b.get<std::string>();
        bool present = false;
        for (const okf::Link& l : ingf.links) {
            if (l.dst_raw == bad) present = true;
        }
        check<bool>("cf.absent[" + bad + "]", present, false);
    }
    for (auto it = expf["must_extract"].begin(); it != expf["must_extract"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::size_t bar = it.key().find('|');
        std::string src = it.key().substr(0, bar), raw = it.key().substr(bar + 1);
        std::string got;
        for (const okf::Link& l : ingf.links) {
            if (l.src_path == src && l.dst_raw == raw && got.empty()) got = opt_str(l.dst_path);
        }
        check<std::string>("cf." + it.key(), got, it.value().get<std::string>());
    }

    // traversal-guard unit check (member name validation is pure string logic)
    try {
        okf::Fetched bad = okf::fetch((here / "bundles/store/../nope.tar.gz").string());
        fails.push_back("fetch.guard: expected failure for nonexistent archive");
    } catch (const std::exception&) {
        // expected: not a dir, tar listing fails
    }

    // --- okfignore: `.okfignore` excludes files from the CONCEPT set, not from
    // the tree. Every path in `ignored` carries no frontmatter at all, so
    // `errors == 0` is only reachable if each rule of the grammar matched.
    okf::Ingested ingi = okf::ingest((here / "bundles/okfignore").string());
    json expi = load(here / "expected/okfignore.json");
    auto strs = [](const json& a) {
        std::vector<std::string> v;
        for (const json& x : a) v.push_back(x.get<std::string>());
        return v;
    };
    check<std::size_t>("ign.n_files", ingi.summary.n_files,
                       expi["bundle"]["n_files"].get<std::size_t>());
    check<std::size_t>("ign.n_concepts", ingi.summary.n_concepts,
                       expi["bundle"]["n_concepts"].get<std::size_t>());
    check<bool>("ign.conformant", ingi.summary.conformant,
                expi["bundle"]["conformant"].get<bool>());
    check<std::size_t>("ign.errors", ingi.summary.errors,
                       expi["bundle"]["errors"].get<std::size_t>());
    check<std::size_t>("ign.links_total", ingi.summary.links_total,
                       expi["bundle"]["links_total"].get<std::size_t>());
    check<std::size_t>("ign.links_broken", ingi.summary.links_broken,
                       expi["bundle"]["links_broken"].get<std::size_t>());
    // Every key of the expected block, which adds n_conformant and
    // not_concepts: since OKF v0.3 a file with no frontmatter is not an error,
    // so `not_concepts == 0` is what proves each ignore rule matched.
    check_bundle_block("ign", ingi.summary, expi["bundle"]);
    check<std::vector<std::string>>("ign.ignored", ingi.bundle.ignored,
                                    strs(expi["ignored"]));
    {
        std::vector<std::string> got_c, got_r;
        for (const okf::Concept& cc : ingi.bundle.concepts) {
            (cc.reserved ? got_r : got_c).push_back(cc.path);
        }
        std::sort(got_c.begin(), got_c.end());
        std::sort(got_r.begin(), got_r.end());
        check<std::vector<std::string>>("ign.concepts", got_c, strs(expi["concepts"]));
        check<std::vector<std::string>>("ign.reserved_still_read", got_r,
                                        strs(expi["reserved_still_read"]));
    }
    // An ignored file stays an ordinary file in the tree, so a reference to it
    // resolves (as a non-concept) instead of breaking.
    check<bool>("ign.files_contains",
                ingi.bundle.files.count(expi["files_contains"].get<std::string>()) > 0, true);
    check<bool>("ign.files_excludes",
                ingi.bundle.files.count(expi["files_excludes"].get<std::string>()) > 0, false);
    {
        std::vector<std::string> infos, want;
        for (const okf::Finding& f : ingi.findings) {
            if (f.severity == "info") infos.push_back(f.path + "|" + f.rule);
        }
        std::sort(infos.begin(), infos.end());
        for (const json& v : expi["info_rules"]) {
            want.push_back(v["path"].get<std::string>() + "|" + v["rule"].get<std::string>());
        }
        check<std::vector<std::string>>("ign.info_rules", infos, want);
    }

    // --- OKF v0.3: one fixture, one concept per rule that v0.3 changed. The
    // core part only; the `r_python_only` block is the R and Python surface.
    okf::Ingested ingv3 = okf::ingest((here / "bundles/v03").string());
    json exv = load(here / "expected/v03.json");
    check<std::string>("v03.okf_version", opt_str(ingv3.bundle.okf_version),
                       exv["bundle"]["okf_version"].get<std::string>());
    check_bundle_block("v03", ingv3.summary, exv["bundle"]);
    check<bool>("v03.root_fallback", ingv3.bundle.root_fallback(),
                exv["root_fallback"].get<bool>());
    check<std::vector<std::string>>("v03.not_concepts", ingv3.bundle.not_concepts,
                                    str_list(exv["not_concepts"]));
    {
        std::vector<std::string> got_c;
        for (const okf::Concept& cc : ingv3.bundle.concepts) {
            if (!cc.reserved) got_c.push_back(cc.path);
        }
        std::sort(got_c.begin(), got_c.end());
        check<std::vector<std::string>>("v03.concepts", got_c, str_list(exv["concepts"]));
    }
    {
        // Exact maps: a rule, kind or target that is not expected fails too.
        json rc3 = rule_counts(ingv3.findings, "");
        check<json>("v03.rule_counts", rc3, exv["validation"]["rule_counts"]);
        for (const json& fr : exv["validation"]["forbidden_rules"]) {
            check<bool>("v03.no_" + fr.get<std::string>(), rc3.contains(fr.get<std::string>()),
                        false);
        }
        json by_kind = json::object(), by_target = json::object();
        for (const okf::Link& l : ingv3.links) {
            by_kind[l.kind] = by_kind.value(l.kind, 0) + 1;
            by_target[l.target] = by_target.value(l.target, 0) + 1;
        }
        check<json>("v03.by_kind", by_kind, exv["links"]["by_kind"]);
        check<json>("v03.by_target", by_target, exv["links"]["by_target"]);
    }
    for (auto it = exv["resolutions"].begin(); it != exv["resolutions"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::size_t bar = it.key().find('|');
        std::string src = it.key().substr(0, bar), raw = it.key().substr(bar + 1);
        bool has = false;
        json got = nullptr;
        for (const okf::Link& l : ingv3.links) {
            if (l.src_path == src && l.dst_raw == raw) {
                has = true;
                got = l.dst_path ? json(*l.dst_path) : json(nullptr);
            }
        }
        // The row must exist AND point where expected (null is a real answer).
        check<bool>("v03.has[" + it.key() + "]", has, true);
        check<json>("v03." + it.key(), got, it.value());
    }
    for (auto it = exv["link_rows_from"].begin(); it != exv["link_rows_from"].end(); ++it) {
        if (!it.key().empty() && it.key()[0] == '_') continue;
        std::size_t got = 0;
        for (const okf::Link& l : ingv3.links) {
            if (l.src_path == it.key()) ++got;
        }
        check<std::size_t>("v03.rows_from[" + it.key() + "]", got, it.value().get<std::size_t>());
    }
    for (const json& b : exv["must_not_extract"]) {
        std::string bad = b.get<std::string>();
        bool present = false;
        for (const okf::Link& l : ingv3.links) {
            if (l.dst_raw == bad) present = true;
        }
        check<bool>("v03.absent[" + bad + "]", present, false);
    }

    // --- The root fallback is gated on the DECLARED version (SPEC 6.2, 12.1).
    // The v02_attested bundle declares none, so its six bare root-relative
    // paths resolve and are reported as path_root_relative. Declare 0.3 on a
    // copy of the same files and every one of them is a broken reference.
    {
        auto ticks = std::chrono::steady_clock::now().time_since_epoch().count();
        fs::path tmp = fs::temp_directory_path() /
                       ("okf_gate_" + std::to_string(static_cast<long long>(ticks)));
        fs::path cp = tmp / "v02_attested";
        try {
            fs::create_directories(tmp);
            fs::copy(here / "bundles/v02_attested", cp, fs::copy_options::recursive);
            std::string tx = read_bytes(cp / "index.md");
            check<bool>("fallback_gate.fixture_declares_no_version", tx.rfind("---", 0) == 0,
                        false);
            {
                std::ofstream outf(cp / "index.md", std::ios::binary | std::ios::trunc);
                outf << "---\nokf_version: \"0.3\"\n---\n\n" << tx;
            }
            okf::Ingested ingg = okf::ingest(cp.string());
            json rcg = rule_counts(ingg.findings, "");
            check<bool>("fallback_gate.root_fallback", ingg.bundle.root_fallback(), false);
            check<std::size_t>("fallback_gate.path_root_relative",
                               rcg.value("path_root_relative", std::size_t{0}), 0);
            check<std::size_t>(
                "fallback_gate.broken_reference", rcg.value("broken_reference", std::size_t{0}),
                expa["validation"]["rule_counts"]["broken_reference"].get<std::size_t>() +
                    expa["validation"]["rule_counts"]["path_root_relative"].get<std::size_t>());
        } catch (const std::exception& e) {
            fails.push_back(std::string("fallback_gate: ") + e.what());
        }
        std::error_code ec;
        fs::remove_all(tmp, ec);
    }

    if (!fails.empty()) {
        std::cout << "FAIL\n";
        for (const std::string& f : fails) std::cout << "  " << f << "\n";
        return 1;
    }
    std::cout << "PASS — C++ binding conformant on all fixtures\n";
    return 0;
}

int main(int argc, char** argv) {
    // An exception that escapes main ends the process with no message at all
    // (0xc0000409 on mingw), so name it and fail like any other check.
    try {
        return run(argc, argv);
    } catch (const std::exception& e) {
        std::cout << "FAIL\n  unhandled exception: " << e.what() << "\n";
    } catch (...) {
        std::cout << "FAIL\n  unhandled exception of unknown type\n";
    }
    return 1;
}
