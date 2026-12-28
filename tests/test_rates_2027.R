# =============================================================================
# test_rates_2027.R: the series crosses January 1 with the law of each day
# =============================================================================
# Run: Rscript tests/test_rates_2027.R
#
# SAIL reads a row as good only to December 31 of its effective_date's year, and
# 2027 already has dated changes: the wood duties and the Nicaragua duty rise on
# January 1, the Section 301 exclusions end and the maritime duties start on
# January 10, and heading 9903.91.05 rises on June 23 by an amount not announced.
# =============================================================================

suppressPackageStartupMessages({library(tidyverse); library(here)})
source(here('src', 'logging.R'))
source(here('src', 'helpers.R'))
source(here('src', 'parse_note_rules.R'))
source(here('src', 'legal_intervals.R'))
source(here('src', '03_parse_chapter99.R'))
source(here('src', '05_parse_policy_params.R'))
source(here('src', 'section301_revision.R'))

.pass <- 0L; .fail <- 0L
run_test <- function(desc, expr) {
  ok <- tryCatch({ force(expr); TRUE }, error = function(e) {
    message('  FAIL: ', desc, ' -- ', conditionMessage(e)); FALSE })
  if (ok) { message('  PASS: ', desc); .pass <<- .pass + 1L } else .fail <<- .fail + 1L
}

pp <- suppressMessages(load_policy_params())
calendar <- data.frame(revision = c('r1', 'r2'), effective_date = as.Date(c('2026-12-04', '2028-02-01')))

message('\n--- Windows ---')

run_test('January 1 opens a window even when no law changes that day', {
  s <- revision_legal_segments('r1', calendar[1, ], list(SERIES_HORIZON_END = as.Date('2028-03-01')))
  stopifnot(identical(as.character(s$valid_from), c('2026-12-04', '2027-01-01', '2028-01-01')),
            identical(as.character(s$valid_until), c('2026-12-31', '2027-12-31', '2028-03-01')))
})

run_test('a window printed as closing at 11:59 p.m. covers that whole day', {
  days <- legal_event_days(list(valid_until = '2027-01-09T23:59:00-05:00', possible_until = '2027-01-10T00:00:00-05:00'))
  stopifnot(identical(as.character(days), '2027-01-10'))
})

run_test('the horizon ends on a December 31, where SAIL stops reading the last row', {
  stopifnot(format(pp$SERIES_HORIZON_END, '%m-%d') == '12-31')
})

message('\n--- Wood duties (Proclamation 11000) ---')

wood <- pp$section_232_headings
run_test('25% through 2026, then 30% and 50%', {
  stopifnot(s232_heading_rate_on(wood$wood_furniture, '2026-12-31') == 0.25,
            s232_heading_rate_on(wood$wood_furniture, '2027-01-01') == 0.30,
            s232_heading_rate_on(wood$kitchen_cabinets, '2026-12-31') == 0.25,
            s232_heading_rate_on(wood$kitchen_cabinets, '2027-01-01') == 0.50,
            s232_heading_rate_on(wood$softwood, '2027-01-01') == 0.10)
  stopifnot('2027-01-01' %in% as.character(legal_event_days(pp)))
})

run_test('a step without its source stops the build', {
  bad <- list(default_rate = 0.25, rate_steps = list(list(effective_date = '2027-01-01', rate = 0.5)))
  stopifnot(inherits(try(s232_heading_rate_on(bad, '2027-01-01'), silent = TRUE), 'try-error'))
})

