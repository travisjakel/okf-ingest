---
type: Reference
title: Validate
description: The conformance lint — hard rules (errors) and permissive findings (warnings), with CI exit codes.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [validate, conformance, lint]
---

# Validate

`okf validate` checks a bundle against [the OKF spec](okf-spec.md) and reports
findings at three severities. It never rejects a bundle.

**Errors** are exactly the conformance failures SPEC 11.1 names, and nothing
else:

| rule | what broke |
|---|---|
| `frontmatter_unparseable` | a frontmatter block that is present and is not a YAML mapping (bad YAML, a sequence, a missing closing `---`) |
| `duplicate_key` | a mapping that repeats a key, at any nesting level |
| `index_frontmatter` | an `index.md` below the bundle root that has frontmatter |
| `log_frontmatter` | a `log.md` that has frontmatter |
| `log_heading_not_date` | a `log.md` whose `## ` headings are not all `YYYY-MM-DD` |

**Warnings** are things worth fixing that do not affect conformance:
`not_a_concept` (a `.md` file with no frontmatter or no `type`, skipped under
SPEC 3.2), `broken_link` and `broken_reference` (a target that names nothing),
`orphan`, and the missing-field lints. **Info** notes need no fix:
`non_concept_target` (a link to a real file that is not a concept) and
`path_root_relative` (a path that resolved only through the v0.2 fallback).

A missing `type` was an error before 0.14.0. Under v0.3 the file is not a
concept at all, so there is nothing for the error to attach to. A bundle that
wants its README left out without a warning lists it in
[.okfignore](ignore.md); the count of ignored files and of files that are not
concepts is always printed, so that shrinking a bundle cannot read as healing
it.

The same rules were checked against the spec repository's own validator on the
[conformance](conformance.md) fixtures: the two agree on every conformance
error, with one exception that is upstream's (it reads a `## ` line inside a
fenced code block of `log.md` as a heading).

Exit codes make it CI-friendly: `0` conformant, `1` on errors (or warnings under
`--strict`), `2` bad invocation. The findings are stored in [the
catalog](catalog.md) and reused by [doctor](doctor.md), which adds a health score
and maintenance checks on top. All of it is [deterministic](determinism.md).
