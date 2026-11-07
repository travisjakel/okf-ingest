---
type: Concept
title: Trust & lifecycle
description: The OKF v0.2 frontmatter families — generated, verified, sources, status, stale_after — and what a conforming consumer does with them.
timestamp: 2026-09-17T00:00:00Z
generated: { by: hand, at: 2026-09-17T00:00:00Z }
status: stable
stale_after: 2027-09-17T00:00:00Z
sources:
  - id: okf-spec-v02
    resource: https://github.com/GoogleCloudPlatform/open-knowledge-format
    title: OKF v0.2, sections 5 and 6
  - id: trust-r
    resource: references/r-binding.md
    title: okf_trust / okf_sources / okf_computations (R)
  - id: trust-py
    resource: references/py-binding.md
    title: The Python mirror
tags: [okf, trust, provenance, lifecycle, v0.2]
---

# Trust & lifecycle

OKF v0.2[^okf-spec-v02] adds five frontmatter families that say where a concept came from and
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

## Permissive by design, and that is the trap

A value that is not in the declared shape is **treated as absent**, not as an
error. `status: archived` is read as no status at all; `sources: 3` is read as
no sources. That is the spec-correct behaviour and it is also silent, so
`okf doctor` reports both at `info` severity with the message "treated as
absent" rather than letting them pass unremarked.

The expensive version of this is a *producer extension that occupies a family
name*. A corpus writing `sources: 3` as a count is not merely unconformant — it
can never use `sources` for what v0.2 means by it while the name is taken. Two
bundles in the authoring estate had exactly this and had to be renamed
(`n_sources:`, `verification_method:`) before they could record any real
provenance.

## What NOT to migrate

v0.1's bare `timestamp` is still valid: the v0.2 reference bundle keeps it and
says a v0.2 consumer reads it unchanged. It is not a deprecated spelling of
`generated.at`, because `generated` says *which agent produced the page* —
true for a rendered corpus, an invention for a hand-written one. Adding it
where no producer exists manufactures provenance, which is worse than having
none.

`stale_after` is an absolute instant (SPEC 5.5), so staleness is a plain
comparison with no reference to when the concept was read. Since upstream PR #6
(2026-08-21) every timestamp carries an explicit offset. A bare date (the
pre-PR #6 form, still common in v0.2 bundles) reads as midnight UTC, so the
concept goes stale no later than its writer meant. A local datetime with no
offset has no instant and is ignored. Either form raises the doctor rule
`timestamp_not_instant`, because a `stale_after` the consumer cannot read
otherwise just looks like a concept that never goes stale.

See [Attested Computations](computations.md) for the per-run half of the same
idea, and [validate](validate.md) for the hard rules that sit under all of this.

[^okf-spec-v02]: OKF v0.2, sections 5 and 6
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
is not in the SPEC vocabulary is ignored; a value with no alias still reads as absent and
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