ch99 <- tribble(
  ~ch99_code, ~rate, ~general_raw, ~country_type, ~countries,
  '9903.76.01', 0.10, 'The duty provided in the applicable subheading + 10%', 'unknown', character(0),
  '9903.76.02', 0.25, 'The duty provided in the applicable subheading + 25%', 'unknown', character(0),
  '9903.76.03', 0.25, 'The duty provided in the applicable subheading + 25%', 'unknown', character(0),
  '9903.76.20', 0.10, 'The duty provided in the applicable subheading + 10%', 'specific', '4120',
  '9903.76.22', 0.15, '15%', 'specific', c('4280', '4279', '4330'),
  '9903.45.41', 0.15, '15%', 'specific', c('5800', '4280'),
  '9903.45.42', 0.10, 'The duty provided in the applicable subheading + 10%', 'specific', '4120',
  '9903.45.43', NA, 'The duty provided in the applicable subheading + $21/kg', 'all', character(0),
  '9903.45.44', NA, 'The duty provided in the applicable subheading + $100/kg', 'all', character(0),
  '9903.45.45', NA, 'The duty provided in the applicable subheading + $0.22/watt', 'all', character(0),
  '9903.45.46', NA, 'The duty provided in the applicable subheading + $0.38/watt', 'all', character(0),
  '9903.45.47', NA, 'The duty provided in the applicable subheading + $21/kg', 'all', character(0),
  '9903.45.48', NA, 'The duty provided in the applicable subheading + $100/kg', 'all', character(0),
  '9903.45.49', NA, 'The duty provided in the applicable subheading + $0.22/watt', 'all', character(0),
  '9903.45.50', NA, 'The duty provided in the applicable subheading + $0.38/watt', 'all', character(0)
) %>% mutate(description = '', exempt_countries = list(character(0)))

run_test('an agreement heading reaches every origin it names', {
  s <- suppressMessages(extract_section232_rates(ch99))
  eu <- s$wood_deal_rates %>% filter(ch99_code == '9903.76.22')
  stopifnot(setequal(eu$country, c('4280', '4279', '4330')), all(eu$rate == 0.15), all(eu$rate_type == 'floor'))
  uk <- s$wood_deal_rates %>% filter(ch99_code == '9903.76.20')
  stopifnot(identical(uk$country, '4120'), uk$rate_type == 'surcharge')
  stopifnot(setequal(s$polysilicon_deal_rates$country, c('5800', '4280', '4120')))
  # Revisions before the action have none, and still combine with the wood rates.
  s <- suppressMessages(extract_section232_rates(ch99 %>% filter(!grepl('^9903.45', ch99_code))))
  stopifnot(nrow(bind_rows(s$wood_deal_rates, s$polysilicon_deal_rates)) == nrow(s$wood_deal_rates))
})

run_test('the heading keeps its number while the schedule still prints 25%', {
  for (day in c('2026-12-31', '2027-01-01')) {
    m <- resolve_s232_program_headings(wood['kitchen_cabinets'], ch99, effective_date = day)
    stopifnot(m$status[is.na(m$country)] == 'ok')
  }
  printed <- ch99 %>% mutate(rate = if_else(ch99_code == '9903.76.03', 0.50, rate))
  m <- resolve_s232_program_headings(wood['kitchen_cabinets'], printed, effective_date = '2027-01-01')
  stopifnot(m$status[is.na(m$country)] == 'ok')
  m <- resolve_s232_program_headings(wood['kitchen_cabinets'], printed, effective_date = '2026-12-31')
  stopifnot(m$status[is.na(m$country)] == 'rate_mismatch')
})

message('\n--- Nicaragua (U.S. note 29) ---')

NOTE_29B <- paste(
  '(b) The additional rates of duty that apply to articles the product of Nicaragua under column 1-general of heading',
  '9903.89.01 shall be phased in as follows:',
  'If entered during the period from January 1, 2026, though December 31, 2026, ........ 0%',
  'If entered during the period from January 1, 2027, though December 31, 2027, ...... 10%',
  'If entered on or after January 1, 2028, ............................... 15%')

run_test('the phase-in is read from the note, open last stage included', {
  st <- extract_staged_rates(flatten_note_text(NOTE_29B))
  rate <- function(day) staged_rate_on(st, '9903.89.01', day)$rate
  stopifnot(nrow(st) == 3, rate('2026-12-31') == 0, rate('2027-01-01') == 0.10, rate('2027-12-31') == 0.10,
            rate('2028-01-01') == 0.15, rate('2031-06-01') == 0.15)
})

