# ============================================================================
# okf -- Open Knowledge Format ingestion (R reference binding)
#
# Reads an OKF v0.3 bundle (a directory of markdown files with YAML
# frontmatter), validates conformance permissively, builds the concept graph,
# and loads everything into a portable DuckDB catalog (schema/catalog.sql).
#
# Public API:
#   okf_read(root)             -> in-memory bundle (concepts + raw links)
#   okf_validate(rd)           -> data.frame of conformance findings
#   okf_links(rd)              -> data.frame of resolved/broken graph edges
#   okf_ingest(root, db_path)  -> writes the DuckDB catalog; returns {con, summary}
#   okf_concepts/okf_graph_df/okf_search(con, ...) -> query helpers
# ============================================================================

# Dependencies are declared in DESCRIPTION (Imports) and accessed via `::`
# throughout, so this file is both a clean package source and directly
# `source()`-able for development. (Requires yaml, DBI, duckdb, digest,
# jsonlite installed; httr2 only for the default Ollama embedder.)

OKF_RESERVED <- c("index.md", "log.md")

# `.okfignore` -- a producer's declaration that some `.md` files in its tree are
# not concept documents.
#
# SPEC 3.1 reserves exactly two filenames and then says "All other `.md` files
# are concept documents", which leaves a bundle no way to say that its README,
# its `schema.md`, or a vendored deployment doc was never a concept. Every one
# of them fails the hard `type:` rule, so a conformant bundle is unreachable for
# any repository that is also a repository -- 46 such files across this estate's
# 26 bundles. The alternative "fix" is to put `type: Doc` on a README, which is
# a lie told to a validator.
#
# An ignored file leaves the CONCEPT set and stays in the FILE set, so it is
# exactly what it always was: an ordinary file in the tree. A reference to it
# then resolves as `non_concept_target` (info, SPEC 6.2/6.3) instead of as a
# broken link, and nothing about the catalog schema changes.
OKF_IGNORE_FILE <- ".okfignore"

# Characters escaped to stay literal in every one of the five bindings' regex
# engines. Everything else -- `/`, `-`, `_`, alphanumerics, any non-ASCII --
# passes through UNESCAPED, because Rust's regex crate rejects an unrecognized
# escape (`\/` is an error there, not a literal slash) where PCRE and
# std::regex accept it. Escaping only the true metacharacters is the one rule
# all five agree on.
.OKF_GLOB_META <- c(".", "\\", "+", "*", "?", "(", ")", "[", "]", "{", "}",
                    "^", "$", "|")

# Translate one `.okfignore` pattern into a fully anchored regex.
#
# The grammar is a deliberately small, completely specified subset of gitignore.
# Five independent implementations have to agree on it exactly, and gitignore's
# per-directory cascade and its negation corners are precisely where independent
# implementations drift -- so there is ONE `.okfignore`, at the bundle root, and
# no cascade.
.okf_glob_rx <- function(g) {
  out <- ""; i <- 1L; n <- nchar(g)
  while (i <= n) {
    ch <- substr(g, i, i)
    if (ch == "*" && i < n && substr(g, i + 1L, i + 1L) == "*") {
      # `/**/` matches a single `/` as well as any run of directories, so
      # `a/**/b` matches `a/b`. Without this the pattern everyone writes first
      # silently matches nothing at the one depth they meant.
      if (i > 1L && substr(g, i - 1L, i - 1L) == "/" &&
          i + 2L <= n && substr(g, i + 2L, i + 2L) == "/") {
        out <- paste0(substr(out, 1L, nchar(out) - 1L), "(?:/.*)?/")
        i <- i + 3L
      } else {
        out <- paste0(out, ".*"); i <- i + 2L
      }
    } else if (ch == "*") {
      out <- paste0(out, "[^/]*"); i <- i + 1L
    } else if (ch == "?") {
      out <- paste0(out, "[^/]"); i <- i + 1L
    } else {
      out <- paste0(out, if (ch %in% .OKF_GLOB_META) paste0("\\", ch) else ch)
      i <- i + 1L
    }
  }
  paste0("^", out, "$")
}

# Parse a bundle's `.okfignore` into match rules. Empty list when absent, which
# is what makes this a pure addition: a bundle without the file reads exactly as
# it did before.
.okf_ignore_rules <- function(root) {
  f <- file.path(root, OKF_IGNORE_FILE)
  if (!file.exists(f)) return(list())
  lines <- readLines(f, warn = FALSE, encoding = "UTF-8")
  rules <- list()
  for (ln in lines) {
    p <- trimws(ln)
    if (!nzchar(p) || startsWith(p, "#")) next
    neg <- startsWith(p, "!")
    if (neg) p <- trimws(substring(p, 2L))
    if (!nzchar(p)) next
    dir_only <- endsWith(p, "/")
    if (dir_only) p <- substr(p, 1L, nchar(p) - 1L)
    if (!nzchar(p)) next
    rules[[length(rules) + 1L]] <- list(rx = .okf_glob_rx(p), neg = neg,
      dir_only = dir_only, anchored = grepl("/", p, fixed = TRUE))
  }
  rules
}

# TRUE when `path` (bundle-relative, forward slashes) is ignored. The LAST
# matching rule decides, so a `!` line can re-include a file an earlier pattern
# swept up.
.okf_is_ignored <- function(path, rules) {
  if (!length(rules)) return(FALSE)
  # SPEC 3.1 reserves these two. A bundle that could ignore its own index would
  # lose its `okf_version` and its directory listing, so they are never
  # ignorable: an ignore file cannot un-structure the bundle.
  if (basename(path) %in% OKF_RESERVED) return(FALSE)
  parts <- strsplit(path, "/", fixed = TRUE)[[1]]
  dirs  <- if (length(parts) > 1L) parts[-length(parts)] else character(0)
  pref  <- if (length(dirs))
    vapply(seq_along(dirs), function(k) paste(dirs[1:k], collapse = "/"),
           character(1)) else character(0)
  out <- FALSE
  for (r in rules) {
    subj <- if (r$dir_only) { if (r$anchored) pref else dirs
            } else { if (r$anchored) path else basename(path) }
    if (length(subj) && any(grepl(r$rx, subj, perl = TRUE))) out <- !r$neg
  }
  out
}

#' Which `.md` files in a bundle its `.okfignore` excludes.
#'
#' Reports what the ignore file is doing, so an over-broad pattern cannot
#' quietly shrink a bundle: an ignored file produces no findings at all, which
#' is indistinguishable from a clean one unless something counts it.
#'
#' @param root Path to the bundle directory.
#' @return Character vector of bundle-relative paths, possibly empty.
#' @export
okf_ignored <- function(root) {
  root  <- normalizePath(root, winslash = "/", mustWork = TRUE)
  rules <- .okf_ignore_rules(root)
  if (!length(rules)) return(character(0))
  rels <- list.files(root, pattern = "\\.md$", recursive = TRUE)
  sort(unname(rels[vapply(rels, .okf_is_ignored, logical(1), rules = rules,
                          USE.NAMES = FALSE)]), method = "radix")
}
`%||%` <- function(a, b) if (is.null(a)) b else a
.s <- function(x) if (is.null(x) || length(x) == 0) NA_character_ else as.character(x)[1]

# Mirror of schema/catalog.sql (kept in sync; that file is canonical).
OKF_SCHEMA <- "
CREATE TABLE IF NOT EXISTS okf_bundle (bundle_id TEXT PRIMARY KEY, root TEXT,
  okf_version TEXT, source_kind TEXT, ingested_at TEXT, n_concepts INTEGER,
  n_conformant INTEGER, conformant BOOLEAN,
  title TEXT, description TEXT, license TEXT);
CREATE TABLE IF NOT EXISTS okf_concept (bundle_id TEXT, path TEXT, reserved BOOLEAN,
  type TEXT, title TEXT, description TEXT, resource TEXT, tags TEXT, timestamp TEXT,
  body TEXT, frontmatter TEXT, parse_error TEXT, content_hash TEXT,
  status TEXT, status_raw TEXT, stale_after TEXT, trust_tier TEXT,
  verified_at TEXT, verified_by TEXT, generated_by TEXT,
  PRIMARY KEY (bundle_id, path));
CREATE TABLE IF NOT EXISTS okf_source (bundle_id TEXT, path TEXT, idx INTEGER,
  id TEXT, resource TEXT, title TEXT, author TEXT, usage_count TEXT,
  last_modified TEXT, is_scope BOOLEAN, cited BOOLEAN);
CREATE TABLE IF NOT EXISTS okf_computation (bundle_id TEXT, path TEXT, runtime TEXT,
  form TEXT, computation_path TEXT, computation TEXT, n_parameters INTEGER,
  parameters TEXT, executor TEXT, receipt TEXT, attester TEXT);
CREATE TABLE IF NOT EXISTS okf_link (bundle_id TEXT, src_path TEXT, dst_raw TEXT,
  dst_path TEXT, resolved BOOLEAN, kind TEXT, target TEXT);
CREATE TABLE IF NOT EXISTS okf_validation (bundle_id TEXT, path TEXT, severity TEXT,
  rule TEXT, message TEXT);
CREATE TABLE IF NOT EXISTS okf_chunk (bundle_id TEXT, path TEXT, chunk_id INTEGER,
  text TEXT, embedding FLOAT[], content_hash TEXT);
"

