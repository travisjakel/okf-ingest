---
type: Reference
title: CLI
description: The okf command surface — identical verbs across the bindings.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [cli]
---

# CLI

Identical subcommands in both languages (`okf …` after a pip/R-universe install):

- `validate` — conformance lint (CI-friendly exit codes)
- `ingest` — load a bundle into [the catalog](catalog.md); `--incremental` (see [incremental](incremental.md))
- `query` — SQL / search / concepts / links / findings
- `context` — index-first, link-following blob for an LLM (no embeddings); `--current-only` leaves out what is not current
- `trust` / `computations` — [trust & lifecycle](trust.md) per concept, and the [Attested Computation](computations.md) contracts
- `html` / `graph` / `export` — [rendering](render.md) and graph export (JSON or Mermaid)
- `impact` / `rank` — ripple of a concept, and [relevance](rank.md) to it
- `doctor` — [health & maintenance](doctor.md)
- `diff` — [what changed](diff.md) between two states
- `embed` / `rag` — [semantic search](search.md)

A `<source>` may be a directory, a git URL, or a tar/zip archive. Every
subcommand that reads a bundle takes `--untyped keep`, which reads a file with
no `type` as a concept anyway; that is an [extension](extensions.md) for a
notes vault, and the default is the spec's reading. All of it is
[deterministic](determinism.md) except the opt-in embedding calls.
