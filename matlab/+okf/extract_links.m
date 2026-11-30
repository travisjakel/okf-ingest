function out = extract_links(body)
%EXTRACT_LINKS Link targets in a body, fenced code masked.
%   Inline [text](target) links in document order, then reference-style links
%   (SPEC 6.1: "reference-style links" are links) in definition order.
%
%   A reference-style link is counted once per DEFINITION that the body uses,
%   not once per use: [text][label], [label][] and [label] all point at the
%   one '[label]: target' line. A definition is used when '[label]' occurs
%   anywhere outside the definition lines, labels compared case-insensitively
%   (ASCII only) with whitespace runs collapsed. The first definition of a
%   label wins. A label may not start with '^': that is a footnote.
masked = okf.internal.mask_fences(body);
tok = regexp(masked, '\]\(\s*([^)\s]+)', 'tokens');
out = cell(1, numel(tok));
for i = 1:numel(tok)
    out{i} = tok{i}{1};
end
if isempty(masked)
    return;
end
nl = sprintf('\n');
lines = strsplit(masked, nl, 'CollapseDelimiters', false);
labs = {};
tgts = {};
rest = {};
for i = 1:numel(lines)
    % The target excludes '<' as well as '>': '[x]: <>' is then no definition
    % at all, instead of backtracking into one whose target is '<'.
    d = regexp(lines{i}, '^ {0,3}\[([^\]\^][^\]]*)\]:[ \t]*<?([^\s<>]+)>?', ...
               'tokens', 'once');
    if isempty(d)
        rest{end + 1} = lines{i}; %#ok<AGROW>
        continue;
    end
    lab = norm_label(d{1});
    if ~isempty(lab) && ~any(strcmp(lab, labs))
        labs{end + 1} = lab; %#ok<AGROW>
        tgts{end + 1} = d{2}; %#ok<AGROW>
    end
end
if isempty(labs)
    return;
end
hay = '';
if ~isempty(rest)
    hay = okf.internal.ascii_lower(regexprep(strjoin(rest, nl), '[ \t\n]+', ' '));
end
for k = 1:numel(labs)
    if ~isempty(strfind(hay, ['[' labs{k} ']'])) %#ok<STREMP>
        out{end + 1} = tgts{k}; %#ok<AGROW>
    end
end
end

function s = norm_label(s)
%NORM_LABEL Whitespace runs to one space, spaces trimmed, A-Z lowercased.
s = regexprep(s, '[ \t\n]+', ' ');
s = regexprep(s, '^ +| +$', '');
s = okf.internal.ascii_lower(s);
end
