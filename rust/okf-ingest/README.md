# okf-ingest (Rust)

Open Knowledge Format (OKF) ingestion — the Rust binding of
[okf-ingest](https://github.com/travisjakel/okf-ingest), covering the
**fixture-locked core** of [OKF v0.3](https://github.com/open-knowledge-format/open-knowledge-format):
which files are concepts, frontmatter parsing + body normalization
(`content_hash`), link extraction and resolution (inline and reference-style
markdown links, the spec's path fields including `superseded_by`, and
`[[wikilinks]]` as an extension), OKF validation, ingest summaries, exact
Personalized-PageRank ranking (deterministic, no sampling), lexical query
seeding, concept-level diff, and bundle fetch (dir / tar / zip / git).

A `.md` file with no frontmatter or no `type` is not a concept: it is listed in
`Bundle::not_concepts` and reported as a warning, never as an error. A bundle
that declares `okf_version` 0.2 or earlier, or no version, keeps the v0.2 root
fallback for bare path fields (`Bundle::root_fallback()`).

Byte-identical with the R and Python bindings on the shared conformance
fixtures — PPR scores match to 10 decimals, content hashes exactly.

```rust
use okf_ingest::{ingest, ppr, seeds, PprOptions};

let ing = ingest("path/to/bundle")?;
assert!(ing.summary.conformant);
let ranked = ppr(&ing, &["index.md"], &PprOptions::default())?;
let hits = seeds(&ing, "how is revenue computed?", 5);
```

Out of scope by design (use the R or Python binding): trust tiers and the
lifecycle filters, HTML render, doctor, graph exports, RAG/embeddings, CLI,
DuckDB catalog — every
conformance-asserted value is available on the in-memory `Ingested` struct.

Full documentation, the OKF spec notes, and the conformance protocol live in
the [repository README](https://github.com/travisjakel/okf-ingest).
