# =============================================================================
# Step 05: Parse Policy Parameters from HTS JSON
# =============================================================================
#
# Extracts tariff policy parameters directly from the HTS source data:
#   1. IEEPA country-specific reciprocal rates (from 9903.01.43-75 and 9903.02.xx)
#   2. USMCA eligibility per product (from the 'special' field)
#
# Output:
#   - data/processed/ieepa_country_rates.csv: Country-rate pairs by phase
#   - data/processed/usmca_products.csv: HTS10 x USMCA eligibility
#
# =============================================================================

if(!exists('is_source_bound_revision',mode='function')) source(here::here('src/revision_ids.R'))
library(tidyverse)
library(jsonlite)
source(here::here("src","ieepa_actions.R"))
source(here::here("src","ieepa_fentanyl.R"))
source(here::here('src/section122_revision.R'))

# =============================================================================
# Constants (loaded from YAML)
# =============================================================================

# Country code constants — centralized in helpers.R, loaded from YAML with fallback
.cc <- get_country_constants()
EU27_CODES   <- .cc$EU27_CODES
EU27_NAMES   <- .cc$EU27_NAMES
ISO_TO_CENSUS <- .cc$ISO_TO_CENSUS

# =============================================================================
# Country Name Matching
# =============================================================================

#' Build a mapping from country names (as used in HTS descriptions) to Census codes
#'
#' Augments the census_codes.csv with common aliases used in HTS text.
#'
#' @param census_path Path to census_codes.csv
#' @return Named vector: name (lowercase) -> Census code
build_country_lookup <- function(census_path) {
  census <- read_csv(census_path, col_types = cols(.default = col_character()))

  # Start with official names (lowercase)
  lookup <- setNames(census$Code, tolower(census$Name))
  curated <- read_csv(here::here('resources/country_name_aliases.csv'),col_types=cols(.default=col_character()))
  if(anyNA(curated)||any(!curated$census_code %in% census$Code))stop('Invalid sourced Census country alias')
  lookup <- c(lookup,setNames(curated$census_code,tolower(curated$gn_name)))

  # Add common aliases used in HTS descriptions
  aliases <- c(
    'south korea' = '5800', 'korea' = '5800', 'republic of korea' = '5800',
    'north korea' = '5790', 'democratic people\'s republic of korea' = '5790',
    'russia' = '4621', 'russian federation' = '4621',
    'uk' = '4120', 'great britain' = '4120', 'united kingdom' = '4120',
    'uae' = '5200', 'united arab emirates' = '5200',
    'dr congo' = '7660', 'democratic republic of the congo' = '7660',
    'congo (brazzaville)' = '7630', 'republic of the congo' = '7630',
    "cote d'ivoire" = '7480', "c\u00f4te d'ivoire" = '7480', 'ivory coast' = '7480',
    'burma' = '5460', 'myanmar' = '5460',
    'laos' = '5530',
    'taiwan' = '5830',
    'vietnam' = '5520', 'viet nam' = '5520',
    'hong kong' = '5820', 'macau' = '5660', 'macao' = '5660',
    'brunei' = '5610',
    'east timor' = '5601', 'timor-leste' = '5601',
    'eswatini' = '7990', 'swaziland' = '7990',
    'gambia' = '7420',
    'bosnia' = '4793', 'bosnia and herzegovina' = '4793',
    'trinidad' = '2740', 'trinidad and tobago' = '2740',
    'antigua' = '2484', 'antigua and barbuda' = '2484',
    'saint kitts' = '2483', 'st. kitts' = '2483', 'saint kitts and nevis' = '2483',
    'saint lucia' = '2487', 'st. lucia' = '2487',
    'saint vincent' = '2488', 'st. vincent' = '2488',
    'equatorial guinea' = '7450',
    'papua new guinea' = '6040',
    'philippines' = '5650',
    'north macedonia' = '4794'
  )

  qualified <- .qualified_country_names()
  qualified_codes <- census$Code[match(qualified$canonical_name,census$Name)]
  lookup <- c(lookup, aliases,setNames(qualified_codes,tolower(qualified$qualified_name)))
  return(lookup)
}


#' Extract country names from an HTS Ch99 description
#'
#' Parses descriptions like:
#'   "...articles the product of South Korea, as provided for..."
#'   "...articles the product of Algeria, Nauru, or South Africa, as provided for..."
#'   "...article the product of the European Union with an ad valorem..."
#'
#' @param description Full description text
#' @return Character vector of country names (as found in text)
extract_countries_from_description <- function(description) {
  if (is.na(description) || description == '') return(character(0))

  countries_text <- NULL

  # Pattern 1: "product of [COUNTRIES], as provided"
  match1 <- str_match(
    description,
    regex('product of\\s+(.+?)\\s*,\\s*as provided', ignore_case = TRUE)
  )

  if (!is.na(match1[1, 1])) {
    candidate <- match1[1, 2]
    # If text contains qualifiers, extract country name before the qualifier
    if (grepl('with an ad valorem|rate of duty|column 1|that are', candidate, ignore.case = TRUE)) {
      qual_match <- str_match(
        candidate,
        regex('^(.+?)\\s+(?:with|that|where|except)', ignore_case = TRUE)
      )
      if (!is.na(qual_match[1, 1])) {
        countries_text <- qual_match[1, 2]
      }
    } else {
      countries_text <- candidate
    }
  }

  # Pattern 2: "product of [COUNTRY] that are|with|where|as specified" (no "as provided")
  if (is.null(countries_text)) {
    match2 <- str_match(
      description,
      regex('product[s]? of\\s+(.+?)\\s+(?:that are|with an|where|except|as specified|as provided|enumerated)',
            ignore_case = TRUE)
    )
    if (!is.na(match2[1, 1])) {
      countries_text <- match2[1, 2]
    }
  }

  if (is.null(countries_text)) return(character(0))

  # Handle "including X and Y" → extract X, Y
  countries_text <- gsub('including\\s+', '', countries_text)
  qualified <- .protect_qualified_country_names(countries_text)
  countries_text <- qualified$text

  # Protect compound country names before splitting on "and"
  compound_subs <- c(
    'Bosnia and Herzegovina' = 'Bosnia_AND_Herzegovina',
    'Trinidad and Tobago' = 'Trinidad_AND_Tobago',
    'Antigua and Barbuda' = 'Antigua_AND_Barbuda',
    'Saint Kitts and Nevis' = 'Saint_Kitts_AND_Nevis',
    'Saint Vincent and the Grenadines' = 'Saint_Vincent_AND_the_Grenadines',
    'Sao Tome and Principe' = 'Sao_Tome_AND_Principe'
  )
  for (i in seq_along(compound_subs)) {
    countries_text <- gsub(names(compound_subs)[i], compound_subs[i],
                           countries_text, ignore.case = TRUE)
  }

  # Split on ", " or " or " or ", or " or " and "
  parts <- str_split(countries_text, '\\s*,\\s*(?:or\\s+)?|\\s+or\\s+|\\s+and\\s+')[[1]]
  parts <- qualified$restore(parts)

  # Restore compound names
  parts <- gsub('_AND_', ' and ', parts)
  parts <- gsub('_and_', ' and ', parts)

  parts <- trimws(parts)
  parts <- parts[parts != '' & !grepl('^except', parts, ignore.case = TRUE)]

  # Strip leading "the " from country names
  parts <- gsub('^the\\s+', '', parts)

  # Handle parenthetical aliases: "Myanmar (Burma)" → "Myanmar"
  parts <- gsub('\\s*\\([^)]+\\)', '', parts)

  # Normalize special characters
  parts <- gsub('\u2018|\u2019|`', "'", parts)  # smart quotes to apostrophe

  # Filter out catch-all entries and member-country references
  parts <- parts[!grepl('^any country|^member countries', parts, ignore.case = TRUE)]

  # Reject fragments that are tariff STRUCTURE, not origins. The "product of
  # (.+?) that are|where|..." pattern is greedy enough to swallow classification
  # language when a heading does not actually name a country: 9903.01.81 and
  # .86 yielded "classified in the subheadings", which then travelled onward as
  # if it were a country. An invented origin is worse than none — it silently
  # scopes a duty to a country that does not exist.
  structural <- paste0(
    'classified|subheading|heading|chapter\\b|provided for|described in|',
    '\\bnote\\b|enumerated|this subchapter|preceding|such goods|the foregoing'
  )
  dropped <- parts[grepl(structural, parts, ignore.case = TRUE)]
  if (length(dropped) > 0) {
    warning('Discarded non-country fragment(s) from origin text: ',
            paste(sprintf('"%s"', dropped), collapse = ', '),
            call. = FALSE)
  }
  parts <- parts[!grepl(structural, parts, ignore.case = TRUE)]

  return(parts)
}


