"""okf — Open Knowledge Format ingestion (Python binding).

Mirrors the R reference binding (r/okf/R/okf.R) and writes a byte-compatible
DuckDB catalog against the same schema (schema/catalog.sql), so a bundle
ingested by either language yields the same catalog. Implements OKF v0.3
(open-knowledge-format/open-knowledge-format SPEC.md), with the fallbacks the
spec allows for bundles that declare 0.2 or earlier. Permissive consumption:
a bundle is never rejected, only reported on.

Public API:
    read_bundle(root)            -> Bundle (concepts + raw links)
    validate(bundle)             -> list[Finding]
    links(bundle)                -> list[Link]
    ingest(root, db_path)        -> (duckdb.Connection, summary dict)
    search(con, term)            -> rows
"""
from __future__ import annotations
import os, re, json, hashlib, datetime, tempfile, shutil, subprocess, tarfile, zipfile, urllib.request
from dataclasses import dataclass, field
from typing import Any, Optional
import yaml
import duckdb

RESERVED = {"index.md", "log.md"}

# `.okfignore` -- a producer's declaration that some `.md` files in its tree are
# not concept documents. Mirrors r/okf/R/okf.R; the rationale and the full
# grammar live there and in docs/okf-bundle/ignore.md.
#
# An ignored file leaves the CONCEPT set and stays in the FILE set, so a
# reference to it resolves as `non_concept_target` (info, SPEC 6.2/6.3) rather
# than as a broken link, and the catalog schema is unchanged.
IGNORE_FILE = ".okfignore"

# Escaped to stay literal in every binding's regex engine. Everything else --
# `/`, `-`, `_`, alphanumerics, any non-ASCII -- passes through UNESCAPED,
# because Rust's regex crate rejects an unrecognized escape where PCRE and
# std::regex accept it.
_GLOB_META = set(".@+*?()[]{}^$|".replace("@", chr(92)))


def _glob_rx(g: str) -> str:
    """Translate one `.okfignore` pattern into a fully anchored regex.

    A deliberately small, completely specified subset of gitignore: five
    independent implementations have to agree on it exactly, and gitignore's
    per-directory cascade and its negation corners are where independent
    implementations drift. One `.okfignore`, at the bundle root, no cascade."""
    out, i, n = [], 0, len(g)
    while i < n:
        ch = g[i]
        if ch == "*" and i + 1 < n and g[i + 1] == "*":
            # `/**/` matches a single `/` as well as any run of directories, so
            # `a/**/b` matches `a/b`. Without this the pattern everyone writes
            # first silently matches nothing at the one depth they meant.
            if i > 0 and g[i - 1] == "/" and i + 2 < n and g[i + 2] == "/":
                out[-1] = "(?:/.*)?/"
                i += 3
            else:
                out.append(".*")
                i += 2
        elif ch == "*":
            out.append("[^/]*"); i += 1
        elif ch == "?":
            out.append("[^/]"); i += 1
        else:
            out.append(chr(92) + ch if ch in _GLOB_META else ch); i += 1
    return "^" + "".join(out) + "$"


def ignore_rules(root: str) -> list:
    """Parse a bundle's `.okfignore` into match rules; [] when the file is
    absent, which is what makes this a pure addition -- a bundle without one
    reads exactly as it did before."""
    f = os.path.join(root, IGNORE_FILE)
    if not os.path.exists(f):
        return []
    rules = []
    with open(f, encoding="utf-8") as fh:
        for ln in fh.read().splitlines():
            p = ln.strip()
            if not p or p.startswith("#"):
                continue
            neg = p.startswith("!")
            if neg:
                p = p[1:].strip()
            if not p:
                continue
            dir_only = p.endswith("/")
            if dir_only:
                p = p[:-1]
            if not p:
                continue
            rules.append({"rx": re.compile(_glob_rx(p)), "neg": neg,
                          "dir_only": dir_only, "anchored": "/" in p})
    return rules


def is_ignored(path: str, rules: list) -> bool:
    """True when `path` (bundle-relative, forward slashes) is ignored. The LAST
    matching rule decides, so a `!` line can re-include a file an earlier
    pattern swept up."""
    if not rules:
        return False
    # SPEC 3.1 reserves these two. A bundle that could ignore its own index
    # would lose its `okf_version` and its directory listing, so they are never
    # ignorable: an ignore file cannot un-structure the bundle.
    if path.rsplit("/", 1)[-1] in RESERVED:
        return False
    dirs = path.split("/")[:-1]
    pref = ["/".join(dirs[:k + 1]) for k in range(len(dirs))]
    out = False
    for r in rules:
        if r["dir_only"]:
            subj = pref if r["anchored"] else dirs
        else:
            subj = [path] if r["anchored"] else [path.rsplit("/", 1)[-1]]
        if any(r["rx"].match(s) for s in subj):
            out = not r["neg"]
    return out


def ignored(root: str) -> list:
    """Which `.md` files in a bundle its `.okfignore` excludes.

    Reports what the ignore file is doing, so an over-broad pattern cannot
    quietly shrink a bundle: an ignored file produces no findings at all, which
    is indistinguishable from a clean one unless something counts it."""
    root = os.path.realpath(root).replace(chr(92), "/")
    rules = ignore_rules(root)
    if not rules:
        return []
    out = []
    for dp, dns, fns in os.walk(root):
        dns[:] = [d for d in dns if not d.startswith(".")]
        for fn in fns:
            if fn.startswith(".") or not fn.endswith(".md"):
                continue
            rel = os.path.relpath(os.path.join(dp, fn), root).replace(chr(92), "/")
            if is_ignored(rel, rules):
                out.append(rel)
    return sorted(out)


class _OKFLoader(yaml.SafeLoader):
    """SafeLoader restricted to the YAML 1.2 core schema for the two implicit
    resolutions that cost cross-binding agreement.

    1. ISO timestamps stay plain strings (matching R) instead of becoming
       datetime, which keeps `timestamp` verbatim and the frontmatter
       JSON-serializable.
    2. Only `true`/`false` resolve to booleans. PyYAML implements YAML *1.1*,
       where `yes`, `no`, `on` and `off` are also booleans; YAML 1.2 dropped
       them, and the Rust, C++ and MATLAB bindings are all 1.2 or raw-text. A
       frontmatter value like `name: off` therefore used to mean different
       things in different bindings — see the `yaml_scalars` fixture.
    3. A mapping that repeats a key is refused (SPEC 4: "Producers MUST NOT
       write duplicate keys. Consumers MAY reject"). PyYAML keeps the last
       value, R's yaml raises, rapidyaml keeps both: rejecting is the only
       reading five parsers can share, and it applies at every mapping level.
    """

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            # A merge key (`<<`) is not a key of this mapping: the parent
            # constructor flattens it, and the mapping's own keys may override
            # what it brings in. Only the keys written here can repeat.
            if key_node.tag == "tag:yaml.org,2002:merge":
                continue
            key = self.construct_object(key_node, deep=True)
            # Compare type and value: in Python 1 == 1.0 == True, and those are
            # three different YAML keys.
            ident = (type(key).__name__, key)
            try:
                dup = ident in seen
            except TypeError:
                continue
            if dup:
                raise DuplicateKey(str(key))
            seen.add(ident)
        return super().construct_mapping(node, deep=deep)


