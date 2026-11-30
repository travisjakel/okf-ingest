"""OKF v0.3 trust, lifecycle, provenance and attested-computation semantics.

Everything here reads frontmatter families the core already preserves verbatim
and DERIVES meaning from them, which SPEC 11 asks consumers to do: "consumers
SHOULD derive trust tiers and staleness only from the fields specified here".
None of it changes ``validate()``, so the fixture-locked core stays identical
across all five bindings -- these are the R/Python surface only.

Mirrors ``r/okf/R/okf_trust.R``.
"""

import datetime as _dt
import hashlib
import json
import os
import re
from typing import Optional

from .okf import _ISO, _is_external, _is_scope, _norm, resolve_path, _mask_fences  # noqa: F401

# SPEC 5.4: the lifecycle vocabulary is closed. A value outside it is NOT a
# lifecycle status and must not be guessed at -- producers reuse the key for
# their own vocabulary (`active`, `archived`, free prose). Since v0.3 the spec
# says what such a value means: it "is not `stable`", so the concept is not
# current. `status` therefore stays None for it, `status_raw` keeps the value
# as written, and `is_current` is False.
OKF_STATUS = ("draft", "stable", "deprecated")
# What a filter to current knowledge keeps (SPEC 5.4). A draft is current: it is
# the live version, only unreviewed.
CURRENT_STATUS = ("stable", "draft")

_FOOTNOTE = re.compile(r"^\[\^([^]]+)\]:", re.M)
# An ATX heading: 1-6 `#`, a space, the text, an optional closing run of `#`.
_ATX = re.compile(r"^(#{1,6})[ \t]+(.*?)[ \t]*#*[ \t]*$")
_CFENCE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")


def blank(x) -> bool:
    """SPEC 11.2: null, an empty string and an empty list mean an absent key."""
    return x is None or x == "" or x == []


def _maplist(x) -> list:
    """A v0.2 family value as a list of entry-maps, or an empty list.

    Producer extensions reuse these key names with other shapes -- the R_Files
    wiki writes ``sources: 3`` (a count) -- so every family reader checks the
    shape before indexing. A bare mapping counts as one entry (SPEC 5.2).
    """
    if x is None:
        return []
    if isinstance(x, dict):
        return [x] if any(k in x for k in ("by", "at", "resource", "name")) else []
    if isinstance(x, list):
        return [e for e in x if isinstance(e, dict)]
    return []


def family_misshaped(x) -> bool:
    """True when the key is present but carries something other than the v0.2 shape."""
    return x is not None and not _maplist(x)


# `.okfstatus` -- a producer's declaration of how its OWN status vocabulary
# maps onto the closed SPEC 5.4 lifecycle. The R_Files wiki writes
# `status: active|settled|open|archived` on ~390 concepts; without a mapping the
# consumer must treat every one as absent (which it did, correctly, until
# 2026-11-06), and the bundle reads as 100% lifecycle-less. The mapping is the
# PRODUCER's statement, kept beside its pages like `.okfignore`: one file at the
# bundle root, no cascade, `alias = spec` per line, `#` comments. `status_raw`
# always keeps the value as written, so nothing is lost. A bundle without the
# file reads exactly as before.
STATUS_ALIAS_FILE = ".okfstatus"


def status_aliases(root: Optional[str]) -> dict:
    """Parse a bundle's `.okfstatus` into {alias: spec}; {} when absent. A line
    whose right-hand side is not in OKF_STATUS is ignored rather than mapped."""
    if not root:
        return {}
    import os
    f = os.path.join(root, STATUS_ALIAS_FILE)
    if not os.path.isfile(f):
        return {}
    out = {}
    with open(f, encoding="utf-8") as fh:
        for ln in fh.read().splitlines():
            p = ln.strip()
            if not p or p.startswith("#") or "=" not in p:
                continue
            a, _, v = p.partition("=")
            a, v = a.strip(), v.strip()
            if a and v in OKF_STATUS:
                out[a] = v
    return out


def _status(fm: dict, aliases: Optional[dict] = None) -> Optional[str]:
    s = fm.get("status") if isinstance(fm, dict) else None
    if not isinstance(s, str):
        return None
    if s in OKF_STATUS:
        return s
    if aliases and s in aliases:
        return aliases[s]
    return None


_DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


_RFC3339 = re.compile(
    r"^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(\.\d+)?([Zz]|[+-]\d{2}:?\d{2})$")


