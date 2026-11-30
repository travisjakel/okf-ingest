# okf-ingest

[![CI](https://github.com/travisjakel/okf-ingest/actions/workflows/ci.yml/badge.svg)](https://github.com/travisjakel/okf-ingest/actions/workflows/ci.yml)
[![r-universe](https://travisjakel.r-universe.dev/okf/badges/version)](https://travisjakel.r-universe.dev/okf)
[![conformance](https://img.shields.io/badge/OKF%20conformance-passing-brightgreen)](#conformance-tests)
[![deterministic](https://img.shields.io/badge/deterministic-no%20LLM%20agents-blue)](#deterministic-by-design--no-agents)
[![maintenance](https://img.shields.io/badge/status-stable%20%C2%B7%20lightly%20maintained-green)](#status)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

A unified, open-source **ingestion tool for [Open Knowledge Format](https://github.com/open-knowledge-format/open-knowledge-format) (OKF) bundles** — read any OKF bundle, validate its conformance (permissively, per the spec), build the concept graph, and load it into a portable, queryable **DuckDB catalog**. One catalog format, two idiomatic bindings: **R** and **Python**.

> **Implements OKF v0.3** (released 2026-10-23; the spec now lives at
> [open-knowledge-format/open-knowledge-format](https://github.com/open-knowledge-format/open-knowledge-format)).
> Bundles that declare 0.2 or earlier are read with the fallbacks the spec
> allows. What changed, and the few places this package reads more than the spec
> defines, are in [Departures from the spec](#departures-from-the-spec).
>
> **It also reads a notes vault.** okf-ingest resolves `[[wikilink]]` references
> (Obsidian / Logseq / Foam) by **name** (id / alias / title), so links survive
> file renames, and `--untyped keep` reads notes that carry no `type`. Both are
> extensions: the OKF spec says wikilinks are not links and that a file with no
> `type` is not a concept. See [`[[wikilinks]]` & aliases](#wikilinks--aliases).

![okf graph of okf-ingest's own documentation bundle](docs/graph.png)

> The image is `okf graph` run on [okf-ingest's own docs](docs/okf-bundle/) — the
> project dogfoods OKF: that folder is a conformant bundle you can `ingest`,
> `html`/`graph`, and `doctor` with the tool itself.

OKF (started at Google Cloud, now its own organization; spec v0.3) is a directory of markdown files with YAML frontmatter — one concept per file, with markdown links and frontmatter path fields as a graph. Validators and parsers already exist (Node, a web tool, a pure-Rust crate). **What no other tool does — and what this one is for — is load a bundle into a SQL-queryable DuckDB catalog with built-in semantic search (RAG), and do it from R or Python** (there was no R or Python OKF tooling at all). See [Related tools](#related-tools).

## Deterministic by design — no agents

okf-ingest is **pure, deterministic machinery**: the same bundle in always
produces the same catalog, the same graph, the same clusters, and the same
rendered HTML out — byte-for-byte, on any machine, with no network and no API
key. **There are no LLM agents anywhere in it.** It never asks a model to
summarize a page, infer a "layer," guess a relationship, or decide anything. It
reads exactly the structure the author wrote — the frontmatter, the markdown
links — and surfaces *that*.

This is a deliberate line. A wave of tools will read your knowledge base by
turning agents loose to summarize and "understand" it; their output is
non-reproducible, costs tokens, ships your corpus to a model, and quietly
invents structure. okf-ingest does the opposite — it's the boring, auditable
substrate underneath:

- **Reproducible** — deterministic enough to assert on in CI; a parity test locks
  R and Python to byte-identical catalogs. No "re-ran it and got different
  edges."
- **Free & offline** — no tokens, no keys, no calls. Parsing, validation, the
  link graph, community clustering (deterministic label propagation), backlinks,
  impact, and HTML/graph rendering are all plain code.
- **Private** — your content never leaves the machine. Nothing is sent anywhere.
- **Composable with agents, not replaced by them** — when you *do* want an LLM,
  okf hands it the curated graph to reason over (`okf context`) rather than
  pretending to be the reasoner. You bring the model; okf brings the ground truth.

**The two honest exceptions**, both opt-in and explicit: the `embed`/`rag` layer
calls a *local, pluggable* embedding model (default Ollama — swap in your own) to
add vector search; and `ingested_at` is a wall-clock metadata field you can
override (the conformance suite does, which is how it stays byte-stable). The
knowledge representation itself — concepts, graph, clusters, render — is 100%
deterministic and model-free.

| | Wiki / docs site | Vector DB | Agent "understand my wiki" | **okf-ingest** |
|---|---|---|---|---|
| Reproducible (same in → same out) | ✅ | ⚠️ re-embed drift | ❌ non-deterministic | ✅ byte-locked |
| Offline, no API key / tokens | ✅ | ⚠️ | ❌ | ✅ |
| Content stays local / private | ✅ | ⚠️ | ❌ sent to a model | ✅ |
| SQL / programmatic access | ❌ | ⚠️ vectors only | ⚠️ | ✅ DuckDB |
| Explicit concept graph | ⚠️ implicit | ❌ | ✅ inferred | ✅ author-written |
| Your `[[wikilink]]` notes → queryable graph | ⚠️ renders only | ❌ ignores links | ⚠️ non-deterministic | ✅ + rename-safe |
| Renders to HTML + interactive graph | ⚠️ | ❌ | ✅ | ✅ |
| Semantic search | ❌ | ✅ | ✅ | ✅ (opt-in) |
| Invents structure with an LLM | ❌ | ❌ | ✅ | ❌ by design |

### How it fits together

```mermaid
graph LR
  B["OKF bundle<br/>(dir · git · tar/zip)"] --> I[ingest]
  I --> C[(DuckDB catalog<br/>concepts · links · validation · chunks)]
  C --> CX["context<br/>(LLM-wiki blob)"]
  C --> H["html<br/>(site / single)"]
  C --> G["graph / export<br/>(interactive · JSON · Mermaid)"]
  C --> D["doctor<br/>(health · --fix)"]
  C --> DF["diff<br/>(drift · snapshot changelog)"]
  C --> RK["rank<br/>(Personalized PageRank)"]
  C --> R["embed / rag<br/>(opt-in, local model)"]
```

## Do you actually need RAG?

Often you don't — by design. OKF bundles are meant to be read *directly* by an
agent: load `index.md`, follow the curated links, pull the few relevant concept
files into context. For a small, well-linked bundle (dozens to low-hundreds of
concepts), that index-first traversal is the intended pattern — cf. Karpathy's
"LLM wiki"; Google's own framing is that OKF **complements** RAG, it doesn't
require it. No catalog, no embeddings, no okf-ingest — just let the agent
navigate the markdown.

Reach for okf-ingest when direct reading isn't enough:

- **Programmatic / SQL access** (any size) — query concepts, the link graph, or
  conformance findings from code or CI, in R or Python. → the DuckDB catalog.
- **Large bundles** — thousands of concepts, where loading the index or the whole
  bundle into context isn't practical.
- **Semantic / cross-corpus retrieval** — feeding OKF into a wider RAG pipeline,
  or similarity search over a big/heterogeneous knowledge base. → the optional
  `embed`/`rag` layer.

For small curated bundles, **skip `embed`/`rag`** — the explicit graph the author
wrote beats fuzzy vector matches, and following links costs nothing. If you want
tooling *for* that wiki pattern (rather than against it), use
[`okf context`](#context--the-index-first-no-embeddings-primitive): it assembles
the index-first, link-following slice for an agent to read directly — no
embeddings involved.

## Quickstart

One tool, two bindings — use whichever you live in.

**R** — from [R-universe](https://travisjakel.r-universe.dev):

```r
install.packages("okf", repos = c(travisjakel = "https://travisjakel.r-universe.dev",
                                  CRAN = "https://cloud.r-project.org"))
library(okf)

res <- okf_ingest("my-bundle", db_path = "kb.duckdb")   # dir, git URL, or tar/zip
okf_embed(res$con)                                       # local Ollama nomic-embed-text
okf_rag(res$con, "how is revenue computed?", k = 3)[, c("path", "title", "score")]
#>                 path   title score
#> 1 metrics/revenue.md Revenue 0.709
#> 2          orders.md  Orders 0.642
```

**Python / CLI** — from [PyPI](https://pypi.org/project/okf-ingest/):

```bash
pip install okf-ingest        # or: uv pip install okf-ingest  ·  uv add okf-ingest

okf ingest ./my-bundle --db kb.duckdb      # dir, git URL, or tar/zip
okf embed  kb.duckdb
okf rag    kb.duckdb --query "how is revenue computed?" -k 5
# [0.71] metrics/revenue.md#1 — Revenue
# [0.64] orders.md#1 — Orders
```

The catalog is plain DuckDB — query it with SQL, R, Python, or the bare `duckdb`
CLI. Ingest/embed in one language, query from the other.

## Use it from an AI agent

okf is deterministic and **composes with your agent** — give the agent the graph,
let it reason. Drop this into your agent's instructions
(`AGENTS.md` / `CLAUDE.md` / Cursor rules) so it drives okf instead of grepping:

```
The docs at <PATH> are an OKF bundle. Use `okf` to navigate them:
- `okf context <PATH> --start <concept>.md --depth 1` → index.md + that concept +
  its linked neighbours as one markdown blob. Read that; don't grep files ad hoc.
- `okf query <PATH> --search "<term>"` (substring) or `--sql "<SELECT…>"` for lookups.
Start from index.md to see the map.
```

That's it — one paste and the agent reads the bundle index-first, the way OKF is
meant to be consumed (`okf` runs locally; no data leaves the machine). For
semantic instead of substring lookup, ingest once (`okf ingest <PATH> --db kb.duckdb`),
`okf embed kb.duckdb`, then point the agent at `okf rag kb.duckdb --query "…"`. See
[`context`](#context--the-index-first-no-embeddings-primitive).

## Why "core + bindings" without a binary core

The interoperability **core is a contract, not compiled code**:

1. **`schema/catalog.sql`** — the DuckDB catalog schema. Both bindings write matching catalogs (same rows, types, links, validation, and `content_hash` — a parity-locked conformance test enforces this); the `frontmatter` JSON column is semantically equal but not byte-for-byte identical across languages. You can query the catalog with the bare `duckdb` CLI, no library at all.
2. **`conformance/`** — language-agnostic golden bundles + expected outputs that every binding must reproduce.

The **bindings** (`r/okf`, `py/okf`, `rust/okf-ingest`, `cpp/`, `matlab/`) are thin, native packages kept in lockstep by that shared corpus. This matches OKF's own ethos ("no required tooling — if you can `cat` a file you can read OKF") far better than a heavyweight FFI core would. R and Python carry the full surface (catalog, CLI, html, doctor, RAG); the Rust, C++, and MATLAB bindings implement the fixture-locked core (parse / validate / links / ingest summary / rank / seeds / diff / fetch) with no catalog dependency.

## What it enforces (and tolerates)

Per OKF v0.3 §11.1, a bundle is **conformant** when every frontmatter block in it parses as a YAML mapping with unique keys, and its reserved files keep their structure (no frontmatter on `log.md` or on an `index.md` below the root; `log.md` date headings as `YYYY-MM-DD`). Those are the only **errors**:

| error | what broke |
|---|---|
| `frontmatter_unparseable` | a block that is present and is not a YAML mapping |
| `duplicate_key` | a mapping that repeats a key, at any nesting level |
| `index_frontmatter` | an `index.md` below the bundle root with frontmatter |
| `log_frontmatter` | a `log.md` with frontmatter |
| `log_heading_not_date` | a `log.md` `## ` heading that is not `YYYY-MM-DD` |

A `.md` file with no frontmatter or no `type` is **not a concept** (§3.2). It is skipped, kept in the file set so links to it still resolve, and reported as the warning `not_a_concept`; before 0.14.0 it was the error `missing_type`. Everything else is permissive too: missing optional fields, unknown types and keys, broken links and a missing `index.md` produce **findings, never rejection**.

Two rules changed how an existing bundle reads, and both are the spec's own breaking changes:

- **Trust tier.** Only a verification event at or after `generated.at` counts. A human review of an earlier text no longer makes a concept human-reviewed. The tier can only go down.
- **Path fields.** A path without a leading `/` resolves from the directory of its own file. A bundle that declares `okf_version` 0.2 or earlier, or no version, still gets the old root reading as a fallback, reported as `path_root_relative`.

The expected values behind these rules were compared with the spec repository's own `validate.py` and `scan.py` on the conformance fixtures before they were locked. See [`docs/SPEC_NOTES.md`](docs/SPEC_NOTES.md).

## Departures from the spec

A bundle that uses none of these reads exactly as OKF v0.3 says.

| What | Spec says | okf-ingest does | Switch |
|---|---|---|---|
| `[[wikilinks]]` | "are not links in OKF" (§6.1) | resolves them by id, alias, title or file stem; rows carry `kind = "wikilink"` | filter on `kind` |
| `.okfignore` | nothing | a file at the bundle root naming `.md` files to leave out of the concept set, typed or not, with no warning | delete the file |
| `.okfstatus` | an unknown `status` is not stable (§5.4) | a file at the bundle root mapping a producer's own status words onto `draft` / `stable` / `deprecated` | delete the file |
| `untyped = "keep"` | a file with no `type` is not a concept (§3.2) | optionally reads it as a concept anyway (`untyped_concept`), so a notes vault can be read | off by default |
| duplicate keys | a consumer MAY reject them (§4) | always the error `duplicate_key`; no metadata is read from the block, because that is the only reading five YAML parsers share | none |
| `missing_title`, `missing_description`, `missing_timestamp`, `orphan` | the fields are optional | warnings, as lint | ignore the rules |

Not implemented: parsing a v0.1 body `# Citations` list into sources, and detecting a symbolic link that leads out of the bundle root (a `..` path is detected and never read). `.okfstatus`, `untyped = "keep"` and the lifecycle filters are in the R and Python bindings only.

## Install

```bash
# Python — installs the `okf` command + importable package
pip install ./py            # (or: pip install okf-ingest once published)

# R — from R-universe (binaries; pulls deps automatically)
options(repos = c(travisjakel = "https://travisjakel.r-universe.dev",
                  CRAN = "https://cloud.r-project.org"))
install.packages("okf")
# …or from a clone:
R CMD INSTALL r/okf         # (or: remotes::install_local("r/okf"))

# Rust — the fixture-locked core as a crate
cargo add okf-ingest        # (or from a clone: path = "rust/okf-ingest")
```

Optional extras: `pip install okf-ingest[html]` (or R `install.packages("commonmark")`)
adds the markdown engine for `okf html`; embeddings/`rag` use a local Ollama
server (no extra Python dep; R uses the `httr2` Suggests).

Both bindings can also be used without installing (dev mode): `source("r/okf/R/okf.R")`
in R, or `PYTHONPATH=py python -m okf …` for the Python CLI.

## Usage

**R**
```r
source("r/okf/R/okf.R")
res <- okf_ingest("path/to/bundle", db_path = "catalog.duckdb")
res$summary                       # n_concepts, conformant, errors, links_broken, ...
okf_search(res$con, "revenue")    # full-text-ish lookup over bodies
okf_findings(res$con)             # conformance findings
```

**Python**
```python
import okf.okf as okf
con, summary = okf.ingest("path/to/bundle", db_path="catalog.duckdb")
okf.search(con, "revenue")
```

Both produce the same `okf_bundle / okf_concept / okf_link / okf_validation` tables.

### Semantic search (RAG)

> Optional, and overkill for small curated bundles — see
> [Do you actually need RAG?](#do-you-actually-need-rag). It pays off for large
> or cross-corpus knowledge bases, not a hand-linked folder of a few dozen concepts.

`embed` chunks concept bodies (paragraph-merged to ~600 chars), embeds each via
a **pluggable embedder** (default: local Ollama `nomic-embed-text`, 768-dim;
swap in any `texts -> list[vector]` callable), and stores vectors in `okf_chunk`.
`rag` embeds a query and ranks chunks by cosine similarity using DuckDB's native
`list_cosine_similarity` — **no vector-DB extension required**. Embeddings are
part of the shared catalog, so you can embed with one binding and query with the
other.

## Without the catalog — the lean parse / lint / graph layer

The DuckDB catalog is the *queryable materialization*; it isn't on the critical
path for parsing, linting, or graphing a bundle. If you don't want to touch
DuckDB at all, three functions hand you the whole model as plain data structures
(R: data frames / lists; Python: dicts / dataclasses) and **never go through the
catalog**:

| | R | Python | Rust | Gives you |
|---|---|---|---|---|
| Parse | `okf_read()` | `read_bundle()` | `read_bundle()` | concepts (frontmatter + body) |
| Lint / health | `okf_validate()` | `validate()` | `validate()` | the *same* findings `doctor` reports — broken links, orphans, missing fields, non-ISO timestamps |
| Graph | `okf_links()` | `links()` | `links()` | resolved + broken edges (markdown **and** `[[wikilinks]]`) |
| Diff | `okf_diff(a, b)` | `diff(a, b)` | `diff(a, b)` | dir-vs-dir changelog (concepts, types, edges) — the catalog only enters if a side *is* one |

```r
rd  <- okf_read("my-bundle")        # no DuckDB
val <- okf_validate(rd)             # data.frame of findings (broken_link, orphan, …)
lk  <- okf_links(rd)                # src_path / dst_raw / dst_path / resolved
subset(lk, !resolved)               # every dangling link, as data — your call what to do
```

```python
b   = okf.read_bundle("my-bundle")  # no DuckDB
val = okf.validate(b)               # list of findings
lk  = okf.links(b)                  # the edge graph
[e for e in lk if not e["resolved"]]
```

```rust
// The Rust crate IS this layer (plus rank/seeds/diff/fetch), catalog-free:
let ing = okf_ingest::ingest("my-bundle")?;   // summary + findings + links in memory
let broken: Vec<_> = ing.links.iter().filter(|l| !l.resolved).collect();
```

Reach for the catalog (`okf_ingest`) when you want what a SQL engine is *for*:
SQL `query`, the rendered `html`/`graph`, `context` blobs, or vector `rag`. So
DuckDB is effectively opt-in by usage — build it when you need it, ignore it when
you don't.

## CLI

Identical subcommands in both languages — after install just `okf …` (Python
console script); in R via `Rscript r/okf/bin/okf.R …` (uses the installed
package, or falls back to dev source):

```bash
okf validate <bundle> [--strict] [--json]      # lint; exit 1 on errors (or warnings w/ --strict)
okf ingest   <source> --db catalog.duckdb [--subdir <p>] [--branch <b>] [--incremental] [--json]
okf query    catalog.duckdb [--sql "…"] [--search <term>] [--concepts|--links|--findings] [--json]
okf context  <bundle|catalog> [--start <concept>] [--depth N] [--max-tokens N]  # LLM-wiki context blob
okf html     <bundle|catalog> --out <dir> | --single <file.html> [--title T]    # render for viewing
okf graph    <bundle|catalog> --out <file.html> [--title T]                     # interactive force-directed graph
okf export   <bundle|catalog> [--json]                      # portable {nodes, edges} graph JSON
okf impact   <bundle|catalog> <concept> [--json]            # inbound / outbound / transitive ripple
okf rank     <bundle|catalog> <concept> [-k N]              # Personalized PageRank relevance to a concept
okf diff     <a> <b> [--json]                               # concept-level changelog; each side a bundle dir or catalog
okf embed    catalog.duckdb [--model nomic-embed-text] [--incremental]  # chunk + embed bodies for search
okf rag      catalog.duckdb --query "…" [-k 5] [--model …]  # top-k semantic matches
```

### `context` — the index-first, no-embeddings primitive

`context` is the faithful OKF / "LLM wiki" consume operation: hand an agent
`index.md` plus a concept and its **link-neighborhood**, assembled into one
markdown blob to read directly. It walks the concept graph you already built —
**no embeddings, no vector search** — and is capped to a token budget. This is
the on-concept alternative to `rag` for curated bundles:

```bash
okf context ./my-bundle --start orders.md --depth 1 --max-tokens 8000 > ctx.md
# emits index.md + orders.md + everything one link away, ready to paste into a prompt
```

It accepts a bundle directly (dir/git/tar/zip) or an ingested `.duckdb` catalog.

### `html` — render a bundle for viewing

`html` is a thin "render for viewing" layer: turn a bundle into browsable HTML
with **no build step, no JavaScript, inline CSS** — copy the output anywhere and
open it. Two modes:

```bash
okf html ./my-bundle --out site/            # navigable site: one .html per concept + index.html
okf html ./my-bundle --single bundle.html   # one self-contained file (concepts become anchored sections)
```

Internal `.md` links are rewritten to **page-relative** `.html` (site) or
in-page `#anchors` (single), so the result works straight off the filesystem
(`file://`) however the source wrote its links. Each page gets a metadata bar
(type / status / timestamp / tags), a **"Linked from"** backlinks line, and a
footer badge that surfaces broken or orphan links from `validate`. Bodies render
via a thin markdown engine (R `commonmark`, a Suggests dep; Python `markdown` via
the `okf-ingest[html]` extra). Like `context`, it accepts a bundle
(dir/git/tar/zip) or a `.duckdb` catalog.

### `graph` / `export` / `impact` — the concept graph, surfaced

The catalog already holds the link graph; these expose it (all **deterministic**,
no LLM):

```bash
okf graph  ./my-bundle --out graph.html   # interactive force-directed page (vanilla JS, no CDN)
okf export ./my-bundle > graph.json       # portable {nodes, edges} for any external visualizer
okf impact ./my-bundle signals/x.md       # outbound / inbound / transitive ripple of a concept
```

`graph` is a single self-contained HTML page — pan/zoom/drag, type-to-search,
nodes coloured by OKF type with community clustering as the fallback (a
deterministic label-propagation, [`okf_clusters`]). Click a node to open its
rendered `.html`, so dropping `graph.html` into a `html --out` site root turns it
into a live map. `export` emits the same node/edge model as JSON (nodes carry
`id`/`type`/`title`/`tags`/`cluster`/`href`), extending the "core is a contract"
idea beyond the DuckDB catalog. `impact` answers "what does changing this ripple
to" from the resolved-link graph.

### `--incremental` — re-ingest / re-embed only what changed

`ingest --incremental` diffs each concept's `content_hash` against a prior ingest
into the same `--db`, rewriting only changed/added concepts (and dropping removed
ones); the JSON summary reports `changed`/`added`/`removed`/`cached`. `embed
--incremental` re-embeds only concepts whose content changed, skipping the
expensive embedder calls for the rest — the right default for large, often-edited
wikis.

### `doctor` — ongoing health & maintenance

Knowledge bases drift — links break when files move, timestamps go stale,
concepts orphan. `okf doctor` is a deterministic one-shot health scan with a
score and CI exit codes:

```bash
okf doctor ./my-bundle                  # health: 92/100 (broken links, orphans, stale ts, dup titles…)
okf doctor ./my-bundle --strict         # exit 1 on any warning — drop into CI / a hook
okf doctor ./my-bundle --stale-days 365 # also flag timestamps older than a year
okf doctor ./my-bundle --fix            # apply ONLY safe repairs, report each
```

`doctor` also flags `duplicate_identity` (one id/alias claimed by two
concepts — breaks `[[wikilink]]` resolution) and, at info level (never hurts
the score), `hub_concentration` (pages whose links mostly point at hubs).
Pages marked **`reviewed: true`** in frontmatter are human-validated:
`doctor --fix` never touches them.

`--fix` is conservative on purpose — it only normalizes a parseable non-ISO
`timestamp`, and re-points a broken link when *exactly one* basename matches.
Anything ambiguous is reported, never guessed (no LLM). Ready-made
[`examples/pre-commit`](examples/pre-commit) and
[`examples/github-action.yml`](examples/github-action.yml) wire it into your
workflow so a bundle can't drift broken.

### `rank` — relevance, from the graph the author wrote

`okf rank` scores every concept's relevance to a start concept with
**Personalized PageRank** — computed by *exact power iteration*, not
Monte-Carlo sampling, so it is fully deterministic like everything else here.
No embeddings, no model: the signal is the link structure the bundle's author
already encoded.

```bash
okf rank ./my-bundle orders.md            # what matters most to orders.md, ranked
okf context ./my-bundle --start orders.md --rank ppr   # budget-fill context by relevance
```

`context --rank ppr` upgrades neighborhood selection from BFS ("everything at
depth 1 is equal") to relevance-weighted — on hub-heavy wikis the pages that
actually matter to the topic fill the token budget first instead of whatever
the hub happens to link. A conformance fixture locks R and Python to
byte-identical scores. (Programmatic: `okf_rank()` / `okf.graph.ppr()`.)

Measured, not asserted — [`bench/`](bench/) runs a leave-one-link-out
retrieval benchmark on real corpora: on a hub-heavy living wiki,
query-seeded exact PPR nearly doubles BFS recall (R@5 0.29 → 0.54) and
matches local vector embeddings with zero embedding infrastructure, while a
Monte-Carlo PPR baseline changes 7–24% of its top-5 between identical runs —
exact power iteration is bit-stable at milliseconds per query. Full tables
and honest caveats in [`bench/README.md`](bench/README.md).

**Don't know which concept to start from? Ask a question.** `context --query`
is the full hybrid cascade, still with zero models: deterministic lexical
seed selection (`okf_seeds()`: +3 title / +2 description·tags / +1 body per
query token) → multi-seed PPR weighted by those scores → relevance-filled
context:

```bash
okf context ./my-bundle --query "how is revenue computed?" --max-tokens 4000
```

### `diff` — what changed, as knowledge structure

`git diff` shows text hunks; `okf diff` shows what changed as **knowledge
structure**: concepts added / removed / changed (by `content_hash`),
frontmatter `type`/`title` changes, and graph deltas — edges added/removed,
links newly broken or fixed. Each side can be a bundle directory *or* an
ingested `.duckdb` catalog, which gives you both shapes for free:

```bash
okf diff catalog.duckdb ./my-bundle     # DRIFT: what changed since the last ingest
okf diff ./snapshot-old ./snapshot-new  # SNAPSHOT: changelog between two versions
```

```
concepts: +1 added / -1 removed / ~2 changed (1 unchanged), type-changed 1, retitled 1
  + delta.md
  - gamma.md
  ~ beta.md
  ~ alpha.md  type: Signal -> Dataset
links: +2 added / -1 removed, newly broken 1, fixed 1
  ! beta.md -> gone.md (now broken)
```

Like everything in the core it's deterministic — pure hash/set comparison,
output sorted by path, no model, no wall clock — and exits `0` when identical,
`1` when different, so `okf diff` drops straight into CI as a change gate the
same way `doctor` gates health. (Programmatic: `okf_diff(a, b)` in R,
`okf.diff(a, b)` in Python; both also accept an open connection or an
`okf_read()` bundle.)

### `[[wikilinks]]` & aliases

Alongside markdown `](path.md)` links (resolved by path, unchanged), okf-ingest
resolves `[[wikilink]]` references — `[[Concept Name]]` and `[[name|display]]` —
by **name**, trying `id` → `alias` → `title` → filename-stem (ambiguous names
resolve to nothing, never a guess). Add `aliases: [Alt Name]` and an optional
`id:` to a concept's frontmatter to give it stable handles. This makes
okf-ingest work on Obsidian / Logseq / Foam-style vaults out of the box, and —
because links target a name, not a path — they survive file renames. Existing
markdown-only bundles are byte-identical; wikilinks are purely additive.

OKF v0.3 says wikilinks "are not links in OKF", so this is an extension: every
such row carries `kind = "wikilink"`, and a consumer that wants only what the
spec defines filters on it. A vault's notes usually carry no `type` either,
which under the spec makes them not concepts; read such a directory with
`--untyped keep` (`okf_read(root, untyped = "keep")`, `read_bundle(root,
untyped="keep")`).

### Current knowledge only

`okf context --current-only` (and `current_only = TRUE` on `okf_context()` /
`okf_search()`) applies the spec's filter to current knowledge: a deprecated
concept, or one whose `status` is outside `draft` / `stable` / `deprecated`, is
left out, and a deprecated concept that names a replacement with
`superseded_by` is swapped for it. The result lists what was replaced and what
was excluded. It is off by default.

A `<source>` is a local directory, a **git URL** (github/gitlab/bitbucket, `.git`,
or `git@`), or a **tar/zip archive** (local path or `http(s)` URL). Remote sources
are fetched to a temp dir and cleaned up automatically; `--subdir` selects a
bundle within a repo/archive and `--branch` picks a git ref:

```bash
okf ingest https://github.com/org/repo.git --subdir docs/okf --db kb.duckdb
okf ingest https://example.com/bundle.tar.gz --db kb.duckdb
```

`validate` is CI-friendly (non-zero exit = non-conformant). The catalog is
**portable across bindings** — ingest with R, query with Python, or vice-versa.

**Before you publish a catalog:** `okf_bundle.root` records the absolute path
the bundle was read from, so a `.duckdb` built from a local directory names the
machine and user that built it. The package reads the column back only to
name things (the context header and the default HTML and graph titles use its
last path segment), so it is safe to overwrite. The default `bundle_id` is a
hash of the same path; pass `--id` to choose one. Overwrite the path first:

```sql
UPDATE okf_bundle SET root = 'my-bundle';
```

Ingest with R, query with Python:

```bash
Rscript r/okf/bin/okf.R ingest ./bundle --db cat.duckdb   # R writes
okf query cat.duckdb --search revenue                     # Python reads
```

## Conformance tests

```bash
Rscript conformance/check_r.R       # R binding vs expected/*.json
python  conformance/check_py.py     # Python binding vs expected/*.json
bash    conformance/check_rust.sh   # Rust binding (cargo test --test conformance)
bash    conformance/check_cpp.sh    # C++ binding (cmake + ctest -R conformance)
bash    conformance/check_matlab.sh # MATLAB binding (matlab -batch, or Octave)
```

## Layout

```
schema/catalog.sql      core: the catalog schema (interop contract)
conformance/            core: golden bundles + expected outputs + per-lang checks
docs/                   ARCHITECTURE.md, SPEC_NOTES.md
r/okf/                  R binding (full surface)
py/okf/                 Python binding (full surface)
rust/okf-ingest/        Rust binding (fixture-locked core, catalog-free)
cpp/                    C++ binding (fixture-locked core, catalog-free; CMake)
matlab/+okf/            MATLAB binding (fixture-locked core, catalog-free;
                        MATLAB/Octave-compatible, zero toolboxes)
```

## Status

**Stable · lightly maintained.** The whole consume side is implemented,
CLI-wrapped, and conformance-tested in both languages over one portable DuckDB
catalog: **validate → ingest → query → context → render (`html` / `graph` /
`export` `--mermaid`) → `impact` → `rank` → `doctor` → `diff` → embed → rag**, with
`--incremental` ingest/embed and dir/git/tar/zip sources. Packaged to
[PyPI](https://pypi.org/project/okf-ingest/) and
[R-universe](https://travisjakel.r-universe.dev/okf). Three further bindings
implement the conformance core (parse / validate / links / ingest summary /
rank / seeds / diff / fetch) byte-identical on the shared fixtures, with no
html/doctor/RAG/CLI: `rust/okf-ingest` (pure-Rust crate, on
[crates.io](https://crates.io/crates/okf-ingest)), `cpp/` (C++17 static
library, CMake + FetchContent, rapidyaml + nlohmann/json), and `matlab/+okf`
(pure-M package, no toolboxes, MATLAB/Octave-compatible — add `matlab/` to
your path and call `okf.ingest`).

The feature surface is complete and the conformance contract is locked, so the
package is **stable** — safe to depend on. It is **lightly maintained**: expect
fixes for bugs, conformance regressions, and OKF-spec updates, but not a fast
cadence of new features. Issues and PRs are welcome (see
[CONTRIBUTING.md](CONTRIBUTING.md)); response times are best-effort.

## Roadmap

- **Authoring** (`new` / `add`) — scaffold conformant concepts. Deliberately not
  done yet; okf-ingest is consume-first (for authoring today, see
  [`okf-knowledge`](https://github.com/sniperunder123/okf-knowledge)).
- **`watch`** — re-ingest/render on file change for live editing.
- **HTML polish** — optional sidebar nav and theme palettes (the page stays
  no-JS, inline-CSS).
- More `doctor --fix` classes, as long as they stay unambiguously safe.

## FAQ

**Is anything sent to an LLM?** No — not by the core. The only model calls are
the opt-in `embed`/`rag` layer, and that's a *local* embedder (Ollama by
default) you can swap. Parsing, the graph, clusters, rendering, and `doctor` are
plain deterministic code. See [Deterministic by design](#deterministic-by-design--no-agents).

**R or Python — which catalog do I get?** The same one. Both write byte-identical
DuckDB catalogs (a parity test enforces it); ingest in one, query from the other.

**Do I need embeddings/RAG?** Usually not for small curated bundles — the graph
the author wrote beats fuzzy matches, and `okf context` costs nothing. See
[Do you actually need RAG?](#do-you-actually-need-rag).

**How do I keep a bundle healthy over time?** `okf doctor` (+ the
[`examples/`](examples/) pre-commit hook / GitHub Action) gates drift in CI;
`--fix` repairs the unambiguously-safe issues.

**Does it author/edit my knowledge?** No. It reads what you wrote. `doctor --fix`
makes only mechanical, reported repairs (ISO timestamps, unique-match moved
links) — never content.

**What's "conformant"?** Every frontmatter block parses as a YAML mapping with
unique keys, and `index.md` / `log.md` keep the structure the spec gives them.
Everything else is a finding, never a rejection. A file with no `type` is not
an error: it is not a concept.

**My repo has a README and a `schema.md` that were never concepts.** Since OKF
v0.3 a file with no `type` is skipped and reported as one `not_a_concept`
warning. To say it on purpose, with no warning, list the file in a `.okfignore`
at the bundle root; that also leaves out a file that does carry a `type`.
Either way the file stays in the tree, so links to it still resolve.

**Contributing?** See [CONTRIBUTING.md](CONTRIBUTING.md) — new bindings just need
to reproduce the conformance corpus.

## Related tools

The OKF tooling ecosystem appeared within weeks of the v0.1 spec and the
authoring / validate / visualize niche is now well served. okf-ingest is
deliberately positioned where the others aren't — a queryable catalog + RAG, in
R and Python, plus the trust, lifecycle and attestation semantics that
consumers are asked to derive (SPEC §11). The spec repository now ships its own
validator and scanner as agent skills, and a community directory of OKF tools
is kept at [okf.md/tools](https://okf.md/tools/):

| Tool | Lang | Validate | Parse/graph | `[[wikilinks]]` | Queryable store | Embeddings / RAG |
|------|------|:--:|:--:|:--:|:--:|:--:|
| [`open-knowledge-format/open-knowledge-format`](https://github.com/open-knowledge-format/open-knowledge-format) (the spec) | Python | ✓ `validate.py` | reference agent, `scan.py`, HTML viz | — | — | — |
| `serradura/okf` | Ruby | ✓ | ✓ + TUI, graph server, MCP | — | — | — |
| `W4G1/okf` | Rust | ✓ (v0.3, with a `--fix` migrator) | ✓ | — | — | — |
| `sniperunder123/okf-knowledge` | Python (Claude Code skill) | ✓ | ✓ + **authoring & graph viz** | — | — | — |
| WitsCode / okf.site | Node/web | ✓ | partial | — | — | — |
| okf-skills / okf-skill | agent skills | ✓ | ✓ | — | — | — |
| **okf-ingest** (this) | **R + Python** | ✓ | ✓ | **✓ rename-safe** | **DuckDB catalog** | **✓** |

okf-ingest sits on the **consume** side of the OKF lifecycle. For the **produce**
side — authoring, maintaining, and visualizing bundles (especially inside Claude
Code) — [`okf-knowledge`](https://github.com/sniperunder123/okf-knowledge) is a
nice complement: curate a bundle there, then `okf ingest` it into a queryable
DuckDB + RAG catalog here. If you only need to lint a bundle, the Rust/Node
validators are great.

## License

Apache-2.0 (matching the OKF reference implementation). See `LICENSE`.
