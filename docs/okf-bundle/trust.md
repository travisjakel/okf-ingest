---
type: Concept
title: Trust & lifecycle
description: The OKF frontmatter families — generated, verified, sources, status, stale_after — and what a conforming consumer does with them.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
stale_after: "2027-09-17T00:00:00Z"
sources:
  - id: okf-spec-v02
    resource: https://github.com/open-knowledge-format/open-knowledge-format
    title: OKF v0.3, sections 5 to 7
  - id: trust-r
    resource: references/r-binding.md
    title: okf_trust / okf_sources / okf_computations (R)
  - id: trust-py
    resource: references/py-binding.md
    title: The Python mirror
tags: [okf, trust, provenance, lifecycle]
---

# Trust & lifecycle

OKF[^okf-spec-v02] has five frontmatter families that say where a concept came from and
whether it can still be believed. `okf_trust()`[^trust-r] reads them; `okf_sources()`
flattens the citations; [doctor](doctor.md) rules them. The Python binding
mirrors all three[^trust-py].

| field | shape | means |
|---|---|---|
| `generated` | `{ by, at }` | which process produced this page, and when |
| `verified` | `{ by, at }` | who last confirmed the content still holds |
| `sources` | sequence of maps with `resource` | what it was derived from |
| `status` | `draft` / `stable` / `deprecated` | SPEC 5.4's closed vocabulary |
| `stale_after` | an ISO-8601 instant | past this, re-verify before serving |

## What a consumer derives

`okf_trust()` returns one row per concept. Four of its columns are rules the
spec states, not judgments:

- **`trust_tier`** counts only *current* verification events: an event whose
  `at` is at or after `generated.at` (SPEC 5.3). When an agent rewrites a
  concept after a human review, the human did not read the new text, so the
  concept is not human-reviewed until a person confirms it again. No current
  event is `unverified`; current events by non-`human:` actors only is
  `machine-confirmed`; a current event by a `human:<id>` actor is
  `human-reviewed`. A `team:` actor does not identify a person, so it gives
  `machine-confirmed`. An event that lacks `by` or a parseable `at` is ignored.
- **`is_current`** is the SPEC 5.4 filter to current knowledge: true for
  `stable` and `draft` (and for no status at all), false for `deprecated` and
  for a status outside the vocabulary. `superseded_by` names the replacement of
  a deprecated concept and is a [graph edge](links.md).
- **`is_stale`** is `now >= stale_after`, an absolute instant. A `stale_after`
  that does not parse counts as stale, never as fresh (SPEC 5.5).
- **`status`** is one of the three spec values or missing. `status_raw` always
  keeps what the author wrote.

Before 0.14.0 the tier counted every verification event. The change can only
move a concept to a lower tier, which is the safe direction.

## Permissive by design, and that is the trap

A value that is not in the declared shape is not an error. `sources: 3` is read
as no sources, and `okf doctor` says so at `info` severity rather than letting
it pass unremarked. A `status` outside the vocabulary is different since v0.3:
it is not read as absent, it is read as *not current*, and a consumer that
filters to current knowledge will leave the concept out. A producer with its
own status words keeps its lifecycle with `.okfstatus`, below.

The expensive version of this is a *producer extension that occupies a family
name*. A corpus writing `sources: 3` as a count is not merely unconformant — it
can never use `sources` for what OKF means by it while the name is taken. Two
bundles in the authoring estate had exactly this and had to be renamed
(`n_sources:`, `verification_method:`) before they could record any real
provenance. The spec now reserves a prefix for this: a key that starts with
`x-` will never be defined by a future version.

## What NOT to migrate

v0.1's bare `timestamp` is still valid: the v0.2 reference bundle keeps it and
says a v0.2 consumer reads it unchanged. It is not a deprecated spelling of
`generated.at`, because `generated` says *which agent produced the page* —
true for a rendered corpus, an invention for a hand-written one. Adding it
where no producer exists manufactures provenance, which is worse than having
none.

A timestamp has one of two forms (SPEC 5): a date-time with an explicit offset,
or a date, which means the start of that day in UTC. A local date-time with no
offset has no instant and is ignored; doctor names it as
`timestamp_not_instant`, because a `stale_after` the consumer cannot read would
otherwise just look like a concept that never goes stale.

See [Attested Computations](computations.md) for the per-run half of the same
idea, and [validate](validate.md) for the hard rules that sit under all of this.

[^okf-spec-v02]: OKF v0.3, sections 5 to 7
[^trust-r]: okf_trust / okf_sources / okf_computations (R)
[^trust-py]: The Python mirror

## `.okfstatus` -- mapping a producer's own status vocabulary (0.13.2)

SPEC 5.4 closes the lifecycle vocabulary at `draft / stable / deprecated`, and a consumer
must not guess what `status: active` means. Producers do reuse the key though -- the
R_Files wiki writes `active / settled / open / archived` on ~390 concepts -- and without a
mapping every one of them reads as lifecycle-less, so the whole bundle looks unverified
and never-stale at once.

`.okfstatus` is the producer's own statement of the mapping, kept beside its pages like
`.okfignore`: one file at the bundle root, no cascade, `alias = spec` per line, `#`
comments. The trust readers (Python `okf.trust`, R `okf_trust()`) apply it when deriving
`status`; `status_raw` always keeps the value as written; an alias whose right-hand side
is not in the SPEC vocabulary is ignored; a value with no alias reads as not current and
`doctor` still reports it as `status_not_spec_vocabulary` (the message now points at this
file). A bundle without `.okfstatus` reads exactly as before. The five-port core
(`okf_validate`, hashes, links) is untouched; conformance fixture `bundles/status_alias`.

```
# .okfstatus
active   = stable
settled  = stable
open     = draft
archived = deprecated
```
