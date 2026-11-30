function tf = is_external(raw)
%IS_EXTERNAL True when a link target or path field value leaves the bundle.
%   After the #fragment is cut: a URI scheme ('https:', 'mailto:') or a
%   network-path reference ('//host/x'). Such a value produces no link row.
hash_i = find(raw == '#', 1);
if ~isempty(hash_i)
    raw = raw(1:hash_i - 1);
end
tf = ~isempty(regexp(raw, '^[a-zA-Z][a-zA-Z0-9+.-]*:', 'once')) || ...
     strncmp(raw, '//', 2);
end
