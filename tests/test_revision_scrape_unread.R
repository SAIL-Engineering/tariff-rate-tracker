# USITC's release list, not read: the scrape fails, says since when, and never calls the revision dates up to date.
suppressPackageStartupMessages({library(tidyverse); library(jsonlite); library(here)})
source('src/helpers.R')
source('src/01_scrape_revision_dates.R')

dir <- tempfile('unread_'); dir.create(dir)
answer <- function(name, body) { p <- file.path(dir, name); writeLines(body, p); p }
said <- character()
quietly <- function(expr) withCallingHandlers(expr, message = function(m) {
  said <<- c(said, conditionMessage(m)); invokeRestart('muffleMessage') })

# Unanswered, an error page, an empty list, a list that names no release: each is NULL.
stopifnot(is.null(quietly(suppressWarnings(fetch_usitc_releases(file.path(dir, 'absent.json'))))))
stopifnot(is.null(quietly(fetch_usitc_releases(answer('page.json', '<html>Access denied</html>')))))
stopifnot(is.null(quietly(fetch_usitc_releases(answer('empty.json', '[]')))))
stopifnot(is.null(quietly(fetch_usitc_releases(answer('unnamed.json',
  '[{"name": "2027HTSNew", "releaseStartDate": "01/01/2027", "status": "current"}]')))))
stopifnot(!any(grepl('up to date', said)))
# A list that was read still answers.
read <- quietly(fetch_usitc_releases(answer('read.json',
  '[{"name": "2026HTSRev24", "releaseStartDate": "12/07/2026", "status": "current"}]')))
stopifnot(identical(read$revision, '2026_rev_24'))
# The message names the source and the day.
stopifnot(grepl('Last read 2026-12-11', unread_message(answer('reads.json', '{"US": "2026-12-11"}')), fixed = TRUE))
stopifnot(grepl('No read is on record', unread_message(file.path(dir, 'absent.json')), fixed = TRUE))
stopifnot(grepl('hts.usitc.gov/reststop/releaseList', unread_message(), fixed = TRUE))
unlink(dir, recursive = TRUE)
cat('Tests: 9 passed, 0 failed\n')