#' Parse the YAML frontmatter and body of a single OKF concept file.
#'
#' @param path Path to a markdown file.
#' @return A list with `meta` (parsed frontmatter, or `NULL`), `body`, and
#'   `err` (`NA` on success, else `"no_frontmatter"`, `"unclosed_frontmatter"`,
#'   `"duplicate_key"` or `"yaml_parse_error"`).
#' @export
okf_parse_file <- function(path) {
  raw <- readLines(path, warn = FALSE, encoding = "UTF-8")
  # One file that is not valid UTF-8 must not stop the read of a whole bundle,
  # and R's regex functions warn or fail on an invalid string. Each bad byte
  # becomes U+FFFD, which is what the other bindings read too.
  bad <- !validUTF8(raw)
  if (any(bad)) raw[bad] <- iconv(raw[bad], "UTF-8", "UTF-8", sub = "\ufffd")
  # A UTF-8 byte order mark is not content. Left in, it hides the opening
  # `---`, so a file with real frontmatter reads as having none.
  if (length(raw))
    raw[1] <- tryCatch(sub("^\ufeff", "", raw[1]), error = function(e) raw[1])
  txt <- paste(raw, collapse = "\n")
  i <- 1L; while (i <= length(raw) && !nzchar(trimws(raw[i]))) i <- i + 1L
  if (i > length(raw) || !grepl("^---\\s*$", raw[i]))
    return(list(meta = NULL, body = txt, err = "no_frontmatter"))
  fences <- which(grepl("^---\\s*$", raw))
  open  <- fences[fences >= i][1]
  close <- fences[fences > open][1]
  if (is.na(close)) return(list(meta = NULL, body = txt, err = "unclosed_frontmatter"))
  fm   <- if (close - open > 1L) paste(raw[(open + 1):(close - 1)], collapse = "\n") else ""
  body <- if (close < length(raw)) paste(raw[(close + 1):length(raw)], collapse = "\n") else ""
  # SPEC 4: "Producers MUST NOT write duplicate keys. Consumers MAY reject".
  # R's yaml raises on one, PyYAML keeps the last value, rapidyaml keeps both:
  # rejecting is the only reading five parsers can share.
  err <- NA_character_
  meta <- tryCatch(yaml::yaml.load(fm, handlers = OKF_YAML_HANDLERS),
                   error = function(e) {
                     err <<- if (grepl("Duplicate map key", conditionMessage(e), fixed = TRUE))
                       "duplicate_key" else "yaml_parse_error"
                     NULL
                   })
  if (!is.na(err)) return(list(meta = NULL, body = body, err = err))
  # An empty block (an opening `---` directly followed by the closing one) is an
  # empty mapping: no type, so not a concept, and no error.
  if (is.null(meta)) meta <- structure(list(), names = character(0))
  # SPEC 11.1: the block has to be a MAPPING. A sequence or a bare scalar parses
  # as YAML and is still not frontmatter.
  if (!is.list(meta) || (length(meta) && is.null(names(meta))))
    return(list(meta = NULL, body = body, err = "yaml_parse_error"))
  list(meta = meta, body = body, err = NA_character_)
}

# YAML 1.2 core-schema booleans, for cross-binding agreement.
#
# R's yaml package implements YAML *1.1*, where `y`, `Y`, `yes`, `n`, `N`, `no`,
# `on` and `off` are all booleans. YAML 1.2 dropped them, and the Rust
# (yaml-rust2), C++ (rapidyaml) and MATLAB bindings are 1.2 or raw-text. So the
# same frontmatter meant different things in different bindings: `name: n` read
# as FALSE here, "n" in Rust, and PyYAML disagreed with both on some spellings.
# A parameter named `n` is entirely ordinary, and once its name is a logical it
# can never be bound.
#
# The handlers receive the scalar's SOURCE TEXT, so only `true`/`false` (and
# their case variants) become logical and everything else stays the string the
# author wrote. Locked cross-binding by the `yaml_scalars` fixture.
# Integers that do not fit R's 32-bit `integer` become doubles, not NA.
#
# R's yaml parses a bare integer as an R `integer`, so a frontmatter value of
# 835118974644 -- a real one, a `sha1:` in a harbinger_wiki note -- came back as
# NA with a warning, while Python and Rust returned the number. Same family as
# the YAML 1.1 booleans above: a scalar that means different things in different
# bindings, and here it is outright data loss rather than a type quibble.
#
# A double is the right landing place rather than the source text, because the
# catalog's `frontmatter` JSON is the cross-binding contract: a double
# serializes as 835118974644 and matches Python and Rust, whereas a string
# would serialize quoted and break the parity it is meant to restore. Doubles
# are exact to 2^53 (~9.0e15), which is far beyond any plausible frontmatter
# value; past that a value would round, and nothing in OKF asks for one.
OKF_YAML_HANDLERS <- list(
  `bool#yes` = function(x) if (x %in% c("true", "True", "TRUE")) TRUE else x,
  `bool#no`  = function(x) if (x %in% c("false", "False", "FALSE")) FALSE else x,
  int = function(x) {
    n <- suppressWarnings(as.integer(x))
    if (is.na(n)) as.numeric(x) else n
  }
)

# Lowercase A-Z only. Unicode case folding differs between the five bindings'
# standard libraries; ASCII folding is the part they share.
.okf_ascii_lower <- function(x) chartr("ABCDEFGHIJKLMNOPQRSTUVWXYZ",
                                       "abcdefghijklmnopqrstuvwxyz", x)
.okf_label <- function(x)
  .okf_ascii_lower(trimws(gsub("[ \t\n]+", " ", x), whitespace = "[ ]"))

#' Extract markdown link targets from a concept body (SPEC 6.1).
#'
#' Fenced code is masked first. Inline `[text](target)` links come first, in
#' document order, then reference-style links in definition order. A
#' reference-style link is counted once per *definition* that the body uses,
#' not once per use: `[text][label]`, `[label][]` and `[label]` all point at
#' the one `[label]: target` line. A definition is used when `[label]` occurs
#' anywhere outside the definition lines, labels compared case-insensitively
#' (ASCII) with whitespace collapsed. The first definition of a label wins. A
#' label that starts with `^` is a footnote, not a link.
#'
#' @param body Concept body text.
#' @return Character vector of raw link targets (as written).
#' @export
okf_extract_links <- function(body) {
  body <- .okf_mask_fences(body)
  if (!length(body) || is.na(body) || !nzchar(body)) return(character(0))
  regs <- regmatches(body, gregexpr("\\]\\(\\s*([^)\\s]+)", body, perl = TRUE))[[1]]
  out <- if (length(regs)) sub("^\\]\\(\\s*", "", regs) else character(0)
  lines <- strsplit(body, "\n", fixed = TRUE)[[1]]
  if (!length(lines) || !any(grepl("]:", lines, fixed = TRUE))) return(out)
  m <- regmatches(lines, regexec("^ {0,3}\\[([^\\]^][^\\]]*)\\]:[ \\t]*<?([^\\s<>]+)>?",
                                 lines, perl = TRUE))
  isdef <- lengths(m) == 3L
  if (!any(isdef)) return(out)
  labs <- character(0); tgts <- character(0)
  for (k in which(isdef)) {
    lab <- .okf_label(m[[k]][2])
    if (!nzchar(lab) || lab %in% labs) next          # the first definition wins
    labs <- c(labs, lab); tgts <- c(tgts, m[[k]][3])
  }
  hay <- .okf_ascii_lower(gsub("[ \t\n]+", " ", paste(lines[!isdef], collapse = "\n")))
  used <- vapply(labs, function(l) grepl(paste0("[", l, "]"), hay, fixed = TRUE), logical(1))
  c(out, tgts[used])
}

# Blank out fenced code blocks before extracting references.
#
# Markdown does not linkify fenced content, so neither should we -- but this
# only became consequential with SPEC 10, which makes code in the body the
# NORMAL case for an Attested Computation. Measured on a real `runtime: r`
# bundle: R's `flat[[paste0("knock_on_", src)]]` indexing syntax is literally
# `[[...]]`, so three phantom wikilinks were extracted from one computation.
# Phantom BROKEN links are only noise; the real hazard is a `[[name]]` in code
# that happens to match a concept, which becomes a silently false edge in the
# graph -- the same class of wrong-provenance error the frontmatter-edge work
# existed to fix.
#
# Fenced blocks only. Indented (4-space) blocks are deliberately NOT masked:
# that indentation is also ordinary nested-list continuation, where links are
# real. Inline code spans are likewise left alone.
#
# A simplified CommonMark rule, chosen so five bindings can implement it
# identically: a line of >=3 backticks or tildes (indented up to 3 spaces)
# opens; a line of >=N of the SAME character with nothing else on it closes.
# An unclosed fence masks to the end of the body.
.okf_mask_fences <- function(body) {
  if (!length(body) || !nzchar(body)) return(body)
  lines <- strsplit(body, "\n", fixed = TRUE)[[1]]
  open_ch <- ""; open_len <- 0L
  for (i in seq_along(lines)) {
    m <- regmatches(lines[i], regexec("^[ ]{0,3}(`{3,}|~{3,})(.*)$", lines[i]))[[1]]
    if (length(m) == 3L) {
      ch <- substr(m[2], 1, 1); len <- nchar(m[2])
      if (!nzchar(open_ch)) {
        open_ch <- ch; open_len <- len; lines[i] <- ""; next
      } else if (ch == open_ch && len >= open_len && !nzchar(trimws(m[3]))) {
        open_ch <- ""; open_len <- 0L; lines[i] <- ""; next
      }
    }
    if (nzchar(open_ch)) lines[i] <- ""
  }
  paste(lines, collapse = "\n")
}

#' Extract `[[wikilink]]` targets from a concept body.
#'
#' Supports `[[target]]` and `[[target|display]]`; strips the display text and
#' any `#anchor`, returning the reference as written. These are resolved by
#' name (id / alias / title / filename-stem) rather than by path -- see
#' [okf_links()] -- so they work with Obsidian/Logseq/Foam-style vaults and stay
#' valid across file renames.
#'
#' @param body Concept body text.
#' @return Character vector of raw wikilink references (as written).
#' @export
okf_extract_wikilinks <- function(body) {
  body <- .okf_mask_fences(body)
  m <- regmatches(body, gregexpr("\\[\\[([^]]+)\\]\\]", body, perl = TRUE))[[1]]
  if (!length(m)) return(character(0))
  inner <- sub("^\\[\\[(.*)\\]\\]$", "\\1", m)
  unname(vapply(inner, function(s) trimws(strsplit(s, "|", fixed = TRUE)[[1]][1]), ""))
}