#' Match country names to Census codes
#'
#' @param country_names Vector of country names from HTS text
#' @param lookup Named vector from build_country_lookup()
#' @return Tibble with name and census_code columns
match_countries <- function(country_names, lookup) {
  tibble(
    country_name = country_names,
    census_code = map_chr(country_names, function(name) {
      code <- lookup[tolower(name)]
      if (is.na(code)) {
        # Shared exact/aliased and unambiguous resolution. Arbitrary substring
        # selection can assign an unknown or ambiguous origin to another state.
        resolved <- resolve_country_name(name)
        if (length(resolved)==1L) code <- resolved
      }
      as.character(code)
    })
  )
}


# =============================================================================
# IEEPA Reciprocal Rate Extraction
# =============================================================================

#' Extract IEEPA country-specific rates from HTS JSON
#'
#' Parses 9903.01.43-75 (Phase 1, April 9 "Liberation Day" rates)
#' and 9903.02.02-81 (Phase 2, August 7 reinstated rates).
#'
#' Rate types:
#'   - "surcharge": "+X%" additional duty on top of base rate (most countries)
#'   - "floor": "X%" flat rate that replaces base rate when base < X (EU, Japan, S. Korea)
#'   - "passthrough": base rate only, no additional duty (high-duty goods for floor countries)
#'
#' @param hts_raw Parsed HTS JSON (list)
#' @param country_lookup Named vector from build_country_lookup()
#' @return Tibble with ch99_code, rate, rate_type, phase, country_name, census_code
extract_ieepa_rates <- function(hts_raw, country_lookup, effective_date = NULL) {
  message('Extracting IEEPA country-specific rates...')

  # Filter to IEEPA entries
  ieepa_items <- Filter(function(x) {
    htsno <- x$htsno %||% ''
    # Phase 1: 9903.01.43-76 (reciprocal, including Lesotho)
    # Country-specific EOs: note 2(x)/(z), identified from description
    # Phase 2: 9903.02.02-81 (August 7 reinstatement)
    # Swiss/Liechtenstein framework: 9903.02.82-91 (EO 14346, 15% floor)
    grepl('^9903\\.01\\.(4[3-9]|[5-8][0-9])$', htsno) ||
      grepl('^9903\\.02\\.(0[2-9]|[1-8][0-9]|9[01])$', htsno)
  }, hts_raw)

  # Date-gate entries whose description specifies a future legal activation
  # ("...effective with respect to entries on or after [DATE]..."). Same
  # pattern as filter_active_ch99 in helpers.R but applied to the raw JSON
  # since IEEPA extraction predates the parsed ch99_data filter step.
  if (!is.null(effective_date)) {
    rev_date <- as.Date(effective_date)
    n_before <- length(ieepa_items)
    ieepa_items <- Filter(function(x) {
      desc <- x$description %||% ''
      offset <- extract_effective_date_offset(desc)
      is.na(offset) || offset <= rev_date
    }, ieepa_items)
    n_dropped <- n_before - length(ieepa_items)
    if (n_dropped > 0) {
      message('  Dropping ', n_dropped, ' IEEPA entr',
              if (n_dropped == 1) 'y' else 'ies',
              ' not yet legally active at ', rev_date)
    }
  }

  # Annex I country headings (9903.01.43-.76) carry no activation date in
  # their own text but did not apply before April 9, 2025 (EO 14257 Annex I;
  # CSMS 64680374). Before that, every country owed the 10% baseline.
  if (!is.null(effective_date)) {
    ranges <- tryCatch(yaml::read_yaml(here::here('config', 'policy_params.yaml'))$authority_ranges,
                       error = function(e) NULL)
    # An action in force before the HTS revision that first prints it (Brazil
    # +40% from August 6, 2025; first printed August 7): take its heading from
    # that later revision for the days it already applied.
    present <- vapply(ieepa_items, function(x) x$htsno %||% '', character(1))
    for (carry in ranges$ieepa_carried_forward_headings %||% list()) {
      if (carry$heading %in% present) next
      if (as.Date(effective_date) < as.Date(substr(carry$effective_at, 1, 10))) next
      src <- here::here('data', 'hts_archives', paste0('hts_', carry$source_revision, '.json'))
      if (!file.exists(src)) stop('Carried-forward IEEPA heading source missing: ', src)
      item <- Filter(function(x) identical(x$htsno, carry$heading), jsonlite::fromJSON(src, simplifyVector = FALSE))
      if (length(item) != 1L) stop('Carried-forward IEEPA heading not found: ', carry$heading, ' in ', carry$source_revision)
      ieepa_items <- c(ieepa_items, item)
      message('  Carried forward ', carry$heading, ' from ', carry$source_revision, ' (in force ', carry$effective_at, ')')
    }
    phase1_from <- ranges$ieepa_phase1_range$effective_date
    if (is.null(phase1_from)) stop('IEEPA Annex I effective date missing from policy_params.yaml')
    if (as.Date(effective_date) < as.Date(phase1_from)) {
      n_before <- length(ieepa_items)
      ieepa_items <- Filter(function(x) !grepl('^9903\\.01\\.(4[3-9]|[5-6][0-9]|7[0-6])$', x$htsno %||% ''),
                            ieepa_items)
      if (length(ieepa_items) < n_before)
        message('  Dropping ', n_before - length(ieepa_items),
                ' Annex I country heading(s) not in force before ', phase1_from)
    }
  }

  message('  IEEPA tier entries found: ', length(ieepa_items))

  if (length(ieepa_items) == 0) {
    empty <- tibble(ch99_code=character(),rate=numeric(),rate_type=character(),
      phase=character(),terminated=logical(),country_name=character(),census_code=character(),
      source_description=character(),duty_expression=character(),source_heading_sha256=character())
    attr(empty,'universal_baseline') <- ieepa_universal_baseline(hts_raw)
    attr(empty,'country_exclusions') <- ieepa_reciprocal_country_exclusions(hts_raw,country_lookup)
    return(empty)
  }

  # Parse each entry
  results <- map_dfr(ieepa_items, function(item) {
    ch99_code <- item$htsno %||% NA_character_
    general <- item$general %||% ''
    description <- item$description %||% ''

    # Parse rate and rate_type
    # "+X%" = surcharge (additional duty)
    # "X%" without "+" = floor (total duty replaces base if base < X)
    # "The duty provided..." or "Free" = passthrough (no additional duty)
    surcharge_match <- str_match(general, '\\+\\s*([0-9.]+)%')
    floor_match <- str_match(general, '^\\s*([0-9.]+)%\\s*$')

    if (!is.na(surcharge_match[1, 2])) {
      rate <- as.numeric(surcharge_match[1, 2]) / 100
      rate_type <- 'surcharge'
    } else if (!is.na(floor_match[1, 2])) {
      rate <- as.numeric(floor_match[1, 2]) / 100
      rate_type <- 'floor'
    } else {
      rate <- NA_real_
      rate_type <- if (grepl('duty provided|Free', general, ignore.case = TRUE)) {
        'passthrough'
      } else {
        NA_character_
      }
    }

    # EO 14266 sec. 3(d), followed by the revision's amendment/status text.
    terminated <- ieepa_heading_terminated(description,effective_date)
    # Note 2(v) is reciprocal; (x)/(z) are separate emergency actions.
    # Lesotho's 9903.01.76 is in (v), not a country-specific emergency.
    is_country_eo <- grepl('subdivision\\s*\\((x|z)\\)',description,perl=TRUE)
    phase <- if(is_country_eo) 'country_eo' else if(grepl('^9903\\.02\\.',ch99_code))
      'phase2_aug7' else 'phase1_apr9'
    source_hash <- digest::digest(jsonlite::toJSON(item,auto_unbox=TRUE,null='null'),algo='sha256',serialize=FALSE)

    # Extract countries
    country_names <- extract_countries_from_description(description)

    if (length(country_names) == 0) {
      return(tibble(
        ch99_code = ch99_code, rate = rate, rate_type = rate_type,
        phase = phase, terminated = terminated,
        country_name = NA_character_, census_code = NA_character_,
        source_description=description,duty_expression=general,source_heading_sha256=source_hash
      ))
    }

    # Match to census codes
    matched <- match_countries(country_names, country_lookup)

    tibble(
      ch99_code = ch99_code,
      rate = rate,
      rate_type = rate_type,
      phase = phase,
      terminated = terminated,
      country_name = matched$country_name,
      census_code = matched$census_code,
      source_description=description,duty_expression=general,source_heading_sha256=source_hash
    )
  })

  if(any(!results$terminated & is.na(results$rate_type))) stop('Unresolved active IEEPA rate expression')

  # Drop rows with no country extracted (catch-all entries, unparseable
  # descriptions). Name them, and say whether they carried a RATE: a dropped
  # entry with a live rate is duty leaving the model, which is materially
  # different from dropping a catch-all heading that never had one. The bare
  # count said nothing about which case this was.
  n_no_country <- sum(is.na(results$country_name))
  if (n_no_country > 0) {
    lost <- results %>% filter(is.na(country_name))
    rated <- lost %>% filter(!terminated,!is.na(rate), rate > 0)
    message('  Dropping ', n_no_country, ' entries with no country extracted: ',
            paste(utils::head(lost$ch99_code, 12), collapse = ', '),
            if (n_no_country > 12) ' ...' else '')
    if (nrow(rated) > 0) {
      stop(nrow(rated), ' active IEEPA heading(s) carry a RATE but no extractable ',
              'country; refusing to omit duty: ',
              paste(sprintf('%s @ %.1f%%', rated$ch99_code, 100 * rated$rate),
                    collapse = ', '),
              call. = FALSE)
    }
    results <- results %>% filter(!is.na(country_name))
  }

  # Expand "European Union" entries into 27 individual country rows
  eu_rows <- results %>% filter(tolower(country_name) == 'european union')
  if (nrow(eu_rows) > 0) {
    message('  Expanding ', nrow(eu_rows), ' EU entries to 27 member states each...')
    eu_expanded <- eu_rows %>%
      select(-country_name, -census_code) %>%
      crossing(tibble(census_code = EU27_CODES)) %>%
      mutate(country_name = EU27_NAMES[census_code])

    results <- results %>%
      filter(tolower(country_name) != 'european union') %>%
      bind_rows(eu_expanded)
  }

  message('  Country-rate pairs extracted: ', nrow(results))
  message('  Phase 1 (Apr 9, terminated): ', sum(results$phase == 'phase1_apr9'))
  message('  Phase 2 (Aug 7, active): ', sum(results$phase == 'phase2_aug7'))

  # Report rate types
  message('  Rate types (Phase 2): ',
          paste(results %>% filter(phase == 'phase2_aug7') %>%
                  count(rate_type) %>%
                  mutate(label = paste0(rate_type, '=', n)) %>%
                  pull(label), collapse = ', '))

  unmatched <- results %>% filter(is.na(census_code)) %>% pull(country_name) %>% unique()
  if (length(unmatched) > 0) {
    message('  Unmatched countries: ', length(unmatched))
    message('  Unmatched names: ', paste(unmatched, collapse = ', '))
  }

  if(any(!results$terminated & !is.na(results$rate) & is.na(results$census_code)))
    stop('Active IEEPA rate has an unresolved country identifier')

  # Keep the published rate unchanged. A suspension switches applicability
  # to the separately published baseline; it is not a cap on a live action.
  universal_baseline <- ieepa_universal_baseline(hts_raw)

  results <- apply_ieepa_country_amendments(results,country_lookup,effective_date)
  attr(results, 'universal_baseline') <- universal_baseline
  attr(results,'country_exclusions') <- ieepa_reciprocal_country_exclusions(hts_raw,country_lookup)
  return(results)
}


