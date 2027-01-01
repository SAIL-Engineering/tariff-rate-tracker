"""Which HTS revisions are built from their own notes: 2025 and later.

The same rule as src/revision_ids.R, for the Python extractors.
"""
import re

SOURCE_BOUND_FROM_YEAR = 2025


def is_source_bound_revision(revision: str) -> bool:
    m = re.fullmatch(r'(\d{4})_(?:basic|rev_\d+)', revision or '')
    return bool(m) and int(m[1]) >= SOURCE_BOUND_FROM_YEAR
