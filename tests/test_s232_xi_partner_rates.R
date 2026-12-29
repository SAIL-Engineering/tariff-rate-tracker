# =============================================================================
# test_s232_xi_partner_rates.R: the daily rates state 9903.82.22 (15% in total)
# =============================================================================
# Run: Rscript tests/test_s232_xi_partner_rates.R
#
# Note 16(c)(xi), mobile industrial equipment, owes + 25% (9903.82.09) except for
# the origins heading 9903.82.22 names, which owe 15% in total from June 8, 2026
# (Proclamation 11032 clause 2(b)). Real revisions through the path the build
# runs, on a few tariff numbers and every origin.
# =============================================================================

suppressPackageStartupMessages({library(tidyverse); library(here)})
for (f in c('logging.R', 'helpers.R', '03_parse_chapter99.R', '04_parse_products.R', '05_parse_policy_params.R',
            '06_calculate_rates.R', 'section232_revision.R')) source(here('src', f))

.pass <- 0L; .fail <- 0L
run_test <- function(desc, expr) {
  ok <- tryCatch({ force(expr); TRUE }, error = function(e) {
    message('  FAIL: ', desc, ' -- ', conditionMessage(e)); FALSE })
  if (ok) { message('  PASS: ', desc); .pass <<- .pass + 1L } else .fail <<- .fail + 1L
}

# Written out here on purpose: the build reads the heading, this checks the reading.
NAMED <- c(Argentina = '3570', Ecuador = '3310', `El Salvador` = '2110', Guatemala = '2050', Japan = '5880',
           `South Korea` = '5800', Liechtenstein = '4411', Switzerland = '4419', Taiwan = '5830', `United Kingdom` = '4120')
EU <- c('4330', '4231', '4870', '4791', '4910', '4351', '4099', '4470', '4050', '4279', '4280', '4840', '4370', '4190',
        '4759', '4490', '4510', '4239', '4730', '4210', '4550', '4710', '4850', '4359', '4792', '4700', '4010')
PARTNERS <- c(NAMED, EU)
CHINA <- '5700'; CANADA <- '1220'; MEXICO <- '2010'
countries <- read_csv(here('resources', 'census_codes.csv'), col_types = cols(.default = col_character()))$Code

Sys.setenv(SAIL_EMIT_NORMALIZED = '0')
duty_ledger_save <- function(...) invisible(NULL)
sources <- new.env()
# The schedule's own rows for these headings: list (xi), and (iv), (vii) and (x)
# as controls no list (xi) heading reaches.
HEADINGS <- c('7307', '7321', '8427', '8428', '8429', '8701', '8705')
read_source <- function(revision) {
  path <- here('data', 'hts_archives', paste0('hts_', revision, '.json'))
  raw <- jsonlite::fromJSON(path, simplifyVector = FALSE)
  numbers <- vapply(raw, function(row) row$htsno %||% '', character(1))
  heading <- substr(numbers[cummax(ifelse(nzchar(numbers), seq_along(numbers), 1L))], 1, 4)
  subset <- tempfile(fileext = '.json'); on.exit(unlink(subset))
  jsonlite::write_json(raw[heading %in% HEADINGS], subset, auto_unbox = TRUE, null = 'null')
  products <- parse_products(subset) %>%
    filter(substr(hts10, 1, 8) %in% c('84271040', '73079110', '84283200') |
             hts10 %in% c('8429521010', '8701955000', '8705100010', '7321190020'))
  list(products = products, ch99 = parse_chapter99(path, revision_id = revision))
}
rates_on <- function(revision, day, change = identity, policy = identity) {
  capture.output(r <- suppressWarnings(suppressMessages({
    if (is.null(sources[[revision]])) sources[[revision]] <- read_source(revision)
    s <- sources[[revision]]
    calculate_rates_for_revision(change(s$products), s$ch99, NULL, NULL, countries, revision, as.Date(day),
      s232_rates = extract_section232_rates(s$ch99), policy_params = policy(load_policy_params(use_policy_dates = TRUE)))
  })))
  r
}
listed <- function(r) grepl('"xi"', coalesce(r$s232_note16_lists_json, ''), fixed = TRUE)
at <- function(r, origins) r[listed(r) & r$country %in% origins, ]
near <- function(x, y) length(x) > 0 && !anyNA(x) && all(abs(x - y) < 1e-9)
rule_232 <- function(r) bind_rows(lapply(r$ch99_rules_json, function(j)
  jsonlite::fromJSON(j) %>% filter(authority == 'section_232')))

message('\n--- The heading ---')

run_test('it names 37 origins from Revision 10, and none before', {
  stopifnot(is.null(s232_xi_partner_heading(load_s232_note16_source('2026_rev_8'))))
  for (revision in c('2026_rev_10', '2026_rev_24')) {
    p <- s232_xi_partner_heading(load_s232_note16_source(revision))
    stopifnot(length(p$countries) == 37, setequal(p$countries, PARTNERS), identical(p$list_ids, 'xi'), p$rate == 0.15)
  }
})

run_test('changed terms stop the build', {
  x <- load_s232_note16_source('2026_rev_24')
  i <- which(vapply(x$headings, `[[`, character(1), 'code') == '9903.82.22')
  surcharge <- x; surcharge$headings[[i]]$formula_kind <- 'additional_ad_valorem'
  unnamed <- x; unnamed$headings[[i]]$description <- 'Derivative steel articles, as provided for in subdivision (c)(xi)'
  for (bad in list(surcharge, unnamed)) stopifnot(inherits(try(s232_xi_partner_heading(bad), silent = TRUE), 'try-error'))
})

