# Which HTS revisions are built from their own notes.
#
# From 2025 on, every rule is read from that revision's own Chapter 99 PDF and
# HTS export. Earlier revisions use the older product lists. This is the one
# place that says so: a year written into each reader sent the next January's
# Basic edition back to the pre-2025 lists.
SOURCE_BOUND_FROM_YEAR <- 2025L

#' TRUE for '2025_basic', '2026_rev_24', '2027_basic' and every later edition;
#' FALSE for earlier years, unprefixed names and anything else. Vectorized.
is_source_bound_revision <- function(revision) {
  named <- grepl('^[0-9]{4}_(basic|rev_[0-9]+)$', revision)
  year <- suppressWarnings(as.integer(substr(as.character(revision), 1, 4)))
  named & !is.na(year) & year >= SOURCE_BOUND_FROM_YEAR
}
