function tgt = classify(p, known, files, dirs)
%CLASSIFY What a resolved bundle-relative path names.
%   'concept' (the only case that forms a graph edge), 'file' (a real file
%   that is not a concept), 'dir' (a directory of the bundle, or '' for the
%   bundle root itself) or 'missing'.
if any(strcmp(p, known))
    tgt = 'concept';
elseif any(strcmp(p, files))
    tgt = 'file';
elseif isempty(p) || any(strcmp(p, dirs))
    tgt = 'dir';
else
    tgt = 'missing';
end
end