# Normalise a bundle-relative path. Returns NA when `..` climbs out of the
# bundle root: SPEC 6 calls such a target external, and a consumer must not
# read it from the local file system.
.okf_norm <- function(p) {
  parts <- strsplit(gsub("\\\\", "/", p), "/", fixed = TRUE)[[1]]
  out <- character(0)
  for (s in parts) {
    if (s == "" || s == ".") next
    if (s == "..") {
      if (!length(out)) return(NA_character_)
      out <- out[-length(out)]; next
    }
    out <- c(out, s)
  }
  paste(out, collapse = "/")
}

# Percent-decode a URI reference (SPEC 6: targets are RFC 3986 references, so
# `my%20concept.md` names the file `my concept.md`). The decoded bytes are read
# as UTF-8; a `%` not followed by two hex digits is left as written.
.okf_unquote <- function(t) {
  if (is.na(t) || !grepl("%", t, fixed = TRUE)) return(t)
  b <- as.integer(charToRaw(enc2utf8(t)))
  hex <- function(v) (v >= 48L & v <= 57L) | (v >= 65L & v <= 70L) | (v >= 97L & v <= 102L)
  val <- function(v) if (v <= 57L) v - 48L else if (v <= 70L) v - 55L else v - 87L
  out <- integer(0); i <- 1L; n <- length(b)
  while (i <= n) {
    if (b[i] == 37L && i + 2L <= n && hex(b[i + 1L]) && hex(b[i + 2L])) {
      out <- c(out, val(b[i + 1L]) * 16L + val(b[i + 2L])); i <- i + 3L
    } else { out <- c(out, b[i]); i <- i + 1L }
  }
  if (any(out == 0L)) return(t)                      # %00 cannot be part of a path
  x <- rawToChar(as.raw(out)); Encoding(x) <- "UTF-8"
  x
}

# Where a link target or a path field value points, by the one rule of SPEC 6:
# a leading `/` resolves from the bundle root, anything else from the directory
# of the file that contains it. `state` is "self" for a bare `#fragment`,
# "external" when the value leaves the bundle root, otherwise "path" with the
# normalised bundle-relative path ("" is the bundle root itself).
.okf_target_path <- function(raw, src_rel) {
  t <- .okf_unquote(sub("#.*$", "", raw))
  if (!nzchar(t)) return(list(path = NA_character_, state = "self"))
  cand <- if (startsWith(t, "/")) substring(t, 2L)
          else { d <- dirname(src_rel); if (d == ".") t else paste0(d, "/", t) }
  p <- .okf_norm(cand)
  if (is.na(p)) return(list(path = NA_character_, state = "external"))
  list(path = p, state = "path")
}

.okf_classify <- function(path, known, files, dirs) {
  if (path %in% known) "concept"
  else if (path %in% files) "file"
  else if (!nzchar(path) || path %in% dirs) "dir"
  else "missing"
}

# Every directory that holds a file. A link to one is valid (SPEC 6.1).
.okf_dirs <- function(files) {
  d <- unique(dirname(files)); d <- d[d != "."]
  out <- character(0)
  while (length(d)) { out <- c(out, d); d <- unique(dirname(d)); d <- d[d != "." & !(d %in% out)] }
  unique(out)
}

# SPEC 6.2 / 12.1: a bundle that declares `okf_version` 0.2 or earlier, or no
# version, may have a bare path field resolved from the bundle root. A bundle
# that declares 0.3 or later may not. Reads the leading `<major>` or
# `<major>.<minor>` digits, so `0.3.1` and `1.0-rc1` are 0.3 and 1.0. A missing
# minor counts as 0. A value that does not start with a digit counts as
# undeclared.
.okf_root_fallback <- function(v) {
  if (is.null(v) || length(v) != 1L || is.na(v)) return(TRUE)
  m <- regmatches(trimws(as.character(v)),
                  regexec("^([0-9]+)(?:\\.([0-9]+))?", trimws(as.character(v)), perl = TRUE))[[1]]
  if (!length(m)) return(TRUE)
  mj <- as.numeric(m[2]); mn <- if (nzchar(m[3])) as.numeric(m[3]) else 0
  mj == 0 && mn <= 2
}
.okf_fb <- function(rd) {
  if (is.null(rd$root_fallback)) .okf_root_fallback(rd$okf_version) else isTRUE(rd$root_fallback)
}

#' Resolve a markdown link target to a bundle-relative concept path.
#'
#' @param raw Raw link target.
#' @param src_rel Bundle-relative path of the linking concept.
#' @param known Character vector of all known concept paths in the bundle.
#' @return The resolved bundle-relative path, or `NA` if it does not resolve.
#' @export
okf_resolve_link <- function(raw, src_rel, known) {
  tp <- .okf_target_path(raw, src_rel)
  if (tp$state == "path" && tp$path %in% known) tp$path else NA_character_
}

# SPEC 5: a timestamp is an RFC 3339 date-time with an explicit offset, or a
# date (v0.3), which means the start of that day in UTC. A bare local datetime
# still fails: the explicit offset is the point of the rule.
.okf_is_iso8601 <- function(x) grepl("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?(Z|[+-]\\d{2}:?\\d{2})$", x)
.okf_ts_ok <- function(x) .okf_is_iso8601(x) | grepl("^\\d{4}-\\d{2}-\\d{2}$", x)

.is_external <- function(raw) {
  t <- sub("#.*$", "", raw)
  grepl("^[a-zA-Z][a-zA-Z0-9+.-]*:", t) || startsWith(t, "//")
}

# Name index for wikilink resolution: lowercased id / alias / title / filename-
# stem -> path. Keys that map to more than one concept are AMBIGUOUS and dropped
# (a wikilink to an ambiguous name resolves to nothing rather than guessing --
# deterministic). The id/alias/title precedence is applied at resolution time.
.okf_wiki_index <- function(concepts) {
  maps <- list(id = list(), alias = list(), title = list(), stem = list())
  amb  <- list(id = character(0), alias = character(0), title = character(0), stem = character(0))
  add <- function(kind, key, path) {
    key <- tolower(trimws(key)); if (!nzchar(key)) return(invisible())
    cur <- maps[[kind]][[key]]
    if (!is.null(cur) && cur != path) amb[[kind]] <<- c(amb[[kind]], key)
    maps[[kind]][[key]] <<- path
  }
  for (c in concepts) {
    id <- .s(c$frontmatter$id); if (!is.na(id)) add("id", id, c$path)
    if (!is.na(.s(c$title))) add("title", c$title, c$path)
    for (a in as.character(c$frontmatter$aliases)) add("alias", a, c$path)
    add("stem", sub("\\.md$", "", basename(c$path)), c$path)
  }
  for (kind in names(maps)) for (k in unique(amb[[kind]])) maps[[kind]][[k]] <- NULL
  maps
}

# Resolve a wikilink reference to a path: explicit path/stem first, then by
# id -> alias -> title -> stem (case-insensitive). NA if unresolved.
.okf_resolve_wiki <- function(ref, idx, known) {
  ref <- trimws(sub("#.*$", "", ref)); if (!nzchar(ref)) return(NA_character_)
  if (ref %in% known) return(ref)
  cand <- if (grepl("\\.md$", ref)) ref else paste0(ref, ".md")
  if (cand %in% known) return(cand)
  lref <- tolower(ref)
  for (kind in c("id", "alias", "title", "stem")) {
    v <- idx[[kind]][[lref]]; if (!is.null(v)) return(v)
  }
  NA_character_
}

#' Read an OKF bundle from a directory into an in-memory representation.
#'
#' A `.md` file is a concept when it is not reserved (`index.md`, `log.md`), is
#' not excluded by `.okfignore`, and has frontmatter with a non-empty `type`
#' (SPEC 3.2). A file with no frontmatter or no `type` is skipped: it stays in
#' the file set, so a link to it still resolves, and it is reported as
#' `not_a_concept`, never as an error.
#'
#' @param root Path to the bundle directory.
#' @param bundle_id Optional stable id; defaults to a hash of the root path.
#' @param source_kind How the bundle was obtained (e.g. `"dir"`).
#' @param untyped What to do with a `.md` file that has no frontmatter or no
#'   non-empty `type`. `"skip"` (the default) is OKF: the file is not a concept.
#'   `"keep"` reads it as a concept anyway, with no type -- an okf extension for
#'   a notes vault or any directory of markdown that was never written as OKF,
#'   where `"skip"` would leave nothing to read. Each kept file is reported as
#'   `untyped_concept`.
#' @return A list with `bundle_id`, `root`, `okf_version`, `source_kind`,
#'   `concepts` (parsed per-file records), `known` (all concept paths), `files`
#'   (every file in the tree), `dirs`, `ignored`, `not_concepts`, the SPEC 8.1
#'   bundle metadata `title` / `description` / `license`, and `root_fallback`
#'   (whether the declared version still allows the v0.2 path fallback).
#' @export
okf_read <- function(root, bundle_id = NULL, source_kind = "dir",
                     untyped = c("skip", "keep")) {
  untyped <- match.arg(untyped)
  root  <- normalizePath(root, winslash = "/", mustWork = TRUE)
  files <- list.files(root, pattern = "\\.md$", recursive = TRUE, full.names = TRUE)
  rel_of <- function(f) {
    f <- normalizePath(f, winslash = "/")
    sub("^/", "", substr(f, nchar(root) + 1L, nchar(f)))  # root is a clean prefix
  }
  # Every file in the tree, not only concepts: SPEC 6.2 path fields and SPEC 6.3
  # `references/` routinely point at non-markdown artifacts (an attester .py, a
  # computation .sql). Those are real targets, not broken links.
  all_files <- list.files(root, recursive = TRUE)
  # `.okfignore` drops files from the CONCEPT set only; they remain in
  # `all_files`, so a reference to one still resolves -- as a non-concept file.
  ignore_rules <- .okf_ignore_rules(root)
  ignored <- character(0)
  if (length(ignore_rules)) {
    rels <- vapply(files, rel_of, character(1), USE.NAMES = FALSE)
    drop <- vapply(rels, .okf_is_ignored, logical(1), rules = ignore_rules,
                   USE.NAMES = FALSE)
    # Byte order, not locale collation: the other four bindings sort this way
    # and a cross-binding fixture compares the lists element by element.
    ignored <- sort(rels[drop], method = "radix")
    files   <- files[!drop]
  }
  concepts <- list(); not_concepts <- character(0)
  for (f in files) {
    p <- okf_parse_file(f); rel <- rel_of(f)
    meta <- p$meta
    reserved <- basename(f) %in% OKF_RESERVED
    # `[[`, never `$`: `$` partial-matches list names, so a frontmatter with a
    # key such as `type_hint` and no `type` would read as typed.
    typ <- meta[["type"]]
    typ <- if (is.null(typ) || is.list(typ) || length(typ) != 1L) NA_character_
           else as.character(typ)
    if (!is.na(typ) && !nzchar(trimws(typ))) typ <- NA_character_
    # SPEC 3.2: no frontmatter, or no non-empty `type`, means not a concept. A
    # block that is present but does not parse is a different thing: that is a
    # conformance error (SPEC 11.1) and stays in, carrying its error.
    if (!reserved && is.na(typ) && (is.na(p$err) || p$err == "no_frontmatter")) {
      if (untyped == "skip") { not_concepts <- c(not_concepts, rel); next }
      p$err <- NA_character_
    }
    # `generated: {by, at}` replaced `timestamp` in v0.2; a consumer falls back
    # to the legacy field when `generated` is absent (SPEC Appendix B).
    gen <- meta[["generated"]]
    ts <- if (!is.null(meta[["timestamp"]])) meta[["timestamp"]]
          else if (is.list(gen)) gen[["at"]] else NULL
    concepts[[length(concepts) + 1L]] <- list(
      path = rel, reserved = reserved, type = typ,
      title = .s(meta[["title"]]), description = .s(meta[["description"]]),
      resource = .s(meta[["resource"]]), tags = meta[["tags"]],
      timestamp = .s(ts),
      body = p$body, frontmatter = p$meta, parse_error = p$err,
      links_raw = okf_extract_links(p$body),
      wikilinks_raw = okf_extract_wikilinks(p$body),
      content_hash = digest::digest(p$body, algo = "sha1", serialize = FALSE))
  }
  known <- vapply(concepts, function(c) c$path, character(1))
  idx <- Filter(function(c) c$path == "index.md", concepts)
  imeta <- if (length(idx)) idx[[1]]$frontmatter else NULL
  okf_version <- .s(imeta[["okf_version"]])
  if (is.null(bundle_id)) bundle_id <- digest::digest(root, algo = "sha1")
  list(bundle_id = bundle_id, root = root, okf_version = okf_version,
       source_kind = source_kind, concepts = concepts, known = known,
       files = all_files, ignored = ignored,
       not_concepts = sort(not_concepts, method = "radix"),
       dirs = .okf_dirs(all_files),
       title = .s(imeta[["title"]]), description = .s(imeta[["description"]]),
       license = .s(imeta[["license"]]),
       root_fallback = .okf_root_fallback(okf_version))
}

