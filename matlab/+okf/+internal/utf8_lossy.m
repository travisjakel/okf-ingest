function out = utf8_lossy(bytes)
%UTF8_LOSSY Make a byte vector valid UTF-8, the way a lossy decoder reads it.
%   OUT = OKF.INTERNAL.UTF8_LOSSY(BYTES) returns a uint8 row vector in which
%   every ill-formed sequence is replaced by U+FFFD (EF BF BD). Valid input
%   comes back unchanged.
%
%   One file that is not valid UTF-8 must not stop the read of a whole bundle.
%   GNU Octave's native2unicode raises on an illegal byte sequence and MATLAB's
%   substitutes on its own terms, so the repair is done here, on bytes, before
%   either decoder sees them: both then decode valid UTF-8 and agree.
%
%   One U+FFFD per MAXIMAL SUBPART of an ill-formed sequence (Unicode 3.9,
%   table 3-7), which is what Python's errors="replace" does, so the body and
%   its content_hash match the reference binding byte for byte.
b = double(bytes(:)');
n = numel(b);
hi = find(b >= 128);
if isempty(hi)
    out = uint8(b);
    return;
end
bad_at = zeros(1, 0);     % first byte of each ill-formed run
bad_len = zeros(1, 0);    % its length in bytes
k = 1;
while k <= numel(hi)
    i = hi(k);
    lead = b(i);
    lo = 128;
    up = 191;
    if lead >= 194 && lead <= 223
        need = 1;
    elseif lead == 224
        need = 2;
        lo = 160;
    elseif (lead >= 225 && lead <= 236) || lead == 238 || lead == 239
        need = 2;
    elseif lead == 237
        need = 2;
        up = 159;             % D800..DFFF are surrogates, never encoded
    elseif lead == 240
        need = 3;
        lo = 144;
    elseif lead >= 241 && lead <= 243
        need = 3;
    elseif lead == 244
        need = 3;
        up = 143;             % nothing above U+10FFFF
    else
        need = 0;             % 80..BF, C0, C1, F5..FF: never a lead byte
    end
    got = 0;
    ok = need > 0;
    while ok && got < need
        j = i + 1 + got;
        if j > n
            ok = false;
        elseif got == 0
            ok = b(j) >= lo && b(j) <= up;
        else
            ok = b(j) >= 128 && b(j) <= 191;
        end
        if ok
            got = got + 1;
        end
    end
    if ok
        nxt = i + 1 + need;
    else
        bad_at(end + 1) = i; %#ok<AGROW>
        bad_len(end + 1) = 1 + got; %#ok<AGROW>
        nxt = i + 1 + got;
    end
    while k <= numel(hi) && hi(k) < nxt
        k = k + 1;
    end
end
if isempty(bad_at)
    out = uint8(b);
    return;
end
parts = cell(1, 2 * numel(bad_at) + 1);
pos = 1;
for r = 1:numel(bad_at)
    parts{2 * r - 1} = b(pos:bad_at(r) - 1);
    parts{2 * r} = [239 191 189];
    pos = bad_at(r) + bad_len(r);
end
parts{end} = b(pos:n);
out = uint8([parts{:}]);
end
