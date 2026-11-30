function tf = root_fallback(okf_version)
%ROOT_FALLBACK May a bare path field be resolved from the bundle root?
%   SPEC 6.2 / 12.1: a bundle that declares okf_version 0.2 or earlier, or no
%   version, may have a bare path field resolved from the bundle root. A
%   bundle that declares 0.3 or later may not: there a bare path is relative
%   to its own file, and one that does not resolve that way is missing.
%
%   Reads the leading <major> or <major>.<minor> ASCII digits, after trimming
%   space, tab, CR and LF, so '0.3.1' and '1.0-rc1' are 0.3 and 1.0. A missing
%   minor counts as 0. A value that does not start with a digit counts as
%   undeclared (true), and so does an absent one.
%
%   Read by hand, not with regexp tokens: Octave drops a token for an optional
%   group that did not take part in the match, MATLAB returns '' for it.
tf = true;
if ~ischar(okf_version) || isempty(okf_version)
    return;
end
s = regexprep(okf_version(:)', '^[ \t\r\n]+|[ \t\r\n]+$', '');
n = numel(s);
i = 1;
while i <= n && s(i) >= '0' && s(i) <= '9'
    i = i + 1;
end
if i == 1
    return;
end
major = str2double(s(1:i - 1));
minor = 0;
if i < n && s(i) == '.' && s(i + 1) >= '0' && s(i + 1) <= '9'
    j = i + 1;
    while j <= n && s(j) >= '0' && s(j) <= '9'
        j = j + 1;
    end
    minor = str2double(s(i + 1:j - 1));
end
tf = major < 0 || (major == 0 && minor <= 2);
end