def instant(x) -> Optional[_dt.datetime]:
    """Parse a SPEC 5 timestamp; None if it is not one.

    v0.3 allows exactly two forms: an RFC 3339 date-time with an offset, and an
    RFC 3339 full-date, which means the start of that day in UTC. A date-time
    WITHOUT an offset has no defined instant and stays invalid.

    Reading a bare date as "no instant" (before 0.13.1) made such a concept
    silently never stale: the fixture's ``stale_after: 2027-01-01`` was still
    fresh at 2099.
    """
    if not isinstance(x, str) or not x:
        return None
    if _DATE.match(x):
        x = x + "T00:00:00Z"
    if not _RFC3339.match(x):
        return None
    y = x.upper()
    y = y[:-1] + "+00:00" if y.endswith("Z") else y
    if re.search(r"[+-]\d{4}$", y):
        y = y[:-2] + ":" + y[-2:]
    # fromisoformat() before Python 3.11 takes 3 or 6 fractional digits only.
    m = re.match(r"^(.*T\d{2}:\d{2}:\d{2})(\.\d+)?(.*)$", y)
    if m and m.group(2):
        y = m.group(1) + (m.group(2) + "000000")[:7] + m.group(3)
    try:
        return _dt.datetime.fromisoformat(y)
    except ValueError:
        return None


def timestamps_not_instant(fm) -> list:
    """Every SPEC 5 timestamp-valued key whose value is neither of the two
    forms v0.3 allows (a date-time with an offset, or a date), as ``(key,
    value)`` pairs. ``generated.at`` is checked only beside a legacy
    ``timestamp``: alone it IS the concept timestamp, which ``validate()``
    already reports as ``timestamp_not_iso8601``."""
    if not isinstance(fm, dict):
        return []
    vals = [("stale_after", fm.get("stale_after"))]
    gen = fm.get("generated")
    if fm.get("timestamp") is not None and isinstance(gen, dict):
        vals.append(("generated.at", gen.get("at")))
    for i, v in enumerate(_maplist(fm.get("verified"))):
        vals.append((f"verified[{i}].at", v.get("at")))
    uw = fm.get("usage_window")
    if isinstance(uw, dict):
        vals += [("usage_window.from", uw.get("from")), ("usage_window.to", uw.get("to"))]
    srcs = fm.get("sources")
    for i, s in enumerate(srcs if isinstance(srcs, list) else []):
        if not isinstance(s, dict):
            continue
        vals.append((f"sources[{i}].last_modified", s.get("last_modified")))
        suw = s.get("usage_window")
        if isinstance(suw, dict):
            vals += [(f"sources[{i}].usage_window.from", suw.get("from")),
                     (f"sources[{i}].usage_window.to", suw.get("to"))]
    return [(k, v) for k, v in vals if not blank(v) and instant(v) is None]


def _latest(ats: list) -> Optional[str]:
    """SPEC 5.2: "how recently" is the latest `at`. Compare parsed INSTANTS, not
    the strings: for one instant an offset form sorts above a Z form lexically,
    so a string max can report the wrong verification as the most recent."""
    ats = [a for a in ats if isinstance(a, str) and a]
    if not ats:
        return None
    parsed = [(instant(a), a) for a in ats]
    good = [(t, a) for t, a in parsed if t is not None]
    if not good:
        return ats[-1]
    return max(good, key=lambda p: p[0])[1]


def verified_events(fm) -> tuple:
    """The verification events of a concept, split as SPEC 5.2 and 5.3 ask.

    Returns (valid, current, incomplete). An event needs both ``by`` and a
    parseable ``at``; one without is ignored (and counted in ``incomplete``).
    A valid event is CURRENT when its ``at`` is at or after ``generated.at``,
    or when the concept records no generation time. Only current events give
    the trust tier: when an agent rewrites a concept after a human review, the
    human did not read the new text."""
    fm = fm if isinstance(fm, dict) else {}
    raw = fm.get("verified")
    if blank(raw):
        return [], [], 0
    entries = raw if isinstance(raw, list) else [raw]
    valid, incomplete = [], 0
    for e in entries:
        if (isinstance(e, dict) and isinstance(e.get("by"), str) and e.get("by")
                and instant(e.get("at")) is not None):
            valid.append(e)
        else:
            incomplete += 1
    gen = fm.get("generated")
    gat = gen.get("at") if isinstance(gen, dict) else None
    if blank(gat):
        gat = fm.get("timestamp")          # v0.1 fallback (SPEC Appendix B)
    g_t = instant(gat)
    current = [e for e in valid if g_t is None or instant(e["at"]) >= g_t]
    return valid, current, incomplete


