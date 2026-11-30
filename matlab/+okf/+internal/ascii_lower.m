function s = ascii_lower(s)
%ASCII_LOWER Lowercase A-Z only, by arithmetic on the code values.
%   Unicode case folding differs between the five bindings' standard
%   libraries; ASCII folding is the part they share. lower() is not used: in
%   MATLAB it also folds non-ASCII letters, which the rule forbids.
%   Safe on both text models: a UTF-8 byte (Octave) or a UTF-16 code unit
%   (MATLAB) of a non-ASCII character is never in the range 65..90.
m = s >= 'A' & s <= 'Z';
if any(m)
    s(m) = char(double(s(m)) + 32);
end
end
