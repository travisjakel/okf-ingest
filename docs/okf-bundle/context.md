---
type: Concept
title: Context
description: The index-first, link-following primitive — assemble a bundle slice for an LLM to read directly, no embeddings.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [context, llm, graph]
---

# Context

`okf context` is the faithful OKF / "LLM wiki" consume operation: hand an agent
`index.md` plus a concept and its link-neighborhood, assembled into one markdown
blob to read directly. It walks the [concept graph](links.md) you already built
to a depth, capped to a token budget — **no embeddings, no vector search**.

This is okf's answer to "let an LLM use my knowledge": [compose with the
agent](determinism.md), don't embed one. For small, curated bundles it beats
[semantic search](search.md) — the explicit links cost nothing and the author's
structure is better than fuzzy matches. See the [CLI](cli.md).

With `--rank ppr`, selection is relevance-weighted by [rank](rank.md)
instead of BFS discovery order. With `--query "..."` you skip choosing a
start concept entirely: lexical seeds feed multi-seed PPR -- deterministic
hybrid retrieval, no embeddings.

With `--current-only`, the SPEC 5.4 filter to current knowledge applies: a
deprecated concept, or one whose `status` is outside the vocabulary, is left
out, and a deprecated concept that names a replacement with `superseded_by` is
swapped for that replacement in place. It is off by default, because a
deprecated concept is still a real link target and a bundle whose producer
writes its own status words would otherwise lose every page. The result lists
what was replaced and what was excluded, so the filter is never silent. See
[trust & lifecycle](trust.md).