def trust(b, now: Optional[str] = None) -> list:
    """Derive the OKF v0.3 trust and lifecycle state of every concept.

    Trust tiers follow SPEC 5.3: no CURRENT verification event is
    ``unverified``, current events by non-``human:`` actors only is
    ``machine-confirmed``, and a current event by a ``human:<id>`` actor is
    ``human-reviewed``. An event is current when it is at or after
    ``generated.at``. Staleness follows SPEC 5.5: a concept is stale when
    ``now >= stale_after``, an absolute instant, and a ``stale_after`` that does
    not parse is never treated as fresh. ``is_current`` is the SPEC 5.4 filter
    to current knowledge: stable or draft, so neither deprecated nor a status
    outside the vocabulary.
    """
    ref = now or _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    now_t = instant(ref)
    aliases = status_aliases(getattr(b, "root", None)) if getattr(b, "source_kind", "dir") == "dir" else {}
    out = []
    for c in b.concepts:
        fm = c.frontmatter or {}
        valid, current, _inc = verified_events(fm)
        bys = [e["by"] for e in valid]
        if not current:
            tier = "unverified"
        elif any(e["by"].startswith("human:") for e in current):
            tier = "human-reviewed"
        else:
            tier = "machine-confirmed"
        sa_raw = fm.get("stale_after")
        sa = None if blank(sa_raw) else str(sa_raw)
        sa_t = instant(sa)
        malformed = sa is not None and sa_t is None
        gen = fm.get("generated")
        raw = fm.get("status")
        raw = None if blank(raw) else (raw if isinstance(raw, str) else str(raw))
        st = _status(fm, aliases)
        sup = fm.get("superseded_by")
        out.append({
            "path": c.path,
            "status": st,
            "status_raw": raw,
            "is_current": (raw is None) or (st in CURRENT_STATUS),
            "superseded_by": sup if isinstance(sup, str) and sup else None,
            "stale_after": sa,
            "stale_after_malformed": malformed,
            "is_stale": malformed or bool(sa_t and now_t and now_t >= sa_t),
            "trust_tier": tier,
            "verified_at": _latest([e["at"] for e in valid]),
            "verified_by": "; ".join(bys) if bys else None,
            "generated_by": gen.get("by") if isinstance(gen, dict) else None,
            "n_verified": len(valid),
            "n_current": len(current),
        })
    return out


def footnote_labels(body: str) -> list:
    """Markdown footnote definition labels in a body: ``[^label]: text``."""
    return _FOOTNOTE.findall(body or "")


def sources(b) -> list:
    """Extract the ``sources`` provenance entries of a bundle (SPEC 5.1).

    One row per entry, with the per-source credibility signals kept as authored
    -- the spec records signals and refuses to store a score, so this does not
    compute one either. ``cited`` records whether the body attributes a claim to
    the entry through a footnote whose label is the entry's ``id``: the join key
    the spec defines, keyed rather than positional so that reordering the list
    cannot silently misattribute.
    """
    out = []
    for c in b.concepts:
        ss = _maplist((c.frontmatter or {}).get("sources"))
        if not ss:
            continue
        labels = footnote_labels(c.body)
        for k, s in enumerate(ss, start=1):
            sid = s.get("id")
            res = s.get("resource")
            res = res if isinstance(res, str) else None
            out.append({
                "path": c.path, "idx": k,
                "id": sid if isinstance(sid, str) else None,
                "resource": res,
                "title": s.get("title"), "author": s.get("author"),
                "usage_count": None if s.get("usage_count") is None else str(s.get("usage_count")),
                "last_modified": None if s.get("last_modified") is None else str(s.get("last_modified")),
                "is_scope": bool(res and not _is_external(res) and _is_scope(res)),
                "cited": bool(isinstance(sid, str) and sid in labels),
            })
    return out


def computation_fence(body: str) -> Optional[str]:
    """The inline computation of an Attested Computation (SPEC 10.3): the first
    fenced code block in the section headed ``Computation``, at any ATX heading
    level. The section ends at the next heading of the same or a higher level.

    Returns the fence CONTENTS, or None when the section or a closed fence is
    absent. Headings inside a fenced block are not headings.
    """
    lines = (body or "").split("\n")
    level, i, n = None, 0, len(lines)
    fence_ch, fence_len = "", 0
    while i < n:
        ln = lines[i]
        f = _CFENCE.match(ln)
        if fence_ch:
            if f and f.group(1)[0] == fence_ch and len(f.group(1)) >= fence_len and not f.group(2).strip():
                fence_ch, fence_len = "", 0
            i += 1
            continue
        if f:
            if level is not None:
                ch, run = f.group(1)[0], len(f.group(1))
                for j in range(i + 1, n):
                    g = _CFENCE.match(lines[j])
                    if g and g.group(1)[0] == ch and len(g.group(1)) >= run and not g.group(2).strip():
                        return "\n".join(lines[i + 1:j])
                return None
            fence_ch, fence_len = f.group(1)[0], len(f.group(1))
            i += 1
            continue
        h = _ATX.match(ln)
        if h:
            depth = len(h.group(1))
            if level is not None and depth <= level:
                return None
            if level is None and h.group(2).strip().lower() == "computation":
                level = depth
        i += 1
    return None


