# ============================================================================
# OKF v0.3 trust, lifecycle, provenance and attested-computation semantics.
#
# Everything here reads frontmatter families the core already preserves
# verbatim and DERIVES meaning from them, which SPEC 11 asks consumers to do:
# "consumers SHOULD derive trust tiers and staleness only from the fields
# specified here". None of it changes `okf_validate()`, so the fixture-locked
# core stays identical across all five bindings -- these are R/Python only.
# ============================================================================

# SPEC 5.4: the lifecycle vocabulary is closed. A value outside it is NOT a
# lifecycle status and must not be guessed at -- producers reuse the key for
# their own vocabulary (`active`, `archived`, free prose). Since v0.3 the spec
# says what such a value means: it "is not `stable`", so the concept is not
# current. `status` therefore stays NA for it, `status_raw` keeps the value as
# written, and `is_current` is FALSE.
OKF_STATUS <- c("draft", "stable", "deprecated")
# What a filter to current knowledge keeps (SPEC 5.4). A draft is current: it is
# the live version, only unreviewed.
OKF_CURRENT_STATUS <- c("stable", "draft")

# SPEC 11.2: null, an empty string and an empty list mean an absent key. An
# empty MAPPING (`{}`, a named list of length 0) is not one of those.
.okf_blank <- function(x) {
  if (is.null(x)) return(TRUE)
  if (is.list(x)) return(length(x) == 0L && is.null(names(x)))
  length(x) == 0L || (length(x) == 1L && (is.na(x) || identical(as.character(x), "")))
}

# `.okfstatus` -- a producer's declaration of how its OWN status vocabulary maps
# onto the closed SPEC 5.4 lifecycle (the R_Files wiki: active/settled/open/
# archived on ~390 concepts). Kept beside the pages like `.okfignore`: one file
# at the bundle root, no cascade, `alias = spec` per line, `#` comments.
# `status_raw` always keeps the value as written. A bundle without the file
# reads exactly as before (2026-11-06).
OKF_STATUS_ALIAS_FILE <- ".okfstatus"

.okf_status_aliases <- function(root) {
  if (is.null(root) || !nzchar(root)) return(character(0))
  f <- file.path(root, OKF_STATUS_ALIAS_FILE)
  if (!file.exists(f)) return(character(0))
  out <- character(0)
  for (ln in readLines(f, warn = FALSE, encoding = "UTF-8")) {
    p <- trimws(ln)
    if (!nzchar(p) || startsWith(p, "#") || !grepl("=", p, fixed = TRUE)) next
    kv <- strsplit(p, "=", fixed = TRUE)[[1]]
    a <- trimws(kv[1]); v <- trimws(paste(kv[-1], collapse = "="))
    if (nzchar(a) && v %in% OKF_STATUS) out[a] <- v
  }
  out
}

.okf_status <- function(fm, aliases = character(0)) {
  s <- .s(fm[["status"]])
  if (is.na(s)) return(NA_character_)
  if (s %in% OKF_STATUS) return(s)
  if (length(aliases) && s %in% names(aliases)) return(unname(aliases[[s]]))
  NA_character_
}

# A v0.2 family key whose VALUE is not the v0.2 shape. Producer extensions
# reuse these names -- the R_Files wiki writes `status: active` and
# `sources: 3` (a count) -- so every family reader has to check the shape
# before indexing it. Returns a list of entry-maps, or an empty list, and
# never errors: `$` on an atomic vector is a hard error, not a warning, and
# one such concept would otherwise abort an ingest of the whole bundle.
.okf_maplist <- function(x) {
  if (is.null(x) || !is.list(x)) return(list())
  if (!is.null(x[["by"]]) || !is.null(x[["at"]]) || !is.null(x[["resource"]]) ||
      !is.null(x[["name"]])) return(list(x))     # a bare mapping is one entry
  Filter(is.list, x)
}

# True when the key is present but carries something other than the v0.2 shape.
.okf_family_misshaped <- function(x) {
  !is.null(x) && length(.okf_maplist(x)) == 0L
}

# SPEC 5.2: `verified` is a list of {by, at}; a single verifier MAY be written
# as a bare mapping, and a consumer MUST treat that as a one-element list.
.okf_verified <- function(fm) .okf_maplist(fm[["verified"]])