# =============================================================================
# IEEPA Fentanyl/Initial Rate Extraction
# =============================================================================

#' Extract IEEPA fentanyl/initial country-specific rates from HTS JSON
#'
#' Parses 9903.01.01-24: Initial IEEPA tariffs (fentanyl + early reciprocal).
#' These STACK on top of the reciprocal tariffs from 9903.01.25+/9903.02.xx.
#'
#' Key entries:
#'   - 9903.01.01: Mexico (+25%, fentanyl IEEPA)
#'   - 9903.01.10: Canada (+35%, fentanyl + initial reciprocal)
#'   - 9903.01.20: China/HK (+10%, initial IEEPA)
#'   - 9903.01.24: China/HK (+10%, additional provision)
#'
#' Rate types are all surcharges ("+X%").
#' Exclusion entries (9903.01.02-09, 11-15, 21-23) have no additional rate.
#'
#' @param hts_raw Parsed HTS JSON (list)
#' @param country_lookup Named vector from build_country_lookup()
#' @return Tibble with ch99_code, rate, country_name, census_code, entry_type.
#'   entry_type is 'general' for the blanket rate per country (applies to most
#'   products), or 'carveout' for product-specific lower/higher rates (e.g.,
#'   energy/minerals, potash). The general entry is identified by "Except for
#'   products described in" language in the description.
extract_ieepa_fentanyl_rates <- function(hts_raw, country_lookup, effective_date = NULL, revision_id = NULL) {
  if(!is.null(revision_id) && is_source_bound_revision(revision_id)) {
    evidence <- load_ieepa_emergency_source(revision_id)
    # Reject mismatched in-memory JSON, not just mismatched source filenames.
    archived <- read_hts_archive(evidence$sources[[2]]$path)
    if(!identical(hts_raw,archived)) stop('Emergency extraction revision/JSON mismatch')
    rows <- emergency_source_rows(evidence,country_lookup)
    selected <- select_ieepa_emergency_actions(rows,effective_date,daily=TRUE)
    attr(selected,'emergency_source') <- evidence
    attr(selected,'emergency_candidates') <- rows
    return(selected)
  }
  # Legacy/synthetic heading-only parsing. Production 2025/26 callers supply
  # the revision and therefore require the complete note evidence above.
  message('Extracting IEEPA fentanyl/initial rates...')

  # Filter to 9903.01.01 through 9903.01.24
  fent_items <- Filter(function(x) {
    htsno <- x$htsno %||% ''
    grepl('^9903\\.01\\.(0[1-9]|1[0-9]|2[0-4])$', htsno)
  }, hts_raw)

  # Date-gate entries with future-dated activation in the description.
  if (!is.null(effective_date)) {
    rev_date <- as.Date(effective_date)
    n_before <- length(fent_items)
    fent_items <- Filter(function(x) {
      desc <- x$description %||% ''
      offset <- extract_effective_date_offset(desc)
      is.na(offset) || offset <= rev_date
    }, fent_items)
    n_dropped <- n_before - length(fent_items)
    if (n_dropped > 0) {
      message('  Dropping ', n_dropped, ' fentanyl entr',
              if (n_dropped == 1) 'y' else 'ies',
              ' not yet legally active at ', rev_date)
    }
  }

  message('  Fentanyl/initial entries found: ', length(fent_items))

  if (length(fent_items) == 0) {
    message('  No fentanyl entries — returning empty tibble')
    return(tibble(
      ch99_code = character(), rate = numeric(),
      country_name = character(), census_code = character(),
      entry_type = character()
    ))
  }

  # Parse each entry — only keep entries with a rate (exclusions have no "+X%")
  results <- map_dfr(fent_items, function(item) {
    ch99_code <- item$htsno %||% NA_character_
    general <- item$general %||% ''
    description <- item$description %||% ''

    # Only surcharge rates ("+X%")
    surcharge_match <- str_match(general, '\\+\\s*([0-9.]+)%')
    if (is.na(surcharge_match[1, 2])) {
      return(NULL)  # Skip exclusion entries (donations, informational materials, USMCA)
    }

    rate <- as.numeric(surcharge_match[1, 2]) / 100

    # Detect general vs carveout: general entries say "Except for products described in"
    is_general <- grepl('Except for products described in', description, ignore.case = TRUE)
    is_conditional <- grepl('transshipped to evade',description,ignore.case=TRUE)

    # A heading-only parse cannot infer origin from a numbering block.
    country_names <- extract_countries_from_description(description)
    if(!length(country_names)) {
      explicit <- str_match(description,'products? of (.+?)(?:,| described in|$)')[,2]
      if(!is.na(explicit)) country_names <- strsplit(explicit,' and ',fixed=TRUE)[[1]]
    }
    if (!length(country_names)) stop('Full note evidence required for origin: ', ch99_code)

    matched <- match_countries(country_names, country_lookup)

    tibble(
      ch99_code = ch99_code,
      rate = rate,
      country_name = matched$country_name,
      census_code = matched$census_code,
      entry_type = if(is_conditional) 'conditional_replacement' else if(is_general) 'general' else 'carveout'
    )
  })

  if (nrow(results) == 0) {
    message('  No fentanyl entries with rates parsed')
    return(tibble(
      ch99_code = character(), rate = numeric(),
      country_name = character(), census_code = character(),
      entry_type = character()
    ))
  }

  # Drop unmatched countries
  if(anyNA(results$census_code)) stop('Unmatched IEEPA emergency origin')

  message('  Fentanyl rates parsed:')
  for (i in seq_len(nrow(results))) {
    message('    ', results$ch99_code[i], ' ',
            results$country_name[i], ' (',
            results$census_code[i], '): ',
            round(results$rate[i] * 100), '% [', results$entry_type[i], ']')
  }

  return(results)
}


