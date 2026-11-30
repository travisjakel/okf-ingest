---
type: Concept
title: The concept graph
description: Markdown links become resolved/broken edges — surfaced as backlinks, impact, clusters, and the graph view.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [graph, links, backlinks]
---

# The concept graph

Every reference in a bundle is resolved and stored in `okf_link`. There are
three sources of references, read in this order:

1. **Markdown links** in the body, both the inline form and the
   reference-style form, where the link names a label and a separate line
   defines that label's target. Fenced code is masked first, so a reference
   inside a code block is not a link.
2. **Path fields** in the frontmatter (SPEC 6.2): `resource`, `computation`,
   `executor.resource`, `attester.resource`, `sources[].resource` and
   `superseded_by`. These carry the derivation, execution and replacement
   edges, which appear nowhere in the body.
3. **Wikilinks** (a name in double square brackets), resolved by name. The spec says these are not links in
   OKF, so this is an [extension](extensions.md), and each row is labelled
   `kind = "wikilink"` so a consumer can leave them out.

One rule resolves a target (SPEC 6): a value with a scheme is external, a
leading `/` resolves from the bundle root, and anything else resolves from the
directory of the file that contains it. Targets are percent-decoded first, so
`my%20concept.md` names the file `my concept.md`. A bundle that declares
`okf_version` 0.2 or earlier, or no version, also gets the v0.2 fallback for a
bare path field: if it does not resolve from its own file, it is tried from the
bundle root.

Each row says what the reference points at:

| target | meaning |
|---|---|
| `concept` | a concept in the bundle; the only kind that is a graph edge |
| `file` | a real file that is not a concept (an attester `.py`, a README) |
| `dir` | a directory of the bundle, which an index entry links to on purpose |
| `scope` | a `sources[].resource` that describes a population, not a path |
| `missing` | the target names nothing; this is the only broken kind |

A bare `#fragment` points at its own page, and a target that climbs out of the
bundle root is external and is never read from disk. Neither produces a row.

Deterministic helpers surface the graph: `backlinks` ("linked from"), `impact`
(inbound/outbound/transitive ripple of a concept), and `clusters` (communities
via reproducible label propagation). The same graph drives [rendering](render.md),
[rank](rank.md) and the [context](context.md) primitive. No relationships are
inferred ([determinism](determinism.md)); only the ones the author wrote.