# Parse a SPEC 5 timestamp (NA when it is not one).
#
# v0.3 allows exactly two forms: an RFC 3339 date-time with an offset, and an
# RFC 3339 full-date, which means the start of that day in UTC. A date-time
# WITHOUT an offset has no defined instant and stays invalid.
#
# Reading a bare date as "no instant" (before 0.13.1) made such a concept
# silently never stale: the fixture's `stale_after: 2027-01-01` was still
# fresh at 2099.
RE_RFC3339 <- "^\\d{4}-\\d{2}-\\d{2}[Tt]\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?([Zz]|[+-]\\d{2}:?\\d{2})$"
.okf_instant <- function(x) {
  if (is.null(x) || is.list(x) || length(x) != 1L) return(as.POSIXct(NA))
  x <- as.character(x)
  if (is.na(x) || !nzchar(x)) return(as.POSIXct(NA))
  if (grepl("^\\d{4}-\\d{2}-\\d{2}$", x)) x <- paste0(x, "T00:00:00Z")
  if (!grepl(RE_RFC3339, x)) return(as.POSIXct(NA))
  y <- sub("Z$", "+0000", toupper(x))
  y <- sub("([+-][0-9]{2}):([0-9]{2})$", "\\1\\2", y)
  tryCatch(as.POSIXct(y, format = "%Y-%m-%dT%H:%M:%OS%z", tz = "UTC"),
           error = function(e) as.POSIXct(NA))
}

# Every SPEC 5 timestamp-valued key whose value is neither of the two forms
# v0.3 allows (a date-time with an offset, or a date), as a named character
# vector (key -> value). `generated.at` is checked only beside a legacy
# `timestamp`: alone it IS the concept timestamp, which okf_validate() already
# reports as `timestamp_not_iso8601`.
.okf_timestamps_not_instant <- function(fm) {
  if (!is.list(fm)) return(character())
  vals <- list(stale_after = fm[["stale_after"]])
  gen <- fm[["generated"]]
  if (!is.null(fm[["timestamp"]]) && is.list(gen)) vals[["generated.at"]] <- gen[["at"]]
  vs <- .okf_maplist(fm[["verified"]])
  for (i in seq_along(vs)) vals[[sprintf("verified[%d].at", i - 1L)]] <- vs[[i]][["at"]]
  uw <- fm[["usage_window"]]
  if (is.list(uw)) {
    vals[["usage_window.from"]] <- uw[["from"]]
    vals[["usage_window.to"]] <- uw[["to"]]
  }
  srcs <- fm[["sources"]]
  if (is.list(srcs) && is.null(names(srcs))) for (i in seq_along(srcs)) {
    s <- srcs[[i]]
    if (!is.list(s)) next
    vals[[sprintf("sources[%d].last_modified", i - 1L)]] <- s[["last_modified"]]
    suw <- s[["usage_window"]]
    if (is.list(suw)) {
      vals[[sprintf("sources[%d].usage_window.from", i - 1L)]] <- suw[["from"]]
      vals[[sprintf("sources[%d].usage_window.to", i - 1L)]] <- suw[["to"]]
    }
  }
  vals <- Filter(function(v) !.okf_blank(v), vals)
  out <- vapply(vals, .s, "")
  out[vapply(out, function(v) is.na(.okf_instant(v)), logical(1))]
}

# SPEC 5.2: "how recently" is the latest `at`. Compare parsed INSTANTS, not
# the strings: for one instant, an offset form sorts above a Z form lexically,
# so a string max can report the wrong verification as the most recent.
.okf_latest <- function(ats) {
  ats <- ats[!is.na(ats) & nzchar(ats)]
  if (!length(ats)) return(NA_character_)
  ts <- as.POSIXct(vapply(ats, function(a) as.numeric(.okf_instant(a)), 0),
                   origin = "1970-01-01", tz = "UTC")
  if (all(is.na(ts))) return(ats[length(ats)])
  ats[which.max(ts)]
}