# =============================================================================
# Section 232 Rate Extraction
# =============================================================================

#' Extract Section 232 blanket rates from Chapter 99 data
#'
#' Section 232 tariffs are NOT linked via product footnotes.
#' Coverage is defined by US Notes:
#'   - US Note 16: Steel (chapters 72-73), via 9903.80-84
#'   - US Note 19: Aluminum (chapter 76), via 9903.85
#'   - US Note 25: Autos/auto parts, via 9903.94
#'
#' Parses applicable Ch99 entries and returns per-tariff rates.
#'
#' @param ch99_data Parsed Chapter 99 data from parse_chapter99()
#' @return List with per-tariff rates, exemptions, and has_232 flag
extract_section232_rates <- function(ch99_data,effective_date=NULL) {
  message('Extracting Section 232 blanket rates...')
  if(!is.null(effective_date)) ch99_data <- filter_s232_metal_epoch(ch99_data,effective_date)

  # --- Steel and Aluminum (9903.80-85) ---
  s232_sa <- ch99_data %>%
    filter(grepl('^9903\\.8[0-5]', ch99_code), !is.na(rate)) %>%
    mutate(
      s232_type = case_when(
        grepl('^9903\\.8[0-4]', ch99_code) ~ 'steel',
        grepl('^9903\\.85', ch99_code) ~ 'aluminum'
      )
    )

  steel_entries <- s232_sa %>% filter(s232_type == 'steel')
  aluminum_entries <- s232_sa %>% filter(s232_type == 'aluminum')
  # Proclamations 10895/10896, effective March 12 at 00:01 EDT. A source
  # snapshot can print these headings before commencement. This interface is
  # the daily model; the executable rules preserve the exact minute.
  if(!is.null(effective_date) && as.Date(effective_date)<as.Date('2025-03-12')) {
    steel_entries <- steel_entries %>% filter(!grepl('^9903\\.81\\.(8[7-9]|9[0-9])$',ch99_code))
    aluminum_entries <- aluminum_entries %>% filter(!ch99_code %in%
      c('9903.85.02','9903.85.04','9903.85.07','9903.85.08','9903.85.09','9903.85.12','9903.85.13','9903.85.14','9903.85.15'))
  }

  pre_march_2025 <- !is.null(effective_date) && as.Date(effective_date)>=as.Date('2025-01-01') &&
    as.Date(effective_date)<as.Date('2025-03-12')

  # --- Single-country STEEL surtaxes routed by Ch99 code ---
  # A few 9903.80 entries target ONE country at a rate above the all-country
  # blanket — notably Turkey 50% steel (9903.80.02, Proc 9772, in force Aug
  # 2018-May 2019), described as "...that are the product of Turkey...".
  # parse_countries does not recognise every country, so these get mis-tagged
  # 'all_except' (empty exempt) and fall into the blanket pool, where max()
  # would inflate the BLANKET steel rate for EVERY country. We detect the
  # positive country target by description and route the rate to a per-country
  # override (census-keyed), mirroring the UK steel-deal mechanism, and exclude
  # the entry from the blanket so the all-country rate stays correct.
  #
  # NOTE: Russia 200% (aluminum only, Proc 10522) is intentionally NOT in
  # this map. It is already applied across 2023-2026 by the COUNTRY-CODE config
  # `section_232_country_exemptions` (Russia '4621', rate 2.0, expiry_date: null
  # -> step-4 loop in 06_calculate_rates.R), and carried into the annex era by
  # `section_232_annexes.country_surcharges`. Adding 'russia' here would
  # double-apply. (The Russian-SMELT-content branch from non-Russia exporters,
  # 9903.85.68/.69, is unmodeled in both this fork and upstream — needs
  # shipment-level provenance data.)
  s232_surtax_census <- c('turkey' = '4890')
  detect_s232_surtax_country <- function(desc) {
    dl <- tolower(desc %||% '')
    for (.nm in names(s232_surtax_census)) {
      if (grepl(paste0('that are the product of (the )?', .nm), dl)) {
        return(s232_surtax_census[[.nm]])
      }
    }
    NA_character_
  }

  # Steel: check for June 2025 increase entries (9903.81.87+) first, then
  # fall back to original entries (9903.80.xx). The June 2025 proclamation
  # doubled steel from 25% to 50% via new 9903.81.87-93 entries.
  # UK gets 25% via 9903.81.94-99.
  # 9903.81.87 is a statutory blanket rate (all countries); its description
  # references HTS headings in the "except" clause, not countries, so
  # parse_countries() may return country_type='unknown'. Don't filter by type.
  steel_increase <- steel_entries %>%
    filter(ch99_code == '9903.81.87', !is.na(rate))
  steel_parent <- steel_entries %>%
    filter(grepl('^9903\\.80\\.', ch99_code)) %>%
    mutate(.surtax_cc = vapply(description, detect_s232_surtax_country, character(1)))
  # Blanket pools EXCLUDE single-country surtax entries (e.g. Turkey 9903.80.02).
  steel_all <- steel_parent %>% filter(country_type == 'all', is.na(.surtax_cc))
  steel_except <- steel_parent %>% filter(country_type == 'all_except', is.na(.surtax_cc))
  steel_surtax <- steel_parent %>% filter(!is.na(.surtax_cc), !is.na(rate))

  # UK-specific steel entries (9903.81.94-99)
  steel_uk <- steel_entries %>%
    filter(ch99_code == '9903.81.94', !is.na(rate))
  steel_country_overrides <- list()
  steel_country_override_ch99 <- list()
  if (nrow(steel_uk) > 0) {
    if(nrow(steel_uk)!=1L) stop('Conflicting UK primary steel heading')
    .i <- 1L
    uk_rate <- steel_uk$rate[.i]
    steel_country_overrides[['4120']] <- uk_rate
    steel_country_override_ch99[['4120']] <- steel_uk$ch99_code[.i]
  }
  # Route single-country steel surtaxes (e.g. Turkey 50%) to per-country
  # overrides so the all-country blanket above stays at the true rate.
  for (.i in seq_len(nrow(steel_surtax))) {
    .cc <- steel_surtax$.surtax_cc[.i]
    .prev <- steel_country_overrides[[.cc]] %||% 0
    steel_country_overrides[[.cc]] <- max(.prev, steel_surtax$rate[.i])
    # Keep the heading in step with the rate: only re-point it when this entry
    # actually wins the max, or the code would name a heading whose rate lost.
    if (steel_surtax$rate[.i] >= .prev) {
      steel_country_override_ch99[[.cc]] <- steel_surtax$ch99_code[.i]
    }
  }

  # Capture the heading that SUPPLIED the rate, not just the number. Every
  # branch below already knows which row it took the rate from; discarding that
  # forced resolve_ch99_codes() to reconstruct it later by searching for a
  # heading whose published rate matched — which cannot distinguish two headings
  # sharing a rate, and silently picked the alphabetically first.
  if (pre_march_2025) {
    primary <- steel_entries %>% filter(ch99_code=='9903.80.01')
    if(nrow(primary)!=1L || is.na(primary$rate)) stop('Missing or ambiguous pre-March primary steel parameter')
    steel_rate <- primary$rate; steel_rate_ch99 <- primary$ch99_code
    steel_exempt <- unique(unlist(primary$exempt_countries))
  } else if (nrow(steel_increase) > 0) {
    steel_rate <- steel_increase$rate[1]
    steel_rate_ch99 <- steel_increase$ch99_code[1]
    steel_exempt <- character(0)
    message('  Steel 232: ', round(steel_rate * 100), '% (all countries, June 2025 increase)')
  } else if (nrow(steel_all) > 0) {
    .i <- which.max(steel_all$rate)
    steel_rate <- steel_all$rate[.i]
    steel_rate_ch99 <- steel_all$ch99_code[.i]
    steel_exempt <- character(0)
    message('  Steel 232: ', round(steel_rate * 100), '% (all countries)')
  } else if (nrow(steel_except) > 0) {
    .i <- which.max(steel_except$rate)
    steel_rate <- steel_except$rate[.i]
    steel_rate_ch99 <- steel_except$ch99_code[.i]
    steel_exempt <- unique(unlist(steel_except$exempt_countries))
    message('  Steel 232: ', round(steel_rate * 100), '% (all except ',
            length(steel_exempt), ' countries/groups)')
  } else {
    steel_rate <- 0
    steel_rate_ch99 <- NA_character_
    steel_exempt <- character(0)
  }
  if (length(steel_country_overrides) > 0) {
    message('  Steel 232 country overrides: ',
            paste(names(steel_country_overrides), '=',
                  round(unlist(steel_country_overrides) * 100), '%', collapse = ', '))
  }

  # Aluminum: check for June 2025 increase entry (9903.85.02) first, then
  # fall back to original entries (9903.85.01/.03). UK gets 25% via 9903.85.12-15.
  # 9903.85.02 is a statutory blanket rate (all countries); same issue as steel.
  alum_increase <- aluminum_entries %>%
    filter(ch99_code == '9903.85.02', !is.na(rate))
  alum_parent <- aluminum_entries %>%
    filter(ch99_code %in% c('9903.85.01', '9903.85.03'))
  # Original "increase to 25%" entry (pre-June 2025, Proclamation 10896)
  alum_25_increase <- aluminum_entries %>%
    filter(ch99_code == '9903.85.12', country_type == 'all')

  alum_except <- alum_parent %>% filter(country_type == 'all_except')

  # UK-specific aluminum entries (9903.85.12-15)
  alum_uk <- aluminum_entries %>%
    filter(ch99_code == '9903.85.12',
           grepl('United Kingdom', description, ignore.case = TRUE))
  aluminum_country_overrides <- list()
  aluminum_country_override_ch99 <- list()
  if (nrow(alum_uk) > 0) {
    if(nrow(alum_uk)!=1L) stop('Conflicting UK primary aluminum heading')
    .i <- 1L
    uk_alum_rate <- alum_uk$rate[.i]
    aluminum_country_overrides[['4120']] <- uk_alum_rate
    aluminum_country_override_ch99[['4120']] <- alum_uk$ch99_code[.i]
  }

  if (pre_march_2025) {
    primary <- aluminum_entries %>% filter(ch99_code=='9903.85.01')
    if(nrow(primary)!=1L || is.na(primary$rate)) stop('Missing or ambiguous pre-March primary aluminum parameter')
    aluminum_rate <- primary$rate; aluminum_rate_ch99 <- primary$ch99_code
    aluminum_exempt <- unique(unlist(primary$exempt_countries))
  } else if (nrow(alum_increase) > 0) {
    aluminum_rate <- alum_increase$rate[1]
    aluminum_rate_ch99 <- alum_increase$ch99_code[1]
    aluminum_exempt <- character(0)
    message('  Aluminum 232: ', round(aluminum_rate * 100), '% (all countries, June 2025 increase)')
  } else if (nrow(alum_25_increase) > 0) {
    aluminum_rate <- alum_25_increase$rate[1]
    aluminum_rate_ch99 <- alum_25_increase$ch99_code[1]
    aluminum_exempt <- character(0)
    message('  Aluminum 232: ', round(aluminum_rate * 100), '% (all countries, increased)')
  } else if (nrow(alum_except) > 0) {
    .i <- which.max(alum_except$rate)
    aluminum_rate <- alum_except$rate[.i]
    aluminum_rate_ch99 <- alum_except$ch99_code[.i]
    aluminum_exempt <- unique(unlist(alum_except$exempt_countries))
    message('  Aluminum 232: ', round(aluminum_rate * 100), '% (all except ',
            length(aluminum_exempt), ' countries/groups)')
  } else {
    aluminum_rate <- 0
    aluminum_rate_ch99 <- NA_character_
    aluminum_exempt <- character(0)
  }
  if (length(aluminum_country_overrides) > 0) {
    message('  Aluminum 232 country overrides: ',
            paste(names(aluminum_country_overrides), '=',
                  round(unlist(aluminum_country_overrides) * 100), '%', collapse = ', '))
  }

  # --- Aluminum derivatives (9903.85.04/.07/.08) ---
  # These entries cover aluminum-containing articles outside chapter 76.
  # Extract derivative rate for use in 06_calculate_rates.R step 3a.
  alum_deriv <- aluminum_entries %>%
    filter(ch99_code %in% if(pre_march_2025) '9903.85.03' else c('9903.85.04', '9903.85.07', '9903.85.08'))
  if(nrow(alum_deriv)>0 && (anyNA(alum_deriv$rate)||dplyr::n_distinct(alum_deriv$rate)!=1L))
    stop('Distinct aluminum derivative rates require per-action model allocation')
  aluminum_derivative_rate <- if (nrow(alum_deriv) > 0) unique(alum_deriv$rate) else aluminum_rate
  aluminum_derivative_exempt <- if (nrow(alum_deriv) > 0) {
    unique(unlist(alum_deriv$exempt_countries))
  } else {
    aluminum_exempt
  }
  if (aluminum_derivative_rate > 0) {
    message('  Aluminum derivative 232: ', round(aluminum_derivative_rate * 100),
            '% (', nrow(alum_deriv), ' Ch99 entries)')
  }

  # --- Steel derivatives (9903.81.89-93) ---
  # Added via Section 232 Inclusions Process (FR 2025-15819, effective Aug 18, 2025).
  # These entries cover steel-containing articles outside chapters 72-73.
  # 9903.81.91 is the content-based tariff (applies to steel content only).
  # 9903.81.89/90 are full-rate entries for products in primary steel chapters.
  # 9903.81.92 is an exemption (US-melted steel, rate=0).
  # TODO(issue-3): Not modeled — requires product-condition exemption support.
  # See docs/analysis/section_232_review_memo_2026-04-06.md, Issue 3.
  # 9903.81.93 is a FTZ transitional entry.
  steel_deriv_codes <- if(pre_march_2025) '9903.80.03' else c('9903.81.89', '9903.81.90', '9903.81.91', '9903.81.93')
  steel_deriv <- steel_entries %>%
    filter(ch99_code %in% steel_deriv_codes, !is.na(rate), rate > 0)
  if(nrow(steel_deriv)>0 && dplyr::n_distinct(steel_deriv$rate)!=1L)
    stop('Distinct steel derivative rates require per-action model allocation')
  steel_derivative_rate <- if (nrow(steel_deriv) > 0) unique(steel_deriv$rate) else steel_rate
  steel_derivative_exempt <- if (nrow(steel_deriv) > 0) {
    unique(unlist(steel_deriv$exempt_countries))
  } else {
    steel_exempt
  }
  if (nrow(steel_deriv) > 0 && steel_derivative_rate > 0) {
    message('  Steel derivative 232: ', round(steel_derivative_rate * 100),
            '% (', nrow(steel_deriv), ' Ch99 entries)')
  }

  # --- Autos (9903.94) ---
  s232_auto <- ch99_data %>%
    filter(grepl('^9903\\.94', ch99_code), !is.na(rate))

  auto_has_deals <- FALSE
  if (nrow(s232_auto) > 0) {
    # Auto entries: look for blanket entry applying to all countries.
    # Country-specific deal entries are NOT evidence of a blanket tariff.
    auto_all <- s232_auto %>% filter(country_type == 'all')
    auto_except <- s232_auto %>% filter(country_type == 'all_except')

    if (nrow(auto_all) > 0) {
      auto_rate <- max(auto_all$rate)
      auto_exempt <- character(0)
      message('  Auto 232: ', round(auto_rate * 100), '% (all countries)')
    } else if (nrow(auto_except) > 0) {
      auto_rate <- max(auto_except$rate)
      auto_exempt <- unique(unlist(auto_except$exempt_countries))
      message('  Auto 232: ', round(auto_rate * 100), '% (all except ',
              length(auto_exempt), ' countries/groups)')
    } else {
      # Only country-specific deal entries — no blanket auto tariff
      auto_rate <- 0
      auto_exempt <- character(0)
      auto_has_deals <- TRUE
      message('  Auto 232: no blanket rate (', nrow(s232_auto),
              ' country-specific deal entries only)')
    }
  } else {
    auto_rate <- 0
    auto_exempt <- character(0)
  }

  # --- Auto deal rates: country-specific floor/additive rates from 9903.94 ---
  # Country entries have country_type = 'specific' (parsed by parse_countries).
  # Two patterns:
  #   Floor: general = "15%" (no "+" prefix) → effective rate = max(floor - base, 0)
  #   Additive: general = "+7.5%" → flat surcharge
  #   Passthrough: general = "The duty provided..." (rate = NA) → no additional duty
  auto_deal_rates <- tibble(
    country = character(), rate = numeric(), rate_type = character(),
    ch99_code = character(), program = character()
  )

  if (nrow(s232_auto) > 0) {
    auto_country <- s232_auto %>%
      filter(country_type == 'specific') %>%
      mutate(
        iso_country = map_chr(countries, ~.x[1]),
        # Distinguish floor vs surcharge from the general_raw field
        rate_type = case_when(
          is.na(rate) ~ 'passthrough',
          !grepl('\\+', general_raw) & grepl('^[0-9]+\\.?[0-9]*%$', trimws(general_raw)) ~ 'floor',
          TRUE ~ 'surcharge'
        ),
        # Classify program: vehicles vs parts based on description
        # "automobile parts" or "parts of passenger vehicles" = auto_parts
        # "passenger vehicles" without preceding "parts of" = auto_vehicles
        program = case_when(
          grepl('automobile parts|parts of passenger|parts of.*vehicles', description, ignore.case = TRUE) ~ 'auto_parts',
          TRUE ~ 'auto_vehicles'
        )
      ) %>%
      filter(!is.na(rate), rate_type != 'passthrough')

    if (nrow(auto_country) > 0) {
      auto_deal_rates <- auto_country %>%
        select(iso_country, rate, rate_type, ch99_code, program) %>%
        rename(country = iso_country)
      message('  Auto deal rates: ', nrow(auto_deal_rates), ' country-specific entries (',
              paste(unique(auto_deal_rates$country), collapse = ', '), ')')
    }
  }

  # --- Wood products (9903.76) ---
  s232_wood <- ch99_data %>%
    filter(grepl('^9903\\.76', ch99_code))

  wood_rate <- 0
  wood_furniture_rate <- 0
  wood_deal_rates <- tibble(
    country = character(), rate = numeric(), rate_type = character(),
    ch99_code = character()
  )

  if (nrow(s232_wood) > 0) {
    # Universal entries: 9903.76.01 (softwood 10%), 9903.76.02 (furniture 25%), 9903.76.03 (cabinets 25%)
    wood_softwood <- s232_wood %>%
      filter(ch99_code == '9903.76.01', !is.na(rate))
    wood_furn <- s232_wood %>%
      filter(ch99_code %in% c('9903.76.02', '9903.76.03'), !is.na(rate))

    if (nrow(wood_softwood) > 0) {
      wood_rate <- max(wood_softwood$rate)
      message('  Softwood 232: ', round(wood_rate * 100), '%')
    }
    if (nrow(wood_furn) > 0) {
      wood_furniture_rate <- max(wood_furn$rate)
      message('  Wood furniture/cabinets 232: ', round(wood_furniture_rate * 100), '%')
    }

    # Country-specific deal entries: 9903.76.20-23
    # One row per census origin: the EU heading (9903.76.22) names 27 of them.
    wood_country <- s232_wood %>%
      filter(country_type == 'specific', !is.na(rate)) %>%
      tidyr::unnest_longer(countries, values_to = 'iso_country') %>%
      mutate(
        rate_type = case_when(
          !grepl('\\+', general_raw) & grepl('^[0-9]+\\.?[0-9]*%$', trimws(general_raw)) ~ 'floor',
          TRUE ~ 'surcharge'
        )
      )

    if (nrow(wood_country) > 0) {
      wood_deal_rates <- wood_country %>%
        select(iso_country, rate, rate_type, ch99_code) %>%
        rename(country = iso_country)
      message('  Wood deal rates: ', dplyr::n_distinct(wood_deal_rates$ch99_code),
              ' heading(s), ', nrow(wood_deal_rates), ' origins')
    }
  }

  # --- Polysilicon agreement headings (9903.45.41, .42; U.S. note 42) ---
  polysilicon_deal_rates <- ch99_data %>%
    filter(ch99_code %in% c('9903.45.41', '9903.45.42'), country_type == 'specific', !is.na(rate)) %>%
    tidyr::unnest_longer(countries, values_to = 'country') %>%
    transmute(country = as.character(country), rate, ch99_code,
              rate_type = if_else(grepl('\\+', general_raw), 'surcharge', 'floor'))

  # --- Anthracite agreement headings (9903.82.66, .67; U.S. note 54) ---
  anthracite_deal_rates <- ch99_data %>%
    filter(ch99_code %in% c('9903.82.66', '9903.82.67'), country_type == 'specific', !is.na(rate)) %>%
    tidyr::unnest_longer(countries, values_to = 'country') %>%
    transmute(country = as.character(country), rate, ch99_code,
              rate_type = if_else(grepl('\\+', general_raw), 'surcharge', 'floor'))

  # --- MHD vehicles (9903.74) ---
  s232_mhd <- ch99_data %>%
    filter(grepl('^9903\\.74', ch99_code), !is.na(rate))

  mhd_rate <- 0
  if (nrow(s232_mhd) > 0) {
    # 9903.74.xx descriptions reference US Note 38, not countries,
    # so parse_countries() returns 'unknown'. Take max rate directly.
    mhd_rate <- max(s232_mhd$rate)
    message('  MHD vehicles 232: ', round(mhd_rate * 100), '%')
  }

  # --- Copper (9903.78) ---
  s232_copper <- ch99_data %>%
    filter(grepl('^9903\\.78', ch99_code), !is.na(rate))

  copper_rate <- 0
  if (nrow(s232_copper) > 0) {
    # 9903.78.01 is a blanket rate; description references US Note 36
    # subdivision, not countries, so parse_countries() returns 'unknown'.
    # Don't filter by country_type — take the max rate from any entry.
    copper_rate <- max(s232_copper$rate)
    message('  Copper 232: ', round(copper_rate * 100), '%')
  }

  # --- Semiconductors (9903.79, US Note 39) ---
  # 9903.79.01 is the 25% rate on all-country qualifying semiconductor articles.
  # 9903.79.02-.09 are NA-rate carve-outs (sub-b tech-gate miss, end-use
  # exemptions); they're modeled elsewhere via qualifying_share and
  # end_use_exemption_share, so we only extract the .01 rate here.
  s232_semi <- ch99_data %>%
    filter(ch99_code == '9903.79.01', !is.na(rate))

  semi_rate <- 0
  if (nrow(s232_semi) > 0) {
    semi_rate <- max(s232_semi$rate)
    message('  Semiconductor 232: ', round(semi_rate * 100), '%')
  }

  has_232 <- (steel_rate > 0 || aluminum_rate > 0 || auto_rate > 0 || auto_has_deals ||
              wood_rate > 0 || wood_furniture_rate > 0 || mhd_rate > 0 || copper_rate > 0 ||
              semi_rate > 0 ||
              aluminum_derivative_rate > 0 || steel_derivative_rate > 0)

  coverage_parts <- c()
  if (steel_rate > 0 || aluminum_rate > 0) coverage_parts <- c(coverage_parts, 'steel/aluminum')
  if (auto_rate > 0 || auto_has_deals) coverage_parts <- c(coverage_parts, 'autos')
  if (wood_rate > 0 || wood_furniture_rate > 0) coverage_parts <- c(coverage_parts, 'wood')
  if (mhd_rate > 0) coverage_parts <- c(coverage_parts, 'MHD')
  if (copper_rate > 0) coverage_parts <- c(coverage_parts, 'copper')
  if (semi_rate > 0) coverage_parts <- c(coverage_parts, 'semi')
  if (has_232) message('  232 coverage: ', paste(coverage_parts, collapse = ' + '))

  return(list(
    steel_rate = steel_rate,
    aluminum_rate = aluminum_rate,
    auto_rate = auto_rate,
    aluminum_derivative_rate = aluminum_derivative_rate,
    steel_derivative_rate = steel_derivative_rate,
    wood_rate = wood_rate,
    wood_furniture_rate = wood_furniture_rate,
    mhd_rate = mhd_rate,
    copper_rate = copper_rate,
    semi_rate = semi_rate,
    steel_exempt = steel_exempt,
    aluminum_exempt = aluminum_exempt,
    auto_exempt = auto_exempt,
    aluminum_derivative_exempt = aluminum_derivative_exempt,
    steel_derivative_exempt = steel_derivative_exempt,
    auto_has_deals = auto_has_deals,
    auto_deal_rates = auto_deal_rates,
    wood_deal_rates = wood_deal_rates,
    polysilicon_deal_rates = polysilicon_deal_rates,
    anthracite_deal_rates = anthracite_deal_rates,
    steel_country_overrides = steel_country_overrides,
    aluminum_country_overrides = aluminum_country_overrides,
    # Forward Chapter 99 provenance: which heading supplied each rate above.
    # Parallel to the rate fields, so a country override and its heading cannot
    # drift apart.
    steel_rate_ch99 = steel_rate_ch99,
    aluminum_rate_ch99 = aluminum_rate_ch99,
    steel_country_override_ch99 = steel_country_override_ch99,
    aluminum_country_override_ch99 = aluminum_country_override_ch99,
    has_232 = has_232
  ))
}


