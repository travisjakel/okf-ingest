function [p, state] = target_path(raw, src_rel)
%TARGET_PATH Where a link target or path field value points (SPEC 6).
%   One rule for body links and path fields: a leading '/' resolves from the
%   bundle root, anything else from the directory of the file that holds it.
%   The #fragment is cut and the rest percent-decoded first.
%
%   STATE is 'self' for a bare #fragment, 'external' when the value climbs out
%   of the bundle root, otherwise 'path' with P the normalised bundle-relative
%   path. P is '' in the first two cases, and ALSO for state 'path' when the
%   value names the bundle root itself, so test STATE, never isempty(P).
hash_i = find(raw == '#', 1);
if ~isempty(hash_i)
    raw = raw(1:hash_i - 1);
end
t = okf.internal.unquote(raw);
p = '';
if isempty(t)
    state = 'self';
    return;
end
if t(1) == '/'
    cand = t(2:end);
else
    slash = find(src_rel == '/', 1, 'last');
    if isempty(slash)
        cand = t;
    else
        cand = [src_rel(1:slash) t];
    end
end
[p, ok] = okf.internal.norm_path(cand);
if ok
    state = 'path';
else
    p = '';
    state = 'external';
end
end