# Path fields (SPEC 6.2): `resource`, `computation`, `executor.resource`,
# `attester.resource`, `sources[].resource` and `superseded_by` (v0.3, SPEC
# 5.4). Fixed order, so the edge list stays deterministic.
.okf_fm_paths <- function(fm) {
  if (is.null(fm)) return(list())
  out <- list()
  push <- function(kind, v) {
    if (is.null(v) || !length(v)) return(invisible())
    v <- as.character(v)[1]
    if (is.na(v) || !nzchar(v)) return(invisible())
    out[[length(out) + 1L]] <<- list(kind = kind, raw = v)
  }
  push("resource", fm[["resource"]])
  push("computation", fm[["computation"]])
  # `[[` throughout, and a shape check before every index: producer extensions
  # reuse these key names with other shapes (the R_Files wiki writes
  # `sources: 3`), and `$` on an atomic vector is a hard error that would abort
  # the ingest of an entire bundle over one concept.
  ex <- fm[["executor"]]; at <- fm[["attester"]]
  if (is.list(ex)) push("executor", ex[["resource"]])
  if (is.list(at)) push("attester", at[["resource"]])
  ss <- fm[["sources"]]
  if (is.list(ss)) {
    if (!is.null(ss[["resource"]])) ss <- list(ss)
    for (s in ss) if (is.list(s)) push("source", s[["resource"]])
  }
  sup <- fm[["superseded_by"]]
  if (!is.list(sup)) push("superseded_by", sup)
  out
}

# A `sources[].resource` MAY be a scope descriptor rather than a path (SPEC
# 5.1), e.g. "all queries in BigQuery project X". A path never contains
# whitespace, which is the only signal the spec gives.
.okf_is_scope <- function(raw) grepl("[[:space:]]", raw)

#' Resolve a path field to a bundle-relative path.
#'
#' SPEC 6 first: a leading `/` is from the bundle root, anything else from the
#' directory of the concept's own file. If that names nothing and `fallback` is
#' set, the value is tried from the bundle root.
#'
#' The fallback is the v0.2 reading. Upstream's v0.2 reference bundles wrote
#' root-relative paths *without* the leading slash (12 of 12 in `acme_retail`),
#' so v0.3 keeps it for a bundle that declares `okf_version` 0.2 or earlier, or
#' no version, and for no other (SPEC 6.2, 12.1). Pass
#' `fallback = rd$root_fallback`.
#'
#' @param raw The field value as written.
#' @param src_rel Bundle-relative path of the concept carrying the field.
#' @param targets Character vector of candidate bundle-relative paths.
#' @param fallback Whether a value that does not resolve from its own file may
#'   be tried from the bundle root.
#' @param dirs Character vector of the bundle's directories; a path field may
#'   name one.
#' @return A list with `path` (or `NA`) and `how`: `"spec"`, `"root"`,
#'   `"external"` (the value leaves the bundle root) or `NA` (it names nothing).
#' @export
okf_resolve_path <- function(raw, src_rel, targets, fallback = TRUE,
                             dirs = character(0)) {
  found <- function(p) !is.na(p) && (p %in% targets || !nzchar(p) || p %in% dirs)
  tp <- .okf_target_path(raw, src_rel)
  if (tp$state == "self") return(list(path = NA_character_, how = NA_character_))
  if (tp$state == "external") return(list(path = NA_character_, how = "external"))
  if (found(tp$path)) return(list(path = tp$path, how = "spec"))
  t <- .okf_unquote(sub("#.*$", "", raw))
  if (isTRUE(fallback) && !startsWith(t, "/")) {
    root <- .okf_norm(t)
    if (found(root)) return(list(path = root, how = "root"))
  }
  list(path = NA_character_, how = NA_character_)
}

#' Build the concept graph (resolved and broken links) for a bundle.
#'
#' Three edge sources, in this order: markdown links, inline and
#' reference-style (resolved by path), `[[wikilink]]` references (resolved by
#' name: id / alias / title / stem), and the path fields of SPEC 6.2 --
#' `resource`, `computation`, `executor.resource`, `attester.resource`,
#' `sources[].resource` and `superseded_by`. That last group carries the
#' derivation, execution and replacement edges, which appear nowhere in the
#' body. Wikilinks are an okf extension -- SPEC 6.1 says they "are not links in
#' OKF" -- and carry `kind = "wikilink"` so a consumer can leave them out.
#'
#' `target` says what the reference points at: `"concept"` (the only case that
#' forms a graph edge), `"file"` (a real non-concept file in the bundle, such
#' as an attester `.py` -- present, so not broken), `"dir"` (a directory of the
#' bundle, which an index entry links to on purpose), `"scope"` (a SPEC 5.1
#' scope descriptor, not a path at all), or `"missing"`. A bare `#fragment` and
#' a target that leaves the bundle root produce no row.
#'
#' @param rd A bundle as returned by [okf_read()].
#' @return A data.frame with `src_path`, `dst_raw`, `dst_path`, `resolved`,
#'   `kind` (`body`/`wikilink`/`resource`/`computation`/`executor`/`attester`/
#'   `source`/`superseded_by`) and `target`.
#' @export
okf_links <- function(rd) {
  S <- character(0); R <- character(0); D <- character(0)
  K <- character(0); T <- character(0)
  add_row <- function(src, raw, dst, kind, target) {
    n <- length(S) + 1L
    S[n] <<- src; R[n] <<- raw; D[n] <<- dst; K[n] <<- kind; T[n] <<- target
  }
  widx  <- .okf_wiki_index(rd$concepts)
  files <- if (is.null(rd$files)) rd$known else rd$files
  dirs  <- if (is.null(rd$dirs)) character(0) else rd$dirs
  for (c in rd$concepts) {
    for (raw in c$links_raw) {
      if (.is_external(raw)) next
      tp <- .okf_target_path(raw, c$path)
      # A bare `#fragment` points at its own page, and a target that leaves the
      # bundle root is external (SPEC 6): neither is an edge, neither is broken.
      if (tp$state != "path") next
      tgt <- .okf_classify(tp$path, rd$known, files, dirs)
      add_row(c$path, raw, if (tgt == "concept") tp$path else NA_character_, "body", tgt)
    }
    for (raw in c$wikilinks_raw) {
      dst <- .okf_resolve_wiki(raw, widx, rd$known)
      add_row(c$path, raw, dst, "wikilink", if (!is.na(dst)) "concept" else "missing")
    }
  }
  # Frontmatter edges are appended last, so body-link ordering is untouched.
  fb <- .okf_fb(rd)
  for (c in rd$concepts) {
    for (fp in .okf_fm_paths(c$frontmatter)) {
      if (.is_external(fp$raw)) next
      if (fp$kind == "source" && .okf_is_scope(fp$raw)) {
        add_row(c$path, fp$raw, NA_character_, fp$kind, "scope"); next
      }
      r <- okf_resolve_path(fp$raw, c$path, files, fb, dirs)
      if (identical(r$how, "external")) next
      if (is.na(r$path)) { add_row(c$path, fp$raw, NA_character_, fp$kind, "missing"); next }
      tgt <- .okf_classify(r$path, rd$known, files, dirs)
      add_row(c$path, fp$raw, if (tgt == "concept") r$path else NA_character_, fp$kind, tgt)
    }
  }
  data.frame(src_path = S, dst_raw = R, dst_path = D, resolved = !is.na(D),
             kind = K, target = T, stringsAsFactors = FALSE)
}