# =============================================================================
# Section 122 Rate Extraction
# =============================================================================

#' Extract Section 122 blanket rate from Chapter 99 data
#'
#' Section 122 (Trade Act of 1974) tariffs are non-discriminatory (single rate,
#' all countries). Applied after SCOTUS invalidated IEEPA authority.
#'
#' Parses 9903.03.01 for the base 10% rate. Product exemptions (Annex II)
#' are extracted from the matching revision's complete note 2(aa).
#'
#' @param ch99_data Parsed Chapter 99 data from parse_chapter99()
#' @return List with s122_rate (numeric) and has_s122 (logical)
extract_section122_rates <- function(ch99_data) {
  message('Extracting Section 122 rates...')

  # Look for 9903.03.01 (base Section 122 duty)
  s122_entries <- ch99_data %>%
    filter(grepl('^9903\\.03\\.01$', ch99_code))

  if (nrow(s122_entries) == 0) {
    message('  No Section 122 entries found')
    return(list(s122_rate = 0, has_s122 = FALSE))
  }

  if(anyNA(s122_entries$rate) || length(unique(s122_entries$rate))!=1L)
    stop('Missing or conflicting Section 122 heading rate')
  s122_rate <- unique(s122_entries$rate)
  message('  Section 122 base rate (9903.03.01): ', round(s122_rate * 100), '%')

  return(list(s122_rate = s122_rate, has_s122 = TRUE))
}