message('\n--- The daily rates ---')

before <- rates_on('2026_rev_8', '2026-06-07')
run_test('June 7, 2026: + 25% for every origin, and no list (xi)', {
  lift <- before %>% filter(hts10 == '8427104000')
  stopifnot(nrow(lift) == length(countries), !any(listed(before)),
            near(lift$rate_232[lift$country != NAMED[['United Kingdom']]], 0.25), # 9903.82.05 is modeled for the UK
            near(lift$statutory_rate_232, 0.25), all(is.na(lift$floor_rate_232)))
})

for (case in list(c('2026_rev_10', '2026-06-08'), c('2026_rev_24', '2026-12-28'), c('2026_rev_24', '2027-01-02'))) {
  r <- rates_on(case[1], case[2])
  run_test(paste0(case[2], ': the 37 origins owe 15% in total, and only they'), {
    p <- at(r, PARTNERS)
    stopifnot(nrow(p) == 37 * n_distinct(p$hts10), n_distinct(p$hts10) >= 4,
              near(p$rate_232, 0.15), near(p$statutory_rate_232, 0.15), near(p$floor_rate_232, 0.15),
              near(p$total_additional, 0.15), near(p$total_rate, 0.15))
    # Column 1 is Free on every listed number, so 15% is the whole duty: an article
    # Section 232 covers owes no forced-labor or Section 338 duty, whatever the 232 rate.
    for (column in c('statutory_base_rate', 'rate_s301fl', 'statutory_rate_s301fl', 'rate_s338', 'rate_301'))
      stopifnot(near(p[[column]], 0))
    stopifnot(near(p$rate_232_steel, 0.15), all(rowSums(p[setdiff(S232_ACTION_RATE_COLS, 'rate_232_steel')]) == 0))
    rest <- at(r, setdiff(countries, PARTNERS))
    stopifnot(near(rest$rate_232, 0.25), near(rest$statutory_rate_232, 0.25), all(is.na(rest$floor_rate_232)))
  })
  run_test(paste0(case[2], ': the rule reads as the 15% total of list (x) does'), {
    ours <- rule_232(at(r, NAMED[['Japan']]))
    x <- rule_232(r %>% filter(hts10 == '8428320000', country == NAMED[['Japan']]))
    stopifnot(nrow(x) == 1, all(ours$rate_type == 'floor_static'), all(ours$floor_rate == 0.15),
              all(ours$statutory_rate == 0.15), all(ours$status == 'applied'))
    terms <- setdiff(names(x), 'statutory_rate')
    stopifnot(setequal(names(ours), names(x)), nrow(unique(bind_rows(ours[terms], x[terms]))) == 1)
    other <- rule_232(at(r, CHINA))
    stopifnot(all(other$rate_type == 'surcharge'), all(other$statutory_rate == 0.25), !'floor_rate' %in% names(other))
  })
  run_test(paste0(case[2], ': China, Canada and Mexico keep + 25%; other lists do not move'), {
    stopifnot(near(at(r, c(CANADA, MEXICO))$total_rate, 0.25), near(at(r, CHINA)$statutory_rate_232, 0.25))
    others <- r %>% filter(country %in% c(NAMED[['Japan']], EU[1]))
    stopifnot(near(others$rate_232[startsWith(others$hts10, '73079110')], 0.5),
              near(others$rate_232[others$hts10 == '7321190020'], 0.25),
              all(is.na(others$floor_rate_232[!listed(others) & others$hts10 != '8428320000'])))
  })
}

run_test('a column 1 rate is inside the 15%, and one above it leaves nothing to add', {
  # Every listed number is Free today, so the rate is set here.
  r <- at(rates_on('2026_rev_24', '2026-12-28', function(p) p %>%
    mutate(base_rate = case_when(hts10 == '8427104010' ~ 0.04, hts10 == '8429521010' ~ 0.2, TRUE ~ base_rate))), c(PARTNERS, CHINA))
  low <- r %>% filter(hts10 == '8427104010', country != CHINA); high <- r %>% filter(hts10 == '8429521010', country != CHINA)
  stopifnot(near(low$statutory_rate_232, 0.11), near(low$rate_232 + low$base_rate, 0.15), near(low$total_rate, 0.15),
            near(low$statutory_rate_s301fl, 0))
  # Part of Korea's trade claims KORUS, so the modeled column 1 rate is lower and the gap wider.
  stopifnot(low$base_rate[low$country == '5800'] < 0.04, low$rate_232[low$country == '5800'] > 0.11)
  stopifnot(near(high$statutory_rate_232, 0), near(high$floor_rate_232, 0.15), near(high$statutory_rate_s301fl, 0),
            near(high$rate_s301fl, 0))
  stopifnot(near(r$rate_232[r$country == CHINA], 0.25))
})

run_test('it ends when the Annex III rate does, December 31, 2027', {
  # Proclamation 11032 clause (2) ends both. No revision can be built for 2028 yet, so the end is moved here.
  stopifnot(load_policy_params(use_policy_dates = TRUE)$S232_ANNEXES$annexes$annex_3$sunset_date == '2027-12-31')
  p <- at(rates_on('2026_rev_24', '2026-12-28', policy = function(pp) {
    pp$S232_ANNEXES$annexes$annex_3$sunset_date <- '2026-12-27'; pp }), PARTNERS)
  stopifnot(near(p$rate_232, 0.25), all(is.na(p$floor_rate_232)))
})

cat('\n==================================================\nTests: ', .pass, ' passed, ', .fail, ' failed\n', sep = '')
if (.fail > 0) quit(status = 1)
