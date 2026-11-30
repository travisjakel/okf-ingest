---
type: Concept
title: The OKF format
description: What an Open Knowledge Format bundle is — markdown + frontmatter, one concept per file, links as the graph.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [okf, spec]
sources:
  - id: okf-spec
    resource: https://github.com/open-knowledge-format/open-knowledge-format
    title: OKF v0.3 specification
---

# The OKF format

Open Knowledge Format is a directory of markdown files with YAML frontmatter:
**one concept per file**, with markdown links and path fields forming an explicit
graph. This package implements **OKF v0.3**[^okf-spec], and applies the
fallbacks the spec allows to a bundle that declares 0.2 or earlier.

A `.md` file is a concept when it has frontmatter with a non-empty `type`. A
file with no frontmatter or no `type` is simply not a concept: it is skipped,
and it does not make the bundle non-conformant, which is what lets a
`README.md` or a `SKILL.md` sit inside a bundle. `index.md` and `log.md` are
reserved (the map and the history), and a file that is not markdown is an
asset.

`type` is the only required key. Everything else is optional and comes in
families: where a concept came from (`sources`), who produced and confirmed it
(`generated`, `verified`), whether it is current (`status`, `superseded_by`,
`stale_after`), and, for an Attested Computation, how to compute a value and
check that it was computed that way. See [trust & lifecycle](trust.md) and
[Attested Computations](computations.md).

okf-ingest consumes that format. It reads exactly this structure into [the
catalog](catalog.md) and never adds to it ([determinism](determinism.md)). What
counts as [conformant](conformance.md) follows the spec, the links become [the
concept graph](links.md), and the few places where the package reads more than
the spec defines are listed under [extensions](extensions.md).

[^okf-spec]: OKF v0.3 specification
