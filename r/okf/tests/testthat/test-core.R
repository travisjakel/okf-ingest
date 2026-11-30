# Deterministic, offline tests over a tiny inline bundle (no network, no Ollama).

make_bundle <- function(bad = FALSE) {
  d <- tempfile("okfb_"); dir.create(file.path(d, "sub"), recursive = TRUE)
  writeLines(c("---", "type: Index", "title: Home", "---", "# Home",
               "- [A](a.md)", "- [B](sub/b.md)"), file.path(d, "index.md"))
  writeLines(c("---", "type: Note", "title: A",
               "timestamp: 2026-01-01T00:00:00Z", "description: first note", "---",
               "# A", "see [B](sub/b.md)"), file.path(d, "a.md"))
  b_fm <- if (bad) c("---", "title: B", "---") else
                   c("---", "type: Note", "title: B", "description: second", "---")
  writeLines(c(b_fm, "# B"), file.path(d, "sub", "b.md"))
  d
}

test_that("ingest builds a catalog with concepts, links and validation", {
  res <- okf_ingest(make_bundle())
  on.exit(DBI::dbDisconnect(res$con, shutdown = TRUE))
  expect_equal(res$summary$n_concepts, 2L)        # a.md + sub/b.md (index.md reserved)
  expect_true(res$summary$conformant)
  expect_true("a.md" %in% okf_concepts(res$con)$path)
  expect_gt(nrow(okf_graph_df(res$con)), 0L)
})

test_that("graph helpers are deterministic and consistent", {
  res <- okf_ingest(make_bundle()); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  expect_true("a.md" %in% okf_backlinks(con, "sub/b.md"))
  im <- okf_impact(con, "sub/b.md")
  expect_true("a.md" %in% im$inbound)
  expect_identical(okf_clusters(con), okf_clusters(con))   # reproducible
  expect_match(okf_graph_json(con), "nodes")
  expect_match(okf_graph_mermaid(con), "graph LR")
})

test_that("a file with no type is not a concept, and doctor scores health", {
  d <- make_bundle(bad = TRUE)
  res <- okf_ingest(d); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  f <- okf_findings(con)
  # OKF v0.3, SPEC 3.2: skipped and reported, never an error.
  expect_true("not_a_concept" %in% f$rule)
  expect_false("missing_type" %in% f$rule)
  expect_true(res$summary$conformant)
  expect_equal(res$summary$n_concepts, 1L)
  expect_equal(res$summary$not_concepts, 1L)
  expect_identical(okf_read(d)$not_concepts, "sub/b.md")
  rep <- okf_doctor(con)
  expect_true(rep$score >= 0 && rep$score <= 100)
  expect_equal(rep$n_error, 0L)
  # untyped = "keep" is the extension that reads it as a concept anyway.
  rk <- okf_ingest(d, untyped = "keep")
  on.exit(DBI::dbDisconnect(rk$con, shutdown = TRUE), add = TRUE)
  expect_equal(rk$summary$n_concepts, 2L)
  expect_true("untyped_concept" %in% okf_findings(rk$con)$rule)
})

test_that("a duplicate key and reserved-file frontmatter are conformance errors", {
  d <- make_bundle()
  writeLines(c("---", "type: Note", "title: X", "title: Y", "---", "# X"), file.path(d, "dup.md"))
  writeLines(c("---", "title: sub index", "---", "# Sub"), file.path(d, "sub", "index.md"))
  writeLines(c("---", "title: log", "---", "# Log", "## not a date"), file.path(d, "log.md"))
  v <- okf_validate(okf_read(d))
  err <- sort(paste(v$path, v$rule)[v$severity == "error"])
  expect_identical(err, sort(c("dup.md duplicate_key", "log.md log_frontmatter",
                               "log.md log_heading_not_date", "sub/index.md index_frontmatter")))
})