class DuplicateKey(Exception):
    """A frontmatter mapping repeats a key (SPEC 4)."""


# YAML 1.2 core schema booleans. The 1.1 set (y/Y/yes/n/N/no/on/off and case
# variants) is deliberately NOT matched.
_BOOL_12 = re.compile(r"^(?:true|True|TRUE|false|False|FALSE)$")

_OKFLoader.yaml_implicit_resolvers = {
    k: [(tag, rx) for tag, rx in v
        if tag not in ("tag:yaml.org,2002:timestamp", "tag:yaml.org,2002:bool")]
    for k, v in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
# Re-add bool for the 1.2 spellings only, under the first characters they can
# start with. Anything else that used to resolve as a 1.1 bool now stays a str.
for _c in "tTfF":
    _OKFLoader.yaml_implicit_resolvers.setdefault(_c, [])
    _OKFLoader.yaml_implicit_resolvers[_c] = (
        [("tag:yaml.org,2002:bool", _BOOL_12)]
        + _OKFLoader.yaml_implicit_resolvers[_c])
# SPEC 5: every timestamp-valued key is an ISO 8601 datetime with an explicit
# UTC offset. Upstream made this literal on 2026-08-21 and the reference bundles
# now emit "+00:00", so a trailing-Z-only pattern rejected 44 of 44 conformant
# concepts. A bare local datetime still fails: the offset is the point.
_ISO = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$")
# SPEC 5 (v0.3): the other valid form is an RFC 3339 full-date, which means the
# start of that day in UTC.
_DATE_ONLY = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_LINK = re.compile(r"\]\(\s*([^)\s]+)")
# A link reference definition, `[label]: target` (CommonMark). The label may not
# start with `^`: that is a footnote definition (SPEC 5.1), not a link.
_REFDEF = re.compile(r"^ {0,3}\[([^\]^][^\]]*)\]:[ \t]*<?([^\s<>]+)>?")
_VERSION = re.compile(r"^([0-9]+)(?:\.([0-9]+))?")
_WSRUN = re.compile(r"[ \t\n]+")
_HEX2 = re.compile(r"^[0-9A-Fa-f]{2}$")
_WIKILINK = re.compile(r"\[\[([^\]]+)\]\]")
_SCHEME = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*:")
_WS = re.compile(r"\s")

# Mirror of schema/catalog.sql (that file is canonical; keep in sync).
SCHEMA = """
CREATE TABLE IF NOT EXISTS okf_bundle (bundle_id TEXT PRIMARY KEY, root TEXT,
  okf_version TEXT, source_kind TEXT, ingested_at TEXT, n_concepts INTEGER,
  n_conformant INTEGER, conformant BOOLEAN,
  title TEXT, description TEXT, license TEXT);
CREATE TABLE IF NOT EXISTS okf_concept (bundle_id TEXT, path TEXT, reserved BOOLEAN,
  type TEXT, title TEXT, description TEXT, resource TEXT, tags TEXT, timestamp TEXT,
  body TEXT, frontmatter TEXT, parse_error TEXT, content_hash TEXT,
  status TEXT, status_raw TEXT, stale_after TEXT, trust_tier TEXT,
  verified_at TEXT, verified_by TEXT, generated_by TEXT,
  PRIMARY KEY (bundle_id, path));
CREATE TABLE IF NOT EXISTS okf_source (bundle_id TEXT, path TEXT, idx INTEGER,
  id TEXT, resource TEXT, title TEXT, author TEXT, usage_count TEXT,
  last_modified TEXT, is_scope BOOLEAN, cited BOOLEAN);
CREATE TABLE IF NOT EXISTS okf_computation (bundle_id TEXT, path TEXT, runtime TEXT,
  form TEXT, computation_path TEXT, computation TEXT, n_parameters INTEGER,
  parameters TEXT, executor TEXT, receipt TEXT, attester TEXT);
CREATE TABLE IF NOT EXISTS okf_link (bundle_id TEXT, src_path TEXT, dst_raw TEXT,
  dst_path TEXT, resolved BOOLEAN, kind TEXT, target TEXT);
CREATE TABLE IF NOT EXISTS okf_validation (bundle_id TEXT, path TEXT, severity TEXT,
  rule TEXT, message TEXT);
CREATE TABLE IF NOT EXISTS okf_chunk (bundle_id TEXT, path TEXT, chunk_id INTEGER,
  text TEXT, embedding FLOAT[], content_hash TEXT);
"""


@dataclass
class Concept:
    path: str
    reserved: bool
    type: Optional[str]
    title: Optional[str]
    description: Optional[str]
    resource: Optional[str]
    tags: Any
    timestamp: Optional[str]
    body: str
    frontmatter: Optional[dict]
    parse_error: Optional[str]
    links_raw: list
    wikilinks_raw: list
    content_hash: str


@dataclass
class Bundle:
    bundle_id: str
    root: str
    okf_version: Optional[str]
    source_kind: str
    concepts: list = field(default_factory=list)
    known: set = field(default_factory=set)
    # Every file in the tree, not only concepts: SPEC 6.2 path-valued fields and
    # SPEC 6.3 `references/` routinely point at non-markdown artifacts (an
    # attester .py, a computation .sql). Those are real targets, not broken links.
    files: set = field(default_factory=set)
    # Bundle-relative paths excluded by `.okfignore` (see IGNORE_FILE).
    ignored: list = field(default_factory=list)
    # `.md` files that are not concepts under SPEC 3.2: no frontmatter, or no
    # non-empty `type`. Skipped, reported as `not_a_concept`, never an error.
    not_concepts: list = field(default_factory=list)
    # Every directory that holds a file. A link to one is valid (SPEC 6.1).
    dirs: set = field(default_factory=set)
    # SPEC 8.1 bundle metadata, from the bundle-root index.md frontmatter.
    title: Optional[str] = None
    description: Optional[str] = None
    license: Optional[str] = None

    @property
    def root_fallback(self) -> bool:
        return root_fallback(self.okf_version)


def root_fallback(okf_version) -> bool:
    """SPEC 6.2 / 12.1: a bundle that declares `okf_version` 0.2 or earlier, or
    no version, may have a bare path field resolved from the bundle root. A
    bundle that declares 0.3 or later may not: there a bare path is relative to
    its own file, and one that does not resolve that way is missing.

    Reads the leading `<major>` or `<major>.<minor>` digits, so `0.3.1` and
    `1.0-rc1` are 0.3 and 1.0. A missing minor counts as 0. A value that does
    not start with a digit counts as undeclared."""
    if okf_version is None:
        return True
    m = _VERSION.match(str(okf_version).strip(" \t\r\n"))
    if not m:
        return True
    return (int(m.group(1)), int(m.group(2) or 0)) <= (0, 2)


def _s(x):
    if x is None:
        return None
    if isinstance(x, (list, dict)):
        return None
    return str(x)


def _ts(meta: dict):
    """Concept freshness: `timestamp`, falling back to OKF v0.2
    `generated: {by, at}` (spec section 13 fallback)."""
    if meta.get("timestamp") is not None:
        return meta["timestamp"]
    g = meta.get("generated")
    return g.get("at") if isinstance(g, dict) else None


def parse_file(path: str) -> dict:
    # errors="replace": one file that is not valid UTF-8 must not stop the read
    # of a whole bundle. Its bad bytes become U+FFFD and it is read like any other.
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        # splitlines() (not split("\n")) matches R's readLines(): it strips the
        # EOL — including a trailing newline and CR in CRLF — so the body and
        # its content_hash are identical across the two bindings.
        raw = fh.read().splitlines()
    # A UTF-8 byte order mark is not content. Left in, it hides the opening
    # `---`, so a file with real frontmatter reads as having none.
    if raw and raw[0].startswith("\ufeff"):
        raw[0] = raw[0][1:]
    txt = "\n".join(raw)
    i = 0
    while i < len(raw) and raw[i].strip() == "":
        i += 1
    if i >= len(raw) or not re.match(r"^---\s*$", raw[i]):
        return {"meta": None, "body": txt, "err": "no_frontmatter"}
    fences = [j for j, ln in enumerate(raw) if re.match(r"^---\s*$", ln)]
    opn = next(f for f in fences if f >= i)
    after = [f for f in fences if f > opn]
    if not after:
        return {"meta": None, "body": txt, "err": "unclosed_frontmatter"}
    close = after[0]
    fm = "\n".join(raw[opn + 1:close])
    body = "\n".join(raw[close + 1:]) if close < len(raw) - 1 else ""
    try:
        meta = yaml.load(fm, Loader=_OKFLoader)
    except DuplicateKey:
        return {"meta": None, "body": body, "err": "duplicate_key"}
    except Exception:
        return {"meta": None, "body": body, "err": "yaml_parse_error"}
    if meta is None:
        # An empty block (an opening `---` directly followed by the closing
        # one) is an empty mapping: no type, so not a concept, and no error.
        meta = {}
    if not isinstance(meta, dict):
        return {"meta": None, "body": body, "err": "yaml_parse_error"}
    return {"meta": meta, "body": body, "err": None}


_FENCE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")


def _mask_fences(body: str) -> str:
    """Blank out fenced code blocks before extracting references.

    Markdown does not linkify fenced content, so neither do we -- but this only
    became consequential with SPEC 10, which makes code in the body the NORMAL
    case for an Attested Computation. Measured on a real `runtime: r` bundle:
    R's ``flat[[paste0("knock_on_", src)]]`` indexing syntax is literally
    ``[[...]]``, so three phantom wikilinks came out of one computation.
    Phantom BROKEN references are only noise; the real hazard is a reference in
    code that happens to match a concept, which becomes a silently false edge.

    Fenced blocks only. Indented (4-space) blocks are NOT masked -- that
    indentation is also ordinary nested-list continuation. Inline code spans
    are NOT masked either: authors put backticks around a reference for
    emphasis and mean it, and masking spans would have dropped 8 resolving
    edges in a 219-concept wiki.

    Simplified CommonMark, chosen so five bindings implement it identically: a
    line of >=3 backticks or tildes (indented up to 3 spaces) opens; a line of
    >=N of the SAME character with nothing else on it closes. An unclosed fence
    masks to the end of the body.
    """
    if not body:
        return body
    lines = body.split("\n")
    open_ch, open_len = "", 0
    for i, ln in enumerate(lines):
        m = _FENCE.match(ln)
        if m:
            ch, run = m.group(1)[0], len(m.group(1))
            if not open_ch:
                open_ch, open_len = ch, run
                lines[i] = ""
                continue
            if ch == open_ch and run >= open_len and not m.group(2).strip():
                open_ch, open_len = "", 0
                lines[i] = ""
                continue
        if open_ch:
            lines[i] = ""
    return "\n".join(lines)


def _ascii_lower(s: str) -> str:
    """Lowercase A-Z only. Unicode case folding differs between the five
    bindings' standard libraries; ASCII folding is the part they share."""
    return "".join(chr(ord(ch) + 32) if "A" <= ch <= "Z" else ch for ch in s)


def _label(s: str) -> str:
    return _ascii_lower(_WSRUN.sub(" ", s).strip(" "))


def extract_links(body: str) -> list:
    """Link targets in a body, fenced code masked: inline `[text](target)` links
    in document order, then reference-style links (SPEC 6.1: "reference-style
    links" are links) in definition order.

    A reference-style link is counted once per DEFINITION that the body uses,
    not once per use: `[text][label]`, `[label][]` and `[label]` all point at
    the one `[label]: target` line. A definition is used when `[label]` occurs
    anywhere outside the definition lines, labels compared case-insensitively
    (ASCII) with whitespace collapsed. The first definition of a label wins."""
    masked = _mask_fences(body)
    out = _LINK.findall(masked)
    defs, seen, rest = [], set(), []
    for ln in masked.split("\n"):
        m = _REFDEF.match(ln)
        if m:
            lab = _label(m.group(1))
            if lab and lab not in seen:
                seen.add(lab)
                defs.append((lab, m.group(2)))
        else:
            rest.append(ln)
    if defs:
        hay = _ascii_lower(_WSRUN.sub(" ", "\n".join(rest)))
        out += [tgt for lab, tgt in defs if "[" + lab + "]" in hay]
    return out


def extract_wikilinks(body: str) -> list:
    """Extract [[wikilink]] / [[target|display]] references (display + #anchor
    stripped). Resolved by name (id/alias/title/stem), not path — see links()."""
    return [m.split("|", 1)[0].strip()
            for m in _WIKILINK.findall(_mask_fences(body))]


def _wiki_index(concepts: list) -> dict:
    """lowercased id/alias/title/stem -> path. Keys mapping to >1 concept are
    ambiguous and dropped (a wikilink to an ambiguous name resolves to nothing,
    deterministically). id/alias/title precedence is applied at resolution."""
    maps = {"id": {}, "alias": {}, "title": {}, "stem": {}}
    amb = {"id": set(), "alias": set(), "title": set(), "stem": set()}

    def add(kind, key, path):
        key = str(key).strip().lower()
        if not key:
            return
        if maps[kind].get(key, path) != path:
            amb[kind].add(key)
        maps[kind][key] = path
    for c in concepts:
        fm = c.frontmatter or {}
        if fm.get("id") is not None:
            add("id", fm["id"], c.path)
        if c.title:
            add("title", c.title, c.path)
        for a in (fm.get("aliases") or []):
            add("alias", a, c.path)
        add("stem", os.path.splitext(os.path.basename(c.path))[0], c.path)
    for kind in maps:
        for k in amb[kind]:
            maps[kind].pop(k, None)
    return maps


def resolve_wiki(ref: str, idx: dict, known: set) -> Optional[str]:
    ref = ref.split("#", 1)[0].strip()
    if not ref:
        return None
    if ref in known:
        return ref
    cand = ref if ref.endswith(".md") else ref + ".md"
    if cand in known:
        return cand
    lref = ref.lower()
    for kind in ("id", "alias", "title", "stem"):
        v = idx[kind].get(lref)
        if v is not None:
            return v
    return None


def _norm(p: str) -> Optional[str]:
    """Normalise a bundle-relative path. Returns None when `..` climbs out of
    the bundle root: SPEC 6 calls such a target external, and a consumer must
    not read it from the local file system."""
    out = []
    for seg in p.replace("\\", "/").split("/"):
        if seg in ("", "."):
            continue
        if seg == "..":
            if not out:
                return None
            out.pop()
            continue
        out.append(seg)
    return "/".join(out)


def _is_external(raw: str) -> bool:
    t = raw.split("#", 1)[0]
    return bool(_SCHEME.match(t)) or t.startswith("//")


def _unquote(t: str) -> str:
    """Percent-decode a URI reference (SPEC 6: targets are RFC 3986 references,
    so `my%20concept.md` names the file `my concept.md`). The decoded bytes are
    read as UTF-8; a `%` not followed by two hex digits is left as written."""
    if "%" not in t:
        return t
    raw = t.encode("utf-8")
    bs = bytearray()
    i = 0
    while i < len(raw):
        if raw[i] == 0x25 and _HEX2.match(raw[i + 1:i + 3].decode("latin-1")):
            bs.append(int(raw[i + 1:i + 3].decode("ascii"), 16))
            i += 3
        else:
            bs.append(raw[i])
            i += 1
    return bs.decode("utf-8", errors="replace")


def _target_path(raw: str, src_rel: str) -> tuple:
    """Where a link target or path field value points, by the one rule of SPEC 6:
    a leading `/` resolves from the bundle root, anything else from the
    directory of the file that contains it.

    Returns (path, state). state is "self" for a bare `#fragment`, "external"
    when the value leaves the bundle root, otherwise "path" with the normalised
    bundle-relative path ("" is the bundle root itself)."""
    t = _unquote(raw.split("#", 1)[0])
    if t == "":
        return None, "self"
    if t.startswith("/"):
        cand = t[1:]
    else:
        d = os.path.dirname(src_rel)
        cand = t if d == "" else f"{d}/{t}"
    p = _norm(cand)
    if p is None:
        return None, "external"
    return p, "path"


def _classify(path: str, known, files, dirs) -> str:
    if path in known:
        return "concept"
    if path in files:
        return "file"
    if path == "" or path in dirs:
        return "dir"
    return "missing"


def resolve_link(raw: str, src_rel: str, known: set) -> Optional[str]:
    p, state = _target_path(raw, src_rel)
    return p if state == "path" and p in known else None


def fm_paths(fm: Optional[dict]) -> list:
    """Path fields (SPEC 6.2): `resource`, `computation`, `executor.resource`,
    `attester.resource`, `sources[].resource` and `superseded_by` (v0.3, SPEC
    5.4). Fixed order, so the edge list stays deterministic."""
    if not fm:
        return []
    out = []

    def push(kind, v):
        if v is None:
            return
        if isinstance(v, (list, tuple)):
            v = v[0] if v else None
        if v is None:
            return
        v = str(v)
        if v:
            out.append({"kind": kind, "raw": v})

    push("resource", fm.get("resource"))
    push("computation", fm.get("computation"))
    ex = fm.get("executor")
    if isinstance(ex, dict):
        push("executor", ex.get("resource"))
    at = fm.get("attester")
    if isinstance(at, dict):
        push("attester", at.get("resource"))
    ss = fm.get("sources")
    if isinstance(ss, dict):
        ss = [ss]
    if isinstance(ss, list):
        for src in ss:
            if isinstance(src, dict):
                push("source", src.get("resource"))
    push("superseded_by", fm.get("superseded_by"))
    return out


def _is_scope(raw: str) -> bool:
    """A `sources[].resource` MAY be a scope descriptor rather than a path
    (SPEC 5.1), e.g. "all queries in BigQuery project X". A path never contains
    whitespace, which is the only signal the spec gives."""
    return bool(_WS.search(raw))


def resolve_path(raw: str, src_rel: str, targets, fallback: bool = True,
                 dirs=None) -> tuple:
    """Resolve a path field. SPEC 6 first: a leading "/" is from the bundle
    root, anything else from the directory of the concept's own file. If that
    names nothing and `fallback` is set, try the bundle root.

    The fallback is the v0.2 reading. Upstream's v0.2 reference bundles wrote
    root-relative paths WITHOUT the leading slash (12 of 12 in acme_retail), so
    v0.3 keeps it for a bundle that declares `okf_version` 0.2 or earlier, or
    no version, and for no other (SPEC 6.2, 12.1). Pass
    `fallback=bundle.root_fallback`.

    Returns (path_or_None, how): how is "spec", "root", "external" (the value
    leaves the bundle root) or None (it names nothing)."""
    dirs = dirs or ()

    def found(p):
        return p is not None and (p in targets or p == "" or p in dirs)

    spec, state = _target_path(raw, src_rel)
    if state == "self":
        return None, None
    if state == "external":
        return None, "external"
    if found(spec):
        return spec, "spec"
    t = _unquote(raw.split("#", 1)[0])
    if fallback and not t.startswith("/"):
        root = _norm(t)
        if found(root):
            return root, "root"
    return None, None


def read_bundle(root: str, bundle_id: Optional[str] = None, source_kind: str = "dir",
                untyped: str = "skip") -> Bundle:
    """Read a bundle directory.

    `untyped` says what to do with a `.md` file that has no frontmatter or no
    non-empty `type`. "skip" (the default) is OKF: the file is not a concept
    (SPEC 3.2). "keep" reads it as a concept anyway, with no type -- an
    okf-ingest extension for a notes vault or any directory of markdown that was
    never written as OKF, where "skip" would leave nothing to read. Each kept
    file is reported as `untyped_concept`."""
    if untyped not in ("skip", "keep"):
        raise ValueError('untyped must be "skip" or "keep"')
    # A path that is not a directory is not an empty bundle. Without this,
    # os.walk() yields nothing, every count is zero, and a validator pointed at
    # a mistyped path reports "conformant" and exits 0.
    if not os.path.isdir(root):
        raise NotADirectoryError(f"not a bundle directory: {root}")
    root = os.path.realpath(root).replace("\\", "/")
    files = []
    all_files = set()
    for dp, dns, fns in os.walk(root):
        # skip hidden directories (.git/.github/.githooks/…) — tooling, not
        # concepts — to match R's list.files() default (parity).
        dns[:] = [d for d in dns if not d.startswith(".")]
        for fn in fns:
            if fn.startswith("."):
                continue
            all_files.add(os.path.relpath(os.path.join(dp, fn), root).replace('\\', '/'))
            if fn.endswith(".md"):
                files.append(os.path.join(dp, fn))
    files.sort()
    # `.okfignore` drops files from the CONCEPT set only; they stay in
    # `all_files`, so a reference to one still resolves -- as a non-concept file.
    rules = ignore_rules(root)
    ign, keep = [], []
    if rules:
        for f in files:
            rel = os.path.relpath(f, root).replace("\\", "/")
            (ign.append(rel) if is_ignored(rel, rules) else keep.append(f))
        files = keep
    concepts, not_concepts = [], []
    for f in files:
        rel = os.path.relpath(f, root).replace("\\", "/")
        p = parse_file(f)
        meta = p["meta"] or {}
        reserved = os.path.basename(f) in RESERVED
        typ = _s(meta.get("type"))
        if typ is not None and typ.strip() == "":
            typ = None
        # SPEC 3.2: a `.md` file with no frontmatter, or with no non-empty
        # `type`, is not a concept. It is skipped -- it stays in the file set,
        # so a link to it still resolves -- and it does not affect conformance.
        # A block that is present but does not parse is a different thing: that
        # is a conformance error (SPEC 11.1) and stays in, carrying its error.
        if not reserved and typ is None and p["err"] in (None, "no_frontmatter"):
            if untyped == "skip":
                not_concepts.append(rel)
                continue
            p["err"] = None
        concepts.append(Concept(
            path=rel, reserved=reserved,
            type=typ, title=_s(meta.get("title")),
            description=_s(meta.get("description")), resource=_s(meta.get("resource")),
            tags=meta.get("tags"), timestamp=_s(_ts(meta)),
            body=p["body"], frontmatter=p["meta"], parse_error=p["err"],
            links_raw=extract_links(p["body"]),
            wikilinks_raw=extract_wikilinks(p["body"]),
            content_hash=hashlib.sha1(p["body"].encode("utf-8")).hexdigest()))
    known = {c.path for c in concepts}
    dirs = set()
    for fp in all_files:
        parts = fp.split("/")[:-1]
        for k in range(len(parts)):
            dirs.add("/".join(parts[:k + 1]))
    idx = [c for c in concepts if c.path == "index.md"]
    imeta = (idx[0].frontmatter or {}) if idx else {}
    okf_version = _s(imeta.get("okf_version"))
    if bundle_id is None:
        bundle_id = hashlib.sha1(root.encode("utf-8")).hexdigest()
    return Bundle(bundle_id, root, okf_version, source_kind, concepts, known,
                  all_files, sorted(ign), sorted(not_concepts), dirs,
                  _s(imeta.get("title")), _s(imeta.get("description")),
                  _s(imeta.get("license")))


def links(b: Bundle) -> list:
    """Three edge sources, in this order: markdown links (inline and
    reference-style), [[wikilink]] references, and the path fields of SPEC 6.2.
    Wikilinks are an okf-ingest extension -- SPEC 6.1 says they "are not links in
    OKF" -- and carry `kind = "wikilink"` so a consumer can leave them out. The last group carries the
    derivation and execution edges, which appear nowhere in the body: on upstream
    acme_retail they are 12 edges against 30 body edges, and without them "what
    depends on this policy" is answerable only from the directory index.

    `target` says what the reference points at: "concept" (the only case that
    forms a graph edge), "file" (a real non-concept file in the bundle, such as
    an attester .py -- present, so not broken), "dir" (a directory of the
    bundle, which an index entry links to on purpose), "scope" (a SPEC 5.1 scope
    descriptor, not a path at all), or "missing"."""
    out = []
    idx = _wiki_index(b.concepts)
    targets = b.files or b.known
    for c in b.concepts:
        for raw in c.links_raw:
            if _is_external(raw):
                continue
            p, state = _target_path(raw, c.path)
            if state != "path":
                # A bare `#fragment` points at its own page, and a target that
                # leaves the bundle root is external (SPEC 6): neither is an
                # edge, and neither is broken.
                continue
            tgt = _classify(p, b.known, targets, b.dirs)
            dst = p if tgt == "concept" else None
            out.append({"src_path": c.path, "dst_raw": raw, "dst_path": dst,
                        "resolved": dst is not None, "kind": "body", "target": tgt})
        for raw in c.wikilinks_raw:
            dst = resolve_wiki(raw, idx, b.known)
            out.append({"src_path": c.path, "dst_raw": raw, "dst_path": dst,
                        "resolved": dst is not None, "kind": "wikilink",
                        "target": "concept" if dst is not None else "missing"})
    # Frontmatter edges are appended last, so body-link ordering is untouched.
    fb = b.root_fallback
    for c in b.concepts:
        for fp in fm_paths(c.frontmatter):
            raw, kind = fp["raw"], fp["kind"]
            if _is_external(raw):
                continue
            if kind == "source" and _is_scope(raw):
                out.append({"src_path": c.path, "dst_raw": raw, "dst_path": None,
                            "resolved": False, "kind": kind, "target": "scope"})
                continue
            path, how = resolve_path(raw, c.path, targets, fb, b.dirs)
            if how == "external":
                continue
            if path is None:
                out.append({"src_path": c.path, "dst_raw": raw, "dst_path": None,
                            "resolved": False, "kind": kind, "target": "missing"})
                continue
            tgt = _classify(path, b.known, targets, b.dirs)
            out.append({"src_path": c.path, "dst_raw": raw,
                        "dst_path": path if tgt == "concept" else None,
                        "resolved": tgt == "concept", "kind": kind, "target": tgt})
    return out


def _ts_ok(x) -> bool:
    return isinstance(x, str) and bool(_ISO.match(x) or _DATE_ONLY.match(x))


def validate(b: Bundle) -> list:
    """Findings for a bundle. Errors are exactly the conformance failures SPEC
    11.1 names: a frontmatter block that is not a YAML mapping with unique keys,
    and a reserved file that breaks section 8 or 9. Everything else is a
    warning or an info note."""
    out = []
    def add(path, sev, rule, msg):
        out.append({"path": path, "severity": sev, "rule": rule, "message": msg})
    for p in b.not_concepts:
        add(p, "warn", "not_a_concept",
            "no frontmatter or no non-empty type, so not a concept (SPEC 3.2); "
            "skipped. List it in .okfignore to say so on purpose")
    for c in b.concepts:
        if c.reserved:
            _validate_reserved(c, add)
            continue
        if c.parse_error == "duplicate_key":
            add(c.path, "error", "duplicate_key",
                "frontmatter repeats a key; keys must be unique (SPEC 4)")
            continue
        if c.parse_error is not None:
            add(c.path, "error", "frontmatter_unparseable",
                f"frontmatter does not parse as a YAML mapping ({c.parse_error})")
            continue
        if c.type is None:
            add(c.path, "warn", "untyped_concept",
                "no non-empty type; read as a concept only because untyped = keep "
                "(not a concept under SPEC 3.2)")
        if c.title is None:
            add(c.path, "warn", "missing_title", "recommended field title absent")
        if c.description is None:
            add(c.path, "warn", "missing_description", "recommended field description absent")
        if c.timestamp is None:
            add(c.path, "warn", "missing_timestamp", "recommended field timestamp absent")
        elif not _ts_ok(c.timestamp):
            add(c.path, "warn", "timestamp_not_iso8601", f"timestamp not ISO-8601: {c.timestamp}")
    lk_all = links(b)
    for lk in lk_all:
        if lk["target"] in ("concept", "scope", "dir"):
            continue
        raw = lk["dst_raw"]
        if lk["target"] == "file":
            # The target exists, it is simply not a concept (an attester .py, a
            # computation .sql, a README). SPEC 3.2 and 6.1 expect exactly this.
            add(lk["src_path"], "info", "non_concept_target",
                f"reference resolves to a non-concept file: {raw}")
        elif lk["kind"] in ("body", "wikilink"):
            add(lk["src_path"], "warn", "broken_link", f"unresolved link: {raw}")
        else:
            add(lk["src_path"], "warn", "broken_reference",
                f"unresolved {lk['kind']} path: {raw}")
    # A path field that resolves only against the bundle root. Only a bundle that
    # declares 0.2 or earlier (or nothing) gets here: SPEC 6.2 keeps that reading
    # as a fallback for it, and a 0.3 bundle's bare path is simply missing.
    _targets = b.files or b.known
    if b.root_fallback:
        for c in b.concepts:
            for fp in fm_paths(c.frontmatter):
                raw, kind = fp["raw"], fp["kind"]
                if _is_external(raw) or (kind == "source" and _is_scope(raw)):
                    continue
                if raw.startswith("/"):
                    continue
                if resolve_path(raw, c.path, _targets, True, b.dirs)[1] == "root":
                    add(c.path, "info", "path_root_relative",
                        f"{kind} path resolves only from the bundle root, through the "
                        f"v0.2 fallback; write it as /{raw} (SPEC 6.2)")
    # orphan concepts (Karpathy-style lint): non-reserved, parseable, no inbound link
    inbound = {lk["dst_path"] for lk in lk_all if lk["resolved"]}
    for c in b.concepts:
        if c.reserved or c.parse_error is not None:
            continue
        if c.path not in inbound:
            add(c.path, "warn", "orphan", "no inbound links (orphan concept)")
    return out


def _validate_reserved(c, add) -> None:
    """SPEC 11.1 rule 2: a reserved file agrees with section 8 or 9."""
    name = c.path.rsplit("/", 1)[-1]
    has_fm = c.parse_error != "no_frontmatter"
    if name == "index.md":
        if "/" in c.path:
            if has_fm:
                add(c.path, "error", "index_frontmatter",
                    "an index.md below the bundle root has no frontmatter (SPEC 8)")
        elif c.parse_error == "duplicate_key":
            add(c.path, "error", "duplicate_key",
                "frontmatter repeats a key; keys must be unique (SPEC 4)")
        elif c.parse_error not in (None, "no_frontmatter"):
            add(c.path, "error", "frontmatter_unparseable",
                f"frontmatter does not parse as a YAML mapping ({c.parse_error})")
        return
    if has_fm:
        add(c.path, "error", "log_frontmatter", "log.md has no frontmatter (SPEC 9)")
    bad = []
    for ln in _mask_fences(c.body).split("\n"):
        if ln.startswith("## ") and not _DATE_ONLY.match(ln[3:].strip()):
            bad.append(ln[3:].strip())
    if bad:
        add(c.path, "error", "log_heading_not_date",
            f"{len(bad)} log.md date heading(s) are not YYYY-MM-DD (SPEC 9); "
            f"first: {bad[0][:60]}")


def _source_kind(source: str) -> str:
    s = re.sub(r"[?#].*$", "", source)
    if re.search(r"\.zip$", s, re.I):
        return "zip"
    if re.search(r"\.(tar\.gz|tgz|tar|tar\.bz2)$", s, re.I):
        return "tar"
    if s.endswith(".git") or source.startswith("git@") or \
       re.match(r"^https?://(www\.)?(github|gitlab|bitbucket)\.", s):
        return "git"
    raise ValueError(f"cannot determine source kind (expected a dir, git URL, or tar/zip): {source}")


def _assert_safe_members(base: str, names) -> None:
    """Reject archive members that would extract outside `base` (path traversal
    / zip-slip), before extracting anything."""
    base_r = os.path.realpath(base)
    for n in names:
        target = os.path.realpath(os.path.join(base, n))
        if target != base_r and not target.startswith(base_r + os.sep):
            raise RuntimeError(f"archive member escapes target dir (path traversal): {n!r}")


def _bundle_root(base: str, subdir: Optional[str]) -> str:
    if subdir:
        return os.path.join(base, subdir)
    cur = base
    for _ in range(6):
        entries = [e for e in os.listdir(cur) if not e.startswith(".")]
        has_md = any(e.lower().endswith(".md") for e in entries)
        dirs = [e for e in entries if os.path.isdir(os.path.join(cur, e))]
        if not has_md and len(dirs) == 1:
            cur = os.path.join(cur, dirs[0])
        else:
            break
    return cur


def fetch(source: str, subdir: Optional[str] = None, branch: Optional[str] = None):
    """Materialize a bundle from a dir, git URL, or tar/zip (local or remote).
    Returns (dir, source_kind, cleanup); the caller must call cleanup()."""
    if os.path.isdir(source):
        return os.path.realpath(source), "dir", (lambda: None)
    kind = _source_kind(source)
    tmp = tempfile.mkdtemp(prefix="okf_")

    def cleanup():
        shutil.rmtree(tmp, ignore_errors=True)
    try:
        if kind == "git":
            args = ["git", "clone", "--depth", "1"]
            if branch:
                args += ["--branch", branch]
            args += [source, os.path.join(tmp, "repo")]
            if subprocess.run(args, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode != 0:
                raise RuntimeError(f"git clone failed (is git installed?): {source}")
            base = os.path.join(tmp, "repo")
        else:
            local = source
            if re.match(r"^https?://", source):
                local = os.path.join(tmp, os.path.basename(re.sub(r"[?#].*$", "", source)))
                urllib.request.urlretrieve(source, local)
            ex = os.path.join(tmp, "x"); os.makedirs(ex)
            if kind == "zip":
                with zipfile.ZipFile(local) as z:
                    _assert_safe_members(ex, z.namelist())
                    z.extractall(ex)
            else:
                with tarfile.open(local) as t:
                    try:
                        t.extractall(ex, filter="data")   # py>=3.12 sanitizes
                    except TypeError:                      # older Python: guard manually
                        _assert_safe_members(ex, [m.name for m in t.getmembers()])
                        t.extractall(ex)
            base = ex
    except Exception:
        cleanup()
        raise
    return _bundle_root(base, subdir), kind, cleanup


def ingest(root, db_path: str = ":memory:", ingested_at: Optional[str] = None,
           bundle_id: Optional[str] = None, source_kind: str = "dir",
           subdir: Optional[str] = None, branch: Optional[str] = None,
           incremental: bool = False, untyped: str = "skip"):
    cleanup = None
    try:
        if isinstance(root, Bundle):
            b = root
        elif isinstance(root, str) and not os.path.isdir(root):
            d, kind, cleanup = fetch(root, subdir=subdir, branch=branch)
            b = read_bundle(d, bundle_id, kind, untyped)
        else:
            b = read_bundle(root, bundle_id, source_kind, untyped)
        return _ingest_bundle(b, db_path, ingested_at, incremental)
    finally:
        if cleanup:
            cleanup()


def _concept_row(b, c, tr=None):
    t = (tr or {}).get(c.path, {})
    return [b.bundle_id, c.path, c.reserved, c.type, c.title, c.description,
            c.resource, None if c.tags is None else json.dumps(c.tags),
            c.timestamp, c.body, json.dumps(c.frontmatter or {}),
            c.parse_error, c.content_hash,
            t.get("status"), t.get("status_raw"), t.get("stale_after"),
            t.get("trust_tier"), t.get("verified_at"), t.get("verified_by"),
            t.get("generated_by")]


def _ingest_bundle(b, db_path, ingested_at, incremental=False):
    val = validate(b)
    lk = links(b)
    if ingested_at is None:
        ingested_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    err_paths = {f["path"] for f in val if f["severity"] == "error"}
    non_reserved = [c for c in b.concepts if not c.reserved]
    n_conf = sum(1 for c in non_reserved if c.path not in err_paths)
    bid = b.bundle_id

    con = duckdb.connect(db_path)
    for stmt in (s.strip() for s in SCHEMA.split(";") if s.strip()):
        con.execute(stmt)
    # A catalog written before 0.14.0 has no bundle-metadata columns.
    for col in ("title", "description", "license"):
        con.execute(f"ALTER TABLE okf_bundle ADD COLUMN IF NOT EXISTS {col} TEXT")

    # SPEC 5 trust / lifecycle, derived once and carried as columns so a catalog
    # query (and doctor) can reason about it without re-parsing frontmatter.
    from .trust import trust as _trust, sources as _sources, computations as _computations
    tr = {t["path"]: t for t in _trust(b, now=ingested_at)}

    prior = dict(con.execute(
        "SELECT path, content_hash FROM okf_concept WHERE bundle_id = ?", [bid]).fetchall())
    incr = bool(incremental) and len(prior) > 0
    inc_stats = {}

    if incr:
        cur = {c.path: c.content_hash for c in b.concepts}
        changed = [p for p in cur if p in prior and cur[p] != prior[p]]
        added = [p for p in cur if p not in prior]
        removed = [p for p in prior if p not in cur]
        drop = changed + removed
        if drop:
            con.execute("DELETE FROM okf_concept WHERE bundle_id = ? AND path IN ({})".format(
                ",".join("?" * len(drop))), [bid] + drop)
        for c in b.concepts:
            if c.path in changed or c.path in added:
                con.execute("INSERT INTO okf_concept VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", _concept_row(b, c, tr))
        kept = len(set(cur) & set(prior))
        inc_stats = {"changed": len(changed), "added": len(added),
                     "removed": len(removed), "cached": kept - len(changed)}
    else:
        for t in ("okf_bundle", "okf_concept", "okf_link", "okf_validation",
                  "okf_source", "okf_computation"):
            con.execute(f"DELETE FROM {t} WHERE bundle_id = ?", [bid])
        for c in b.concepts:
            con.execute("INSERT INTO okf_concept VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", _concept_row(b, c, tr))

    # Bundle row + graph-global tables: always rewritten to current state.
    con.execute("DELETE FROM okf_bundle WHERE bundle_id = ?", [bid])
    con.execute("INSERT INTO okf_bundle (bundle_id, root, okf_version, source_kind, "
                "ingested_at, n_concepts, n_conformant, conformant, title, description, "
                "license) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                [bid, b.root, b.okf_version, b.source_kind, ingested_at,
                 len(non_reserved), n_conf, len(err_paths) == 0,
                 b.title, b.description, b.license])
    con.execute("DELETE FROM okf_link WHERE bundle_id = ?", [bid])
    con.execute("DELETE FROM okf_validation WHERE bundle_id = ?", [bid])
    for lk_ in lk:
        con.execute("INSERT INTO okf_link VALUES (?,?,?,?,?,?,?)",
                    [bid, lk_["src_path"], lk_["dst_raw"], lk_["dst_path"],
                     lk_["resolved"], lk_["kind"], lk_["target"]])
    for f in val:
        con.execute("INSERT INTO okf_validation VALUES (?,?,?,?,?)",
                    [bid, f["path"], f["severity"], f["rule"], f["message"]])
    con.execute("DELETE FROM okf_source WHERE bundle_id = ?", [bid])
    con.execute("DELETE FROM okf_computation WHERE bundle_id = ?", [bid])
    for sr in _sources(b):
        con.execute("INSERT INTO okf_source VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                    [bid, sr["path"], sr["idx"], sr["id"], sr["resource"], sr["title"],
                     sr["author"], sr["usage_count"], sr["last_modified"],
                     sr["is_scope"], sr["cited"]])
    for cm in _computations(b, now=ingested_at):
        con.execute("INSERT INTO okf_computation VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                    [bid, cm["path"], cm["runtime"], cm["form"], cm["computation_path"],
                     cm["computation"], cm["n_parameters"], cm["parameters"],
                     cm["executor"], cm["receipt"], cm["attester"]])

    summary = {
        "n_files": len(b.concepts), "n_concepts": len(non_reserved), "n_conformant": n_conf,
        "conformant": len(err_paths) == 0,
        "errors": sum(1 for f in val if f["severity"] == "error"),
        "warnings": sum(1 for f in val if f["severity"] == "warn"),
        "links_total": len(lk),
        "links_broken": sum(1 for x in lk if x["target"] == "missing"),
        "not_concepts": len(b.not_concepts),
        **inc_stats,
    }
    return con, summary


