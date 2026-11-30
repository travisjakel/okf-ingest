---
type: Reference
title: Conformance & parity
description: How the five bindings stay byte-identical, and what OKF conformance the tool enforces.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [conformance, parity, testing]
---

# Conformance & parity

A bundle is **conformant** with OKF v0.3 when every frontmatter block in it
parses as a YAML mapping with unique keys, and its reserved files keep their
structure: no frontmatter on `log.md` or on an `index.md` below the root, and
`log.md` date headings in `YYYY-MM-DD` form. Everything else — a file that is
not a concept, missing optional fields, broken links, orphans, a missing
`index.md` — is a *finding*, never a rejection. [Validate](validate.md) lists
the rules.

The five bindings are held to identical results by a language-agnostic
conformance suite (golden bundles + expected JSON), including a `content_hash`
parity lock and a hidden-directory guard. All five must skip dot-paths, sort
files identically, and resolve links the same way. The `v03` fixture holds one
concept per rule that v0.3 changed, and `negative` holds one file per
conformance error.

The expected values of those two fixtures were compared with the spec
repository's own tools before they were locked: its validator agrees on every
conformance error and on which files are not concepts, and its scanner agrees
on the trust tier, current flag and stale flag of every concept. The checkers
themselves were mutation-tested: each of fifteen corrupted expectations makes
both the R and the Python checker fail.

This is what makes the [determinism](determinism.md) claim testable rather than
aspirational, and it is checked in CI alongside the [CLI](cli.md) smokes.
