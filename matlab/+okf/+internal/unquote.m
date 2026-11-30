function t = unquote(t)
%UNQUOTE Percent-decode a URI reference (SPEC 6: targets are RFC 3986
%   references, so 'my%20concept.md' names the file 'my concept.md').
%   Each %XX (two hex digits) becomes that byte and the bytes are read as
%   UTF-8; a '%' not followed by two hex digits stays as written.
%
%   Done on UTF-8 BYTES, not on chars: a MATLAB char holds UTF-16 code units
%   and an Octave char holds UTF-8 bytes, and '%C3%A9' has to come out as the
%   one character U+00E9 in both. Decoded bytes that are not valid UTF-8 are
%   replaced by U+FFFD, like the reference binding.
if isempty(t) || ~any(t == '%')
    return;
end
raw = double(unicode2native(t, 'UTF-8'));
raw = raw(:)';
n = numel(raw);
out = zeros(1, n);
k = 0;
i = 1;
while i <= n
    k = k + 1;
    if raw(i) == 37 && i + 2 <= n && hex_val(raw(i + 1)) >= 0 && hex_val(raw(i + 2)) >= 0
        out(k) = 16 * hex_val(raw(i + 1)) + hex_val(raw(i + 2));
        i = i + 3;
    else
        out(k) = raw(i);
        i = i + 1;
    end
end
t = native2unicode(okf.internal.utf8_lossy(uint8(out(1:k))), 'UTF-8');
t = t(:)';
end

function v = hex_val(c)
%HEX_VAL 0..15 for an ASCII hex digit, -1 for anything else.
if c >= 48 && c <= 57
    v = c - 48;
elseif c >= 65 && c <= 70
    v = c - 55;
elseif c >= 97 && c <= 102
    v = c - 87;
else
    v = -1;
end
end
