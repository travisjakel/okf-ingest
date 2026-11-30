function check_matlab()
%CHECK_MATLAB Conformance check: MATLAB binding vs conformance/expected/*.json.
%   Mirrors check_py.py -- collects every failure, then errors (nonzero exit
%   under matlab -batch / octave --eval). Run from anywhere:
%     matlab -batch "run('conformance/check_matlab.m')"   or
%     octave --eval "run('conformance/check_matlab.m')"
%   Note: jsondecode mangles JSON keys containing '.', '|', '/', ' ' or '%'
%   into struct field names, so every map keyed by such strings (content
%   hashes, resolutions, link_rows_from, rule_counts, by_kind) is read from the
%   raw JSON text: by regexp in the older sections, by json_map() below in the
%   v0.3 ones.

here = fileparts(mfilename('fullpath'));
addpath(fullfile(here, '..', 'matlab'));
fails = {};
    function chk(name, got, want)
        if ~isequaln(norm_v(got), norm_v(want))
            fails{end + 1} = sprintf('%s: got %s want %s', name, disp_v(got), disp_v(want));
        end
    end

% sha1 self-test (pure-M implementation) against FIPS 180-1 vectors
chk('sha1.abc', okf.internal.sha1_hex(uint8('abc')), ...
    'a9993e364706816aba3e25717850c26c9cd0d89d');
chk('sha1.empty', okf.internal.sha1_hex(uint8([])), ...
    'da39a3ee5e6b4b0d3255bfef95601890afd80709');

% --- store (conformant) ---
ing = okf.ingest(fullfile(here, 'bundles', 'store'));
raw = fileread(fullfile(here, 'expected', 'store.json'));
exp_store = jsondecode(raw);
chk('store.okf_version', ing.bundle.okf_version, exp_store.bundle.okf_version);
chk('store.n_concepts', ing.summary.n_concepts, exp_store.bundle.n_concepts);
chk('store.n_conformant', ing.summary.n_conformant, exp_store.bundle.n_conformant);
chk('store.conformant', ing.summary.conformant, exp_store.bundle.conformant);
chk('store.errors', ing.summary.errors, 0);
chk('store.links_total', ing.summary.links_total, 8);
chk('store.links_broken', ing.summary.links_broken, 1);
want_h = regexp(raw, '"customers\.md":\s*"([0-9a-f]{40})"', 'tokens', 'once');
got_h = '';
for i = 1:numel(ing.bundle.concepts)
    if strcmp(ing.bundle.concepts(i).path, 'customers.md')
        got_h = ing.bundle.concepts(i).content_hash;
    end
end
chk('store.content_hash[customers.md]', got_h, want_h{1});

% --- fetch path: ingest the same bundle from a tar archive (offline) ---
tmp = tempname();
mkdir(tmp);
% plain .tar: the tar() builtin gzips by extension in MATLAB but not Octave;
% a plain archive keeps the round-trip portable across both.
tarp = fullfile(tmp, 'store.tar');
try
    tar(tarp, {'store'}, fullfile(here, 'bundles'));
    ing3 = okf.ingest(tarp);
    chk('fetch.tar.n_concepts', ing3.summary.n_concepts, 3);
    chk('fetch.tar.conformant', ing3.summary.conformant, true);
catch err
    fails{end + 1} = sprintf('fetch.tar: %s', err.message);
end
try
    rmdir(tmp, 's');
catch
end

% --- negative: the conformance failures of SPEC 11.1 ---
ing2 = okf.ingest(fullfile(here, 'bundles', 'negative'));
rawn = fileread(fullfile(here, 'expected', 'negative.json'));
expn = jsondecode(rawn);
chk('negative.conformant', ing2.summary.conformant, expn.bundle.conformant);
chk('negative.errors', ing2.summary.errors, expn.validation.errors);
chk('negative.n_concepts', ing2.summary.n_concepts, expn.bundle.n_concepts);
chk('negative.n_conformant', ing2.summary.n_conformant, expn.bundle.n_conformant);
chk('negative.not_concepts', ing2.summary.not_concepts, expn.bundle.not_concepts);
% One file can break two rules (log.md does), so compare path|rule pairs.
want_er = cell(1, numel(expn.validation.error_rules));
for i = 1:numel(expn.validation.error_rules)
    want_er{i} = sprintf('%s|%s', expn.validation.error_rules(i).path, ...
                         expn.validation.error_rules(i).rule);
end
chk('negative.error_rules', pairs_of(ing2.findings, 'error'), sort(want_er));
[wk, wv] = json_map(rawn, 'warn_rule_counts');
chk('negative.warn_rule_counts', ...
    count_by(field_where(ing2.findings, 'rule', 'severity', 'warn')), fmt_counts(wk, wv));
chk('negative.not_concepts_list', ing2.bundle.not_concepts, cellstr(expn.not_concepts)');

% --- wikilinks ---
ingw = okf.ingest(fullfile(here, 'bundles', 'wikilinks'));
raww = fileread(fullfile(here, 'expected', 'wikilinks.json'));
expw = jsondecode(raww);
chk('wikilinks.n_concepts', ingw.summary.n_concepts, expw.bundle.n_concepts);
chk('wikilinks.conformant', ingw.summary.conformant, expw.bundle.conformant);
chk('wikilinks.links_total', ingw.summary.links_total, expw.links.total);
chk('wikilinks.links_broken', ingw.summary.links_broken, expw.links.broken);
% resolutions from raw JSON (keys contain '.' and '|')
res_tok = regexp(raww, '"([^"]+\|[^"]+)":\s*(null|"[^"]*")', 'tokens');
for i = 1:numel(res_tok)
    key = res_tok{i}{1};
    want_raw = res_tok{i}{2};
    if strcmp(want_raw, 'null')
        want = '';
    else
        want = want_raw(2:end - 1);
    end
    bar = find(key == '|', 1);
    src = key(1:bar - 1);
    raw_ref = key(bar + 1:end);
    got = '';
    for j = 1:numel(ingw.links)
        l = ingw.links(j);
        if strcmp(l.src_path, src) && strcmp(l.dst_raw, raw_ref)
            got = l.dst_path;
        end
    end
    chk(sprintf('wikilinks.%s', key), got, want);
end

% --- v0.2 (generated/sources/verified; generated.at timestamp fallback) ---
ingv = okf.ingest(fullfile(here, 'bundles', 'v02'));
rawv = fileread(fullfile(here, 'expected', 'v02.json'));
expv = jsondecode(rawv);
chk('v02.okf_version', ingv.bundle.okf_version, expv.bundle.okf_version);
chk('v02.n_concepts', ingv.summary.n_concepts, expv.bundle.n_concepts);
chk('v02.conformant', ingv.summary.conformant, expv.bundle.conformant);
chk('v02.errors', ingv.summary.errors, expv.validation.errors);
chk('v02.warnings', ingv.summary.warnings, expv.validation.warnings);
chk('v02.links_total', ingv.summary.links_total, expv.links.total);
chk('v02.links_broken', ingv.summary.links_broken, expv.links.broken);
for i = 1:numel(expv.validation.forbidden_rules)
    fr = expv.validation.forbidden_rules{i};
    present = false;
    for j = 1:numel(ingv.findings)
        if strcmp(ingv.findings(j).rule, fr)
            present = true;
        end
    end
    chk(sprintf('v02.no_%s', fr), present, false);
end
% timestamps from raw JSON (keys contain '.'; jsondecode mangles them)
ts_tok = regexp(rawv, '"([a-z]+\.md)":\s*"([0-9TZ:.-]+)"', 'tokens');
for i = 1:numel(ts_tok)
    pth = ts_tok{i}{1};
    want = ts_tok{i}{2};
    got = '';
    for j = 1:numel(ingv.bundle.concepts)
        if strcmp(ingv.bundle.concepts(j).path, pth)
            got = ingv.bundle.concepts(j).timestamp;
        end
    end
    chk(sprintf('v02.timestamp[%s]', pth), got, want);
end
% lock the parser extension itself: nested shapes survive into frontmatter
wfm = [];
for j = 1:numel(ingv.bundle.concepts)
    if strcmp(ingv.bundle.concepts(j).path, 'widget.md')
        wfm = ingv.bundle.concepts(j).frontmatter;
    end
end
if ~isa(wfm, 'containers.Map')
    fails{end + 1} = 'v02.shape: widget.md frontmatter did not parse (nested YAML unsupported?)';
else
    gen = wfm('generated');
    chk('v02.shape.generated_is_map', isa(gen, 'containers.Map'), true);
    chk('v02.shape.generated_at', gen('at'), '2026-08-01T00:00:00Z');
    src = wfm('sources');
    chk('v02.shape.sources_is_cell', iscell(src) && numel(src) == 2, true);
    s1 = src{1};
    chk('v02.shape.source1_id', s1('id'), 'widget-schema');
    chk('v02.shape.source1_usage_count_verbatim', s1('usage_count'), '5000');
    vrf = wfm('verified');
    v1 = vrf{1};
    chk('v02.shape.verified_by', v1('by'), 'human:reviewer');
    uw = wfm('usage_window');
    chk('v02.shape.usage_window_from', uw('from'), '2026-06-01');
end

% --- v0.2 Attested Computation: SPEC 6.2 frontmatter path fields as edges ---
inga = okf.ingest(fullfile(here, 'bundles', 'v02_attested'));
expa = jsondecode(fileread(fullfile(here, 'expected', 'v02_attested.json')));
chk('v02a.n_files', inga.summary.n_files, expa.bundle.n_files);
chk('v02a.n_concepts', inga.summary.n_concepts, expa.bundle.n_concepts);
chk('v02a.n_conformant', inga.summary.n_conformant, expa.bundle.n_conformant);
chk('v02a.conformant', inga.summary.conformant, expa.bundle.conformant);
chk('v02a.errors', inga.summary.errors, expa.validation.errors);
chk('v02a.warnings', inga.summary.warnings, expa.validation.warnings);
chk('v02a.links_total', inga.summary.links_total, expa.links.total);
chk('v02a.links_broken', inga.summary.links_broken, expa.links.broken);
for i = 1:numel(expa.validation.forbidden_rules)
    fr = expa.validation.forbidden_rules{i};
    present = false;
    for j = 1:numel(inga.findings)
        if strcmp(inga.findings(j).rule, fr)
            present = true;
        end
    end
    chk(sprintf('v02a.no_%s', fr), present, false);
end
rcn = fieldnames(expa.validation.rule_counts);
for i = 1:numel(rcn)
    got = 0;
    for j = 1:numel(inga.findings)
        if strcmp(inga.findings(j).rule, rcn{i})
            got = got + 1;
        end
    end
    chk(sprintf('v02a.rule[%s]', rcn{i}), got, expa.validation.rule_counts.(rcn{i}));
end
kn = fieldnames(expa.links.by_kind);
for i = 1:numel(kn)
    got = 0;
    for j = 1:numel(inga.links)
        if strcmp(inga.links(j).kind, kn{i})
            got = got + 1;
        end
    end
    chk(sprintf('v02a.kind[%s]', kn{i}), got, expa.links.by_kind.(kn{i}));
end
tn = fieldnames(expa.links.by_target);
for i = 1:numel(tn)
    got = 0;
    for j = 1:numel(inga.links)
        if strcmp(inga.links(j).target, tn{i})
            got = got + 1;
        end
    end
    chk(sprintf('v02a.target[%s]', tn{i}), got, expa.links.by_target.(tn{i}));
end
% lock the parser extension itself: the Attested Computation shapes survive
cfm = [];
for j = 1:numel(inga.bundle.concepts)
    if strcmp(inga.bundle.concepts(j).path, 'computations/throughput.md')
        cfm = inga.bundle.concepts(j).frontmatter;
    end
end
if ~isa(cfm, 'containers.Map')
    fails{end + 1} = 'v02a.shape: throughput.md frontmatter did not parse';
else
    chk('v02a.shape.runtime', cfm('runtime'), 'duckdb');
    ex = cfm('executor');
    chk('v02a.shape.executor_is_map', isa(ex, 'containers.Map'), true);
    chk('v02a.shape.executor_resource', ex('resource'), 'skills/run-local.md');
    prm = cfm('parameters');
    chk('v02a.shape.parameters_is_cell', iscell(prm) && numel(prm) == 2, true);
    p1 = prm{1};
    chk('v02a.shape.param1_name', p1('name'), 'day');
    chk('v02a.shape.param1_type', p1('type'), 'string');
    vrfa = cfm('verified');
    chk('v02a.shape.verified_is_cell', iscell(vrfa) && numel(vrfa) == 2, true);
end

% --- yaml_scalars: the YAML 1.1 words must never become booleans -----------
% The MATLAB subset parser keeps every scalar as raw text, so true/false arrive
% as strings here too; that is by design and is asserted as such.
ingy = okf.ingest(fullfile(here, 'bundles', 'yaml_scalars'));
rawy = fileread(fullfile(here, 'expected', 'yaml_scalars.json'));
expy = jsondecode(rawy);
fmy = [];
for j = 1:numel(ingy.bundle.concepts)
    if strcmp(ingy.bundle.concepts(j).path, 'scalars.md')
        fmy = ingy.bundle.concepts(j).frontmatter;
    end
end
if ~isa(fmy, 'containers.Map')
    fails{end + 1} = 'ys.shape: scalars.md frontmatter did not parse';
else
    sk = fieldnames(expy.strings_every_binding);
    for i = 1:numel(sk)
        chk(sprintf('ys.str[%s]', sk{i}), fmy(sk{i}), expy.strings_every_binding.(sk{i}));
    end
    bk = fieldnames(expy.booleans_as_text_rawtext_bindings);
    for i = 1:numel(bk)
        chk(sprintf('ys.rawbool[%s]', bk{i}), fmy(bk{i}), ...
            expy.booleans_as_text_rawtext_bindings.(bk{i}));
    end
    prm = fmy('parameters');
    got = cell(1, numel(prm));
    for i = 1:numel(prm)
        pi_ = prm{i};
        got{i} = pi_('name');
    end
    chk('ys.parameter_names', got, expy.parameter_names');
end

% --- code_fences: references inside fenced code are not extracted ---------
ingf = okf.ingest(fullfile(here, 'bundles', 'code_fences'));
expf = jsondecode(fileread(fullfile(here, 'expected', 'code_fences.json')));
chk('cf.n_concepts', ingf.summary.n_concepts, expf.bundle.n_concepts);
chk('cf.conformant', ingf.summary.conformant, expf.bundle.conformant);
chk('cf.links_total', ingf.summary.links_total, expf.links.total);
chk('cf.links_broken', ingf.summary.links_broken, expf.links.broken);
raws = cell(1, numel(ingf.links));
for i = 1:numel(ingf.links)
    raws{i} = ingf.links(i).dst_raw;
end
for i = 1:numel(expf.must_not_extract)
    bad = expf.must_not_extract{i};
    chk(sprintf('cf.absent[%s]', bad), any(strcmp(bad, raws)), false);
end

% --- rank (Personalized PageRank: exact, deterministic, parity-locked) ---
ingr = okf.ingest(fullfile(here, 'bundles', 'store'));
expr = jsondecode(fileread(fullfile(here, 'expected', 'rank.json')));
ranked = okf.ppr(ingr, expr.start, 'damping', expr.damping, 'k', 10);
chk('rank.n', numel(ranked), numel(expr.ranking));
for i = 1:min(numel(ranked), numel(expr.ranking))
    chk(sprintf('rank.%d.path', i), ranked(i).path, expr.ranking(i).path);
    chk(sprintf('rank.%d.score', i), okf.round_dec(ranked(i).score, 8), ...
        expr.ranking(i).score);
end

% --- query seeding (lexical seeds -> multi-seed PPR, parity-locked) ---
expq = jsondecode(fileread(fullfile(here, 'expected', 'query.json')));
got_seeds = okf.seeds(ingr, expq.query, 5);
chk('query.n_seeds', numel(got_seeds), numel(expq.seeds));
starts = {};
weights = [];
for i = 1:min(numel(got_seeds), numel(expq.seeds))
    chk(sprintf('query.seed.%d.path', i), got_seeds(i).path, expq.seeds(i).path);
    chk(sprintf('query.seed.%d.score', i), got_seeds(i).score, expq.seeds(i).score);
end
for i = 1:numel(got_seeds)
    starts{end + 1} = got_seeds(i).path; %#ok<AGROW>
    weights(end + 1) = got_seeds(i).score; %#ok<AGROW>
end
qr = okf.ppr(ingr, starts, 'weights', weights, 'k', 10);
chk('query.n', numel(qr), numel(expq.ranking));
for i = 1:min(numel(qr), numel(expq.ranking))
    chk(sprintf('query.%d.path', i), qr(i).path, expq.ranking(i).path);
    chk(sprintf('query.%d.score', i), okf.round_dec(qr(i).score, 8), ...
        expq.ranking(i).score);
end

% --- diff (deterministic concept-level changelog) ---
da = fullfile(here, 'bundles', 'diff_a');
db = fullfile(here, 'bundles', 'diff_b');
dd = okf.diff(da, db);
expd = jsondecode(fileread(fullfile(here, 'expected', 'diff.json')));
chk('diff.identical', dd.identical, expd.identical);
chk('diff.added', dd.added, expd.added);
chk('diff.removed', dd.removed, expd.removed);
chk('diff.changed', dd.changed, expd.changed);
chk('diff.type_changed', fmt_field(dd.type_changed), expd.type_changed);
chk('diff.retitled', fmt_field(dd.retitled), expd.retitled);
chk('diff.links_added', fmt_edge(dd.links_added), expd.links_added);
chk('diff.links_removed', fmt_edge(dd.links_removed), expd.links_removed);
chk('diff.broken_added', fmt_edge(dd.broken_added), expd.broken_added);
chk('diff.broken_fixed', fmt_edge(dd.broken_fixed), expd.broken_fixed);
% drift mode: an ingest diffed against its own source directory is identical
ingd = okf.ingest(da);
d0 = okf.diff(ingd, da);
chk('diff.drift_identical', d0.identical, true);

% --- okfignore: .okfignore excludes files from the CONCEPT set, not from the
% tree. Every path in `ignored` carries no frontmatter at all, so errors == 0
% is only reachable if each rule of the grammar actually matched. ------------
ingi = okf.ingest(fullfile(here, 'bundles', 'okfignore'));
expi = jsondecode(fileread(fullfile(here, 'expected', 'okfignore.json')));
% Every key of `bundle`, not_concepts among them: each ignored file carries no
% frontmatter, so one that a pattern failed to cover would be counted there.
bki = fieldnames(expi.bundle);
for i = 1:numel(bki)
    if is_note(bki{i})
        continue;
    end
    chk(sprintf('ign.%s', bki{i}), summary_get(ingi.summary, bki{i}), expi.bundle.(bki{i}));
end
chk('ign.ignored', ingi.bundle.ignored, cellstr(expi.ignored)');
got_ic = {};
got_ir = {};
for i = 1:numel(ingi.bundle.concepts)
    if ingi.bundle.concepts(i).reserved
        got_ir{end + 1} = ingi.bundle.concepts(i).path; %#ok<AGROW>
    else
        got_ic{end + 1} = ingi.bundle.concepts(i).path; %#ok<AGROW>
    end
end
chk('ign.concepts', sort(got_ic), cellstr(expi.concepts)');
chk('ign.reserved_still_read', sort(got_ir), cellstr(expi.reserved_still_read)');
% An ignored file stays an ordinary file in the tree, so a reference to it
% resolves (as a non-concept) instead of breaking.
chk('ign.files_contains', any(strcmp(ingi.bundle.files, expi.files_contains)), true);
chk('ign.files_excludes', any(strcmp(ingi.bundle.files, expi.files_excludes)), false);
got_ii = {};
for i = 1:numel(ingi.findings)
    if strcmp(ingi.findings(i).severity, 'info')
        got_ii{end + 1} = sprintf('%s|%s', ingi.findings(i).path, ...
                                  ingi.findings(i).rule); %#ok<AGROW>
    end
end
want_ii = {};
for i = 1:numel(expi.info_rules)
    want_ii{end + 1} = sprintf('%s|%s', expi.info_rules(i).path, ...
                               expi.info_rules(i).rule); %#ok<AGROW>
end
chk('ign.info_rules', sort(got_ii), want_ii);

% --- OKF v0.3: one fixture, one concept per rule that v0.3 changed ---------
% The core only. The catalog, trust, computations, doctor and context are the
% R and Python surface (the r_python_only block), and so is untyped = "keep".
ingx = okf.ingest(fullfile(here, 'bundles', 'v03'));
rawx = fileread(fullfile(here, 'expected', 'v03.json'));
exv = jsondecode(rawx);
chk('v03.okf_version', ingx.bundle.okf_version, exv.bundle.okf_version);
bkx = fieldnames(exv.bundle);
for i = 1:numel(bkx)
    if is_note(bkx{i}) || strcmp(bkx{i}, 'okf_version')
        continue;
    end
    chk(sprintf('v03.%s', bkx{i}), summary_get(ingx.summary, bkx{i}), exv.bundle.(bkx{i}));
end
chk('v03.root_fallback', ingx.bundle.root_fallback, exv.root_fallback);
chk('v03.not_concepts', ingx.bundle.not_concepts, cellstr(exv.not_concepts)');
got_xc = {};
for i = 1:numel(ingx.bundle.concepts)
    if ~ingx.bundle.concepts(i).reserved
        got_xc{end + 1} = ingx.bundle.concepts(i).path; %#ok<AGROW>
    end
end
chk('v03.concepts', sort(got_xc), cellstr(exv.concepts)');
% Exact maps: every rule over ALL findings, every kind and target over ALL rows.
got_rules = field_where(ingx.findings, 'rule', '', '');
[rk, rv] = json_map(rawx, 'rule_counts');
chk('v03.rule_counts', count_by(got_rules), fmt_counts(rk, rv));
for i = 1:numel(exv.validation.forbidden_rules)
    fr = exv.validation.forbidden_rules{i};
    chk(sprintf('v03.no_%s', fr), any(strcmp(fr, got_rules)), false);
end
[kk, kv] = json_map(rawx, 'by_kind');
chk('v03.by_kind', count_by(field_where(ingx.links, 'kind', '', '')), fmt_counts(kk, kv));
[tk, tv] = json_map(rawx, 'by_target');
chk('v03.by_target', count_by(field_where(ingx.links, 'target', '', '')), fmt_counts(tk, tv));
% Resolutions: the row must exist AND carry the expected concept path (null
% allowed: a directory, a file, a missing target).
[sk, sv] = json_map(rawx, 'resolutions');
for i = 1:numel(sk)
    if is_note(sk{i})
        continue;
    end
    bar = find(sk{i} == '|', 1);
    src = sk{i}(1:bar - 1);
    raw_ref = sk{i}(bar + 1:end);
    has = false;
    got = '';
    for j = 1:numel(ingx.links)
        l = ingx.links(j);
        if strcmp(l.src_path, src) && strcmp(l.dst_raw, raw_ref)
            has = true;
            got = l.dst_path;
        end
    end
    chk(sprintf('v03.has[%s]', sk{i}), has, true);
    chk(sprintf('v03.%s', sk{i}), got, sv{i});
end
[fk, fv] = json_map(rawx, 'link_rows_from');
got_src = field_where(ingx.links, 'src_path', '', '');
for i = 1:numel(fk)
    if is_note(fk{i})
        continue;
    end
    chk(sprintf('v03.rows_from[%s]', fk{i}), sum(strcmp(fk{i}, got_src)), fv{i});
end
got_raw = field_where(ingx.links, 'dst_raw', '', '');
for i = 1:numel(exv.must_not_extract)
    bad = exv.must_not_extract{i};
    chk(sprintf('v03.absent[%s]', bad), any(strcmp(bad, got_raw)), false);
end
% Lock the frontmatter shapes the fixture writes. The subset parser keeps
% every scalar as raw text, so each value is compared as written.
fmx = fm_of(ingx, 'trust/native_ts.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: trust/native_ts.md frontmatter did not parse';
else
    g = fmx('generated');
    chk('v03.shape.flow_unquoted_ts_z', g('at'), '2026-06-20T00:00:00Z');
    chk('v03.shape.flow_plain_with_slash', g('by'), 'agent/x');
    v = fmx('verified');
    chk('v03.shape.flow_unquoted_ts_offset', v('at'), '2026-06-25T00:00:00+00:00');
    chk('v03.shape.flow_quoted_with_colon', v('by'), 'human:ann');
    chk('v03.shape.date_only', fmx('stale_after'), '2026-07-01');
end
fmx = fm_of(ingx, 'trust/mixed.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: trust/mixed.md frontmatter did not parse';
else
    v = fmx('verified');
    chk('v03.shape.seq_of_flow_maps', iscell(v) && numel(v) == 2, true);
    v2 = v{2};
    chk('v03.shape.seq_of_flow_maps_by', v2('by'), 'process:nightly');
    chk('v03.shape.seq_of_flow_maps_at', v2('at'), '2026-06-25T00:00:00Z');
end
fmx = fm_of(ingx, 'computations/inline.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: computations/inline.md frontmatter did not parse';
else
    a = fmx('attester');
    chk('v03.shape.flow_map_path_value', a('resource'), '/attesters/eq.py');
    prm = fmx('parameters');
    chk('v03.shape.parameters_is_cell', iscell(prm) && numel(prm) == 1, true);
    p1 = prm{1};
    chk('v03.shape.param_name', p1('name'), 'year');
    chk('v03.shape.param_required_raw_text', p1('required'), 'true');
end
fmx = fm_of(ingx, 'shape/tags.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: shape/tags.md frontmatter did not parse';
else
    chk('v03.shape.plain_scalar_with_comma', fmx('tags'), 'alpha, beta');
end
fmx = fm_of(ingx, 'trust/malformed_stale.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: trust/malformed_stale.md frontmatter did not parse';
else
    chk('v03.shape.plain_multi_word', fmx('stale_after'), 'next quarter');
end
fmx = fm_of(ingx, 'index.md');
if ~isa(fmx, 'containers.Map')
    fails{end + 1} = 'v03.shape: index.md frontmatter did not parse';
else
    chk('v03.shape.quoted_version', fmx('okf_version'), '0.3');
    chk('v03.shape.plain_with_dashes', fmx('license'), 'CC-BY-4.0');
end

% --- fallback gate: the root fallback follows the DECLARED version ----------
% v02_attested declares none, so its six bare root-relative paths resolve and
% are reported as path_root_relative. Declare 0.3 on a copy of the same files
% and every one of them is a broken reference instead (SPEC 6.2, 12.1).
tmpg = tempname();
try
    cpg = fullfile(tmpg, 'v02_attested');
    mkdir(tmpg);
    copy_tree(fullfile(here, 'bundles', 'v02_attested'), cpg);
    ixg = fullfile(cpg, 'index.md');
    fid = fopen(ixg, 'rb');
    ixb = fread(fid, Inf, '*uint8')';
    fclose(fid);
    chk('fallback_gate.fixture_declares_no_version', ...
        numel(ixb) >= 3 && all(ixb(1:3) == uint8('---')), false);
    fid = fopen(ixg, 'wb');
    fwrite(fid, [uint8(sprintf('---\nokf_version: "0.3"\n---\n\n')) ixb]);
    fclose(fid);
    ingg = okf.ingest(cpg);
    rules_g = field_where(ingg.findings, 'rule', '', '');
    chk('fallback_gate.root_fallback', ingg.bundle.root_fallback, false);
    chk('fallback_gate.path_root_relative', sum(strcmp('path_root_relative', rules_g)), 0);
    chk('fallback_gate.broken_reference', sum(strcmp('broken_reference', rules_g)), ...
        expa.validation.rule_counts.broken_reference + ...
        expa.validation.rule_counts.path_root_relative);
catch err
    fails{end + 1} = sprintf('fallback_gate: %s', err.message);
end
try
    rmdir(tmpg, 's');
catch
end

% --- text model: rules that depend on how a char array holds text ----------
% A MATLAB char is a UTF-16 code unit and an Octave char is a UTF-8 byte.
% Nothing below is covered by a fixture in a way that would tell the two
% apart, so the results are compared as UTF-8 BYTES, which read the same in
% both. Every expected value was produced by the Python binding.
nl = sprintf('\n');
% R16: bytes that are not UTF-8 become U+FFFD, one per maximal subpart.
chk('text.lossy.bad_lead', okf.internal.utf8_lossy(uint8([65 255 66])), [65 239 191 189 66]);
chk('text.lossy.truncated', okf.internal.utf8_lossy(uint8([226 130])), [239 191 189]);
chk('text.lossy.bad_second', okf.internal.utf8_lossy(uint8([240 128])), ...
    [239 191 189 239 191 189]);
chk('text.lossy.surrogate', okf.internal.utf8_lossy(uint8([237 160 128])), ...
    [239 191 189 239 191 189 239 191 189]);
chk('text.lossy.valid_untouched', ...
    okf.internal.utf8_lossy(uint8([195 169 228 184 173 240 159 152 128])), ...
    [195 169 228 184 173 240 159 152 128]);
% R8: percent-decoding yields bytes that are then read as UTF-8.
chk('text.unquote.multibyte', u8(okf.internal.unquote('caf%C3%A9%20x%zz%4')), ...
    [99 97 102 195 169 32 120 37 122 122 37 52]);
chk('text.unquote.invalid_byte', u8(okf.internal.unquote('%FF')), [239 191 189]);
chk('text.unquote.slash', okf.internal.unquote('a%2fb'), 'a/b');
% R1: a byte order mark is dropped before the opening '---' is looked for.
pb = okf.parse_text(native2unicode(uint8([239 187 191 ...
    double(['---' nl 'type: T' nl '---' nl 'x'])]), 'UTF-8'));
chk('text.bom.err', pb.err, '');
chk('text.bom.body', pb.body, 'x');
if isa(pb.meta, 'containers.Map')
    chk('text.bom.type', pb.meta('type'), 'T');
else
    fails{end + 1} = 'text.bom: frontmatter behind a BOM did not parse';
end
pb = okf.parse_text(native2unicode(uint8([239 187 191 double('hello')]), 'UTF-8'));
chk('text.bom.no_frontmatter_err', pb.err, 'no_frontmatter');
chk('text.bom.no_frontmatter_body', u8(pb.body), double('hello'));
% R6: label folding is ASCII only. U+00C9 (C3 89) must not meet U+00E9 (C3 A9).
chk('text.ascii_lower', u8(okf.internal.ascii_lower(native2unicode( ...
    uint8([195 137 65 90 97]), 'UTF-8'))), [195 137 97 122 97]);
chk('text.refstyle_ascii_fold', okf.extract_links(native2unicode(uint8([ ...
    double('Use [X y] and [') 195 137 double(['].' nl nl '[x  Y]: one.md' nl '[']) ...
    195 169 double(']: two.md')]), 'UTF-8')), {'one.md'});
% R2 / R3: an empty block is an empty mapping; a key repeated in ONE mapping
% is refused, in every mapping the subset parser can hold; the same key in
% two different mappings is not a repeat.
pe = okf.parse_text(['---' nl '---' nl nl 'body']);
chk('yaml.empty_block.err', pe.err, '');
chk('yaml.empty_block.is_empty_map', isa(pe.meta, 'containers.Map') && pe.meta.Count == 0, true);
chk('yaml.dup.two_maps_same_key', fm_err(['generated: { by: a, at: b }' nl ...
    'verified: { by: c, at: d }']), '');
chk('yaml.dup.block_then_top_same_key', fm_err(['g:' nl '  by: x' nl 'by: y']), '');
chk('yaml.dup.seq_items_same_key', fm_err(['s:' nl '  - k: 1' nl '  - k: 2']), '');
chk('yaml.dup.top', fm_err(['a: 1' nl 'b: 2' nl 'a: 3']), 'duplicate_key');
chk('yaml.dup.block_map', fm_err(['g:' nl '  by: x' nl '  by: y']), 'duplicate_key');
chk('yaml.dup.flow_map', fm_err('a: { k: 1, k: 2 }'), 'duplicate_key');
chk('yaml.dup.seq_item', fm_err(['s:' nl '  - k: 1' nl '    k: 2']), 'duplicate_key');
chk('yaml.dup.seq_flow_item', fm_err(['s:' nl '  - { k: 1, k: 2 }']), 'duplicate_key');
chk('yaml.top_level_sequence', fm_err(['- a' nl '- b']), 'yaml_parse_error');
% R5: the fallback is read off the leading <major>[.<minor>] digits of
% okf_version, after trimming space, tab, CR and LF. No digits: undeclared.
rf_true = {'0.1', '0.2', '0.2.9', '0', ' 0.2 ', '0.02', '0.x', '0.2-rc1', '', ...
           'draft', 'v0.3', '.3'};
rf_false = {'0.3', '0.3.0', '0.10', '1', '1.0', '0.3-rc1', '1.0-rc1'};
for i = 1:numel(rf_true)
    chk(sprintf('root_fallback[%s]', rf_true{i}), okf.root_fallback(rf_true{i}), true);
end
for i = 1:numel(rf_false)
    chk(sprintf('root_fallback[%s]', rf_false{i}), okf.root_fallback(rf_false{i}), false);
end
chk('root_fallback[absent]', okf.root_fallback([]), true);
chk('root_fallback[trimmed tab/CR/LF]', okf.root_fallback(sprintf('\t0.3\r\n')), false);
% R6: a reference definition's target holds neither '<' nor '>'.
chk('refdef.empty_angle_is_no_definition', ...
    okf.extract_links(['Use [x].' nl nl '[x]: <>']), {});
chk('refdef.angle_target', ...
    okf.extract_links(['Use [x].' nl nl '[x]: <a.md>']), {'a.md'});

% --- a file that is not valid UTF-8 does not stop the read (R16) -----------
tmpl = tempname();
try
    mkdir(tmpl);
    fid = fopen(fullfile(tmpl, 'bad.md'), 'wb');
    fwrite(fid, [uint8(sprintf('---\ntype: Note\ntitle: Bad bytes\n---\n\nA')) ...
                 uint8([255 66 226 130 67 240 159 10])]);
    fclose(fid);
    ingl = okf.ingest(tmpl);
    chk('lossy.n_concepts', ingl.summary.n_concepts, 1);
    chk('lossy.errors', ingl.summary.errors, 0);
    % sha1 of the body the Python binding reads from the same bytes
    chk('lossy.content_hash', ingl.bundle.concepts(1).content_hash, ...
        'efc9ed9efab745bfb71cd38e7cd971d66aeccf6f');
catch err
    fails{end + 1} = sprintf('lossy: %s', err.message);
end
try
    rmdir(tmpl, 's');
catch
end

% --- dogfood: the repo's own bundle must ingest clean ---
dog = okf.ingest(fullfile(here, '..', 'docs', 'okf-bundle'));
chk('dogfood.errors', dog.summary.errors, 0);
chk('dogfood.conformant', dog.summary.conformant, true);
chk('dogfood.nonempty', dog.summary.n_concepts > 0, true);
% Same condition as dogfood.errors, spelled out so a failure names the rule.
chk('dogfood.error_rules', pairs_of(dog.findings, 'error'), {});

if ~isempty(fails)
    fprintf('FAIL\n');
    for i = 1:numel(fails)
        fprintf('  %s\n', fails{i});
    end
    error('okf:conformance', '%d conformance check(s) failed', numel(fails));
end
fprintf('PASS -- MATLAB binding conformant on all fixtures\n');
end

function v = norm_v(v)
%NORM_V Normalize for isequaln: empties unify, cellstr columns/rows unify,
%   numerics to double, logicals kept.
if isempty(v) && ~ischar(v)
    v = [];
elseif ischar(v) && isempty(v)
    v = [];
elseif iscell(v)
    v = v(:)';
elseif isnumeric(v)
    v = double(v);
end
end

function s = disp_v(v)
if ischar(v)
    s = ['''' v ''''];
elseif iscell(v)
    s = ['{' strjoin(cellfun(@disp_v, v, 'UniformOutput', false), ', ') '}'];
elseif islogical(v)
    if v, s = 'true'; else, s = 'false'; end
elseif isnumeric(v) && isscalar(v)
    s = sprintf('%.10g', v);
elseif isnumeric(v)
    s = mat2str(double(v));
else
    s = '<value>';
end
end

function out = fmt_field(xs)
out = {};
for i = 1:numel(xs)
    out{end + 1} = sprintf('%s|%s|%s', xs{i}.path, xs{i}.from, xs{i}.to); %#ok<AGROW>
end
end

function out = fmt_edge(xs)
out = {};
for i = 1:numel(xs)
    out{end + 1} = sprintf('%s|%s', xs{i}.src_path, xs{i}.dst); %#ok<AGROW>
end
end

function tf = is_note(k)
%IS_NOTE A JSON key that starts with '_' is a note, not a value. jsondecode
%   turns '_note' into the field name 'x_note' in MATLAB and keeps it in Octave.
tf = strncmp(k, '_', 1) || strncmp(k, 'x_', 2);
end

function v = summary_get(s, k)
if isfield(s, k)
    v = s.(k);
else
    v = '<no such summary field>';
end
end

function b = u8(s)
%U8 The UTF-8 bytes of a char array, as a double row vector.
b = double(unicode2native(s, 'UTF-8'));
b = b(:)';
end

function e = fm_err(fm)
%FM_ERR The parse error okf.parse_text reports for a frontmatter block.
nl = sprintf('\n');
p = okf.parse_text(['---' nl fm nl '---' nl nl 'body']);
e = p.err;
end

function fm = fm_of(ing, path)
fm = [];
for i = 1:numel(ing.bundle.concepts)
    if strcmp(ing.bundle.concepts(i).path, path)
        fm = ing.bundle.concepts(i).frontmatter;
    end
end
end

function out = field_where(rows, field, where_field, where_value)
%FIELD_WHERE rows(i).(field) as a cellstr; with WHERE_FIELD, only the rows
%   whose WHERE_FIELD equals WHERE_VALUE.
out = {};
for i = 1:numel(rows)
    if isempty(where_field) || strcmp(rows(i).(where_field), where_value)
        out{end + 1} = rows(i).(field); %#ok<AGROW>
    end
end
end

function out = count_by(values)
%COUNT_BY A cellstr as a sorted list of 'value=count': an exact map.
out = {};
if isempty(values)
    return;
end
u = unique(values);
for i = 1:numel(u)
    out{end + 1} = sprintf('%s=%d', u{i}, sum(strcmp(u{i}, values))); %#ok<AGROW>
end
out = sort(out);
end

function out = fmt_counts(ks, vs)
%FMT_COUNTS A json_map() result in the shape count_by() returns; notes skipped.
out = {};
for i = 1:numel(ks)
    if is_note(ks{i})
        continue;
    end
    out{end + 1} = sprintf('%s=%d', ks{i}, vs{i}); %#ok<AGROW>
end
out = sort(out);
end

function out = pairs_of(findings, severity)
%PAIRS_OF Sorted 'path|rule' of the findings with one severity.
out = {};
for i = 1:numel(findings)
    if strcmp(findings(i).severity, severity)
        out{end + 1} = sprintf('%s|%s', findings(i).path, findings(i).rule); %#ok<AGROW>
    end
end
out = sort(out);
end

function [ks, vs] = json_map(raw, key)
%JSON_MAP The flat object stored under "KEY", read from raw JSON text.
%   Keys come back exactly as written, which jsondecode cannot do for a key
%   such as 'links/pct.md|my%20concept.md'. Values: char for a string, [] for
%   null, double for a number. KEY must name one object whose values are
%   scalars; the first occurrence of "KEY": { is used.
ks = {};
vs = {};
i = regexp(raw, ['"' key '"\s*:\s*\{'], 'end', 'once');
if isempty(i)
    error('okf:conformance', 'no object "%s" in the expected JSON', key);
end
i = i + 1;
n = numel(raw);
while i <= n && raw(i) ~= '}'
    if raw(i) ~= '"'
        i = i + 1;                   % whitespace and commas between pairs
        continue;
    end
    [k, i] = json_str(raw, i);
    while raw(i) ~= ':'
        i = i + 1;
    end
    i = i + 1;
    while any(raw(i) == sprintf(' \t\r\n'))
        i = i + 1;
    end
    if raw(i) == '"'
        [v, i] = json_str(raw, i);
    else
        j = i;
        while j <= n && ~any(raw(j) == sprintf(',} \t\r\n'))
            j = j + 1;
        end
        word = raw(i:j - 1);
        i = j;
        if strcmp(word, 'null')
            v = [];
        else
            v = str2double(word);
            if isnan(v)
                error('okf:conformance', 'object "%s" is not flat: %s', key, word);
            end
        end
    end
    ks{end + 1} = k; %#ok<AGROW>
    vs{end + 1} = v; %#ok<AGROW>
end
end

function [s, i] = json_str(raw, i)
%JSON_STR The JSON string that opens at raw(i); I comes back past its close.
%   A backslash escape keeps the character after it, which is all the
%   expected files need (\" and \\).
bs = char(92);
j = i + 1;
s = '';
while raw(j) ~= '"'
    if raw(j) == bs
        j = j + 1;
    end
    s(end + 1) = raw(j); %#ok<AGROW>
    j = j + 1;
end
i = j + 1;
end

function copy_tree(src, dst)
%COPY_TREE Copy a directory tree byte for byte. copyfile is not used: given
%   a directory, MATLAB copies its contents and Octave may copy the directory
%   itself, depending on whether the destination exists.
if exist(dst, 'dir') ~= 7
    mkdir(dst);
end
entries = dir(src);
for i = 1:numel(entries)
    name = entries(i).name;
    if strcmp(name, '.') || strcmp(name, '..')
        continue;
    end
    s = fullfile(src, name);
    d = fullfile(dst, name);
    if entries(i).isdir
        copy_tree(s, d);
    else
        fid = fopen(s, 'rb');
        bytes = fread(fid, Inf, '*uint8');
        fclose(fid);
        fid = fopen(d, 'wb');
        fwrite(fid, bytes);
        fclose(fid);
    end
end
end
