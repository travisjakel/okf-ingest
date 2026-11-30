---
type: Reference
title: The DuckDB catalog
description: The portable, SQL-queryable catalog that all five bindings write — the cross-language interop contract.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [duckdb, schema, catalog]
---

# The DuckDB catalog

Ingesting a bundle loads it into a portable DuckDB catalog: `okf_bundle` (one
row, with the declared `okf_version` and the bundle's `title`, `description`
and `license` from its root `index.md`), `okf_concept` (one row per concept or
reserved file, keyed by `(bundle_id, path)`), `okf_link` (every reference, with
its `kind` and `target`), `okf_validation` (findings), `okf_source` and
`okf_computation` (the provenance and attestation families), and `okf_chunk`
(optional embeddings + each concept's `content_hash`).

A `.md` file that is not a concept has no row in `okf_concept`. It is named
once in `okf_validation` as `not_a_concept`.

The schema *is* the interop contract between the R and Python bindings — see
[conformance & parity](conformance.md). Query it with SQL, the bare `duckdb`
CLI, R, or Python. It powers [rendering](render.md), [semantic
search](search.md), [incremental](incremental.md) re-runs, and
[doctor](doctor.md). A catalog written by an older version gains the three
bundle-metadata columns the first time a newer one ingests into it. The whole
thing is [deterministic](determinism.md).

One thing to know before publishing a catalog: `okf_bundle.root` holds the
absolute path the bundle was read from, so a catalog built from a local
directory names the machine and user that built it. Overwrite that value
before the file leaves the machine.