# The verification events of a concept, split as SPEC 5.2 and 5.3 ask.
#
# An event needs both `by` and a parseable `at`; one without is ignored (and
# counted in `incomplete`). A valid event is CURRENT when its `at` is at or
# after `generated.at`, or when the concept records no generation time. Only
# current events give the trust tier: when an agent rewrites a concept after a
# human review, the human did not read the new text.
.okf_verified_events <- function(fm) {
  raw <- if (is.list(fm)) fm[["verified"]] else NULL
  none <- list(valid = list(), current = list(), incomplete = 0L)
  if (.okf_blank(raw)) return(none)
  entries <- if (is.list(raw) && is.null(names(raw))) raw
             else if (is.list(raw)) list(raw) else as.list(raw)
  ok <- vapply(entries, function(e) {
    if (!is.list(e)) return(FALSE)
    by <- e[["by"]]
    is.character(by) && length(by) == 1L && !is.na(by) && nzchar(by) &&
      !is.na(.okf_instant(e[["at"]]))
  }, logical(1))
  valid <- entries[ok]
  gen <- fm[["generated"]]
  gat <- if (is.list(gen)) gen[["at"]] else NULL
  if (.okf_blank(gat)) gat <- fm[["timestamp"]]      # v0.1 fallback (SPEC Appendix B)
  g_t <- .okf_instant(gat)
  cur <- if (is.na(g_t)) valid
         else Filter(function(e) .okf_instant(e[["at"]]) >= g_t, valid)
  list(valid = valid, current = cur, incomplete = sum(!ok))
}

#' Derive the OKF v0.3 trust and lifecycle state of every concept.
#'
#' Trust tiers follow SPEC 5.3: no *current* verification event is
#' `unverified`, current events by non-`human:` actors only is
#' `machine-confirmed`, and a current event by a `human:<id>` actor is
#' `human-reviewed`. An event is current when it is at or after `generated.at`,
#' so a review of an earlier text does not count. Staleness follows SPEC 5.5: a
#' concept is stale when `now >= stale_after`, an absolute instant, and a
#' `stale_after` that does not parse is never treated as fresh.
#'
#' @param rd A bundle as returned by [okf_read()].
#' @param now Reference time as an ISO-8601 string; defaults to the current UTC
#'   time. Supply it to keep a report reproducible.
#' @return A data.frame with one row per concept: `path`, `status` (`NA` when
#'   absent or outside the SPEC 5.4 vocabulary), `status_raw`, `stale_after`,
#'   `is_stale`, `trust_tier`, `verified_at` (the latest valid event),
#'   `verified_by`, `generated_by`, `n_verified` (valid events), `is_current`
#'   (the SPEC 5.4 filter to current knowledge: stable or draft, so neither
#'   deprecated nor a status outside the vocabulary), `superseded_by`,
#'   `stale_after_malformed` and `n_current` (events that count toward the tier).
#' @export
okf_trust <- function(rd, now = NULL) {
  ref <- if (is.null(now)) format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC") else now
  now_t <- .okf_instant(ref)
  aliases <- if (identical(rd$source_kind, "dir") || is.null(rd$source_kind))
    .okf_status_aliases(rd$root) else character(0)
  rows <- lapply(rd$concepts, function(c) {
    fm <- c$frontmatter
    ev <- .okf_verified_events(fm)
    bys <- vapply(ev$valid, function(v) v[["by"]], "")
    ats <- vapply(ev$valid, function(v) as.character(v[["at"]]), "")
    cur_by <- vapply(ev$current, function(v) v[["by"]], "")
    tier <- if (!length(ev$current)) "unverified"
            else if (any(startsWith(cur_by, "human:"))) "human-reviewed"
            else "machine-confirmed"
    sa_raw <- fm[["stale_after"]]
    sa <- if (.okf_blank(sa_raw)) NA_character_ else .s(sa_raw)
    sa_t <- .okf_instant(sa)
    malformed <- !is.na(sa) && is.na(sa_t)
    raw <- fm[["status"]]
    raw <- if (.okf_blank(raw)) NA_character_ else .s(raw)
    st <- .okf_status(fm, aliases)
    sup <- fm[["superseded_by"]]
    gen <- fm[["generated"]]
    data.frame(
      path = c$path,
      status = st,
      status_raw = raw,
      stale_after = sa,
      is_stale = malformed || (!is.na(sa_t) && !is.na(now_t) && now_t >= sa_t),
      trust_tier = tier,
      verified_at = .okf_latest(ats),
      verified_by = if (length(bys)) paste(bys, collapse = "; ") else NA_character_,
      generated_by = .s(if (is.list(gen)) gen[["by"]]),
      n_verified = length(ev$valid),
      is_current = is.na(raw) || (!is.na(st) && st %in% OKF_CURRENT_STATUS),
      superseded_by = if (is.character(sup) && length(sup) == 1L && !is.na(sup) && nzchar(sup))
        sup else NA_character_,
      stale_after_malformed = malformed,
      n_current = length(ev$current),
      stringsAsFactors = FALSE)
  })
  if (!length(rows)) return(data.frame(path = character(), status = character(),
    status_raw = character(), stale_after = character(), is_stale = logical(),
    trust_tier = character(), verified_at = character(), verified_by = character(),
    generated_by = character(), n_verified = integer(), is_current = logical(),
    superseded_by = character(), stale_after_malformed = logical(),
    n_current = integer()))
  do.call(rbind, rows)
}