#' Validate a bundle against the OKF v0.3 conformance rules (permissively).
#'
#' Errors are exactly the conformance failures SPEC 11.1 names: a frontmatter
#' block that is not a YAML mapping with unique keys (`frontmatter_unparseable`,
#' `duplicate_key`), and a reserved file that breaks section 8 or 9
#' (`index_frontmatter`, `log_frontmatter`, `log_heading_not_date`). Everything
#' else is a warning or an info note: a `.md` file that is not a concept
#' (`not_a_concept`), missing recommended fields, non-ISO timestamps, broken
#' links, orphans. Never rejects the bundle -- returns findings.
#'
#' @param rd A bundle as returned by [okf_read()].
#' @return A data.frame with `path`, `severity`, `rule`, `message`.
#' @export
okf_validate <- function(rd) {
  P <- character(0); S <- character(0); R <- character(0); M <- character(0)
  add <- function(path, sev, rule, msg) {
    n <- length(P) + 1L
    P[n] <<- path; S[n] <<- sev; R[n] <<- rule; M[n] <<- msg
  }
  for (p in rd$not_concepts)
    add(p, "warn", "not_a_concept", paste0(
      "no frontmatter or no non-empty type, so not a concept (SPEC 3.2); ",
      "skipped. List it in .okfignore to say so on purpose"))
  for (c in rd$concepts) {
    if (c$reserved) { .okf_validate_reserved(c, add); next }
    if (identical(c$parse_error, "duplicate_key")) {
      add(c$path, "error", "duplicate_key",
          "frontmatter repeats a key; keys must be unique (SPEC 4)"); next
    }
    if (!is.na(c$parse_error)) { add(c$path, "error", "frontmatter_unparseable",
      paste0("frontmatter does not parse as a YAML mapping (", c$parse_error, ")")); next }
    if (is.na(c$type))
      add(c$path, "warn", "untyped_concept", paste0(
        "no non-empty type; read as a concept only because untyped = keep ",
        "(not a concept under SPEC 3.2)"))
    if (is.na(c$title))       add(c$path, "warn", "missing_title", "recommended field title absent")
    if (is.na(c$description)) add(c$path, "warn", "missing_description", "recommended field description absent")
    if (is.na(c$timestamp))   add(c$path, "warn", "missing_timestamp", "recommended field timestamp absent")
    else if (!.okf_ts_ok(c$timestamp))
      add(c$path, "warn", "timestamp_not_iso8601", paste("timestamp not ISO-8601:", c$timestamp))
  }
  lk <- okf_links(rd)
  if (nrow(lk)) for (i in seq_len(nrow(lk))) {
    if (lk$target[i] %in% c("concept", "scope", "dir")) next
    if (lk$target[i] == "file") {
      # The target exists, it is simply not a concept (an attester .py, a
      # computation .sql, a README). SPEC 3.2 and 6.1 expect exactly this.
      add(lk$src_path[i], "info", "non_concept_target",
          paste("reference resolves to a non-concept file:", lk$dst_raw[i]))
    } else if (lk$kind[i] %in% c("body", "wikilink")) {
      add(lk$src_path[i], "warn", "broken_link", paste("unresolved link:", lk$dst_raw[i]))
    } else {
      add(lk$src_path[i], "warn", "broken_reference",
          paste0("unresolved ", lk$kind[i], " path: ", lk$dst_raw[i]))
    }
  }
  # A path field that resolves only against the bundle root. Only a bundle that
  # declares 0.2 or earlier (or nothing) gets here: SPEC 6.2 keeps that reading
  # as a fallback for it, and a 0.3 bundle's bare path is simply missing.
  fpaths <- if (is.null(rd$files)) rd$known else rd$files
  dirs   <- if (is.null(rd$dirs)) character(0) else rd$dirs
  if (.okf_fb(rd)) for (c in rd$concepts) for (fp in .okf_fm_paths(c$frontmatter)) {
    if (.is_external(fp$raw) || (fp$kind == "source" && .okf_is_scope(fp$raw))) next
    if (startsWith(fp$raw, "/")) next
    if (identical(okf_resolve_path(fp$raw, c$path, fpaths, TRUE, dirs)$how, "root"))
      add(c$path, "info", "path_root_relative",
          paste0(fp$kind, " path resolves only from the bundle root, through the ",
                 "v0.2 fallback; write it as /", fp$raw, " (SPEC 6.2)"))
  }
  # orphan concepts (Karpathy-style lint): non-reserved, parseable, with no
  # inbound resolved link from anywhere (including index.md).
  inbound <- if (nrow(lk)) unique(lk$dst_path[lk$resolved]) else character(0)
  for (c in rd$concepts) {
    if (c$reserved || !is.na(c$parse_error)) next
    if (!(c$path %in% inbound)) add(c$path, "warn", "orphan", "no inbound links (orphan concept)")
  }
  data.frame(path = P, severity = S, rule = R, message = M, stringsAsFactors = FALSE)
}

# SPEC 11.1 rule 2: a reserved file agrees with section 8 or 9.
.okf_validate_reserved <- function(c, add) {
  has_fm <- !identical(c$parse_error, "no_frontmatter")
  if (basename(c$path) == "index.md") {
    if (grepl("/", c$path, fixed = TRUE)) {
      if (has_fm) add(c$path, "error", "index_frontmatter",
                      "an index.md below the bundle root has no frontmatter (SPEC 8)")
    } else if (identical(c$parse_error, "duplicate_key")) {
      add(c$path, "error", "duplicate_key",
          "frontmatter repeats a key; keys must be unique (SPEC 4)")
    } else if (!is.na(c$parse_error) && c$parse_error != "no_frontmatter") {
      add(c$path, "error", "frontmatter_unparseable",
          paste0("frontmatter does not parse as a YAML mapping (", c$parse_error, ")"))
    }
    return(invisible())
  }
  if (has_fm) add(c$path, "error", "log_frontmatter", "log.md has no frontmatter (SPEC 9)")
  body <- .okf_mask_fences(c$body)
  lines <- if (length(body) && !is.na(body) && nzchar(body))
    strsplit(body, "\n", fixed = TRUE)[[1]] else character(0)
  heads <- trimws(substring(lines[startsWith(lines, "## ")], 4L))
  bad <- heads[!grepl("^\\d{4}-\\d{2}-\\d{2}$", heads)]
  if (length(bad))
    add(c$path, "error", "log_heading_not_date", sprintf(
      "%d log.md date heading(s) are not YYYY-MM-DD (SPEC 9); first: %s",
      length(bad), substr(bad[1], 1L, 60L)))
  invisible()
}

.okf_source_kind <- function(source) {
  s <- sub("[?#].*$", "", source)
  if (grepl("\\.zip$", s, ignore.case = TRUE)) "zip"
  else if (grepl("\\.(tar\\.gz|tgz|tar|tar\\.bz2)$", s, ignore.case = TRUE)) "tar"
  else if (grepl("\\.git$", s) || grepl("^git@", source) ||
           grepl("^https?://(www\\.)?(github|gitlab|bitbucket)\\.", s)) "git"
  else stop("cannot determine source kind (expected a dir, git URL, or tar/zip): ", source)
}

# Resolve the bundle root inside an extracted/cloned tree: honor an explicit
# subdir, else descend through single wrapper dirs (e.g. a GitHub tarball's
# `repo-branch/`) until markdown files appear.
.okf_bundle_root <- function(base, subdir = NULL) {
  if (!is.null(subdir) && nzchar(subdir)) return(file.path(base, subdir))
  cur <- base
  for (i in 1:6) {
    entries <- list.files(cur)                       # excludes hidden (skips .git)
    has_md <- any(grepl("\\.md$", entries, ignore.case = TRUE))
    dirs <- entries[dir.exists(file.path(cur, entries))]
    if (!has_md && length(dirs) == 1) cur <- file.path(cur, dirs) else break
  }
  cur
}

#' Materialize an OKF bundle from a directory, git URL, or tar/zip archive.
#'
#' Local directories are used in place. Git URLs (github/gitlab/bitbucket, `.git`,
#' or `git@`) are shallow-cloned. Tar/zip archives (local path or `http(s)` URL)
#' are downloaded if remote and extracted. The caller MUST invoke the returned
#' `cleanup()` when done to remove any temporary files.
#'
#' @param source A directory path, git URL, or tar/zip path/URL.
#' @param subdir Optional bundle path within the cloned/extracted tree.
#' @param branch Optional git branch or tag (git sources only).
#' @return A list with `dir` (the resolved bundle directory), `source_kind`
#'   (`"dir"`/`"git"`/`"tar"`/`"zip"`), and `cleanup` (a function).
#' @export
okf_fetch <- function(source, subdir = NULL, branch = NULL) {
  if (dir.exists(source))
    return(list(dir = normalizePath(source, winslash = "/"),
                source_kind = "dir", cleanup = function() invisible()))
  kind <- .okf_source_kind(source)
  tmp  <- tempfile("okf_"); dir.create(tmp)
  cleanup <- function() unlink(tmp, recursive = TRUE, force = TRUE)
  base <- tryCatch({
    if (kind == "git") {
      args <- c("clone", "--depth", "1")
      if (!is.null(branch)) args <- c(args, "--branch", branch)
      args <- c(args, source, file.path(tmp, "repo"))
      if (system2("git", args, stdout = FALSE, stderr = FALSE) != 0)
        stop("git clone failed (is git installed?): ", source)
      file.path(tmp, "repo")
    } else {
      local <- source
      if (grepl("^https?://", source)) {
        local <- file.path(tmp, basename(sub("[?#].*$", "", source)))
        utils::download.file(source, local, mode = "wb", quiet = TRUE)
      }
      ex <- file.path(tmp, "x"); dir.create(ex)
      # Reject path-traversal members (.. component or absolute path) before
      # extracting anything, since R's unzip/untar don't guarantee sanitization.
      members <- if (kind == "zip") utils::unzip(local, list = TRUE)$Name
                 else utils::untar(local, list = TRUE)
      if (any(grepl("(^|/)\\.\\.(/|$)", members) |
              grepl("^(/|\\\\|[A-Za-z]:)", members)))
        stop("archive contains unsafe paths (path traversal)")
      if (kind == "zip") utils::unzip(local, exdir = ex) else utils::untar(local, exdir = ex)
      ex
    }
  }, error = function(e) { cleanup(); stop(conditionMessage(e)) })
  list(dir = .okf_bundle_root(base, subdir), source_kind = kind, cleanup = cleanup)
}