run_test('the revision extract carries it and opens a window on January 1', {
  st <- load_staged_note_rates('2026_rev_24')
  stopifnot(staged_rate_on(st, '9903.89.01', '2027-01-01')$rate == 0.10)
  stopifnot('2027-01-01' %in% as.character(legal_event_days(list(
    s = staged_rate_events(st, tibble(ch99_code = '9903.89.01'))))))
  stopifnot(length(staged_rate_events(st, tibble(ch99_code = '9903.88.01'))) == 0)
})

run_test('it is owed on top of everything, and only by Nicaragua', {
  row <- tibble(hts10 = '6109100012', country = c('2190', '2150'), base_rate = 0.165, rate_301 = 0.10)
  row <- apply_stacking_rules(zero_fill_authority_rates(row) %>% mutate(metal_share = 1))
  stopifnot(abs(row$total_rate - c(0.265, 0.165)) < 1e-12)
  row$rate_232 <- 0.25
  stopifnot(abs(apply_stacking_rules(row)$total_rate - c(0.515, 0.415)) < 1e-12)
})

run_test('an unclaimed entry still names the heading where all of the trade claims CAFTA-DR', {
  x <- enforce_rate_schema(tibble(hts10 = '6109100012', country = '2190', revision = 'r', base_rate = 0, rate_301 = 0,
                                  statutory_rate_301 = 0.10, ch99_src_301 = '9903.89.01'))
  x <- suppressMessages(resolve_ch99_codes(x, tibble(ch99_code = c('9903.89.01', '9903.88.01'), rate = c(0, 0.25))))
  stopifnot(x$ch99_code_301 == '9903.89.01')
  rule <- jsonlite::fromJSON(attach_duty_provenance(x)$ch99_rules_json)
  stopifnot(rule$program == 's301_nicaragua', rule$status == 'applied', rule$statutory_rate == 0.10)
  x$ch99_src_301 <- '9903.88.01'; x$statutory_rate_301 <- 0
  stopifnot(is.na(suppressMessages(resolve_ch99_codes(x, tibble(ch99_code = c('9903.89.01', '9903.88.01'), rate = c(0, 0.25))))$ch99_code_301))
})

message('\n--- Duties a row cannot price ---')

row <- function(...) enforce_rate_schema(tibble(hts10 = '8541430010', country = '5800', revision = 'r', base_rate = 0,
                                                rate_232 = 0.15, total_additional = 0.15, total_rate = 0.15, ...))
run_test('polysilicon never shows a total that leaves the per-unit duty out', {
  cfg <- wood$polysilicon
  x <- mark_s232_unsettled_scope(tibble(hts10 = c('8541430010', '0101210010')), '8541430010', cfg)
  stopifnot(identical(x$s232_scope_citation, c('s232_polysilicon_scope', NA)))
  stopifnot(is.na(row(calc_status = 'needs_manual_review', s232_scope_citation = cfg$scope_citation)$total_rate))
  # A Column 2 base is priced, the watts still are not.
  stopifnot(is.na(row(calc_status = 'needs_manual_review', s232_scope_citation = cfg$scope_citation,
                      base_rate_source = 'column2:ad_valorem')$total_rate))
  stopifnot(row(calc_status = 'ok')$total_rate == 0.15)
})