# Markdown footnote definition labels in a body: `[^label]: text`.
.okf_footnote_labels <- function(body) {
  pat <- "(?m)^\\[\\^([^]]+)\\]:"
  m <- regmatches(body, gregexpr(pat, body, perl = TRUE))[[1]]
  if (!length(m)) return(character(0))
  sub("^\\[\\^(.*)\\]:$", "\\1", m)
}

#' Extract the `sources` provenance entries of a bundle (SPEC 5.1).
#'
#' One row per `sources[]` entry, with the per-source credibility signals kept
#' as authored -- the spec records signals and refuses to store a score, so this
#' does not compute one either. `cited` records whether the body attributes a
#' claim to the entry through a markdown footnote whose label is the entry's
#' `id`: the join key the spec defines, keyed rather than positional so that
#' reordering the list cannot silently misattribute.
#'
#' @param rd A bundle as returned by [okf_read()].
#' @return A data.frame with `path`, `idx`, `id`, `resource`, `title`, `author`,
#'   `usage_count`, `last_modified`, `is_scope`, `cited`.
#' @export
okf_sources <- function(rd) {
  rows <- list()
  for (c in rd$concepts) {
    ss <- .okf_maplist(c$frontmatter[["sources"]])
    if (!length(ss)) next
    labels <- .okf_footnote_labels(c$body)
    for (k in seq_along(ss)) {
      s <- ss[[k]]
      id <- .s(s[["id"]]); res <- .s(s[["resource"]])
      rows[[length(rows) + 1]] <- data.frame(
        path = c$path, idx = k, id = id, resource = res,
        title = .s(s[["title"]]), author = .s(s[["author"]]),
        usage_count = .s(s[["usage_count"]]), last_modified = .s(s[["last_modified"]]),
        is_scope = !is.na(res) && !.is_external(res) && .okf_is_scope(res),
        cited = !is.na(id) && id %in% labels,
        stringsAsFactors = FALSE)
    }
  }
  if (!length(rows)) return(data.frame(path = character(), idx = integer(),
    id = character(), resource = character(), title = character(),
    author = character(), usage_count = character(), last_modified = character(),
    is_scope = logical(), cited = logical()))
  do.call(rbind, rows)
}

# Regex constants for the Attested Computation readers. Defined once, as
# constants, because these patterns decide what counts as a sanctioned
# computation.
# An ATX heading: 1-6 `#`, a space, the text, an optional closing run of `#`.
RE_ATX           <- "^(#{1,6})[ \t]+(.*?)[ \t]*#*[ \t]*$"
RE_CFENCE        <- "^[ ]{0,3}(`{3,}|~{3,})(.*)$"
RE_WORD_END      <- "\\b"
RE_DOLLAR        <- "[$]"
RE_MUST_OPEN     <- "\\{\\{[[:space:]]*"
RE_MUST_CLOSE    <- "[[:space:]]*\\}\\}"
RE_WS_RUN        <- "[[:space:]]+"
NL               <- "\n"