test_that("trust counts only verification events at or after generated.at", {
  d <- make_bundle()
  writeLines(c("---", "type: Note", "title: T", "description: t",
               "generated: { by: agent/x, at: \"2026-06-20T00:00:00Z\" }",
               "verified:", "  - { by: \"human:ann\", at: \"2026-06-01T00:00:00Z\" }",
               "  - { by: \"process:nightly\", at: \"2026-06-25T00:00:00Z\" }",
               "status: archived", "---", "# T"), file.path(d, "t.md"))
  tr <- okf_trust(okf_read(d)); r <- tr[tr$path == "t.md", ]
  expect_identical(r$trust_tier, "machine-confirmed")
  expect_equal(r$n_verified, 2L); expect_equal(r$n_current, 1L)
  expect_false(r$is_current)                 # a status outside the vocabulary
  expect_identical(r$status_raw, "archived")
})

test_that("the root fallback for a bare path field follows the declared version", {
  mk <- function(ver) {
    d <- tempfile("okfv_"); dir.create(file.path(d, "c"), recursive = TRUE)
    writeLines(c(if (!is.null(ver)) c("---", sprintf("okf_version: \"%s\"", ver), "---"),
                 "# Home", "- [C](c/x.md)"), file.path(d, "index.md"))
    writeLines("SELECT 1", file.path(d, "q.sql"))
    writeLines(c("---", "type: Attested Computation", "title: X", "description: x",
                 "runtime: sql", "computation: q.sql", "---", "# X"), file.path(d, "c", "x.md"))
    okf_validate(okf_read(d))$rule
  }
  expect_true("path_root_relative" %in% mk(NULL))
  expect_true("path_root_relative" %in% mk("0.2"))
  expect_true("broken_reference" %in% mk("0.3"))
  expect_false("path_root_relative" %in% mk("0.3"))
})

test_that("html render produces files when commonmark is available", {
  skip_if_not_installed("commonmark")
  res <- okf_ingest(make_bundle()); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  out <- tempfile("okfsite_")
  okf_html(con, out)
  expect_true(file.exists(file.path(out, "index.html")))
  expect_true(file.exists(file.path(out, "sub", "b.html")))
  g <- tempfile(fileext = ".html"); okf_graph_html(con, g)
  expect_true(file.exists(g))
})

test_that("okf_rank is deterministic PPR and context can budget-fill by it", {
  res <- okf_ingest(make_bundle()); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  r1 <- okf_rank(con, "a.md", k = Inf)
  r2 <- okf_rank(con, "a.md", k = Inf)
  expect_identical(r1, r2)                       # deterministic
  expect_equal(r1$path[1], "a.md")               # seed ranks first
  expect_true(abs(sum(r1$score) - 1) < 1e-6)     # probability mass conserved
  expect_true(all(diff(r1$score) <= 0))          # sorted descending
  # unknown start errors
  expect_error(okf_rank(con, "nope.md"), "not found")
  # context rank="ppr" selects by score, excludes reserved, still respects budget
  ctx <- okf_context(con, start = "a.md", rank = "ppr")
  expect_equal(ctx$included[1], "a.md")
  expect_false("index.md" %in% ctx$included[-1]) # reserved not in ranked selection
})

test_that("query seeding: lexical seeds -> multi-seed PPR context", {
  res <- okf_ingest(make_bundle()); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  sd <- okf_seeds(con, "the first note about A")
  expect_true("a.md" %in% sd$path)               # title + body hits
  expect_true(all(sd$score > 0))
  # multi-seed rank conserves mass and honours weights
  rk <- okf_rank(con, c("a.md", "sub/b.md"), weights = c(3, 1), k = Inf)
  expect_true(abs(sum(rk$score) - 1) < 1e-6)
  expect_error(okf_rank(con, c("a.md"), weights = c(1, 2)), "weights")
  ctx <- okf_context(con, query = "first note")
  expect_true("a.md" %in% ctx$included)
  expect_true("a.md" %in% ctx$seeds)
  expect_error(okf_context(con, start = "a.md", query = "x"), "not both")
  expect_error(okf_context(con, query = "zzz qqq www"), "matched no concepts")
})