#' Ingest an OKF bundle into a DuckDB catalog.
#'
#' Reads, validates, and loads the bundle into the `okf_bundle`, `okf_concept`,
#' `okf_link`, and `okf_validation` tables of a (file or in-memory) DuckDB
#' database.
#'
#' @param root A bundle directory path, a git URL, a tar/zip path or URL, or a
#'   bundle list from [okf_read()]. Non-directory sources are fetched via
#'   [okf_fetch()] and cleaned up afterwards.
#' @param db_path DuckDB path; defaults to in-memory `":memory:"`.
#' @param ingested_at Optional ISO-8601 timestamp; defaults to the current time.
#' @param bundle_id Optional stable bundle id.
#' @param source_kind How the bundle was obtained (e.g. `"dir"`); auto-set for
#'   fetched sources.
#' @param subdir Optional bundle path within a cloned/extracted source.
#' @param branch Optional git branch or tag (git sources only).
#' @param incremental Only rewrite concepts whose `content_hash` changed since a
#'   prior ingest of the same bundle into `db_path` (added/removed handled too);
#'   links and validation are always recomputed (they are graph-global). Falls
#'   back to a full load if the bundle is not already present. The `summary`
#'   then includes `changed`/`added`/`removed`/`cached` counts.
#' @param untyped Passed to [okf_read()]: `"skip"` (OKF, the default) or
#'   `"keep"` (read a file with no `type` as a concept anyway).
#' @return A list with the open `con`, the `bundle_id`, and a `summary`
#'   (counts, conformance, link totals). The caller owns/closes `con`.
#' @export
okf_ingest <- function(root, db_path = ":memory:", ingested_at = NULL,
                       bundle_id = NULL, source_kind = "dir",
                       subdir = NULL, branch = NULL, incremental = FALSE,
                       untyped = c("skip", "keep")) {
  untyped <- match.arg(untyped)
  if (is.character(root) && length(root) == 1L && !dir.exists(root)) {
    f <- okf_fetch(root, subdir = subdir, branch = branch)
    on.exit(f$cleanup(), add = TRUE)
    rd <- okf_read(f$dir, bundle_id = bundle_id, source_kind = f$source_kind,
                   untyped = untyped)
  } else {
    rd <- if (is.list(root) && !is.null(root$concepts)) root
          else okf_read(root, bundle_id = bundle_id, source_kind = source_kind,
                        untyped = untyped)
  }
  val <- okf_validate(rd)
  lk  <- okf_links(rd)
  if (is.null(ingested_at)) ingested_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

  err_paths <- unique(val$path[val$severity == "error"])
  non_reserved <- Filter(function(c) !c$reserved, rd$concepts)
  n_conf <- sum(vapply(non_reserved, function(c) !(c$path %in% err_paths), logical(1)))

  con <- DBI::dbConnect(duckdb::duckdb(), db_path)
  for (stmt in Filter(nzchar, trimws(strsplit(OKF_SCHEMA, ";")[[1]])))
    DBI::dbExecute(con, stmt)
  # A catalog written before 0.14.0 has no bundle-metadata columns.
  for (col in c("title", "description", "license"))
    DBI::dbExecute(con, sprintf("ALTER TABLE okf_bundle ADD COLUMN IF NOT EXISTS %s TEXT", col))

  bid <- rd$bundle_id
  prior <- DBI::dbGetQuery(con, "SELECT path, content_hash FROM okf_concept WHERE bundle_id = ?",
                           params = list(bid))
  incr <- isTRUE(incremental) && nrow(prior) > 0

  # SPEC 5 trust / lifecycle, derived once and carried as columns so a catalog
  # query (and okf_doctor) can reason about it without re-parsing frontmatter.
  tr <- okf_trust(rd, now = ingested_at)
  trow <- function(p, col) {
    v <- tr[[col]][tr$path == p]
    if (!length(v)) NA else v[1]
  }

  # Per-concept rows for the whole bundle.
  cdf <- do.call(rbind, lapply(rd$concepts, function(c) data.frame(
    bundle_id = bid, path = c$path, reserved = c$reserved, type = c$type,
    title = c$title, description = c$description, resource = c$resource,
    tags = if (is.null(c$tags)) NA_character_ else as.character(jsonlite::toJSON(c$tags)),
    timestamp = c$timestamp, body = c$body,
    frontmatter = as.character(jsonlite::toJSON(c$frontmatter %||% list(), auto_unbox = TRUE, null = "null")),
    parse_error = c$parse_error, content_hash = c$content_hash,
    status = trow(c$path, "status"), status_raw = trow(c$path, "status_raw"),
    stale_after = trow(c$path, "stale_after"), trust_tier = trow(c$path, "trust_tier"),
    verified_at = trow(c$path, "verified_at"), verified_by = trow(c$path, "verified_by"),
    generated_by = trow(c$path, "generated_by"), stringsAsFactors = FALSE)))

  inc_stats <- NULL
  if (incr) {
    cur <- setNames(cdf$content_hash, cdf$path); old <- setNames(prior$content_hash, prior$path)
    changed <- intersect(names(cur), names(old)); changed <- changed[cur[changed] != old[changed]]
    added   <- setdiff(names(cur), names(old))
    removed <- setdiff(names(old), names(cur))
    write_paths <- c(changed, added)
    if (length(c(changed, removed)))
      DBI::dbExecute(con, sprintf("DELETE FROM okf_concept WHERE bundle_id = ? AND path IN (%s)",
        paste(sprintf("'%s'", gsub("'", "''", c(changed, removed))), collapse = ",")), params = list(bid))
    if (length(write_paths)) DBI::dbAppendTable(con, "okf_concept", cdf[cdf$path %in% write_paths, , drop = FALSE])
    inc_stats <- list(changed = length(changed), added = length(added),
                      removed = length(removed), cached = length(intersect(names(cur), names(old))) - length(changed))
  } else {
    # Full (re)load: idempotent replace of any prior rows for this bundle.
    for (t in c("okf_bundle", "okf_concept", "okf_link", "okf_validation",
                "okf_source", "okf_computation"))
      DBI::dbExecute(con, sprintf("DELETE FROM %s WHERE bundle_id = ?", t), params = list(bid))
    DBI::dbAppendTable(con, "okf_concept", cdf)
  }

  # Bundle row + graph-global tables: always rewritten to current state.
  DBI::dbExecute(con, "DELETE FROM okf_bundle WHERE bundle_id = ?", params = list(bid))
  DBI::dbAppendTable(con, "okf_bundle", data.frame(
    bundle_id = bid, root = rd$root, okf_version = rd$okf_version,
    source_kind = rd$source_kind, ingested_at = ingested_at,
    n_concepts = length(non_reserved), n_conformant = n_conf,
    conformant = sum(val$severity == "error") == 0,
    title = .s(rd$title), description = .s(rd$description), license = .s(rd$license),
    stringsAsFactors = FALSE))
  DBI::dbExecute(con, "DELETE FROM okf_link WHERE bundle_id = ?", params = list(bid))
  DBI::dbExecute(con, "DELETE FROM okf_validation WHERE bundle_id = ?", params = list(bid))
  DBI::dbExecute(con, "DELETE FROM okf_source WHERE bundle_id = ?", params = list(bid))
  DBI::dbExecute(con, "DELETE FROM okf_computation WHERE bundle_id = ?", params = list(bid))
  sdf <- okf_sources(rd)
  if (nrow(sdf)) DBI::dbAppendTable(con, "okf_source", cbind(bundle_id = bid, sdf))
  kdf <- okf_computations(rd, now = ingested_at)
  if (nrow(kdf)) DBI::dbAppendTable(con, "okf_computation", data.frame(
    bundle_id = bid, path = kdf$path, runtime = kdf$runtime, form = kdf$form,
    computation_path = kdf$computation_path, computation = kdf$computation,
    n_parameters = kdf$n_parameters, parameters = kdf$parameters,
    executor = kdf$executor, receipt = kdf$receipt, attester = kdf$attester,
    stringsAsFactors = FALSE))
  if (nrow(lk)) DBI::dbAppendTable(con, "okf_link", data.frame(
    bundle_id = bid, src_path = lk$src_path, dst_raw = lk$dst_raw,
    dst_path = lk$dst_path, resolved = lk$resolved, kind = lk$kind,
    target = lk$target, stringsAsFactors = FALSE))
  if (nrow(val)) DBI::dbAppendTable(con, "okf_validation", data.frame(
    bundle_id = bid, path = val$path, severity = val$severity,
    rule = val$rule, message = val$message, stringsAsFactors = FALSE))

  list(con = con, bundle_id = bid, summary = c(list(
    n_files = length(rd$concepts), n_concepts = length(non_reserved), n_conformant = n_conf,
    conformant = sum(val$severity == "error") == 0,
    errors = sum(val$severity == "error"), warnings = sum(val$severity == "warn"),
    links_total = nrow(lk),
    links_broken = sum(lk$target == "missing"),
    not_concepts = length(rd$not_concepts)), inc_stats))
}

