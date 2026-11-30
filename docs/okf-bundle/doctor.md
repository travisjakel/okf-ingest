---
type: Runbook
title: Doctor
description: One-shot health/maintenance report with a score, CI exit codes, and opt-in safe auto-fixes.
generated: { by: "team:okf-ingest", at: "2026-11-30T00:00:00Z" }
status: stable
tags: [doctor, maintenance, health, ci]
---

# Doctor

Knowledge bases drift — links break when files move, timestamps go stale,
concepts orphan. `okf doctor` is a deterministic one-shot health scan over [the
catalog](catalog.md): it folds in the validation findings plus maintenance
checks (duplicate titles; future/stale timestamps with `--stale-days`) and
reports a health **score** = the percent of concepts with zero findings, with
CI-friendly exit codes (`--strict` fails on warnings too).

`okf doctor --fix` applies only *unambiguously-safe* repairs to source files —
normalize a parseable non-ISO `timestamp`, and re-point a broken link when
exactly one basename matches — and reports every change. Anything ambiguous is
reported, never guessed (consistent with [determinism](determinism.md); no LLM).

Wire it into CI or a pre-commit hook (see `examples/`) for ongoing maintenance.
It complements [incremental](incremental.md) re-ingest and the [CLI](cli.md).

Also flagged: `duplicate_identity` (an id/alias claimed twice — breaks
by-name resolution) and info-level `hub_concentration`. Pages with
`reviewed: true` are human-validated: `--fix` never edits them.

The [trust & lifecycle](trust.md) rules follow OKF v0.3: `verified_event_incomplete`
(an event without `by` or a parseable `at`, which consumers ignore),
`verification_not_current` (info: every event is older than `generated.at`),
`actor_not_spec_form` (an actor that is neither `<producer>/<version>` nor
`<scheme>:<id>`), `superseded_by_not_deprecated`, `stale_after_malformed`
(counted as stale, never as fresh) and `timestamp_not_instant` (a value that is
neither a date-time with an offset nor a date).
