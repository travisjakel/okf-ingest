# OKF conformance — what okf-ingest enforces

Grounded in the OKF specification, **v0.3**
([open-knowledge-format/open-knowledge-format `SPEC.md`](https://github.com/open-knowledge-format/open-knowledge-format/blob/main/SPEC.md),
commit `527e81a`). The spec moved to that organization in October 2026; the
earlier home, `GoogleCloudPlatform/open-knowledge-format`, was marked deprecated
on 2026-11-18 and stays at v0.2.

This tool is a **consumer**. It never *rejects* a bundle: it records findings
and loads everything it can.

## Which files are concepts (§3.2)

- A `.md` file that is not reserved, with frontmatter that has a non-empty
  `type`, is a concept.
- A `.md` file with no frontmatter, or no `type`, is **not a concept**. It is
  skipped, it stays in the file set (a link to it resolves), it does not affect
  conformance, and it is reported once as the warning `not_a_concept`.
- A file that is not markdown is an asset. A link or path field may point at
  one.
- Files and directories whose names start with `.` are not part of the bundle.
- `index.md` and `log.md` are reserved at every level and are never concepts.

`type` is a free string with no enum. That includes `Attested Computation`: it
loads as an ordinary concept, and okf-ingest reads its contract and never
executes or attests anything.

## Errors — the conformance failures (§11.1)

A bundle is **conformant** when there are none of these.

| rule | meaning |
|---|---|
| `frontmatter_unparseable` | a frontmatter block that is present and is not a YAML mapping: invalid YAML, a sequence or scalar, or no closing `---` |
| `duplicate_key` | a mapping that repeats a key, at any nesting level (§4) |
| `index_frontmatter` | an `index.md` below the bundle root that has frontmatter (§8) |
| `log_frontmatter` | a `log.md` that has frontmatter (§9) |
| `log_heading_not_date` | a `log.md` in which some `## ` heading is not `YYYY-MM-DD` (§9); one finding per file, fenced code masked |

Before 0.14.0 a missing `type` was the error `missing_type`. Under v0.3 that
file is not a concept, so the rule no longer exists.

An empty frontmatter block (an opening `---` directly followed by the closing
one) is an empty mapping: no `type`, so not a concept, and no error. A UTF-8
byte order mark before the opening `---` is ignored.

## Warnings and info notes — never affect conformance

- `not_a_concept` (warn): see above. List the file in `.okfignore` to say so on
  purpose and get no finding.
- `broken_link`, `broken_reference` (warn): a link or path field whose target
  names nothing.
- `orphan`, `missing_title`, `missing_description`, `missing_timestamp`,
  `timestamp_not_iso8601` (warn): lint. The spec makes these fields optional.
- `non_concept_target` (info): a reference to a real file that is not a concept.
- `path_root_relative` (info): a path field that resolved only through the v0.2
  root fallback.

## Links and paths (§6)

One rule resolves both a body link target and a path field value:

1. A value with a URI scheme, or one that starts with `//`, is external.
2. A value that starts with `/` resolves from the bundle root.
3. Any other value resolves from the directory of the file that contains it.

The `#fragment` is cut first and the rest is percent-decoded, so
`my%20concept.md` names `my concept.md`. A bare `#fragment` points at its own
page. A value that climbs out of the bundle root is external and is never read
from the local file system. Neither produces a link row.

Body links are inline links and reference-style links. A reference-style link
is counted once per definition the body uses; the label match is
case-insensitive over ASCII with whitespace collapsed, the first definition of
a label wins, and a label starting with `^` is a footnote.

Path fields (§6.2) are `resource`, `computation`, `executor.resource`,
`attester.resource`, `sources[].resource` and `superseded_by`. One that resolves
to a concept is a graph edge (§6.4).

**v0.2 fallback (§6.2, §12.1).** If a path field without a leading `/` does not
resolve from its own file, and the bundle declares `okf_version` 0.2 or
earlier or declares no version, it is tried from the bundle root. A bundle that
declares 0.3 or later gets no fallback. The version is read from the leading
`<major>` or `<major>.<minor>` digits of `okf_version`; a value that does not
start with a digit counts as undeclared.

Each link row carries a `target`: `concept` (the only graph edge), `file`,
`dir`, `scope` (a `sources[].resource` that describes a population), or
`missing` (the only broken kind).

`[[wikilinks]]` are an okf-ingest **extension**. The spec says they "are not
links in OKF" (§6.1). Rows carry `kind = "wikilink"`.

## Trust, lifecycle and freshness (§5, §7) — R and Python

- **Timestamps** have two valid forms: an RFC 3339 date-time with an offset,
  and a date, which means the start of that day in UTC. A date-time with no
  offset has no instant; doctor reports it as `timestamp_not_instant`.
- **Verification events** need both `by` and a parseable `at`; one without is
  ignored (`verified_event_incomplete`). A bare `{ by, at }` mapping is a list
  of one.
- **Trust tier** comes only from *current* events: those at or after
  `generated.at` (with the v0.1 `timestamp` as a fallback for it). No current
  event is `unverified`; current events by non-`human:` actors only is
  `machine-confirmed`; a current `human:<id>` event is `human-reviewed`. This is
  one of the spec's two breaking changes; the tier can only go down.
- **Status** is `draft`, `stable` or `deprecated`. Absent means stable. A value
  outside the list is kept in `status_raw`, leaves `status` empty, and makes the
  concept not current. `superseded_by` names a deprecated concept's
  replacement.
- **Staleness** is `now >= stale_after`. A `stale_after` that does not parse is
  never fresh (`stale_after_malformed`).
- **Actors** are `<producer>/<version>` or `<scheme>:<id>`. Only `human:` gives
  the human-reviewed tier. Anything else is reported as `actor_not_spec_form`.

## Attested Computations (§10) — R and Python

The computation is the file named by `computation`, or else the first fenced
block in the section headed `Computation`, at any ATX heading level; the
section ends at the next heading of the same or a higher level. `attestable` is
false when the concept has no `runtime`, no attester that resolves, or no
computation that can be found.

## Bundle metadata (§8.1)

`okf_version`, `title`, `description` and `license` are read from the
frontmatter of the bundle-root `index.md` and stored on the `okf_bundle` row.

## Checked against the spec repository's own tools

The `v03` and `negative` conformance fixtures were run through
`skills/okf-generate/scripts/validate.py` and
`skills/okf-consume/scripts/scan.py` at commit `527e81a` before their expected
values were locked. They agree on every conformance error, on which files are
not concepts, and on the trust tier, current flag and stale flag of every
concept. The one difference is upstream's: `validate.py` reads a `## ` line
inside a fenced code block of `log.md` as a date heading (their issue #27).

## Not implemented

- A v0.1 body `# Citations` list is not parsed into sources (the spec makes
  reading it a MAY).
- A symbolic link that leads out of the bundle root is not detected. A `..`
  path is, and is never read.
- Typed relationships, validity windows and a `refuted` verification event are
  deferred by the spec (§12.2) and are not implemented here.

## Known limits

- Write `okf_version` quoted, as the spec says. Unquoted, `okf_version: 0.10`
  is a YAML number, and the R, Python and Rust bindings read it as 0.1; the C++
  and MATLAB bindings keep the text. The versions that exist today (0.1, 0.2,
  0.3) read the same either way.
- Duplicate keys are compared as the parser sees them. `1:` and `01:` are the
  same key to a typed parser and different keys to a raw-text one.
- A file that is not valid UTF-8 is read with each bad byte replaced by U+FFFD
  rather than stopping the bundle. For a truncated multi-byte sequence the R
  binding writes one replacement per byte where the others write one per
  sequence, so that file's `content_hash` can differ in R.
- Lines are split on LF and CRLF. Python also splits on a lone CR, a form feed
  and U+2028, so a body that contains one hashes differently there.

## Extensions

Everything the package reads beyond the spec is listed in the README under
"Departures from the spec" and in `docs/okf-bundle/extensions.md`.