#' Extract Section 201 (safeguard) rates from Chapter 99 data
#'
#' Section 201 is a safeguard tariff under Trade Act of 1974 Section 201.
#' The active program is:
#'   - Solar 201 (CSPV cells/modules): 9903.45.21–.29, originally Proc 9693
#'     (2018), extended through Feb 6 2026 by Proc 10454 (Feb 2022). Solar 201
#'     uses a TRQ structure: in-quota imports (under 12.5 GW for cells) pay no
#'     additional duty; out-of-quota imports pay the safeguard rate (currently
#'     ~14.5% in Year 8 of the extension).
#'
#' Why we don't read the rate directly from HTS: the HTS `general` field for
#' 9903.45.22/.25 (out-of-quota) shows 30% — the original Year 1 (2018) rate
#' that the proclamation steps down over time. The annual step-down is in US
#' Note 18, not in the HTS rate field. We therefore prefer a config-supplied
#' rate (`section_201.solar_rate` in policy_params.yaml) over the HTS value.
#' Without the config, we fall back to the most-recent step-down published by
#' USTR (~14.5% as of 2025-2026).
#'
#' We also blend this over the TRQ — the effective rate is roughly
#' `out-of-quota_rate * out_of_quota_share`, but we currently apply the rate
#' uniformly because we don't model TRQ utilization.
#'
#' Note: Washing-machine 201 (9903.45.01-.06) entries persist in HTS but
#' expired Feb 2023 — we ignore them.
#'
#' Country exemptions (per Proc 10454):
#'   - Canada (Census 1220) is exempt under USMCA. Applied in 06_calculate_rates.R.
#'   - GSP developing-country exemption list is not currently modeled.
#'
#' Returns has_s201 = TRUE if any 9903.45.21-.29 entries are present in the
#' revision (signals the program is active in this snapshot).
#'
#' @param ch99_data Tibble of parsed Chapter 99 entries
#' @param policy_params Optional policy params; reads section_201.solar_rate if set
extract_section_201_rates <- function(ch99_data, policy_params = NULL,
                                      effective_date = NULL) {
  message('Extracting Section 201 (safeguard) rates...')

  # §201 safeguard rates STEP DOWN annually, and the operative rate for an entry
  # date lives in a US note, not in the Rates-of-Duty column. The column carries
  # the FIRST stage — 30% for solar, set in 2018 — so reading it is wrong from
  # 2019 onward. The published schedule (note 18(f) for 9903.45.22, note 17(d)/(e)
  # for the washing-machine headings) is extracted to
  # resources/ch99_staged_rates.csv by scripts/extract_note_rules.R.
  #
  # This replaces `section_201.solar_rate`, which was a hardcoded constant TWO
  # stages behind: it read 14.5% (the 2023-24 stage) for a 2025 entry where the
  # note publishes 14%, and its config comment misdated the period it claimed.
  # A staged rate encoded as a constant is wrong every year nobody edits it.
  #
  # The schedule's final period is also the provision's TERM: once an entry date
  # passes the last stage the rate is NULL, so the washing-machine safeguard
  # stops applying after Feb 2023 without a hardcoded expiry.
  s201_entries <- ch99_data %>%
    filter(grepl('^9903\\.45\\.(2[1-9])$', ch99_code), !is.na(rate))

  if (nrow(s201_entries) == 0) {
    message('  No Solar 201 entries (9903.45.21-.29) found')
    return(list(s201_rates = NULL, has_s201 = FALSE, solar_rate = 0))
  }

  hts_rates <- sort(unique(round(s201_entries$rate, 4)))
  message('  Solar 201 active: ', nrow(s201_entries),
          ' Ch99 entries (HTS Rates-of-Duty column shows the FIRST stage: ',
          paste(hts_rates * 100, '%', collapse = ', '), ')')

  solar_rate <- NA_real_
  note_ref <- NA_character_
  staged_path <- here::here('resources', 'ch99_staged_rates.csv')
  if (!is.null(effective_date) && file.exists(staged_path)) {
    staged <- tryCatch(suppressMessages(readr::read_csv(
      staged_path, col_types = readr::cols(
        ch99_codes = readr::col_character(),
        effective_from = readr::col_date(), effective_to = readr::col_date(),
        rate = readr::col_double(), .default = readr::col_guess()))),
      error = function(e) NULL)
    if (!is.null(staged) && nrow(staged) > 0 &&
        exists('staged_rate_on', mode = 'function')) {
      # 9903.45.22 is the solar cell/module surcharge line the products map to.
      hit <- staged_rate_on(staged, '9903.45.22', effective_date)
      if (!is.null(hit)) {
        solar_rate <- hit$rate
        note_ref <- hit$note_ref %||% 'staged schedule'
        message('  Staged rate for ', as.character(effective_date), ': ',
                round(solar_rate * 100, 2), '% (from the published schedule, ',
                'resources/ch99_staged_rates.csv)')
      } else {
        message('  No staged period covers ', as.character(effective_date),
                ' — the safeguard has run its term; §201 not applied')
        return(list(s201_rates = NULL, has_s201 = FALSE, solar_rate = 0))
      }
    }
  }

  if (is.na(solar_rate)) {
    # Deprecated path. Kept so a missing resource degrades rather than crashes,
    # but it must never be silent: a constant standing in for a published
    # schedule is the defect this replaced.
    s201_cfg <- if (!is.null(policy_params)) policy_params$SECTION_201 else NULL
    solar_rate <- s201_cfg$solar_rate %||% 0
    warning('§201: no staged schedule available for ',
            as.character(effective_date %||% 'NA'),
            ' — falling back to the config constant (',
            round(solar_rate * 100, 2), '%), which goes stale by construction. ',
            'Run scripts/extract_note_rules.R to regenerate ',
            'resources/ch99_staged_rates.csv.', call. = FALSE)
  }

  return(list(
    s201_rates = s201_entries %>%
      transmute(ch99_code, rate, rate_type = 'surcharge'),
    has_s201 = TRUE,
    solar_rate = solar_rate,
    rate_note_ref = note_ref
  ))
}