#' Read the Attested Computation contracts in a bundle (SPEC 10).
#'
#' Reads and binds only -- nothing here executes or attests anything. The
#' computation is either an inline fenced block under a `# Computation` heading
#' (SPEC 10.3) or a file named by the `computation` path field; declaring both,
#' or neither, is a defect [okf_doctor()] reports.
#'
#' @param rd A bundle as returned by [okf_read()].
#' @param now Reference time passed through to [okf_trust()].
#' @return A data.frame with `path`, `title`, `runtime`, `computation_path`,
#'   `computation` (the text, from whichever form is present), `form`
#'   (`inline`/`file`/`none`/`both`), `n_parameters`, `parameters` (JSON),
#'   `executor`, `receipt` (JSON), `attester`, plus `status`, `stale_after`,
#'   `is_stale` and `trust_tier` from [okf_trust()], and `attestable`: SPEC 10.2
#'   and 10.3 say a value MUST NOT be shown as attested without a `runtime` and
#'   an attester, and that a computation which cannot be found makes the concept
#'   not attestable.
#' @export
okf_computations <- function(rd, now = NULL) {
  tr <- okf_trust(rd, now = now)
  targets <- if (is.null(rd$files)) rd$known else rd$files
  dirs <- if (is.null(rd$dirs)) character(0) else rd$dirs
  fb <- .okf_fb(rd)
  rows <- list()
  for (c in rd$concepts) {
    if (!identical(.s(c$type), "Attested Computation")) next
    fm <- c$frontmatter
    cp <- .s(fm[["computation"]])
    inline <- .okf_computation_fence(c$body)
    form <- if (!is.na(cp) && !is.na(inline)) "both"
            else if (!is.na(cp)) "file"
            else if (!is.na(inline)) "inline" else "none"
    txt <- if (form %in% c("file", "both")) {
      r <- okf_resolve_path(cp, c$path, targets, fb)
      if (!is.na(r$path))
        tryCatch(paste(readLines(file.path(rd$root, r$path), warn = FALSE), collapse = NL),
                 error = function(e) NA_character_)
      else NA_character_
    } else inline
    ps <- .okf_maplist(fm[["parameters"]])
    t <- tr[tr$path == c$path, , drop = FALSE]
    ex <- fm[["executor"]]; at <- fm[["attester"]]
    ares <- .s(if (is.list(at)) at[["resource"]])
    aok <- !is.na(ares) && nzchar(ares) && (.is_external(ares) ||
      !is.na(okf_resolve_path(ares, c$path, targets, fb, dirs)$path))
    rows[[length(rows) + 1]] <- data.frame(
      path = c$path, title = .s(c$title), runtime = .s(fm[["runtime"]]),
      computation_path = cp, computation = txt, form = form,
      n_parameters = length(ps),
      parameters = as.character(jsonlite::toJSON(ps, auto_unbox = TRUE)),
      executor = .s(if (is.list(ex)) ex[["resource"]]),
      receipt = as.character(jsonlite::toJSON(
        if (is.list(ex)) ex[["receipt"]] else NULL)),
      attester = ares,
      status = if (nrow(t)) t$status else NA_character_,
      stale_after = if (nrow(t)) t$stale_after else NA_character_,
      is_stale = if (nrow(t)) t$is_stale else NA,
      trust_tier = if (nrow(t)) t$trust_tier else NA_character_,
      attestable = !.okf_blank(fm[["runtime"]]) && aok && !is.na(txt),
      stringsAsFactors = FALSE)
  }
  if (!length(rows)) return(data.frame(path = character(), title = character(),
    runtime = character(), computation_path = character(), computation = character(),
    form = character(), n_parameters = integer(), parameters = character(),
    executor = character(), receipt = character(), attester = character(),
    status = character(), stale_after = character(), is_stale = logical(),
    trust_tier = character(), attestable = logical()))
  do.call(rbind, rows)
}

