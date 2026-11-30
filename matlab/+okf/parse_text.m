function p = parse_text(txt)
%PARSE_TEXT Frontmatter + body from raw text -- mirrors py parse_file.
%   P = OKF.PARSE_TEXT(TXT) returns a struct with fields:
%     meta  -- containers.Map of frontmatter (or [])
%     body  -- normalized body text (EOLs stripped like Python splitlines)
%     err   -- '' | 'no_frontmatter' | 'unclosed_frontmatter' |
%              'yaml_parse_error' | 'duplicate_key'
%   An empty frontmatter block (the opening '---' directly followed by the
%   closing one, or holding only comments) is an EMPTY map with err '': no
%   type, so not a concept, and not an error.

% A UTF-8 byte order mark is not content. Left in, it hides the opening
% '---', so a file with real frontmatter reads as having none.
% U+FEFF is one char in MATLAB (UTF-16) and three in Octave (UTF-8 bytes), so
% the mark is spelled by the same decoder that produced TXT instead of being
% written as a literal.
bom = native2unicode(uint8([239 187 191]), 'UTF-8');
if ~isempty(bom) && numel(txt) >= numel(bom) && strncmp(txt, bom, numel(bom))
    txt = txt(numel(bom) + 1:end);
end
raw = okf.internal.split_lines(txt);
full_txt = strjoin(raw, sprintf('\n'));
i = 1;
while i <= numel(raw) && isempty(strtrim(raw{i}))
    i = i + 1;
end
if i > numel(raw) || ~is_fence(raw{i})
    p = struct('meta', [], 'body', full_txt, 'err', 'no_frontmatter');
    return;
end
opn = i;
close_i = 0;
for j = opn + 1:numel(raw)
    if is_fence(raw{j})
        close_i = j;
        break;
    end
end
if close_i == 0
    p = struct('meta', [], 'body', full_txt, 'err', 'unclosed_frontmatter');
    return;
end
fm = strjoin(raw(opn + 1:close_i - 1), sprintf('\n'));
if close_i < numel(raw)
    body = strjoin(raw(close_i + 1:end), sprintf('\n'));
else
    body = '';
end
perr = '';
try
    meta = okf.yaml_parse(fm);
catch err
    meta = [];
    if strcmp(err.identifier, 'okf:yaml_duplicate_key')
        perr = 'duplicate_key';
    else
        perr = 'yaml_parse_error';
    end
end
if isempty(perr) && ~isa(meta, 'containers.Map')
    perr = 'yaml_parse_error';
end
if ~isempty(perr)
    % No metadata is kept from a block that does not parse.
    p = struct('meta', [], 'body', body, 'err', perr);
    return;
end
p = struct('meta', meta, 'body', body, 'err', '');
end

function tf = is_fence(line)
tf = ~isempty(regexp(line, '^---\s*$', 'once'));
end
