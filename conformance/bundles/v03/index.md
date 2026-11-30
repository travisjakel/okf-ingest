---
okf_version: "0.3"
title: OKF v0.3 fixture
description: One concept per rule that v0.3 changed. Use it to check a consumer.
license: CC-BY-4.0
---

# Concepts

* [Old metric](metrics/old.md) - retired, superseded by the new metric
* [New metric](metrics/new.md) - current
* [Metrics](metrics/) - a link to a directory is valid
* [Readme](README.md) - a link to a file that is not a concept
* [Back to top](#concepts) - a bare fragment points at this page

# Trust

* [Stale human check](trust/stale_human.md) - reviewed before the last change
* [Mixed](trust/mixed.md) - old human check, current process check
* [Bare team](trust/bare_team.md) - one bare mapping, a team actor
* [Native timestamps](trust/native_ts.md) - unquoted values
* [Incomplete events](trust/incomplete.md) - events that lack by or at
* [Malformed stale_after](trust/malformed_stale.md) - never fresh
* [Unknown status](status/unknown.md) - a status outside the vocabulary

# Computations

* [File-relative](computations/rel.md) - a bare path resolves from its own file
* [Root only](computations/rootonly.md) - a bare path that only the root holds
* [Inline](computations/inline.md) - the locator rule

# Links

* [Reference style](links/refstyle.md) - reference-style links are links
* [Spaced name](links/my%20concept.md) - reached by a percent-encoded target
* [Percent and friends](links/pct.md) - targets a consumer must read correctly
* [Wikilink](links/wiki.md) - not a link in OKF
* [Scalar tags](shape/tags.md) - one tag, never split
* [Byte order mark](shape/bom.md) - a file that starts with a UTF-8 BOM