def computations(b, now: Optional[str] = None) -> list:
    """Read the Attested Computation contracts in a bundle (SPEC 10).

    Reads and binds only -- nothing here executes or attests anything. The
    computation is either an inline fenced block under a ``# Computation``
    heading (SPEC 10.3) or a file named by the ``computation`` path field;
    declaring both, or neither, is a defect ``doctor()`` reports.
    """
    tr = {t["path"]: t for t in trust(b, now=now)}
    targets = b.files or b.known
    out = []
    for c in b.concepts:
        if c.type != "Attested Computation":
            continue
        fm = c.frontmatter or {}
        cp = fm.get("computation")
        cp = cp if isinstance(cp, str) else None
        inline = computation_fence(c.body)
        if cp and inline is not None:
            form = "both"
        elif cp:
            form = "file"
        elif inline is not None:
            form = "inline"
        else:
            form = "none"
        if form in ("file", "both"):
            p, _how = resolve_path(cp, c.path, targets, b.root_fallback)
            txt = None
            if p:
                try:
                    with open(os.path.join(b.root, p), encoding="utf-8") as fh:
                        txt = fh.read().rstrip("\n")
                except OSError:
                    txt = None
        else:
            txt = inline
        ps = _maplist(fm.get("parameters"))
        ex = fm.get("executor") if isinstance(fm.get("executor"), dict) else {}
        at = fm.get("attester") if isinstance(fm.get("attester"), dict) else {}
        t = tr.get(c.path, {})
        runtime = fm.get("runtime")
        ares = at.get("resource")
        ares = ares if isinstance(ares, str) and ares else None
        aok = bool(ares) and (_is_external(ares) or resolve_path(
            ares, c.path, targets, b.root_fallback, getattr(b, "dirs", None))[0] is not None)
        out.append({
            "path": c.path, "title": c.title, "runtime": fm.get("runtime"),
            # SPEC 10.2 / 10.3: a value MUST NOT be shown as attested without a
            # runtime and an attester, and a computation that cannot be found
            # makes the concept not attestable.
            "attestable": bool(not blank(runtime) and aok and txt is not None),
            "computation_path": cp, "computation": txt, "form": form,
            "n_parameters": len(ps), "parameters": json.dumps(ps),
            "executor": ex.get("resource"), "receipt": json.dumps(ex.get("receipt")),
            "attester": at.get("resource"),
            "status": t.get("status"), "stale_after": t.get("stale_after"),
            "is_stale": t.get("is_stale"), "trust_tier": t.get("trust_tier"),
        })
    return out


def canonicalize(txt: str) -> str:
    """Canonicalize a computation artifact for comparison.

    Collapses runs of whitespace, trims each line and drops blank lines, so a
    re-derived binding and a receipt's recorded artifact compare equal despite
    formatting. Deliberately conservative: it does NOT touch case, comments or
    token order, because a consumer that normalises too much stops detecting the
    rewrite it exists to detect.
    """
    lines = [re.sub(r"\s+", " ", l).strip() for l in (txt or "").split("\n")]
    return "\n".join(l for l in lines if l)


def bind(contract: dict, params: Optional[dict] = None) -> dict:
    """Bind parameter values into an Attested Computation, deterministically.

    The agent supplies *values* for the declared ``parameters`` and MUST NOT
    author or edit the computation (SPEC 10.3). Binding the computation with
    those values into the executable artifact is the consumer's job, and the
    attester independently re-derives the same binding to compare against what
    actually ran. Shipping that derivation here -- in the deterministic layer,
    with no execution -- is what lets an attester be three lines: bind,
    canonicalise, compare.

    Substitution is textual and runtime-agnostic: every occurrence of ``@name``,
    ``$name`` or ``{{name}}`` becomes the supplied value. An undeclared
    parameter name and a missing required parameter are both errors, because a
    silent partial binding is exactly the failure attestation exists to catch.
    """
    params = params or {}
    txt = contract.get("computation")
    if not txt:
        raise ValueError("contract has no computation text")
    decl = json.loads(contract.get("parameters") or "[]")
    names = [str(p.get("name")) for p in decl]
    unknown = [k for k in params if k not in names]
    if unknown:
        raise ValueError("parameter(s) not declared by the contract: " + ", ".join(unknown))
    for p in decl:
        req = p.get("required") in (True, "true")
        if req and p.get("name") not in params:
            raise ValueError("required parameter missing: " + str(p.get("name")))
    for nm in names:
        if nm not in params:
            continue
        v = str(params[nm])
        w = re.escape(nm)
        txt = re.sub(r"@" + w + r"\b", v, txt)
        txt = re.sub(r"\$" + w + r"\b", v, txt)
        txt = re.sub(r"\{\{\s*" + w + r"\s*\}\}", v, txt)
    canon = canonicalize(txt)
    return {"artifact": txt, "canonical": canon,
            "hash": hashlib.sha1(canon.encode("utf-8")).hexdigest()}
