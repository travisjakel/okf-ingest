function [p, how] = resolve_path(raw, src_rel, targets, fallback, dirs)
%RESOLVE_PATH Resolve a path field (SPEC 6.2).
%   [P, HOW] = OKF.RESOLVE_PATH(RAW, SRC_REL, TARGETS, FALLBACK, DIRS)
%   SPEC 6 first: a leading '/' is from the bundle root, anything else from
%   the directory of the concept's own file. If that names nothing and
%   FALLBACK is set, try the bundle root.
%
%   The fallback is the v0.2 reading. Upstream's v0.2 reference bundles wrote
%   root-relative paths WITHOUT the leading slash (12 of 12 in acme_retail),
%   so v0.3 keeps it for a bundle that declares okf_version 0.2 or earlier, or
%   no version, and for no other (SPEC 6.2, 12.1). Pass
%   okf.root_fallback(b.okf_version). FALLBACK defaults to true and DIRS to
%   none, which is the call the function took before v0.3.
%
%   HOW is 'spec', 'root', 'external' (the value leaves the bundle root) or
%   '' (it names nothing). P is the bundle-relative path for 'spec' and
%   'root'. P may be '' there: that is the bundle root itself, a directory.
%   Test HOW, never isempty(P).
if nargin < 4
    fallback = true;
end
if nargin < 5
    dirs = {};
end
p = '';
how = '';
[spec, state] = okf.internal.target_path(raw, src_rel);
if strcmp(state, 'self')
    return;
end
if strcmp(state, 'external')
    how = 'external';
    return;
end
if found(spec, targets, dirs)
    p = spec;
    how = 'spec';
    return;
end
if ~fallback
    return;
end
hash_i = find(raw == '#', 1);
if ~isempty(hash_i)
    raw = raw(1:hash_i - 1);
end
t = okf.internal.unquote(raw);
if ~isempty(t) && t(1) == '/'
    return;
end
[root, ok] = okf.internal.norm_path(t);
if ok && found(root, targets, dirs)
    p = root;
    how = 'root';
end
end

function tf = found(p, targets, dirs)
tf = isempty(p) || any(strcmp(p, targets)) || any(strcmp(p, dirs));
end
