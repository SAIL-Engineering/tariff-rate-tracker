# =============================================================================
# Helper Functions for Tariff Rate Tracker
# =============================================================================

library(tidyverse)
library(jsonlite)
library(yaml)
library(here)

# =============================================================================
# Rate Parsing Functions
# =============================================================================

#' Parse a rate string from HTS into numeric value
#'
#' Handles formats:
#'   - "6.8%" -> 0.068
#'   - "Free" -> 0.0
#'   - "" or NA -> NA
#'   - Compound rates (e.g., "2.4¢/kg + 5%") -> NA with flag
#'   - Specific rates (e.g., "$1.50/doz") -> NA with flag
#'
#' @param rate_string Character string containing rate
#' @return Numeric rate or NA
parse_rate <- function(rate_string) {
  if (is.null(rate_string) || is.na(rate_string) || rate_string == '') {
    return(NA_real_)
  }

  # Trim whitespace
  rate_string <- trimws(rate_string)

  # Handle "Free"
  if (tolower(rate_string) == 'free') {
    return(0.0)
  }

  # Simple percentage: "6.8%" or "25%"
  if (grepl('^[0-9.]+%$', rate_string)) {
    value <- as.numeric(gsub('%', '', rate_string))
    return(value / 100)
  }

  # Percentage with decimals but no % sign (rare, treat as fraction e.g. 0.25 = 25%)
  if (grepl('^[0-9]+\\.[0-9]+$', rate_string) && as.numeric(rate_string) < 1) {
    warning('parse_rate: interpreting "', rate_string, '" as fraction (not percentage). ',
            'Add % suffix to rate strings for clarity.')
    return(as.numeric(rate_string))
  }

  # Compound or specific rates - return NA (need manual handling)
  return(NA_real_)
}

#' Check if a rate string is a simple ad valorem rate
#'
#' @param rate_string Character string
#' @return Logical TRUE if simple ad valorem
is_simple_rate <- function(rate_string) {
  if (is.null(rate_string) || is.na(rate_string) || rate_string == '') {
    return(FALSE)
  }
  rate_string <- trimws(rate_string)
  tolower(rate_string) == 'free' || grepl('^[0-9.]+%$', rate_string)
}


# =============================================================================
# HTS Code Functions
# =============================================================================

#' Normalize HTS code to 10-digit format
#'
#' Removes periods/dots and pads to 10 digits.
#' Returns NA for codes that are too short (<4 digits) or too long (>10 digits).
#'
#' @param hts_code Character HTS code (e.g., "0101.30.00.00")
#' @return Character 10-digit code (e.g., "0101300000")
normalize_hts <- function(hts_code) {
  if (is.null(hts_code) || is.na(hts_code) || hts_code == '') {
    return(NA_character_)
  }
  # Remove periods
  clean <- gsub('\\.', '', hts_code)
  # Guard: must be 4-10 digits

  if (nchar(clean) < 4 || nchar(clean) > 10) {
    return(NA_character_)
  }
  # Pad to 10 digits if needed
  if (nchar(clean) < 10) {
    clean <- str_pad(clean, 10, side = 'right', pad = '0')
  }
  return(clean)
}

#' Sanitize a statistical reporting unit from the HTS source.
#'
#' USITC's HTS export inconsistently encodes some reporting units with HTML
#' markup while encoding the SAME unit as plain ASCII in other revisions, e.g.
#' "m<sup>2</sup>" vs "m2", "Cr<sub>2</sub>O<sub>3</sub> t" vs "Cr2O3 t",
#' "<u>kg</u>" vs "kg", "<il>doz. prs.</il>" vs "doz. prs.", "doz.&nbsp;" vs
#' "doz.". This canonicalizes every form to plain ASCII so a unit is identical
#' across revisions: tags are dropped (inner text kept), entities decoded,
#' whitespace collapsed. Display-side prettifying (m2 -> m^2) lives in the
#' frontend, not here.
#'
#' Only values that actually carry markup/entities are touched; plain values
#' (including pre-existing whitespace quirks like a trailing space in "No. ")
#' are returned byte-for-byte. This keeps the transform scoped to the USITC
#' markup inconsistency — so the one-off parquet backfill rewrites only the ~20
#' affected revisions, and a fresh build produces identical output.
#'
#' @param x Character vector of raw reporting units (NA-safe, vectorized).
#' @return Character vector with HTML markup stripped to plain ASCII.
clean_reported_unit <- function(x) {
  if (is.null(x)) return(x)
  out <- as.character(x)
  dirty <- !is.na(out) & grepl('<[^>]*>|&[a-z]+;', out, perl = TRUE)
  if (!any(dirty)) return(out)
  v <- out[dirty]
  # Drop any HTML tag but keep its inner text. Handles <sup>/<sub>/<u>/<il>
  # and tags carrying inline styles, e.g. <sup style="font-size: 9.75px;">.
  v <- gsub('<[^>]*>', '', v, perl = TRUE)
  # Decode the handful of entities the source uses.
  v <- gsub('&nbsp;', ' ', v, fixed = TRUE)
  v <- gsub('&amp;', '&', v, fixed = TRUE)
  # Collapse internal whitespace (incl. stray newlines) and trim.
  v <- trimws(gsub('\\s+', ' ', v, perl = TRUE))
  out[dirty] <- v
  out
}

#' Extract prefix at specified digit level
#'
#' @param hts10 10-digit HTS code
#' @param digits Number of digits (2, 4, 6, 8, or 10)
#' @return Character prefix
hts_prefix <- function(hts10, digits) {
  substr(hts10, 1, digits)
}


# =============================================================================
# Footnote Parsing Functions
# =============================================================================

#' Extract Chapter 99 references from footnotes
#'
#' Looks for references like "See 9903.88.15" in footnotes
#'
#' @param footnotes List of footnote objects from HTS JSON
#' @return Character vector of Chapter 99 subheadings
extract_chapter99_refs <- function(footnotes) {
  if (is.null(footnotes) || length(footnotes) == 0) {
    return(character(0))
  }

  refs <- character(0)

  for (fn in footnotes) {
    if (!is.null(fn$value)) {
      # Pattern: 9903.XX.XX (Chapter 99 subchapter III only)
      matches <- str_extract_all(fn$value, '9903\\.[0-9]{2}\\.[0-9]{2}')[[1]]
      refs <- c(refs, matches)
    }
  }

  return(unique(refs))
}


# =============================================================================
# Special Program Parsing
# =============================================================================

#' Parse special rate programs from the special column
#'
#' The special column contains text like:
#' "Free (A+,AU,BH,CL,CO,D,E,IL,JO,KR,MA,OM,P,PA,PE,S,SG)"
#'
#' @param special_string Character string from special column
#' @return List with rate and programs
parse_special_programs <- function(special_string) {
  if (is.null(special_string) || is.na(special_string) || special_string == '') {
    return(list(rate = NA_real_, programs = character(0)))
  }

  # Extract rate (before parentheses)
  rate_match <- str_extract(special_string, '^[^(]+')
  rate <- if (!is.na(rate_match)) parse_rate(trimws(rate_match)) else NA_real_

  # Extract program codes from parentheses
  programs_match <- str_extract(special_string, '\\(([^)]+)\\)')
  programs <- if (!is.na(programs_match)) {
    codes <- gsub('[()]', '', programs_match)
    trimws(unlist(strsplit(codes, ',')))
  } else {
    character(0)
  }

  return(list(rate = rate, programs = programs))
}


#' Parse a rate string into a structured representation
#'
#' Unlike parse_rate() which returns a single numeric (or NA for complex rates),
#' this function returns a structured list describing the full rate, including
#' specific and compound duties.
#'
#' Supported formats:
#'   "Free"                    -> type = "free"
#'   "6.8%"                    -> type = "ad_valorem"
#'   "1\u00a2/kg"              -> type = "specific"
#'   "$1.104/kg"               -> type = "specific"
#'   "$1.104/kg + 14.9%"       -> type = "compound"
#'   "46.3\u00a2/kg + 14.9%"   -> type = "compound"
#'   "68\u00a2/head"           -> type = "specific"
#'
#' @param rate_string Character string containing rate
#' @return List with: type, ad_valorem_pct, specific_amount, specific_rate_unit, raw
parse_rate_extended <- function(rate_string, qualified_units = FALSE) {
  empty_result <- list(
    type = 'unknown', ad_valorem_pct = NA_real_,
    specific_amount = NA_real_, specific_rate_unit = NA_character_, raw = ''
  )

  if (is.null(rate_string) || is.na(rate_string) || trimws(rate_string) == '') {
    return(empty_result)
  }

  raw <- trimws(rate_string)
  # Normalize whitespace (HTS data sometimes has extra spaces)
  clean <- gsub('\\s+', ' ', raw)

  # Free
  if (tolower(clean) == 'free') {
    return(list(
      type = 'free', ad_valorem_pct = 0.0,
      specific_amount = NA_real_, specific_rate_unit = NA_character_, raw = raw
    ))
  }

  # Simple ad valorem: "6.8%" or "25%"
  if (grepl('^[0-9.]+%$', clean)) {
    pct <- as.numeric(gsub('%', '', clean)) / 100
    return(list(
      type = 'ad_valorem', ad_valorem_pct = pct,
      specific_amount = NA_real_, specific_rate_unit = NA_character_, raw = raw
    ))
  }

  # Compound: specific + ad valorem
  # Patterns: "$1.104/kg + 14.9%", "46.3¢/kg + 14.9%", "1¢/kg + 5%"
  compound_match <- regmatches(clean, regexec(
    '^\\$?([0-9.]+)(\u00a2)?/([A-Za-z0-9.]+)\\s*\\+\\s*([0-9.]+)%$', clean
  ))[[1]]
  if (length(compound_match) == 5) {
    amount <- as.numeric(compound_match[2])
    is_cents <- compound_match[3] == '\u00a2'
    unit <- compound_match[4]
    av_pct <- as.numeric(compound_match[5]) / 100
    # If ¢ sign present, convert cents to dollars; if $ prefix, already dollars
    if (is_cents) amount <- amount / 100
    return(list(
      type = 'compound', ad_valorem_pct = av_pct,
      specific_amount = amount, specific_rate_unit = unit, raw = raw
    ))
  }

  # Specific only: "1¢/kg", "$3/head", "4.4¢/kg", "$1.50/doz"
  specific_match <- regmatches(clean, regexec(
    '^\\$?([0-9.]+)(\u00a2)?/([A-Za-z0-9.]+)$', clean
  ))[[1]]
  if (length(specific_match) == 4) {
    amount <- as.numeric(specific_match[2])
    is_cents <- specific_match[3] == '\u00a2'
    unit <- specific_match[4]
    if (is_cents) amount <- amount / 100
    return(list(
      type = 'specific', ad_valorem_pct = NA_real_,
      specific_amount = amount, specific_rate_unit = unit, raw = raw
    ))
  }

  # Per-unit duties the two patterns above cannot read: "0.9¢ each",
  # "8.6¢/kg on drained weight", "18.7¢/clean kg", "16.9¢/kg of total sugars
  # + 5.1%". Only the General column asks for this (04_parse_products.R); the
  # Column 2 and special-program callers keep their existing parse, so their
  # emitted values do not move.
  if (isTRUE(qualified_units)) {
    qualified <- parse_qualified_rate(clean)
    if (!is.null(qualified)) {
      qualified$raw <- raw
      return(qualified)
    }
  }

  # Unrecognized format
  empty_result$raw <- raw
  return(empty_result)
}


#' Legal duty units read by parse_qualified_rate()
#'
#' The same vocabulary as parse_shipment_duty_expression()
#' (src/shipment_duty_expression.R), so a rate row's duty_basis_unit and the
#' shipment path's quantity fact name the same unit.
#' tests/test_qualified_duty_units.R fails if the two parsers disagree.
#'
#' The qualifier is part of the unit. "1.7¢/kg on lead content" is charged on
#' the kilograms of lead in the article and "8.6¢/kg on drained weight" on the
#' weight without the liquid, so reducing either to "kg" would invite the
#' article's own weight and overstate the duty.
QUALIFIED_DUTY_UNIT_PATTERN <- paste0(
  '(clean kg|kg|g|t|lb|liter|liters|l|pf\\. ?liters?|bbl|doz\\.?|dozen|gross|head|each|article|pair|pairs|pr\\.|jewel|m|m2|m3|cm2|cm3|1000|1,000 pins|thousand|1000 pieces)',
  '((?: on (?:drained weight|contents and container|entire contents of container|ethyl alcohol content|lead content|tungsten content|molybdenum content|copper content|magnesium content)| of total sugars)?)'
)

#' Read one per-unit term ("0.9¢ each", "$1.44 each", "8.6¢/kg on drained weight")
#'
#' @return list(amount = USD per unit, unit = legal unit with its qualifier), or
#'   NULL when the term is not a single per-unit amount
parse_qualified_specific_term <- function(term) {
  # "/ ?" also reads "4.5¢/ liter", a spacing slip in the schedule.
  m <- regmatches(term, regexec(
    paste0('^(\\$?)([0-9]+(?:\\.[0-9]+)?)(¢?)(?:/ ?| per | )',
           QUALIFIED_DUTY_UNIT_PATTERN, '$'),
    term, perl = TRUE))[[1]]
  if (length(m) == 0) return(NULL)
  # A bare number has no currency, and "$...¢" is not a currency.
  if ((m[2] == '' && m[4] == '') || (m[2] == '$' && m[4] == '¢')) return(NULL)
  amount <- as.numeric(m[3])
  if (m[4] == '¢') amount <- amount / 100
  # "pf. liter" and "pf.liter" are one legal unit; "clean kg" and
  # "1,000 pins" keep their spaces.
  list(amount = amount, unit = paste0(gsub('\\.[[:space:]]+', '.', m[5]), m[6]))
}

#' Read a rate with at most one per-unit term and at most one percent
#'
#' Anything needing two quantities ("36¢ each + 5.6% + 2¢/jewel", "0.7¢/kg on
#' copper content + 0.7¢/kg on lead content"), a sliding scale ("...less
#' 0.020668¢/kg for each degree under 100 degrees"), a cap, or a percent of
#' something other than customs value returns NULL. One specific_amount and one
#' unit cannot price those, so they stay unread and calc_status keeps saying so.
#'
#' @return parse_rate_extended()-shaped list without `raw`, or NULL
parse_qualified_rate <- function(clean) {
  # The schedule's presentation markup ("$1.13/m<sup>3</sup>",
  # "6.5¢/gross<il></il>"), decoded as normalize_shipment_duty_text() does so
  # both parsers read the same text.
  entities <- c('&nbsp;' = ' ', '&#160;' = ' ', '&#xA0;' = ' ', '&cent;' = '¢',
                '&#162;' = '¢', '&#xA2;' = '¢', '&dollar;' = '$', '&#36;' = '$',
                '&#x24;' = '$', '&amp;' = '&')
  for (key in names(entities)) clean <- gsub(key, entities[[key]], clean, fixed = TRUE)
  clean <- gsub('</?(?:i|il|b|u|sup|sub|strong|em)\\s*>', '', clean, perl = TRUE, ignore.case = TRUE)
  clean <- gsub('<br\\s*/?>', ' ', clean, perl = TRUE, ignore.case = TRUE)
  clean <- trimws(gsub('[[:space:] ]+', ' ', clean, perl = TRUE))
  terms <- trimws(strsplit(clean, '\\s*\\+\\s*', perl = TRUE)[[1]])
  if (length(terms) == 0 || length(terms) > 2 || any(!nzchar(terms))) return(NULL)
  pct <- NULL
  spec <- NULL
  for (term in terms) {
    p <- regmatches(term, regexec('^([0-9]+(?:\\.[0-9]+)?)%$', term, perl = TRUE))[[1]]
    if (length(p) > 0) {
      if (!is.null(pct)) return(NULL)
      pct <- as.numeric(p[2]) / 100
      next
    }
    s <- parse_qualified_specific_term(term)
    if (is.null(s) || !is.null(spec)) return(NULL)
    spec <- s
  }
  if (is.null(spec)) return(NULL)
  list(
    type = if (is.null(pct)) 'specific' else 'compound',
    ad_valorem_pct = if (is.null(pct)) NA_real_ else pct,
    specific_amount = spec$amount,
    specific_rate_unit = spec$unit
  )
}


#' Parse the special column into multiple sub-rate groups
#'
#' The special column can contain multiple rate groups, e.g.:
#'   "Free (BH,CL,JO,...) 1.7% (KR) See 9822.04.01 (AU)"
#'
#' Each group has a rate (or "See" reference) followed by country/program codes
#' in parentheses.
#'
#' @param special_string Character string from the special column
#' @return List of lists, each with: rate (numeric|NA), rate_raw (char),
#'         programs (char vector), entry_type ("rate"|"reference")
parse_special_programs_multi <- function(special_string) {
  if (is.null(special_string) || is.na(special_string) || trimws(special_string) == '') {
    return(list())
  }

  s <- trimws(special_string)
  # Normalize whitespace
  s <- gsub('\\s+', ' ', s)

  # Strategy: find all parenthesized groups and the text preceding each one.
  # Pattern: capture everything up to and including each (...) group.
  # Use gregexpr to find all "(<codes>)" positions, then split around them.
  paren_locs <- gregexpr('\\([^)]+\\)', s)[[1]]
  if (paren_locs[1] == -1) {
    # No parentheses — treat entire string as a single rate with no programs
    parsed <- parse_rate_extended(s)
    return(list(list(
      rate = parsed$ad_valorem_pct %||% parsed$specific_amount,
      rate_raw = s,
      programs = character(0),
      entry_type = 'rate',
      parsed = parsed
    )))
  }

  paren_lengths <- attr(paren_locs, 'match.length')
  results <- list()
  prev_end <- 1

  for (i in seq_along(paren_locs)) {
    paren_start <- paren_locs[i]
    paren_end <- paren_start + paren_lengths[i] - 1

    # Text before this parenthesized group (the rate part)
    rate_text <- trimws(substr(s, prev_end, paren_start - 1))

    # Codes inside parentheses
    codes_text <- substr(s, paren_start + 1, paren_end - 1)
    programs <- trimws(unlist(strsplit(codes_text, ',')))

    # Determine entry type
    is_reference <- grepl('^See\\b', rate_text, ignore.case = TRUE)

    if (is_reference) {
      results[[length(results) + 1]] <- list(
        rate = NA_real_,
        rate_raw = rate_text,
        programs = programs,
        entry_type = 'reference',
        parsed = list(type = 'reference', ad_valorem_pct = NA_real_,
                      specific_amount = NA_real_, specific_rate_unit = NA_character_,
                      raw = rate_text)
      )
    } else {
      parsed <- parse_rate_extended(rate_text)
      rate_val <- if (parsed$type == 'free') 0.0
                  else if (!is.na(parsed$ad_valorem_pct)) parsed$ad_valorem_pct
                  else parsed$specific_amount
      results[[length(results) + 1]] <- list(
        rate = rate_val,
        rate_raw = rate_text,
        programs = programs,
        entry_type = 'rate',
        parsed = parsed
      )
    }

    prev_end <- paren_end + 1
  }

  return(results)
}


#' Classify a rate string's basis
#'
#' @param rate_string Character string
#' @return One of "ad_valorem", "specific", "compound", "free", "unknown"
rate_type_label <- function(rate_string) {
  if (is.null(rate_string) || is.na(rate_string) || trimws(rate_string) == '') {
    return('unknown')
  }
  parsed <- parse_rate_extended(rate_string)
  return(parsed$type)
}


#' Determine 19 CFR 159.3 rounding rule for a parsed rate
#'
#' Per 19 CFR 159.3:
#'   - Ad valorem: value rounded to even dollars (fractions <$0.50
#'     disregarded, >=$0.50 treated as $1).
#'   - Specific rate <= $1/unit: fractional qty <0.5 disregarded,
#'     >=0.5 treated as whole unit.
#'   - Specific rate > $1/unit: duty on exact qty, fraction to 2 decimals.
#'   - Compound: both rules apply to their respective components.
#'
#' @param parsed Result from parse_rate_extended()
#' @return Character: rounding rule code
determine_rounding_rule <- function(parsed) {
  if (parsed$type %in% c('free', 'ad_valorem')) {
    return('19cfr159.3_value')
  }
  if (parsed$type == 'specific') {
    if (!is.na(parsed$specific_amount) && parsed$specific_amount > 1.0) {
      return('19cfr159.3_specific_gt1')
    }
    return('19cfr159.3_specific_lte1')
  }
  if (parsed$type == 'compound') {
    # Compound has both: the specific component's rule depends on amount
    if (!is.na(parsed$specific_amount) && parsed$specific_amount > 1.0) {
      return('19cfr159.3_compound_gt1')
    }
    return('19cfr159.3_compound_lte1')
  }
  return('unknown')
}


# =============================================================================
# Country Code Functions
# =============================================================================

#' Load census country codes
#'
#' @return Tibble with Code and Name columns
load_census_codes <- function(path = here('resources', 'census_codes.csv')) {
  read_csv(
    path,
    col_types = cols(Code = col_character(), Name = col_character())
  )
}

#' Load country to partner mapping
#'
#' @return Tibble with cty_code, cty_name, partner columns
load_country_partner_mapping <- function(path = here('resources', 'country_partner_mapping.csv')) {
  read_csv(
    path,
    col_types = cols(.default = col_character())
  )
}

#' Get all country codes from census_codes.csv
#'
#' @return Character vector of all country codes
get_all_country_codes <- function() {
  census <- load_census_codes()
  census$Code
}


# =============================================================================
# ISO Country Metadata
# =============================================================================

#' Load ISO 3166-1 country metadata
#'
#' Reads the local JSON file with ISO alpha-2/alpha-3 codes for all countries.
#'
#' @param path Path to the ISO JSON file
#' @return Tibble with columns: iso_name, alpha2, alpha3
load_iso_countries <- function(path = here('data', 'countries-ISO-3166-1-alpha-2.json')) {
  if (!file.exists(path)) {
    stop('ISO country file not found: ', path,
         '\nExpected at data/countries-ISO-3166-1-alpha-2.json')
  }
  raw <- jsonlite::fromJSON(path, simplifyDataFrame = TRUE)
  tibble::as_tibble(raw) %>%
    select(iso_name = country, alpha2, alpha3)
}

#' Normalize a country name for fuzzy matching
#'
#' Lowercases, trims whitespace, removes non-alphanumeric characters
#' (except spaces), and collapses multiple spaces.
#'
#' @param x Character vector of country names
#' @return Normalized character vector
normalize_country_name <- function(x) {
  x <- tolower(trimws(x))
  x <- gsub('[^a-z0-9 ]', '', x)
  x <- gsub('\\s+', ' ', x)
  x
}

# Manual mapping for Census country names that don't match ISO names directly.
# Keys are normalized Census names; values are ISO alpha-2 codes.
MANUAL_ISO_MAP <- c(
  'korea, south'                            = 'KR',
  'korea, north'                            = 'KP',
  'korea south'                             = 'KR',
  'korea north'                             = 'KP',
  'republic of korea'                       = 'KR',
  'democratic peoples republic of korea'    = 'KP',
  'taiwan'                                  = 'TW',
  'russia'                                  = 'RU',
  'russian federation'                      = 'RU',
  'vietnam'                                 = 'VN',
  'viet nam'                                = 'VN',
  'iran'                                    = 'IR',
  'iran islamic republic of'                = 'IR',
  'syria'                                   = 'SY',
  'syrian arab republic'                    = 'SY',
  'venezuela'                               = 'VE',
  'venezuela bolivarian republic of'        = 'VE',
  'bolivia'                                 = 'BO',
  'bolivia plurinational state of'          = 'BO',
  'united kingdom'                          = 'GB',
  'united states of america'                = 'US',
  'czech republic'                          = 'CZ',
  'czechia'                                 = 'CZ',
  'ivory coast'                             = 'CI',
  'cote divoire'                            = 'CI',
  'congo democratic republic of the'        = 'CD',
  'congo republic of the'                   = 'CG',
  'congo kinshasa'                          = 'CD',
  'congo brazzaville'                       = 'CG',
  'tanzania'                                = 'TZ',
  'tanzania united republic of'             = 'TZ',
  'laos'                                    = 'LA',
  'lao peoples democratic republic'         = 'LA',
  'brunei'                                  = 'BN',
  'brunei darussalam'                       = 'BN',
  'macau'                                   = 'MO',
  'macao'                                   = 'MO',
  'hong kong'                               = 'HK',
  'eswatini'                                = 'SZ',
  'swaziland'                               = 'SZ',
  'myanmar'                                 = 'MM',
  'burma'                                   = 'MM',
  'palestine'                               = 'PS',
  'palestine state of'                      = 'PS',
  'vatican city'                            = 'VA',
  'holy see'                                = 'VA',
  'micronesia'                              = 'FM',
  'micronesia federated states of'          = 'FM',
  'moldova'                                 = 'MD',
  'moldova republic of'                     = 'MD',
  'east timor'                              = 'TL',
  'timorleste'                              = 'TL',
  'cape verde'                              = 'CV',
  'cabo verde'                              = 'CV',
  'macedonia'                               = 'MK',
  'north macedonia'                         = 'MK',
  'dominican republic'                      = 'DO',
  'british virgin islands'                  = 'VG',
  'curacao'                                 = 'CW',
  'denmark except greenland'                = 'DK',
  'denmark'                                 = 'DK',
  'moldova republic of moldova'             = 'MD',
  'holy see vatican city'                   = 'VA',
  'kosovo'                                  = 'XK',
  'laos lao peoples democratic republic'    = 'LA',
  'north korea democratic peoples republic of korea' = 'KP',
  'south korea republic of korea'           = 'KR',
  'christmas island in the indian ocean'    = 'CX',
  'christmas island'                        = 'CX',
  'sudan'                                   = 'SD',
  'niger'                                   = 'NE',
  'congo republic of the congo'             = 'CG',
  'congo democratic republic of the congo formerly za' = 'CD',
  'british indian ocean territory'          = 'IO',
  'reunion'                                 = 'RE',
  'french southern and antarctic lands'     = 'TF',
  'virgin islands of the united states'     = 'VI'
)

#' Match Census country names to ISO alpha-2/alpha-3 codes
#'
#' Uses a three-pass strategy:
#'   1. Direct match on normalized names
#'   2. Manual mapping for known mismatches
#'   3. Single-hit bidirectional substring match
#'
#' @param census_df Data frame with a 'name' column (Census country names)
#' @param iso_df Tibble from load_iso_countries() (default: loads from disk)
#' @param manual_map Named character vector (normalized name -> alpha2)
#' @return The input data frame with alpha2 and alpha3 columns appended
match_census_to_iso <- function(census_df,
                                iso_df = load_iso_countries(),
                                manual_map = MANUAL_ISO_MAP) {
  iso_lookup <- iso_df %>%
    mutate(norm_name = normalize_country_name(iso_name)) %>%
    select(norm_name, alpha2, alpha3)

  census_df$alpha2 <- NA_character_
  census_df$alpha3 <- NA_character_

  for (i in seq_len(nrow(census_df))) {
    cname <- normalize_country_name(census_df$name[i])

    # Pass 1: direct match
    idx <- match(cname, iso_lookup$norm_name)
    if (!is.na(idx)) {
      census_df$alpha2[i] <- iso_lookup$alpha2[idx]
      census_df$alpha3[i] <- iso_lookup$alpha3[idx]
      next
    }

    # Pass 2: manual map
    if (cname %in% names(manual_map)) {
      a2 <- manual_map[[cname]]
      idx2 <- match(a2, iso_df$alpha2)
      if (!is.na(idx2)) {
        census_df$alpha2[i] <- iso_df$alpha2[idx2]
        census_df$alpha3[i] <- iso_df$alpha3[idx2]
      } else {
        # Code not in ISO file (e.g., XK for Kosovo) — assign alpha2 anyway
        census_df$alpha2[i] <- a2
      }
      next
    }

    # Pass 3: single-hit substring match (bidirectional)
    partial <- which(
      grepl(cname, iso_lookup$norm_name, fixed = TRUE) |
      sapply(iso_lookup$norm_name, function(n) grepl(n, cname, fixed = TRUE))
    )
    if (length(partial) == 1) {
      census_df$alpha2[i] <- iso_lookup$alpha2[partial]
      census_df$alpha3[i] <- iso_lookup$alpha3[partial]
    }
  }

  census_df
}

#' Build comprehensive ISO alpha-2 to Census code mapping
#'
#' Produces a named character vector covering ALL countries with a match,
#' not just the handful hardcoded in policy_params.yaml.
#'
#' @param census_path Path to census_codes.csv
#' @param iso_path Path to ISO JSON file
#' @return Named character vector: names = alpha2 codes, values = Census codes
build_full_iso_census_map <- function(census_path = here('resources', 'census_codes.csv'),
                                      iso_path = here('data', 'countries-ISO-3166-1-alpha-2.json')) {
  census <- load_census_codes(census_path)
  iso <- load_iso_countries(iso_path)
  matched <- match_census_to_iso(
    census %>% rename(name = Name, code = Code),
    iso
  )
  matched <- matched %>% filter(!is.na(alpha2))
  setNames(matched$code, matched$alpha2)
}


# =============================================================================
# Parquet Dataset Helpers
# =============================================================================

#' Open the partitioned rate timeseries Parquet dataset
#'
#' Centralized loader that validates the path and returns an Arrow Dataset.
#' Requires the arrow package to be installed.
#'
#' @param parquet_path Path to the partitioned Parquet directory
#' @param partitioning Partitioning column name(s)
#' @return Arrow Dataset object
open_rate_timeseries <- function(parquet_path = here('data', 'timeseries', 'rate_timeseries_parquet'),
                                 partitioning = 'revision') {
  if (!requireNamespace('arrow', quietly = TRUE)) {
    stop('Package "arrow" is required. Install with: install.packages("arrow")')
  }
  if (!dir.exists(parquet_path)) {
    stop('Parquet dataset not found: ', parquet_path,
         '\nRun: Rscript scripts/combine_snapshots.R')
  }
  ds <- arrow::open_dataset(parquet_path, partitioning = partitioning)
  message('Opened Parquet dataset: ', parquet_path)
  ds
}

#' Write one revision's rate frame to Parquet without materialising it twice
#'
#' arrow::write_parquet() converts the WHOLE data.frame into an Arrow table
#' before writing a byte, and that table is not a cheap view of the R frame. R
#' keeps one copy of each distinct string in its global CHARSXP cache, so a
#' character column holds 8-byte pointers into it; Arrow materialises every
#' row's bytes in full. These frames are 81 character columns wide and the
#' largest of them hold per-row JSON that repeats heavily across rows
#' (duty_provenance_json, ch99_rules_json, special_programs_json,
#' statutory_alternatives_json), so the Arrow table runs well above the R frame
#' it came from -- and it exists alongside that frame, not instead of it.
#'
#' One legal state is ~4.85M rows by 172 columns, and the combine writes all of
#' a revision's states as one partition. 2025_rev_13 is three states:
#' 14,548,320 rows, 18.3 GB resident in R. Converting that in one call asked for
#' roughly 50 GB on top of it and the kernel killed the build 18 minutes into
#' the write (anon-rss 49,932,564 kB, global_oom, 2026-11-09 13:26:13), after
#' revision=2025_rev_13/ had been created but before any bytes landed in it.
#' 2026_rev_22 has four legal states, so this grows rather than being a ceiling.
#'
#' Writing row groups through ParquetFileWriter caps the Arrow side at one
#' chunk, leaving peak memory at the R frame plus a chunk instead of the R frame
#' plus all of it. rows_per_chunk defaults to 1e6 because that is effectively
#' what write_parquet already chose -- the partitions it wrote carry ~969,888
#' rows per row group -- so these files keep the layout the readers already see.
#'
#' The output stays a single data.parquet. Arrow would read several files from
#' one partition directory happily enough, but scripts/backfill_provenance.R
#' looks up that exact name and skips the revision when it is absent, so
#' splitting a partition would quietly stop the provenance backfill finding
#' anything to do.
#'
#' Bytes go to a temporary name and are renamed once the writer closes cleanly.
#' The failed write above left an empty partition directory; a partial file
#' would have been worse, because open_dataset() reads whatever is there.
#'
#' Sort order is applied here, through row_order, rather than by sorting df
#' first. arrange() returns a second full frame, so the caller held two copies
#' of the revision at once: 19.4 GB plus 19.4 GB on 2025_rev_20, and 28.1 GB
#' plus 28.1 GB on 2026_rev_22, which is 56 GB on a 62 GB machine and is what
#' OOM-killed the combine at [138/145]. An integer permutation of 19.6M rows is
#' 78 MB, and chunk slicing applies it a row group at a time, so peak stays at
#' the frame plus one chunk. Verified to order identically to
#' arrange(valid_from, country, hts10): base radix and dplyr both sort
#' characters in the C locale, put NA last, and are stable, so ties keep the
#' same relative order and the files stay byte-identical.
#'
#' @param df Data frame to write (already schema-enforced)
#' @param path Destination .parquet file path
#' @param rows_per_chunk Rows converted to Arrow at a time
#' @param compression,compression_level Passed through to the writer properties
#' @param row_order Optional integer permutation of seq_len(nrow(df)) giving the
#'   order to write rows in. NULL writes df as it stands.
#' @return The path, invisibly
write_rate_parquet <- function(df, path, rows_per_chunk = 1e6,
                               compression = 'zstd', compression_level = 3L,
                               row_order = NULL) {
  if (!requireNamespace('arrow', quietly = TRUE)) {
    stop('Package "arrow" is required. Install with: install.packages("arrow")')
  }
  n   <- nrow(df)

  # A row_order that is not a permutation would silently drop or duplicate rows
  # in the written partition, so check it rather than trusting the caller.
  if (!is.null(row_order)) {
    if (length(row_order) != n) {
      stop('row_order has ', length(row_order), ' entries but df has ', n,
           ' rows -- the written partition would not match the frame.',
           call. = FALSE)
    }
    if (anyNA(row_order)) {
      stop('row_order contains NA -- those rows would be written as all-NA.',
           call. = FALSE)
    }
    row_order <- as.integer(row_order)
  }
  tmp <- paste0(path, '.partial')
  unlink(tmp)

  props <- arrow::ParquetWriterProperties$create(
    column_names      = names(df),
    compression       = compression,
    compression_level = compression_level)
  # Column types come from the R classes, which row subsetting cannot change,
  # so the schema of an empty slice is the schema of every chunk. If that ever
  # stopped holding, WriteTable() rejects the mismatched table rather than
  # writing a column under the wrong type.
  schema <- arrow::Table$create(df[0, , drop = FALSE])$schema
  sink   <- arrow::FileOutputStream$create(tmp)
  writer <- arrow::ParquetFileWriter$create(schema, sink, properties = props)

  finished <- FALSE
  on.exit({
    if (!finished) {
      try(writer$Close(), silent = TRUE)
      try(sink$close(), silent = TRUE)
      unlink(tmp)
    }
  }, add = TRUE)

  if (n == 0) {
    writer$WriteTable(arrow::Table$create(df), chunk_size = 1L)
  } else {
    for (start in seq.int(1L, n, by = rows_per_chunk)) {
      last  <- min(start + rows_per_chunk - 1L, n)
      idx   <- if (is.null(row_order)) start:last else row_order[start:last]
      chunk <- arrow::Table$create(df[idx, , drop = FALSE])
      writer$WriteTable(chunk, chunk_size = last - start + 1L)
      # rm() drops the R binding, but the Arrow table's buffers are held by C++
      # until the R object is finalised, so without a collection here the chunks
      # accumulate instead of being reused: measured 36.96 GB peak on
      # 2025_rev_13 against an 18.4 GB frame, where one live chunk costs ~3.4 GB.
      # The row slice above is an ordinary R copy and needs collecting too.
      rm(chunk)
      gc(verbose = FALSE)
    }
  }

  writer$Close()
  try(sink$close(), silent = TRUE)
  finished <- TRUE

  if (!file.rename(tmp, path)) {
    unlink(tmp)
    stop('Wrote ', tmp, ' but could not move it into place at ', path, call. = FALSE)
  }
  invisible(path)
}

#' Swap a fully written directory into place.
#'
#' The parquet combine rewrites every partition, and it used to begin by
#' deleting the live directory -- so any stop between that delete and the last
#' partition (an OOM at [138/145], Ctrl-C, a failed revision on 2026-11-12) left
#' no parquet at all. Writers build `staging` beside `final` instead and call
#' this once it is complete: the previous dataset survives every failure before
#' it, and both moves are renames on one filesystem. Needs room for two copies
#' while the combine runs.
#'
#' @param staging Directory holding the complete new dataset
#' @param final   Directory readers use
swap_in_dir <- function(staging, final) {
  if (!dir.exists(staging)) stop('Nothing to swap in: ', staging, ' does not exist', call. = FALSE)
  old <- paste0(final, '.old')
  unlink(old, recursive = TRUE)
  if (dir.exists(final) && !file.rename(final, old)) {
    stop('Could not move ', final, ' aside to ', old, call. = FALSE)
  }
  if (!file.rename(staging, final)) {
    if (dir.exists(old)) file.rename(old, final)  # put the previous dataset back
    stop('Could not move ', staging, ' into place at ', final, call. = FALSE)
  }
  unlink(old, recursive = TRUE)
  invisible(final)
}

#' Rows in a parquet dataset, read from each file's footer.
#'
#' `open_dataset(dir) %>% count()` scans every row. On the 2019-2026 rate
#' dataset (787,498,800 rows, 146 files) it took 95 s and ~21 GB in a fresh
#' process. Run at the end of a combine whose R heap still held the largest
#' revisions, it pushed the process past its 40 GB cap on 2026-11-13, after
#' every partition was written and before the swap. The footers give the same
#' count in under a second, and a file that does not open fails here just as it
#' would in the scan. Writers' temporary files end in `.parquet.partial`, so
#' they are never counted.
#'
#' @param dir Dataset root (hive partitions below it)
#' @return Total row count (numeric)
parquet_dataset_rows <- function(dir) {
  files <- list.files(dir, pattern = '\\.parquet$', recursive = TRUE, full.names = TRUE)
  if (length(files) == 0) stop('No parquet files under ', dir, call. = FALSE)
  sum(vapply(files, function(f) as.numeric(arrow::ParquetFileReader$create(f)$num_rows),
             numeric(1)))
}

#' Query the rate timeseries with optional filters
#'
#' Returns a lazy Arrow query (call collect() to materialize).
#' All filter parameters are optional — NULL means no filter (full dataset).
#'
#' @param ds Arrow Dataset from open_rate_timeseries()
#' @param countries Character vector of Census country codes (NULL = all)
#' @param hts_codes Character vector of 10-digit HTS codes (NULL = all)
#' @param revisions Character vector of revision names (NULL = all)
#' @param date_range Length-2 Date vector for interval overlap (NULL = all)
#' @return Lazy Arrow query (not yet collected)
query_rates <- function(ds, countries = NULL, hts_codes = NULL,
                        revisions = NULL, date_range = NULL) {
  q <- ds
  if (!is.null(revisions)) {
    q <- q %>% filter(revision %in% revisions)
  }
  if (!is.null(countries)) {
    q <- q %>% filter(country %in% countries)
  }
  if (!is.null(hts_codes)) {
    q <- q %>% filter(hts10 %in% hts_codes)
  }
  if (!is.null(date_range)) {
    q <- q %>% filter(valid_from <= date_range[2], valid_until >= date_range[1])
  }
  q
}

#' Get all distinct HTS codes in the dataset
#'
#' @param ds Arrow Dataset
#' @return Character vector of all HTS10 codes
get_all_hts_codes <- function(ds) {
  ds %>%
    distinct(hts10) %>%
    collect() %>%
    pull(hts10) %>%
    sort()
}

#' Get all distinct country codes in the dataset
#'
#' @param ds Arrow Dataset
#' @return Character vector of all Census country codes
get_all_country_codes_from_ds <- function(ds) {
  ds %>%
    distinct(country) %>%
    collect() %>%
    pull(country) %>%
    sort()
}

#' Validate that an HTS column contains properly formatted 10-digit codes
#'
#' @param df Data frame to validate
#' @param col Name of the HTS column
#' @return TRUE (invisibly) if all valid, FALSE with warning if not
validate_hts_column <- function(df, col = 'hts10') {
  vals <- df[[col]]
  bad <- vals[!grepl('^[0-9]{10}$', vals) & !is.na(vals)]
  if (length(bad) > 0) {
    warning('Found ', length(bad), ' non-standard HTS codes: ',
            paste(head(bad, 5), collapse = ', '))
  }
  invisible(length(bad) == 0)
}


# =============================================================================
# File I/O Helpers
# =============================================================================

#' Get the most recent HTS archive file
#'
#' @param year Year to look for (default: current year)
#' @return Path to most recent JSON file
get_latest_hts_archive <- function(year = format(Sys.Date(), '%Y'),
                                   archive_dir = here('data', 'hts_archives')) {
  files <- list.files(
    archive_dir,
    pattern = paste0('hts_', year, '.*\\.json$'),
    full.names = TRUE
  )

  if (length(files) == 0) {
    stop(paste('No HTS archive found for year', year))
  }

  # Return most recently modified
  file_info <- file.info(files)
  files[which.max(file_info$mtime)]
}

#' Ensure output directory exists
#'
#' @param path Directory path
ensure_dir <- function(path) {
  if (!dir.exists(path)) {
    dir.create(path, recursive = TRUE)
  }
  return(path)
}


# =============================================================================
# Policy Parameters (YAML)
# =============================================================================

#' Load policy parameters from YAML config
#'
#' Returns a list with convenience fields unpacked for direct use.
#'
#' @param yaml_path Path to policy_params.yaml
#' @param use_policy_dates If TRUE (default), swap date-sensitive config fields
#'   (IEEPA invalidation, S122 effective/expiry) to their policy_effective_date
#'   equivalents. Set FALSE when using --use-hts-dates or for utilities that
#'   need raw HTS timing. See docs/policy_timing.md.
#' @return List with raw params plus convenience fields
# Parsed policy params, keyed by (path, mtime, use_policy_dates).
#
# The YAML was re-read and re-parsed on EVERY call, and there are ~28 call sites
# across src/ — 06_calculate_rates alone calls it twice per revision and
# 09_daily_series four times. Each call also re-printed the three "Policy dates:"
# lines, which is why they appear six-plus times per revision in the build log.
#
# Keyed on mtime so editing config/policy_params.yaml mid-session still
# invalidates; keyed on use_policy_dates because that flag changes the returned
# object, and a cache that ignored it would hand back the wrong date basis.
.policy_params_cache <- new.env(parent = emptyenv())

load_policy_params <- function(yaml_path = here('config', 'policy_params.yaml'),
                               use_policy_dates = TRUE) {
  if (!file.exists(yaml_path)) {
    stop('Policy params YAML not found: ', yaml_path)
  }

  .cache_key <- paste(normalizePath(yaml_path, mustWork = FALSE),
                      as.numeric(file.info(yaml_path)$mtime),
                      isTRUE(use_policy_dates), sep = '|')
  if (!is.null(.policy_params_cache[[.cache_key]])) {
    return(.policy_params_cache[[.cache_key]])
  }

  params <- read_yaml(yaml_path)

  # Unpack convenience fields for country codes
  for (nm in names(params$country_codes)) {
    params[[nm]] <- params$country_codes[[nm]]
  }

  # ISO_TO_CENSUS as named character vector
  params$ISO_TO_CENSUS <- unlist(params$iso_to_census)

  # EU27_CODES as character vector, EU27_NAMES as named vector
  params$EU27_CODES <- names(params$eu27_codes)
  params$EU27_NAMES <- unlist(params$eu27_codes)
  names(params$EU27_NAMES) <- params$EU27_CODES

  # Section 232 chapters as flat vector
  params$SECTION_232_CHAPTERS <- unlist(params$section_232_chapters)

  # Authority columns as named vector
  params$AUTHORITY_COLUMNS <- unlist(params$authority_columns)

  # Section 301 rates as tibble
  if (!is.null(params$section_301_rates)) {
    params$SECTION_301_RATES <- tibble(
      ch99_pattern = map_chr(params$section_301_rates, 'ch99_pattern'),
      s301_rate = map_dbl(params$section_301_rates, 's301_rate')
    )
  }

  # Floor rates
  params$EU_FLOOR_RATE <- params$floor_rates$eu_floor
  params$FLOOR_RATE <- params$floor_rates$floor_rate
  params$FLOOR_COUNTRIES <- unlist(params$floor_rates$floor_countries)

  # Weighted ETR reporting config
  if (!is.null(params$weighted_etr)) {
    if (!is.null(params$weighted_etr$policy_dates)) {
      params$WEIGHTED_ETR_POLICY_DATES <- tibble(
        date = as.Date(map_chr(params$weighted_etr$policy_dates, 'date')),
        label = map_chr(params$weighted_etr$policy_dates, 'label')
      )
    }
    if (!is.null(params$weighted_etr$tpc_name_fixes)) {
      params$TPC_NAME_FIXES <- unlist(params$weighted_etr$tpc_name_fixes)
    }
  }

  # IEEPA invalidation date (SCOTUS ruling)
  if (!is.null(params$ieepa_invalidation_date)) {
    params$IEEPA_INVALIDATION_DATE <- as.Date(params$ieepa_invalidation_date)
  } else {
    params$IEEPA_INVALIDATION_DATE <- NULL
  }

  # Swiss/Liechtenstein framework (EO 14346)
  if (!is.null(params$swiss_framework)) {
    params$SWISS_FRAMEWORK <- list(
      effective_date = as.Date(params$swiss_framework$effective_date),
      expiry_date = if(is.null(params$swiss_framework$expiry_date)) NULL else as.Date(params$swiss_framework$expiry_date),
      review_date = as.Date(params$swiss_framework$review_date %||% NA_character_),
      finalized = isTRUE(params$swiss_framework$finalized),
      countries = unlist(params$swiss_framework$countries)
    )
  }

  # USMCA utilization shares (DataWeb SPI S/S+)
  params$USMCA_SHARES <- list(
    mode = params$usmca_shares$mode %||% 'annual',
    year = params$usmca_shares$year %||% NULL,
    month = params$usmca_shares$month %||% NULL
  )

  # MFN exemption shares (FTA/GSP preference utilization)
  if (!is.null(params$mfn_exemption)) {
    params$MFN_EXEMPTION <- list(
      method = params$mfn_exemption$method %||% 'none',
      exclude_usmca_countries = isTRUE(params$mfn_exemption$exclude_usmca_countries)
    )
  } else {
    params$MFN_EXEMPTION <- list(method = 'none', exclude_usmca_countries = TRUE)
  }

  # Section 232 country exemptions (TRQ/quota agreements)
  if (!is.null(params$section_232_country_exemptions)) {
    params$S232_COUNTRY_EXEMPTIONS <- map(params$section_232_country_exemptions, function(entry) {
      # Expand 'eu' mnemonic to EU27 codes
      raw_countries <- unlist(entry$countries)
      expanded <- if ('eu' %in% raw_countries) {
        c(setdiff(raw_countries, 'eu'), params$EU27_CODES)
      } else {
        raw_countries
      }
      list(
        countries = expanded,
        rate = entry$rate,
        applies_to = unlist(entry$applies_to),
        expiry_date = if (!is.null(entry$expiry_date)) as.Date(entry$expiry_date) else NULL
      )
    })
  } else {
    params$S232_COUNTRY_EXEMPTIONS <- list()
  }

  # Series horizon
  if (!is.null(params$series_horizon$end_date)) {
    params$SERIES_HORIZON_END <- as.Date(params$series_horizon$end_date)
  } else {
    params$SERIES_HORIZON_END <- Sys.Date()
  }

  # Section 122 (Trade Act §122, 150-day statutory limit)
  if (!is.null(params$section_122)) {
    params$SECTION_122 <- list(
      effective_date = as.Date(params$section_122$effective_date),
      expiry_date = as.Date(params$section_122$expiry_date),
      finalized = isTRUE(params$section_122$finalized)
    )
  }

  # Swap policy dates if requested (SCOTUS ruling + S122 coordination)
  if (use_policy_dates) {
    if (!is.null(params$ieepa_invalidation_policy_date)) {
      params$IEEPA_INVALIDATION_DATE <- as.Date(params$ieepa_invalidation_policy_date)
      message('  Policy dates: IEEPA invalidation -> ', params$IEEPA_INVALIDATION_DATE)
    }
    if (!is.null(params$section_122$policy_effective_date)) {
      params$SECTION_122$effective_date <- as.Date(params$section_122$policy_effective_date)
      message('  Policy dates: S122 effective -> ', params$SECTION_122$effective_date)
    }
    if (!is.null(params$section_122$policy_expiry_date)) {
      params$SECTION_122$expiry_date <- as.Date(params$section_122$policy_expiry_date)
      message('  Policy dates: S122 expiry -> ', params$SECTION_122$expiry_date)
    }
  }

  # Section 232 annexes (April 2026 proclamation)
  if (!is.null(params$section_232_annexes)) {
    params$S232_ANNEXES <- params$section_232_annexes
    params$S232_ANNEXES$effective_date <- as.Date(params$section_232_annexes$effective_date)
  }

  # Section 201 (Trade Act §201 safeguards). Currently models Solar 201:
  # the HTS lists out-of-quota rates that don't reflect annual step-down,
  # so we override with the published current rate.
  if (!is.null(params$section_201)) {
    params$SECTION_201 <- params$section_201
  }

  # Section 301 forced labor (60 economies; 91 FR 47318 / 91 FR 47717).
  # The UPPER-case key is what collect_activation_adjustments() looks for, so
  # presence of this block is what arms the 2026-07-24 activation gate.
  if (!is.null(params$section_301_forced_labor)) {
    params$SECTION_301_FORCED_LABOR <- params$section_301_forced_labor
    params$SECTION_301_FORCED_LABOR$effective_date <-
      as.Date(params$section_301_forced_labor$effective_date)
    if (!is.null(params$section_301_forced_labor$patented_pharma_exempt_date)) {
      params$SECTION_301_FORCED_LABOR$patented_pharma_exempt_date <-
        as.Date(params$section_301_forced_labor$patented_pharma_exempt_date)
    }
    # Country scope = the union of the four tiers. collect_activation_adjustments()
    # reads `countries` for its gate scope; without it the gate would zero
    # rate_s301fl for every country, including the investigated ones.
    fl <- params$SECTION_301_FORCED_LABOR
    params$SECTION_301_FORCED_LABOR$countries <- unique(c(
      fl$tier_10pct, fl$tier_10pct_net_mfn,
      fl$tier_12_5pct, fl$tier_12_5pct_net_mfn
    ))
  }

  # Section 301 Brazil (91 FR 45516). Same arming semantics as above.
  if (!is.null(params$section_301_brazil)) {
    params$SECTION_301_BRAZIL <- params$section_301_brazil
    params$SECTION_301_BRAZIL$effective_date <-
      as.Date(params$section_301_brazil$effective_date)
  }

  # Section 338 Canada (19 U.S.C. 1338; 91 FR 46653 et seq.). Dormant until
  # 2026-08-22 per Proclamation 11056; this block arms the activation gate.
  if (!is.null(params$section_338)) {
    params$SECTION_338 <- params$section_338
    params$SECTION_338$effective_date <- as.Date(params$section_338$effective_date)
  }

  # Local paths (optional user-specific file locations)
  params$LOCAL_PATHS <- load_local_paths()

  .policy_params_cache[[.cache_key]] <- params
  return(params)
}


#' Load optional local paths configuration
#'
#' Reads config/local_paths.yaml if present. Returns a named list of paths,
#' with NULL for any unset entries. Never required for core build.
#'
#' @param yaml_path Path to local_paths.yaml
#' @return Named list with import_weights, tpc_benchmark, tariff_etrs_repo
get_country_constants <- function(pp = NULL) {
  if (is.null(pp)) pp <- tryCatch(load_policy_params(), error = function(e) NULL)
  list(
    CTY_CHINA  = if (!is.null(pp)) pp$CTY_CHINA  else '5700',
    CTY_CANADA = if (!is.null(pp)) pp$CTY_CANADA else '1220',
    CTY_MEXICO = if (!is.null(pp)) pp$CTY_MEXICO else '2010',
    CTY_JAPAN  = if (!is.null(pp)) pp$CTY_JAPAN  else '5880',
    CTY_UK     = if (!is.null(pp)) pp$CTY_UK     else '4120',
    CTY_HK     = if (!is.null(pp)) pp$CTY_HK     else '5820',
    EU27_CODES = if (!is.null(pp)) pp$EU27_CODES else c(
      '4330', '4231', '4870', '4791', '4910', '4351', '4099', '4470', '4050',
      '4279', '4280', '4840', '4370', '4190', '4759', '4490', '4510', '4239',
      '4730', '4210', '4550', '4710', '4850', '4359', '4792', '4700', '4010'
    ),
    EU27_NAMES = if (!is.null(pp)) pp$EU27_NAMES else c(
      '4330' = 'Austria', '4231' = 'Belgium', '4870' = 'Bulgaria',
      '4791' = 'Croatia', '4910' = 'Cyprus', '4351' = 'Czech Republic',
      '4099' = 'Denmark', '4470' = 'Estonia', '4050' = 'Finland',
      '4279' = 'France', '4280' = 'Germany', '4840' = 'Greece',
      '4370' = 'Hungary', '4190' = 'Ireland', '4759' = 'Italy',
      '4490' = 'Latvia', '4510' = 'Lithuania', '4239' = 'Luxembourg',
      '4730' = 'Malta', '4210' = 'Netherlands', '4550' = 'Poland',
      '4710' = 'Portugal', '4850' = 'Romania', '4359' = 'Slovakia',
      '4792' = 'Slovenia', '4700' = 'Spain', '4010' = 'Sweden'
    ),
    ISO_TO_CENSUS = if (!is.null(pp)) pp$ISO_TO_CENSUS else tryCatch(
      build_full_iso_census_map(),
      error = function(e) c(
        'CN' = '5700', 'CA' = '1220', 'MX' = '2010',
        'JP' = '5880', 'UK' = '4120', 'GB' = '4120',
        'AU' = '6021', 'KR' = '5800', 'RU' = '4621',
        'AR' = '3570', 'BR' = '3510', 'UA' = '4623'
      )
    ),
    STEEL_CHAPTERS = if (!is.null(pp)) pp$section_232_chapters$steel else c('72', '73'),
    ALUM_CHAPTERS  = if (!is.null(pp)) pp$section_232_chapters$aluminum else c('76')
  )
}


load_local_paths <- function(yaml_path = here('config', 'local_paths.yaml')) {
  defaults <- list(
    import_weights = NULL,
    tpc_benchmark = 'data/tpc/tariff_by_flow_day.csv',
    tariff_etrs_repo = NULL
  )

  if (!file.exists(yaml_path)) return(defaults)

  raw <- tryCatch(read_yaml(yaml_path), error = function(e) {
    warning('Failed to parse local_paths.yaml: ', conditionMessage(e))
    return(list())
  })

  # Merge with defaults (YAML nulls become R NULLs)
  for (nm in names(defaults)) {
    if (!is.null(raw[[nm]])) defaults[[nm]] <- raw[[nm]]
  }
  return(defaults)
}


# =============================================================================
# Revision / Archive Helpers
# =============================================================================

#' Parse a revision identifier into year and revision type
#'
#' Handles both year-prefixed and plain formats:
#'   '2026_rev_3'  -> list(year=2026, rev='rev_3')
#'   '2026_basic'  -> list(year=2026, rev='basic')
#'   'rev_32'      -> list(year=2025, rev='rev_32')
#'   'basic'       -> list(year=2025, rev='basic')
#'
#' @param revision Character revision identifier
#' @return List with year (integer) and rev (character) components
parse_revision_id <- function(revision) {
  if (grepl('^[0-9]{4}_', revision)) {
    year <- as.integer(substr(revision, 1, 4))
    rev <- sub('^[0-9]{4}_', '', revision)
    return(list(year = year, rev = rev))
  }
  return(list(year = 2025L, rev = revision))
}


#' Build USITC release name from revision identifier
#'
#' Maps a revision ID to the USITC release name used in API URLs.
#' Returns NA for pre-2025 revisions (no API access).
#'
#' @param revision Character revision identifier (e.g., 'rev_18', '2026_basic')
#' @return Character release name (e.g., '2025HTSRev18') or NA
build_release_name <- function(revision) {
  parsed <- parse_revision_id(revision)
  year <- parsed$year
  rev <- parsed$rev

  if (year < 2025) return(NA_character_)

  if (rev == 'basic') {
    return(paste0(year, 'HTSBasic'))
  }

  # Extract numeric part from rev_N
  rev_num <- as.integer(sub('^rev_', '', rev))
  if (is.na(rev_num)) return(NA_character_)

  return(paste0(year, 'HTSRev', rev_num))
}


#' Build USITC Chapter 99 PDF download URL
#'
#' Uses the USITC reststop file endpoint to construct a URL for downloading
#' the Chapter 99 PDF for a specific HTS release.
#'
#' @param release_name Character release name from build_release_name()
#' @return Character URL string
build_chapter99_url <- function(release_name) {
  paste0('https://hts.usitc.gov/reststop/file?release=',
         URLencode(release_name, reserved = TRUE),
         '&filename=Chapter+99')
}


#' Load revision dates from config CSV
#'
#' @param csv_path Path to revision_dates.csv
#' @param use_policy_dates If TRUE (default), swap policy_effective_date into
#'   effective_date where populated. This uses legal policy dates instead of
#'   HTS revision dates. Set FALSE or pass --use-hts-dates to use raw HTS dates.
#'   See docs/policy_timing.md for details on which revisions are affected.
#' @return Tibble with revision, effective_date, tpc_date
load_revision_dates <- function(csv_path = here('config', 'revision_dates.csv'),
                                use_policy_dates = TRUE) {
  if (!file.exists(csv_path)) {
    stop('Revision dates CSV not found: ', csv_path,
         '\nRun scraper or create manually.')
  }

  # Read with known columns; any extra columns (e.g., needs_review) are
  # auto-typed so the spec doesn't warn when they're absent from the CSV.
  dates <- read_csv(csv_path, col_types = cols(
    revision = col_character(),
    effective_date = col_date(),
    policy_effective_date = col_date(),
    tpc_date = col_date(),
    policy_event = col_character(),
    tpc_policy_revision = col_character()
  ))

  # Validate
  stopifnot(all(!is.na(dates$revision)))
  stopifnot(all(!is.na(dates$effective_date)))
  stopifnot(!any(duplicated(dates$revision)))

  # Check for unresolved placeholder dates
  if ('needs_review' %in% names(dates)) {
    unreviewed <- dates %>% filter(!is.na(needs_review) & needs_review == 'TRUE')
    if (nrow(unreviewed) > 0) {
      stop(
        nrow(unreviewed), ' revision(s) have unreviewed placeholder dates:\n',
        paste0('  ', unreviewed$revision, '  effective_date=', unreviewed$effective_date,
               collapse = '\n'),
        '\n\nThe API publication date is NOT the policy effective date.',
        '\nOpen config/revision_dates.csv, set the correct effective_date,',
        '\nand remove or clear the needs_review column for these rows.'
      )
    }
    # Drop the column after validation — downstream code doesn't need it
    dates <- dates %>% select(-needs_review)
  }

  # Optionally swap policy_effective_date into effective_date
  if (use_policy_dates && 'policy_effective_date' %in% names(dates)) {
    n_swapped <- sum(!is.na(dates$policy_effective_date))
    if (n_swapped > 0) {
      dates <- dates %>%
        mutate(effective_date = if_else(!is.na(policy_effective_date),
                                        policy_effective_date,
                                        effective_date))
      message('  Policy dates: swapped ', n_swapped, ' revision effective dates')
    }
  }

  # Sort by effective_date
  dates <- dates %>% arrange(effective_date)

  message('Loaded ', nrow(dates), ' revision dates from ', csv_path)
  message('  Date range: ', min(dates$effective_date), ' to ', max(dates$effective_date))
  message('  TPC validation dates: ', sum(!is.na(dates$tpc_date)))

  return(dates)
}


#' List the HTS JSON exports in an archive directory
#'
#' Only the exports themselves (hts_2026_rev_24.json, hts_2026_basic.json):
#' the retrieval record written beside each download (hts_2026_rev_24.json
#' .source.json) and any other dotted name are not revisions.
#'
#' @param archive_dir Path to HTS JSON archive directory
#' @param year Year (default: any four digits)
#' @return Character vector of file names
archive_json_files <- function(archive_dir = here('data', 'hts_archives'), year = '\\d{4}') {
  list.files(archive_dir, pattern = paste0('^hts_', year, '_[^.]+\\.json$'))
}


#' List available HTS JSON archives
#'
#' Scans the archive directory and returns revision identifiers.
#'
#' @param archive_dir Path to HTS JSON archive directory
#' @param year Year prefix (default: 2025)
#' @return Character vector of revision identifiers
list_available_revisions <- function(archive_dir = here('data', 'hts_archives'), year = 2025) {
  files <- archive_json_files(archive_dir, year)

  # Extract revision from filename: hts_2025_rev_32.json -> rev_32, hts_2025_basic.json -> basic
  revisions <- str_match(files, paste0('hts_', year, '_(.+)\\.json'))[, 2]
  revisions <- revisions[!is.na(revisions)]

  return(revisions)
}


#' Resolve JSON path for a revision
#'
#' @param revision Revision identifier (e.g., 'basic', 'rev_1')
#' @param archive_dir HTS archive directory
#' @param year HTS year (default: 2025)
#' @return Full file path to JSON
resolve_json_path <- function(revision, archive_dir = here('data', 'hts_archives'), year = 2025) {
  parsed <- parse_revision_id(revision)
  path <- file.path(archive_dir, paste0('hts_', parsed$year, '_', parsed$rev, '.json'))

  if (!file.exists(path)) {
    stop('HTS JSON not found: ', path)
  }

  return(path)
}


#' Get available revisions across all years
#'
#' Scans the archive directory for all years present in a revision list
#' and returns full revision identifiers (with year prefix for non-2025).
#'
#' @param all_revisions Character vector of revision IDs from revision_dates.csv
#' @param archive_dir Path to HTS archive directory
#' @return Character vector of available revision identifiers
get_available_revisions_all_years <- function(all_revisions, archive_dir = here('data', 'hts_archives')) {
  years_needed <- unique(map_int(all_revisions, ~ parse_revision_id(.)$year))
  available <- character()
  for (yr in years_needed) {
    yr_revisions <- list_available_revisions(archive_dir, year = yr)
    # Always prefix with year for consistency (2025_basic, 2025_rev_1, etc.)
    yr_revisions <- paste0(yr, '_', yr_revisions)
    available <- c(available, yr_revisions)
  }
  return(available)
}


# =============================================================================
# HTS Concordance
# =============================================================================

#' Load and chain HTS product concordance for import remapping
#'
#' Reads the concordance CSV and builds a cumulative old->new mapping between
#' two revisions. Used to remap import product codes (which may reflect an
#' older HTS edition) to match snapshot product codes.
#'
#' @param concordance_path Path to hts_concordance.csv
#' @return Tibble with old_hts10, new_hts10, change_type columns
load_hts_concordance <- function(concordance_path = here('resources', 'hts_concordance.csv')) {
  if (!file.exists(concordance_path)) {
    warning('Concordance file not found: ', concordance_path)
    return(tibble(old_hts10 = character(), new_hts10 = character(), change_type = character()))
  }
  read_csv(concordance_path, col_types = cols(.default = col_character(),
                                               similarity = col_double()))
}


#' Remap import product codes using HTS concordance
#'
#' For imports whose hts10 does not appear in the snapshot, looks up the
#' concordance chain to find the successor code. Handles renames, splits,
#' and many-to-many mappings. When a code splits into multiple successors,
#' import value is divided equally among successors.
#'
#' @param imports Tibble with hts10, country (country_code), value columns
#' @param snapshot_codes Character vector of hts10 codes in the active snapshot
#' @param concordance Tibble from load_hts_concordance()
#' @return imports tibble with remapped hts10 codes and a `remapped` flag
remap_imports_via_concordance <- function(imports, snapshot_codes, concordance) {
  if (nrow(concordance) == 0) return(imports %>% mutate(remapped = FALSE))

  # Build old->new mapping (renames, splits, many_to_many — not 'added'/'dropped')
  mapping <- concordance %>%
    filter(!is.na(old_hts10), !is.na(new_hts10)) %>%
    select(old_hts10, new_hts10) %>%
    distinct()

  # Chain through transitive mappings (old->intermediate->new)
  # Iterate until stable — handles multi-step renames across revisions
  for (iter in 1:10) {
    chained <- mapping %>%
      inner_join(mapping, by = c('new_hts10' = 'old_hts10'), suffix = c('', '.next')) %>%
      filter(new_hts10.next != old_hts10)  # avoid cycles

    if (nrow(chained) == 0) break

    extended <- chained %>%
      select(old_hts10, new_hts10 = new_hts10.next) %>%
      distinct()

    # Replace intermediate mappings with chained ones
    mapping <- mapping %>%
      anti_join(chained %>% select(old_hts10, new_hts10), by = c('old_hts10', 'new_hts10')) %>%
      bind_rows(extended) %>%
      distinct()
  }

  # Only remap codes that are (a) missing from snapshot and (b) have a successor in snapshot
  missing_codes <- setdiff(unique(imports$hts10), snapshot_codes)
  useful_mapping <- mapping %>%
    filter(old_hts10 %in% missing_codes, new_hts10 %in% snapshot_codes)

  if (nrow(useful_mapping) == 0) return(imports %>% mutate(remapped = FALSE))

  # Count successors per old code (for splits, divide value equally)
  successor_counts <- useful_mapping %>% count(old_hts10, name = 'n_successors')
  useful_mapping <- useful_mapping %>% left_join(successor_counts, by = 'old_hts10')

  # Split imports into remappable and not
  imports_remap <- imports %>%
    filter(hts10 %in% useful_mapping$old_hts10) %>%
    inner_join(useful_mapping, by = c('hts10' = 'old_hts10'), relationship = 'many-to-many') %>%
    mutate(
      hts10 = new_hts10,
      value = value / n_successors,
      remapped = TRUE
    ) %>%
    select(-new_hts10, -n_successors)

  imports_keep <- imports %>%
    filter(!hts10 %in% useful_mapping$old_hts10) %>%
    mutate(remapped = FALSE)

  result <- bind_rows(imports_keep, imports_remap)

  n_remapped <- sum(result$remapped)
  if (n_remapped > 0) {
    cat('  Concordance: remapped', n_remapped, 'import rows (',
        length(unique(useful_mapping$old_hts10)), 'codes)\n')
  }

  return(result)
}


# =============================================================================
# Rate Schema
# =============================================================================

#' Canonical column vector for rate output
#'
#' Design notes on quantity/unit fields (per U.S. HTSUS methodology):
#'   - reported_unit_1/2: Statistical reporting units from the HTS 10-digit line.
#'     These are nonlegal statistical elements required on customs entry documents.
#'     They do NOT by themselves drive duty calculation.
#'   - duty_basis_unit: The unit extracted from the legal rate expression (e.g., "kg"
#'     from "30.5¢/kg + 8.5%", "pf.liter" from "2.1¢/pf.liter"). This is the unit
#'     that enters the duty math for specific/compound rates.
#'   - is_qty_duty_relevant: TRUE only when rate_basis is 'specific' or 'compound'.
#'     For ad valorem rates, duty is on customs value, not quantity.
#'   - quantity_source: Where the duty_basis_unit was derived from (rate_text,
#'     chapter_note, override, or NA if not quantity-relevant).
#'   - rounding_rule: Which 19 CFR 159.3 rounding applies:
#'     "19cfr159.3_value" for ad valorem (value in even dollars),
#'     "19cfr159.3_specific_lte1" for specific rates <= $1/unit,
#'     "19cfr159.3_specific_gt1" for specific rates > $1/unit.
#' Per-authority additional-duty rate columns — SINGLE SOURCE OF TRUTH
#'
#' Every column here is an additional ad valorem duty that stacks onto base_rate.
#' This list previously existed as ~14 hardcoded copies across src/ (zero-fill
#' initializers, select() lists, NA-fill lists, export column sets). Adding an
#' authority therefore meant editing all of them, and missing one produced silent
#' NAs that got coalesced to 0 — i.e. a duty quietly dropped. Use this constant
#' (or zero_fill_authority_rates()) instead of writing the list out again.
#'
#' NB: 'rate_other' stays LAST so downstream code that treats it as the residual
#' bucket keeps working.
#' Section 232 rates split by ACTION
#'
#' EO 14289 operates on distinct §232 actions, not on "Section 232" as a whole:
#' auto EXCLUDES steel and aluminum (sec. 3(a)(i)), while steel and aluminum
#' STACK WITH EACH OTHER (sec. 3(a)(iii)). Neither rule is expressible against a
#' single collapsed `rate_232` scalar — a derivative containing both steel and
#' aluminum owes duty on both contents and would otherwise under-collect.
#'
#' `rate_232` is retained as the RESOLVED TOTAL across actions, so every existing
#' consumer keeps working; these columns carry the attribution underneath it.
#' Keep the keys in sync with `authorities:` in config/stacking_rules.yaml.
S232_ACTION_RATE_COLS <- c(
  'rate_232_auto', 'rate_232_steel', 'rate_232_aluminum',
  'rate_232_copper', 'rate_232_other'
)

AUTHORITY_RATE_COLS <- c(
  'rate_232', 'rate_301', 'rate_ieepa_recip', 'rate_ieepa_fent',
  'rate_s122', 'rate_section_201', 'rate_s301fl', 'rate_s301br', 'rate_s301_maritime', 'rate_s338', 'rate_other',
  'rate_adcvd',
  S232_ACTION_RATE_COLS
)


#' Per-action §232 columns on a STATUTORY basis
#'
#' Derived from S232_ACTION_RATE_COLS so the two lists cannot drift.
STATUTORY_S232_ACTION_RATE_COLS <- paste0('statutory_', S232_ACTION_RATE_COLS)


#' Weighted rate column -> its statutory counterpart
#'
#' 06_calculate_rates.R deliberately scales the weighted columns by trade shares
#' (MFN exemption share, then USMCA share), so `rate_*` answers "what does the
#' average dollar of this trade flow pay" while `statutory_*` answers "what is
#' the rate on this line". Both are wanted; this names the correspondence so the
#' statutory totals can be built without a second hand-maintained list.
#'
#' rate_adcvd has no statutory counterpart — it is never trade-weighted.
STATUTORY_RATE_COL_MAP <- c(
  base_rate        = 'statutory_base_rate',
  rate_232         = 'statutory_rate_232',
  rate_ieepa_recip = 'statutory_rate_ieepa_recip',
  rate_ieepa_fent  = 'statutory_rate_ieepa_fent',
  rate_301         = 'statutory_rate_301',
  rate_s122        = 'statutory_rate_s122',
  rate_section_201 = 'statutory_rate_section_201',
  rate_other       = 'statutory_rate_other',
  rate_s301fl      = 'statutory_rate_s301fl',
  rate_s301br      = 'statutory_rate_s301br',
  rate_s301_maritime = 'statutory_rate_s301_maritime',
  rate_s338        = 'statutory_rate_s338'
)


#' Earliest date each origin is dutiable at Column 2
#'
#' Cuba and North Korea have been non-NTR throughout the corpus. Russia and
#' Belarus were NOT: they held permanent normal trade relations until the
#' Suspending Normal Trade Relations with Russia and Belarus Act (Pub. L.
#' 117-110, signed 2022-04-08), which made their goods dutiable at Column 2 for
#' entries on or after 2022-04-09.
#'
#' This gate is load-bearing because gn3_column2_countries.csv back-fills
#' historical revisions from a LATER note — 304 of its 544 rows carry
#' fallback_from = 2026_rev_9 — so the parsed list reports Russia and Belarus as
#' non-NTR as far back as 2019. Applying Column 2 on that basis would swing
#' 2019-2021 Russian lines from Free to 149.5%: a large OVERSTATEMENT, and the
#' failure direction that is hardest to notice because the rate merely looks high.
NON_NTR_EFFECTIVE_FROM <- c(
  '2390' = '1900-01-01',   # Cuba
  '5790' = '1900-01-01',   # North Korea
  '4621' = '2022-04-09',   # Russia   — Pub. L. 117-110
  '4622' = '2022-04-09'    # Belarus  — Pub. L. 117-110
)


#' Load the non-NTR (Column 2) origins for a revision, as census codes
#'
#' Parsed per revision from HTSUS General Note 3(b) into
#' resources/gn3_column2_countries.csv by src/parse_general_note_3.R, then gated
#' by NON_NTR_EFFECTIVE_FROM so back-filled rows cannot apply Column 2 before an
#' origin actually lost normal trade relations.
#'
#' Fails loud when a listed country name does not resolve. A silent drop here is
#' the worst possible failure mode: the origin keeps its Column 1 rate and the
#' understatement is invisible. "Republic of Belarus" did exactly that.
#'
#' @param revision_id Revision to load (e.g. "2026_rev_13")
#' @param effective_date Revision effective date; gates the PNTR withdrawals
#' @param strict Stop on unresolved names (TRUE) or warn and continue
#' @return Character vector of census country codes (possibly empty)
load_non_ntr_countries <- function(revision_id, effective_date = NULL,
                                   strict = TRUE) {
  path <- here('resources', 'gn3_column2_countries.csv')
  if (!file.exists(path)) {
    warning('gn3_column2_countries.csv not found — Column 2 will not be applied')
    return(character(0))
  }
  g <- suppressMessages(readr::read_csv(path, show_col_types = FALSE))
  if (!all(c('country_name', 'revision') %in% names(g))) return(character(0))

  rows <- g[g$revision == revision_id, , drop = FALSE]
  if (nrow(rows) == 0) {
    # Carry forward from the nearest EARLIER revision that has rows. emit_gn3()
    # refreshes this CSV per revision, but a brand-new revision built before its
    # rows land (or while reststop is down) used to fall through here and
    # silently switch Column 2 OFF — 2026_rev_14-16 shipped with Cuba/North
    # Korea/Russia/Belarus on Column 1 rates for exactly this reason. Non-NTR
    # status is sticky (it ends only by statute, which lands in a later CSV
    # refresh as that revision's own rows), so the nearest earlier list is the
    # correct reading. Pre-2022 revisions (before any extracted rows exist)
    # still return empty: no earlier revision qualifies.
    rev_key <- function(r) {
      m <- regmatches(r, regexec('^([0-9]{4})_(?:rev_([0-9]+)|basic)$', r))
      vapply(m, function(p) {
        if (length(p) < 3 || p[2] == '') return(NA_real_)
        as.numeric(p[2]) * 1000 + ifelse(p[3] == '', 0, as.numeric(p[3]))
      }, numeric(1))
    }
    this_key <- rev_key(revision_id)
    cand <- unique(g$revision)
    keys <- rev_key(cand)
    ok <- !is.na(keys) & !is.na(this_key) & keys < this_key
    if (!any(ok)) return(character(0))
    fallback_rev <- cand[ok][which.max(keys[ok])]
    warning('GN 3(b): no Column 2 rows for ', revision_id,
            ' in gn3_column2_countries.csv — carrying forward from ',
            fallback_rev, '. Run emit_gn3() to extract this revision.')
    rows <- g[g$revision == fallback_rev, , drop = FALSE]
  }

  names_uniq <- unique(rows$country_name)
  resolved <- lapply(names_uniq, resolve_country_name)
  bad <- names_uniq[lengths(resolved) == 0]
  if (length(bad) > 0) {
    msg <- paste0('GN 3(b) non-NTR countries did not resolve to census codes for ',
                  revision_id, ': ', paste(bad, collapse = ', '),
                  '. These origins would silently keep their Column 1 rate. ',
                  'Add an alias in .resolve_one_country().')
    if (isTRUE(strict)) stop(msg, call. = FALSE) else warning(msg)
  }
  codes <- unique(as.character(unlist(resolved)))

  # Gate the PNTR withdrawals. Without an effective date we cannot tell whether
  # a back-filled row is anachronistic, so drop the date-gated origins rather
  # than risk applying Column 2 before it was owed.
  if (length(codes) > 0) {
    eff <- suppressWarnings(as.Date(effective_date))
    keep <- vapply(codes, function(cc) {
      from <- NON_NTR_EFFECTIVE_FROM[[cc]]
      if (is.null(from)) return(TRUE)          # not date-gated
      if (is.na(eff)) return(as.Date(from) <= as.Date('1900-01-02'))
      eff >= as.Date(from)
    }, logical(1))
    dropped <- codes[!keep]
    if (length(dropped) > 0) {
      message('  Column 2: excluded ', length(dropped), ' origin(s) not yet non-NTR at ',
              if (is.na(eff)) 'unknown date' else format(eff),
              ' (', paste(dropped, collapse = ', '), ')')
    }
    codes <- codes[keep]
  }
  codes
}


#' Parse an HTS duty-rate string into an ad valorem rate plus an explicit status
#'
#' Used for BOTH rate columns. Column 2 preserves 1930 Smoot-Hawley drafting and
#' is the messier of the two, but Column 1 carries the same forms: fractional percents ("33 1/3%"), percents apportioned to parts
#' of an article ("45% on the case"), per-unit compounds ("$1.15/1,000 + 40%"),
#' and duty caps expressed in prose.
#'
#' The contract is that EVERY string resolves to a named status. Returning NA
#' with no explanation is what let 376 of 829 strings look merely "unparseable"
#' when in fact most were recoverable and the rest were knowably specific-only.
#'
#' Statuses:
#'   free           no duty
#'   ad_valorem     a whole-article percent, fully captured
#'   compound       whole-article percent captured; a specific component is NOT
#'                  representable ad valorem, so the rate understates
#'   specific_only  no percent at all — ad valorem is 0 but duty IS owed
#'   apportioned    every percent attaches to a COMPONENT ("on the case"), so no
#'                  single article-level rate exists without component values
#'   alt_base_pct   a percent of something OTHER than customs value ("50 percent
#'                  of the cost of such parts", "2 percent of the fair retail
#'                  value"). These look parseable and are the most dangerous
#'                  strings here: applying them as ad valorem on full value
#'                  would silently overstate duty
#'   ch98_conditional  Chapter 98 special classification — duty defined by
#'                  reference to repairs, drawback or a subchapter note, so it
#'                  cannot be evaluated from the tariff line alone
#'   free_conditional  free subject to a condition ("Free, under bond")
#'   cross_reference  duty defined by reference to another tariff line (GRI 3
#'                  sets and ensembles, parts and accessories, "the rate
#'                  applicable in the absence of this heading")
#'   missing        empty or a literal "NA" string written into the field
#'   unparsed       nothing matched; must never occur silently
#'
#' @param x Character vector of Column 2 rate strings
#' @return tibble(ad_valorem, has_specific, is_capped, status)
parse_duty_rate_string <- function(x) {
  n <- length(x)
  ad <- rep(NA_real_, n); spec <- rep(FALSE, n)
  capped <- rep(FALSE, n); status <- rep('unparsed', n)

  # "33 1/3%" and "16 2/3%" — mixed fractions predate decimal drafting.
  num <- function(s) {
    s <- trimws(s)
    m <- regmatches(s, regexec('^([0-9]+)\\s+([0-9]+)/([0-9]+)$', s))[[1]]
    if (length(m) == 4) return(as.numeric(m[2]) + as.numeric(m[3]) / as.numeric(m[4]))
    suppressWarnings(as.numeric(s))
  }

  for (i in seq_len(n)) {
    s <- x[i]
    if (is.na(s) || !nzchar(trimws(s)) || identical(trimws(s), 'NA')) {
      status[i] <- 'missing'; next
    }
    # Repair PDF/text-extraction hyphenation before matching. The source text
    # carries line-break artifacts mid-word — "thou- sand", "appli- cable",
    # "internal- revenue" — which would otherwise defeat every keyword below.
    s <- gsub('([a-z])-\\s+([a-z])', '\\1\\2', s, perl = TRUE)
    # A duty defined by reference to ANOTHER tariff line (GRI 3 sets and
    # ensembles, parts and accessories, "in the absence of this heading").
    # Resolving it means resolving the referenced line first.
    if (grepl('rate (applicable|of duty applicable)', s, ignore.case = TRUE)) {
      status[i] <- 'cross_reference'; next
    }
    if (grepl('^\\s*free\\s*$', s, ignore.case = TRUE)) {
      ad[i] <- 0; status[i] <- 'free'; next
    }
    if (grepl('^\\s*free\\s*,', s, ignore.case = TRUE)) {
      status[i] <- 'free_conditional'; next          # "Free, under bond"
    }
    # Chapter 98 special classification provisions. The duty is defined by
    # reference to repairs, drawback, or a subchapter note rather than by a rate,
    # so it is not derivable from the tariff line.
    if (grepl('u\\.s\\. note|under bond|drawback|previously exported|repairs or ?alterations|value of such processing|full value of the imported article',
              s, ignore.case = TRUE)) {
      status[i] <- 'ch98_conditional'; next
    }
    # A percent of a base OTHER than customs value. Must not become ad valorem.
    if (grepl('percent of (the|such)', s, ignore.case = TRUE)) {
      status[i] <- 'alt_base_pct'; next
    }
    # A duty cap stated in prose ("the total duty shall not exceed ...").
    capped[i] <- grepl('shall not exceed', s, ignore.case = TRUE)
    # Any per-unit money or cents amount => a specific component exists.
    spec[i] <- grepl('\\$|¢|cents', s, ignore.case = TRUE)

    # Every percent token, with the text that follows it. A percent is
    # APPORTIONED when it is immediately qualified by "on <something>"
    # ("45% on the case"); otherwise it applies to the whole article.
    m <- gregexpr('([0-9]+(?:\\.[0-9]+)?(?:\\s+[0-9]+/[0-9]+)?)\\s*%(\\s*on\\b)?',
                  s, perl = TRUE)
    toks <- regmatches(s, m)[[1]]
    if (length(toks) == 0) {
      # No percent at all. If a specific amount is present this is a real duty
      # we cannot express ad valorem — not an unknown.
      if (spec[i]) { ad[i] <- 0; status[i] <- 'specific_only' }
      next
    }
    whole <- toks[!grepl('on\\s*$', toks)]
    if (length(whole) == 0) {
      status[i] <- 'apportioned'   # e.g. "$1.50 each + 45% on the case"
      next
    }
    vals <- vapply(whole, function(t) num(sub('\\s*%.*$', '', t)), numeric(1))
    vals <- vals[!is.na(vals)]
    if (length(vals) == 0) next
    # Whole-article percents are alternatives in this schedule, never additive.
    ad[i] <- max(vals) / 100
    status[i] <- if (spec[i]) 'compound' else 'ad_valorem'
  }

  tibble(ad_valorem = ad, has_specific = spec, is_capped = capped, status = status)
}

#' @rdname parse_duty_rate_string
#' @details Retained name from when this handled Column 2 only.
parse_column2_rate <- parse_duty_rate_string


#' Resolve the base duty tier — Column 2 replaces Column 1 for non-NTR origins
#'
#' HTSUS General Note 3(b): products of countries not entitled to normal trade
#' relations are dutiable at the Column 2 rate, which REPLACES Column 1-General
#' rather than adding to it. Current non-NTR origins are Cuba, North Korea,
#' Russia and Belarus (the latter two lost PNTR in April 2022).
#'
#' The gap this closes is large because Column 2 preserves 1930 Smoot-Hawley
#' levels: 2921.46.00 is Free on Column 1 and "15.4c/kg + 149.5%" on Column 2.
#'
#' Three outcomes, and the third matters as much as the first:
#'   replaced    Column 2 parsed — substitute it
#'   exposed     Column 2 applies and parsed only PARTIALLY (compound rates keep
#'               the ad valorem half and drop the specific half), so the result
#'               is still an understatement and is flagged rather than trusted
#'   unresolved  Column 2 applies but did not parse at all — Column 1 is knowably
#'               wrong here, so the row is flagged instead of silently passing
#'
#' Never returns a silently-wrong base: an origin that owes Column 2 either gets
#' it or is marked for review.
#'
#' @param base_rate Column 1-General ad valorem rate
#' @param rate_column2 Parsed Column 2 ad valorem rate (NA if unparseable)
#' @param rate_column2_raw Raw Column 2 text, used to detect partial parses
#' @param is_non_ntr TRUE for GN 3(b) non-NTR origins
#' @return list(base_rate, base_rate_source, calc_status, replaced, exposed)
resolve_base_rate_tier <- function(base_rate, rate_column2, rate_column2_raw,
                                   is_non_ntr) {
  is_non_ntr <- ifelse(is.na(is_non_ntr), FALSE, is_non_ntr)
  p <- parse_duty_rate_string(rate_column2_raw)

  # Prefer the freshly parsed value; fall back to any pre-parsed column so a
  # cached product table without raw text still resolves.
  adv <- ifelse(is.na(p$ad_valorem), rate_column2, p$ad_valorem)

  # Statuses that yield a usable article-level ad valorem rate.
  usable <- p$status %in% c('ad_valorem', 'compound', 'free', 'specific_only')
  applies <- is_non_ntr & usable & !is.na(adv)

  # Residual understatement even when applied: 'compound' drops a specific
  # component, 'specific_only' has no ad valorem equivalent at all.
  understated <- applies & p$status %in% c('compound', 'specific_only')

  # Column 2 is owed but no article-level rate is derivable. Column 1 is
  # knowably wrong here, so the row is named rather than passed.
  blocked <- is_non_ntr & !applies

  list(
    base_rate = ifelse(applies, adv, base_rate),
    base_rate_source = ifelse(
      applies, paste0('column2:', p$status),
      ifelse(blocked, paste0('column2_blocked:', p$status), NA_character_)
    ),
    calc_status = ifelse(understated | blocked, 'needs_manual_review', NA_character_),
    column2_status = p$status,
    is_capped = p$is_capped,
    replaced = applies,
    exposed  = understated | blocked
  )
}


#' Report Section 201 headings dropped by the fail-closed country branch
#'
#' §201 safeguards (9903.40/41/45) are global measures, so a heading whose
#' country scope fails to parse is dropped by check_country_applies()'s
#' `unknown` branch and contributes nothing. That is a real under-application —
#' but it must NOT be "fixed" by promoting unknown scope to global.
#'
#' Measured on 2026_rev_9: of 20 §201 headings, seven consecutive ones
#' (9903.41.15 through .45) carry a rate of exactly 1.00. Seven identical 100%
#' rates in a row is a parse-artifact signature, not a safeguard schedule — the
#' plausible neighbours are 0.25 (tires), 0.40 (leather), 0.30 and 0.14.
#' Promoting `unknown` to global would apply 100% duty on those headings to
#' every country, which is a far larger error than the omission it replaces.
#'
#' So the drop stays, and this makes it visible and measurable instead. Rates at
#' or above 100% are flagged separately as suspected parse artifacts, because
#' they must be re-parsed before any of this can be applied.
#'
#' @param ch99_data Chapter 99 table for the revision
#' @param revision_id Revision label for the report
#' @return tibble of dropped headings (invisibly); writes a quality CSV
report_unresolved_s201 <- function(ch99_data, revision_id = NA_character_) {
  if (is.null(ch99_data) || nrow(ch99_data) == 0) return(invisible(NULL))
  if (!'ch99_code' %in% names(ch99_data)) return(invisible(NULL))

  s <- ch99_data[grepl('^9903\\.(40|41|45)', ch99_data$ch99_code), , drop = FALSE]
  if (nrow(s) == 0) return(invisible(NULL))

  ct   <- if ('country_type' %in% names(s)) s$country_type else rep(NA_character_, nrow(s))
  rate <- if ('rate' %in% names(s)) s$rate else rep(NA_real_, nrow(s))

  dropped <- tibble(
    revision = revision_id,
    ch99_code = s$ch99_code,
    rate = rate,
    country_type = ct,
    dropped = ct %in% 'unknown',
    suspected_parse_artifact = !is.na(rate) & rate >= 1.0
  )

  n_drop <- sum(dropped$dropped, na.rm = TRUE)
  n_art  <- sum(dropped$dropped & dropped$suspected_parse_artifact, na.rm = TRUE)
  if (n_drop > 0) {
    message('  §201: ', n_drop, ' of ', nrow(dropped),
            ' safeguard heading(s) dropped — country scope did not parse ',
            '(fail-closed; duty NOT applied)')
    if (n_art > 0) {
      message('    of those, ', n_art, ' carry a rate >= 100% and are likely ',
              'MIS-PARSED — re-parse before applying, not promote to global')
    }
  }

  out_dir <- here('output', 'quality')
  dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
  f <- file.path(out_dir, 'unresolved_s201.csv')
  readr::write_csv(dropped, f,
                   append = file.exists(f) && !is.na(revision_id))
  invisible(dropped)
}


#' Map a §232 heading program to its per-action rate column
#'
#' EO 14289 sec. 2 enumerates its scope exhaustively, and only Proclamation
#' 10908 — passenger vehicles and light trucks, and their parts — is the "auto"
#' action in sec. 2(a). Medium/heavy-duty vehicles, buses, wood and
#' semiconductors are SEPARATE §232 actions that the order never names, so they
#' are cumulative and must not inherit auto's exclusion power. Copper is
#' likewise outside the order.
S232_HEADING_PROGRAM_ACTION <- c(
  autos_passenger    = 'rate_232_auto',
  autos_light_trucks = 'rate_232_auto',
  auto_parts         = 'rate_232_auto',
  copper             = 'rate_232_copper',
  softwood           = 'rate_232_other',
  wood_furniture     = 'rate_232_other',
  kitchen_cabinets   = 'rate_232_other',
  mhd_vehicles       = 'rate_232_other',
  mhd_parts          = 'rate_232_other',
  buses              = 'rate_232_other',
  semiconductors     = 'rate_232_other',
  polysilicon        = 'rate_232_other',
  refined_copper     = 'rate_232_other',
  anthracite_coal    = 'rate_232_other'
)


#' Resolve each §232 heading-program to the Chapter 99 heading that carries it
#'
#' FORWARD attribution. The program that supplied a row's rate is known at the
#' moment the rate is applied; this turns that program into the legal heading and
#' checks the declaration against the schedule actually published in the
#' revision. Nothing here consults the computed rate to pick a heading — that
#' backward inference is what stamped auto PARTS rows with 9903.94.01, the
#' vehicles heading, because both carry 25%.
#'
#' The declaration is config, so it can go stale. Three things are therefore
#' verified per revision and reported rather than assumed:
#'   exists       the heading appears in this revision's parsed Chapter 99 data
#'   rate_agrees  its published rate equals the program's configured rate
#'   declared     the program names a heading at all
#' A program whose heading is absent (revisions predating the action) resolves to
#' NA with a reason, never to a guess.
#'
#' @param s232_headings `section_232_headings` config block
#' @param ch99_data Parsed Chapter 99 table for the revision (ch99_code, rate)
#' @param params Policy params, for EU27_CODES when a country key is 'eu'
#' @return tibble(program, country, ch99_code, config_rate, published_rate,
#'   status) — country is NA for the program default
resolve_s232_program_headings <- function(s232_headings, ch99_data,
                                          params = NULL, effective_date = NULL) {
  empty <- tibble(program = character(0), country = character(0),
                  ch99_code = character(0), config_rate = numeric(0),
                  published_rate = numeric(0), status = character(0))
  if (is.null(s232_headings) || length(s232_headings) == 0) return(empty)

  pub <- if (!is.null(ch99_data) && nrow(ch99_data) > 0 &&
             all(c('ch99_code', 'rate') %in% names(ch99_data))) {
    ch99_data %>% filter(!is.na(ch99_code)) %>%
      group_by(ch99_code) %>%
      summarise(published_rate = suppressWarnings(max(rate, na.rm = TRUE)),
                .groups = 'drop') %>%
      mutate(published_rate = if_else(is.finite(published_rate),
                                      published_rate, NA_real_))
  } else {
    tibble(ch99_code = character(0), published_rate = numeric(0))
  }

  eu <- params$EU27_CODES %||% character(0)

  rows <- map_dfr(names(s232_headings), function(nm) {
    cfg <- s232_headings[[nm]]
    rate <- suppressWarnings(as.numeric(cfg$default_rate %||% NA_real_))
    base <- tibble(program = nm, country = NA_character_,
                   ch99_code = cfg$ch99_code %||% NA_character_,
                   config_rate = rate)
    # A proclaimed step takes effect before the schedule prints it: from
    # 2027-01-01 the wood headings owe 30% / 50% while Revision 24 still reads
    # 25%. Either published figure identifies the heading.
    if (!is.null(effective_date) && !is.null(cfg$rate_steps)) {
      step <- s232_heading_rate_on(cfg, effective_date)
      printed <- pub$published_rate[match(base$ch99_code, pub$ch99_code)]
      if (isTRUE(abs(printed - step) <= 1e-9)) base$config_rate <- step
    }
    byc <- cfg$ch99_code_by_country
    if (!is.null(byc) && length(byc) > 0) {
      base <- bind_rows(base, map_dfr(names(byc), function(k) {
        # 'eu' is the same bloc mnemonic the rest of this config uses; expand it
        # so a per-country heading covers every member state.
        ks <- if (identical(k, 'eu')) eu else k
        if (length(ks) == 0) return(tibble())
        # config_rate is deliberately NA for a country-specific heading. The
        # program's default_rate is the GENERAL rate; a country heading exists
        # precisely because that country owes a different one (UK autos 7.5%,
        # Japan wood 15%). Comparing the two would report every country deal as
        # a mismatch. Existence is checked here; whether the heading's published
        # rate matches the rate actually charged is a ROW-level invariant, which
        # is the sharper test anyway.
        tibble(program = nm, country = as.character(ks),
               ch99_code = as.character(byc[[k]]), config_rate = NA_real_)
      }))
    }
    base
  })

  rows %>%
    left_join(pub, by = 'ch99_code') %>%
    mutate(status = case_when(
      is.na(ch99_code)        ~ 'undeclared',
      !ch99_code %in% pub$ch99_code ~ 'absent_in_revision',
      is.na(published_rate)   ~ 'published_rate_absent',
      # Country-specific declarations carry no comparable config rate (see
      # above); existence is the whole check for them.
      !is.na(country)         ~ 'ok',
      is.na(config_rate)      ~ 'config_rate_absent',
      abs(published_rate - config_rate) > 1e-9 ~ 'rate_mismatch',
      TRUE                    ~ 'ok'
    ))
}


#' A §232 heading program's rate on a date
#'
#' `default_rate`, or the last of `rate_steps` in force: a proclamation can set a
#' later increase that the HTS does not print until it happens (Proclamation
#' 11000 raises upholstered furniture to 30% and kitchen cabinets to 50% on
#' 2027-01-01). Each step names its source.
s232_heading_rate_on <- function(cfg, effective_date) {
  rate <- cfg$default_rate
  for (step in cfg$rate_steps) {
    if (is.null(step$source)) stop('A Section 232 rate step needs its source')
    if (as.Date(step$effective_date) <= as.Date(effective_date)) rate <- step$rate
  }
  rate
}


#' Per-row §232 heading from the program that supplied the rate
#'
#' @param program Character vector of heading_program per row
#' @param country Character vector of census country codes per row
#' @param map Result of resolve_s232_program_headings()
#' @return Character vector of Chapter 99 headings, NA where unresolvable
s232_heading_for <- function(program, country, map) {
  out <- rep(NA_character_, length(program))
  if (is.null(map) || nrow(map) == 0) return(out)
  usable <- map %>% filter(status == 'ok')
  if (nrow(usable) == 0) return(out)

  # Country-specific declaration wins over the program default, matching the
  # schedule: UK auto parts are 9903.94.32 at 10%, not 9903.94.05 at 25%.
  spec <- usable %>% filter(!is.na(country))
  if (nrow(spec) > 0) {
    k <- match(paste(program, country), paste(spec$program, spec$country))
    out <- spec$ch99_code[k]
  }
  dflt <- usable %>% filter(is.na(country))
  if (nrow(dflt) > 0) {
    k <- match(program, dflt$program)
    out <- coalesce(out, dflt$ch99_code[k])
  }
  out
}


#' Resolve Section 232 metal-content contributions for derivative articles
#'
#' A derivative article outside the primary metal chapters is dutiable on its
#' METAL CONTENT, so the action rate is scaled by the content share. 100 HTS
#' prefixes appear on BOTH the steel and the aluminum derivative list — largely
#' the August 2025 expansion into goods in metal packaging — and those articles
#' owe duty on EACH content:
#'
#'   EO 14289 sec. 3(a)(iii): an article subject to the aluminum action "shall be
#'   subject to" the steel action, and vice versa.
#'
#' Modelling `deriv_type` as a single value and letting steel win it collected
#' the steel content only, understating those lines by the whole aluminum
#' component. This resolves the two contents independently and sums them.
#'
#' Splitting requires BOTH content shares. Where either is unknown the caller's
#' single-share path is used unchanged rather than guessing a share.
#'
#' @param rate_232 Current resolved §232 rate (may include non-derivative sources)
#' @param rate_232_steel,rate_232_aluminum UNSCALED per-action rates
#' @param steel_share,aluminum_share Per-metal content shares (NA treated as 0)
#' @param scale_share Single share used by the non-dual path
#' @param is_deriv_only TRUE for true derivatives eligible for metal scaling
#' @return list(rate_232, rate_232_steel, rate_232_aluminum, dual)
resolve_s232_metal_contributions <- function(rate_232, rate_232_steel, rate_232_aluminum,
                                             steel_share, aluminum_share,
                                             scale_share, is_deriv_only) {
  ss <- ifelse(is.na(steel_share), 0, steel_share)
  al <- ifelse(is.na(aluminum_share), 0, aluminum_share)
  is_deriv_only <- ifelse(is.na(is_deriv_only), FALSE, is_deriv_only)

  dual <- is_deriv_only &
    rate_232_steel > 0 & rate_232_aluminum > 0 & ss > 0 & al > 0

  scaled_single <- is_deriv_only & !dual &
    !is.na(scale_share) & scale_share < 1.0

  list(
    rate_232 = ifelse(
      dual,
      rate_232_steel * ss + rate_232_aluminum * al,
      ifelse(scaled_single, rate_232 * scale_share, rate_232)
    ),
    rate_232_steel    = ifelse(is_deriv_only, rate_232_steel * ss, rate_232_steel),
    rate_232_aluminum = ifelse(is_deriv_only, rate_232_aluminum * al, rate_232_aluminum),
    dual = dual
  )
}


#' Add any missing per-authority rate column as 0
#'
#' Use in place of hand-written `rate_x = 0, rate_y = 0, ...` initializers so a
#' new authority is picked up automatically.
#'
#' @param df Data frame
#' @param cols Columns to ensure (default: all authority rate columns)
#' @return df with every requested column present and NA-free
zero_fill_authority_rates <- function(df, cols = AUTHORITY_RATE_COLS) {
  for (col in cols) {
    if (!col %in% names(df)) {
      df[[col]] <- 0
    } else {
      df[[col]][is.na(df[[col]])] <- 0
    }
  }
  df
}


RATE_SCHEMA <- c(
  'hts10', 'country', 'base_rate', 'statutory_base_rate',
  'rate_232', 'rate_301', 'rate_ieepa_recip', 'rate_ieepa_fent',
  'rate_s122', 'rate_section_201', 'rate_s301fl', 'rate_s301br', 'rate_s301_maritime', 'rate_s338', 'rate_other',
  'rate_adcvd', 'adcvd_candidates_json',
  S232_ACTION_RATE_COLS,
  STATUTORY_S232_ACTION_RATE_COLS,
  'statutory_rate_s301fl', 'statutory_rate_s301br', 'statutory_rate_s301_maritime', 'statutory_rate_s338',
  'statutory_total_additional', 'statutory_total_rate',
  'statutory_alternatives_json',
  'ch99_code_232', 'ch99_code_301', 'ch99_code_ieepa_recip',
  'ch99_code_ieepa_fent', 'ch99_code_s122', 'ch99_code_s201',
  'ch99_code_s301fl', 'ch99_code_s301br', 'ch99_code_s301_maritime', 'ch99_code_s338',
  'metal_share', 's232_annex', 's232_metal', 'duty_basis_232',
  'total_additional', 'total_rate',
  'usmca_eligible',
  'rate_special', 'rate_special_raw', 'special_programs_json',
  'rate_column2', 'rate_column2_raw', 'column2_status', 's232_suppressed_json',
  'pending_activation_json',
  's301_scope_requires_inputs', 'modeled_s301_scope_share', 'modeled_s301_maritime_scope_share',
  # General (Column 1) rate text in effect for the line, own or inherited from
  # the nearest ancestor that states a rate. A per-unit or conditional base has
  # no ad valorem form, so this text is the only place it survives to a reader.
  'duty_expression_raw',
  'rate_basis', 'specific_amount', 'specific_rate_unit',
  'reported_unit_1', 'reported_unit_2',
  'duty_basis_unit', 'is_qty_duty_relevant', 'quantity_source',
  'rounding_rule', 'calc_status', 'base_rate_source',
  'duty_provenance_json', 'ch99_rules_json',
  'revision', 'effective_date',
  'valid_from', 'valid_until'
)

#' total_rate is the PERCENTAGE total (decided by WJR, 2026-11-13)
#'
#' A per-unit part of the base never enters total_rate. It is carried in
#' specific_amount / specific_rate_unit / duty_basis_unit and
#' duty_expression_raw, and calc_status says it is excluded. So:
#'
#'   * a base whose percentage part is known counts it: a per-unit-only General
#'     rate ("1¢/kg") counts 0%, a compound one its percent, a Column 2 base the
#'     percent it was re-based to;
#'   * a base whose percentage part is NOT known leaves the total unknown (NA):
#'     a General rate that is apportioned, cross-referenced, conditional or
#'     unparsed (calc_status base_not_representable / needs_manual_review), or a
#'     Column 2 rate that is owed but not derivable (column2_blocked). A Column 2
#'     row that applied is never in this group: its needs_manual_review flags a
#'     per-unit half, and its percentage part is the re-based base_rate.
#'
#' Before this the outcome depended on which step made the row. The IEEPA
#' reciprocal seeding kept the parse's NA base, so 2025 to early-2026 revisions
#' carried ~650k NA totals per revision (2025_rev_17). Every other path
#' coalesced the base to 0 first, so from 2026_rev_10 on there were none, and
#' an unparsed base published as if its percentage were 0.
#'
#' Applied inside enforce_rate_schema(), which runs on every build and again on
#' every snapshot the Parquet combine writes, so it must stay idempotent.
#' statutory_total_rate follows the same rule where it is present.
#'
#' @return df with total_rate (and statutory_total_rate) set by the rule
# §232 scopes whose duty turns on a fact no row holds: a weight or wattage, or
# whether the article is what the heading names.
UNSETTLED_S232_SCOPES <- c('s232_polysilicon_scope', 's232_kitchen_cabinet_scope')

#' Rows owing, perhaps, a duty that neither the tariff number nor the origin
#' decides. The duty is stated as a rule that names the facts; it is in no rate
#' column that would add it to a total, and the row carries no total.
#'
#' Read from columns the snapshot keeps, because the Parquet combine applies the
#' total rule to saved rows again.
additional_duty_unsettled <- function(df) {
  out <- rep(FALSE, nrow(df))
  if ('s232_scope_citation' %in% names(df))
    out <- out | df$s232_scope_citation %in% UNSETTLED_S232_SCOPES
  # 0: the maritime heading reaches this number and none of it is assumed to
  # qualify. NA: the heading does not reach it.
  if ('modeled_s301_maritime_scope_share' %in% names(df))
    out <- out | df$modeled_s301_maritime_scope_share %in% 0
  out
}

apply_percentage_total_rule <- function(df) {
  if (!all(c('total_rate', 'total_additional', 'calc_status') %in% names(df)) || nrow(df) == 0) {
    return(df)
  }
  src <- if ('base_rate_source' %in% names(df)) df$base_rate_source else rep(NA_character_, nrow(df))
  src <- ifelse(is.na(src), '', src)
  unknown_pct <- (df$calc_status %in% c('base_not_representable', 'needs_manual_review') &
                    !startsWith(src, 'column2:')) |
                 startsWith(src, 'column2_blocked:')
  # Percentage part known to be the base (0 for a per-unit-only rate): a NA
  # total here only means the parse's NA base reached the sum. A NA
  # total_additional is an authority bug; leave it for the guard.
  known <- is.na(df$total_rate) & !unknown_pct & !is.na(df$total_additional) &
    df$calc_status %in% c('base_ad_valorem_only', 'missing_duty_basis_unit')
  if (any(known)) {
    base <- df$base_rate[known]
    df$total_rate[known] <- ifelse(is.na(base), 0, base) + df$total_additional[known]
  }
  # An added duty the row cannot settle leaves the total unknown whatever the
  # base, a Column 2 base included.
  unknown_pct <- unknown_pct | additional_duty_unsettled(df)
  df$total_rate[unknown_pct] <- NA_real_
  if ('statutory_total_rate' %in% names(df)) {
    df$statutory_total_rate[unknown_pct] <- NA_real_
  }
  df
}

#' Ensure a rates data frame conforms to the canonical schema
#'
#' Adds missing columns with sensible defaults, reorders to canonical order.
#' Extra columns are preserved at the end.
#'
#' @param df Data frame with rate data
#' @return Data frame with all RATE_SCHEMA columns present and ordered first
enforce_rate_schema <- function(df) {
  # Defaults by column
  defaults <- list(
    hts10 = NA_character_, country = NA_character_,
    base_rate = 0, statutory_base_rate = 0, rate_232 = 0, rate_301 = 0,
    rate_ieepa_recip = 0, rate_ieepa_fent = 0, rate_s122 = 0, rate_section_201 = 0,
    rate_s301fl = 0, rate_s301br = 0, rate_s301_maritime = 0, rate_s338 = 0, rate_other = 0,
    rate_adcvd = 0, adcvd_candidates_json = NA_character_,
    statutory_rate_s301fl = 0, statutory_rate_s301br = 0, statutory_rate_s301_maritime = 0, statutory_rate_s338 = 0,
    ch99_code_232 = NA_character_, ch99_code_301 = NA_character_,
    ch99_code_ieepa_recip = NA_character_, ch99_code_ieepa_fent = NA_character_,
    ch99_code_s122 = NA_character_, ch99_code_s201 = NA_character_,
    ch99_code_s301fl = NA_character_, ch99_code_s301br = NA_character_, ch99_code_s301_maritime = NA_character_,
    ch99_code_s338 = NA_character_,
    metal_share = 1.0, s232_annex = NA_character_, s232_metal = NA_character_,
    duty_basis_232 = NA_character_,
    total_additional = 0, total_rate = 0,
    usmca_eligible = FALSE,
    rate_special = NA_real_, rate_special_raw = NA_character_,
    special_programs_json = NA_character_,
    rate_column2 = NA_real_, rate_column2_raw = NA_character_,
    column2_status = NA_character_, s232_suppressed_json = NA_character_,
    pending_activation_json = NA_character_,
    s301_scope_requires_inputs = FALSE, modeled_s301_scope_share = NA_real_,
    modeled_s301_maritime_scope_share = NA_real_,
    duty_expression_raw = NA_character_,
    rate_basis = 'ad_valorem',
    specific_amount = NA_real_, specific_rate_unit = NA_character_,
    reported_unit_1 = NA_character_, reported_unit_2 = NA_character_,
    duty_basis_unit = NA_character_,
    is_qty_duty_relevant = FALSE, quantity_source = NA_character_,
    rounding_rule = '19cfr159.3_value', calc_status = 'ok', base_rate_source = NA_character_,
    duty_provenance_json = NA_character_,
    ch99_rules_json = NA_character_,
    revision = NA_character_,
    effective_date = as.Date(NA),
    valid_from = as.Date(NA), valid_until = as.Date(NA)
  )

  # Audit/model fields have stable types in every revision. Missing evidence
  # remains NA; an absent newer field never implies zero shipment liability.
  for(col in c('modeled_s232_unattributed_rate','modeled_s232_uk_metal_origin_qualification',
    'modeled_ieepa_reciprocal_parameter','modeled_ieepa_reciprocal_rate','modeled_ieepa_country_eo_rate',
    'published_rate_232','floor_rate_232','floor_rate_s301fl'))
    defaults[[col]] <- NA_real_
  for(col in c('s232_action_attribution_status','modeled_s232_residual_action','published_duty_basis_232','s232_scope_default','s232_scope_citation',
    's232_note16_status','s232_note16_lists_json','s232_note16_metals_json','s232_legacy_status',
    'ieepa_recip_ch99','ieepa_selected_actions_json','ch99_src_ieepa_country_eo','ch99_src_ieepa_fent')) defaults[[col]] <- NA_character_
  for(col in c('modeled_s232_note16_combined_metals','modeled_ieepa_reciprocal_exempt','modeled_ieepa_duty_free'))
    defaults[[col]] <- NA

  # Per-action §232 columns default to 0, sourced from the constant so this list
  # cannot drift from S232_ACTION_RATE_COLS.
  for (col in S232_ACTION_RATE_COLS) defaults[[col]] <- 0
  for (col in STATUTORY_S232_ACTION_RATE_COLS) defaults[[col]] <- 0
  # NA, not 0. These are only produced by compute_statutory_totals(), so a
  # snapshot predating it has not computed them — and 0 would read as "this
  # entry owes nothing", which is a claim rather than an absence. NA makes a
  # stale partition visibly stale instead of silently wrong.
  defaults[['statutory_total_additional']] <- NA_real_
  defaults[['statutory_total_rate']] <- NA_real_
  defaults[['statutory_alternatives_json']] <- NA_character_
  defaults[['statutory_suppressed_json']] <- NA_character_

  for(col in setdiff(names(defaults),RATE_SCHEMA)) if(!col %in% names(df)) df[[col]] <- rep(defaults[[col]],nrow(df))

  # A schema column with no default silently stays absent, because
  # `df[[col]] <- NULL` is a no-op rather than an assignment. That produced a
  # "column doesn't exist" error far downstream in the select() below, so catch
  # the drift here where it is diagnosable.
  missing_defaults <- setdiff(RATE_SCHEMA, names(defaults))
  if (length(missing_defaults) > 0) {
    stop('RATE_SCHEMA columns have no default in enforce_rate_schema(): ',
         paste(missing_defaults, collapse = ', '),
         '\n  Add them to `defaults` — otherwise they are silently dropped.',
         call. = FALSE)
  }

  for (col in RATE_SCHEMA) {
    if (!col %in% names(df)) {
      df[[col]] <- defaults[[col]]
    }
  }

  df <- apply_percentage_total_rule(df)

  # Fail loud on a NA effective total (port of upstream c0ff82a8).
  # total_additional/total_rate are computed by apply_stacking_rules() FROM the
  # (already-filled) per-authority rate columns, so a NA here means a rate column
  # was NA when it ENTERED stacking — and NA then poisons the arithmetic
  # (`NA > 0` is NA, `x * NA` is NA). Silently coalescing it to 0, as this
  # function did until this port, masks a real upstream bug: that is exactly how
  # a bare `s232_annex == '<annex>'` if_else condition wipes rate_232 (and with
  # it §122/base) for every non-annex product. Surface it here instead of hiding
  # it. Fix the source; never coalesce.
  #
  # One NA total is lawful rather than a bug: a base duty with no ad valorem
  # equivalent. Heading 0102.29.40 is 1¢/kg, so the parser leaves base_rate NA
  # by design, and an ad valorem total over it is unknown, not wrong. Deriving
  # one from the base filled below would publish 7.5% for a §301 row owing
  # 7.5% plus 1¢/kg — missing-to-zero in a new place. Such rows keep a NA
  # total and are counted. A NA total over a KNOWN base still means a rate
  # column entered stacking NA, which remains a bug and still stops the build.
  for (col in c('total_additional', 'total_rate')) {
    if (!col %in% names(df)) next
    na_idx <- which(is.na(df[[col]]))
    if (col == 'total_rate' && length(na_idx) > 0) {
      # `is.na(base_rate)` recognises that lawful case only on the FIRST pass.
      # The fill below sets base_rate to 0, so a SECOND enforce_rate_schema()
      # over the same frame -- which the Parquet combine performs on every
      # saved snapshot (00_build_timeseries.R) -- had lost the evidence and
      # stopped the build on the very rows the build had already cleared and
      # counted. 2025_rev_14 carried 765,896 of them: exactly the 382,948 per
      # legal state the build reported as it wrote the snapshot. This function
      # is applied twice to the same rows by design, so it must be idempotent.
      #
      # calc_status survives the round trip -- it is a parse-time provenance
      # column, in RATE_SCHEMA, defaulting to 'ok' -- and states the same
      # condition directly. These three statuses are exactly the ones where the
      # parser found no complete ad valorem base:
      #   base_ad_valorem_only    specific-only or compound general rate
      #   base_not_representable  apportioned / cross_reference /
      #                           ch98_conditional / alt_base_pct /
      #                           free_conditional
      #   needs_manual_review     the general rate did not classify at all
      # Together they cover every NA total in the rebuild (2025_rev_14:
      # 427,200 + 199,016 + 139,680 = 765,896). A base the parser could not
      # classify leaves the ad valorem total unknown for the same reason a
      # 1c/kg base does.
      #
      # This does NOT loosen the guard this was ported for. An authority rate
      # that entered stacking NA poisons total_additional as well, and that is
      # caught on this loop's PREVIOUS iteration and never reaches here. A NA
      # total over a base the parser did resolve still stops the build, because
      # such a row keeps calc_status 'ok' -- which is also why a frame carrying
      # neither base_rate nor calc_status still fails loudly.
      #
      # Do not substitute rate_basis for calc_status: 'unknown' there spans both
      # needs_manual_review and base_not_representable, so it would exempt on a
      # weaker fact than the parser's own verdict.
      unpriced <- rep(FALSE, length(na_idx))
      if ('base_rate' %in% names(df))
        unpriced <- unpriced | is.na(df$base_rate[na_idx])
      if ('calc_status' %in% names(df))
        unpriced <- unpriced | df$calc_status[na_idx] %in%
          c('base_ad_valorem_only', 'base_not_representable',
            'needs_manual_review')
      if (any(unpriced)) {
        message('  Non-representable base duty: ', sum(unpriced),
                ' row(s) keep an unknown ad valorem total (the base has no ',
                'readable percentage part; see apply_percentage_total_rule)')
        na_idx <- na_idx[!unpriced]
      }
    }
    if (length(na_idx) > 0) {
      id_cols <- intersect(c('hts10', 'country'), names(df))
      sample_txt <- if (length(id_cols) > 0) {
        ex <- utils::head(df[na_idx, id_cols, drop = FALSE], 5)
        paste0(' Sample (', paste(id_cols, collapse = '/'), '): ',
               paste(do.call(paste, c(unname(as.list(ex)), sep = '/')),
                     collapse = ', '))
      } else ''
      stop('enforce_rate_schema: ', length(na_idx), ' row(s) have NA ', col,
           ' after stacking — an upstream rate column was NA entering ',
           'apply_stacking_rules() (NA poisons the total). Fix the source; do ',
           'NOT coalesce to 0.', sample_txt)
    }
  }

  # Fill NAs in the per-authority rate columns + base. bind_rows for MFN-only
  # grid pairs legitimately leaves an absent authority column NA — that IS a 0
  # rate in the aggregate model. Statutory missing values remain unknown.
  # NB: total_additional/total_rate are deliberately NOT in this list —
  # they are guarded above (a NA total is a bug, not a fill-to-0 case).
  rate_cols <- c('base_rate', AUTHORITY_RATE_COLS)
  for (col in rate_cols) {
    if (col %in% names(df)) {
      df[[col]][is.na(df[[col]])] <- 0
    }
  }

  # Reorder: schema columns first, then any extras
  extra_cols <- setdiff(names(df), RATE_SCHEMA)
  df <- df[, c(RATE_SCHEMA, extra_cols)]

  return(df)
}

#' ITA-enumerated semiconductor/electronics prefixes on IEEPA Annex II.
#'
#' A named subset of Annex II (U.S. Note 2(v)(iii)). Kept in sync with the
#' literal subheading enumeration in src/expand_ieepa_exempt.R Fix 3.
IEEPA_EXEMPT_ITA_PREFIXES <- c(
  '8471', '847330', '8486', '852351', '8524',
  '85411000', '85412100', '85412900', '85413000', '85414100',
  '85414910', '85414970', '85414980', '85414995', '85415100',
  '85415900', '85419000', '8542'
)

#' Classify the legal provenance of an IEEPA-reciprocal-exempt HTS10
#'
#' Maps an exempt product to the exemption LAYER that covers it, so the
#' frontend can cite the controlling legal authority rather than guess
#' "coverage gap". Mirrors the layering built by src/expand_ieepa_exempt.R:
#'   - 'ch98'     Chapter 98 statutory exemption (U.S. Note 2(v)(i))
#'   - 'berman'   Ch.49 printed matter / Ch.97 art (Berman Amendment, 19 USC 2505)
#'   - 'ita'      ITA-enumerated semiconductor/electronics subheadings (Annex II)
#'   - 'annex_ii' the base Annex II enumeration (U.S. Note 2(v)(iii)) — default
#'
#' These map 1:1 to reason_codes in config/duty_citations.yaml
#' (ieepa_exempt_ch98 / ieepa_exempt_berman / ieepa_exempt_ita / ieepa_exempt_annex_ii).
#'
#' @param hts10 Character vector of 10-digit HTS codes.
#' @return Character vector of sources (same length as input).
classify_exempt_source <- function(hts10) {
  vapply(hts10, function(h) {
    if (is.na(h)) return(NA_character_)
    ch2  <- substr(h, 1, 2)
    hts8 <- substr(h, 1, 8)
    # Chapter 98 statutory exemption — except the 9802 re-import provisions
    # that remain IEEPA-dutiable.
    if (ch2 == '98' && !(hts8 %in% c('98020040', '98020050', '98020060', '98020080'))) {
      return('ch98')
    }
    # Berman Amendment (19 U.S.C. 2505): informational materials.
    if (ch2 %in% c('97', '49')) return('berman')
    # ITA-enumerated semiconductor/electronics subheadings (subset of Annex II).
    for (p in IEEPA_EXEMPT_ITA_PREFIXES) {
      if (substr(h, 1, nchar(p)) == p) return('ita')
    }
    # Default: base Annex II enumeration (U.S. Note 2(v)(iii)).
    'annex_ii'
  }, character(1), USE.NAMES = FALSE)
}

#' Date-window the IEEPA exempt list for one revision
#'
#' The Annex II exempt list (resources/ieepa_exempt_products.csv) is
#' date-windowed: amendments added electronics (Apr 5 2025, retroactive per
#' the Apr 11 memo), EO 14346 metals/gold (Sept 8 2025) and the agricultural
#' expansion (Nov 13 2025); copper and wood were REMOVED when their Section
#' 232 programs began (Aug 1 / Oct 14 2025). effective_date_start/_end are
#' stamped by scripts/build_annex_ii_dates.R; blank = always active. An entry
#' exempts a revision only within [start, end] (end = last day exempt).
#'
#' @param exempt_tbl Tibble with hts10 and optional effective_date_start/_end
#'   character columns.
#' @param effective_date The revision's effective date (Date or string).
#' @return exempt_tbl filtered to entries active at effective_date.
filter_ieepa_exempt_window <- function(exempt_tbl, effective_date) {
  rd <- as.Date(effective_date)
  if ('effective_date_start' %in% names(exempt_tbl)) {
    exempt_tbl <- exempt_tbl %>%
      filter(is.na(effective_date_start) |
               as.Date(effective_date_start) <= rd)
  }
  if ('effective_date_end' %in% names(exempt_tbl)) {
    exempt_tbl <- exempt_tbl %>%
      filter(is.na(effective_date_end) |
               as.Date(effective_date_end) >= rd)
  }
  exempt_tbl
}

#' Attach per-authority duty provenance as a compact JSON column
#'
#' Stamps each row with `duty_provenance_json` — a structured explanation of
#' WHY each authority's rate is what it is, so the frontend can cite the legal
#' basis and tell an INTENTIONAL EXEMPTION apart from a COVERAGE GAP instead of
#' guessing from `rate == 0`.
#'
#' Per non-trivial authority slot the JSON carries:
#'   status   active | exempt | not_applicable
#'   reason   a code resolved against config/duty_citations.yaml (legal text)
#'   applied  the rate SAIL applied (omitted when 0)
#'   counterfactual  the rate a broker WOULD bill absent the exemption (exempt only)
#'   program_ch99    the would-apply Chapter 99 heading (e.g. 9903.02.20)
#' not_applicable slots are omitted; parquet dictionary-compresses the repeated
#' base-only rows to near nothing.
#'
#' This is PURE post-processing of the final rate columns plus the IEEPA country
#' frame — it never changes a computed rate, so it cannot perturb the duty math.
#'
#' @param rates Final rates tibble (post enforce_rate_schema).
#' @param country_ieepa Per-census_code IEEPA frame (ieepa_country_rate, ieepa_type,
#'   ieepa_recip_ch99, is_universal_baseline_country), or NULL when no IEEPA.
#' @param ieepa_exempt_source_map Named vector hts10 -> source (annex_ii/ita/ch98/berman).
#' @param ieepa_exempt_scope 'all' | 'baseline_only'.
#' @param duty_free_treatment 'all_products' | 'nonzero_base_only'.
#' @param cc Country-code list (CTY_CHINA / CTY_CANADA / CTY_MEXICO).
#' @param ch99_other 9902 MTB / 9904 ag-safeguard candidates from
#'   parse_chapter99_other() (trigger-matched requires-more-facts rules).
#' @param s301_exclusions Tibble (hts10, ch99_code) of in-window §301
#'   exclusion-heading candidates from build_s301_exclusion_candidates().
#'   Exclusions are description-scoped slices of a line, so they emit as
#'   'potentially_applicable_requires_more_facts' rules on rows where §301
#'   is applied — never as rate changes.
#' @return rates with `duty_provenance_json` populated.
attach_duty_provenance <- function(rates, country_ieepa = NULL,
                                   ieepa_exempt_source_map = NULL,
                                   ieepa_exempt_scope = 'all',
                                   duty_free_treatment = 'all_products',
                                   cc = NULL,
                                   ch99_other = NULL,
                                   s301_exclusions = NULL,
                                   s201_quartz = NULL,
                                   unsettled_duties = NULL) {
  n <- nrow(rates)
  if (n == 0) {
    rates$duty_provenance_json <- character(0)
    rates$ch99_rules_json <- character(0)
    return(rates)
  }
  EPS <- 1e-9

  gv  <- function(nm, default = NA) if (nm %in% names(rates)) rates[[nm]] else rep(default, n)
  num <- function(nm) { v <- as.numeric(gv(nm, 0)); v[is.na(v)] <- 0; v }
  chr <- function(nm) as.character(gv(nm, NA_character_))

  hts10 <- chr('hts10'); country <- chr('country'); base_rate <- num('base_rate')
  statutory_base <- num('statutory_base_rate')
  r232 <- num('rate_232'); r301 <- num('rate_301'); rrec <- num('rate_ieepa_recip')
  rfent <- num('rate_ieepa_fent'); rs122 <- num('rate_s122'); r201 <- num('rate_section_201')
  c232 <- chr('ch99_code_232'); c301 <- chr('ch99_code_301'); crec <- chr('ch99_code_ieepa_recip')
  cfent <- chr('ch99_code_ieepa_fent'); cs122 <- chr('ch99_code_s122'); cs201 <- chr('ch99_code_s201')
  deriv <- chr('deriv_type'); usmca <- as.logical(gv('usmca_eligible', FALSE)); usmca[is.na(usmca)] <- FALSE
  # §232 coverage source: the annex tier (bucket) + the covered metal, both set
  # in 06 from the annex product list (NOT the 9903.82 reporting code, which is
  # ambiguous in the annex era). NA for pre-annex rows → ch99-code fallback below.
  s232_annex <- chr('s232_annex'); s232_metal <- chr('s232_metal')

  CTY_CHINA  <- if (!is.null(cc) && !is.null(cc$CTY_CHINA))  cc$CTY_CHINA  else '5700'
  CTY_CANADA <- if (!is.null(cc) && !is.null(cc$CTY_CANADA)) cc$CTY_CANADA else '1220'
  CTY_MEXICO <- if (!is.null(cc) && !is.null(cc$CTY_MEXICO)) cc$CTY_MEXICO else '2010'

  # ---- IEEPA reciprocal: re-join the per-country would-apply rate/type/code ----
  ci_rate <- rep(NA_real_, n); ci_type <- rep(NA_character_, n)
  ci_ch99 <- rep(NA_character_, n); ci_base <- rep(FALSE, n)
  if (!is.null(country_ieepa) && nrow(country_ieepa) > 0) {
    idx <- match(country, country_ieepa$census_code)
    ci_rate <- country_ieepa$ieepa_country_rate[idx]
    ci_type <- country_ieepa$ieepa_type[idx]
    if ('ieepa_recip_ch99' %in% names(country_ieepa)) ci_ch99 <- country_ieepa$ieepa_recip_ch99[idx]
    if ('is_universal_baseline_country' %in% names(country_ieepa)) {
      ci_base <- dplyr::coalesce(country_ieepa$is_universal_baseline_country[idx], FALSE)
    }
  }
  ie_src <- if (!is.null(ieepa_exempt_source_map)) unname(ieepa_exempt_source_map[hts10]) else rep(NA_character_, n)
  is_exempt <- !is.na(ie_src)
  exempt_active <- is_exempt & (ieepa_exempt_scope == 'all' |
                                  (ieepa_exempt_scope == 'baseline_only' & ci_base))
  # Counterfactual = reciprocal that WOULD apply absent the exemption (pre-stacking).
  ie_cf <- dplyr::case_when(
    is.na(ci_rate) ~ 0,
    ci_type == 'surcharge' ~ ci_rate,
    ci_type == 'floor' ~ pmax(0, ci_rate - base_rate),
    TRUE ~ 0
  )
  ie_status <- dplyr::case_when(
    rrec > EPS ~ 'active',
    exempt_active ~ 'exempt',
    !is.na(ci_rate) & ie_cf > EPS ~ 'exempt',   # program would bill but SAIL zeroed it
    TRUE ~ 'not_applicable'
  )
  ie_reason <- dplyr::case_when(
    rrec > EPS & ci_type == 'floor' ~ 'ieepa_recip_floor',
    rrec > EPS ~ 'ieepa_recip_active',
    exempt_active & ie_src == 'ita' ~ 'ieepa_exempt_ita',
    exempt_active & ie_src == 'ch98' ~ 'ieepa_exempt_ch98',
    exempt_active & ie_src == 'berman' ~ 'ieepa_exempt_berman',
    exempt_active ~ 'ieepa_exempt_annex_ii',
    duty_free_treatment == 'nonzero_base_only' & base_rate < 0.001 ~ 'ieepa_duty_free_exempt',
    !is.na(ci_rate) & ie_cf > EPS ~ 'ieepa_floor_exempt',
    TRUE ~ NA_character_
  )
  ie_prog <- dplyr::coalesce(crec, ci_ch99)

  # ---- Section 232 ----
  # COVERAGE SOURCE = the annex tier (s232_annex: 1a primary metal, 1b/3
  # downstream derivative) + the covered metal (s232_metal), both derived in 06
  # from the annex product list. This is authoritative in the annex era, where
  # the 9903.82.xx reporting code does NOT distinguish metal or primary-vs-
  # derivative. Pre-annex rows have NA annex/metal and fall through to the
  # metal-specific ch99 headings (9903.80/81 steel, .85 aluminum, .78 copper).
  # Country overrides (Russia 200%, Turkey surtax) are checked first.
  s232_is_annex <- !is.na(s232_annex) & s232_annex %in% c('annex_1a', 'annex_1b', 'annex_3')
  s232_is_deriv <- !is.na(s232_annex) & s232_annex %in% c('annex_1b', 'annex_3')
  s232_status <- ifelse(r232 > EPS, 'active', 'not_applicable')
  s232_reason <- dplyr::case_when(
    r232 <= EPS ~ NA_character_,
    r232 >= 1.99 ~ 's232_russia_proc10522',
    !is.na(c232) & startsWith(c232, '9903.80.02') ~ 's232_turkey_surtax',
    # --- Annex era: (tier + metal) is the coverage source ---
    s232_is_annex & s232_metal == 'copper'   &  s232_is_deriv ~ 's232_copper_derivative',
    s232_is_annex & s232_metal == 'copper'   & !s232_is_deriv ~ 's232_copper',
    s232_is_annex & s232_metal == 'steel'    &  s232_is_deriv ~ 's232_steel_derivative',
    s232_is_annex & s232_metal == 'steel'    & !s232_is_deriv ~ 's232_steel',
    s232_is_annex & s232_metal == 'aluminum' &  s232_is_deriv ~ 's232_aluminum_derivative',
    s232_is_annex & s232_metal == 'aluminum' & !s232_is_deriv ~ 's232_aluminum',
    # annex-classified but metal not named (downstream derivative absent from the
    # CSV metal_type): still a derivative — keep the generic derivative reason.
    s232_is_annex & s232_is_deriv ~ 's232_steel_derivative',
    # --- Pre-annex / non-metal sectors: the ch99 heading is the coverage source ---
    !is.na(c232) & grepl('^9903\\.8[01]', c232) & deriv == 'steel' ~ 's232_steel_derivative',
    !is.na(c232) & grepl('^9903\\.8[01]', c232) ~ 's232_steel',
    !is.na(c232) & grepl('^9903\\.85', c232) & deriv == 'aluminum' ~ 's232_aluminum_derivative',
    !is.na(c232) & grepl('^9903\\.85', c232) ~ 's232_aluminum',
    !is.na(c232) & grepl('^9903\\.78', c232) ~ 's232_copper',
    !is.na(c232) & grepl('^9903\\.94', c232) ~ 's232_auto',
    !is.na(c232) & grepl('^9903\\.79', c232) ~ 's232_semiconductor',
    !is.na(c232) & grepl('^9903\\.74', c232) ~ 's232_mhd',
    !is.na(c232) & grepl('^9903\\.76', c232) ~ 's232_wood',
    !is.na(c232) & grepl('^9903\\.45', c232) ~ 's232_polysilicon',
    c232 %in% '9903.82.27' ~ 's232_refined_copper',
    !is.na(c232) & grepl('^9903\\.82\\.6[5-7]$', c232) ~ 's232_anthracite_coal',
    deriv == 'steel' ~ 's232_steel_derivative',
    deriv == 'aluminum' ~ 's232_aluminum_derivative',
    TRUE ~ 'other_ch99'
  )

  origin301 <- c301 %in% names(S301_ORIGIN_ACTION_COUNTRIES)
  s301_status <- ifelse(r301 > EPS | origin301, 'active', 'not_applicable')
  s301_reason <- dplyr::case_when(
    c301 %in% '9903.89.01' ~ 's301_nicaragua',
    r301 <= EPS ~ NA_character_,
    TRUE ~ 's301_active')

  fent_status <- ifelse(rfent > EPS, 'active', 'not_applicable')
  fent_reason <- dplyr::case_when(
    rfent <= EPS ~ NA_character_,
    country == CTY_CANADA ~ 'ieepa_fent_canada',
    country == CTY_MEXICO ~ 'ieepa_fent_mexico',
    TRUE ~ 'ieepa_fent_china'
  )

  s122_status <- ifelse(rs122 > EPS, 'active', 'not_applicable')
  s122_reason <- ifelse(rs122 > EPS, 's122_active', NA_character_)

  s201_status <- ifelse(r201 > EPS, 'active', 'not_applicable')
  s201_reason <- dplyr::case_when(
    r201 <= EPS ~ NA_character_,
    !is.na(cs201) & grepl('^9903\\.45', cs201) ~ 's201_solar',
    TRUE ~ 's201_active'
  )

  # ---- Base / MFN tier reasoning ----
  # statutory_base_rate = Column 1 General (MFN). base_rate = the EFFECTIVE base
  # after the FTA/GSP preference-utilization blend (06 step 6c) or the USMCA
  # HTS10 shares (step 7). base_pref_share = how far the effective rate sits
  # below statutory MFN — i.e. the share of this origin's trade entering under a
  # preference. This is why a specific country's effective base can be far below
  # the headline MFN rate.
  is_camx <- country %in% c(CTY_CANADA, CTY_MEXICO)
  base_pref_share <- ifelse(statutory_base > EPS,
                            pmax(0, pmin(1, 1 - base_rate / statutory_base)), 0)
  base_reason <- dplyr::case_when(
    statutory_base < EPS ~ 'base_free',                       # Column 1 General is Free
    base_pref_share > 0.005 & is_camx ~ 'base_usmca_blended', # CA/MX, HTS10 USMCA shares
    base_pref_share > 0.005 ~ 'base_mfn_blended',             # FTA/GSP HS2 utilization blend
    TRUE ~ 'base_mfn_col1'                                    # full statutory MFN, no preference
  )
  base_source <- dplyr::case_when(
    base_reason == 'base_usmca_blended' ~ 'usmca_hts10',
    base_reason == 'base_mfn_blended' ~ 'census_mfn_hs2',
    TRUE ~ NA_character_
  )

  # ---- Vectorized JSON assembly (no per-row toJSON; parquet-friendly) ----
  fmt <- function(x) {
    s <- sprintf('%.5f', round(as.numeric(x), 5))
    s <- sub('0+$', '', s); sub('\\.$', '', s)
  }
  frag <- function(key, status, reason, applied = NULL, counterfactual = NULL,
                   prog = NULL, extra = NULL, first = FALSE) {
    keep <- !is.na(status) & status %in% c('active', 'exempt') & !is.na(reason)
    s <- paste0('"', key, '":{"status":"', status, '","reason":"', reason, '"')
    if (!is.null(applied)) s <- ifelse(applied > EPS, paste0(s, ',"applied":', fmt(applied)), s)
    if (!is.null(counterfactual)) {
      s <- ifelse(status == 'exempt' & !is.na(counterfactual) & counterfactual > EPS,
                  paste0(s, ',"counterfactual":', fmt(counterfactual)), s)
    }
    if (!is.null(prog)) s <- ifelse(!is.na(prog), paste0(s, ',"program_ch99":"', prog, '"'), s)
    if (!is.null(extra)) s <- paste0(s, extra)  # pre-rendered ',"k":v' fragments or ''
    s <- paste0(s, '}')
    out <- rep('', length(status))
    out[keep] <- paste0(if (first) '' else ',', s[keep])
    out
  }

  # base slot carries the full MFN-tier trace: the effective applied rate, the
  # statutory MFN (Column 1 General), the preference share bridging them, and the
  # data source — so the frontend can EXPLAIN why a country's base differs from
  # the headline MFN. Always present, first in the object (no leading comma).
  fb <- paste0(
    '"base":{"status":"active","reason":"', base_reason, '"',
    ifelse(base_rate > EPS, paste0(',"applied":', fmt(base_rate)), ''),
    ifelse(statutory_base > EPS & abs(statutory_base - base_rate) > EPS,
           paste0(',"statutory":', fmt(statutory_base)), ''),
    ifelse(base_pref_share > 0.005, paste0(',"preference_share":', fmt(base_pref_share)), ''),
    ifelse(!is.na(base_source), paste0(',"preference_source":"', base_source, '"'), ''),
    '}'
  )
  # 232 extras: legal duty basis (declared metal-content value vs full entered
  # value), the metal it attaches to, and the posted statutory rate when it
  # differs from the applied AVE. The frontend determination layer reads these
  # instead of inferring the basis from trigger heuristics.
  # Where §232 scope turns on a shipment fact (auto-parts use, note 16 or
  # legacy metal predicates, semiconductor eligibility) the scope markers blank
  # statutory_rate_232 and keep the posted heading rate in published_rate_232,
  # with the basis it is charged on in published_duty_basis_232 when
  # duty_basis_232 was blanked too. The determination states that published
  # rate. It never falls back to rate_232: that column carries modelled
  # adjustments (the 3.75% x 33% US-assembly credit, floors closed against the
  # trade-weighted base) that are not a rate any entry is charged.
  basis232 <- dplyr::coalesce(chr('duty_basis_232'), chr('published_duty_basis_232'))
  stat232  <- num('statutory_rate_232')
  pub232   <- num('published_rate_232')
  stat232  <- ifelse(stat232 > EPS, stat232, pub232)
  copper_heading <- as.logical(gv('is_copper_heading', FALSE)); copper_heading[is.na(copper_heading)] <- FALSE
  basis_metal_232 <- dplyr::coalesce(s232_metal, deriv, ifelse(copper_heading, 'copper', NA_character_))
  extra232 <- paste0(
    ifelse(!is.na(basis232), paste0(',"basis":"', basis232, '"'), ''),
    ifelse(!is.na(basis232) & basis232 == 'metal_content_value' & !is.na(basis_metal_232),
           paste0(',"basis_metal":"', basis_metal_232, '"'), ''),
    ifelse(stat232 > EPS & abs(stat232 - r232) > EPS,
           paste0(',"statutory":', fmt(stat232)), '')
  )
  f232  <- frag('232', s232_status, s232_reason, applied = r232, prog = c232,
                extra = extra232)
  f301  <- frag('301', s301_status, s301_reason, applied = r301, prog = c301)
  frec  <- frag('ieepa_recip', ie_status, ie_reason, applied = rrec,
                counterfactual = ie_cf, prog = ie_prog)
  ffent <- frag('ieepa_fent', fent_status, fent_reason, applied = rfent, prog = cfent)
  fs122 <- frag('s122', s122_status, s122_reason, applied = rs122, prog = cs122)
  f201  <- frag('section_201', s201_status, s201_reason, applied = r201, prog = cs201)

  rates$duty_provenance_json <- paste0('{', fb, f232, f301, frec, ffent, fs122, f201, '}')

  # ===========================================================================
  # ch99_rules_json — per-line Chapter 99 rule objects (additive column)
  # ===========================================================================
  # A JSON ARRAY of rule objects per line, the multi-code companion to the
  # one-code-per-authority scalar columns. Vocabulary aligns with the upstream
  # AuthoritySpec migration so the models stay convergeable:
  #   status:         applied | exempt_or_replaced | not_applicable |
  #                   potentially_applicable_requires_more_facts
  #   rate_type:      surcharge | floor_static | floor_post_mfn | passthrough
  #   stacking_class: primary_metal | primary_full | content_split | additive
  # Citations are reason codes resolved against config/duty_citations.yaml.
  # 9902/9904 candidates come from parse_chapter99_other() trigger matching.
  jesc <- function(x) gsub('"', '\\\\"', x)
  rule_frag <- function(code, authority, program, status, statutory = NULL,
                        rate_type = NULL, stacking_class = NULL, basis = NULL,
                        basis_metal = NULL, req_inputs = NULL,
                        stack_cite = NULL, basis_cite = NULL, scope_cite = NULL, floor = NULL, keep) {
    # Recycle every arg to length n: ifelse() with a length-1 condition would
    # otherwise collapse the fragment vector to one element.
    code <- rep_len(code, n); authority <- rep_len(authority, n)
    program <- rep_len(program, n); status <- rep_len(status, n)
    if (!is.null(statutory)) statutory <- rep_len(statutory, n)
    if (!is.null(rate_type)) rate_type <- rep_len(rate_type, n)
    if (!is.null(stacking_class)) stacking_class <- rep_len(stacking_class, n)
    if (!is.null(basis)) basis <- rep_len(basis, n)
    if (!is.null(basis_metal)) basis_metal <- rep_len(basis_metal, n)
    if (!is.null(req_inputs)) req_inputs <- rep_len(req_inputs, n)
    if (!is.null(stack_cite)) stack_cite <- rep_len(stack_cite, n)
    if (!is.null(basis_cite)) basis_cite <- rep_len(basis_cite, n)
    if (!is.null(scope_cite)) scope_cite <- rep_len(scope_cite, n)
    if (!is.null(floor)) floor <- rep_len(floor, n)
    s <- paste0(',{"ch99_code":',
                ifelse(is.na(code), 'null', paste0('"', code, '"')),
                ',"authority":"', authority, '"',
                ',"program":"', program, '"',
                ',"status":"', status, '"')
    if (!is.null(statutory)) {
      s <- ifelse(!is.na(statutory) & statutory > EPS,
                  paste0(s, ',"statutory_rate":', fmt(statutory)), s)
    }
    if (!is.null(rate_type)) {
      s <- ifelse(!is.na(rate_type), paste0(s, ',"rate_type":"', rate_type, '"'), s)
    }
    # A floor or cap's published rate: the total duty including the Column 1
    # rate. statutory_rate is what the program adds on top of that base.
    if (!is.null(floor)) {
      s <- ifelse(!is.na(floor) & floor > EPS, paste0(s, ',"floor_rate":', fmt(floor)), s)
    }
    if (!is.null(stacking_class)) {
      s <- ifelse(!is.na(stacking_class),
                  paste0(s, ',"stacking_class":"', stacking_class, '"'), s)
    }
    if (!is.null(basis)) {
      s <- ifelse(!is.na(basis), paste0(s, ',"duty_basis":"', basis, '"'), s)
    }
    if (!is.null(basis_metal)) {
      s <- ifelse(!is.na(basis_metal),
                  paste0(s, ',"basis_metal":"', basis_metal, '"'), s)
    }
    if (!is.null(req_inputs)) {
      s <- ifelse(!is.na(req_inputs) & nzchar(req_inputs),
                  paste0(s, ',"required_user_inputs":[', req_inputs, ']'), s)
    }
    if (!is.null(stack_cite)) {
      s <- ifelse(!is.na(stack_cite),
                  paste0(s, ',"stacking_citation":"', stack_cite, '"'), s)
    }
    if (!is.null(basis_cite)) {
      s <- ifelse(!is.na(basis_cite),
                  paste0(s, ',"basis_citation":"', basis_cite, '"'), s)
    }
    # The condition the rule's applicability turns on: what decides yes or
    # no, the evidence, and the outcome either way (config/duty_citations.yaml).
    if (!is.null(scope_cite)) {
      s <- ifelse(!is.na(scope_cite),
                  paste0(s, ',"scope_citation":"', scope_cite, '"'), s)
    }
    s <- paste0(s, '}')
    keep[is.na(keep)] <- FALSE
    out <- rep('', n)
    out[keep] <- s[keep]
    out
  }

  stat301  <- num('statutory_rate_301')
  statrec  <- num('statutory_rate_ieepa_recip')
  statfent <- num('statutory_rate_ieepa_fent')
  stats122 <- num('statutory_rate_s122')
  stat201  <- num('statutory_rate_section_201')

  # Section 232: basis-aware. Metal-content-value rows carry the required
  # entry facts (CBP two-line reporting needs declared content value + kg;
  # aluminum also smelt/cast countries).
  is_metal_basis <- !is.na(basis232) & basis232 == 'metal_content_value'
  req232 <- ifelse(
    is_metal_basis,
    paste0('"metal_content_value","metal_content_kg"',
           ifelse(!is.na(basis_metal_232) & basis_metal_232 == 'aluminum',
                  ',"primary_smelt_country","secondary_smelt_country","cast_country"', '')),
    ''
  )
  # Scope facts the published rate is conditional on (e.g. note 33(g)/(h)(ii)
  # passenger-vehicle/light-truck parts use). The rule stays 'applied' at the
  # published rate; the facts tell the reader what to confirm for the entry.
  scope_status_232 <- chr('shipment_232_scope_status')
  scope_facts_232 <- gsub('^\\[|\\]$', '', dplyr::coalesce(chr('shipment_232_required_facts_json'), ''))
  scope_facts_232[is.na(scope_status_232) | scope_status_232 != 'needs_inputs'] <- ''
  req232 <- ifelse(nzchar(req232) & nzchar(scope_facts_232), paste0(req232, ',', scope_facts_232),
                   paste0(req232, scope_facts_232))

  # Actions the non-stacking order removes from an unclaimed entry
  # (compute_statutory_totals' trace). The rule says replaced and cites the
  # clause; the effective column may still carry a weighted remainder.
  sup_trace <- chr('statutory_suppressed_json')
  sup_fent_rule <- rep(NA_character_, n); sup_232_rule <- rep(NA_character_, n)
  sup_u <- unique(sup_trace[!is.na(sup_trace)])
  if (length(sup_u)) {
    sup_rules <- lapply(sup_u, function(s)
      tryCatch(jsonlite::fromJSON(s, simplifyVector = FALSE)$rules, error = function(e) list()))
    first_rule <- function(rules, test) {
      hit <- Filter(function(x) isTRUE(test(x$action)), rules)
      if (length(hit)) as.character(hit[[1]]$rule) else NA_character_
    }
    at <- match(sup_trace, sup_u)
    sup_fent_rule <- vapply(sup_rules, first_rule, character(1),
                            test = function(a) a %in% c('ieepa_canada', 'ieepa_mexico'))[at]
    sup_232_rule <- vapply(sup_rules, first_rule, character(1),
                           test = function(a) startsWith(a, 's232_'))[at]
  }
  # §232 is replaced only where the order left none of it (stat232 is post-order).
  sup_232_all <- !is.na(sup_232_rule) & stat232 <= EPS

  # Scope shown as potentially applicable: the posted rate if the condition
  # holds, outside the total until it is established.
  potential232 <- dplyr::coalesce(chr('s232_scope_default') == 'potential', FALSE)
  floor232 <- suppressWarnings(as.numeric(gv('floor_rate_232', NA_real_)))
  r232_rule <- rule_frag(
    c232, 'section_232', s232_reason,
    ifelse(sup_232_all, 'exempt_or_replaced',
           ifelse(potential232, 'potentially_applicable_requires_more_facts', 'applied')),
    stack_cite = ifelse(sup_232_all, sup_232_rule, NA_character_),
    scope_cite = ifelse(nzchar(scope_facts_232), chr('s232_scope_citation'), NA_character_),
    statutory = ifelse(stat232 > EPS, stat232, NA_real_),
    rate_type = ifelse((!is.na(s232_annex) & s232_annex == 'annex_3') | !is.na(floor232),
                       'floor_static', 'surcharge'),
    floor = floor232,
    stacking_class = ifelse(is_metal_basis, 'primary_metal', 'primary_full'),
    basis = basis232,
    basis_metal = ifelse(is_metal_basis, basis_metal_232, NA_character_),
    req_inputs = req232,
    basis_cite = ifelse(is_metal_basis, 's232_basis_metal_content',
                        ifelse(!is.na(s232_annex), 's232_full_value_proc11021',
                               NA_character_)),
    keep = r232 > EPS & !is.na(s232_reason)
  )

  conditional301 <- if ('s301_scope_requires_inputs' %in% names(rates))
    dplyr::coalesce(rates$s301_scope_requires_inputs,FALSE) else rep(FALSE,n)
  # A rate announced to increase without its amount states no statutory rate and
  # says why (note 31(f)(ii), 9903.91.05 from 2027-06-23).
  unstated301 <- !conditional301 & c301 %in% '9903.91.05' &
    is.na(suppressWarnings(as.numeric(gv('statutory_rate_301', NA_real_))))
  r301_rule <- rule_frag(
    c301, 'section_301', ifelse(conditional301,'s301_scope_pending',dplyr::coalesce(s301_reason, 's301_active')),
    ifelse(conditional301,'potentially_applicable_requires_more_facts','applied'),
    statutory = ifelse(conditional301,NA_real_,stat301),
    req_inputs = ifelse(conditional301,'"section301_product_description_match"',''),
    scope_cite = ifelse(unstated301, 's301_9903_91_05_increase', NA_character_),
    rate_type = 'surcharge', stacking_class = 'additive',
    keep = r301 > EPS | origin301
  )
  # Section 301 note 52 (forced labor): the unclaimed entry's rate, with the
  # published cap where the tier is "net of MFN" (10% / 12.5% including the
  # Column 1 rate). USMCA, FTA and use claims reduce it; they are not applied.
  statfl <- suppressWarnings(as.numeric(gv('statutory_rate_s301fl', NA_real_)))
  floorfl <- suppressWarnings(as.numeric(gv('floor_rate_s301fl', NA_real_)))
  r301fl_rule <- rule_frag(
    chr('ch99_code_s301fl'), 's301_forced_labor', 's301fl_active', 'applied',
    statutory = statfl,
    rate_type = ifelse(!is.na(floorfl), 'floor_post_mfn', 'surcharge'),
    floor = floorfl, stacking_class = 'additive',
    keep = !is.na(statfl) & statfl > EPS
  )
  # Content-split programs apply only to the value §232 does not reach. Where
  # §232 reaches the full value (stacking nonmetal_share 0) nothing is left:
  # apply_stacking_rules() already leaves the reciprocal duty and §122, and
  # IEEPA fentanyl outside China, out of the total, so the rule must say
  # replaced rather than applied. A metal-content basis is left alone: the
  # remainder there depends on the declared content value.
  metal_share <- as.numeric(gv('metal_share', 1)); metal_share[is.na(metal_share)] <- 1
  # A §232 the non-stacking order removed covers nothing (before June 4, 2025
  # the IEEPA Canada/Mexico duty displaces §232 steel/aluminum, not the reverse).
  full232 <- r232 > EPS & !is_metal_basis & metal_share >= 1 - EPS & !sup_232_all & !potential232
  split_status <- ifelse(full232, 'exempt_or_replaced', 'applied')
  split_cite <- ifelse(full232, 's232_full_value_no_content_split', NA_character_)

  # A floor is closed against the base it is expressed on. statutory_rate_ieepa_recip
  # is closed against the statutory base; rate_ieepa_recip is re-closed against
  # the trade-weighted base (step 6d), so it overstates what an entry owes.
  is_floor_rec <- !is.na(ci_type) & ci_type == 'floor'
  # A country-specific IEEPA action (Brazil +40% 9903.01.77, India +25%
  # 9903.01.84) is owed with the reciprocal duty but under its own heading, so
  # the scalar ch99_code_ieepa_recip cannot carry both. The rules state each
  # component with its own code; the reciprocal rule keeps its own share.
  ceo_rate <- num('modeled_ieepa_country_eo_rate')
  ceo_code <- chr('ch99_src_ieepa_country_eo')
  has_ceo <- ceo_rate > EPS & !is.na(ceo_code) & rrec > EPS
  rec_stat <- ifelse(is_floor_rec, statrec, pmax(statrec, rrec))
  rec_stat <- ifelse(has_ceo, pmax(0, rec_stat - ceo_rate), rec_stat)
  rceo_rule <- rule_frag(
    ceo_code, 'ieepa_reciprocal', 'ieepa_country_eo_active', split_status,
    statutory = ceo_rate, rate_type = 'surcharge', stacking_class = 'content_split',
    stack_cite = split_cite,
    keep = has_ceo & ie_status == 'active'
  )
  # In-transit exceptions (config in_transit_provisions): goods loaded before
  # an action took effect and entered before a deadline owe less under an
  # in-transit heading. The on-board date is a shipment fact, so each is a
  # potentially applicable rule while its entry window is open; the unclaimed
  # rate stays in the total.
  intransit_frag <- rep('', n)
  it_cfg <- tryCatch(yaml::read_yaml(here::here('config', 'policy_params.yaml'))$in_transit_provisions,
                     error = function(e) NULL)
  entry_day <- suppressWarnings(as.Date(gv('effective_date', NA)))
  for (p in it_cfg %||% list()) {
    in_window <- !is.na(entry_day) & entry_day >= as.Date(p$entries_from) &
      entry_day < as.Date(p$entries_until)
    origin <- if (identical(p$countries, 'all')) rep(TRUE, n) else country %in% unlist(p$countries)
    origin <- origin & !country %in% unlist(p$excluded_countries %||% list())
    owed <- switch(p$relieves,
      ieepa_fentanyl = rfent > EPS,
      ieepa_reciprocal = rrec > EPS & !full232,
      ieepa_reciprocal_country_rate = rrec > EPS & !full232 & rec_stat > as.numeric(p$relieved_to) + EPS,
      ieepa_country_eo = has_ceo & !full232,
      section_122 = rs122 > EPS & !full232,
      stop('Unknown in-transit relief: ', p$relieves))
    hit <- in_window & origin & owed
    if (!any(hit)) next
    authority <- switch(p$relieves, ieepa_fentanyl = 'ieepa_fentanyl', section_122 = 'section_122', 'ieepa_reciprocal')
    # The provision id is the program (and its citation): two windows can
    # relieve the same duty on one row (China, April 2025).
    program <- p$id
    if (!startsWith(program, 'in_transit_')) stop('In-transit provision ids must start with in_transit_: ', program)
    intransit_frag[hit] <- paste0(intransit_frag[hit],
      ',{"ch99_code":"', p$heading, '","authority":"', authority, '","program":"', program,
      '","status":"potentially_applicable_requires_more_facts","rate_text":"', jesc(p$rate_text),
      '","required_user_inputs":["date_loaded_for_export"],"scope_citation":"', p$id, '"}')
  }

  # On a metal-content §232 article the reciprocal duty reaches only the
  # declared non-metal value (Proc. 10947 clause (6), from June 4, 2025; before
  # that the whole article was excluded and no reciprocal rate reaches here).
  content_cite <- ifelse(is_metal_basis & r232 > EPS, 'proc10947_6_non_metal_content', NA_character_)
  rrec_rule <- rule_frag(
    ie_prog, 'ieepa_reciprocal', ie_reason, split_status,
    statutory = rec_stat,
    rate_type = ifelse(is_floor_rec, 'floor_post_mfn', 'surcharge'),
    floor = ifelse(is_floor_rec, ci_rate, NA_real_),
    stacking_class = 'content_split',
    stack_cite = dplyr::coalesce(split_cite, content_cite),
    keep = rrec > EPS & ie_status == 'active' & !is.na(ie_reason)
  )

  # Exempt IEEPA lines: the exemption becomes a citable rule of its own.
  # Exemption heading codes are a curated map (pending-verification entries
  # omitted rather than guessed): Annex II / ITA electronics claims report
  # under 9903.01.32.
  EXEMPT_HEADING <- c(annex_ii = '9903.01.32', ita = '9903.01.32')
  ie_exempt_code <- unname(EXEMPT_HEADING[ie_src])
  rrec_exempt_rule <- rule_frag(
    ie_exempt_code, 'ieepa_reciprocal', ie_reason, 'exempt_or_replaced',
    statutory = ie_cf,
    keep = ie_status == 'exempt' & !is.na(ie_reason)
  )

  fent_split <- full232 & country != CTY_CHINA
  fent_replaced <- fent_split | !is.na(sup_fent_rule)
  rfent_rule <- rule_frag(
    cfent, 'ieepa_fentanyl', fent_reason, ifelse(fent_replaced, 'exempt_or_replaced', 'applied'),
    statutory = ifelse(fent_replaced, NA_real_, pmax(statfent, rfent)),
    rate_type = 'surcharge',
    stacking_class = ifelse(country == CTY_CHINA, 'additive', 'content_split'),
    stack_cite = dplyr::coalesce(sup_fent_rule,
                                 ifelse(fent_split, 's232_full_value_no_content_split', NA_character_)),
    keep = rfent > EPS & !is.na(fent_reason)
  )

  rs122_rule <- rule_frag(
    cs122, 'section_122', dplyr::coalesce(s122_reason, 's122_active'), split_status,
    statutory = pmax(stats122, rs122),
    rate_type = 'surcharge', stacking_class = 'content_split',
    stack_cite = dplyr::coalesce(split_cite, 's122_non232_portion_only'),
    keep = rs122 > EPS
  )

  r201_rule <- rule_frag(
    cs201, 'section_201', dplyr::coalesce(s201_reason, 's201_active'), 'applied',
    statutory = pmax(stat201, r201),
    rate_type = 'surcharge', stacking_class = 'additive',
    keep = r201 > EPS
  )

  # §301 USTR exclusion-heading candidates (e.g. 9903.88.69). The heading
  # carries no rate; whether a specific product falls inside the exclusion's
  # product description — and whether the importer can claim it — are fact
  # questions, so the rule is emitted as requires-more-facts on rows where
  # §301 is actually applied. rate_301 is never modified (determination-first
  # divergence from upstream d839e402's coverage-share zeroing).
  excl_frag <- rep('', n)
  if (!is.null(s301_exclusions) && nrow(s301_exclusions) > 0 &&
      all(c('hts10', 'ch99_code') %in% names(s301_exclusions))) {
    agg_excl <- s301_exclusions %>%
      dplyr::distinct(hts10, ch99_code) %>%
      dplyr::arrange(hts10, ch99_code) %>%
      dplyr::mutate(frag = paste0(
        ',{"ch99_code":"', ch99_code, '"',
        ',"authority":"section_301"',
        ',"program":"s301_exclusion"',
        ',"status":"potentially_applicable_requires_more_facts"',
        ',"missing_facts":["product_description_match",',
        '"exclusion_claim_eligibility"]}'
      )) %>%
      dplyr::group_by(hts10) %>%
      dplyr::summarise(frag = paste0(frag, collapse = ''), .groups = 'drop')
    idx_excl <- match(hts10, agg_excl$hts10)
    excl_frag <- ifelse(is.na(idx_excl) | r301 <= EPS,
                        '', agg_excl$frag[idx_excl])
    excl_frag[is.na(excl_frag)] <- ''
  }

  # §201 quartz TRQ determination (9903.45.30/.31, U.S. note 41). The actual
  # rate depends on quota standing, so BOTH tiers are emitted as
  # requires-more-facts rules on every covered, non-exempt row — never a rate.
  # Gate is product scope x country-not-exempt (NOT a rate column: by design
  # rate_section_201 stays 0 for quartz, so there is no rate anchor to gate on).
  quartz_frag <- rep('', n)
  if (!is.null(s201_quartz) && nrow(s201_quartz$candidates %||% tibble::tibble()) > 0) {
    qc <- s201_quartz$candidates %>%
      dplyr::arrange(hts10, ch99_code) %>%
      dplyr::mutate(frag = paste0(
        ',{"ch99_code":"', ch99_code, '"',
        ',"authority":"section_201"',
        ',"program":"s201_quartz_trq"',
        ',"status":"potentially_applicable_requires_more_facts"',
        ',"statutory_rate":', statutory_rate,
        ',"rate_type":"surcharge"',
        ',"stacking_class":"additive"',   # note 41(b): cumulative, in addition
        ',"tier":"', tier, '"',
        ',"operative_from":"', operative_from, '"',
        ',"operative_until":"', operative_until, '"',
        ',"source_url":"', source_url, '"',
        ',"source_sha256":"', source_sha256, '"',
        ',"scope_note":"U.S. note 41(a)"',
        ',"valuation_basis":"covered_quartz_customs_value"',
        ',"missing_facts":["quartz_product_scope","quota_period","quota_fill_status"]',
        ',"required_user_inputs":["entry_at","entered_quantity","covered_quartz_customs_value"]}'
      )) %>%
      dplyr::group_by(hts10) %>%
      dplyr::summarise(frag = paste0(frag, collapse = ''), .groups = 'drop')
    idx_q <- match(hts10, qc$hts10)
    quartz_frag <- ifelse(
      is.na(idx_q) | country %in% (s201_quartz$exempt_codes %||% character(0)),
      '', qc$frag[idx_q])
    quartz_frag[is.na(quartz_frag)] <- ''
  }

  # 9902 MTB / 9904 ag-safeguard candidates by inline-trigger prefix match.
  other_frag <- rep('', n)
  if (!is.null(ch99_other) && nrow(ch99_other) > 0 &&
      'trigger_hts' %in% names(ch99_other)) {
    cand <- ch99_other %>%
      dplyr::mutate(rate_text = dplyr::coalesce(rate_text, '')) %>%
      dplyr::select(ch99_code, subchapter, rate_text, trigger_hts) %>%
      tidyr::unnest(trigger_hts) %>%
      dplyr::filter(!is.na(trigger_hts), nchar(trigger_hts) >= 6) %>%
      dplyr::distinct()
    if (nrow(cand) > 0) {
      uh <- unique(hts10)
      hit_list <- vector('list', nrow(cand))
      for (k in seq_len(nrow(cand))) {
        m <- uh[startsWith(uh, cand$trigger_hts[k])]
        if (length(m) > 0) {
          hit_list[[k]] <- tibble(
            hts10 = m,
            ch99_code = cand$ch99_code[k],
            subchapter = cand$subchapter[k],
            rate_text = cand$rate_text[k]
          )
        }
      }
      hits <- dplyr::bind_rows(hit_list)
      if (nrow(hits) > 0) {
        hits <- hits %>%
          dplyr::distinct() %>%
          dplyr::mutate(frag = paste0(
            ',{"ch99_code":"', ch99_code, '"',
            ',"authority":"', subchapter, '"',
            ',"program":"', subchapter, '"',
            ',"status":"potentially_applicable_requires_more_facts"',
            ifelse(nzchar(rate_text),
                   paste0(',"rate_text":"', jesc(rate_text), '"'), ''),
            ',"missing_facts":[',
            ifelse(subchapter == 'mtb_9902',
                   '"product_description_match","validity_window"',
                   '"quota_category","quota_period","quota_fill_status"'),
            ']}'
          ))
        agg <- hits %>%
          dplyr::group_by(hts10) %>%
          dplyr::summarise(frag = paste0(frag, collapse = ''), .groups = 'drop')
        idx <- match(hts10, agg$hts10)
        other_frag <- ifelse(is.na(idx), '', agg$frag[idx])
      }
    }
  }

  # Duties the row cannot settle (additional_duty_unsettled()): each is stated in
  # its heading's own terms with the facts that decide it, outside every rate.
  unsettled_frag <- rep('', n)
  if (!is.null(unsettled_duties) && nrow(unsettled_duties) > 0) {
    u <- unsettled_duties %>%
      dplyr::group_by(hts10, country) %>%
      dplyr::summarise(frag = paste0(rule, collapse = ''), .groups = 'drop')
    at <- match(paste(hts10, country), paste(u$hts10, u$country))
    unsettled_frag <- ifelse(is.na(at), '', u$frag[at])
  }

  rules_all <- paste0(r232_rule, unsettled_frag, r301_rule, r301fl_rule, excl_frag, rrec_rule, rceo_rule,
                      rrec_exempt_rule, rfent_rule, rs122_rule, r201_rule,
                      quartz_frag, intransit_frag, other_frag)
  rules_all <- sub('^,', '', rules_all)
  rates$ch99_rules_json <- paste0('[', rules_all, ']')

  rates
}


# =============================================================================
# Stacking Rules
# =============================================================================

#' Section 301 actions on one origin that share the rate_301 column with China,
#' by Chapter 99 heading (census country codes).
S301_ORIGIN_ACTION_COUNTRIES <- list('9903.89.01' = '2190')   # Nicaragua, U.S. note 29

#' Apply tariff stacking rules (vectorized)
#'
#' Implements mutual-exclusion stacking (aligned with Tariff-ETRs):
#'
#'   China (232 > 0):  232 + recip*nonmetal + fentanyl + 301 + s122 + other
#'   China (no 232):   reciprocal + fentanyl + 301 + s122 + other
#'   Others (232 > 0): 232 + recip*nonmetal + fentanyl + s122 + other
#'   Others (no 232):  reciprocal + fentanyl + s122 + other
#'
#' Key rules:
#'   - 232 and IEEPA reciprocal are mutually exclusive (232 takes precedence)
#'   - Pre-annex: for derivative 232 products (metal_share < 1.0), IEEPA reciprocal
#'     applies to the non-metal portion of customs value
#'   - Post-annex (>= S232_ANNEXES$effective_date, 2026-04-06): the April 2026
#'     proclamation applies 232 to the full customs value. nonmetal_share is
#'     forced to 0 for annex-classified products (s232_annex != NA & rate_232 > 0),
#'     so reciprocal/S122 contribute zero on post-annex 232 products.
#'   - Fentanyl stacks on 232 for all countries (separate IEEPA authority)
#'   - Section 301 only applies to China
#'   - Section 122 is scaled by nonmetal_share on 232 products (same treatment as
#'     IEEPA reciprocal). Pre-annex: pure-metal products (metal_share = 1.0) have
#'     nonmetal_share = 0; derivatives apply s122 to the non-metal portion.
#'     Post-annex: nonmetal_share = 0 for all annex-classified 232 products.
#'     For non-232 products, s122 stacks at full value.
#'
#' @param df Data frame with rate_232, rate_301, rate_ieepa_recip,
#'   rate_ieepa_fent, rate_s122, rate_other, metal_share, country columns
#' @param cty_china Census code for China (default: '5700')
#' @param stacking_method 'mutual_exclusion' (default, 232/IEEPA mutual exclusion)
#'   or 'tpc_additive' (all authorities stack additively, matching TPC methodology)
#' @return df with total_additional and total_rate recomputed
has_informative_per_type_shares <- function(df) {
  required <- c('steel_share', 'aluminum_share', 'copper_share')
  if (!all(required %in% names(df))) {
    return(FALSE)
  }
  any(
    coalesce(df$steel_share, 0) > 0 |
      coalesce(df$aluminum_share, 0) > 0 |
      coalesce(df$copper_share, 0) > 0
  )
}

#' Load the stacking rules config
#'
#' Cached per session — the file is small but read on every revision.
.stacking_rules_cache <- new.env(parent = emptyenv())
load_stacking_rules <- function(path = NULL) {
  p <- path %||% here('config', 'stacking_rules.yaml')
  key <- normalizePath(p, mustWork = FALSE)
  if (!is.null(.stacking_rules_cache[[key]])) return(.stacking_rules_cache[[key]])
  if (!file.exists(p)) return(NULL)
  cfg <- yaml::read_yaml(p)
  .stacking_rules_cache[[key]] <- cfg
  cfg
}


#' Resolve which stacking era governs a revision
#'
#' Eras are keyed by revision effective date. `from` is inclusive and the era
#' runs until the next era's `from`, so the LAST era whose `from` is <= the
#' effective date wins.
#'
#' @param effective_date Revision effective date
#' @param cfg Parsed stacking_rules.yaml (loaded if NULL)
#' @return The resolved era; missing, cyclic or ambiguous source coverage errors
resolve_stacking_era <- function(effective_date, cfg = NULL) {
  cfg <- cfg %||% load_stacking_rules()
  if (is.null(cfg) || !length(cfg$eras)) stop('Missing stacking era source')
  ids <- vapply(cfg$eras, function(e) e$id, character(1))
  if (anyDuplicated(ids)) stop('Duplicate stacking era ID')
  # Date-only inputs select the daily revision model. Timestamp inputs select
  # the exact legal instant; do not truncate away a 00:01 Eastern boundary.
  instant <- function(x) {
    if (length(x) != 1L || is.na(x) ||
        !grepl('^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})$', x))
      stop('Stacking timestamp requires an explicit offset')
    day <- suppressWarnings(as.Date(substr(x, 1, 10), format = '%Y-%m-%d'))
    if (is.na(day) || format(day, '%Y-%m-%d') != substr(x, 1, 10) ||
        as.integer(substr(x, 12, 13)) > 23 || as.integer(substr(x, 15, 16)) > 59 ||
        as.integer(substr(x, 18, 19)) > 59 ||
        (!endsWith(x, 'Z') && (as.integer(substr(x, 21, 22)) > 23 ||
                               as.integer(substr(x, 24, 25)) > 59))) stop('Invalid stacking timestamp')
    x <- sub('Z$', '+0000', x)
    x <- sub('([+-][0-9]{2}):([0-9]{2})$', '\\1\\2', x)
    as.POSIXct(strptime(x, '%Y-%m-%dT%H:%M:%OS%z', tz = 'UTC'))
  }
  if (length(effective_date) != 1L || is.na(effective_date)) stop('Invalid stacking date')
  timestamp <- inherits(effective_date, 'POSIXt') ||
    (is.character(effective_date) && grepl('T', effective_date, fixed = TRUE))
  if (timestamp) {
    d <- if (inherits(effective_date, 'POSIXt')) effective_date else instant(effective_date)
  } else {
    day <- suppressWarnings(as.Date(effective_date))
    # A daily model represents the regime at the end of the named Eastern day.
    # This distinguishes two actions starting at midnight and 00:01 on one date.
    d <- as.POSIXct(paste(day, '23:59:59'), tz = 'America/New_York')
  }
  starts <- vapply(cfg$eras, function(e) as.numeric(if (!is.null(e$effective_at))
    instant(e$effective_at) else as.POSIXct(e$from, tz = 'America/New_York')), numeric(1))
  if (is.na(d) || anyNA(starts) || anyDuplicated(starts)) stop('Invalid or duplicate stacking era boundary')
  idx <- which(starts <= as.numeric(d))
  if (!length(idx)) stop('No stacking era covers this date')
  resolve <- function(id, seen = character()) {
    if (id %in% seen) stop('Cyclic stacking era inheritance')
    i <- match(id, ids)
    if (is.na(i)) stop('Unknown inherited stacking era: ', id)
    child <- cfg$eras[[i]]
    parent <- if (is.null(child$inherits)) list() else resolve(child$inherits, c(seen, id))
    # Explicit lists replace inherited lists, including [] (not recursive merge).
    for (key in names(child)) parent[[key]] <- child[[key]]
    parent$effective_at <- child$effective_at  # identity metadata is not inherited
    if (!is.null(child$always_cumulative_add)) parent$always_cumulative <- unique(c(
      parent$always_cumulative, child$always_cumulative_add))
    parent
  }
  resolve(ids[idx[which.max(starts[idx])]])
}

# CBP CSMS 67834313 collection boundary, distinct from the legal ruling date.
# Reuse the versioned era data so the build and exact-time evaluator agree.
has_ieepa_collection_ended <- function(entry_at, cfg=NULL) {
  'ieepa_reciprocal' %in% unlist(resolve_stacking_era(entry_at,cfg)$zeroed)
}

# Evaluate named action exclusions from data. Caller supplies UNSUPPRESSED action
# inputs; preferences must be applied before this function and then reevaluated.
# EO 14289 sec. 3(a), as amended by Proc. 10947 clause (5).
apply_stacking_precedence <- function(df, effective_date = NULL, era = NULL, cfg = NULL,
                                     threshold = NULL) {
  cfg <- cfg %||% load_stacking_rules()
  era <- era %||% resolve_stacking_era(effective_date, cfg)
  rules <- era$non_stacking %||% list()
  if (!length(rules) || !nrow(df)) return(df)
  threshold <- threshold %||% era$subject_to_threshold %||% 0
  keys <- unique(unlist(lapply(rules, function(r) c(r$action, r$excludes))))
  if (!all(keys %in% names(cfg$authorities))) stop('Unknown stacking action')
  columns <- unlist(cfg$authorities)
  shared <- names(columns)[duplicated(columns) | duplicated(columns, fromLast = TRUE)]
  for (key in intersect(keys, shared)) if (is.null(cfg$authority_countries[[key]]))
    stop('Missing origin scope for shared-column action: ', key)
  required <- unique(c('country', 'rate_232', S232_ACTION_RATE_COLS,
                        unlist(cfg$authorities[keys])))
  if (!all(required %in% names(df))) stop('Missing stacking action inputs: ',
    paste(setdiff(required, names(df)), collapse = ', '))
  if (anyNA(df[, required, drop = FALSE])) stop('Unresolved stacking action inputs')
  scoped <- function(key) {
    countries <- cfg$authority_countries[[key]]
    if (is.null(countries)) rep(TRUE, nrow(df)) else df$country %in% countries
  }
  # Preserve legacy aggregate residual for now; it is NOT legal action evidence.
  residual <- pmax(df$rate_232 - rowSums(df[, S232_ACTION_RATE_COLS]), 0)
  traces <- rep(list(list()), nrow(df))
  priority <- vapply(rules, function(r) as.numeric(r$precedence), numeric(1))
  if (anyNA(priority) || anyDuplicated(priority)) stop('Ambiguous stacking precedence')
  for (rule in rules[order(priority)]) {
    subject <- Reduce(`|`, lapply(rule$action, function(key)
      scoped(key) & df[[cfg$authorities[[key]]]] > threshold))
    for (key in rule$excludes) {
      col <- cfg$authorities[[key]]
      drop <- which(subject & scoped(key) & df[[col]] > 0)
      for (i in drop) traces[[i]][[length(traces[[i]]) + 1L]] <- list(
        rule = rule$rule_id, action = key, rate = df[[col]][i],
        citation_key = rule$citation_key, cite_locator = rule$cite_locator)
      df[[col]][drop] <- 0
    }
  }
  df$rate_232 <- rowSums(df[, S232_ACTION_RATE_COLS]) + residual
  df$s232_suppressed_json <- vapply(traces, function(x) {
    if (!length(x)) return(NA_character_)
    # Keep the legacy rule/suppressed shape as well as per-action source traces.
    suppressed <- setNames(lapply(x, function(v) v$rate),
      vapply(x, function(v) if (v$action %in% c('ieepa_canada','ieepa_mexico'))
        'ieepa_camx' else v$action, character(1)))
    as.character(jsonlite::toJSON(list(rule = x[[1]]$rule,
      suppressed = suppressed, rules = x), auto_unbox = TRUE))
  }, character(1))
  df
}

#' Apply the EO 14289 non-stacking precedence order
#'
#' 90 FR 18907 sec. 3(a), operative for entries on or after 2025-03-04 per CBP
#' CSMS #65054270. The order runs over five NAMED actions and works by
#' CATEGORICAL EXCLUSION, not by apportioning content:
#'
#'   (i)   an article subject to §232 AUTO is not subject to IEEPA Canada,
#'         IEEPA Mexico, §232 aluminum or §232 steel
#'   (ii)  an article subject to IEEPA Canada or Mexico is not subject to
#'         §232 aluminum or steel
#'   (iii) §232 aluminum and §232 steel DO stack with each other
#'
#' "Subject to" is CBP's: duty of more than 0% owed. That single definition also
#' produces the USMCA result — a qualifying auto part owes 0% under Proc 10908,
#' is therefore not subject to 2(a), and falls through to step 3 where it may
#' still owe steel and aluminum. No USMCA special case is needed or wanted.
#'
#' sec. 3(b): exclusion suppresses the RATE, not the classification, so a
#' suppressed action keeps its Chapter 99 code and is reported at 0 with a
#' reason rather than being erased.
#'
#' Actions outside sec. 2 — §301, EO 14195 fentanyl for the PRC, IEEPA
#' reciprocal, AD/CVD, copper, wood, MHD, semiconductors — are cumulative under
#' sec. 3(c) and are never touched here.
#'
#' @param df Rate frame carrying the per-action §232 columns
#' @param threshold "subject to" threshold (>) — 0 per CBP
#' @param cty_canada,cty_mexico Census codes; IEEPA CA/MX ride on rate_ieepa_fent
#' @return df with suppressed action rates zeroed and s232_suppressed_json set
apply_eo14289_precedence <- function(df, threshold = 0,
                                     cty_canada = '1220', cty_mexico = '2010') {
  # Historical compatibility entry point. Production supplies its actual era to
  # apply_stacking_precedence(), rather than treating this original order as timeless.
  df <- zero_fill_authority_rates(df, S232_ACTION_RATE_COLS)
  if (!'rate_ieepa_fent' %in% names(df)) df$rate_ieepa_fent <- 0
  cfg <- load_stacking_rules()
  cfg$authority_countries$ieepa_canada <- cty_canada
  cfg$authority_countries$ieepa_mexico <- cty_mexico
  original <- cfg$eras[[which(vapply(cfg$eras, function(e) e$id == 'eo14289', logical(1)))]]
  apply_stacking_precedence(df, era = original, cfg = cfg, threshold = threshold)
}


#' Legacy aggregate residual adapter, NOT a legal action determination.
#'
#' Preserve the aggregate methodology while exposing every inferred assignment
#' and every disagreement between the combined amount and named actions. The
#' statutory adapter must refuse totals for these rows. EO 14289 names actions;
#' an amount, chapter, or guessed reporting heading cannot prove liability.
attribute_s232_residual <- function(df, verbose = TRUE) {
  if (nrow(df) == 0 || !'rate_232' %in% names(df)) return(df)
  df <- zero_fill_authority_rates(df, S232_ACTION_RATE_COLS)

  attributed <- rowSums(df[,S232_ACTION_RATE_COLS,drop=FALSE])
  residual <- df$rate_232 - attributed
  df$modeled_s232_unattributed_rate <- residual
  df$s232_action_attribution_status <- ifelse(!is.finite(residual) | abs(residual)>1e-9,
    'unresolved_action_attribution','reconciled_model_actions')
  df$modeled_s232_residual_action <- NA_character_
  orphan <- which(is.finite(residual) & residual > 1e-9)
  if (length(orphan) == 0) {
    attr(df, 'n_unattributed_s232') <- 0L
    attr(df, 'n_unidentified_s232') <- 0L
    return(df)
  }

  target <- resolve_s232_action_col(df)
  named <- !is.na(target)
  df$modeled_s232_residual_action[orphan] <- ifelse(named[orphan],target[orphan],'rate_232_other')
  for (col in S232_ACTION_RATE_COLS) {
    hit <- orphan[named[orphan] & target[orphan] == col]
    if (length(hit)) df[[col]][hit] <- df[[col]][hit] + residual[hit]
  }
  # Only what nothing identifies falls through to _other.
  rest <- orphan[!named[orphan]]
  if (length(rest)) df$rate_232_other[rest] <- df$rate_232_other[rest] + residual[rest]

  if (isTRUE(verbose)) {
    dest <- ifelse(named[orphan], target[orphan], 'rate_232_other (unidentified)')
    tb <- sort(table(dest), decreasing = TRUE)
    message('  §232 residual attribution: ', length(orphan),
            ' row(s) carried duty no action column accounted for -> ',
            paste(sprintf('%s x%d', names(tb), as.integer(tb)), collapse = ', '))
  }
  attr(df, 'n_unattributed_s232') <- length(orphan)
  attr(df, 'n_unidentified_s232') <- length(rest)
  df
}


#' Which §232 ACTION does a row's duty belong to?
#'
#' Single source of truth for the mapping, shared by the duty-provenance
#' labeller and by `attribute_s232_residual()`. Keeping one copy matters because
#' the two disagreeing is exactly how the annex era ended up with a provenance
#' label of `s232_steel_derivative` on rows whose `rate_232_steel` was 0.
#'
#' Precedence mirrors the coverage hierarchy: in the annex era the tier
#' (`s232_annex`) plus the covered metal (`s232_metal`) is authoritative,
#' because the 9903.82.xx reporting code does not distinguish metal or
#' primary-vs-derivative. Pre-annex rows fall through to the metal-specific
#' Chapter 99 headings, then to the derivative type, then to chapter.
#'
#' @param df Rate frame; missing columns are treated as absent, not an error
#' @param steel_chapters,alum_chapters Blanket metal chapters. Defaulted from
#'   get_country_constants() rather than inherited from the caller's globals, so
#'   the function works standalone in tests and from scripts that never define
#'   STEEL_CHAPTERS.
#' @return character vector of column names, NA where nothing identifies the row
resolve_s232_action_col <- function(df, steel_chapters = NULL, alum_chapters = NULL) {
  if (is.null(steel_chapters) || is.null(alum_chapters)) {
    .cc <- tryCatch(get_country_constants(), error = function(e) list())
    if (is.null(steel_chapters)) steel_chapters <- .cc$STEEL_CHAPTERS %||% c('72', '73')
    if (is.null(alum_chapters))  alum_chapters  <- .cc$ALUM_CHAPTERS  %||% c('76')
  }
  n <- nrow(df)
  get <- function(nm, default = NA) {
    if (nm %in% names(df)) df[[nm]] else rep(default, n)
  }
  annex <- get('s232_annex', NA_character_)
  metal <- get('s232_metal', NA_character_)
  c232  <- get('ch99_code_232', NA_character_)
  deriv <- get('deriv_type', NA_character_)
  hts   <- get('hts10', NA_character_)
  chap  <- substr(hts, 1, 2)

  is_annex <- !is.na(annex) & annex %in% c('annex_1a', 'annex_1b', 'annex_3')
  is_deriv <- !is.na(annex) & annex %in% c('annex_1b', 'annex_3')

  dplyr::case_when(
    # --- Annex era: (tier + metal) is the coverage source ---
    is_annex & !is.na(metal) & metal == 'steel'    ~ 'rate_232_steel',
    is_annex & !is.na(metal) & metal == 'aluminum' ~ 'rate_232_aluminum',
    is_annex & !is.na(metal) & metal == 'copper'   ~ 'rate_232_copper',
    # Annex-classified derivative whose metal is unnamed in the product list.
    # The provenance labeller calls this a steel derivative; match it.
    is_annex & is_deriv ~ 'rate_232_steel',
    # --- Pre-annex: the ch99 heading is the coverage source ---
    !is.na(c232) & grepl('^9903\\.9[34]', c232) ~ 'rate_232_auto',
    !is.na(c232) & grepl('^9903\\.8[01]', c232) ~ 'rate_232_steel',
    !is.na(c232) & grepl('^9903\\.85', c232)    ~ 'rate_232_aluminum',
    !is.na(c232) & grepl('^9903\\.78', c232)    ~ 'rate_232_copper',
    !is.na(c232) & grepl('^9903\\.7[469]', c232) ~ 'rate_232_other',  # MHD/wood/semi
    # --- Fall back to derivative type, then to chapter ---
    !is.na(deriv) & deriv == 'steel'    ~ 'rate_232_steel',
    !is.na(deriv) & deriv == 'aluminum' ~ 'rate_232_aluminum',
    !is.na(deriv) & deriv == 'copper'   ~ 'rate_232_copper',
    !is.na(chap) & chap %in% steel_chapters ~ 'rate_232_steel',
    !is.na(chap) & chap %in% alum_chapters  ~ 'rate_232_aluminum',
    TRUE ~ NA_character_
  )
}


apply_stacking_rules <- function(df, cty_china = '5700', stacking_method = 'mutual_exclusion') {
  # Every authority rate column, present and NA-free. The per-column guards
  # below predate zero_fill_authority_rates() and are kept for the metal_share
  # default, but they are a hand-maintained list parallel to
  # AUTHORITY_RATE_COLS: adding rate_adcvd without a ninth guard made
  # case_when() fail on a missing object in every caller that did not happen to
  # supply the column. Filling from the constant is what stops that recurring.
  df <- zero_fill_authority_rates(df)

  # Ensure optional columns exist and have no NAs
  if (!'rate_s122' %in% names(df)) {
    df$rate_s122 <- 0
  } else {
    df$rate_s122[is.na(df$rate_s122)] <- 0
  }
  if (!'rate_section_201' %in% names(df)) {
    df$rate_section_201 <- 0
  } else {
    df$rate_section_201[is.na(df$rate_section_201)] <- 0
  }
  if (!'metal_share' %in% names(df)) {
    df$metal_share <- 1.0
  } else {
    df$metal_share[is.na(df$metal_share)] <- 1.0
  }
  # §301 forced labor (91 FR 47318). Note 52(a): products subject to these
  # headings "shall also be subject to any additional duty provided for in this
  # subchapter or in subchapter IV" — so it stacks ADDITIVELY on everything,
  # with no metal-content split. The note 52(b)-(k) carve-outs are applied as
  # exemptions when the rate is computed, not as a stacking adjustment.
  if (!'rate_s301fl' %in% names(df)) {
    df$rate_s301fl <- 0
  } else {
    df$rate_s301fl[is.na(df$rate_s301fl)] <- 0
  }
  # §301 Brazil (91 FR 45516). Note 50(a) stacks it additively on everything,
  # including the note-52 forced-labor §301 — Brazil is in both actions.
  if (!'rate_s301br' %in% names(df)) {
    df$rate_s301br <- 0
  } else {
    df$rate_s301br[is.na(df$rate_s301br)] <- 0
  }
  # §338 Canada (19 U.S.C. 1338). Proclamation 11047 para. 2: the duty is "in
  # addition to any other duties" — additive, no content split.
  if (!'rate_s338' %in% names(df)) {
    df$rate_s338 <- 0
  } else {
    df$rate_s338[is.na(df$rate_s338)] <- 0
  }

  # TPC additive: all authorities stack with no mutual exclusion.
  # TPC confirmed (March 2026) they mostly agree with mutual exclusion between
  # 232 and IEEPA, with exceptions for copper (232 + CA/MX fentanyl) and
  # derivatives (IEEPA on non-metal portion). This mode is retained for
  # sensitivity analysis, not as a TPC-matching switch.
  if (stacking_method == 'tpc_additive') {
    return(
      df %>%
        mutate(
          total_additional = rate_232 + rate_ieepa_recip + rate_ieepa_fent +
            rate_301 + rate_s122 + rate_section_201 + rate_s301fl + rate_s301br + rate_s301_maritime + rate_s338 + rate_other + rate_adcvd,
          total_rate = base_rate + total_additional
        )
    )
  }

  # Per-metal-type nonmetal_share: only count the metal types that have active
  # 232 programs covering this product. Steel chapters → steel_share, aluminum
  # chapters + derivatives → aluminum_share, copper → copper_share.
  # Steel derivatives (outside ch72-73) use steel_share; aluminum derivatives
  # (outside ch76) use aluminum_share. The deriv_type column (set by
  # apply_232_derivatives) determines which type applies.
  # IEEPA fills everything not claimed by the active 232 program's metal type.
  # Gate on informative shares (not just column presence): flat/CBO metal methods
  # zero-fill the per-type columns so bind_rows() stays stable across revisions,
  # but those zero-filled rows must not enter per-type stacking logic — doing so
  # would drive nonmetal_share to 1.0 on every 232 product under the flat method.
  has_per_type <- has_informative_per_type_shares(df)

  if (has_per_type) {
    # Determine which metal type is active per product based on chapter/product type.
    # Steel chapters: 72/73; aluminum chapters: 76; copper headings: flagged;
    # derivatives: per deriv_type column (steel or aluminum).
    has_copper_flag <- 'is_copper_heading' %in% names(df)
    has_deriv_type <- 'deriv_type' %in% names(df)
    df <- df %>%
      mutate(
        .ch2 = substr(hts10, 1, 2),
        .active_type_share = case_when(
          rate_232 > 0 & .ch2 %in% c('72', '73')              ~ steel_share,
          rate_232 > 0 & .ch2 == '76'                          ~ aluminum_share,
          rate_232 > 0 & has_copper_flag & is_copper_heading   ~ copper_share,
          rate_232 > 0 & has_deriv_type & deriv_type == 'steel'    ~ steel_share,
          rate_232 > 0 & has_deriv_type & deriv_type == 'aluminum' ~ aluminum_share,
          rate_232 > 0 & metal_share < 1.0                     ~ aluminum_share,  # fallback
          TRUE ~ 0
        ),
        nonmetal_share = if_else(rate_232 > 0 & .active_type_share > 0,
                                  1 - .active_type_share, 0)
      ) %>%
      select(-.ch2, -.active_type_share)
  } else {
    # Fallback: aggregate metal_share (backward compat for flat/cbo methods)
    df <- df %>%
      mutate(nonmetal_share = if_else(rate_232 > 0 & metal_share < 1.0, 1 - metal_share, 0))
  }

  # Post-annex override: the April 2026 proclamation applies Section 232 to the
  # full customs value, eliminating metal-content-based mutual exclusion. Products
  # with an annex classification (s232_annex != NA) get nonmetal_share = 0 so that
  # reciprocal/S122 do not leak through on a phantom non-metal fraction.
  # Annex II products (rate_232 = 0, removed from scope) are excluded by the
  # rate_232 > 0 guard — they receive full IEEPA/S122 as non-232 products.
  if ('s232_annex' %in% names(df)) {
    df <- df %>%
      mutate(nonmetal_share = if_else(
        !is.na(s232_annex) & rate_232 > 0, 0, nonmetal_share
      ))
  }

  fentanyl_full_value <- df$country %in% unlist(load_stacking_rules()$authority_countries$ieepa_fentanyl)
  # rate_301 is the China column; an origin with its own Section 301 heading
  # (Nicaragua, note 29) carries it there too, cumulative with everything.
  origin_301 <- if_else(df$country %in% unlist(S301_ORIGIN_ACTION_COUNTRIES), df$rate_301, 0)
  df <- df %>%
    mutate(
      total_additional = case_when(
        # China with 232: 232 + recip*nonmetal + fentanyl + 301 + s122*nonmetal + s201 + other
        country == cty_china & rate_232 > 0 ~
          rate_232 + rate_ieepa_recip * nonmetal_share + rate_ieepa_fent + rate_301 +
          rate_s122 * nonmetal_share + rate_section_201 + rate_s301fl + rate_s301br + rate_s301_maritime + rate_s338 + rate_other + rate_adcvd,

        # China without 232: reciprocal + fentanyl + 301 + s122 + s201 + other
        country == cty_china ~
          rate_ieepa_recip + rate_ieepa_fent + rate_301 + rate_s122 + rate_section_201 +
          rate_s301fl + rate_s301br + rate_s301_maritime + rate_s338 + rate_other + rate_adcvd,

        # Others with 232: 232 + recip*nonmetal + fentanyl + s122*nonmetal + s201 + other
        # EO 14195 (including Hong Kong) is cumulative: EO 14289 sec. 4(b).
        # CA/MX use distinct actions. Their remaining legacy content approximation
        # is not a verified shipment rule for copper/wood/MHD/semiconductors.
        rate_232 > 0 ~
          rate_232 + rate_ieepa_recip * nonmetal_share +
          rate_ieepa_fent * if_else(fentanyl_full_value, 1, nonmetal_share) +
          origin_301 + rate_s122 * nonmetal_share + rate_section_201 + rate_s301fl + rate_s301br + rate_s301_maritime + rate_s338 + rate_other + rate_adcvd,

        # Others without 232: reciprocal + fentanyl + s122 + s201 + other
        TRUE ~ rate_ieepa_recip + rate_ieepa_fent + origin_301 + rate_s122 + rate_section_201 +
          rate_s301fl + rate_s301br + rate_s301_maritime + rate_s338 + rate_other + rate_adcvd
      ),
      total_rate = base_rate + total_additional
    ) %>%
    select(-nonmetal_share)
}


#' Legacy statutory-basis projection; not a complete shipment determination
#'
#' `total_rate` is TRADE-WEIGHTED. 06_calculate_rates.R scales base_rate, the
#' IEEPA rates, §122 and rate_232 by the MFN exemption share and then by
#' (1 - usmca_share), so it answers "what does the average dollar of this trade
#' flow pay". That is the right question for an effective-rate series and the
#' wrong one for "what do I owe on this shipment": a Mexican valve part whose
#' line carries a categorical 25% IEEPA duty shows up as 5.4% once weighted by
#' how much of that trade flow enters USMCA-qualifying.
#'
#' The `statutory_*` columns hold the unweighted rates, but they are snapshotted
#' BEFORE stacking, so summing them double-counts every duty EO 14289 excludes —
#' an MX auto part reads 0.525 when the entry owes 0.275. Neither column set on
#' its own is the per-entry answer; this builds it.
#'
#' Measured against cached Avalara payloads on 2025_rev_14, exact agreement was
#' 11/20 using the weighted columns, 7/20 summing statutory columns naively, and
#' 17/20 here. Comparator agreement is not a legal oracle. This legacy adapter
#' still contains content assumptions; use resolve_shipment_duties for complete
#' rule-based determinations and do not treat a numeric projection as coverage.
#'
#' Runs the SAME engine (apply_eo14289_precedence + apply_stacking_rules) over
#' statutory inputs, so the two totals cannot diverge in how they treat
#' precedence or metal-content splitting — the only difference is the weighting.
#'
#' @param df Rate frame carrying both the weighted and statutory columns
#' @param apply_eo Whether this revision's era carries the non-stacking order.
#'   Gate it with the SAME resolve_stacking_era() check the weighted path uses;
#'   applying it on a pre-2025 era would make the statutory total disagree with
#'   the weighted one for a reason that has nothing to do with weighting.
#' @return df with statutory_total_additional, statutory_total_rate and the
#'   post-suppression STATUTORY_S232_ACTION_RATE_COLS attached
compute_statutory_totals <- function(df, cty_china = '5700',
                                     stacking_method = 'mutual_exclusion',
                                     apply_eo = TRUE, threshold = 0,
                                     cty_canada = '1220', cty_mexico = '2010',
                                     stacking_era = NULL, action_inputs = NULL) {
  if (nrow(df) == 0) {
    df$statutory_total_additional <- numeric(0)
    df$statutory_total_rate <- numeric(0)
    for (col in STATUTORY_S232_ACTION_RATE_COLS) df[[col]] <- numeric(0)
    return(df)
  }

  # Swap each weighted rate for its statutory counterpart. Columns with no
  # statutory twin (rate_adcvd) are already unweighted and carry through as-is.
  unknown_statutory <- rep(FALSE, nrow(df))
  if ('s232_action_attribution_status' %in% names(df))
    unknown_statutory <- is.na(df$s232_action_attribution_status) |
      df$s232_action_attribution_status=='unresolved_action_attribution'
  for (sc in intersect(unname(STATUTORY_RATE_COL_MAP), names(df)))
    unknown_statutory <- unknown_statutory | !is.finite(df[[sc]])
  shadow <- df
  for (rc in names(STATUTORY_RATE_COL_MAP)) {
    sc <- STATUTORY_RATE_COL_MAP[[rc]]
    if (sc %in% names(df)) shadow[[rc]] <- coalesce(df[[sc]], 0)
  }

  # Use the action snapshot from BEFORE aggregate suppression. An action erased
  # by a modeled preference outcome cannot be reconstructed from that outcome.
  # Legacy content modeling within these columns remains a release limitation;
  # this aggregate adapter is not the declarative shipment evaluator.
  shadow <- zero_fill_authority_rates(shadow, S232_ACTION_RATE_COLS)
  if (!is.null(action_inputs)) {
    if (nrow(action_inputs) != nrow(shadow) ||
        !all(S232_ACTION_RATE_COLS %in% names(action_inputs))) stop('Invalid pre-stacking actions')
    shadow[S232_ACTION_RATE_COLS] <- action_inputs[S232_ACTION_RATE_COLS]
  }
  # A §232 scope shown as potentially applicable is not owed by the unclaimed
  # entry, so it cannot take precedence over another action (a Mexican
  # computer still owes the IEEPA Mexico duty).
  if ('s232_scope_default' %in% names(df)) {
    potential <- coalesce(df$s232_scope_default == 'potential', FALSE)
    if (any(potential)) {
      shadow$rate_232[potential] <- 0
      for (col in S232_ACTION_RATE_COLS) shadow[[col]][potential] <- 0
    }
  }

  .run <- function(s) {
    if (isTRUE(apply_eo)) {
      s <- if (is.null(stacking_era)) apply_eo14289_precedence(s, threshold = threshold,
                                    cty_canada = cty_canada,
                                    cty_mexico = cty_mexico) else
        apply_stacking_precedence(s, era = stacking_era, threshold = threshold)
    }
    apply_stacking_rules(s, cty_china = cty_china,
                         stacking_method = stacking_method)
  }

  # ---- the USMCA fork -------------------------------------------------------
  # On a CA/MX line, whether the entry claims USMCA preference decides WHICH
  # authority applies, not merely how much:
  #
  #   preference NOT claimed  MFN + IEEPA CA/MX; EO 14289 sec. 3(a)(ii) then
  #                           excludes §232 steel and aluminum
  #   preference claimed      base duty Free and IEEPA CA/MX exempt, but §232
  #                           steel/aluminum STILL apply — they are not
  #                           USMCA-exempt (see step 7 of 06_calculate_rates.R)
  #
  # This fork describes the ORIGINAL order, before June 4, 2025. Proc. 10947
  # reverses (ii) after that date: metals prevail in both preference branches.
  # At rev_14, Canadian 7202.11.50's reviewed base/232/IEEPA subtotal is .515
  # unclaimed, .500 claimed (not .115). The selected era decides precedence;
  # line eligibility alone is not evidence that a shipment claimed preference.
  #
  # So the default is the unclaimed treatment — preference is affirmatively
  # claimed, never automatic — and the alternative is carried explicitly rather
  # than discarded. Same discipline as the 9902/9904 and §301-exclusion
  # candidates: state the fork and the missing fact instead of picking silently.
  unclaimed <- .run(shadow)

  is_camx <- df$country %in% c(cty_canada, cty_mexico)
  shadow_c <- shadow
  shadow_c$rate_ieepa_fent[is_camx]  <- 0
  shadow_c$rate_ieepa_recip[is_camx] <- 0
  shadow_c$base_rate[is_camx]        <- 0   # USMCA preference is duty-free
  claimed <- .run(shadow_c)

  df$statutory_total_additional <- unclaimed$total_additional
  df$statutory_total_rate       <- unclaimed$total_rate
  for (i in seq_along(S232_ACTION_RATE_COLS)) {
    df[[STATUTORY_S232_ACTION_RATE_COLS[i]]] <- unclaimed[[S232_ACTION_RATE_COLS[i]]]
  }
  # The per-program statutory columns are snapshotted before the non-stacking
  # order runs, so on their own they still carry every action EO 14289 /
  # Proc. 10947 / Proc. 10962 removes from an unclaimed entry (a Canadian auto
  # part's IEEPA duty; a Canadian steel article's §232 before June 4, 2025).
  # A consumer reading statutory_rate_* as "what this entry owes" would
  # resurrect them. Write the unclaimed branch's post-precedence value back for
  # the actions it suppressed, and keep its trace for the determination.
  df$statutory_suppressed_json <- NA_character_
  if ('s232_suppressed_json' %in% names(unclaimed)) {
    trace <- unclaimed$s232_suppressed_json
    hit <- !is.na(trace)
    if (any(hit)) {
      df$statutory_suppressed_json[hit] <- trace[hit]
      camx_dropped <- hit & grepl('"ieepa_camx"', trace, fixed = TRUE)
      if ('statutory_rate_ieepa_fent' %in% names(df))
        df$statutory_rate_ieepa_fent[camx_dropped & !is.na(df$statutory_rate_ieepa_fent)] <- 0
      metal_dropped <- hit & grepl('"s232_(steel|aluminum|copper)"', trace)
      if ('statutory_rate_232' %in% names(df)) {
        known <- metal_dropped & !is.na(df$statutory_rate_232)
        df$statutory_rate_232[known] <- unclaimed$rate_232[known]
        # A conditional-scope row keeps its posted rate in published_rate_232;
        # where the order removed every §232 action the entry owes none.
        if ('published_rate_232' %in% names(df)) {
          remaining <- rowSums(as.matrix(unclaimed[, S232_ACTION_RATE_COLS, drop = FALSE]))
          gone <- metal_dropped & is.na(df$statutory_rate_232) & !is.na(df$published_rate_232) & remaining <= 1e-9
          df$published_rate_232[gone] <- 0
        }
      }
    }
  }

  forked <- is_camx & abs(unclaimed$total_rate - claimed$total_rate) > 1e-9
  df$statutory_alternatives_json <- NA_character_
  if (any(forked)) {
    df$statutory_alternatives_json[forked] <- sprintf(
      paste0('{"basis":"usmca_preference_not_claimed","total":%.6f,',
             '"alternative":{"basis":"usmca_preference_claimed","total":%.6f,',
             '"note":"base duty free and IEEPA CA/MX exempt; 232 steel/aluminum still apply"},',
             '"missing_facts":["usmca_qualification"],',
             '"status":"requires_more_facts","rule":"eo14289_3a_ii"}'),
      unclaimed$total_rate[forked], claimed$total_rate[forked])
  }

  # Every weighting in the pipeline is a multiplication by (1 - share) with
  # share in [0, 1], so it can only ever DISCOUNT. The trade-weighted total may
  # therefore sit anywhere at or below the higher statutory branch — often far
  # below, because the MFN exemption share (step 6c) alone can take a 59% line
  # to 12% for an origin with heavy FTA utilisation. That is not an error.
  #
  # What cannot happen is the weighted total EXCEEDING the higher branch: no
  # sequence of discounts produces a number above the undiscounted one. That
  # would mean the statutory inputs are stale relative to the weighted ones,
  # which is exactly how the pre-existing `statutory_rate_232` annex overwrite
  # (06_calculate_rates.R:2367) would surface.
  hi <- pmax(unclaimed$total_rate, claimed$total_rate)
  bad <- which(!unknown_statutory & df$total_rate > hi + 1e-6)
  if (length(bad) > 0) {
    warning(sprintf(
      'compute_statutory_totals: %d row(s) have a trade-weighted total_rate ABOVE the higher statutory branch (e.g. %s/%s: weighted %.4f > statutory %.4f). Weighting only discounts, so the statutory inputs on these rows are stale.',
      length(bad), df$hts10[bad[1]], df$country[bad[1]],
      df$total_rate[bad[1]], hi[bad[1]]), call. = FALSE)
  }
  # Missing legal rate/scope is not zero, even if the aggregate projection is
  # numeric. A suppressed-action decision may itself depend on that unknown.
  df$statutory_total_additional[unknown_statutory] <- NA_real_
  df$statutory_total_rate[unknown_statutory] <- NA_real_
  df$statutory_alternatives_json[unknown_statutory] <- NA_character_
  for (col in STATUTORY_S232_ACTION_RATE_COLS) df[[col]][unknown_statutory] <- NA_real_
  df
}


# =============================================================================
# Net Authority Decomposition (used by 08_weighted_etr, 09_daily_series)
# =============================================================================

#' Compute net authority contributions from snapshot rate columns
#'
#' Derives per-authority net contributions from the timeseries rate columns
#' using mutual-exclusion stacking rules. Net contributions sum to total_additional.
#'
#' @param df Data frame with rate_232, rate_301, rate_ieepa_recip,
#'   rate_ieepa_fent, rate_s122, rate_section_201, rate_other, metal_share, country columns
#' @param cty_china Census code for China (default: '5700')
#' @param stacking_method 'mutual_exclusion' (default) or 'tpc_additive'
#' @return df with net_232, net_ieepa, net_fentanyl, net_301, net_s122,
#'   net_section_201, net_s338, net_other added
compute_net_authority_contributions <- function(df, cty_china = '5700',
                                                stacking_method = 'mutual_exclusion') {
  # Ensure optional columns exist (backwards compat with old snapshots).
  # Filled from AUTHORITY_RATE_COLS so a newly added authority cannot be missed
  # here while being present in apply_stacking_rules() — the two must agree or
  # the net decomposition stops summing to total_additional.
  df <- zero_fill_authority_rates(df)
  if (!'rate_s122' %in% names(df)) df$rate_s122 <- 0
  if (!'rate_section_201' %in% names(df)) df$rate_section_201 <- 0
  if (!'rate_other' %in% names(df)) df$rate_other <- 0
  if (!'metal_share' %in% names(df)) df$metal_share <- 1.0
  # 2026 authorities; absent on older snapshots.
  if (!'rate_s301fl' %in% names(df)) df$rate_s301fl <- 0
  if (!'rate_s301br' %in% names(df)) df$rate_s301br <- 0
  if (!'rate_s338' %in% names(df)) df$rate_s338 <- 0

  # TPC additive: all authorities contribute their full rate (no mutual exclusion)
  if (stacking_method == 'tpc_additive') {
    return(
      df %>%
        mutate(
          net_232 = rate_232,
          net_ieepa = rate_ieepa_recip,
          net_fentanyl = rate_ieepa_fent,
          # The two 2026 §301 actions roll up into the §301 line so the ETR
          # decomposition keeps one consistent Section 301 series; their own rate
          # columns preserve the per-program detail.
          net_301 = rate_301 + rate_s301fl + rate_s301br + rate_s301_maritime,
          net_s122 = rate_s122,
          net_section_201 = rate_section_201,
          net_s338 = rate_s338,
          net_other = rate_other
        )
    )
  }

  has_per_type <- has_informative_per_type_shares(df)

  if (has_per_type) {
    has_copper_flag <- 'is_copper_heading' %in% names(df)
    has_deriv_type <- 'deriv_type' %in% names(df)
    df <- df %>%
      mutate(
        .ch2 = substr(hts10, 1, 2),
        .active_type_share = case_when(
          rate_232 > 0 & .ch2 %in% c('72', '73')                    ~ steel_share,
          rate_232 > 0 & .ch2 == '76'                                ~ aluminum_share,
          rate_232 > 0 & has_copper_flag & is_copper_heading         ~ copper_share,
          rate_232 > 0 & has_deriv_type & deriv_type == 'steel'      ~ steel_share,
          rate_232 > 0 & has_deriv_type & deriv_type == 'aluminum'   ~ aluminum_share,
          rate_232 > 0 & metal_share < 1.0                           ~ aluminum_share,
          TRUE ~ 0
        ),
        nonmetal_share = if_else(rate_232 > 0 & .active_type_share > 0,
                                  1 - .active_type_share, 0)
      ) %>%
      select(-.ch2, -.active_type_share)
  } else {
    df <- df %>%
      mutate(nonmetal_share = if_else(rate_232 > 0 & metal_share < 1.0, 1 - metal_share, 0))
  }

  # Post-annex full-value override (mirrors apply_stacking_rules — see docstring there).
  if ('s232_annex' %in% names(df)) {
    df <- df %>%
      mutate(nonmetal_share = if_else(
        !is.na(s232_annex) & rate_232 > 0, 0, nonmetal_share
      ))
  }

  df %>%
    mutate(
      net_232 = if_else(rate_232 > 0, rate_232, 0),
      net_ieepa = if_else(rate_232 > 0, rate_ieepa_recip * nonmetal_share, rate_ieepa_recip),
      net_fentanyl = if_else(country %in% unlist(load_stacking_rules()$authority_countries$ieepa_fentanyl) |
        country == cty_china | rate_232 <= 0, rate_ieepa_fent, rate_ieepa_fent * nonmetal_share),
      # rate_301 is the China-only legacy §301 column, hence the cty_china gate.
      # The 2026 actions are NOT China-scoped — Brazil (note 50) and 60 economies
      # (note 52) — so they are added unconditionally and must not inherit that
      # gate. All three roll up into one Section 301 line; the separate rate
      # columns keep the programs distinguishable downstream.
      net_301 = if_else(country == cty_china | country %in% unlist(S301_ORIGIN_ACTION_COUNTRIES), rate_301, 0) + rate_s301fl + rate_s301br + rate_s301_maritime,
      net_s122 = if_else(rate_232 > 0, rate_s122 * nonmetal_share, rate_s122),
      net_section_201 = rate_section_201,
      # §338 is a distinct statute (Tariff Act of 1930), so it gets its own line
      # rather than folding into §301.
      net_s338 = rate_s338,
      net_other = rate_other
    ) %>%
    select(-nonmetal_share)
}


# =============================================================================
# Consolidated Functions (deduplicated from 03, 04, 06)
# =============================================================================

#' Parse rate from Chapter 99 general field
#'
#' Handles Ch99-specific formats:
#'   "The duty provided in the applicable subheading + 25%"
#'   "The duty provided in the applicable subheading plus 7.5%"
#'   "25%"
#'
#' Distinct from parse_rate() which handles MFN product rates.
#'
#' @param general_text Text from the general field
#' @return Numeric rate (e.g., 0.25) or NA
parse_ch99_rate <- function(general_text) {
  if (is.null(general_text) || is.na(general_text) || general_text == '') {
    return(NA_real_)
  }

  patterns <- c(
    '\\+\\s*([0-9]+\\.?[0-9]*)%',              # + 25% or +25%
    'plus\\s+([0-9]+\\.?[0-9]*)%',             # plus 25%
    'duty of\\s+([0-9]+\\.?[0-9]*)%',          # a duty of 50%
    '^([0-9]+\\.?[0-9]*)%$'                    # just "25%"
  )

  for (pattern in patterns) {
    match <- str_match(general_text, regex(pattern, ignore_case = TRUE))
    if (!is.na(match[1, 2])) {
      return(as.numeric(match[1, 2]) / 100)
    }
  }

  return(NA_real_)
}


#' Classify Chapter 99 code into authority buckets
#'
#' Unified classifier that uses normalized authority names:
#'   section_122, section_232, section_301, ieepa_reciprocal, section_201, other
#'
#' @param ch99_code Chapter 99 subheading (e.g., "9903.88.15")
#' @return Authority bucket name
classify_authority <- function(ch99_code) {
  if (is.na(ch99_code) || ch99_code == '') return('unknown')

  parts <- str_split(ch99_code, '\\.')[[1]]
  if (length(parts) < 2) return('unknown')

  # Guard against malformed Ch99 codes in older USITC editions: e.g. the
  # 2021 basic/rev_1-3 archives contain a data typo "9903.89,61" (comma
  # instead of the 2nd period), so parts[2] = "89,61" and as.integer() -> NA.
  # Without this guard the downstream `if (middle == 3)` hard-crashes
  # parse_chapter99() ("missing value where TRUE/FALSE needed"). Treat any
  # non-numeric middle segment as unknown authority.
  middle <- suppressWarnings(as.integer(parts[2]))
  if (is.na(middle)) return('unknown')

  # Section 122: 9903.03.01-.11 (Phase 3, post-SCOTUS blanket). Those eleven
  # headings expired at the close of 2026-07-23 (91 Fed. Reg. 9339), so the
  # subchapter has room above .11 — and the §338 Canada proclamations are
  # PREDICTED to land at 9903.03.12-.14. Without this split a §338 heading would
  # be silently attributed to Section 122, an authority that no longer exists.
  # If USITC assigns §338 elsewhere, the completeness gate surfaces the heading
  # as unresolved and this branch is corrected then.
  if (middle == 3) {
    leaf <- suppressWarnings(as.integer(parts[3]))
    if (!is.na(leaf) && leaf >= 12) return('section_338')
    return('section_122')
  }

  # IEEPA (50 U.S.C. 1701) — subchapters 9903.01 and 9903.02.
  #
  # These had NO branch at all, so every IEEPA heading fell through to 'other'.
  # The 9903.90 branch further down does return 'ieepa_reciprocal' but is never
  # reached by real product references — the actual headings live here.
  #
  # 9903.01 carries BOTH actions and is split by leaf, verified against the
  # codes present in 2025_rev_7 through 2026_rev_1:
  #   .01 .10 .16 .20 .24   fentanyl / border emergencies
  #                         (EO 14193 Canada, 14194 Mexico, 14195 PRC)
  #   .25                   reciprocal baseline
  #   .43-.77 .84           reciprocal, country-specific
  # 9903.02 is entirely reciprocal (EO 14257 country annexes).
  #
  # The split matters beyond labelling: EO 14289 sec. 2(b)-(c) covers the
  # Canada and Mexico FENTANYL actions only. Reciprocal is absent from sec. 2
  # and is cumulative, so collapsing the two would suppress duty the order
  # never reached.
  if (middle == 1) {
    leaf <- suppressWarnings(as.integer(parts[3]))
    if (is.na(leaf)) return('ieepa_fentanyl')
    return(if (leaf >= 25) 'ieepa_reciprocal' else 'ieepa_fentanyl')
  }
  if (middle == 2) {
    return('ieepa_reciprocal')
  }

  # Section 301 (Trade Act of 1974) — two 2026 actions share subchapter 9903.05:
  #   9903.05.01-.09        Brazil digital trade / preferential tariffs / IP /
  #                         ethanol / deforestation (U.S. note 50, 91 FR 45516)
  #   9903.05.20-9903.06.21 forced labor, 60 economies (U.S. note 52,
  #                         91 FR 47318 + 91 FR 47717)
  # Both roll up to authority 'section_301' so the ETR decomposition keeps one
  # consistent §301 line; the specific programs stay distinguishable via their
  # own rate columns (rate_s301br / rate_s301fl) and ch99 codes.
  if (middle == 5 || middle == 6) {
    return('section_301')
  }

  # Section 232:
  #   9903.74.xx  — MHD vehicles (US Note 38)
  #   9903.76.xx  — Wood products / lumber / furniture (US Note 37)
  #   9903.78.xx  — Copper derivatives (US Note 19)
  #   9903.79.xx  — Semiconductors (US Note 39, effective 2026-01-16)
  #   9903.80-85  — Steel, aluminum, derivatives
  #   9903.94.xx  — Auto tariffs (US Note 25/33)
  if (middle == 74 || middle == 76 || middle == 78 || middle == 79 ||
      (middle >= 80 && middle <= 85) || middle == 94) {
    return('section_232')
  }

  # Section 301: 9903.86-89 (China tariffs) + 9903.91 (Biden 301) + 9903.92 (cranes)
  if ((middle >= 86 && middle <= 89) || middle == 91 || middle == 92) {
    return('section_301')
  }

  # IEEPA reciprocal: 9903.90 (China surcharges) + 9903.93/95/96
  if (middle == 90 || (middle >= 93 && middle <= 96 && middle != 94)) {
    return('ieepa_reciprocal')
  }

  # Section 201 (safeguards): 9903.40-45, except the polysilicon action, which
  # Proclamation 11052 placed at 9903.45.40-.53 (U.S. note 42, Section 232).
  if (middle >= 40 && middle <= 45) {
    leaf <- suppressWarnings(as.integer(parts[3]))
    if (middle == 45 && !is.na(leaf) && leaf >= 40 && leaf <= 53) return('section_232')
    return('section_201')
  }

  return('other')
}


#' Extract a legal effective-date offset from a Ch99 description
#'
#' HTS revisions sometimes publish new Ch99 entries with descriptions that
#' specify a future legal effective date — e.g. 9903.94.01 was added at rev_6
#' (HTS effective 2025-03-12) with description text "...effective with respect
#' to entries on or after April 3, 2025...". The HTS metadata says rev_6 is
#' active, but the rate is not legally collectible until 2025-04-03. Treating
#' the rate as active on the HTS effective_date over-states ~$7B of chapter 87
#' duty in March 2025 (see upstream eval s232_auto_effective_date_2026-04-28).
#'
#' Pattern is stable across revisions: "on or after [Month] [Day], [Year]" with
#' full English month names. Returns the EARLIEST date across all matches (the
#' conservative gate). Errors via stop() if a matched phrase fails to parse —
#' a silent NA would re-introduce the pre-activation collection bug this gate
#' is meant to prevent.
#'
#' Mirrors upstream src/rate_schema.R::extract_effective_date_offset().
#'
#' @param description Ch99 description text (scalar character)
#' @return Date object, NA if no pattern matches or text is empty
extract_effective_date_offset <- function(description) {
  if (is.null(description) || length(description) == 0 ||
      is.na(description) || description == '') {
    return(as.Date(NA))
  }
  matches <- regmatches(
    description,
    gregexpr('on or after [A-Za-z]+ [0-9]{1,2}, [0-9]{4}',
             description, ignore.case = TRUE)
  )[[1]]
  if (length(matches) == 0) return(as.Date(NA))
  date_strs <- sub('^on or after ', '', matches, ignore.case = TRUE)
  # %B in as.Date expects title-case month names ("April"); normalize.
  date_strs <- vapply(date_strs, function(s) {
    parts <- strsplit(s, ' ', fixed = TRUE)[[1]]
    parts[1] <- paste0(toupper(substr(parts[1], 1, 1)),
                       tolower(substring(parts[1], 2)))
    paste(parts, collapse = ' ')
  }, character(1), USE.NAMES = FALSE)
  parsed <- as.Date(date_strs, format = '%B %d, %Y')
  if (any(is.na(parsed))) {
    bad <- date_strs[is.na(parsed)]
    stop('extract_effective_date_offset: failed to parse ',
         paste(shQuote(bad), collapse = ', '),
         ' from description: ', shQuote(description))
  }
  min(parsed)
}


#' Drop Ch99 entries that are not yet legally active for a given revision
#'
#' Filters `ch99_data` to remove rows whose `effective_date_offset` (extracted
#' by `extract_effective_date_offset()` during `parse_chapter99()`) is strictly
#' AFTER the revision's `effective_date`. Rows with NA offset (no future-date
#' phrase in the description) are always retained — those are active as of
#' their HTS publication. Backwards-compatible: cached ch99_<revision>.rds files
#' produced before this column existed flow through unchanged.
#'
#' Mirrors upstream src/rate_schema.R::filter_active_ch99().
#'
#' @param ch99_data Tibble from `parse_chapter99()` with `effective_date_offset`
#' @param revision_effective_date Date (or coercible) of the revision's HTS effective date
#' @return Filtered tibble; row count reported via message() when rows are dropped
filter_s232_metal_epoch <- function(ch99_data,entry_day) {
  if(is.null(ch99_data)||!nrow(ch99_data)||!'ch99_code'%in%names(ch99_data)) return(ch99_data)
  code<-ch99_data$ch99_code
  march_steel<-grepl('^9903\\.81\\.(8[7-9]|9[0-9])$',code)
  march_aluminum<-code %in% c('9903.85.02','9903.85.04','9903.85.07','9903.85.08','9903.85.09',
    '9903.85.12','9903.85.13','9903.85.14','9903.85.15')
  # Proclamations 10895/10896, operative clauses and Annex: March 12,
  # 2025 00:01 EDT; updated notes 16(i)-(o)/19(f)-(m). This is the daily
  # aggregate adapter. Shipment fragments retain the exact instant.
  if(as.Date(entry_day)<as.Date('2025-03-12')) return(ch99_data[!march_steel & !march_aluminum,,drop=FALSE])
  if(as.Date(entry_day)>=as.Date('2026-04-06')) return(ch99_data)
  retired<-rep(FALSE,length(code))
  if(any(march_steel)) retired<-retired | grepl('^9903\\.80\\.|^9903\\.81\\.([0-7][0-9]|8[0-6])$',code)
  if(any(march_aluminum)) retired<-retired | (grepl('^9903\\.85\\.',code) & !march_aluminum &
    !code %in% c('9903.85.67','9903.85.68','9903.85.69','9903.85.70'))
  ch99_data[!retired,,drop=FALSE]
}

filter_active_ch99 <- function(ch99_data, revision_effective_date) {
  if (is.null(ch99_data) || nrow(ch99_data) == 0) return(ch99_data)
  ch99_data <- filter_s232_metal_epoch(ch99_data,revision_effective_date)
  if (!'effective_date_offset' %in% names(ch99_data)) {
    # Backwards-compatible no-op for any cached ch99_<revision>.rds file
    # produced before this column existed.
    return(ch99_data)
  }
  rev_date <- as.Date(revision_effective_date)
  not_yet_active <- !is.na(ch99_data$effective_date_offset) &
                    ch99_data$effective_date_offset > rev_date
  if (any(not_yet_active)) {
    n_drop <- sum(not_yet_active)
    earliest <- min(ch99_data$effective_date_offset[not_yet_active])
    message('  Dropping ', n_drop, ' Ch99 entr', if (n_drop == 1) 'y' else 'ies',
            ' not yet legally active at ', rev_date,
            ' (earliest activation: ', earliest, ')')
    ch99_data <- ch99_data[!not_yet_active, , drop = FALSE]
  }

  # --- Provisions that have STOPPED being collectible -----------------------
  # The mirror of the activation gate above, and it was missing entirely. A
  # heading stays in the schedule long after it dies: the notes say so, the
  # tariff line does not.
  #
  #   "The following provisions have been suspended pursuant to executive
  #    action: ... 9903.41.35 through 9903.41.45"                    (note 5)
  #   "No rate of duty ... shall be imposed ... after the close of
  #    September 25, 2012."                                       (note 14(b))
  #
  # Without this, the only thing stopping an expired 200% or 100% provision from
  # being collected is that its country scope failed to parse — protection by
  # accident, and it disappears the moment scope resolution improves.
  #
  # Two sources, both mechanical: the per-revision note extract
  # (resources/ch99_provision_status.csv, from scripts/extract_note_rules.R) and
  # the inline compiler's note on the tariff line itself.
  # Inline compiler's notes ("[Compiler's note: provision terminated...]") are
  # deliberately NOT dropped here. The IEEPA extractor already reads them — its
  # `terminated` flag drives the Phase 1 / Phase 2 reinstatement logic, and the
  # "Phase 1 cap NOT applied" decision needs to SEE the terminated Phase 1
  # entries to know Phase 2 superseded them. Removing them upstream would take
  # away that input and silently change reciprocal behaviour on 35 headings.
  # `inline_provision_status()` stays available for extractors that want it.
  status_path <- here::here('resources', 'ch99_provision_status.csv')
  if (file.exists(status_path) && 'ch99_code' %in% names(ch99_data)) {
    st <- tryCatch(suppressMessages(readr::read_csv(
      status_path, col_types = readr::cols(
        ch99_code = readr::col_character(), status = readr::col_character(),
        expires_after = readr::col_date(), .default = readr::col_guess()))),
      error = function(e) NULL)
    if (!is.null(st) && nrow(st) > 0) {
      # Suspension is unconditional; expiry is only in force after its date.
      susp <- unique(st$ch99_code[st$status == 'suspended'])
      exp_tbl <- st[st$status == 'expired' & !is.na(st$expires_after), ]
      expired_now <- unique(exp_tbl$ch99_code[exp_tbl$expires_after < rev_date])
      drop <- ch99_data$ch99_code %in% c(susp, expired_now)
      if (any(drop)) {
        rated <- sum(drop & !is.na(ch99_data$rate) & ch99_data$rate > 0)
        message('  Dropping ', sum(drop), ' Ch99 entr',
                if (sum(drop) == 1) 'y' else 'ies',
                ' suspended or expired per the U.S. notes at ', rev_date,
                ' (', rated, ' carried a rate)')
        ch99_data <- ch99_data[!drop, , drop = FALSE]
      }
    }
  }
  ch99_data
}


#' Extract a Ch99 window END date from a heading description
#'
#' Counterpart to extract_effective_date_offset() for window END dates. Time-
#' bounded Ch99 headings state their window in the description — e.g. the §301
#' exclusion heading 9903.88.69: "Effective with respect to entries on or after
#' June 15, 2024 and through November 9, 2026, articles the product of
#' China...". Two phrasings occur, with different inclusivity:
#'   "through [Month D, YYYY]"      -> that date IS the last active day
#'   "on or before [Month D, YYYY]" -> that date IS the last active day
#'   "before [Month D, YYYY]"       -> last active day is the PRIOR day
#'     (e.g. 9903.88.68: "on or after June 1, 2023, and before June 15, 2024")
#'
#' Returns the LAST ACTIVE DAY, normalized across phrasings. Multiple matches
#' return the LATEST date (conservative: keeps the entry active through the
#' longest stated window; the mirror of the start extractor's min()). Errors
#' via stop() if a matched phrase fails to parse — silent NA would let an
#' expired heading appear perpetually active.
#'
#' Mirrors upstream src/rate_schema.R::extract_expiry_date_offset() (d839e402).
#'
#' @param description Ch99 description text (scalar character)
#' @return Date (last active day), NA if no expiry phrase or text is empty
extract_expiry_date_offset <- function(description) {
  if (is.null(description) || length(description) == 0 ||
      is.na(description) || description == '') {
    return(as.Date(NA))
  }
  matches <- regmatches(
    description,
    gregexpr('(through|on or before|before) [A-Za-z]+ [0-9]{1,2}, [0-9]{4}',
             description, ignore.case = TRUE)
  )[[1]]
  # "on or after" contains no expiry keyword so it never matches; "on or
  # before" is matched in full (the alternation is ordered longest-first so
  # the bare-"before" branch cannot shave it down to exclusive semantics).
  if (length(matches) == 0) return(as.Date(NA))
  exclusive <- grepl('^before ', matches, ignore.case = TRUE)
  date_strs <- sub('^(through|on or before|before) ', '', matches,
                   ignore.case = TRUE)
  # %B in as.Date expects title-case month names ("April"); normalize.
  date_strs <- vapply(date_strs, function(s) {
    parts <- strsplit(s, ' ', fixed = TRUE)[[1]]
    parts[1] <- paste0(toupper(substr(parts[1], 1, 1)),
                       tolower(substring(parts[1], 2)))
    paste(parts, collapse = ' ')
  }, character(1), USE.NAMES = FALSE)
  parsed <- as.Date(date_strs, format = '%B %d, %Y')
  if (any(is.na(parsed))) {
    bad <- date_strs[is.na(parsed)]
    stop('extract_expiry_date_offset: failed to parse ',
         paste(shQuote(bad), collapse = ', '),
         ' from description: ', shQuote(description))
  }
  last_active <- parsed - ifelse(exclusive, 1L, 0L)
  max(last_active)
}


#' Build §301 exclusion-heading candidates for one revision
#'
#' Joins the curated exclusion-heading registry
#' (resources/s301_exclusion_headings.csv) against the heading->HTS10 map
#' (resources/s301_exclusion_lines.csv), date-filtered to the revision. USTR
#' exclusion headings (e.g. 9903.88.69) carry NO rate — they are
#' description-scoped carve-outs from §301 duties while their window is in
#' force, and whether a product claims one is a FACT question. This fork
#' therefore emits them as 'potentially_applicable_requires_more_facts' rule
#' objects in ch99_rules_json (see attach_duty_provenance()) instead of
#' upstream d839e402's full-line zeroing; rate_301 is never modified.
#'
#' Window per heading = CSV validity_start/validity_end (curator overrides)
#' coalesced with the window stated in THIS revision's own heading text
#' (extract_effective_date_offset / extract_expiry_date_offset on ch99_data
#' descriptions — USTR extends windows over time, so the text is re-read per
#' revision). Gates:
#'   * 9903.88.21-.28 'PERMANENT CONDITIONAL' derived-rate carve-outs
#'     (US note 20(z)-(gg)) are NOT claimable product exclusions — skipped.
#'   * Headings with no verifiable window anywhere (registry NEEDS_REVIEW
#'     rows, all-NA) are skipped until a curator supplies the window.
#'   * The window must contain the revision's effective_date.
#'
#' @param ch99_data Tibble from parse_chapter99() (ch99_code, description).
#' @param effective_date The revision's effective date (Date or string).
#' @param headings_path Registry CSV path (default resources/).
#' @param lines_path Heading->HTS10 map CSV path (default resources/).
#' @return Tibble (hts10, ch99_code) of in-window exclusion candidates;
#'   zero-row tibble when none.
build_s301_exclusion_candidates <- function(ch99_data, effective_date,
                                            headings_path = here('resources', 's301_exclusion_headings.csv'),
                                            lines_path = here('resources', 's301_exclusion_lines.csv')) {
  empty <- tibble(hts10 = character(0), ch99_code = character(0))
  if (!file.exists(headings_path) || !file.exists(lines_path)) return(empty)
  if (is.null(ch99_data) || nrow(ch99_data) == 0) return(empty)

  registry <- suppressMessages(read_csv(headings_path, col_types = cols(
    ch99_code = col_character(), validity_start = col_date(),
    validity_end = col_date(), coverage_share = col_double(),
    .default = col_character()
  )))
  # Permanent conditional derived-rate carve-outs are not USTR product
  # exclusions — never emit them as claimable candidates.
  if ('source_note' %in% names(registry)) {
    registry <- registry %>%
      filter(is.na(source_note) |
               !grepl('PERMANENT CONDITIONAL', source_note, fixed = TRUE))
  }
  if (nrow(registry) == 0) return(empty)

  eff_d <- as.Date(effective_date)
  active <- ch99_data %>%
    filter(ch99_code %in% registry$ch99_code) %>%
    mutate(
      win_start = as.Date(vapply(description, function(d)
        as.character(extract_effective_date_offset(d)), character(1),
        USE.NAMES = FALSE)),
      win_end = as.Date(vapply(description, function(d)
        as.character(extract_expiry_date_offset(d)), character(1),
        USE.NAMES = FALSE))
    ) %>%
    distinct(ch99_code, win_start, win_end) %>%
    inner_join(registry %>% select(ch99_code, validity_start, validity_end),
               by = 'ch99_code') %>%
    mutate(
      win_start = coalesce(validity_start, win_start),
      win_end   = coalesce(validity_end,   win_end)
    ) %>%
    filter(!(is.na(win_start) & is.na(win_end)),   # unverifiable: skip
           is.na(win_start) | win_start <= eff_d,
           is.na(win_end)   | eff_d <= win_end)
  if (nrow(active) == 0) return(empty)

  lines <- suppressMessages(read_csv(lines_path, col_types = cols(
    ch99_code = col_character(), hts10 = col_character(),
    .default = col_character()
  )))
  out <- lines %>%
    filter(ch99_code %in% active$ch99_code) %>%
    distinct(hts10, ch99_code)
  if (nrow(out) > 0) {
    message('  Section 301 exclusion candidates: ', n_distinct(out$hts10),
            ' hts10 across ', n_distinct(out$ch99_code),
            ' in-window heading(s) at ', eff_d, ' (',
            paste(sort(unique(out$ch99_code)), collapse = ', '), ')')
  }
  out
}


#' Build §201 quartz surface products TRQ determination candidates
#'
#' Quartz (9903.45.30 in-quota 25% / 9903.45.31 over-quota 50%; U.S. note 41,
#' 91 FR 50645; quota periods from 2026-08-15) is a tariff-rate quota: the rate
#' an entry actually owes depends on quota standing — a fact this pipeline does
#' not hold. NO rate is collapsed into rate_section_201 (objective
#' determinations only). Instead both tiers are emitted per covered row as
#' requires-more-facts rules in ch99_rules_json via attach_duty_provenance().
#'
#' Scope is the note's OWN enumeration, not a guess: note 41(a) closes with
#' "The scope covers imported products provided for under HTSUS subheadings
#' 6810.99.0020, 6810.99.0040, and 7020.00.6000" -> resources/
#' s201_quartz_products.csv. Note 41(c) exempts four country groups (CA/MX,
#' FTA partners, developing countries, CBERA) -> resources/
#' s201_quartz_exempt_countries.csv (names resolved to census codes through
#' the country universe; 124 origins).
#'
#' @param ch99_data Parsed Chapter 99 tibble for this revision.
#' @return list(candidates = tibble(hts10, ch99_code, tier, statutory_rate),
#'   exempt_codes = character). Empty candidates when the headings are not in
#'   this revision. Missing/contradictory scope, rate or temporal evidence fails.
#'   resources/s201_quartz_rule_windows.csv holds each verified safeguard year.
#' @param valid_until Last day of the state being built (NULL: one day).
build_s201_quartz_candidates <- function(ch99_data, effective_date = NULL,
                                          resource_dir = here('resources'), valid_until = NULL) {
  empty <- list(candidates = tibble::tibble(), exempt_codes = character(0))
  if (is.null(ch99_data) || nrow(ch99_data) == 0) return(empty)
  required <- file.path(resource_dir, c('s201_quartz_products.csv',
    's201_quartz_exempt_countries.csv', 's201_quartz_rule_windows.csv'))
  if (!all(file.exists(required)))
    stop('Quartz determination resources missing: ', paste(basename(required[!file.exists(required)]), collapse = ', '))
  prods <- readr::read_csv(required[1], col_types = readr::cols(.default = readr::col_character()), show_col_types = FALSE)
  exempt <- readr::read_csv(required[2], col_types = readr::cols(.default = readr::col_character()), show_col_types = FALSE)
  windows <- readr::read_csv(required[3], col_types = readr::cols(.default = readr::col_character(), expected_rate = readr::col_double()), show_col_types = FALSE)
  if (!nrow(prods) || anyNA(prods$hts10) || any(!grepl('^[0-9]{10}$', prods$hts10)) ||
      anyDuplicated(prods$hts10) || !nrow(exempt) || anyNA(exempt$census_code) ||
      any(!grepl('^[0-9]{4}$', exempt$census_code))) stop('Invalid quartz product/country scope')
  codes <- unique(c(prods$ch99_code_in_quota, prods$ch99_code_over_quota))
  q <- ch99_data[ch99_data$ch99_code %in% codes, , drop = FALSE] %>% dplyr::distinct(ch99_code, rate)
  if (!nrow(q)) return(empty)  # Absent from this historical schedule.
  if (!setequal(q$ch99_code, codes) || anyDuplicated(q$ch99_code) ||
      any(!is.finite(q$rate)) || any(q$rate < 0))
    stop('Incomplete, conflicting or unparsed quartz quota tiers')
  # Preserve a future operative start when it falls inside this revision. The
  # caller supplies UNFILTERED headings; revision publication is not entry time.
  if (!is.null(effective_date)) {
    at <- as.Date(effective_date)
    windows <- windows[as.Date(substr(windows$operative_until, 1, 10)) > at, , drop = FALSE]
    # A state that runs into the next safeguard year (note 41(e) steps down each
    # August 15) lists that year's tiers too, each with its own operative dates.
    later <- windows[as.Date(substr(windows$operative_from, 1, 10)) > at &
                       as.Date(substr(windows$operative_from, 1, 10)) <= as.Date(valid_until %||% at), , drop = FALSE]
    if (nrow(windows)) {
      next_start <- min(windows$operative_from)
      windows <- windows[windows$operative_from == next_start, , drop = FALSE]
      later <- later[later$operative_from != next_start, , drop = FALSE]
    }
  } else {
    windows <- windows[windows$operative_from == min(windows$operative_from), , drop = FALSE]
    later <- windows[0, , drop = FALSE]
  }
  if (!nrow(windows) || !setequal(windows$ch99_code, codes) || anyDuplicated(windows$ch99_code) ||
      anyNA(windows) || any(windows$operative_from >= windows$operative_until) ||
      any(!grepl('^[a-f0-9]{64}$', windows$source_sha256)))
    stop('Quartz operative window or source evidence is missing/ambiguous')
  tiers <- dplyr::left_join(windows, q, by = 'ch99_code')
  if (any(abs(tiers$rate - tiers$expected_rate) > 1e-9))
    stop('Quartz heading rate conflicts with the verified operative annex')
  tiers <- tiers %>% dplyr::rename(statutory_rate = rate) %>% dplyr::select(-expected_rate)
  # The heading prints the first year's rate; a later year's is note 41(e)'s own.
  tiers <- dplyr::bind_rows(tiers, dplyr::rename(later, statutory_rate = expected_rate))
  candidates <- tidyr::crossing(hts10 = unique(prods$hts10), tiers)
  message('  Section 201 quartz: ', nrow(candidates), ' temporally bounded scope/quota candidates; aggregate rates unchanged')
  list(candidates = candidates, exempt_codes = unique(exempt$census_code))
}


#' Resolve the specific Chapter 99 code driving each authority rate
#'
#' For each row in `rates`, selects the best-fit 8-digit ch99_code per active
#' authority (232, 301, IEEPA reciprocal, IEEPA fentanyl, s122, s201) using the
#' revision's ch99_data plus extracted ieepa_rates and fentanyl_rates. Writes
#' results to columns: ch99_code_232, ch99_code_301, ch99_code_ieepa_recip,
#' ch99_code_ieepa_fent, ch99_code_s122, ch99_code_s201.
#'
#' Prefer the source recorded during applicability evaluation. A rate amount,
#' chapter prefix, broadest list, or arbitrary heading order cannot identify a
#' reporting provision. Ambiguous legacy projections retain NA.
#'
#' @param rates Rates tibble with hts10, country, rate_*, deriv_type and
#'   (optionally) deriv_ch99_code columns
#' @param ch99_data Parsed Chapter 99 data with ch99_code column
#' @param ieepa_rates IEEPA reciprocal rates tibble (or NULL)
#' @param fentanyl_rates IEEPA fentanyl rates tibble (or NULL)
#' @param deriv_products Derivative product CSV tibble (hts_prefix, ch99_code,
#'   derivative_type) used to derive the active derivative heading sets
#' @return rates with ch99_code_* columns added
resolve_ch99_codes <- function(rates, ch99_data,
                                ieepa_rates = NULL,
                                fentanyl_rates = NULL,
                                deriv_products = NULL) {
  # Initialize all ch99_code_* columns to NA
  rates <- rates %>%
    mutate(
      ch99_code_232 = NA_character_,
      ch99_code_301 = NA_character_,
      ch99_code_ieepa_recip = NA_character_,
      ch99_code_ieepa_fent = NA_character_,
      ch99_code_s122 = NA_character_,
      ch99_code_s201 = NA_character_,
      ch99_code_s301fl = NA_character_,
      ch99_code_s301br = NA_character_,
      ch99_code_s338 = NA_character_
    )

  if (is.null(ch99_data) || nrow(ch99_data) == 0 || !'ch99_code' %in% names(ch99_data)) {
    return(rates)
  }

  # Classify active ch99 codes by authority (unique set only)
  active_codes <- unique(ch99_data$ch99_code)
  active_codes <- active_codes[!is.na(active_codes)]
  if (length(active_codes) == 0) return(rates)
  code_authority <- vapply(active_codes, classify_authority, character(1))

  codes_232  <- active_codes[code_authority == 'section_232']
  codes_301  <- active_codes[code_authority == 'section_301']
  codes_s122 <- active_codes[code_authority == 'section_122']
  codes_s201 <- active_codes[code_authority == 'section_201']

  # ---- Section 232 ----
  if('rate_232' %in% names(rates)) {
    src <- if('ch99_src_232' %in% names(rates)) rates$ch99_src_232 else rep(NA_character_,nrow(rates))
    deriv <- if('deriv_ch99_code' %in% names(rates)) rates$deriv_ch99_code else rep(NA_character_,nrow(rates))
    src[!src %in% codes_232] <- NA_character_
    deriv[!deriv %in% codes_232] <- NA_character_
    # Distinct recorded candidates are not resolved by choosing the first one.
    conflict <- !is.na(src)&!is.na(deriv)&src!=deriv
    src <- coalesce(src,deriv);src[conflict] <- NA_character_
    if('s232_note16_status' %in% names(rates)) src[rates$s232_note16_status=='candidate_requires_legal_predicates'] <- NA_character_
    if('s232_legacy_status' %in% names(rates)) src[rates$s232_legacy_status=='candidate_requires_legal_predicates'] <- NA_character_
    rates$ch99_code_232 <- if_else(rates$rate_232>0,src,NA_character_)
    message('  Section 232 reporting codes: ',sum(rates$rate_232>0 & is.na(src),na.rm=TRUE),
      ' unresolved; rate/chapter/broadest-heading inference is disabled')
  }

  # ---- Section 301 ----
  # FORWARD attribution first: ch99_src_301 is recorded in 06_calculate_rates.R
  # at the moment the blanket rate is applied, from the s301_product_lists.csv
  # heading that supplied the winning rate — an observation, not a deduction.
  # Rows the forward source did not reach (e.g. a footnote-path rate above the
  # blanket) fall to the single-heading case or honest NA: sort(codes_301)[1]
  # asserted a specific List (1/2/3/4A carry different headings AND different
  # rates) purely by alphabetical order, which downstream cannot distinguish
  # from a real attribution.
  if ('rate_301' %in% names(rates) && length(codes_301) > 0) {
    .src301 <- if ('ch99_src_301' %in% names(rates)) {
      .s <- rates$ch99_src_301
      .s[!is.na(.s) & !.s %in% codes_301] <- NA_character_
      .s
    } else {
      rep(NA_character_, nrow(rates))
    }
    .c301 <- if (length(codes_301) == 1) codes_301 else NA_character_
    # An origin action's modeled rate is scaled by preference use, to 0 where all
    # of that trade claims CAFTA-DR. The unclaimed entry still owes the heading.
    .origin301 <- .src301 %in% names(S301_ORIGIN_ACTION_COUNTRIES) &
      if ('statutory_rate_301' %in% names(rates)) coalesce(rates$statutory_rate_301 > 0, FALSE) else FALSE
    rates$ch99_code_301 <- if_else(rates$rate_301 > 0 | .origin301,
                                   coalesce(.src301, .c301), NA_character_)
    .n_na_301 <- sum(rates$rate_301 > 0 & is.na(rates$ch99_code_301))
    .n_fwd_301 <- sum(rates$rate_301 > 0 & !is.na(.src301))
    message('  ch99_code_301: ', .n_fwd_301, ' rated rows attributed from the ',
            'recorded source; ', .n_na_301, ' left NA (',
            length(codes_301), ' §301 headings active)')
  }

  # ---- IEEPA reciprocal (country-specific) ----
  if('rate_ieepa_recip' %in% names(rates)) {
    src <- if('ch99_src_ieepa_recip' %in% names(rates)) rates$ch99_src_ieepa_recip else rep(NA_character_,nrow(rates))
    valid <- unique(c(active_codes,ieepa_rates$ch99_code)) # includes verified retroactive amendments
    src[!src %in% valid] <- NA_character_
    if(all(c('modeled_ieepa_reciprocal_rate','modeled_ieepa_country_eo_rate') %in% names(rates))) {
      multiple <- coalesce(rates$modeled_ieepa_reciprocal_rate>0 & rates$modeled_ieepa_country_eo_rate>0,FALSE)
      src[multiple] <- NA_character_ # one scalar cannot represent two independent reporting codes
    }
    rates$ch99_code_ieepa_recip <- if_else(rates$rate_ieepa_recip>0,src,NA_character_)
  }

  # ---- IEEPA fentanyl (country-specific) ----
  if ('rate_ieepa_fent' %in% names(rates)) {
    forward <- if('ch99_src_ieepa_fent' %in% names(rates)) rates$ch99_src_ieepa_fent else rep(NA_character_,nrow(rates))
    fent_map <- NULL
    if (!is.null(fentanyl_rates) && nrow(fentanyl_rates) > 0 &&
        all(c('ch99_code', 'census_code') %in% names(fentanyl_rates))) {
      has_entry_type <- 'entry_type' %in% names(fentanyl_rates)
      fent_map <- fentanyl_rates %>%
        { if (has_entry_type) filter(., entry_type == 'general') else . } %>%
        filter(!is.na(census_code), !is.na(ch99_code), !is.na(rate)) %>%
        group_by(census_code) %>%
        summarise(.fent_code = if(n_distinct(ch99_code)==1L) first(ch99_code) else NA_character_, .groups = 'drop') %>%
        rename(country = census_code)
    }
    if (!is.null(fent_map) && nrow(fent_map) > 0) {
      rates <- rates %>%
        left_join(fent_map, by = 'country') %>%
        mutate(
          ch99_code_ieepa_fent = if_else(rate_ieepa_fent > 0, coalesce(forward,.fent_code), NA_character_)
        ) %>%
        select(-.fent_code)
    }
  }

  # ---- Section 122 ----
  # Same rule as §301: one active heading is an answer, several is a guess.
  # §122 is non-discriminatory (a single blanket rate), so in practice the
  # revision publishes one heading and this resolves rather than blanking.
  if ('rate_s122' %in% names(rates) && length(codes_s122) > 0) {
    .c122 <- if (length(codes_s122) == 1) codes_s122 else NA_character_
    rates$ch99_code_s122 <- if_else(rates$rate_s122 > 0, .c122, NA_character_)
    if (is.na(.c122)) {
      message('  ch99_code_s122: ', sum(rates$rate_s122 > 0), ' rated rows left NA — ',
              length(codes_s122), ' §122 headings active and no recorded source')
    }
  }

  # ---- Section 201 ----
  # Projection of the heading recorded when the safeguard was applied. The
  # previous sort(codes_s201)[1] took the alphabetically first §201 heading in
  # the revision — 9903.41.05 in 2025_rev_20, which is Japanese leather — and
  # stamped it on every §201 row including solar. Rows whose covering heading is
  # unknown stay NA and are counted, rather than borrowing another programme's.
  if ('rate_section_201' %in% names(rates)) {
    .s201_src <- if ('ch99_src_s201' %in% names(rates)) {
      rates$ch99_src_s201
    } else {
      rep(NA_character_, nrow(rates))
    }
    .s201_src[!is.na(.s201_src) & !.s201_src %in% codes_s201] <- NA_character_
    rates$ch99_code_s201 <- if_else(rates$rate_section_201 > 0,
                                    .s201_src, NA_character_)
    .n_s201_missing <- sum(rates$rate_section_201 > 0 & is.na(rates$ch99_code_s201))
    if (.n_s201_missing > 0) {
      message('  ch99_code_s201: ', .n_s201_missing,
              ' rated §201 rows have no recorded covering heading (left NA)')
    }
  }

  # ---- 2026 country-scoped authorities: §301 forced labor / Brazil / §338 ----
  # Each active heading in these regimes is scoped to specific origin(s) by the
  # parse (note 52 assigns one heading per economy; note 50 = Brazil;
  # 9903.03.12-.14 = Canada), so the covering heading is derivable as a
  # country -> heading map from ch99_data itself. No rate matching involved.
  if ('countries' %in% names(ch99_data)) {
    .country_heading_map <- function(codes_regex) {
      m <- ch99_data[grepl(codes_regex, ch99_data$ch99_code) &
                       !is.na(ch99_data$rate), c('ch99_code', 'countries')]
      if (nrow(m) == 0) return(NULL)
      m <- tidyr::unnest(m, countries)
      if (nrow(m) == 0) return(NULL)
      m %>%
        dplyr::mutate(country = as.character(countries)) %>%
        dplyr::group_by(country) %>%
        # A country under two headings of the same regime would be a parse
        # anomaly; min() keeps the pick deterministic if it ever happens.
        dplyr::summarise(.code = min(ch99_code), .groups = 'drop')
    }
    .apply_country_map <- function(rates, rate_col, code_col, codes_regex,
                                   src_col = NULL) {
      if (!rate_col %in% names(rates)) return(rates)
      map <- .country_heading_map(codes_regex)
      if (is.null(map)) return(rates)
      idx <- match(rates$country, map$country)
      rated <- !is.na(rates[[rate_col]]) & rates[[rate_col]] > 0
      # Forward source first (a per-product heading recorded at application,
      # e.g. ch99_src_s338 for note 51(b)'s three product lists); the
      # origin-scoped map is the fallback for rows without one.
      fwd <- if (!is.null(src_col) && src_col %in% names(rates)) {
        .s <- rates[[src_col]]
        .s[!is.na(.s) & !grepl(codes_regex, .s)] <- NA_character_
        .s
      } else rep(NA_character_, nrow(rates))
      rates[[code_col]] <- dplyr::if_else(
        rated, dplyr::coalesce(fwd, ifelse(is.na(idx), NA_character_, map$.code[idx])),
        NA_character_)
      n_rated <- sum(rates[[rate_col]] > 0, na.rm = TRUE)
      n_attr  <- sum(!is.na(rates[[code_col]]))
      if (n_rated > 0) {
        message('  ', code_col, ': ', n_attr, ' of ', n_rated,
                ' rated rows attributed by origin-scoped heading')
      }
      rates
    }
    rates <- .apply_country_map(rates, 'rate_s301fl', 'ch99_code_s301fl',
                                '^9903\\.05\\.([2-7][0-9]|8[0-4])$')
    rates <- .apply_country_map(rates, 'rate_s301br', 'ch99_code_s301br',
                                '^9903\\.05\\.01$')
    rates <- .apply_country_map(rates, 'rate_s338', 'ch99_code_s338',
                                '^9903\\.03\\.1[2-9]$', src_col = 'ch99_src_s338')
  }

  rates
}


#' Check if HTS code is a valid 10-digit product code
#'
#' @param hts_code HTS code (with or without dots)
#' @return Logical
is_valid_hts10 <- function(hts_code) {
  if (is.null(hts_code) || is.na(hts_code) || hts_code == '') {
    return(FALSE)
  }

  clean <- gsub('\\.', '', hts_code)
  nchar(clean) == 10 && grepl('^[0-9]+$', clean)
}


# =============================================================================
# Blanket Tariff Expansion Helper
# =============================================================================

#' Add product-country pairs not yet in rates for a blanket tariff
#'
#' Common pattern used by fentanyl, 232 derivatives, and other blanket tariffs:
#' expand covered products x applicable countries, anti-join against existing
#' rows in rates, assign the blanket rate, and bind to rates.
#'
#' @param rates Current rates tibble
#' @param products Product data with hts10, base_rate columns
#' @param covered_hts10 Character vector of HTS10 codes subject to this tariff
#' @param country_rates Tibble with 'country' and 'blanket_rate' columns
#' @param rate_col Name of the rate column to set (e.g., 'rate_ieepa_fent')
#' @param label Description for log message (e.g., 'fentanyl-only duties')
#' @return Updated rates tibble with new pairs added
add_blanket_pairs <- function(rates, products, covered_hts10, country_rates,
                              rate_col, label) {
  applicable <- country_rates %>% filter(blanket_rate > 0) %>% pull(country)
  if (length(applicable) == 0 || length(covered_hts10) == 0) return(rates)

  existing <- rates %>%
    filter(hts10 %in% covered_hts10, country %in% applicable) %>%
    select(hts10, country)

  new_pairs <- products %>%
    filter(hts10 %in% covered_hts10) %>%
    select(hts10, base_rate) %>%
    mutate(base_rate = coalesce(base_rate, 0)) %>%
    tidyr::expand_grid(country = applicable) %>%
    anti_join(existing, by = c('hts10', 'country')) %>%
    left_join(country_rates, by = 'country') %>%
    # Zero-fill from the single source of truth: a hardcoded list here silently
    # left any newly added authority column as NA on blanket-added pairs.
    zero_fill_authority_rates()

  new_pairs[[rate_col]] <- new_pairs$blanket_rate
  new_pairs <- new_pairs %>%
    filter(blanket_rate > 0) %>%
    select(-blanket_rate)

  if (nrow(new_pairs) > 0) {
    message('  Adding ', nrow(new_pairs), ' product-country pairs for ', label)
    rates <- bind_rows(rates, new_pairs)
  }

  return(rates)
}


# =============================================================================
# Chapter 99 Source Registry
# =============================================================================

#' Load the Chapter 99 program/source registry
#'
#' Reviewed config mapping every program family to its legal sources (Federal
#' Register, CBP CSMS, FAQs, quota bulletins) plus the rule-object field list
#' and sweep algorithm. Drives: (i) QC expected program families per revision
#' era, (ii) citation URLs in the rules emit, (iii) the coverage roadmap.
#' See config/ch99_source_registry.yaml (source: SAIL legal review 2026-06-11).
#'
#' @param path Path to ch99_source_registry.yaml
#' @return Parsed registry list, or NULL if missing
load_ch99_source_registry <- function(path = here('config', 'ch99_source_registry.yaml')) {
  if (!file.exists(path)) {
    message('  Chapter 99 source registry not found: ', path)
    return(NULL)
  }
  yaml::read_yaml(path)
}


# =============================================================================
# Section 232 Derivative Products
# =============================================================================

#' Load Section 232 derivative product list
#'
#' Reads the derivative product CSV containing both aluminum derivatives
#' (outside ch76, covered by 9903.85.04/.07/.08, US Note 19) and steel
#' derivatives (outside ch72-73, covered by 9903.81.89-93, US Note 16).
#' Steel derivatives added via Section 232 Inclusions Process (FR 2025-15819).
#' Cannot be extracted from HTS JSON.
#'
#' @param path Path to s232_derivative_products.csv
#' @param effective_date Optional date to filter entries by effective_date column.
#'   Only entries with effective_date <= this date (or blank) are returned.
#' @return Tibble with hts_prefix, ch99_code, derivative_type, effective_date; or NULL if missing
load_232_derivative_products <- function(path = here('resources', 's232_derivative_products.csv'),
                                         effective_date = NULL) {
  if (!file.exists(path)) {
    message('  232 derivative products file not found: ', path)
    return(NULL)
  }

  products <- read_csv(path, col_types = cols(
    hts_prefix = col_character(),
    ch99_code = col_character(),
    derivative_type = col_character(),
    effective_date = col_date(format = '')
  ))

  # Filter by effective_date if provided
  if (!is.null(effective_date) && 'effective_date' %in% names(products)) {
    n_before <- nrow(products)
    products <- products %>%
      filter(is.na(effective_date) | effective_date <= !!effective_date)
    n_filtered <- n_before - nrow(products)
    if (n_filtered > 0) {
      message('  Filtered out ', n_filtered, ' derivative entries not yet effective at ', effective_date)
    }
  }

  message('  Loaded ', nrow(products), ' Section 232 derivative product prefixes')
  return(products)
}


#' Resolve a SINGLE country name captured from Chapter 99 heading text
#'
#' Deliberately separate from extract_country_names(), which scans free text for
#' ALL country substrings (used for "except products of A, B, C" exemption lists).
#' Substring-scanning 240 census names would produce false hits — "Niger" inside
#' "Nigeria", "India" inside "British Indian Ocean Territory" — so a captured
#' single name gets exact/aliased resolution instead.
#'
#' Backed by resources/census_codes.csv (all 240 origins) rather than a hardcoded
#' map, so new economies resolve without a code change. Returns CENSUS codes;
#' check_country_applies() accepts either census or ISO.
#'
#' @param name Character scalar, e.g. "Kazakhstan", "the Philippines", "Türkiye"
#' @return Character vector of census codes (length 0 if unresolvable)
resolve_country_name <- function(name) {
  if (is.null(name) || length(name) == 0 || is.na(name) || !nzchar(trimws(name))) {
    return(character(0))
  }

  # Try the WHOLE phrase first. This must precede any splitting, because " and "
  # is part of many country names — "Bosnia and Herzegovina", "Trinidad and
  # Tobago", "Antigua and Barbuda", "Saint Kitts and Nevis". Splitting first
  # would shred them into unresolvable fragments.
  whole <- .resolve_one_country(name)
  if (length(whole) > 0) return(whole)

  # Chapter 99 rate lines routinely name two origins on one heading, e.g.
  # "articles the product of Cameroon or the Democratic Republic of the Congo".
  # Only " or " (and commas) separate distinct origins in this corpus; " and " is
  # deliberately NOT a separator, per the names above.
  protected <- .protect_qualified_country_names(name)
  parts <- unlist(strsplit(protected$text, '\\s+or\\s+|,\\s*', perl = TRUE))
  parts <- protected$restore(parts)
  parts <- trimws(parts)
  parts <- parts[nzchar(parts)]
  if (length(parts) <= 1) return(character(0))

  out <- character(0)
  for (part in parts) {
    codes <- .resolve_one_country(part)
    # Fail CLOSED on a partial resolution: silently applying a two-origin duty
    # to only one origin is a wrong number that looks right. Returning nothing
    # makes parse_countries() report 'unknown', which the Ch99 completeness gate
    # surfaces when the heading carries a rate.
    if (length(codes) == 0) return(character(0))
    out <- c(out, codes)
  }
  unique(out)
}


# Resolve one country name to census code(s). 'European Union' expands to EU27.
.resolve_one_country <- function(name) {
  lookup <- .census_name_lookup()
  qualified <- .qualified_country_names()
  identity <- match(normalize_country_name(name),normalize_country_name(qualified$qualified_name))
  if (!is.na(identity)) name <- qualified$canonical_name[identity]
  norm <- normalize_country_name(name)
  if (!nzchar(norm)) return(character(0))
  # A split part can retain the article, e.g. "Cameroon or THE Democratic
  # Republic of the Congo" -> "the democratic republic of the congo".
  norm <- sub('^the\\s+', '', norm)
  if (!nzchar(norm)) return(character(0))

  # The EU is named as a bloc on several reciprocal headings.
  if (norm %in% c('european union', 'eu', 'member state of the european union',
                  'a member state of the european union')) {
    eu <- tryCatch(load_policy_params()$EU27_CODES, error = function(e) NULL)
    return(if (length(eu) > 0) as.character(eu) else character(0))
  }

  # HTS spellings that differ from the Census list. normalize_country_name()
  # strips non-ASCII and punctuation, so accented/apostrophised names arrive
  # mangled: "Côte d'Ivoire" -> "cte divoire", "Türkiye" -> "trkiye".
  aliases <- c(
    'trkiye'                          = 'turkey',
    'turkiye'                         = 'turkey',
    'cte divoire'                     = 'cote divoire',
    'cte divoire'                     = 'cote divoire',
    'ivory coast'                     = 'cote divoire',
    'south korea'                     = 'south korea republic of korea',
    'republic of korea'               = 'south korea republic of korea',
    'north korea'                     = 'north korea democratic peoples republic of korea',
    'russian federation'              = 'russia',
    'uk'                              = 'united kingdom',
    # Official long forms as they appear in HTSUS General Note 3(b). "Republic
    # of Belarus" silently failed to resolve, which would have dropped a
    # Column 2 origin from the non-NTR list entirely. These are listed
    # explicitly rather than stripping "Republic of" generically, because
    # "Democratic People's Republic of Korea" would then collapse to "Korea"
    # and resolve to SOUTH Korea.
    'republic of belarus'             = 'belarus',
    'republic of cuba'                = 'cuba',
    'democratic peoples republic of korea' =
      'north korea democratic peoples republic of korea',
    'korea north'                     = 'north korea democratic peoples republic of korea',
    'korea south'                     = 'south korea republic of korea',
    'myanmar'                         = 'burma myanmar',
    'myanmar burma'                   = 'burma myanmar',
    'burma'                           = 'burma myanmar',
    'democratic republic of the congo' = 'congo democratic republic of the congo',
    'republic of the congo'           = 'congo republic of the congo',
    'czechia'                         = 'czech republic',
    'cabo verde'                      = 'cape verde',
    'east timor'                      = 'timorleste'
  )
  if (norm %in% names(aliases)) norm <- unname(aliases[norm])

  hit <- lookup$code[match(norm, lookup$norm_name)]
  if (!is.na(hit)) return(hit)

  # Census names often carry a parenthetical gloss that the HTS omits, e.g.
  # "Falkland Islands (Islas Malvinas)", "Syria (Syrian Arab Republic)". A single
  # unambiguous prefix match resolves those; ambiguity fails closed.
  cand <- lookup$code[startsWith(lookup$norm_name, norm)]
  if (length(cand) == 1) return(cand)

  character(0)
}


# Cached normalized Census name -> code lookup (240 origins).
# Qualified jurisdiction names are identities, not lists. Resolve them before
# applying the comma/or grammar. The registry is shared by extraction and exact
# resolution; it contains evidence-backed names rather than tariff exceptions.
.qualified_country_names_cache <- NULL
.qualified_country_names <- function() {
  if (!is.null(.qualified_country_names_cache)) return(.qualified_country_names_cache)
  tbl <- read.csv(here::here('resources/country_qualified_names.csv'),colClasses='character',check.names=FALSE)
  census <- read.csv(here::here('resources/census_codes.csv'),colClasses='character')
  if (!all(c('qualified_name','canonical_name','source_url','source_locator') %in% names(tbl)) ||
      anyNA(tbl) || any(!nzchar(as.matrix(tbl))) ||
      anyDuplicated(normalize_country_name(tbl$qualified_name)) ||
      any(!tbl$canonical_name %in% census$Name)) stop('Invalid sourced qualified-country identity registry')
  .qualified_country_names_cache <<- tbl
  tbl
}

.protect_qualified_country_names <- function(text) {
  tbl <- .qualified_country_names()
  tokens <- paste0('QUALIFIEDCOUNTRYIDENTITY',seq_len(nrow(tbl)),'TOKEN')
  for (i in seq_len(nrow(tbl))) {
    # Whitespace around the printed comma is typographic, not another origin.
    words <- trimws(strsplit(tbl$qualified_name[i],',',fixed=TRUE)[[1]])
    pattern <- paste(stringr::str_escape(words),collapse='\\s*,\\s*')
    pattern <- paste0('(?<![[:alnum:]_])',pattern,'(?![[:alnum:]_])')
    text <- stringr::str_replace_all(text,stringr::regex(pattern,ignore_case=TRUE),tokens[i])
  }
  restore <- function(parts) {
    for (i in seq_along(tokens)) parts <- stringr::str_replace_all(parts,stringr::fixed(tokens[i]),tbl$canonical_name[i])
    parts
  }
  list(text=text,restore=restore)
}

.census_name_lookup_cache <- NULL
.census_name_lookup <- function() {
  if (!is.null(.census_name_lookup_cache)) return(.census_name_lookup_cache)
  path <- here('resources', 'census_codes.csv')
  if (!file.exists(path)) {
    return(tibble(norm_name = character(0), code = character(0)))
  }
  tbl <- read_csv(path, col_types = cols(Code = col_character(),
                                         Name = col_character())) %>%
    transmute(norm_name = normalize_country_name(Name), code = Code) %>%
    filter(nzchar(norm_name)) %>%
    distinct(norm_name, .keep_all = TRUE)
  # Fold in the curated GN-name aliases already maintained in the repo.
  apath <- here('resources', 'country_name_aliases.csv')
  if (file.exists(apath)) {
    al <- read_csv(apath, col_types = cols(.default = col_character())) %>%
      transmute(norm_name = normalize_country_name(gn_name), code = census_code) %>%
      filter(nzchar(norm_name))
    tbl <- bind_rows(tbl, al) %>% distinct(norm_name, .keep_all = TRUE)
  }
  .census_name_lookup_cache <<- tbl
  tbl
}


#' Resolve per-country Section 301 forced-labor tier rates
#'
#' USTR imposed four distinct tiers (91 FR 47318). Two are FLAT additional ad
#' valorem rates; the other two are TOTAL-DUTY CAPS, where the additional duty is
#' whatever brings the total to the cap — max(0, cap - base_rate), the same shape
#' as the annex_3 floor. Conflating them would overcharge every capped economy by
#' its MFN rate.
#'
#' @param countries Character vector of census country codes
#' @param fl_cfg policy_params$SECTION_301_FORCED_LABOR
#' @return Tibble with country, fl_rate, fl_is_cap
s301fl_country_tiers <- function(countries, fl_cfg) {
  empty <- tibble(country = character(0), fl_rate = numeric(0), fl_is_cap = logical(0))
  if (is.null(fl_cfg)) return(empty)

  r10  <- as.numeric(fl_cfg$rate_10  %||% 0.10)
  r125 <- as.numeric(fl_cfg$rate_12_5 %||% 0.125)

  tiers <- bind_rows(
    tibble(country = as.character(fl_cfg$tier_10pct         %||% character(0)),
           fl_rate = r10,  fl_is_cap = FALSE),
    tibble(country = as.character(fl_cfg$tier_10pct_net_mfn %||% character(0)),
           fl_rate = r10,  fl_is_cap = TRUE),
    tibble(country = as.character(fl_cfg$tier_12_5pct       %||% character(0)),
           fl_rate = r125, fl_is_cap = FALSE),
    tibble(country = as.character(fl_cfg$tier_12_5pct_net_mfn %||% character(0)),
           fl_rate = r125, fl_is_cap = TRUE)
  )
  if (nrow(tiers) == 0) return(empty)

  # A country in two tiers is a config defect — the notice assigns exactly one.
  dup <- tiers$country[duplicated(tiers$country)]
  if (length(dup) > 0) {
    stop('s301fl_country_tiers: conflicting country tiers: ',
         paste(unique(dup), collapse = ', '))
  }

  tiers %>% filter(country %in% countries)
}


#' Load and normalize the Section 301 forced-labor exemption annexes
#'
#' Annex I (common) conditions: full/ex = unconditional; aircraft/pharma =
#' USE-conditional (share-scaled by the caller). Annex II (per-country)
#' conditions: full = unconditional; fta = preference-conditional. The `countries`
#' column of Annex II is `;`-separated (e.g. the 27 EU census origins, or the six
#' CAFTA-DR origins on one row), so it is exploded to one row per country.
#'
#' @param fl_cfg policy_params$SECTION_301_FORCED_LABOR
#' @return list(common = tibble(hts8, condition), country = tibble(country, hts8, condition))
load_s301fl_exemptions <- function(fl_cfg) {
  out <- list(common = tibble(hts8 = character(0), condition = character(0)),
              country = tibble(country = character(0), hts8 = character(0),
                               condition = character(0)))
  if (is.null(fl_cfg)) return(out)

  cpath <- fl_cfg$common_exemptions
  if (!is.null(cpath)) {
    cpath <- if (file.exists(cpath)) cpath else here(cpath)
    if (file.exists(cpath)) {
      out$common <- read_csv(cpath, col_types = cols(.default = col_character())) %>%
        transmute(hts8 = hts_code,
                  condition = condition) %>%
        distinct()
    } else {
      stop('s301fl common exemption source missing: ', cpath)
    }
  }

  kpath <- fl_cfg$country_exemptions
  if (!is.null(kpath)) {
    kpath <- if (file.exists(kpath)) kpath else here(kpath)
    if (file.exists(kpath)) {
      out$country <- read_csv(kpath, col_types = cols(.default = col_character())) %>%
        mutate(country = strsplit(countries, ';')) %>%
        tidyr::unnest(country) %>%
        transmute(country = trimws(country), hts8 = hts_code,
                  condition = condition) %>%
        distinct()
    } else {
      stop('s301fl country exemption source missing: ', kpath)
    }
  }

  out
}


#' Per-HTS10 Section 122 exempt share, honoring the GN 6 USE condition
#'
#' Port of upstream cf0a709b. U.S. note 2(aa) partitions the §122 exempt list into
#' two legally different groups, which the engine used to treat identically:
#'   (aa)(ii), heading 9903.03.03 — unconditional product scope.
#'   (aa)(iii), heading 9903.03.04 — named articles or specified religious use,
#'     not every shipment under the associated HTS8. CSMS 67844987 lists the
#'     eleven article descriptions; those conditions survive in the resource.
#'   (aa)(iv), heading 9903.03.05 — 541 hts8 covering civil aircraft, engines,
#'     parts and simulators "that otherwise meet the criteria of general note 6".
#'     That is a USE test, not a product test. Applying it full-line exempts a
#'     consumer loudspeaker under 8518.30.20 or an industrial engine part under
#'     8412.90.90 that owes the full 10%. Upstream sized the resulting
#'     understatement at ~$800M/month.
#'
#' Resolution for the conditional group, in order: the MEASURED per-HTS10 exempt
#' share (resources/s122_aircraft_utilization.csv — realized-rate classification
#' from customs data, not a calibrated placeholder); else the HS2 mean of the
#' measured shares; else full exemption, which is the prior behavior and the
#' generous reading when no utilization evidence exists.
#'
#' @param hts10 Character vector of HTS10 codes
#' @param exempt_path Path to s122_exempt_products.csv
#' @param util_path Path to s122_aircraft_utilization.csv
#' @return Numeric vector of exempt shares in [0, 1]; 0 = not exempt at all
s122_exempt_share <- function(hts10,
                              exempt_path = here('resources', 's122_exempt_products.csv'),
                              util_path = here('resources', 's122_aircraft_utilization.csv'),
                              statutory = FALSE, exemptions = NULL) {
  n <- length(hts10)
  if (n == 0) return(numeric(0))
  if(!exists('s122_scope_rows',mode='function')) source(here::here('src/section122_revision.R'))
  if(is.null(exemptions)) {
    if (!file.exists(exempt_path)) stop('Section 122 exemption source missing: ', exempt_path)
    exemptions <- suppressWarnings(read_csv(exempt_path, col_types = cols(.default = col_character())))
  }
  ex <- s122_scope_rows(exemptions)
  # Legacy aggregate artifacts retain their historical interpretation, but may
  # never certify a shipment exemption without the condition column.
  if (!'condition' %in% names(ex)) {
    if (statutory) stop('Section 122 shipment exemption conditions missing')
    ex$condition <- 'none'
  }
  if (anyNA(ex$condition) || any(!ex$condition %in% c('none', 'gn6_civil_aircraft', 'article_description', 'chapter98_adjusted_value', 'chapter98_claim')))
    stop('Section 122 exemption source has unknown conditions')

  hts8 <- substr(hts10, 1, 8)
  matches <- s122_match_exemptions(hts10,ex)
  uncond <- matches$hts10[matches$condition == 'none']
  gn6 <- matches$hts10[matches$condition == 'gn6_civil_aircraft']

  share <- rep(0, n)
  share[hts10 %in% uncond] <- 1

  # CSMS 67844987 / note 2(aa)(iv): the use condition must be established for
  # a shipment. Only the model consumes measured or fallback utilization.
  if (statutory) return(share)

  # Explicit legacy modeling assumption, not a legal determination: preserve
  # the aggregate series' prior full exemption for the eleven description-
  # limited lines and prior Chapter 98 treatment until separately reconciled.
  # CBP CSMS 67844987 requires adjusted values for specified Chapter 98 entries;
  # the model's prior full exemption is not a legal assertion. modeled_s122_exempt_share
  # exposes the assumption; statutory duty remains unclaimed and unblended.
  share[hts10 %in% matches$hts10[matches$condition %in% c('article_description', 'chapter98_adjusted_value', 'chapter98_claim')]] <- 1

  # Preserve the model's historic full Chapter 98 share; it is not a claim.
  share[startsWith(hts10,'98') & hts10 %in% matches$hts10] <- 1
  is_gn6 <- hts10 %in% gn6 & share == 0
  if (any(is_gn6)) {
    gn6_share <- rep(1, n)                       # final fallback: full exemption
    if (file.exists(util_path)) {
      u <- suppressWarnings(read_csv(util_path, col_types = cols(
        hts10 = col_character(), exempt_share = col_double(), .default = col_guess())))
      u <- u %>% mutate(exempt_share = pmin(1, pmax(0, exempt_share)))
      measured <- setNames(u$exempt_share, u$hts10)
      hit <- measured[hts10]
      # HS2 mean of the measured set for lines with no measurement of their own.
      hs2_mean <- u %>%
        mutate(hs2 = substr(hts10, 1, 2)) %>%
        group_by(hs2) %>% summarise(m = mean(exempt_share), .groups = 'drop')
      hs2_hit <- setNames(hs2_mean$m, hs2_mean$hs2)[substr(hts10, 1, 2)]
      gn6_share <- dplyr::coalesce(unname(hit), unname(hs2_hit), 1)
    }
    share[is_gn6] <- gn6_share[is_gn6]
  }
  pmin(1, pmax(0, share))
}


#' Does a revision's validity interval reach a policy activation date?
#'
#' A duty whose effective date falls strictly INSIDE a revision interval (§301
#' Brazil: 2026-07-22 vs rev_12 published 2026-07-21) or after the last published
#' revision (§338 Canada: 2026-08-22) must still be COMPUTED for the enclosing
#' revision, so the activation gate can then expose it only from its effective
#' date onward. Computing it only when `revision effective_date >= activation`
#' would delay the duty to the next revision — days or weeks late.
#'
#' @param revision_id This revision's id
#' @param effective_date This revision's effective date
#' @param activation_date The policy's legal effective date
#' @param rev_dates Optional pre-loaded revision_dates (avoids a reload)
#' @return TRUE if this revision's interval covers activation_date
revision_interval_covers <- function(revision_id, effective_date, activation_date,
                                     rev_dates = NULL) {
  eff <- as.Date(effective_date)
  act <- as.Date(activation_date)
  if (is.na(eff) || is.na(act)) return(FALSE)
  if (eff >= act) return(TRUE)          # revision starts on/after the activation

  rd <- rev_dates
  if (is.null(rd)) {
    rd <- tryCatch(suppressMessages(load_revision_dates()), error = function(e) NULL)
  }
  if (is.null(rd) || !all(c('revision', 'effective_date') %in% names(rd))) return(FALSE)

  rd <- rd %>% arrange(effective_date)
  i <- match(revision_id, rd$revision)
  if (is.na(i)) return(FALSE)
  # Interval runs to the day before the next revision; the last one runs open-ended.
  end <- if (i < nrow(rd)) as.Date(rd$effective_date[i + 1]) - 1 else as.Date('9999-12-31')
  act <= end
}


#' Per-row mask: is this product-country subject to Section 232?
#'
#' Several 2026 authorities carve out §232-covered articles ENTIRELY rather than
#' splitting by metal content:
#'   - §301 Brazil, note 50(a)(vi) / heading 9903.05.07
#'   - §338 Canada, Proclamation 11047 para. 2 ("shall not apply to articles
#'     subject to duties pursuant to section 232")
#' Both need the same test, so it lives here once.
#'
#' A product is in §232 scope if it carries a statutory §232 rate, or sits in an
#' IN-SCOPE annex tier. Annex II is deliberately excluded: the April 2026
#' proclamation REMOVED those products from §232 entirely, so they are not
#' "subject to" §232 and the carve-out must not shield them. Heading programs
#' (autos, copper, wood, MHD, semiconductors) are covered by the statutory-rate
#' clause whenever their program is active.
#'
#' @param rates Rates tibble (needs statutory_rate_232 and/or s232_annex)
#' @return Logical vector, length nrow(rates)
s232_scope_mask <- function(rates) {
  n <- nrow(rates)
  if (n == 0) return(logical(0))
  mask <- rep(FALSE, n)
  if ('statutory_rate_232' %in% names(rates)) {
    mask <- mask | coalesce(rates$statutory_rate_232 > 0, FALSE)
  }
  if ('rate_232' %in% names(rates)) {
    mask <- mask | coalesce(rates$rate_232 > 0, FALSE)
  }
  # A country floor (15% including column 1) adds nothing where column 1 already
  # reaches it; the article is still one a §232 heading covers.
  if ('floor_rate_232' %in% names(rates)) mask <- mask | !is.na(rates$floor_rate_232)
  if ('s232_annex' %in% names(rates)) {
    mask <- mask | coalesce(rates$s232_annex %in%
                              c('annex_1a', 'annex_1b', 'annex_1c', 'annex_3'), FALSE)
  }
  mask
}


#' Load action-specific Section 338 coverage and apply dated annex amendments.
#' HTS8 provisions remain prefixes; HTS10 provisions remain exact. A deletion
#' must reconcile with the previous version, or the build stops for review.
load_s338_actions <- function(cfg, effective_date) {
  if(!exists('load_s338_source',mode='function')) source(here('src/section338_revision.R'))
  evidence <- load_s338_source()
  read_source <- function(path) {
    if (is.null(path)) stop('section_338 source path missing')
    path <- if (file.exists(path)) path else here(path)
    if (!file.exists(path)) stop('section_338 source missing: ', path)
    read_csv(path, col_types = cols(.default = col_character()), show_col_types = FALSE)
  }
  rows <- read_source(cfg$products_file)
  col <- intersect(c('hts_code', 'hts8'), names(rows))[1]
  if (is.na(col) || !all(c('program', 'ch99_heading') %in% names(rows)) || !nrow(rows))
    stop('section_338 coverage source has incomplete fields')
  rows <- rows %>% transmute(hts_code = .data[[col]], program, ch99_heading,
                            s232_exempt = TRUE)
  if (any(!grepl('^([0-9]{8}|[0-9]{10})$', rows$hts_code)))
    stop('section_338 invalid product precision')
  original <- bind_rows(lapply(evidence$actions,function(a) tibble(
    hts_code=unlist(a$products),program=a$program,ch99_heading=a$heading,s232_exempt=TRUE)))
  key <- function(x) sort(paste(x$program,x$ch99_heading,x$hts_code))
  if(!identical(key(rows),key(original))) stop('section_338 coverage projection disagrees with original annex')
  if(!identical(as.character(cfg$effective_at),evidence$actions[[1]]$from_) ||
     !identical(as.character(cfg$effective_date),substr(evidence$actions[[1]]$from_,1,10)) ||
     any(vapply(evidence$actions,function(a) abs(a$rate-as.numeric(cfg$rate))>1e-10,logical(1))))
    stop('section_338 configured commencement/rate disagrees with original source')
  rows <- original
  if(is.null(cfg$amendments_file)) stop('section_338 amendment source path missing')
  gn6<-read_source(cfg$gn6_exempt_products)
  if(!'hts8' %in% names(gn6)||!setequal(gn6$hts8,unlist(evidence$aircraft$products)))
    stop('section_338 aircraft projection disagrees with original annex')
  if (!is.null(cfg$amendments_file)) {
    path <- cfg$amendments_file
    path <- if (file.exists(path)) path else here(path)
    if (!file.exists(path)) stop('section_338 amendment source missing')
    amendments <- jsonlite::fromJSON(path, simplifyVector = FALSE)
    if(!setequal(vapply(amendments,`[[`,character(1),'id'),vapply(evidence$amendments,`[[`,character(1),'id')))
      stop('section_338 missing original-source amendment')
    for(a in amendments) {
      expected<-Filter(function(e) identical(e$id,a$id),evidence$amendments)[[1]]
      if(!identical(a$program,expected$program)||!identical(a$effective_at,expected$effective_at)||
         !identical(a$s232_exempt,expected$s232_exempt)||
         !setequal(unlist(a$delete),unlist(expected$delete))||!setequal(unlist(a$insert),unlist(expected$insert)))
        stop('section_338 amendment projection disagrees with original annex: ',a$id)
    }
    dates <- vapply(amendments, function(a) a$effective_at, character(1))
    if(anyDuplicated(vapply(amendments,function(a) paste(a$program,a$effective_at),character(1))))
      stop('section_338 conflicting amendments at the same legal instant')
    for (a in amendments[order(dates,vapply(amendments,`[[`,character(1),'id'))]) {
      if (as.Date(substr(a$effective_at, 1, 10)) > as.Date(effective_date)) next
      primary <- a$source_path
      if(is.null(primary)||!file.exists(here(primary))||is.null(a$sha256)||
          !identical(digest::digest(file=here(primary),algo='sha256'),a$sha256))
        stop('section_338 amendment primary-source hash mismatch: ',a$id)
      scope <- rows$program == a$program
      remove <- unlist(a$delete)
      if (!all(remove %in% rows$hts_code[scope]))
        stop('section_338 amendment does not reconcile: ', a$id)
      heading <- unique(rows$ch99_heading[scope])
      if (length(heading) != 1) stop('section_338 ambiguous action heading: ', a$id)
      rows <- rows[!(scope & rows$hts_code %in% remove), ]
      rows <- bind_rows(rows, tibble(hts_code = unlist(a$insert),
        program = a$program, ch99_heading = heading, s232_exempt = a$s232_exempt))
      rows$s232_exempt[rows$program == a$program] <- a$s232_exempt
    }
  }
  distinct(rows)
}

#' Action-level calculation for aggregate snapshots. Shipment interpretation of
#' use/content conditions belongs to the declarative evaluator. This adapter
#' preserves the existing aggregate GN6 assumption and exposes the unclaimed
#' statutory branch separately. Sources: Proclamations 11046-11048; 11056
#' (2026-17294) para. 1; 2026-18838/18839 para. 1 and Annex II.
compute_s338_components <- function(rates, cfg, effective_date, statutory = FALSE) {
  n <- nrow(rates)
  empty <- list(rate = rep(0, n), reporting_codes = rep(NA_character_, n), actions = list())
  if (!n || is.null(cfg) || as.Date(effective_date) < as.Date(cfg$effective_date)) return(empty)
  rate <- as.numeric(cfg$rate)
  if (length(rate) != 1 || is.na(rate) || rate <= 0 || rate > 0.50 + 1e-9)
    stop('section_338 invalid action rate (19 U.S.C. 1338 ceiling)')
  rows <- load_s338_actions(cfg, effective_date)
  match_products <- function(codes) {
    substr(rates$hts10, 1, 8) %in% codes[nchar(codes) == 8] |
      rates$hts10 %in% codes[nchar(codes) == 10]
  }
  gn6 <- rep(FALSE, n)
  if (!statutory) {
    path <- cfg$gn6_exempt_products
    if (is.null(path)) stop('section_338 GN6 source missing')
    path <- if (file.exists(path)) path else here(path)
    if (!file.exists(path)) stop('section_338 GN6 source missing')
    products <- read_csv(path, col_types = cols(.default = col_character()), show_col_types = FALSE)
    col <- intersect(c('hts_code', 'hts8', 'hts_prefix'), names(products))[1]
    if (is.na(col)) stop('section_338 GN6 source has no product codes')
    gn6 <- match_products(setdiff(products[[col]], unlist(cfg$unmanned_aircraft_hts8)))
  }
  section232 <- s232_scope_mask(rates)
  out <- empty
  for (action in sort(unique(rows$program))) {
    products <- rows[rows$program == action, ]
    excluded <- unique(products$s232_exempt)
    heading <- unique(products$ch99_heading)
    if (length(excluded) != 1 || length(heading) != 1)
      stop('section_338 conflicting action metadata: ', action)
    applies <- rates$country == as.character(cfg$country) & match_products(products$hts_code) &
      !gn6 & !(excluded & section232)
    amount <- ifelse(applies, rate, 0)
    out$actions[[action]] <- amount
    out$rate <- out$rate + amount
    out$reporting_codes[applies] <- ifelse(is.na(out$reporting_codes[applies]), heading,
      paste(out$reporting_codes[applies], heading, sep = ';'))
  }
  out
}

compute_s338_rates <- function(rates, cfg, effective_date, statutory = FALSE) {
  compute_s338_components(rates, cfg, effective_date, statutory)$rate
}


#' Compute per-product-country Section 301 Brazil rates
#'
#' USTR Notice of Action, FR Doc 2026-14542 (91 FR 45516), published 2026-07-20,
#' duties effective 2026-07-22: 25% additional ad valorem on ALL products of
#' Brazil via heading 9903.05.01 / U.S. note 50, except the note-50(a)(ii)-(v)
#' product lists. Rate is sourced from the HTS heading where available and falls
#' back to the configured literal.
#'
#' Exclusions:
#'   - note 50(a)(ii)+(iii): unconditional, fully exempt (875 hts8)
#'   - note 50(a)(iv)/(v): USE-conditional civil-aircraft (546) / pharmaceutical
#'     (705) lists, share-scaled (PLACEHOLDER shares — docs/assumptions.md)
#'   - note 50(a)(vi) / heading 9903.05.07: articles subject to §232 are excluded
#'     ENTIRELY (a full per-article exclusion, not a content split)
#'
#' NOT modeled: the one-week in-transit window (9903.05.02), donations and
#' informational materials (9903.05.08-.09).
#'
#' @param rates Rates tibble for this revision (needs hts10, country, and the
#'   §232 columns for the note-50(a)(vi) mask)
#' @param br_cfg policy_params$SECTION_301_BRAZIL
#' @param effective_date Revision effective date
#' @param hts_rate Optional rate parsed from heading 9903.05.01 (overrides config)
#' @return Numeric vector, length nrow(rates), of Brazil §301 rates
compute_s301br_rates <- function(rates, br_cfg, effective_date, hts_rate = NULL,
                                 statutory = FALSE) {
  n <- nrow(rates)
  if (n == 0 || is.null(br_cfg)) return(rep(0, n))

  eff <- as.Date(effective_date)
  cty <- as.character(br_cfg$country %||% '3510')
  rate <- if (!is.null(hts_rate) && !is.na(hts_rate) && hts_rate > 0) {
    hts_rate
  } else {
    as.numeric(br_cfg$rate %||% 0)
  }
  if (rate <= 0) return(rep(0, n))

  is_br <- rates$country == cty
  if (!any(is_br)) return(rep(0, n))

  hts8 <- substr(rates$hts10, 1, 8)
  read_hts8 <- function(p) {
    if (is.null(p)) return(character(0))
    p <- if (file.exists(p)) p else here(p)
    if (!file.exists(p)) return(character(0))
    t <- suppressWarnings(read_csv(p, col_types = cols(.default = col_character())))
    col <- intersect(c('hts8', 'hts_code', 'hts_prefix'), names(t))[1]
    if (is.na(col)) character(0) else unique(substr(t[[col]], 1, 8))
  }

  flat  <- read_hts8(br_cfg$exempt_products)
  air   <- read_hts8(br_cfg$aircraft_products)
  pharm <- read_hts8(br_cfg$pharma_products)
  air_share   <- as.numeric(br_cfg$aircraft_exempt_share %||% 0)
  pharm_share <- as.numeric(br_cfg$pharma_exempt_share %||% 0)

  # Note 50(a)(ii)/(iii)/(vi), FR 2026-14542: unconditional product and
  # Section 232 exclusions precede modeling and do not require a claim.
  # Heading 9903.05.07 names the §232 articles it excludes and polysilicon
  # (9903.45.40-.53) is not among them.
  s232_excluded <- s232_scope_mask(rates)
  if ('ch99_src_232' %in% names(rates))
    s232_excluded <- s232_excluded & !grepl('^9903\\.45\\.', coalesce(rates$ch99_src_232, ''))
  exempt_share <- pmax(if_else(hts8 %in% flat, 1, 0),
                      if_else(s232_excluded, 1, 0))
  if (!statutory) {
    # `statutory = TRUE` yields the pre-exemption 25% the notice imposes, before
    # the note-50(a)(ii)-(vi) exclusions reduce it.
    exempt_share <- pmax(exempt_share, if_else(hts8 %in% air,   air_share,   0))
    exempt_share <- pmax(exempt_share, if_else(hts8 %in% pharm, pharm_share, 0))
    exempt_share <- pmax(exempt_share, if_else(hts8 %in% flat,  1,           0))
    # note 50(a)(vi): full exclusion for articles subject to §232.
    exempt_share <- pmax(exempt_share, if_else(s232_excluded, 1, 0))
  }

  out <- rate * (1 - pmin(1, exempt_share))
  out[!is_br] <- 0
  # Pre-effective-date revisions get 0; the activation gate additionally zeroes
  # sub-intervals inside the enclosing revision (see collect_activation_adjustments).
  if (!is.null(br_cfg$effective_date) && eff < as.Date(br_cfg$effective_date)) {
    out[] <- 0
  }
  out
}


#' Compute per-product-country Section 301 forced-labor rates
#'
#' USTR Notice of Action 91 FR 47318 + presidential document 91 FR 47717,
#' effective 2026-07-24: additional duties on ALL products of 60 investigated
#' economies, with the Annex I/II exclusions of U.S. note 52(b)-(k).
#'
#' Rate resolution, in order:
#'   1. Tier lookup. FLAT tiers add fl_rate outright. CAP tiers ("10% total-duty
#'      cap") instead add max(0, cap - base), the annex_3 floor shape — treating a
#'      cap as additive would overcharge every capped economy by its whole MFN
#'      rate.
#'   2. Exempt share. Unconditional exclusions (Annex I 'full'/'ex', Annex II
#'      'full') are share 1.0. USE-conditional exclusions cannot be observed on an
#'      hts8-grained model, so they are approximated by a share of imports:
#'      civil-aircraft use and pharmaceutical applications from config
#'      (PLACEHOLDERS — see docs/assumptions.md), and the CAFTA-DR preference
#'      condition ('fta') proxied by the measured HS2xcountry MFN-exemption share,
#'      which is this repo's existing estimate of preference-claim rates.
#'      Where several conditions cover one line the most generous (max) wins.
#'   3. rate = applicable * (1 - exempt_share).
#'
#' Cap base: economies listed in post_preference_cap_countries have the cap
#' measured against the post-preference (effective) base; the rest against the
#' statutory MFN base. Falls back to base_rate when statutory is unavailable.
#'
#' NOT modeled: the in-transit window (heading 9903.05.85).
#'
#' Additional carve-outs evaluated per product-COUNTRY (not per hts8), which is
#' why this operates on the rates frame rather than the product list:
#'   - note 52(f) / heading 9903.05.90: articles subject to §232 are excluded
#'     ENTIRELY (aluminum/steel/copper + derivatives, autos + parts, wood, MHD +
#'     parts, semiconductors). A scope mask, not a content split.
#'   - note 52(g)/(h) / headings 9903.05.93-.94: products of Canada / Mexico
#'     entered FREE of duty under USMCA are exempt from 9903.05.29 / 9903.05.55.
#'     Share-scaled by the measured USMCA utilization share when available,
#'     falling back to binary eligibility.
#'
#' @param rates Rates frame for this revision. Needs hts10, country, base_rate;
#'   uses statutory_base_rate, statutory_rate_232/rate_232/s232_annex (note 52(f)),
#'   and usmca_share/usmca_eligible (note 52(g)/(h)) when present.
#' @param fl_cfg policy_params$SECTION_301_FORCED_LABOR
#' @param effective_date Revision effective date (gates the patented-pharma annex)
#' @param mfn_shares Optional tibble(hs2, cty_code, exemption_share) for the
#'   'fta' preference-claim proxy; NULL treats fta lines as fully exempt
#' @return Numeric vector, length nrow(rates)
compute_s301fl_rates <- function(rates, fl_cfg, effective_date, mfn_shares = NULL,
                                 statutory = FALSE) {
  n <- nrow(rates)
  if (n == 0 || is.null(fl_cfg)) return(rep(0, n))

  eff <- as.Date(effective_date)
  if (!is.null(fl_cfg$effective_date) && eff < as.Date(fl_cfg$effective_date)) {
    return(rep(0, n))   # regime not yet in force for this revision
  }

  tiers <- s301fl_country_tiers(unique(rates$country), fl_cfg)
  if (nrow(tiers) == 0) return(rep(0, n))

  ex <- load_s301fl_exemptions(fl_cfg)
  air_share <- as.numeric(fl_cfg$aircraft_exempt_share %||% 0)
  pharma_share <- as.numeric(fl_cfg$pharma_exempt_share %||% 0)
  post_pref <- as.character(fl_cfg$post_preference_cap_countries %||% character(0))

  # Annex I Part B adds patented pharmaceuticals from a later date.
  pat_hts8 <- character(0)
  pat_date <- fl_cfg$patented_pharma_exempt_date
  if (!is.null(pat_date) && eff >= as.Date(pat_date)) {
    ppath <- fl_cfg$patented_pharma_products
    if (!is.null(ppath)) {
      ppath <- if (file.exists(ppath)) ppath else here(ppath)
      if (file.exists(ppath)) {
        pp_tbl <- suppressWarnings(read_csv(ppath, col_types = cols(.default = col_character())))
        col <- intersect(c('hts8', 'hts_prefix', 'hts_code'), names(pp_tbl))[1]
        if (!is.na(col)) pat_hts8 <- unique(substr(pp_tbl[[col]], 1, 8))
      }
    }
  }

  base_col <- if ('statutory_base_rate' %in% names(rates)) 'statutory_base_rate' else 'base_rate'
  out <- rates %>%
    mutate(.row = row_number(),
           hts8 = substr(hts10, 1, 8),
           hs2 = substr(hts10, 1, 2),
           base_eff = coalesce(base_rate, 0),
           base_stat = coalesce(.data[[base_col]], base_rate, 0)) %>%
    select(.row, hts10, country, hts8, hs2, base_eff, base_stat) %>%
    inner_join(tiers, by = 'country')
  if (nrow(out) == 0) return(rep(0, n))

  # Unconditional / conditional exemption shares, keyed by hts8.
  common_share <- ex$common %>%
    mutate(share = case_when(condition == 'full' ~ 1,
                             # Ex-line membership is conditional. Preserve the
                             # existing aggregate assumption, never statutory.
                             condition == 'ex' & !statutory ~ 1,
                             condition == 'aircraft' & !statutory ~ air_share,
                             condition == 'pharma' & !statutory ~ pharma_share,
                             TRUE ~ 0)) %>%
    group_by(hts8) %>% summarise(common_share = max(share), .groups = 'drop')

  country_full <- ex$country %>% filter(condition == 'full' | (condition == 'ex' & !statutory)) %>%
    distinct(country, hts8) %>% mutate(country_share = 1)
  country_fta <- ex$country %>% filter(condition == 'fta') %>% distinct(country, hts8)

  out <- out %>%
    left_join(common_share, by = 'hts8') %>%
    left_join(country_full, by = c('country', 'hts8')) %>%
    mutate(fta_hit = FALSE)

  if (nrow(country_fta) > 0) {
    out <- out %>%
      left_join(country_fta %>% mutate(.fta = TRUE), by = c('country', 'hts8')) %>%
      mutate(fta_hit = coalesce(.fta, FALSE)) %>% select(-.fta)
  }

  # note 52(f) / heading 9903.05.90: full §232 exclusion (shared mask).
  s232_by_row <- s232_scope_mask(rates)
  # note 52(g)/(h) / headings 9903.05.93-.94: Canada / Mexico goods entered FREE
  # under USMCA. Prefer the measured utilization share; fall back to binary
  # eligibility; contribute nothing when neither column is present.
  usmca_share_by_row <- rep(0, n)
  usmca_ctys <- c('1220', '2010')                        # Canada, Mexico
  in_usmca_cty <- rates$country %in% usmca_ctys
  if ('usmca_share' %in% names(rates)) {
    usmca_share_by_row <- if_else(in_usmca_cty,
                                  pmin(1, pmax(0, coalesce(rates$usmca_share, 0))), 0)
  } else if ('usmca_eligible' %in% names(rates)) {
    usmca_share_by_row <- if_else(in_usmca_cty & coalesce(rates$usmca_eligible, FALSE), 1, 0)
  }

  out <- out %>%
    mutate(s232_share = if_else(s232_by_row[.row], 1, 0),
           usmca_ex_share = usmca_share_by_row[.row])

  # 'fta' lines are exempt only when the good is actually entered under the
  # preference. Proxy the claim rate with the measured HS2xcountry MFN-exemption
  # share; with no share data, treat the exclusion as full (the legal default).
  if (!is.null(mfn_shares) && nrow(mfn_shares) > 0) {
    out <- out %>%
      left_join(mfn_shares %>% select(hs2, cty_code, exemption_share),
                by = c('hs2', 'country' = 'cty_code')) %>%
      mutate(fta_share = if_else(fta_hit, coalesce(exemption_share, 0), 0)) %>%
      select(-exemption_share)
  } else {
    out <- out %>% mutate(fta_share = if_else(fta_hit, 1, 0))
  }

  scored <- out %>%
    mutate(
      pat_share = if_else(hts8 %in% pat_hts8, 1, 0),
      # U.S. note 52(b)-(h), FR 2026-15181: full exclusions apply to every
      # covered entry; a use/preference share is not a shipment claim.
      exempt_share = if (statutory)
        pmin(1, pmax(coalesce(common_share, 0), coalesce(country_share, 0),
                     pat_share, s232_share)) else
        pmin(1, pmax(coalesce(common_share, 0),
                     coalesce(country_share, 0),
                     fta_share, pat_share,
                     s232_share, usmca_ex_share)),
      # FR 2026-15181: a modeled preference share is not a claim by this
      # shipment. A real claim is reevaluated by the shipment rule interpreter.
      cap_base = if_else(!statutory & country %in% post_pref, base_eff, base_stat),
      applicable = if_else(fl_is_cap, pmax(0, fl_rate - cap_base), fl_rate),
      value = applicable * (1 - exempt_share)
    )

  res <- rep(0, n)
  res[scored$.row] <- scored$value
  res
}


#' Per-country Section 232 DERIVATIVE rate, honoring country rate overrides
#'
#' Port of upstream cf2d5951 #1. Rev_14 (2025-06-04) carries explicit UK
#' *derivative* entries at 25% (9903.81.96-.99 steel, 9903.85.13-.14 aluminum)
#' which `extract_section232_rates()` parses into
#' `s232_rates$steel_country_overrides` / `aluminum_country_overrides`. Those
#' overrides were previously applied only to the PRIMARY metal programs, so UK
#' outside-chapter derivatives were charged the blanket 50%
#' (metal-content-scaled) instead of 25% for 2025-06-04 -> 2026-04-05. The
#' annex era (2026-04-06+) is unaffected: it has its own UK handling and the
#' derivative gates are off.
#'
#' Precedence: exemption zeros win over an override (an exempt country pays
#' nothing regardless of a parsed override rate).
#'
#' @param country_vec Character vector of country codes
#' @param exempt_list Exemption spec passed to is_232_exempt()
#' @param blanket_rate Default derivative rate for non-exempt countries
#' @param overrides Named list of country_code -> rate (may be NULL/empty)
#' @return Numeric vector of per-country derivative rates
derivative_country_rates <- function(country_vec, exempt_list, blanket_rate,
                                     overrides = NULL) {
  exempt <- map_lgl(country_vec, ~is_232_exempt(.x, exempt_list))
  rate <- if_else(exempt, 0, blanket_rate)
  if (length(overrides %||% list()) > 0) {
    ov_idx <- match(country_vec, names(overrides))
    has_ov <- !is.na(ov_idx) & !exempt
    if (any(has_ov)) {
      rate[has_ov] <- unlist(overrides, use.names = FALSE)[ov_idx[has_ov]]
    }
  }
  rate
}


#' Map matched HTS10 products to their per-product Ch. 99 derivative code
#'
#' The derivative CSV carries the legally correct heading per product
#' (US Note 16/19 subdivision membership: e.g. 9903.85.04 = Note 19(i),
#' 9903.85.07 = 19(j), 9903.85.08 = 19(k)). Longest prefix wins. If one
#' HTS10 matches equal-length prefixes mapped to different same-metal
#' headings, the more specific subdivision (the heading covering the
#' fewest CSV products) wins and a warning is emitted — subdivision lists
#' are meant to be disjoint, so a real conflict is a CSV defect.
#'
#' @param matched_hts10 Character vector of HTS10 codes matched to this type
#' @param type_products Derivative CSV rows filtered to one derivative_type
#' @param type_label 'aluminum' or 'steel' (becomes deriv_type join key)
#' @return Tibble with hts10, deriv_type, deriv_ch99_code
build_deriv_ch99_map <- function(matched_hts10, type_products, type_label) {
  empty <- tibble(hts10 = character(0), deriv_type = character(0),
                  deriv_ch99_code = character(0))
  if (length(matched_hts10) == 0 || is.null(type_products) ||
      nrow(type_products) == 0 || !'ch99_code' %in% names(type_products)) {
    return(empty)
  }

  heading_sizes <- type_products %>%
    filter(!is.na(ch99_code)) %>%
    count(ch99_code, name = 'n_products')
  prefixes <- type_products %>%
    filter(!is.na(ch99_code)) %>%
    distinct(hts_prefix, ch99_code) %>%
    left_join(heading_sizes, by = 'ch99_code')
  if (nrow(prefixes) == 0) return(empty)

  hits <- tidyr::crossing(tibble(hts10 = unique(matched_hts10)), prefixes) %>%
    filter(startsWith(hts10, hts_prefix))
  if (nrow(hits) == 0) return(empty)

  resolved <- hits %>%
    group_by(hts10) %>%
    filter(nchar(hts_prefix) == max(nchar(hts_prefix))) %>%
    arrange(n_products, ch99_code, .by_group = TRUE) %>%
    summarise(deriv_ch99_code = first(ch99_code),
              n_codes = n_distinct(ch99_code), .groups = 'drop')

  n_conflict <- sum(resolved$n_codes > 1)
  if (n_conflict > 0) {
    warning(n_conflict, ' ', type_label, ' derivative HTS10(s) match prefixes ',
            'mapped to multiple ch99 headings; resolved to the most specific ',
            'subdivision. Review s232_derivative_products.csv.')
  }

  resolved %>%
    transmute(hts10, deriv_type = type_label, deriv_ch99_code)
}


#' Load floor country product exemptions
#'
#' Products exempt from the 15% tariff floor for EU, Japan, S. Korea,
#' Switzerland/Liechtenstein. Categories: PTAAP (agricultural/natural
#' resources), civil aircraft, non-patented pharmaceuticals. Parsed from
#' US Notes to Chapter 99 by scrape_us_notes.R --floor-exemptions.
#'
#' @param path Path to floor_exempt_products.csv
#' @return Tibble with hts8, category, country_group, ch99_code; or empty tibble if missing
load_floor_exempt_products <- function(path = here('resources', 'floor_exempt_products.csv')) {
  if (!file.exists(path)) {
    message('  Floor exempt products file not found: ', path)
    return(tibble(hts8 = character(), category = character(),
                  country_group = character(), ch99_code = character()))
  }

  products <- read_csv(path, col_types = cols(.default = col_character()))
  message('  Loaded ', nrow(products), ' floor exempt products (',
          n_distinct(products$hts8), ' unique HTS8)')
  return(products)
}


#' Load revision-specific floor country product exemptions
#'
#' Tries per-revision file first (data/us_notes/floor_exempt_{revision}.csv),
#' then falls back to the static resources/floor_exempt_products.csv.
#'
#' @param revision_id Character revision ID (e.g., 'rev_18', '2026_basic')
#' @return Tibble with hts8, category, country_group, ch99_code; or empty tibble
load_revision_floor_exemptions <- function(revision_id) {
  # Try per-revision file first
  revision_path <- here('data', 'us_notes', paste0('floor_exempt_', revision_id, '.csv'))
  if (file.exists(revision_path)) {
    products <- read_csv(revision_path, col_types = cols(.default = col_character()))
    message('  Loaded ', nrow(products), ' floor exempt products for ', revision_id,
            ' (', n_distinct(products$hts8), ' unique HTS8)')
    return(products)
  }

  # Fall back to static file
  message('  No per-revision floor exemptions for ', revision_id,
          '; using static fallback')
  return(load_floor_exempt_products())
}


#' Load product-level USMCA utilization shares from USITC DataWeb SPI data
#'
#' Per-HTS10 x country USMCA shares from DataWeb SPI programs S/S+.
#' Generated by src/download_usmca_dataweb.R.
#' Returns NULL if file not found (triggers fallback to binary eligibility).
#'
#' Modes (from policy_params$USMCA_SHARES$mode):
#'   'h2_average' (default): averages months 7-12 of the configured year. Reflects post-tariff
#'      steady-state USMCA utilization (CA ~85-88%, MX ~85-88%) without monthly noise.
#'   'annual': loads resources/usmca_product_shares_{year}.csv
#'   'monthly': loads resources/usmca_product_shares_{year}_{MM}.csv based on effective_date
#'   'fixed_month': loads resources/usmca_product_shares_{year}_{MM}.csv using configured month
#'   'hybrid_rolling': Q1 average for Jan-Mar, 3-month rolling average (m, m-1, m-2) from April.
#'      Smooths the mid-2025 USMCA utilization jump while capturing the behavioral shift.
#'      Rolling uses available months only; falls back to annual if no monthly files found.
#'
#' @param policy_params Policy params list (uses usmca_shares mode/year)
#' @param path Override path (ignores mode/year selection if provided)
#' @param effective_date Date string (YYYY-MM-DD) for monthly mode file selection
#' @return Tibble with hts10, cty_code, usmca_share; or NULL if missing
load_usmca_product_shares <- function(policy_params = NULL, path = NULL, effective_date = NULL) {
  if (is.null(path)) {
    mode <- policy_params$USMCA_SHARES$mode %||% 'annual'
    year <- policy_params$USMCA_SHARES$year %||% NULL

    if (mode == 'h2_average') {
      # Average months 7-12: post-tariff steady-state USMCA utilization
      year <- year %||% 2025L
      monthly_shares <- list()
      for (m in 7L:12L) {
        m_path <- here('resources', sprintf('usmca_product_shares_%d_%02d.csv', year, m))
        if (file.exists(m_path)) {
          monthly_shares[[length(monthly_shares) + 1L]] <- read_csv(
            m_path, col_types = cols(.default = col_guess(),
                                     hts10 = col_character(), cty_code = col_character(),
                                     usmca_share = col_double()), show_col_types = FALSE
          )
        }
      }
      if (length(monthly_shares) > 0) {
        combined <- bind_rows(monthly_shares)
        has_values <- all(c('total_value', 'usmca_value') %in% names(combined))
        if (has_values) {
          # Value-weighted aggregation: sum(usmca_value) / sum(total_value).
          # Zero-trade pairs get NA (not 0): a code with no H2 trade carries
          # no claim signal — e.g. statistical splits introduced after 2025
          # (2709.00.20.10) defaulted to share 0 -> full CA/MX rate (upstream
          # extreme-eta review item 6). The application step in
          # 06_calculate_rates.R falls back to the HS8-level share (attached
          # below as attr 'hs8_shares') before defaulting to 0.
          combined <- combined %>%
            group_by(hts10, cty_code) %>%
            summarise(
              total_value = sum(total_value, na.rm = TRUE),
              usmca_value = sum(usmca_value, na.rm = TRUE),
              .groups = 'drop'
            ) %>%
            mutate(
              usmca_share = if_else(total_value > 0,
                                    usmca_value / total_value,
                                    NA_real_)
            )
          hs8_shares <- combined %>%
            group_by(hts8 = substr(hts10, 1, 8), cty_code) %>%
            summarise(
              usmca_share_hs8 = if_else(sum(total_value) > 0,
                                        sum(usmca_value) / sum(total_value),
                                        NA_real_),
              .groups = 'drop'
            ) %>%
            filter(!is.na(usmca_share_hs8))
          combined <- combined %>% select(hts10, cty_code, usmca_share)
          attr(combined, 'hs8_shares') <- hs8_shares
          message('  Loaded USMCA H2 average (value-weighted): ', nrow(combined),
                  ' product-country pairs (', length(monthly_shares), ' months, Jul-Dec ', year,
                  '); HS8 fallback table: ', nrow(hs8_shares), ' pairs')
        } else {
          # Fallback: simple average of ratios (legacy monthly CSVs without value columns)
          combined <- combined %>%
            group_by(hts10, cty_code) %>%
            summarise(usmca_share = mean(usmca_share, na.rm = TRUE), .groups = 'drop')
          message('  Loaded USMCA H2 average (ratio-averaged, no value cols): ', nrow(combined),
                  ' product-country pairs (', length(monthly_shares), ' months, Jul-Dec ', year, ')')
        }
        return(combined)
      } else {
        message('  No H2 monthly USMCA files found for ', year, ' — falling back to annual')
        path <- here('resources', paste0('usmca_product_shares_', year, '.csv'))
      }

    } else if (mode == 'fixed_month') {
      fixed_month <- policy_params$USMCA_SHARES$month %||% 12L
      year <- year %||% 2025L
      monthly_path <- here('resources', sprintf('usmca_product_shares_%d_%02d.csv', year, as.integer(fixed_month)))
      if (file.exists(monthly_path)) {
        path <- monthly_path
      } else {
        message('  Fixed-month USMCA file not found for ', year, '-', sprintf('%02d', fixed_month),
                ' — falling back to annual')
        path <- here('resources', paste0('usmca_product_shares_', year, '.csv'))
      }
    } else if (mode == 'hybrid_rolling' && !is.null(effective_date)) {
      # Q1 average for Jan-Mar; 3-month rolling (m, m-1, m-2) from April onward
      eff <- as.Date(effective_date)
      year <- year %||% as.integer(format(eff, '%Y'))
      month_num <- as.integer(format(eff, '%m'))
      if (eff < as.Date(paste0(year, '-01-01'))) month_num <- 1L
      if (eff > as.Date(paste0(year, '-12-31'))) month_num <- 12L

      if (month_num <= 3L) {
        # Q1: average all available months 1-3
        window <- 1L:3L
      } else {
        # Rolling: months m, m-1, m-2
        window <- (month_num - 2L):month_num
      }

      # Load available monthly files in the window
      monthly_shares <- list()
      for (m in window) {
        m_path <- here('resources', sprintf('usmca_product_shares_%d_%02d.csv', year, m))
        if (file.exists(m_path)) {
          monthly_shares[[length(monthly_shares) + 1L]] <- read_csv(
            m_path, col_types = cols(hts10 = col_character(), cty_code = col_character(),
                                     usmca_share = col_double()), show_col_types = FALSE
          )
        }
      }

      if (length(monthly_shares) > 0) {
        combined <- bind_rows(monthly_shares)
        has_values <- all(c('total_value', 'usmca_value') %in% names(combined))
        window_label <- paste0(sprintf('%02d', window[1]), '-', sprintf('%02d', window[length(window)]))
        if (has_values) {
          # Same zero-trade -> NA + HS8 fallback semantics as the h2_average
          # branch above (see comment there).
          combined <- combined %>%
            group_by(hts10, cty_code) %>%
            summarise(
              total_value = sum(total_value, na.rm = TRUE),
              usmca_value = sum(usmca_value, na.rm = TRUE),
              .groups = 'drop'
            ) %>%
            mutate(
              usmca_share = if_else(total_value > 0,
                                    usmca_value / total_value,
                                    NA_real_)
            )
          hs8_shares <- combined %>%
            group_by(hts8 = substr(hts10, 1, 8), cty_code) %>%
            summarise(
              usmca_share_hs8 = if_else(sum(total_value) > 0,
                                        sum(usmca_value) / sum(total_value),
                                        NA_real_),
              .groups = 'drop'
            ) %>%
            filter(!is.na(usmca_share_hs8))
          combined <- combined %>% select(hts10, cty_code, usmca_share)
          attr(combined, 'hs8_shares') <- hs8_shares
          message('  Loaded USMCA hybrid rolling (value-weighted): ', nrow(combined),
                  ' product-country pairs (', length(monthly_shares), ' months in window ',
                  window_label, '); HS8 fallback table: ', nrow(hs8_shares), ' pairs')
        } else {
          combined <- combined %>%
            group_by(hts10, cty_code) %>%
            summarise(usmca_share = mean(usmca_share, na.rm = TRUE), .groups = 'drop')
          message('  Loaded USMCA hybrid rolling (ratio-averaged): ', nrow(combined),
                  ' product-country pairs (', length(monthly_shares), ' months in window ',
                  window_label, ')')
        }
        return(combined)
      } else {
        message('  No monthly USMCA files found for hybrid rolling — falling back to annual')
        path <- here('resources', paste0('usmca_product_shares_', year, '.csv'))
      }

    } else if (mode == 'monthly' && !is.null(effective_date)) {
      eff <- as.Date(effective_date)
      year <- year %||% as.integer(format(eff, '%Y'))
      # Clamp to year boundaries
      month_num <- as.integer(format(eff, '%m'))
      if (eff < as.Date(paste0(year, '-01-01'))) month_num <- 1L
      if (eff > as.Date(paste0(year, '-12-31'))) month_num <- 12L
      monthly_path <- here('resources', sprintf('usmca_product_shares_%d_%02d.csv', year, month_num))
      if (file.exists(monthly_path)) {
        path <- monthly_path
      } else {
        # Try to find the latest available monthly file before this month
        found_fallback <- FALSE
        for (m in (month_num - 1L):1L) {
          fallback_path <- here('resources', sprintf('usmca_product_shares_%d_%02d.csv', year, m))
          if (file.exists(fallback_path)) {
            message('  Monthly USMCA file not found for ', year, '-', sprintf('%02d', month_num),
                    ' — using latest available: month ', sprintf('%02d', m))
            path <- fallback_path
            found_fallback <- TRUE
            break
          }
        }
        if (!found_fallback) {
          message('  No monthly USMCA files found for ', year, ' — falling back to annual')
          path <- here('resources', paste0('usmca_product_shares_', year, '.csv'))
        }
      }
    } else {
      if (!is.null(year)) {
        path <- here('resources', paste0('usmca_product_shares_', year, '.csv'))
      } else {
        path <- here('resources', 'usmca_product_shares.csv')
      }
    }
  }
  if (!file.exists(path)) {
    message('  USMCA product shares file not found — using binary eligibility')
    return(NULL)
  }
  shares <- read_csv(path, col_types = cols(
    hts10 = col_character(),
    cty_code = col_character(),
    usmca_share = col_double()
  ))
  message('  Loaded USMCA product shares: ', nrow(shares),
          ' product-country pairs from ', basename(path))
  return(shares)
}


#' Load MFN exemption shares (FTA/GSP preference utilization)
#'
#' HS2 x country exemption shares computed from Census calculated duty data.
#' effective_mfn = mfn_rate * (1 - exemption_share).
#' Sourced from Tariff-ETRs project. Returns NULL if file not found.
#'
#' @param path Path to mfn_exemption_shares.csv
#' @return Tibble with hs2, cty_code, exemption_share; or NULL if missing
load_mfn_exemption_shares <- function(path = here('resources', 'mfn_exemption_shares.csv')) {
  if (!file.exists(path)) {
    message('  MFN exemption shares file not found — using statutory base rates')
    return(NULL)
  }
  shares <- read_csv(path, col_types = cols(
    hs2 = col_character(),
    cty_code = col_character(),
    exemption_share = col_double()
  ))
  # Clamp exemption shares to [0, 1]
  shares <- shares %>%
    mutate(exemption_share = pmin(pmax(exemption_share, 0), 1))
  message('  Loaded MFN exemption shares: ', nrow(shares), ' HS2-country pairs')
  return(shares)
}


#' Load fentanyl carve-out product lists
#'
#' Product-specific fentanyl rate carve-outs: energy/critical minerals (CA) and
#' potash (CA/MX) receive a lower fentanyl rate than the general blanket.
#' Product lists sourced from Tariff-ETRs config (US Note 2 subdivisions).
#'
#' @param path Path to fentanyl_carveout_products.csv
#' @return Tibble with hts8, ch99_code, category columns (or NULL if file missing)
load_fentanyl_carveouts <- function(path = here('resources', 'fentanyl_carveout_products.csv')) {
  if (!file.exists(path)) {
    message('  Fentanyl carve-out products file not found: ', path)
    return(NULL)
  }

  carveouts <- read_csv(path, col_types = cols(
    hts8 = col_character(),
    ch99_code = col_character(),
    category = col_character()
  ))

  message('  Loaded ', nrow(carveouts), ' fentanyl carve-out product prefixes (',
          n_distinct(carveouts$category), ' categories)')
  return(carveouts)
}


#' Load metal content shares for Section 232 derivative products
#'
#' For derivative 232 products, the tariff applies only to the metal content
#' portion of customs value. This function returns per-product metal shares.
#'
#' Three methods:
#'   flat: All derivative products get metal_share = flat_share (default 0.50)
#'   cbo:  Product-level buckets from resources/cbo/ files
#' Load Section 232 annex product classification
#'
#' Reads the annex product mapping from the static resource file. Returns a
#' tibble with hts_prefix and s232_annex columns for prefix-matching in
#' 06_calculate_rates.R. When the resource file is empty (header only), returns
#' an empty tibble — the annex rate override step becomes a no-op.
#'
#' @param effective_date Date to filter entries by effective_date column
#' @param resource_path Path to s232_annex_products.csv
#' @return Tibble with columns: hts_prefix, s232_annex, s232_metal
#'   (s232_metal = the covered metal — steel/aluminum/copper — from the annex
#'   list's metal_type; NA when the resource predates the metal_type column).
load_annex_products <- function(effective_date = NULL,
                                resource_path = here('resources', 's232_annex_products.csv')) {
  empty <- tibble(hts_prefix = character(), s232_annex = character(),
                  s232_metal = character())
  if (!file.exists(resource_path)) {
    return(empty)
  }

  annex_map <- read_csv(resource_path, col_types = cols(.default = col_character()))

  if (nrow(annex_map) == 0) {
    message('  Annex products: resource file empty (pending HTS JSON)')
    return(empty)
  }

  # Filter by effective_date if column is present
  if ('effective_date' %in% names(annex_map) && !is.null(effective_date)) {
    annex_map <- annex_map %>%
      filter(is.na(effective_date) | effective_date <= as.character(!!effective_date))
  }

  # Carry metal_type through as s232_metal so the provenance layer can name the
  # covered metal (the coverage SOURCE), independent of the 9903.82 reporting
  # code, which is ambiguous in the annex era. Tolerate older resource files
  # that predate the column.
  if (!'metal_type' %in% names(annex_map)) annex_map$metal_type <- NA_character_
  annex_map %>%
    select(hts_prefix, s232_annex = annex, s232_metal = metal_type) %>%
    mutate(s232_annex = paste0('annex_', s232_annex)) %>%
    distinct(hts_prefix, .keep_all = TRUE)
}


#'         (high=0.75, low=0.25, copper=0.90)
#'   bea:  HS10-level shares from BEA 2017 Detail I-O table
#'         (resources/metal_content_shares_bea_hs10.csv)
#'
#' Products in primary_chapters (72, 73, 76) always get metal_share = 1.0.
#' Non-derivative products outside primary chapters get metal_share = 1.0
#' (no metal adjustment — they don't have 232 rates).
#'
#' @param metal_cfg Metal content config list from policy_params.yaml
#' @param hts10_codes Character vector of HTS10 codes to compute shares for
#' @param derivative_hts10 Character vector of HTS10 codes identified as 232
#'   derivatives. Only these products receive metal_share < 1.0.
#' @return Tibble with hts10 and metal_share columns
load_metal_content <- function(metal_cfg = NULL, hts10_codes = character(0),
                               derivative_hts10 = character(0)) {
  if (length(hts10_codes) == 0) {
    return(tibble(hts10 = character(), metal_share = numeric(),
                  steel_share = numeric(), aluminum_share = numeric(),
                  copper_share = numeric(), other_metal_share = numeric()))
  }

  method <- if (!is.null(metal_cfg)) metal_cfg$method %||% 'flat' else 'flat'
  flat_share <- if (!is.null(metal_cfg)) metal_cfg$flat_share %||% 0.50 else 0.50
  primary_chapters <- if (!is.null(metal_cfg)) unlist(metal_cfg$primary_chapters) else c('72', '73', '76')

  # Start with all products at metal_share = 1.0 (full metal / no adjustment)
  # and zero-filled per-type columns. The zero-filled schema keeps bind_rows()
  # stable across revisions and prevents NA propagation when flat/CBO methods
  # merge with BEA-era snapshots; downstream stacking decides whether these
  # per-type shares are informative enough to use via has_informative_per_type_shares().
  result <- tibble(
    hts10 = hts10_codes,
    metal_share = 1.0,
    steel_share = 0,
    aluminum_share = 0,
    copper_share = 0,
    other_metal_share = 0
  )

  # Flag derivative products — only these get metal_share < 1.0
  is_derivative <- result$hts10 %in% derivative_hts10

  if (sum(is_derivative) == 0) {
    message('  Metal content: no derivative products to adjust')
    return(result)
  }

  if (method == 'flat') {
    result$metal_share[is_derivative] <- flat_share
    message('  Metal content: flat method (', round(flat_share * 100),
            '% for ', sum(is_derivative), ' derivatives)')

  } else if (method == 'cbo') {
    cbo_high_share <- if (!is.null(metal_cfg)) metal_cfg$cbo_high_share %||% 0.75 else 0.75
    cbo_low_share <- if (!is.null(metal_cfg)) metal_cfg$cbo_low_share %||% 0.25 else 0.25
    cbo_copper_share <- if (!is.null(metal_cfg)) metal_cfg$cbo_copper_share %||% 0.90 else 0.90

    # Load CBO bucket files
    cbo_dir <- here('resources', 'cbo')
    high_path <- file.path(cbo_dir, 'alst_deriv_h.csv')
    low_path <- file.path(cbo_dir, 'alst_deriv_l.csv')
    copper_path <- file.path(cbo_dir, 'copper.csv')

    cbo_shares <- tibble(hts10 = character(), metal_share = numeric())

    if (file.exists(copper_path)) {
      copper <- read_csv(copper_path, col_types = cols(I_COMMODITY = col_character()))
      cbo_shares <- bind_rows(cbo_shares,
        tibble(hts10 = copper$I_COMMODITY, metal_share = cbo_copper_share))
    }
    if (file.exists(high_path)) {
      high <- read_csv(high_path, col_types = cols(I_COMMODITY = col_character()))
      cbo_shares <- bind_rows(cbo_shares,
        tibble(hts10 = high$I_COMMODITY, metal_share = cbo_high_share))
    }
    if (file.exists(low_path)) {
      low <- read_csv(low_path, col_types = cols(I_COMMODITY = col_character()))
      cbo_shares <- bind_rows(cbo_shares,
        tibble(hts10 = low$I_COMMODITY, metal_share = cbo_low_share))
    }

    # Priority: copper > high > low (first match kept)
    cbo_shares <- cbo_shares %>%
      distinct(hts10, .keep_all = TRUE)

    # Only apply CBO shares to derivative products
    result <- result %>%
      left_join(cbo_shares %>% rename(cbo_share = metal_share), by = 'hts10') %>%
      mutate(
        metal_share = case_when(
          !is_derivative ~ 1.0,               # non-derivatives stay at 1.0
          !is.na(cbo_share) ~ cbo_share,      # CBO match for derivatives
          TRUE ~ flat_share                    # fallback to flat for unmatched derivatives
        )
      ) %>%
      select(-cbo_share)

    n_cbo <- sum(!is.na(cbo_shares$hts10[cbo_shares$hts10 %in% derivative_hts10]))
    message('  Metal content: CBO method (', n_cbo, ' of ', sum(is_derivative),
            ' derivatives matched; high=', cbo_high_share, ', low=', cbo_low_share,
            ', copper=', cbo_copper_share, ')')

  } else if (method == 'bea') {
    # BEA I-O table shares at HS10 level (per-metal-type detail).
    # File generated by Tariff-ETRs build_metal_content_shares.R from 2017 BEA
    # Detail Use Table and HS10->NAICS->BEA crosswalk chain.
    bea_path <- here('resources', 'metal_content_shares_bea_hs10.csv')
    if (!file.exists(bea_path)) {
      stop('BEA metal content file not found: ', bea_path,
           '\nCopy from Tariff-ETRs or switch to flat/cbo method.')
    }

    bea_shares <- read_csv(bea_path, col_types = cols(
      hs10 = col_character(),
      .default = col_double()
    )) %>%
      select(hts10 = hs10,
             bea_steel = steel_share, bea_aluminum = aluminum_share,
             bea_copper = copper_share, bea_other = other_metal_share,
             bea_metal = metal_share)

    # metal_share gated on is_derivative (only derivatives get < 1.0).
    # Per-type shares populated for ALL BEA-matched products: copper heading
    # scaling needs copper_share on non-derivative ch74 products; stacking
    # guards on rate_232 > 0 so non-232 products are unaffected.
    result <- result %>%
      left_join(bea_shares, by = 'hts10') %>%
      mutate(
        metal_share = case_when(
          !is_derivative ~ 1.0,              # non-derivatives stay at 1.0
          !is.na(bea_metal) ~ bea_metal,     # BEA match for derivatives
          TRUE ~ flat_share                   # fallback to flat for unmatched derivatives
        ),
        steel_share       = pmin(if_else(!is.na(bea_steel), bea_steel, 0), 1.0),
        aluminum_share    = pmin(if_else(!is.na(bea_aluminum), bea_aluminum, 0), 1.0),
        copper_share      = pmin(if_else(!is.na(bea_copper), bea_copper, 0), 1.0),
        other_metal_share = pmin(if_else(!is.na(bea_other), bea_other, 0), 1.0)
      ) %>%
      select(-starts_with('bea_'))

    n_bea <- sum(bea_shares$hts10 %in% derivative_hts10)
    message('  Metal content: BEA method (', n_bea, ' of ', sum(is_derivative),
            ' derivatives matched; fallback=', flat_share, ')')

  } else {
    warning('Unknown metal_content method: ', method, '. Using flat fallback.')
    result$metal_share[is_derivative] <- flat_share
  }

  # Force primary chapters (72, 73, 76) to metal_share = 1.0 regardless of
  # derivative flag. These are base metal products — the tariff applies to
  # their full customs value, not a metal content fraction.
  is_primary <- substr(result$hts10, 1, 2) %in% primary_chapters
  if (any(is_primary)) {
    result$metal_share[is_primary] <- 1.0
    result$steel_share[is_primary] <- 0
    result$aluminum_share[is_primary] <- 0
    result$copper_share[is_primary] <- 0
    result$other_metal_share[is_primary] <- 0
  }

  return(result)
}


# =============================================================================
# Post-Interval Policy Adjustments
# =============================================================================

#' Collect date-bounded policy overrides that require post-interval adjustment
#'
#' Returns a list of adjustments with expiry dates and the zeroing action to apply.
#' Used by both point queries and interval-splitting aggregate paths.
#'
#' @param policy_params Policy params list from load_policy_params()
#' @return List of lists, each with `expiry_date`, `column`, and `label`
collect_expiry_adjustments <- function(policy_params) {
  adjustments <- list()

  # Section 122 expiry
  if (!is.null(policy_params$SECTION_122) &&
      !policy_params$SECTION_122$finalized) {
    adjustments <- c(adjustments, list(list(
      expiry_date = as.Date(policy_params$SECTION_122$expiry_date),
      column = 'rate_s122',
      label = 'Section 122'
    )))
  }

  # Swiss framework expiry (reverts floor override for CH/LI)
  if (!is.null(policy_params$SWISS_FRAMEWORK) &&
      !policy_params$SWISS_FRAMEWORK$finalized &&
      !is.null(policy_params$SWISS_FRAMEWORK$expiry_date)) {
    adjustments <- c(adjustments, list(list(
      expiry_date = as.Date(policy_params$SWISS_FRAMEWORK$expiry_date),
      column = 'rate_ieepa_recip',
      countries = policy_params$SWISS_FRAMEWORK$countries,
      label = 'Swiss framework'
    )))
  }

  return(adjustments)
}


#' Collect ACTIVATION (turn-on) adjustments from policy params
#'
#' The mirror image of collect_expiry_adjustments(). Some authorities take legal
#' effect on a date that falls STRICTLY INSIDE a revision interval, or after the
#' last published revision entirely — the HTS revision cadence and the Federal
#' Register effective dates are independent. Examples:
#'   - §301 Brazil       eff. 2026-07-22, but rev_12 is dated 2026-07-21
#'   - §338 Canada       eff. 2026-08-22 after Proclamation 11056's suspension
#' Applying such a duty at the enclosing revision boundary would be days early;
#' waiting for the next revision would be days late.
#'
#' Rather than teach the daily layer to COMPUTE these regimes (which would
#' duplicate calculate_rates_for_revision()), the rate is computed normally in
#' 06_calculate_rates.R for the enclosing revision and this layer simply GATES
#' it: the column is zeroed for dates strictly BEFORE activation_date. That
#' makes activation structurally identical to expiry — same splitter, same
#' tested code path, opposite sign — instead of a second mechanism.
#'
#' Interval convention: an activation at date A contributes split point A - 1
#' (the last INACTIVE day), so the splitter opens a new sub-interval exactly at
#' A. This matches the expiry convention, where the split point is the last
#' ACTIVE day.
#'
#' @param policy_params Policy params list from load_policy_params()
#' @return List of adjustments, each with activation_date, column, optional
#'   countries, and label
collect_activation_adjustments <- function(policy_params) {
  adjustments <- list()
  if (is.null(policy_params)) return(adjustments)

  # Registry of config blocks that turn a rate column ON at a date. Each entry
  # is (policy_params key, rate column, label); the country scope is read from
  # the block's `country`/`countries` field when present (NULL = all countries).
  registry <- list(
    list(key = 'SECTION_301_BRAZIL',      column = 'rate_s301br', label = 'Section 301 Brazil'),
    list(key = 'SECTION_301_FORCED_LABOR', column = 'rate_s301fl', label = 'Section 301 forced labor'),
    list(key = 'SECTION_338',             column = 'rate_s338',   label = 'Section 338')
  )

  for (entry in registry) {
    cfg <- policy_params[[entry$key]]
    if (is.null(cfg) || is.null(cfg$effective_date)) next
    ctys <- cfg$countries %||% cfg$country
    adjustments <- c(adjustments, list(list(
      activation_date = as.Date(cfg$effective_date),
      column = entry$column,
      countries = if (is.null(ctys)) NULL else as.character(ctys),
      label = entry$label
    )))
  }

  return(adjustments)
}


#' Apply date-bounded policy expirations to a rate snapshot (point mode)
#'
#' Zeroes expired rate columns and recomputes totals via apply_stacking_rules().
#' Only explicit expiry dates authorize zeroing. Review dates do not expire
#' an action or restore an earlier rate.
#'
#' @param snapshot Rate snapshot tibble
#' @param query_date Date for the point query
#' @param policy_params Policy params list from load_policy_params()
#' @return Adjusted snapshot with recomputed totals
apply_post_interval_adjustments_point <- function(snapshot, query_date, policy_params) {
  if (is.null(policy_params) || nrow(snapshot) == 0) return(snapshot)

  adjustments <- collect_expiry_adjustments(policy_params)
  needs_restacking <- FALSE

  for (adj in adjustments) {
    if (query_date > adj$expiry_date && adj$column %in% names(snapshot)) {
      if (!is.null(adj$countries)) {
        # Country-scoped adjustment (Swiss framework)
        snapshot <- snapshot %>%
          mutate(!!adj$column := if_else(country %in% adj$countries, 0, .data[[adj$column]]))
      } else {
        # Global adjustment (Section 122)
        snapshot[[adj$column]] <- 0
      }
      needs_restacking <- TRUE
    }
  }

  # Activation gating: zero a not-yet-effective duty for queries before its date.
  for (adj in collect_activation_adjustments(policy_params)) {
    if (query_date < adj$activation_date && adj$column %in% names(snapshot)) {
      if (!is.null(adj$countries)) {
        snapshot <- snapshot %>%
          mutate(!!adj$column := if_else(country %in% adj$countries, 0, .data[[adj$column]]))
      } else {
        snapshot[[adj$column]] <- 0
      }
      needs_restacking <- TRUE
    }
  }

  if (needs_restacking) {
    cty_china <- policy_params$CTY_CHINA %||% '5700'
    snapshot <- apply_stacking_rules(snapshot, cty_china = cty_china)
  }

  return(snapshot)
}


#' Get expiry split points within a revision interval
#'
#' Returns a sorted vector of dates at which policy adjustments take effect
#' within the given interval. Used by build_daily_aggregates() to split
#' revision intervals into sub-intervals with different policy states.
#'
#' @param valid_from Interval start date
#' @param valid_until Interval end date
#' @param policy_params Policy params list from load_policy_params()
#' @return Sorted Date vector of split points (each is the last active day before zeroing)
get_expiry_split_points <- function(valid_from, valid_until, policy_params) {
  if (is.null(policy_params)) return(as.Date(character()))

  adjustments <- collect_expiry_adjustments(policy_params)
  split_dates <- as.Date(character())

  for (adj in adjustments) {
    exp <- as.Date(adj$expiry_date)
    if (valid_from <= exp && valid_until > exp) {
      split_dates <- c(split_dates, exp)
    }
  }

  # Activation (turn-on) split points. An activation at A contributes A - 1, the
  # last INACTIVE day, so a new sub-interval opens exactly at A — mirroring the
  # expiry convention where the split point is the last ACTIVE day.
  for (adj in collect_activation_adjustments(policy_params)) {
    act <- as.Date(adj$activation_date)
    last_inactive <- act - 1
    if (valid_from <= last_inactive && valid_until > last_inactive) {
      split_dates <- c(split_dates, last_inactive)
    }
  }

  return(sort(unique(split_dates)))
}


#' Apply expiry zeroing to a snapshot for a given sub-interval
#'
#' Given a sub-interval start date, zeros any columns whose expiry_date < sub_start.
#'
#' @param rev_data Revision data tibble
#' @param sub_start Start date of the sub-interval
#' @param policy_params Policy params list
#' @return Adjusted rev_data
apply_expiry_zeroing <- function(rev_data, sub_start, policy_params) {
  if (is.null(policy_params)) return(rev_data)

  adjustments <- collect_expiry_adjustments(policy_params)

  for (adj in adjustments) {
    if (sub_start > adj$expiry_date && adj$column %in% names(rev_data)) {
      if (!is.null(adj$countries)) {
        rev_data <- rev_data %>%
          mutate(!!adj$column := if_else(country %in% adj$countries, 0, .data[[adj$column]]))
      } else {
        rev_data[[adj$column]] <- 0
      }
    }
  }

  # Activation gating: the rate is computed for the enclosing revision, so zero
  # it on sub-intervals that start BEFORE the duty legally takes effect.
  for (adj in collect_activation_adjustments(policy_params)) {
    if (sub_start < adj$activation_date && adj$column %in% names(rev_data)) {
      if (!is.null(adj$countries)) {
        rev_data <- rev_data %>%
          mutate(!!adj$column := if_else(country %in% adj$countries, 0, .data[[adj$column]]))
      } else {
        rev_data[[adj$column]] <- 0
      }
    }
  }

  return(rev_data)
}


# =============================================================================
# Point-in-Time Rate Query
# =============================================================================

#' Get rate snapshot at a specific date
#'
#' Filters the interval-encoded timeseries to rows where
#' valid_from <= query_date <= valid_until. Returns one revision's
#' worth of data (same shape as a single snapshot).
#'
#' Applies post-interval adjustments for any finalized=false policy overrides
#' (Section 122, Swiss framework) past their expiry dates.
#'
#' @param ts Timeseries tibble with valid_from/valid_until columns
#' @param query_date Date (or character coercible to Date)
#' @param policy_params Optional policy params list (from load_policy_params())
#' @return Tibble — one snapshot for the active revision at query_date
get_rates_at_date <- function(ts, query_date, policy_params = NULL) {
  query_date <- as.Date(query_date)

  # Load default policy params if not provided — ensures post-interval

  # adjustments (S122 expiry, Swiss framework) are applied consistently
  if (is.null(policy_params)) {
    policy_params <- tryCatch(load_policy_params(), error = function(e) NULL)
  }

  stopifnot(
    'valid_from' %in% names(ts),
    'valid_until' %in% names(ts)
  )

  snapshot <- ts %>%
    filter(valid_from <= query_date, valid_until >= query_date)

  if (nrow(snapshot) == 0) {
    warning('No rates found for date: ', query_date,
            '. Date range in timeseries: ',
            min(ts$valid_from), ' to ', max(ts$valid_until))
  }

  # Apply all date-bounded policy expirations
  snapshot <- apply_post_interval_adjustments_point(snapshot, query_date, policy_params)

  return(snapshot)
}


# Semiconductor Note 39(b)/(d), CBP CSMS 67400472. Technical eligibility and
# actual end use are shipment facts; these shares only project aggregate duty.
model_s232_semiconductors <- function(heading_rates, semi_products, shares,
                                     end_use_exemption_share = 0) {
  valid_share <- function(x) is.numeric(x) && all(is.finite(x) & x >= 0 & x <= 1)
  if (length(end_use_exemption_share) != 1L || !valid_share(end_use_exemption_share))
    stop('Invalid semiconductor end-use modeling share')
  if (!all(c('hts10','qualifying_share') %in% names(shares)) ||
      anyNA(shares$hts10) || any(!grepl('^[0-9]{10}$', shares$hts10)) || anyDuplicated(shares$hts10) ||
      !valid_share(shares$qualifying_share)) stop('Invalid semiconductor qualifying shares')
  if (!all(c('hts10','heading_232_rate') %in% names(heading_rates)) ||
      anyDuplicated(heading_rates$hts10) || !all(semi_products %in% heading_rates$hts10) ||
      !is.numeric(heading_rates$heading_232_rate) ||
      any(!is.finite(heading_rates$heading_232_rate) | heading_rates$heading_232_rate < 0))
    stop('Invalid semiconductor heading inputs')
  heading_rates %>%
    left_join(shares %>% select(hts10, qualifying_share), by = 'hts10', relationship = 'many-to-one') %>%
    mutate(
      published_rate_232_semiconductors = if_else(hts10 %in% semi_products, heading_232_rate, NA_real_),
      modeled_semi_qualifying_share = if_else(hts10 %in% semi_products, coalesce(qualifying_share, 1), NA_real_),
      modeled_semi_qualifying_basis = if_else(hts10 %in% semi_products,
        if_else(is.na(qualifying_share), 'upper_bound_missing_calibration', 'configured_share'), NA_character_),
      modeled_semi_end_use_exemption_share = if_else(hts10 %in% semi_products, end_use_exemption_share, NA_real_),
      heading_232_rate = if_else(hts10 %in% semi_products,
        heading_232_rate * modeled_semi_qualifying_share * (1 - end_use_exemption_share), heading_232_rate)
    ) %>% select(-qualifying_share)
}


restore_s232_semiconductor_model <- function(rates, heading_rates, semi_products, cfg) {
  if (!length(semi_products)) return(rates)
  if (!length(cfg$required_shipment_facts) || is.null(cfg$scope_source))
    stop('Missing semiconductor scope evidence')
  metadata <- c('published_rate_232_semiconductors', 'modeled_semi_qualifying_share',
    'modeled_semi_qualifying_basis', 'modeled_semi_end_use_exemption_share')
  if (!all(metadata %in% names(heading_rates))) stop('Missing semiconductor model inputs')
  scoped <- heading_rates %>% filter(hts10 %in% semi_products) %>%
    select(hts10, .semi_heading_rate = heading_232_rate, all_of(metadata))
  facts_json <- as.character(jsonlite::toJSON(unname(unlist(cfg$required_shipment_facts))))
  if (!'published_rate_232' %in% names(rates)) rates$published_rate_232 <- NA_real_
  # Join at the final grid grain too: zero-model-duty products may only have
  # acquired rows during grid expansion, after the first heading lookup.
  rates %>% select(-any_of(metadata)) %>%
    left_join(scoped, by = 'hts10', relationship = 'many-to-one') %>%
    mutate(
      rate_232 = if_else(!is.na(.semi_heading_rate), .semi_heading_rate, rate_232),
      deriv_type = if_else(!is.na(.semi_heading_rate), NA_character_, deriv_type),
      deriv_ch99_code = if_else(!is.na(.semi_heading_rate), NA_character_, deriv_ch99_code),
      deriv_content_scaled = if_else(!is.na(.semi_heading_rate), FALSE, coalesce(deriv_content_scaled, FALSE)),
      # Note 39(b)/(d), CSMS 67400472. Published 25% is conditional, not the
      # duty for every shipment in this code. Do not copy an aggregate share.
      # The posted heading rate (see retain_published_rate_232), not the
      # qualifying-share x end-use model held in rate_232.
      published_rate_232 = if_else(!is.na(.semi_heading_rate) & is.na(published_rate_232),
                                   published_rate_232_semiconductors, published_rate_232),
      statutory_rate_232 = if_else(!is.na(.semi_heading_rate), NA_real_, statutory_rate_232),
      shipment_232_scope_status = if_else(!is.na(.semi_heading_rate), 'needs_inputs', NA_character_),
      shipment_232_required_facts_json = if_else(!is.na(.semi_heading_rate), facts_json, NA_character_),
      shipment_232_scope_source = if_else(!is.na(.semi_heading_rate), cfg$scope_source, NA_character_),
      s232_scope_default = if_else(!is.na(.semi_heading_rate), cfg$scope_default %||% 'applied', NA_character_),
      s232_scope_citation = if_else(!is.na(.semi_heading_rate), cfg$scope_citation %||% NA_character_, NA_character_)
    ) %>% select(-.semi_heading_rate)
}

# A configured product list is authoritative for extraction. An empty revision
# match is not permission to widen to fallback prefixes, and a missing source
# must not become an empty program or an invented blanket scope.
match_s232_heading_products <- function(products, cfg, root = here::here()) {
  product_codes <- if (is.data.frame(products)) products$hts10 else products
  if (anyNA(product_codes) || any(!grepl('^[0-9]{10}$', product_codes))) stop('Invalid revision product inventory')
  source_path <- NULL
  if (!is.null(cfg$products_file)) {
    source_path <- file.path(root, cfg$products_file)
    if (!file.exists(source_path)) stop('Configured Section 232 product source missing: ', cfg$products_file)
    source <- readr::read_csv(source_path, col_types = readr::cols(.default = readr::col_character()), show_col_types=FALSE)
    if (!'hts10' %in% names(source)) stop('Section 232 product source requires scope codes in hts10')
    codes <- source$hts10
  } else {
    codes <- unlist(cfg[['prefixes']])
    if (!is.null(cfg$prefixes_file)) {
      if (length(codes)) stop('Ambiguous Section 232 scope: use one explicit source, not inline plus file prefixes')
      source_path <- file.path(root, cfg$prefixes_file)
      if (!file.exists(source_path)) stop('Configured Section 232 prefix source missing: ', cfg$prefixes_file)
      codes <- c(codes, trimws(readLines(source_path, warn=FALSE)))
    }
  }
  codes <- unique(codes)
  if (!length(codes) || anyNA(codes) || any(!grepl('^([0-9]{2}|[0-9]{4}|[0-9]{6}|[0-9]{8}|[0-9]{10})$',codes)))
    stop('Empty or invalid Section 232 legal scope')
  matches <- lapply(codes,function(code) {
    hits <- product_codes[startsWith(product_codes,code)]
    data.frame(hts10=hits,scope_code=rep(code,length(hits)),scope_grain=rep(if(nchar(code)==10)'exact_hts10' else 'prefix',length(hits)))
  })
  matches <- do.call(rbind,matches)
  list(products=sort(unique(matches$hts10)),matches=matches,
    source_path=if(is.null(source_path)) 'config/policy_params.yaml' else if(!is.null(cfg$products_file)) cfg$products_file else cfg$prefixes_file,
    source_sha256=if(is.null(source_path)) digest::digest(file=file.path(root,'config/policy_params.yaml'),algo='sha256') else digest::digest(file=source_path,algo='sha256'))
}


# The posted Chapter 99 rate a conditional-scope line owes once the shipment
# meets its scope facts. Every scope marker calls this BEFORE it blanks
# statutory_rate_232, so the determination (attach_duty_provenance) can state
# the published rate instead of falling back to rate_232, which carries
# modelled adjustments: 8708.30.50.90 from China published 23.76%, the 25%
# heading rate less the 3.75% x 33% US-assembly credit. The first marker to
# reach a row wins; a later marker finds statutory_rate_232 already blank.
retain_published_rate_232 <- function(rates, rows) {
  if (!'published_rate_232' %in% names(rates)) rates$published_rate_232 <- NA_real_
  rows <- rows & is.na(rates$published_rate_232)
  rates$published_rate_232[rows] <- rates$statutory_rate_232[rows]
  rates
}

# A §232 program whose duty turns on facts: which ones, and where that is stated.
# Polysilicon goods (Proclamation 11052, U.S. note 42) keep the ad valorem heading
# 'applied' beside the per-unit duty; either way the total is unknown.
mark_s232_unsettled_scope <- function(rates, products, cfg) {
  if (!length(products)) return(rates)
  if (!length(cfg$required_shipment_facts) || is.null(cfg$scope_source) || !cfg$scope_citation %in% UNSETTLED_S232_SCOPES)
    stop('Missing Section 232 scope evidence')
  rows <- rates$hts10 %in% products
  for (column in c('shipment_232_scope_status','shipment_232_required_facts_json','shipment_232_scope_source',
                   's232_scope_default','s232_scope_citation'))
    if (!column %in% names(rates)) rates[[column]] <- NA_character_
  rates$shipment_232_scope_status[rows] <- 'needs_inputs'
  rates$shipment_232_required_facts_json[rows] <- as.character(jsonlite::toJSON(unname(unlist(cfg$required_shipment_facts))))
  rates$shipment_232_scope_source[rows] <- cfg$scope_source
  rates$s232_scope_default[rows] <- cfg$scope_default
  rates$s232_scope_citation[rows] <- cfg$scope_citation
  rates
}

# One Chapter 99 rule whose duty the row cannot settle, as attach_duty_provenance()
# appends it (leading comma included). `terms` is the rate as the heading states it.
unsettled_rule <- function(ch99_code, authority, program, terms, facts, scope_citation) {
  paste0(',{"ch99_code":"', ch99_code, '","authority":"', authority, '","program":"', program,
         '","status":"potentially_applicable_requires_more_facts","stacking_class":"additive",', terms,
         ',"scope_citation":"', scope_citation, '",', facts, '}')
}

# The heading's own printed rate, e.g. "... + $0.38/watt".
heading_rate_text <- function(codes, ch99_data) {
  text <- ch99_data$general_raw[match(codes, ch99_data$ch99_code)]
  if (anyNA(text)) stop('Heading without a printed rate: ', paste(unique(codes[is.na(text)]), collapse = ', '))
  paste0('"rate_type":"surcharge","rate_text":"', gsub('"', '\\\\"', text), '"')
}

# The per-kilogram and per-watt headings of note 42 that reach each product.
s232_polysilicon_quantity_duties <- function(products, cfg, ch99_data, countries) {
  out <- purrr::map_dfr(cfg$quantity_duties, function(duty) {
    hits <- products[Reduce(`|`, lapply(duty$prefixes, function(p) startsWith(products, p)), FALSE)]
    tidyr::expand_grid(hts10 = hits, ch99_code = unlist(duty$ch99_codes)) %>%
      mutate(quantity_fact = duty$quantity_fact)
  })
  if (!nrow(out)) return(NULL)
  terms <- heading_rate_text(out$ch99_code, ch99_data)
  if (!all(grepl('\\$[0-9.]+/(kg|watt)"$', terms))) stop('Polysilicon per-unit heading is not a per-unit rate')
  # The same question that decides the percentage on these numbers decides this duty.
  asked <- Reduce(`|`, lapply(cfg$needs_fact$prefixes, function(p) startsWith(out$hts10, p)), rep(FALSE, nrow(out)))
  first <- ifelse(asked, paste0(paste(unlist(cfg$needs_fact$required_shipment_facts), collapse = '","'), '","'), '')
  out %>%
    mutate(rule = unsettled_rule(ch99_code, 'section_232', 's232_polysilicon_per_unit', terms,
      paste0('"missing_facts":["', first, quantity_fact, '","polysilicon_first_sale_price_condition"]'), 's232_polysilicon_scope')) %>%
    select(hts10, ch99_code, rule) %>%
    tidyr::expand_grid(country = countries)
}

# Section 301 maritime duties (U.S. note 31(k)-(l)). 9903.91.12 reaches intermodal
# chassis and their parts, 9903.91.14 ship-to-shore gantry cranes of China or with
# Chinese components or ownership. Their tariff numbers also hold every other
# trailer part and gantry crane, so none of them is settled by the row.
s301_maritime_duties <- function(matches, ch99_data, countries) {
  m <- matches %>% filter(program == 'maritime') %>% distinct(hts10, ch99_code, country_scope)
  if (!nrow(m)) return(NULL)
  m %>%
    mutate(rule = unsettled_rule(ch99_code, 'section_301', 's301_maritime', heading_rate_text(ch99_code, ch99_data),
      '"required_user_inputs":["section301_maritime_product_origin_components_ownership"]', 's301_maritime')) %>%
    tidyr::expand_grid(country = countries) %>%
    filter(country_scope == 'all' | country_scope == country) %>%
    select(hts10, ch99_code, rule, country)
}

# Listed numbers that also hold goods their heading does not reach, named in the
# program's `needs_fact`: the duty each origin would owe if the article is one of
# them, as a rule that needs the fact.
s232_fact_duties <- function(rates, program, cfg) {
  ask <- cfg$needs_fact
  if (!length(ask$prefixes)) return(NULL)
  rows <- rates %>% filter(grepl(paste0('^(', paste(unlist(ask$prefixes), collapse = '|'), ')'), hts10), rate_232 > 0)
  if (!nrow(rows)) return(NULL)
  floor <- if ('floor_rate_232' %in% names(rows)) rows$floor_rate_232 else rep(NA_real_, nrow(rows))
  if (anyNA(rows$ch99_src_232)) stop('Section 232 duty without its heading: ', program)
  rows %>%
    mutate(rule = unsettled_rule(ch99_src_232, 'section_232', program,
      paste0('"statutory_rate":', format(round(rate_232, 8), trim = TRUE, scientific = FALSE, drop0trailing = TRUE),
             ',"rate_type":"', ifelse(is.na(floor), 'surcharge', 'floor_static'), '"',
             ifelse(is.na(floor), '', paste0(',"floor_rate":', floor)), ',"duty_basis":"full_value"'),
      paste0('"required_user_inputs":["', paste(unlist(ask$required_shipment_facts), collapse = '","'), '"]'), ask$scope_citation)) %>%
    select(hts10, country, ch99_code = ch99_src_232, rule)
}

# How a listed automobile-parts provision is shown before its use is known.
# 'applied' (confirm the use) for vehicle-specific provisions; 'potential'
# (outside the total) for the general-purpose provisions in the reviewed
# defaults file, where most entries are not parts of passenger vehicles or
# light trucks (note 33(h)(ii), 9903.94.06). An HTS number matched by any
# vehicle-specific provision stays 'applied'.
s232_auto_parts_scope_default <- function(hts10, cfg, scope_matches = NULL, root = here::here()) {
  out <- rep('applied', length(hts10))
  if (is.null(cfg$scope_defaults_file) || is.null(scope_matches) || !nrow(scope_matches)) return(out)
  path <- file.path(root, cfg$scope_defaults_file)
  if (!file.exists(path)) stop('Automobile-parts scope defaults missing: ', cfg$scope_defaults_file)
  defaults <- readr::read_csv(path, col_types = readr::cols(.default = readr::col_character()), show_col_types = FALSE)
  if (!all(c('scope_code', 'default') %in% names(defaults)) || any(!defaults$default %in% c('applied', 'potential')))
    stop('Invalid automobile-parts scope defaults')
  m <- scope_matches[scope_matches$hts10 %in% hts10, c('hts10', 'scope_code')]
  m$potential <- m$scope_code %in% defaults$scope_code[defaults$default == 'potential']
  all_potential <- tapply(m$potential, m$hts10, all)
  hit <- hts10 %in% names(all_potential)[all_potential]
  out[hit] <- 'potential'
  out
}

# Proclamation 10908 Annex I, note 33(g)/(h)(ii): listed HTS provisions
# remain conditional on passenger-vehicle/light-truck parts use. Preserve the
# aggregate projection, but do not publish it as a shipment's statutory duty.
mark_s232_auto_parts_scope <- function(rates, parts_candidates, cfg, scope_matches = NULL, root = here::here()) {
  if(!length(parts_candidates)) return(rates)
  if(!length(cfg$required_shipment_facts) || is.null(cfg$scope_source))
    stop('Missing automobile-parts scope evidence')
  rows <- rates$hts10 %in% parts_candidates
  for (column in c('shipment_232_scope_status','shipment_232_required_facts_json','shipment_232_scope_source',
                   's232_scope_default','s232_scope_citation'))
    if(!column %in% names(rates)) rates[[column]] <- NA_character_
  # A previously recorded conditional semiconductor action is evaluated first;
  # both candidates survive in authority_product_candidates for reevaluation.
  fresh <- rows & is.na(rates$shipment_232_scope_status)
  rates$shipment_232_scope_status[fresh] <- 'needs_inputs'
  rates$shipment_232_required_facts_json[fresh] <- as.character(jsonlite::toJSON(unname(unlist(cfg$required_shipment_facts))))
  rates$shipment_232_scope_source[fresh] <- cfg$scope_source
  rates$s232_scope_default[fresh] <- s232_auto_parts_scope_default(rates$hts10[fresh], cfg, scope_matches, root)
  rates$s232_scope_citation[fresh] <- cfg$scope_citation %||% NA_character_
  rates <- retain_published_rate_232(rates, rows)
  rates$statutory_rate_232[rows] <- NA_real_
  if('statutory_rate_232_auto' %in% names(rates)) rates$statutory_rate_232_auto[rows] <- NA_real_
  rates
}
