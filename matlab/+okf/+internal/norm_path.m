function [p, ok] = norm_path(p)
%NORM_PATH Collapse '.', '..' and empty segments; forward slashes only.
%   [P, OK] = OKF.INTERNAL.NORM_PATH(P). OK is false when '..' climbs out of
%   the bundle root: SPEC 6 calls such a target external, and a consumer must
%   not read it from the local file system. P is then ''.
%   P may also be '' with OK true: that is the bundle root itself.
ok = true;
p = strrep(p, '\', '/');
segs = strsplit(p, '/', 'CollapseDelimiters', false);
out = {};
for i = 1:numel(segs)
    s = segs{i};
    if isempty(s) || strcmp(s, '.')
        continue;
    elseif strcmp(s, '..')
        if isempty(out)
            p = '';
            ok = false;
            return;
        end
        out(end) = [];
    else
        out{end + 1} = s; %#ok<AGROW>
    end
end
if isempty(out)
    p = '';
else
    p = strjoin(out, '/');
end
end