# Written with coalesce() on purpose. With a bare `status = 'deprecated'` the
# predicate is NULL, not FALSE, for a concept that has no status, and
# `NOT NULL` is NULL: the filter then drops every concept with no status at
# all, which is most of them (0.14.0 did exactly that).
_NOT_CURRENT_SQL = ("(coalesce(status, '') = 'deprecated' OR "
                    "(status IS NULL AND coalesce(status_raw, '') <> ''))")


def search(con, term: str, current_only: bool = False):
    """Concepts whose body contains `term`. With `current_only`, the SPEC 5.4
    filter to current knowledge: deprecated concepts, and concepts whose
    `status` is outside the vocabulary, are left out."""
    sql = "SELECT path, type, title FROM okf_concept WHERE body ILIKE ?"
    if current_only:
        sql += " AND NOT " + _NOT_CURRENT_SQL
    return con.execute(sql + " ORDER BY path", [f"%{term}%"]).fetchall()


def _lifecycle_note(v, now_i=None) -> str:
    """A one-line lifecycle banner for a concept in a context blob, or "".

    Deliberately a blockquote: it reads as an editorial note to the model rather
    than as part of the concept, and it survives a markdown round-trip."""
    from .trust import instant as _instant
    bits = []
    if v.get("status") == "deprecated":
        sup = v.get("superseded_by")
        bits.append("DEPRECATED -- kept for links and history, not current (SPEC 5.4)"
                    + (f"; superseded by {sup}" if sup else ""))
    elif v.get("status") is None and v.get("status_raw"):
        bits.append(f"status {v['status_raw']} is outside draft/stable/deprecated, "
                    "so not current (SPEC 5.4)")
    if v.get("status") == "draft":
        bits.append("DRAFT -- not yet reviewed, possibly incomplete (SPEC 5.4)")
    sa = v.get("stale_after")
    if sa and now_i:
        sa_i = _instant(sa)
        if sa_i and now_i >= sa_i:
            bits.append(f"STALE since {sa} (SPEC 5.5)")
    if v.get("trust_tier") == "unverified":
        bits.append("unverified (SPEC 5.3)")
    return ("> okf: " + " | ".join(bits)) if bits else ""