#' Check if a Census country code is exempt from Section 232
#'
#' Handles ISO codes, group codes ('EU'), and Census codes in the exempt list.
#'
#' @param census_code Census country code (e.g., '4280')
#' @param exempt_list Vector of exempt codes (ISO, Census, or groups like 'EU')
#' @return Logical — TRUE if exempt
is_232_exempt <- function(census_code, exempt_list) {
  if (length(exempt_list) == 0) return(FALSE)

  # Direct Census code match
  if (census_code %in% exempt_list) return(TRUE)

  # Check if country is in ISO_TO_CENSUS and its ISO code is exempt
  iso_code <- names(ISO_TO_CENSUS)[match(census_code, ISO_TO_CENSUS)]
  if (!is.na(iso_code) && iso_code %in% exempt_list) return(TRUE)

  # Check EU group membership
  if ('EU' %in% exempt_list && census_code %in% EU27_CODES) return(TRUE)

  return(FALSE)
}


# =============================================================================
# USMCA Eligibility Extraction
# =============================================================================

#' Extract USMCA eligibility from HTS product special field
#'
#' Products with "S" or "S+" in their special field qualify for USMCA
#' preferential rates (typically "Free" for Canada/Mexico).
#'
#' @param hts_raw Parsed HTS JSON (list)
#' @return Tibble with hts10 and usmca_eligible columns
extract_usmca_eligibility <- function(hts_raw) {
  message('Extracting USMCA eligibility from special field...')

  # The `special` field lives on LEGAL rate lines (those with a non-empty
  # `general` field). Statistical suffixes have empty special/general and by
  # definition carry their parent legal line's duty treatment — including
  # special-program eligibility. Without inheritance, statistical suffixes
  # (~59% of HTS10s) were false-negative on S/S+ (upstream extreme-eta review
  # item 6: 2709.00.20.10 crude FALSE while sibling 2709.00.10.00 TRUE).
  # Mirrors the base-rate inheritance stack in parse_products().
  special_stack <- list()  # indent level -> special text of nearest legal line

  products <- map_dfr(hts_raw, function(item) {
    htsno <- item$htsno %||% ''
    special <- item$special %||% ''
    general <- item$general %||% ''
    indent <- as.integer(item$indent %||% 0)
    if (length(indent) != 1 || is.na(indent) || indent < 0)
      stop('Invalid HTS hierarchy indent at ', htsno)
    special_stack <<- special_stack[as.integer(names(special_stack)) < indent]

    # Legal-line boundary: any item with rate or special text resets this
    # indent level (and deeper) so siblings' specials can't leak across
    # branches.
    if (trimws(general) != '' || trimws(special) != '') {
      special_stack[[as.character(indent)]] <<- special
      deeper <- names(special_stack)[as.integer(names(special_stack)) > indent]
      for (d in deeper) special_stack[[d]] <<- NULL
    }

    # Process 10-digit codes and 8-digit leaf candidates (the latter padded
    # to 10 with "00", matching parse_products(); non-leaf 8-digit rows are
    # dropped in the post-pass below). Skip Chapter 99.
    clean <- gsub('\\.', '', htsno)
    is_8digit_line <- nchar(clean) == 8 && grepl('^[0-9]+$', clean)
    if ((nchar(clean) != 10 && !is_8digit_line) || grepl('^99', htsno)) {
      return(NULL)
    }
    hts10 <- if (is_8digit_line) paste0(clean, '00') else clean

    # Statistical suffix with empty special: inherit from nearest legal parent
    if (trimws(special) == '' && trimws(general) == '' && indent > 0) {
      for (i in seq(indent - 1, 0, by = -1)) {
        parent_special <- special_stack[[as.character(i)]]
        if (!is.null(parent_special)) {
          special <- parent_special
          break
        }
      }
    }

    # Extract program codes from ALL parenthesized groups
    # Some products have S/S+ in secondary groups, e.g.:
    #   "Free (BH,CL,...) 5.1¢/liter (PA) See 9823.xx.xx (S+)"
    programs <- character(0)
    all_matches <- str_extract_all(special, '\\(([^)]+)\\)')[[1]]
    for (m in all_matches) {
      codes_text <- gsub('[()]', '', m)
      programs <- c(programs, trimws(unlist(strsplit(codes_text, ','))))
    }

    # Check for USMCA: "S" or "S+" in program codes
    usmca_eligible <- any(programs %in% c('S', 'S+'))

    tibble(
      hts10 = hts10,
      special_raw = special,
      usmca_eligible = usmca_eligible,
      is_8digit_line = is_8digit_line
    )
  })

  # Post-pass: keep 8-digit rows only when they are leaves (no 10-digit
  # statistical children) — same rule as parse_products().
  if (nrow(products) > 0) {
    ten_digit_prefixes <- unique(substr(products$hts10[!products$is_8digit_line], 1, 8))
    products <- products %>%
      filter(!(is_8digit_line & substr(hts10, 1, 8) %in% ten_digit_prefixes)) %>%
      select(-is_8digit_line)
  }

  n_eligible <- sum(products$usmca_eligible)
  message('  Products parsed: ', nrow(products))
  message('  USMCA eligible: ', n_eligible, ' (', round(100 * n_eligible / nrow(products), 1), '%)')

  return(products)
}