run_test('each product names its own per-unit headings, in the heading\'s words', {
  q <- s232_polysilicon_quantity_duties(c('8541430010', '8541420080', '3818000091', '2804610000'), wood$polysilicon, ch99, '5800')
  got <- function(h) sort(q$ch99_code[q$hts10 == h])
  stopifnot(identical(got('8541430010'), c('9903.45.46', '9903.45.50')), identical(got('8541420080'), c('9903.45.45', '9903.45.49')),
            identical(got('3818000091'), c('9903.45.44', '9903.45.48')), length(got('2804610000')) == 4)
  rules <- jsonlite::fromJSON(paste0('[', sub('^,', '', paste0(q$rule[q$hts10 == '8541430010'], collapse = '')), ']'))
  stopifnot(all(grepl('\\$0\\.38/watt$', rules$rate_text)), all(rules$status == 'potentially_applicable_requires_more_facts'))
  stopifnot(inherits(try(s232_polysilicon_quantity_duties('8541430010', wood$polysilicon, ch99[1:3, ], '5800'), silent = TRUE), 'try-error'))
})

run_test('its headings are Section 232, not the solar safeguard they sit beside', {
  stopifnot(classify_authority('9903.45.40') == 'section_232', classify_authority('9903.45.53') == 'section_232',
            classify_authority('9903.45.31') == 'section_201', classify_authority('9903.45.22') == 'section_201')
  stopifnot(classify_resolution_status('9903.45.41', 'specific') == 'handled_by_s232_polysilicon')
})

run_test('an increase announced without its amount states no rate from its day', {
  x <- list(actions = list(list(reporting_code = '9903.91.05', rate_unstated_from = '2027-06-23T00:00:00-04:00'),
                           list(reporting_code = '9903.91.01')))
  stopifnot(length(s301_unstated_rate_codes(x, '2027-06-22')) == 0,
            identical(s301_unstated_rate_codes(x, '2027-06-23'), '9903.91.05'),
            '2027-06-23' %in% as.character(legal_event_days(x)))
})

maritime_ch99 <- tibble(ch99_code = c('9903.91.12', '9903.91.14'), rate = 1,
  general_raw = c('The duty provided in subheadings 8716.39.00, 8716.90.30 or 8716.90.50 + 100%', 'The duty provided in the applicable subheading + 100%'))
maritime_scope <- tibble(program = 'maritime', hts10 = c('8716390090', '8426190000'), ch99_code = c('9903.91.12', '9903.91.14'),
                         country_scope = c('5700', 'all'))

run_test('cranes and chassis: the duty is a rule that needs the facts, for the origins it can reach', {
  m <- s301_maritime_duties(maritime_scope, maritime_ch99, c('5700', '5520'))
  stopifnot(setequal(paste(m$hts10, m$country), c('8716390090 5700', '8426190000 5700', '8426190000 5520')))
  rule <- jsonlite::fromJSON(paste0('[', sub('^,', '', m$rule[m$hts10 == '8426190000'][1]), ']'))
  stopifnot(rule$ch99_code == '9903.91.14', rule$status == 'potentially_applicable_requires_more_facts',
            grepl('\\+ 100%$', rule$rate_text), length(rule$required_user_inputs[[1]]) == 1, is.null(rule$statutory_rate))
  stopifnot(is.null(s301_maritime_duties(maritime_scope[0, ], maritime_ch99, '5700')))
})

run_test('a crane carries no total and never the 100%, whatever its base', {
  crane <- function(share, source = NA_character_) enforce_rate_schema(tibble(
    hts10 = '8426190000', country = '5520', revision = 'r', base_rate = 0, rate_s301fl = 0.125, total_additional = 0.125,
    total_rate = 0.125, calc_status = if (isTRUE(share == 0)) 'needs_manual_review' else 'ok', base_rate_source = source,
    modeled_s301_maritime_scope_share = share))
  stopifnot(is.na(crane(0)$total_rate), is.na(crane(0, 'column2:ad_valorem')$total_rate), crane(NA_real_)$total_rate == 0.125,
            crane(0)$rate_s301_maritime == 0)
  # The combine applies the rule to saved rows again.
  stopifnot(is.na(enforce_rate_schema(crane(0))$total_rate))
})

