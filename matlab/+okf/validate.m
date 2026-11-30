function out = validate(b)
%VALIDATE Findings for a bundle -- mirrors py validate().
%   Errors are exactly the conformance failures SPEC 11.1 names: a
%   frontmatter block that is not a YAML mapping with unique keys, and a
%   reserved file that breaks section 8 or 9. Everything else is a warning or
%   an info note. Rows: path, severity (error|warn|info), rule, message.
out = struct('path', {}, 'severity', {}, 'rule', {}, 'message', {});
    function add(path, sev, rule, msg)
        out(end + 1) = struct('path', path, 'severity', sev, ...
                              'rule', rule, 'message', msg);
    end
if isfield(b, 'not_concepts')
    for i = 1:numel(b.not_concepts)
        add(b.not_concepts{i}, 'warn', 'not_a_concept', ...
            ['no frontmatter or no non-empty type, so not a concept (SPEC 3.2); ' ...
             'skipped. List it in .okfignore to say so on purpose']);
    end
end
for i = 1:numel(b.concepts)
    c = b.concepts(i);
    if c.reserved
        fr = reserved_findings(c);
        for k = 1:numel(fr)
            add(c.path, 'error', fr{k}{1}, fr{k}{2});
        end
        continue;
    end
    if strcmp(c.parse_error, 'duplicate_key')
        add(c.path, 'error', 'duplicate_key', ...
            'frontmatter repeats a key; keys must be unique (SPEC 4)');
        continue;
    end
    if ~isempty(c.parse_error)
        add(c.path, 'error', 'frontmatter_unparseable', ...
            sprintf('frontmatter does not parse as a YAML mapping (%s)', c.parse_error));
        continue;
    end
    if isempty(c.title)
        add(c.path, 'warn', 'missing_title', 'recommended field title absent');
    end
    if isempty(c.description)
        add(c.path, 'warn', 'missing_description', 'recommended field description absent');
    end
    if isempty(c.timestamp)
        add(c.path, 'warn', 'missing_timestamp', 'recommended field timestamp absent');
    elseif ~ts_ok(c.timestamp)
        add(c.path, 'warn', 'timestamp_not_iso8601', ...
            sprintf('timestamp not ISO-8601: %s', c.timestamp));
    end
end
lk_all = okf.links(b);
for i = 1:numel(lk_all)
    lk = lk_all(i);
    if strcmp(lk.target, 'concept') || strcmp(lk.target, 'scope') || ...
            strcmp(lk.target, 'dir')
        continue;
    end
    if strcmp(lk.target, 'file')
        % The target exists, it is simply not a concept (an attester .py, a
        % computation .sql, a README). SPEC 3.2 and 6.1 expect exactly this.
        add(lk.src_path, 'info', 'non_concept_target', ...
            sprintf('reference resolves to a non-concept file: %s', lk.dst_raw));
    elseif strcmp(lk.kind, 'body') || strcmp(lk.kind, 'wikilink')
        add(lk.src_path, 'warn', 'broken_link', ...
            sprintf('unresolved link: %s', lk.dst_raw));
    else
        add(lk.src_path, 'warn', 'broken_reference', ...
            sprintf('unresolved %s path: %s', lk.kind, lk.dst_raw));
    end
end
% A path field that resolves only against the bundle root. Only a bundle that
% declares 0.2 or earlier (or nothing) gets here: SPEC 6.2 keeps that reading
% as a fallback for it, and a 0.3 bundle's bare path is simply missing.
fb = true;
if isfield(b, 'okf_version')
    fb = okf.root_fallback(b.okf_version);
end
if fb
    if isfield(b, 'files') && ~isempty(b.files)
        targets = b.files;
    else
        targets = b.known;
    end
    if isfield(b, 'dirs')
        dirs = b.dirs;
    else
        dirs = {};
    end
    for i = 1:numel(b.concepts)
        c = b.concepts(i);
        fps = okf.fm_paths(c.frontmatter);
        for j = 1:numel(fps)
            kind = fps{j}{1};
            raw = fps{j}{2};
            if okf.internal.is_external(raw) || ...
                    (strcmp(kind, 'source') && okf.is_scope(raw))
                continue;
            end
            if raw(1) == '/'
                continue;
            end
            [~, how] = okf.resolve_path(raw, c.path, targets, true, dirs);
            if strcmp(how, 'root')
                add(c.path, 'info', 'path_root_relative', ...
                    sprintf(['%s path resolves only from the bundle root, through ' ...
                             'the v0.2 fallback; write it as /%s (SPEC 6.2)'], kind, raw));
            end
        end
    end