# The inline computation of an Attested Computation (SPEC 10.3): the first
# fenced code block in the section headed `Computation`, at any ATX heading
# level. The section ends at the next heading of the same or a higher level.
# Returns the fence CONTENTS, or NA when the section or a closed fence is
# absent. Headings inside a fenced block are not headings.
.okf_computation_fence <- function(body) {
  if (!length(body) || is.na(body) || !nzchar(body)) return(NA_character_)
  lines <- strsplit(body, NL, fixed = TRUE)[[1]]
  n <- length(lines)
  fence_of <- function(ln) {
    m <- regmatches(ln, regexec(RE_CFENCE, ln))[[1]]
    if (length(m) != 3L) return(NULL)
    list(ch = substr(m[2], 1, 1), len = nchar(m[2]), rest = m[3])
  }
  level <- NA_integer_; open_ch <- ""; open_len <- 0L; i <- 1L
  while (i <= n) {
    f <- fence_of(lines[i])
    if (nzchar(open_ch)) {
      if (!is.null(f) && f$ch == open_ch && f$len >= open_len && !nzchar(trimws(f$rest))) {
        open_ch <- ""; open_len <- 0L
      }
      i <- i + 1L; next
    }
    if (!is.null(f)) {
      if (!is.na(level)) {
        j <- i + 1L
        while (j <= n) {
          g <- fence_of(lines[j])
          if (!is.null(g) && g$ch == f$ch && g$len >= f$len && !nzchar(trimws(g$rest))) {
            if (j - i < 2L) return("")
            return(paste(lines[(i + 1L):(j - 1L)], collapse = NL))
          }
          j <- j + 1L
        }
        return(NA_character_)
      }
      open_ch <- f$ch; open_len <- f$len; i <- i + 1L; next
    }
    h <- regmatches(lines[i], regexec(RE_ATX, lines[i], perl = TRUE))[[1]]
    if (length(h) == 3L) {
      depth <- nchar(h[2])
      if (!is.na(level) && depth <= level) return(NA_character_)
      if (is.na(level) && tolower(trimws(h[3])) == "computation") level <- depth
    }
    i <- i + 1L
  }
  NA_character_
}

#' Bind parameter values into an Attested Computation, deterministically.
#'
#' The agent supplies *values* for the declared `parameters` and MUST NOT author
#' or edit the computation (SPEC 10.3). Binding the computation with those
#' values into the executable artifact is the consumer's job, and the attester
#' independently re-derives the same binding to compare against what actually
#' ran. Shipping that derivation here -- in the deterministic layer, with no
#' execution -- is what lets an attester be three lines: bind, canonicalise,
#' compare.
#'
#' Substitution is textual and runtime-agnostic: every occurrence of `@name`,
#' `$name` or `\{\{name\}\}` becomes the supplied value. An undeclared parameter
#' name and a missing required parameter are both errors, because a silent
#' partial binding is exactly the failure attestation exists to catch.
#'
#' @param contract One row of [okf_computations()].
#' @param params Named list of parameter values.
#' @return A list with `artifact` (the bound text), `canonical`, and `hash`
#'   (sha1 of the canonical form).
#' @export
okf_bind <- function(contract, params = list()) {
  if (is.data.frame(contract)) {
    if (nrow(contract) != 1L) stop("okf_bind() takes exactly one contract row")
    contract <- as.list(contract)
  }
  txt <- contract$computation
  if (is.null(txt) || is.na(txt)) stop("contract has no computation text")
  decl <- jsonlite::fromJSON(contract$parameters, simplifyDataFrame = FALSE)
  if (is.null(decl)) decl <- list()
  names_decl <- vapply(decl, function(p) as.character(p$name)[1], "")
  unknown <- setdiff(names(params), names_decl)
  if (length(unknown))
    stop("parameter(s) not declared by the contract: ", paste(unknown, collapse = ", "))
  for (p in decl) {
    req <- isTRUE(p$required) || identical(p$required, "true")
    if (req && !(p$name %in% names(params)))
      stop("required parameter missing: ", p$name)
  }
  for (nm in names_decl) {
    if (!(nm %in% names(params))) next
    v <- as.character(params[[nm]])[1]
    txt <- gsub(paste0("@", nm, RE_WORD_END), v, txt)
    txt <- gsub(paste0(RE_DOLLAR, nm, RE_WORD_END), v, txt)
    txt <- gsub(paste0(RE_MUST_OPEN, nm, RE_MUST_CLOSE), v, txt)
  }
  canon <- okf_canonicalize(txt)
  list(artifact = txt, canonical = canon,
       hash = digest::digest(canon, algo = "sha1", serialize = FALSE))
}

#' Canonicalize a computation artifact for comparison.
#'
#' Collapses runs of whitespace, trims each line and drops blank lines, so a
#' re-derived binding and a receipt's recorded artifact compare equal despite
#' formatting. Deliberately conservative: it does NOT touch case, comments or
#' token order, because a consumer that normalises too much stops detecting the
#' rewrite it exists to detect.
#'
#' @param txt Computation text.
#' @return The canonical form.
#' @export
okf_canonicalize <- function(txt) {
  lines <- strsplit(txt, NL, fixed = TRUE)[[1]]
  lines <- trimws(gsub(RE_WS_RUN, " ", lines))
  paste(lines[nzchar(lines)], collapse = NL)
}