#' Query helpers over an ingested OKF catalog.
#'
#' @param con An open DuckDB connection to an okf catalog.
#' @param term Search term for [okf_search()] (matched against concept bodies).
#' @param current_only For [okf_search()]: apply the SPEC 5.4 filter to current
#'   knowledge, leaving out deprecated concepts and concepts whose `status` is
#'   outside the vocabulary.
#' @return A data.frame: concepts ([okf_concepts]), link edges ([okf_graph_df]),
#'   validation findings ([okf_findings]), or body matches ([okf_search]).
#' @name okf_query
#' @export
okf_concepts <- function(con) DBI::dbGetQuery(con, "SELECT * FROM okf_concept ORDER BY path")
#' @rdname okf_query
#' @export
okf_graph_df <- function(con) DBI::dbGetQuery(con, "SELECT * FROM okf_link")
#' @rdname okf_query
#' @export
okf_findings <- function(con) DBI::dbGetQuery(con, "SELECT * FROM okf_validation ORDER BY severity, path")
#' @rdname okf_query
#' @export
okf_search   <- function(con, term, current_only = FALSE) DBI::dbGetQuery(con, sprintf(
  "SELECT path, type, title FROM okf_concept WHERE body ILIKE '%%%s%%'%s ORDER BY path",
  gsub("'", "''", term),
  if (isTRUE(current_only)) paste0(" AND NOT ", OKF_NOT_CURRENT_SQL) else ""))

# What the SPEC 5.4 filter to current knowledge leaves out: a deprecated
# concept, and a concept whose `status` is outside draft/stable/deprecated.
# Written with coalesce() on purpose. With a bare `status = 'deprecated'` the
# predicate is NULL, not FALSE, for a concept that has no status, and `NOT NULL`
# is NULL: the filter then drops every concept with no status at all, which is
# most of them (0.14.0 did exactly that).
OKF_NOT_CURRENT_SQL <- paste0("(coalesce(status, '') = 'deprecated' OR ",
                              "(status IS NULL AND coalesce(status_raw, '') <> ''))")

# ============================================================================
# Embeddings / RAG layer (the "+queryable index" option). Pluggable embedder;
# brute-force cosine search via DuckDB's native list_cosine_similarity (no
# extension required). The default embedder is local Ollama nomic-embed-text.
# ============================================================================

#' Split a concept body into chunks on paragraph boundaries.
#'
#' @param body Concept body text.
#' @param target_chars Approximate maximum chunk size in characters.
#' @return Character vector of chunks.
#' @export
okf_chunk_body <- function(body, target_chars = 600L) {
  paras <- trimws(strsplit(body %||% "", "\n[ \t]*\n", perl = TRUE)[[1]])
  paras <- paras[nzchar(paras)]
  chunks <- character(0); cur <- ""
  for (p in paras) {
    if (!nzchar(cur)) cur <- p
    else if (nchar(cur) + nchar(p) + 2 <= target_chars) cur <- paste(cur, p, sep = "\n\n")
    else { chunks <- c(chunks, cur); cur <- p }
  }
  if (nzchar(cur)) chunks <- c(chunks, cur)
  chunks
}

#' Build an embedder backed by a local Ollama embeddings model.
#'
#' An embedder is a function of `texts` returning a list of numeric vectors.
#' Swap in any such function (e.g. an OpenAI client) for [okf_embed()] /
#' [okf_rag()].
#'
#' The endpoint is resolved, never hard-coded: llama-server / llama-swap speak
#' the OpenAI `/v1/embeddings` shape and do NOT serve Ollama's
#' `/api/embeddings`. Resolution order is `url`, then `LLM_EMBED_URL`, then
#' `LLM_LOCAL_BACKEND=llamaswap` (via `LLAMASWAP_URL`), then `OLLAMA_URL`. The
#' request/response shape follows from the resolved path, so a host that names
#' `OLLAMA_URL` keeps working untouched. Mirrors `okf.rag._embed_endpoint`.
#'
#' A host project may instead supply its own backend with `embed_texts`: a
#' function `(texts, model, url) -> matrix` with one row per text, settable once
#' per session via `options(okf.embed_texts = <fn>)`.
#'
#' @param model Embedding model name.
#' @param url Optional base URL of an Ollama host. An explicit value still means
#'   "that Ollama box"; leave it `NULL` to resolve from the environment.
#' @param embed_texts Optional `(texts, model, url) -> matrix` backend. Defaults
#'   to `getOption("okf.embed_texts")`, and to the built-in client when unset.
#' @return A function `texts -> list(numeric)`. Requires the httr2 package.
#' @export
okf_ollama_embedder <- function(model = "nomic-embed-text", url = NULL,
                                embed_texts = getOption("okf.embed_texts")) {
  if (!requireNamespace("httr2", quietly = TRUE)) stop("okf_ollama_embedder needs the httr2 package")
  ep <- .okf_embed_endpoint(url)
  if (!is.null(embed_texts)) {
    if (!is.function(embed_texts)) stop("embed_texts must be a function (texts, model, url) -> matrix")
    return(function(texts) {
      m <- embed_texts(texts, model = model, url = ep$url)
      lapply(seq_len(nrow(m)), function(i) as.numeric(m[i, ]))
    })
  }
  function(texts) lapply(texts, function(t) {
    body <- if (ep$shape == "ollama_single") list(model = model, prompt = t)
            else list(model = model, input = list(t))
    j <- httr2::resp_body_json(
      httr2::req_perform(httr2::req_timeout(
        httr2::req_body_json(httr2::request(ep$url), body), 120)))
    as.numeric(unlist(switch(ep$shape,
      ollama_single = j$embedding,
      openai        = j$data[[1]]$embedding,
      j$embeddings[[1]])))
  })
}

# (url, shape) for the local embedder; shape is "openai" | "ollama_batch" |
# "ollama_single". Kept in lockstep with okf.rag._embed_endpoint (py) -- the
# resolution order and the path->shape mapping are the shared contract.
.okf_embed_endpoint <- function(base = NULL) {
  u <- if (!is.null(base) && nzchar(base)) paste0(sub("/+$", "", base), "/api/embeddings")
       else Sys.getenv("LLM_EMBED_URL", "")
  if (!nzchar(u)) {
    if (tolower(trimws(Sys.getenv("LLM_LOCAL_BACKEND", "ollama"))) == "llamaswap") {
      root <- sub("/+$", "", Sys.getenv("LLAMASWAP_URL", "http://127.0.0.1:11435/v1/chat/completions"))
      root <- sub("/v1/chat/completions$", "", root)
      u <- paste0(root, "/v1/embeddings")
    } else {
      u <- paste0(sub("/+$", "", Sys.getenv("OLLAMA_URL", "http://localhost:11434")), "/api/embeddings")
    }
  }
  p <- sub("/+$", "", u)
  shape <- if (grepl("/v1/embeddings$", p)) "openai"
           else if (grepl("/api/embeddings$", p)) "ollama_single" else "ollama_batch"
  list(url = u, shape = shape)
}

.okf_vec_lit <- function(v) paste0("[", paste(vapply(v, function(z) sprintf("%.8g", z), ""),
                                              collapse = ","), "]::FLOAT[]")

#' Chunk and embed concept bodies into the catalog for semantic search.
#'
#' Populates `okf_chunk` with one row per chunk plus its embedding vector and
#' the concept's `content_hash`. By default replaces all chunks. With
#' `incremental = TRUE`, only concepts whose `content_hash` differs from what was
#' last embedded are re-embedded (and removed concepts' chunks are dropped) --
#' the expensive embedder calls are skipped for unchanged concepts.
#'
#' @param con An open DuckDB connection to an okf catalog.
#' @param embedder An embedder function; defaults to [okf_ollama_embedder()].
#' @param target_chars Approximate chunk size in characters.
#' @param incremental Re-embed only concepts whose content changed.
#' @return The number of chunks (re)written this call (invisibly usable as an integer).
#' @export
okf_embed <- function(con, embedder = NULL, target_chars = 600L, incremental = FALSE) {
  if (is.null(embedder)) embedder <- okf_ollama_embedder()
  DBI::dbExecute(con, "CREATE TABLE IF NOT EXISTS okf_chunk (bundle_id TEXT, path TEXT, chunk_id INTEGER, text TEXT, embedding FLOAT[], content_hash TEXT)")
  cs <- DBI::dbGetQuery(con, "SELECT bundle_id, path, body, content_hash FROM okf_concept WHERE reserved = FALSE ORDER BY path")
  if (incremental) {
    have <- DBI::dbGetQuery(con, "SELECT DISTINCT path, content_hash FROM okf_chunk")
    havemap <- setNames(have$content_hash, have$path)
    # drop chunks for concepts that are gone or whose content changed
    stale <- union(setdiff(have$path, cs$path),
                   cs$path[vapply(seq_len(nrow(cs)), function(i)
                     !identical(unname(havemap[cs$path[i]]), cs$content_hash[i]), logical(1))])
    if (length(stale)) DBI::dbExecute(con, sprintf("DELETE FROM okf_chunk WHERE path IN (%s)",
      paste(sprintf("'%s'", gsub("'", "''", stale)), collapse = ",")))
    todo <- cs[cs$path %in% stale | !(cs$path %in% have$path), , drop = FALSE]
    cs <- todo
  } else {
    DBI::dbExecute(con, "DELETE FROM okf_chunk")
  }
  n <- 0L
  for (i in seq_len(nrow(cs))) {
    chs <- okf_chunk_body(cs$body[i], target_chars)
    if (!length(chs)) next
    embs <- embedder(chs)
    for (k in seq_along(chs)) {
      DBI::dbExecute(con, sprintf("INSERT INTO okf_chunk VALUES (?,?,?,?, %s, ?)", .okf_vec_lit(embs[[k]])),
                     params = list(cs$bundle_id[i], cs$path[i], k, chs[k], cs$content_hash[i]))
      n <- n + 1L
    }
  }
  n
}

