---
type: Reference
title: Extensions and departures from the spec
description: Every place okf-ingest reads more than OKF v0.3 defines, why, and how to switch it off.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [okf, spec, extensions]
sources:
  - id: okf-spec
    resource: https://github.com/open-knowledge-format/open-knowledge-format
    title: OKF v0.3 specification
---

# Extensions and departures from the spec

okf-ingest implements [OKF v0.3](okf-spec.md)[^okf-spec]. A bundle that uses none of the
things on this page reads exactly as the spec says. Each row is something the
package does that the spec does not define, or defines differently.

| What | Spec says | okf-ingest does | Switch |
|---|---|---|---|
| wikilinks (a name in double square brackets) | "are not links in OKF" (6.1) | resolves them by id, alias, title or file stem and stores them as [edges](links.md) with `kind = "wikilink"` | filter on `kind` |
| [`.okfignore`](ignore.md) | nothing; dot-paths are not part of a bundle (3.2) | one file at the bundle root that names `.md` files to leave out of the concept set, typed or not, without a warning | delete the file |
| `.okfstatus` | an unknown `status` is not stable (5.4) | one file at the bundle root that maps a producer's own status words onto `draft` / `stable` / `deprecated`; see [trust](trust.md) | delete the file |
| `untyped = "keep"` | a file with no `type` is not a concept (3.2) | optionally reads it as a concept anyway, reported as `untyped_concept`, so a notes vault that was never written as OKF can still be read | off by default |
| duplicate keys | a consumer MAY reject them (4) | always reports them as the error `duplicate_key` and reads no metadata from the block, because that is the only reading five YAML parsers share | none |
| `missing_title`, `missing_description`, `missing_timestamp`, `orphan` | these fields are optional; nothing about orphans | warnings, as lint | ignore the rules |
| `aliases`, `id`, `reviewed` | extension keys are permitted (4.1) | `aliases` and `id` feed wikilink resolution; `reviewed: true` protects a page from `doctor --fix` | omit the keys |
| a link to a file that is not a concept | valid, not a concept reference (6.1) | info `non_concept_target` | ignore the rule |

Two things the spec asks for that are not implemented: a body `# Citations`
list in a v0.1 document is not parsed into sources, and a symbolic link that
leads out of the bundle root is not detected (a `..` path is).

The three bindings that carry only the core (Rust, C++, MATLAB) implement the
rows about links, files and keys. `.okfstatus`, `untyped = "keep"` and the
lifecycle filters are in the R and Python bindings; see [the five
bindings](bindings.md).

[^okf-spec]: OKF v0.3 specification