run_test('the rule reaches the row it is written for, once', {
  x <- enforce_rate_schema(tibble(hts10 = '8426190000', country = c('5700', '5520', '4280'), revision = 'r', base_rate = 0))
  x <- attach_duty_provenance(x, unsettled_duties = s301_maritime_duties(maritime_scope, maritime_ch99, c('5700', '5520')))
  stopifnot(identical(lengths(regmatches(x$ch99_rules_json, gregexpr('9903.91.14', x$ch99_rules_json))), c(1L, 1L, 0L)))
})

run_test('a cabinet number told to ask states the duty its origin would owe, outside the rate', {
  rows <- tibble(hts10 = '9403608093', country = c('5520', '4280'), rate_232 = c(0.5, 0.15), floor_rate_232 = c(NA, 0.15),
                 ch99_src_232 = c('9903.76.03', '9903.76.22'))
  d <- s232_fact_duties(rows, 's232_wood', list(needs_fact = utils::modifyList(wood$kitchen_cabinets$needs_fact, list(prefixes = '9403608093'))))
  rules <- jsonlite::fromJSON(paste0('[', sub('^,', '', paste0(d$rule, collapse = '')), ']'))
  stopifnot(identical(rules$ch99_code, c('9903.76.03', '9903.76.22')), identical(rules$statutory_rate, c(0.5, 0.15)),
            identical(rules$rate_type, c('surcharge', 'floor_static')), all(rules$status == 'potentially_applicable_requires_more_facts'))
  stopifnot(is.null(s232_fact_duties(rows, 's232_wood', list(needs_fact = list(prefixes = list())))))
  cfg <- wood$kitchen_cabinets$needs_fact
  stopifnot(cfg$scope_citation %in% UNSETTLED_S232_SCOPES, setequal(unlist(cfg$prefixes), intersect(unlist(cfg$prefixes), unlist(wood$kitchen_cabinets$prefixes))))
  stopifnot(additional_duty_unsettled(tibble(s232_scope_citation = c('s232_kitchen_cabinet_scope', NA, 's232_auto_parts_use_condition')))
            == c(TRUE, FALSE, FALSE))
})

run_test('polysilicon: only the numbers that settle it carry the percentage', {
  asked <- unlist(wood$polysilicon$needs_fact$prefixes)
  covered <- c('2804610000', '3818000020', '3818000040', '3818000045', '3818000050', '3818000091', '8541420010', '8541420080', '8541430010', '8541430080')
  d <- s232_fact_duties(tibble(hts10 = covered, country = '5880', rate_232 = 0.15, floor_rate_232 = 0.15, ch99_src_232 = '9903.45.41'),
                        's232_polysilicon', wood$polysilicon)
  stopifnot(setequal(d$hts10, c('2804610000', '3818000091', '8541420080', '8541430080')))
  # The per-unit duty of those numbers waits for the same answer; the others name only the amount and price.
  q <- s232_polysilicon_quantity_duties(covered, wood$polysilicon, ch99, '5880')
  stopifnot(setequal(q$hts10[grepl('is_polysilicon_or_made_from_polysilicon', q$rule)], d$hts10))
})

message('\n--- Quartz safeguard, second year ---')

run_test('a window that reaches August 15, 2027 lists both years, each with its dates', {
  q99 <- tibble(ch99_code = c('9903.45.30', '9903.45.31'), rate = c(0.25, 0.50))
  one <- suppressMessages(build_s201_quartz_candidates(q99, '2027-01-10', valid_until = '2027-06-22'))$candidates
  two <- suppressMessages(build_s201_quartz_candidates(q99, '2027-06-23', valid_until = '2027-12-31'))$candidates
  stopifnot(setequal(one$statutory_rate, c(0.25, 0.50)), setequal(two$statutory_rate, c(0.25, 0.50, 0.23, 0.49)))
  stopifnot(all(two$operative_from[two$statutory_rate %in% c(0.23, 0.49)] == '2027-08-15T00:01:00-04:00'))
})

cat('\n==================================================\nTests: ', .pass, ' passed, ', .fail, ' failed\n', sep = '')
if (.fail > 0) quit(status = 1)
