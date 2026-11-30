---
type: Attested Computation
title: File-relative computation
description: The bare path resolves from this file, not from the bundle root.
runtime: bigquery
computation: lib/q.sql
parameters:
  - { name: year, type: integer }
attester: { resource: /attesters/eq.py }
generated: { by: "human:fixture", at: "2026-06-01T00:00:00Z" }
---

The computation is in a file.