test_that("doctor: duplicate_identity, info severity, reviewed protection", {
  d <- tempfile("okfd_"); dir.create(d)
  writeLines(c("---","type: Index","title: Home","---","# H","- [A](a.md)","- [B](b.md)"),
             file.path(d, "index.md"))
  writeLines(c("---","type: Note","title: A","id: thing","timestamp: 2026/01/02","---","# A"),
             file.path(d, "a.md"))
  writeLines(c("---","type: Note","title: B","aliases: [Thing]","reviewed: true",
               "timestamp: 2026/01/02","---","# B"), file.path(d, "b.md"))
  res <- okf_ingest(d); con <- res$con
  rep <- okf_doctor(con)
  expect_true("duplicate_identity" %in% rep$issues$rule)   # id vs alias collision
  expect_true(rep$n_info >= 0)                             # info field present
  DBI::dbDisconnect(con, shutdown = TRUE)
  # doctor_fix normalizes a.md timestamp but must NOT touch reviewed b.md
  fx <- okf_doctor_fix(d)
  expect_true("a.md" %in% fx$path)
  expect_false("b.md" %in% fx$path)
  expect_true(grepl("2026/01/02", paste(readLines(file.path(d, "b.md")), collapse = "")))
})

test_that("okf_diff reports concept and graph deltas deterministically", {
  a <- make_bundle()
  b <- make_bundle()
  # identical trees -> identical diff
  d0 <- okf_diff(a, b)
  expect_true(d0$identical)
  # mutate b: change a body, change a type, retitle, add + remove a concept
  writeLines(c("---", "type: Note", "title: A",
               "timestamp: 2026-01-01T00:00:00Z", "description: first note", "---",
               "# A", "see [B](sub/b.md) and [C](c.md)"), file.path(b, "a.md"))
  writeLines(c("---", "type: Runbook", "title: B two", "description: second", "---",
               "# B"), file.path(b, "sub", "b.md"))
  writeLines(c("---", "type: Note", "title: C", "---", "# C"), file.path(b, "c.md"))
  d <- okf_diff(a, b)
  expect_false(d$identical)
  expect_equal(d$added, "c.md")
  expect_true("a.md" %in% d$changed)
  expect_equal(d$type_changed$path, "sub/b.md")
  expect_equal(d$type_changed$to, "Runbook")
  expect_equal(d$retitled$from, "B")
  expect_true(any(d$links_added$dst_path == "c.md"))
  # drift mode: catalog vs its own source dir is identical
  res <- okf_ingest(a)
  on.exit(DBI::dbDisconnect(res$con, shutdown = TRUE))
  expect_true(okf_diff(res$con, a)$identical)
  # reversed sides swap added/removed
  dr <- okf_diff(b, a)
  expect_equal(dr$removed, "c.md")
})

test_that("wikilinks resolve by id / alias / title and markdown is unchanged", {
  d <- tempfile("okfw_"); dir.create(d)
  writeLines(c("---","type: Index","title: Home","---","# Home","- [A](a.md)"), file.path(d, "index.md"))
  writeLines(c("---","type: Note","id: a1","title: Concept A","aliases: [Alpha]","---",
               "# A","see [[Concept B]] and [[b-id]]"), file.path(d, "a.md"))
  writeLines(c("---","type: Note","id: b-id","title: Concept B","---",
               "# B","back to [[Alpha]]; [[Nope]] missing"), file.path(d, "b.md"))
  res <- okf_ingest(d); con <- res$con
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE))
  lk <- okf_graph_df(con)
  res_of <- function(src, raw) lk$dst_path[lk$src_path == src & lk$dst_raw == raw]
  expect_equal(res_of("a.md", "Concept B"), "b.md")   # by title
  expect_equal(res_of("a.md", "b-id"), "b.md")         # by id
  expect_equal(res_of("b.md", "Alpha"), "a.md")        # by alias
  expect_true(is.na(res_of("b.md", "Nope")))           # unresolved
  expect_equal(res_of("index.md", "a.md"), "a.md")     # markdown link unchanged
  expect_equal(okf_extract_wikilinks("x [[Foo|bar]] y [[Baz]]"), c("Foo", "Baz"))
})