end
% orphan concepts: non-reserved, parseable, no inbound link
inbound = {};
for i = 1:numel(lk_all)
    if lk_all(i).resolved
        inbound{end + 1} = lk_all(i).dst_path; %#ok<AGROW>
    end
end
for i = 1:numel(b.concepts)
    c = b.concepts(i);
    if c.reserved || ~isempty(c.parse_error)
        continue;
    end
    if ~any(strcmp(c.path, inbound))
        add(c.path, 'warn', 'orphan', 'no inbound links (orphan concept)');
    end
end
end

function tf = ts_ok(x)
%TS_OK SPEC 5: an ISO 8601 date-time with an explicit UTC offset, or (v0.3)
%   an RFC 3339 full-date, which means the start of that day in UTC. A bare
%   local date-time still fails: the offset is the point of the rule.
tf = ~isempty(regexp(x, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$', 'once')) || ...
     ~isempty(regexp(x, '^\d{4}-\d{2}-\d{2}$', 'once'));
end

function out = reserved_findings(c)
%RESERVED_FINDINGS SPEC 11.1 rule 2: a reserved file agrees with section 8
%   or 9. Returns a cell array of {rule, message} pairs, all errors.
out = {};
slash = find(c.path == '/', 1, 'last');
if isempty(slash)
    name = c.path;
else
    name = c.path(slash + 1:end);
end
has_fm = ~strcmp(c.parse_error, 'no_frontmatter');
if strcmp(name, 'index.md')
    if ~isempty(slash)
        if has_fm
            out{end + 1} = {'index_frontmatter', ...
                'an index.md below the bundle root has no frontmatter (SPEC 8)'};
        end
    elseif strcmp(c.parse_error, 'duplicate_key')
        out{end + 1} = {'duplicate_key', ...
            'frontmatter repeats a key; keys must be unique (SPEC 4)'};
    elseif has_fm && ~isempty(c.parse_error)
        out{end + 1} = {'frontmatter_unparseable', ...
            sprintf('frontmatter does not parse as a YAML mapping (%s)', c.parse_error)};
    end
    return;
end
if has_fm
    out{end + 1} = {'log_frontmatter', 'log.md has no frontmatter (SPEC 9)'};
end
% Date headings, read with fenced code masked: a '## ' line inside a fence
% is not a heading. ONE finding for the file, however many headings fail.
bad = {};
masked = okf.internal.mask_fences(c.body);
if ~isempty(masked)
    lines = strsplit(masked, sprintf('\n'), 'CollapseDelimiters', false);
    for i = 1:numel(lines)
        ln = lines{i};
        if strncmp(ln, '## ', 3)
            head = strtrim(ln(4:end));
            if isempty(regexp(head, '^\d{4}-\d{2}-\d{2}$', 'once'))
                bad{end + 1} = head; %#ok<AGROW>
            end
        end
    end
end
if ~isempty(bad)
    out{end + 1} = {'log_heading_not_date', ...
        sprintf('%d log.md date heading(s) are not YYYY-MM-DD (SPEC 9); first: %s', ...
                numel(bad), first_chars(bad{1}, 60))};
end
end

function s = first_chars(s, n)
%FIRST_CHARS The first N characters of S, counted as code points.
%   Cut on UTF-8 bytes at a character boundary, so the result is the same
%   whether a char is a UTF-16 code unit (MATLAB) or a UTF-8 byte (Octave).
if numel(s) <= n
    return;
end
bytes = unicode2native(s, 'UTF-8');
bytes = bytes(:)';
starts = find(bytes < 128 | bytes >= 192);    % not a continuation byte
if numel(starts) > n
    s = native2unicode(bytes(1:starts(n + 1) - 1), 'UTF-8');
    s = s(:)';
end
end