def _bfs_select(cps, adj, nonres, start, depth):
    sel, seen, frontier, dd = [start], {start}, [start], 0
    while dd < depth and frontier:
        nxt = []
        for p in frontier:
            for nb in adj.get(p, ()):  # noqa: B007
                if nb not in seen:
                    seen.add(nb)
                    nxt.append(nb)
        sel += nxt
        frontier = nxt
        dd += 1
    return [p for p in sel if p in nonres]


def context(con, start=None, depth: int = 1, max_tokens: int = 8000,
            include_index: bool = True, rank: str = "bfs", query=None, now=None,
            current_only: bool = False):
    """Assemble an index-first, link-following slice of a bundle as one markdown
    blob for direct LLM consumption — the OKF / "LLM wiki" consume primitive.
    Uses the concept graph (no embeddings, no vector search). With `start`, walks
    the undirected link graph to `depth`; otherwise packs all concepts. Output is
    capped to ~`max_tokens` (~4 chars/token). Returns a dict with text/included/
    omitted/est_tokens.

    `current_only` applies the SPEC 5.4 filter to current knowledge: a concept
    that is deprecated, or whose `status` is outside the vocabulary, is left
    out, and a deprecated concept that names a replacement with `superseded_by`
    is swapped for it in place. Off by default: a deprecated concept is still a
    real link target, and a bundle whose producer writes its own status
    vocabulary would otherwise lose every page. The result lists what was
    `replaced` and `excluded`, so the filter is never silent."""
    cps = {p: {"reserved": r, "title": t, "body": b, "status": st,
               "stale_after": sa, "trust_tier": tt, "status_raw": sr}
           for p, r, t, b, st, sa, tt, sr in con.execute(
               "SELECT path, reserved, title, body, status, stale_after, trust_tier, "
               "status_raw FROM okf_concept").fetchall()}
    sup = {}
    for s_, d_ in con.execute("SELECT src_path, dst_path FROM okf_link WHERE resolved "
                              "AND kind = 'superseded_by'").fetchall():
        sup.setdefault(s_, d_)
    for p_, d_ in sup.items():
        if p_ in cps:
            cps[p_]["superseded_by"] = d_
    adj = {}
    for s, d in con.execute("SELECT src_path, dst_path FROM okf_link WHERE resolved").fetchall():
        adj.setdefault(s, set()).add(d)
        adj.setdefault(d, set()).add(s)
    nonres = [p for p, v in cps.items() if not v["reserved"]]

    seeds_used = None
    if query is not None and start is not None:
        raise ValueError("give either start or query, not both")
    if query is not None:
        from .graph import ppr as _ppr, seeds as _seeds
        seeds_used = _seeds(con, query)
        if not seeds_used:
            raise ValueError(f"query matched no concepts: {query}")
        r = _ppr(con, [x["path"] for x in seeds_used],
                 weights=[x["score"] for x in seeds_used], k=None)
        sel = [x["path"] for x in r if x["path"] in nonres]
    elif start is not None:
        if start not in cps:
            raise ValueError(f"start concept not found: {start}")
        if rank == "ppr":
            from .graph import ppr as _ppr
            sel = [r["path"] for r in _ppr(con, start, k=None) if r["path"] in nonres]
        else:
            sel = _bfs_select(cps, adj, nonres, start, depth)
    else:
        sel = sorted(nonres)

    def _current(p):
        v = cps[p]
        return not (v["status"] == "deprecated" or (v["status"] is None and v["status_raw"]))

    replaced, excluded = [], []
    if current_only:
        kept, have = [], set()
        for p in sel:
            q = p
            if not _current(p):
                q = sup.get(p) if cps[p]["status"] == "deprecated" else None
                # Follow a chain of replacements, never around a cycle.
                hops = {p}
                while q is not None and q in cps and not _current(q) and q not in hops:
                    hops.add(q)
                    q = sup.get(q) if cps[q]["status"] == "deprecated" else None
                if q is None or q not in cps or not _current(q) or cps[q]["reserved"]:
                    excluded.append(p)
                    continue
                replaced.append({"from": p, "to": q})
            if q not in have:
                have.add(q)
                kept.append(q)
        sel = kept

    est = lambda s: -(-len(s) // 4)
    row = con.execute("SELECT root FROM okf_bundle LIMIT 1").fetchone()
    root = os.path.basename(row[0]) if row and row[0] else "bundle"
    out = [f"# OKF context -- {root}\n"]
    used = est(out[0]); inc = []; omit = []

    def add(label, body):
        nonlocal used
        s = f"\n## {label}\n\n{body or ''}\n"
        if used + est(s) <= max_tokens:
            out.append(s); used += est(s); return True
        return False

    if include_index and "index.md" in cps:
        add("index.md", cps["index.md"]["body"])
    # SPEC 11: a consumer SHOULD "surface, not silently drop". Lifecycle is
    # ANNOTATED, never used to demote or exclude -- a deprecated concept is
    # still a legitimate link target (upstream acme_retail links to its retired
    # metric on purpose), so demoting it would trade real retrieval recall for a
    # warning the reader can be handed for free.
    from .trust import instant as _instant
    now_i = _instant(now) if now else None
    for p in sel:
        v = cps[p]
        label = f'{v["title"]} ({p})' if v["title"] else p
        body = v["body"]
        note = _lifecycle_note(v, now_i)
        if note:
            body = note + "\n\n" + (body or "")
        (inc if add(label, body) else omit).append(p)
    res = {"text": "".join(out), "included": inc, "omitted": omit, "est_tokens": used}
    if current_only:
        res["replaced"] = replaced
        res["excluded"] = excluded
    if seeds_used is not None:
        res["seeds"] = [x["path"] for x in seeds_used]
    return res
