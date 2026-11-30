---
type: Reference
title: .okfignore
description: How a bundle declares which .md files were never concept documents, and the exact matching grammar all five bindings share.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [okfignore, conformance, validate]
---

# `.okfignore`

A bundle is usually also a repository, and a repository holds markdown that was
never a concept: a `README.md`, a `schema.md`, a vendored deployment doc.
`.okfignore` is where the producer says so.

Since OKF v0.3 a `.md` file with no frontmatter or no `type` is not a concept
in any case (SPEC 3.2). It is skipped and reported as one `not_a_concept`
warning. That covers the common case without any file, and it leaves two
things for `.okfignore` to do:

- **Say it on purpose.** A listed file produces no finding at all, so a bundle
  checked with `--strict` can keep its README.
- **Leave out a file that has a `type`.** A vendored document or a draft that
  carries frontmatter would otherwise be read as a concept of this bundle.

Before v0.3 the file mattered more: the spec called every non-reserved `.md` a
concept, so each README failed the hard `type:` rule and the only other fix was
to write `type: Doc` on it, which buys a green check by making the catalog
claim a concept exists where none does. This is an okf-ingest
[extension](extensions.md), not part of the spec.

## What ignoring does

An ignored file **leaves the concept set and stays in the file set**. It is
exactly what it always was: an ordinary file in the tree.

- It is not a row in [the catalog](catalog.md)'s `okf_concept`, so it is never
  validated, never counted in `n_concepts`, never an orphan, never ranked.
- It remains in `Bundle.files`, so a reference to it still **resolves**. A link
  to an ignored README is an `info` finding — `non_concept_target`, the same
  one a [SPEC 6.2](okf-spec.md) path to an attester `.py` produces — and not a
  broken link.
- **The catalog schema is unchanged.** Nothing was added to `okf_concept`;
  ignoring is a decision about membership, not a new column.

`index.md` and `log.md` can never be ignored. A bundle able to hide its own
index would lose its `okf_version` and its directory listing, so an ignore file
cannot un-structure the bundle. A pattern that matches one is silently inert.

## Where it lives

One file, `.okfignore`, at the **bundle root**. There is no per-directory
cascade.

That is the single most important restriction and it is deliberate. Five
bindings have to agree on this grammar exactly, and gitignore's per-directory
cascade and its negation-of-negation corners are precisely where independent
implementations drift apart. One file, no cascade, and a
[fixture](conformance.md) that pins every rule.

The file itself is never a bundle member: all five readers already skip
dotfiles, so it is read explicitly by path.

## The grammar

UTF-8, one pattern per line.

| Rule | Behaviour |
|---|---|
| blank line, or first non-space character `#` | skipped |
| surrounding whitespace | trimmed |
| leading `!` | re-includes; **the last matching line decides** |
| trailing `/` | directory pattern — matches everything beneath it |
| no `/` in the pattern | matches the **basename**, at any depth |
| any `/` in the pattern | **anchored** at the bundle root |
| `?` | exactly one character, never `/` |
| `*` | any run of characters, never `/` |
| `**` | any run of characters, including `/` |
| `/**/` | also matches a single `/`, so `a/**/b` matches `a/b` |

Matching is case-sensitive. There are no other metacharacters: `.`, `+`, `(`,
`[` and the rest are literal. A pattern that fails to compile is skipped rather
than raising, because [a consumer must be permissive](okf-spec.md).

`/**/` earns its special case: without it, the pattern everyone writes first
silently matches nothing at the one depth they meant.

## Example

```
# Scaffolding, not concepts.
README.md
CONTRIBUTING.md
schema.md

# Vendored deployment docs, at any depth.
_scratch/

# Anchored: only this one, not every vendor/ in the tree.
pkg/vendor/

*.draft.md
notes/**/tmp.md

# Keep one file an earlier pattern swept up.
!pkg/vendor/keep.md
```

## Seeing what it did

An ignored file produces **no findings at all**, which is indistinguishable
from a clean one. An over-broad pattern would therefore read as a bundle that
got healthier rather than one that got smaller — so the effect is always
reported:

```
$ okf validate my-bundle
bundle: my-bundle
conformant: TRUE  (errors: 0, warnings: 0)
ignored: 7 file(s) via .okfignore (README.md, a/_scratch/note.md, b.draft.md, ...)
```

`--json` carries the full list under `ignored`. In code: `okf_ignored(root)` in
R, `okf.ignored(root)` in Python, and `ignored` on the bundle in all five
bindings.

## Parity

`conformance/bundles/okfignore` and `expected/okfignore.json` lock the grammar
across [the five bindings](bindings.md). Every one of its seven ignored files
carries **no frontmatter at all**, so each one a pattern failed to cover would
be counted as a file that is not a concept: the fixture asserts that count is
zero, which makes it discriminating rather than merely consistent. Three
surviving concepts are negative controls: one re-included by a `!` line, one
proving an anchored directory pattern does not match the same directory name
elsewhere, and one inside a directory a `**` pattern traverses.

See also [validate](validate.md), [conformance](conformance.md) and
[the catalog](catalog.md).
