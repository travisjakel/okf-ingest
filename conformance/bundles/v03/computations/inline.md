---
type: Attested Computation
title: Inline computation at heading level two
description: The first fenced block of the Computation section, at any level.
runtime: bigquery
parameters:
  - { name: year, type: integer, required: true }
attester: { resource: /attesters/eq.py }
generated: { by: "human:fixture", at: "2026-06-01T00:00:00Z" }
---

## Computation

### A deeper heading does not end the section

```sql
SELECT @year AS year
```

## Notes

```sql
SELECT 'not the computation'
```