# =============================================================================
# Main Execution
# =============================================================================

if (sys.nframe() == 0) {
  library(here)
  source(here('src', 'helpers.R'))

  # Load country lookup
  country_lookup <- build_country_lookup('resources/census_codes.csv')

  # Read HTS JSON (latest revision)
  message('Reading HTS JSON...')
  hts_raw <- fromJSON('data/hts_archives/hts_2025_rev_32.json', simplifyDataFrame = FALSE)
  message('  Total items: ', length(hts_raw))

  # Extract IEEPA country-specific rates
  ieepa_rates <- extract_ieepa_rates(hts_raw, country_lookup)

  # Extract USMCA eligibility
  usmca <- extract_usmca_eligibility(hts_raw)

  # Save results
  if (!dir.exists('data/processed')) dir.create('data/processed', recursive = TRUE)

  write_csv(ieepa_rates, 'data/processed/ieepa_country_rates.csv')
  message('\nSaved IEEPA rates to data/processed/ieepa_country_rates.csv')

  write_csv(
    usmca %>% select(hts10, usmca_eligible),
    'data/processed/usmca_products.csv'
  )
  message('Saved USMCA eligibility to data/processed/usmca_products.csv')

  # Summary
  message('\n=== IEEPA Rate Summary (Phase 2 - Active) ===')
  ieepa_rates %>%
    filter(phase == 'phase2_aug7', !is.na(census_code)) %>%
    distinct(census_code, rate, rate_type, country_name) %>%
    arrange(rate_type, rate, country_name) %>%
    print(n = 150)

  message('\n=== USMCA Summary ===')
  message('Eligible: ', sum(usmca$usmca_eligible))
  message('Not eligible: ', sum(!usmca$usmca_eligible))
}
