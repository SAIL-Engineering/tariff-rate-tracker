# The archive listings read exports only: the retrieval record written beside each
# download (hts_2026_rev_24.json.source.json) is never listed as a revision.
source('src/helpers.R')
dir <- tempfile('hts_archives_')
dir.create(dir)
for (f in c('hts_2026_basic.json', 'hts_2026_rev_24.json', 'hts_2026_rev_24.json.source.json',
            'hts_2026_basic.json.source.json', 'hts_2025_rev_32.json', 'hts_2025_rev_32.json.source.json',
            'notes_hts_2026_rev_1.json')) {
  writeLines('{}', file.path(dir, f))
}
stopifnot(identical(sort(list_available_revisions(dir, year = 2026)), c('basic', 'rev_24')))
stopifnot(identical(list_available_revisions(dir, year = 2025), 'rev_32'))
stopifnot(identical(sort(archive_json_files(dir)), c('hts_2025_rev_32.json', 'hts_2026_basic.json', 'hts_2026_rev_24.json')))
unlink(dir, recursive = TRUE)
cat('Tests: 3 passed, 0 failed\n')