# A one-line lifecycle banner for a concept included in a context blob, or "".
# Deliberately a blockquote: it reads as an editorial note to the model rather
# than as part of the concept, and it survives a markdown round-trip.
.okf_lifecycle_note <- function(row, now_i = NULL) {
  bits <- character(0)
  st <- row$status[1]
  sr <- if (is.null(row$status_raw)) NA_character_ else row$status_raw[1]
  if (!is.na(st) && st == "deprecated") {
    sup <- if (is.null(row$superseded_by)) NA_character_ else row$superseded_by[1]
    bits <- c(bits, paste0("DEPRECATED -- kept for links and history, not current (SPEC 5.4)",
                           if (!is.na(sup)) paste0("; superseded by ", sup) else ""))
  } else if (is.na(st) && !is.na(sr) && nzchar(sr))
    bits <- c(bits, paste0("status ", sr, " is outside draft/stable/deprecated, ",
                           "so not current (SPEC 5.4)"))
  if (!is.na(st) && st == "draft")
    bits <- c(bits, "DRAFT -- not yet reviewed, possibly incomplete (SPEC 5.4)")
  sa <- row$stale_after[1]
  if (!is.na(sa) && !is.null(now_i)) {
    sa_i <- .okf_instant(sa)
    if (!is.na(sa_i) && now_i >= sa_i) bits <- c(bits, paste0("STALE since ", sa, " (SPEC 5.5)"))
  }
  tt <- row$trust_tier[1]
  if (!is.na(tt) && tt == "unverified") bits <- c(bits, "unverified (SPEC 5.3)")
  if (!length(bits)) return("")
  paste0("> okf: ", paste(bits, collapse = " | "))
}

#' Assemble an index-first, link-following slice of a bundle as one markdown
#' blob for direct LLM consumption.
#'
#' This is the OKF / "LLM wiki" consume primitive (Karpathy): hand the agent
#' `index.md` plus the relevant concept(s) and their link-neighborhood to read
#' directly. It uses the concept graph -- **no embeddings, no vector search**.
#' With `start`, it walks the (undirected) link graph from that concept to
#' `depth`; without `start`, it packs all concepts. Output is capped to roughly
#' `max_tokens` (estimated at ~4 chars/token).
#'
#' @param con An open DuckDB connection to an okf catalog.
#' @param start Optional concept path to center the neighborhood on.
#' @param depth Link-graph radius around `start` (ignored when `start` is NULL
#'   or when `rank = "ppr"`).
#' @param max_tokens Approximate output budget.
#' @param include_index Prepend `index.md` (the map) when present.
#' @param rank Neighborhood selection: `"bfs"` (default; everything within
#'   `depth`, in discovery order) or `"ppr"` (rank the whole graph by
#'   Personalized PageRank from `start` via [okf_rank()] and budget-fill by
#'   relevance -- hubs no longer drown out the pages that matter).
#' @param query Free-text query as an alternative to `start`: seed concepts
#'   are chosen lexically via [okf_seeds()], then the graph is ranked by
#'   multi-seed PPR (weights proportional to lexical scores) and the budget
#'   fills by relevance. Deterministic hybrid retrieval -- no embeddings.
#' @param now Optional ISO-8601 reference time. Supplied, each included concept
#'   whose SPEC 5.5 `stale_after` has passed carries a staleness note. Lifecycle
#'   state is annotated, never used to demote or drop a concept: SPEC 11 asks a
#'   consumer to surface it, and a deprecated concept is still a real link
#'   target.
#' @param current_only Apply the SPEC 5.4 filter to current knowledge: a
#'   concept that is deprecated, or whose `status` is outside the vocabulary, is
#'   left out, and a deprecated concept that names a replacement with
#'   `superseded_by` is swapped for it in place. Off by default: a deprecated
#'   concept is still a real link target, and a bundle whose producer writes its
#'   own status vocabulary would otherwise lose every page. The result then
#'   lists what was `replaced` and `excluded`, so the filter is never silent.
#' @return A list with `text` (the markdown blob), `included`/`omitted` concept
#'   paths, `est_tokens`, (for `query`) the `seeds` used, and (for
#'   `current_only`) `replaced` and `excluded`.
#' @export
okf_context <- function(con, start = NULL, depth = 1L, max_tokens = 8000L,
                        include_index = TRUE, rank = c("bfs", "ppr"),
                        query = NULL, now = NULL, current_only = FALSE) {
  rank <- match.arg(rank)
  if (!is.null(query) && !is.null(start)) stop("give either start or query, not both")
  cps <- DBI::dbGetQuery(con, paste("SELECT path, reserved, title, body, status,",
    "stale_after, trust_tier, status_raw FROM okf_concept"))
  sup <- tryCatch(DBI::dbGetQuery(con, paste("SELECT src_path, dst_path FROM okf_link",
    "WHERE resolved AND kind = 'superseded_by'")),
    error = function(e) data.frame(src_path = character(), dst_path = character()))
  sup <- sup[!duplicated(sup$src_path), , drop = FALSE]
  cps$superseded_by <- sup$dst_path[match(cps$path, sup$src_path)]
  lks <- DBI::dbGetQuery(con, "SELECT src_path, dst_path FROM okf_link WHERE resolved")
  nonres <- cps$path[!as.logical(cps$reserved)]

  adj <- list()
  if (nrow(lks)) for (i in seq_len(nrow(lks))) {
    adj[[lks$src_path[i]]] <- unique(c(adj[[lks$src_path[i]]], lks$dst_path[i]))
    adj[[lks$dst_path[i]]] <- unique(c(adj[[lks$dst_path[i]]], lks$src_path[i]))
  }

  seeds_used <- NULL
  if (!is.null(query)) {
    seeds_used <- okf_seeds(con, query)
    if (!nrow(seeds_used)) stop("query matched no concepts: ", query)
    r <- okf_rank(con, seeds_used$path, weights = seeds_used$score, k = Inf)
    sel <- r$path[r$path %in% nonres]
  } else if (!is.null(start)) {
    if (!(start %in% cps$path)) stop("start concept not found: ", start)
    if (rank == "ppr") {
      r <- okf_rank(con, start, k = Inf)
      sel <- r$path[r$path %in% nonres]
    } else {
      sel <- start; seen <- start; frontier <- start; d <- 0L
      while (d < depth && length(frontier)) {
        nb <- setdiff(unique(unlist(adj[frontier])), seen)
        sel <- c(sel, nb); seen <- c(seen, nb); frontier <- nb; d <- d + 1L
      }
      sel <- sel[sel %in% nonres]
    }
  } else sel <- sort(nonres)

  replaced <- list(); excluded <- character(0)
  if (isTRUE(current_only)) {
    row_of <- function(p) cps[match(p, cps$path), , drop = FALSE]
    is_cur <- function(p) {
      r <- row_of(p)
      !((!is.na(r$status) && r$status == "deprecated") ||
        (is.na(r$status) && !is.na(r$status_raw) && nzchar(r$status_raw)))
    }
    next_of <- function(p) {
      r <- row_of(p)
      if (!is.na(r$status) && r$status == "deprecated") r$superseded_by else NA_character_
    }
    kept <- character(0)
    for (p in sel) {
      q <- p
      if (!is_cur(p)) {
        q <- next_of(p); hops <- p
        # Follow a chain of replacements, never around a cycle.
        while (!is.na(q) && q %in% cps$path && !is_cur(q) && !(q %in% hops)) {
          hops <- c(hops, q); q <- next_of(q)
        }
        if (is.na(q) || !(q %in% cps$path) || !is_cur(q) || as.logical(row_of(q)$reserved)) {
          excluded <- c(excluded, p); next
        }
        replaced[[length(replaced) + 1L]] <- list(from = p, to = q)
      }
      if (!(q %in% kept)) kept <- c(kept, q)
    }
    sel <- kept
  }

  est <- function(s) ceiling(nchar(s) / 4)
  root <- tryCatch(DBI::dbGetQuery(con, "SELECT root FROM okf_bundle LIMIT 1")$root,
                   error = function(e) "bundle")
  out <- sprintf("# OKF context -- %s\n", basename(root %||% "bundle"))
  used <- est(out); inc <- character(0); omit <- character(0)
  add_sec <- function(label, body) {
    s <- sprintf("\n## %s\n\n%s\n", label, body %||% "")
    if (used + est(s) <= max_tokens) { out <<- paste0(out, s); used <<- used + est(s); TRUE } else FALSE
  }
  if (include_index) {
    idx <- cps[cps$path == "index.md", ]
    if (nrow(idx)) add_sec("index.md", idx$body[1])
  }
  # SPEC 11: a consumer SHOULD "surface, not silently drop". Lifecycle is
  # ANNOTATED, never used to demote or exclude -- a deprecated concept is still
  # a legitimate link target (upstream acme_retail links to its retired metric
  # on purpose), so demoting it would trade real retrieval recall for a warning
  # the reader can be handed for free. `now` enables the staleness note.
  now_i <- if (is.null(now)) NULL else .okf_instant(now)
  for (p in sel) {
    row <- cps[cps$path == p, ]
    label <- if (!is.na(row$title[1]) && nzchar(row$title[1])) sprintf("%s (%s)", row$title[1], p) else p
    body <- row$body[1]
    note <- .okf_lifecycle_note(row, now_i)
    if (nzchar(note)) body <- paste0(note, "\n\n", body %||% "")
    if (add_sec(label, body)) inc <- c(inc, p) else omit <- c(omit, p)
  }
  res <- list(text = out, included = inc, omitted = omit, est_tokens = used)
  if (isTRUE(current_only)) { res$replaced <- replaced; res$excluded <- excluded }
  if (!is.null(seeds_used)) res$seeds <- seeds_used$path
  res
}

#' Semantic search over an embedded catalog.
#'
#' Embeds `query` and returns the top-k most cosine-similar chunks (via DuckDB's
#' native `list_cosine_similarity`). Run [okf_embed()] first.
#'
#' @param con An open DuckDB connection to an embedded okf catalog.
#' @param query Query string.
#' @param embedder An embedder function; defaults to [okf_ollama_embedder()].
#' @param k Number of results to return.
#' @return A data.frame with `path`, `title`, `chunk_id`, `score`, `text`.
#' @export
okf_rag <- function(con, query, embedder = NULL, k = 5L) {
  if (is.null(embedder)) embedder <- okf_ollama_embedder()
  qv <- embedder(query)[[1]]
  DBI::dbGetQuery(con, sprintf(
    "SELECT ch.path, c.title, ch.chunk_id,
            list_cosine_similarity(ch.embedding, %s) AS score, ch.text
     FROM okf_chunk ch JOIN okf_concept c USING (bundle_id, path)
     WHERE ch.embedding IS NOT NULL ORDER BY score DESC LIMIT %d",
    .okf_vec_lit(qv), as.integer(k)))
}
