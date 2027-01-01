# =============================================================================
# test_hts_2027_basic.R: the 2027 Basic Edition through the path the build runs
# =============================================================================
# Run: Rscript tests/test_hts_2027_basic.R
#
# The edition's own schedule and notes, a few tariff numbers and every origin, on
# each day the law changes. Expected rates are written out here from the sources,
# not read from the config the engine uses.
# =============================================================================

suppressPackageStartupMessages({library(tidyverse); library(here)})
for (f in c('logging.R', 'helpers.R', 'legal_intervals.R', 'parse_note_rules.R', '03_parse_chapter99.R', '04_parse_products.R',
            '05_parse_policy_params.R', '06_calculate_rates.R', 'section232_revision.R', 'section301_revision.R',
            'parse_general_note_3.R')) source(here('src', f))

.pass <- 0L; .fail <- 0L
run_test <- function(desc, expr) {
  ok <- tryCatch({ force(expr); TRUE }, error = function(e) {
    message('  FAIL: ', desc, ' -- ', conditionMessage(e)); FALSE })
  if (ok) { message('  PASS: ', desc); .pass <<- .pass + 1L } else .fail <<- .fail + 1L
}
near <- function(x, y) length(x) > 0 && !anyNA(x) && all(abs(x - y) < 1e-9)
REV <- '2027_basic'

message('\n--- Revision names ---')
run_test('2025 and every later edition is read from its own notes', {
  stopifnot(identical(is_source_bound_revision(c('2025_basic', '2026_rev_24', '2027_basic', '2027_rev_1', '2031_basic',
                                                 '2024_rev_10', 'rev_32', '2027_rev_', NA)),
                      c(TRUE, TRUE, TRUE, TRUE, TRUE, FALSE, FALSE, FALSE, FALSE)))
  code <- list.files(here('src'), pattern = '[.](R|py)$', full.names = TRUE)
  stopifnot(!any(vapply(code, function(f) any(grepl('202[56]', readLines(f, warn = FALSE), fixed = TRUE)), logical(1))))
})

countries <- read_csv(here('resources', 'census_codes.csv'), col_types = cols(.default = col_character()))$Code
Sys.setenv(SAIL_EMIT_NORMALIZED = '0')
duty_ledger_save <- function(...) invisible(NULL)
PICK <- c('74031100', '74031200', '74031300', '74031900', '74032100', '74032200', '74032901', '74071030', '74020000',
          '27011100', '27011200', '76169951', '85369085', '87082951', '84139190', '84798995',
          '94034090', '94016160', '61091000', '84261900', '87163900', '85423100', '84271040')
read_source <- function(revision) {
  path <- here('data', 'hts_archives', paste0('hts_', revision, '.json'))
  raw <- jsonlite::fromJSON(path, simplifyVector = FALSE)
  numbers <- vapply(raw, function(row) row$htsno %||% '', character(1))
  heading <- substr(numbers[cummax(ifelse(nzchar(numbers), seq_along(numbers), 1L))], 1, 4)
  subset <- tempfile(fileext = '.json'); on.exit(unlink(subset))
  jsonlite::write_json(raw[heading %in% unique(substr(PICK, 1, 4))], subset, auto_unbox = TRUE, null = 'null')
  products <- parse_products(subset) %>% filter(substr(hts10, 1, 8) %in% PICK)
  list(products = products, ch99 = parse_chapter99(path, revision_id = revision), usmca = extract_usmca_eligibility(raw))
}
# Parsing Chapter 99 takes a minute or two a revision, so both are read at once.
parallel_or_stop <- function(x, f) {
  out <- parallel::mclapply(x, function(i) { capture.output(r <- suppressWarnings(suppressMessages(f(i)))); r }, mc.cores = length(x))
  bad <- vapply(out, inherits, logical(1), 'try-error')
  if (any(bad)) stop(out[[which(bad)[1]]])
  setNames(out, x)
}
sources <- parallel_or_stop(c('2026_rev_24', REV), read_source)

message('\n--- Windows ---')
pp <- suppressMessages(load_policy_params(use_policy_dates = TRUE))
calendar <- suppressMessages(load_revision_dates(use_policy_dates = TRUE))
run_test('the calendar holds the edition after Revision 24, from January 1', {
  i <- match(REV, calendar$revision)
  stopifnot(calendar$effective_date[i] == as.Date('2027-01-01'), calendar$revision[i - 1] == '2026_rev_24')
})
s301 <- load_s301_revision_source(REV, download = FALSE)
run_test('a window opens on each day the law changes, and the last ends on December 31', {
  w <- revision_legal_segments(REV, calendar, pp, list(section301 = s301,
    staged = staged_rate_events(load_staged_note_rates(REV), sources[[REV]]$ch99)))
  stopifnot(identical(as.character(w$valid_from), c('2027-01-01', '2027-01-10', '2027-01-11', '2027-06-23')),
            identical(as.character(tail(w$valid_until, 1)), '2027-12-31'))
  before <- revision_legal_segments('2026_rev_24', calendar, pp, list(section301 = s301))
  stopifnot(identical(as.character(before$valid_from), '2026-12-04'), identical(as.character(before$valid_until), '2026-12-31'))
})

message('\n--- Real rows ---')
day_rates <- parallel_or_stop(c('2026-12-31', '2027-01-01', '2027-01-09', '2027-01-10', '2027-01-11', '2027-06-23'), function(day) {
  revision <- if (day < '2027-01-01') '2026_rev_24' else REV
  s <- sources[[revision]]
  calculate_rates_for_revision(s$products, s$ch99, NULL, s$usmca, countries, revision, as.Date(day),
    s232_rates = extract_section232_rates(s$ch99), policy_params = pp)
})
dec31 <- day_rates[['2026-12-31']]; jan1 <- day_rates[['2027-01-01']]; jan9 <- day_rates[['2027-01-09']]
jan10 <- day_rates[['2027-01-10']]; jan11 <- day_rates[['2027-01-11']]; jun23 <- day_rates[['2027-06-23']]
of <- function(r, code, origin = countries) r[startsWith(r$hts10, code) & r$country %in% origin, ]

run_test('every product has one row for every origin', {
  stopifnot(nrow(jan1) == dplyr::n_distinct(jan1$hts10) * length(countries), !anyDuplicated(jan1[c('hts10', 'country')]))
})
REFINED <- c('74031100', '74031200', '74031300', '74031900', '74032100', '74032200', '74032901')
run_test('refined copper owes 15% from January 1, from every origin, Canada and the UK included', {
  for (code in REFINED) {
    x <- of(jan1, code)
    stopifnot(near(x$rate_232, 0.15), near(x$statutory_rate_232, 0.15), all(x$ch99_code_232 == '9903.82.27'))
  }
  stopifnot(near(of(dec31, '7403')$rate_232, 0))
  rule <- jsonlite::fromJSON(of(jan1, '74031100', '3370')$ch99_rules_json)
  rule <- rule[rule$ch99_code == '9903.82.27', ]
  stopifnot(nrow(rule) == 1, rule$status == 'applied', rule$statutory_rate == 0.15, rule$program == 's232_refined_copper')
})
run_test('it is on full value, adds to the total once, and changes no other duty', {
  a <- of(dec31, '7403'); b <- of(jan1, '7403')
  i <- match(paste(b$hts10, b$country), paste(a$hts10, a$country)); a <- a[i, ]
  moved <- b$total_rate - a$total_rate
  nicaragua <- b$country == '2190'
  stopifnot(near(moved[!nicaragua & !is.na(moved)], 0.15), sum(!is.na(moved)) > 1000)
  for (col in c('rate_301', 'rate_s301fl', 'rate_s301br')) stopifnot(near(b[[col]][!nicaragua], a[[col]][!nicaragua]))
})
run_test('unrefined copper stays out, and copper bars keep 50%', {
  stopifnot(near(of(jan1, '7402')$rate_232, 0), near(of(jan1, '74071030', c('5700', '1220', '2010'))$rate_232, 0.5))
})
run_test('anthracite: nothing to January 10, then 100%, 10% for the UK, 15% in total for the partners', {
  for (r in list(jan1, jan10)) stopifnot(near(of(r, '27011100')$rate_232, 0))
  partners <- c('5880', '4411', '5800', '4419', '5830', pp$EU27_CODES)
  x <- of(jan11, '27011100')
  stopifnot(near(x$rate_232[x$country == '4120'], 0.10), all(x$ch99_code_232[x$country == '4120'] == '9903.82.66'),
            near(x$rate_232[x$country %in% partners], 0.15), near(x$total_rate[x$country %in% partners], 0.15),
            all(x$ch99_code_232[x$country %in% partners] == '9903.82.67'), sum(x$country %in% partners) == 32)
  rest <- x[!x$country %in% c('4120', partners), ]
  stopifnot(near(rest$rate_232, 1), all(rest$ch99_code_232 == '9903.82.65'), near(of(jan11, '27011200')$rate_232, 0))
})
run_test('numbers split on January 1 keep the metals duty of the number they came from', {
  for (pair in list(c('7616995155', 0.5), c('7616995191', 0.5), c('8536908540', 0.25), c('8536908590', 0.25), c('8413919059', 0.25))) {
    x <- of(jan1, pair[1], '5700')
    rule <- jsonlite::fromJSON(x$ch99_rules_json) %>% filter(authority == 'section_232')
    stopifnot(nrow(x) == 1, near(x$rate_232, as.numeric(pair[2])), nrow(rule) == 1, rule$status == 'applied',
              near(rule$statutory_rate, as.numeric(pair[2])))
  }
  # An automobile part keeps the parts rate (25%, less the modeled assembly credit), whichever list its number is on.
  stopifnot(near(of(jan1, '8708295150', '5700')$rate_232, of(dec31, '8708295150', '5700')$rate_232))
  stopifnot(near(of(dec31, '7616995190', '5700')$rate_232, 0.5), near(of(dec31, '8536908585', '5700')$rate_232, 0.25))
})
run_test('a listed number still in the schedule is never replaced', {
  stopifnot(length(carry_statistical_transfers('7616995190', c('7616995155', '7616995191'))) == 2,
            length(carry_statistical_transfers('7616995130', c('7616995155', '7616995191'))) == 0)
  m <- s232_note16_matches(list(lists = list(list(id = 'ii', includes = list('7616995190'), metal = 'aluminum', derivative = FALSE,
    locator = 'l', source_text_sha256 = 's')), sources = list(list(sha256 = 'a'), list(sha256 = 'b'))), c('7616995190', '7616995191'))
  stopifnot(identical(m$hts10, '7616995190'))
})
run_test('USMCA goods owe the metals duties in full; vehicles keep their relief', {
  x <- jan1[jan1$country %in% c('1220', '2010') & jan1$s232_annex %in% c('annex_1a', 'annex_1b'), ]
  metals <- x[!startsWith(x$hts10, '8708'), ]
  stopifnot(nrow(metals) > 10, near(metals$rate_232, metals$statutory_rate_232))
  x <- jan1[jan1$country %in% c('1220', '2010') & jan1$s232_annex %in% 'annex_3' & !is.na(jan1$total_rate), ]
  if (nrow(x)) stopifnot(near(x$rate_232, pmax(0, 0.15 - x$base_rate)))
})
run_test('wood rises to 50% and 30% though the edition prints 25%, and not for the partners', {
  stopifnot(near(of(dec31, '9403409060', '5520')$rate_232, 0.25), near(of(jan1, '9403409060', '5520')$rate_232, 0.5),
            near(of(jan1, '9401616011', '5520')$rate_232, 0.3), near(of(jan1, '9403409060', '4280')$rate_232, 0.15),
            near(of(jan1, '9403409060', '4120')$rate_232, 0.1))
})
run_test('Nicaragua owes 10%, once', {
  x <- of(jan1, '6109100012', '2190')
  stopifnot(near(x$statutory_rate_301, 0.1), x$ch99_code_301 == '9903.89.01', near(of(dec31, '6109100012', '2190')$statutory_rate_301, 0))
  rules <- jsonlite::fromJSON(x$ch99_rules_json)
  stopifnot(sum(rules$ch99_code == '9903.89.01') == 1, rules$statutory_rate[rules$ch99_code == '9903.89.01'] == 0.1)
  stopifnot(near(of(jan1, '6109100012', '2150')$statutory_rate_301, 0))
})
run_test('China keeps its own Section 301 lists', {
  for (code in c('61091000', '85423100', '84271040')) {
    a <- of(dec31, code, '5700'); b <- of(jan1, code, '5700')
    stopifnot(nrow(b) > 0, all(b$rate_301 > 0), near(sort(b$rate_301), sort(a$rate_301)))
  }
})
run_test('exclusion 9903.88.69 is offered on January 9 and gone on January 10', {
  stopifnot(grepl('9903.88.69', of(jan9, '9401616011', '5700')$ch99_rules_json, fixed = TRUE),
            !grepl('9903.88.69', of(jan10, '9401616011', '5700')$ch99_rules_json, fixed = TRUE))
})
run_test('maritime duties start on January 10 as a question, without a total', {
  for (x in list(c('8426190000', '9903.91.14'), c('8716390090', '9903.91.12'))) {
    a <- of(jan9, x[1], '5700'); b <- of(jan10, x[1], '5700')
    stopifnot(!is.na(a$total_rate), !grepl(x[2], a$ch99_rules_json, fixed = TRUE), is.na(b$total_rate), grepl(x[2], b$ch99_rules_json, fixed = TRUE))
  }
})
run_test('processors from China have no total from June 23, when 9903.91.05 rises by an unstated amount', {
  stopifnot(!is.na(of(jan11, '8542310040', '5700')$total_rate), is.na(of(jun23, '8542310040', '5700')$total_rate))
})

message('\n--- Lists ---')
run_test('Rwanda and South Africa leave AGOA on January 1, and keep GSP', {
  g <- read_csv(here('resources', 'gn_program_countries.csv'), col_types = cols(.default = 'c')) %>% filter(census_code %in% c('7690', '7910'))
  stopifnot(identical(sort(unique(g$symbol[g$revision == REV])), 'A'), setequal(g$symbol[g$revision == '2026_rev_24'], c('A', 'D')))
})
run_test('a printed heading must agree with the proclamation', {
  row <- function(rate) list(list(htsno = '9903.82.26', general = ''), list(htsno = '9903.82.27', general = paste0('The duty provided in the applicable subheading + ', rate, '%')),
    list(htsno = '9903.99.99', general = ''))
  stopifnot(length(suppressMessages(add_proclaimed_headings(row(15), '2027_rev_1'))) == 6,
            inherits(try(add_proclaimed_headings(row(10), '2027_rev_1'), silent = TRUE), 'try-error'),
            length(add_proclaimed_headings(row(15), '2026_rev_24')) == 3)
})

message('\n', .pass, ' passed, ', .fail, ' failed')
if (.fail > 0) quit(status = 1)
