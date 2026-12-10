"""SAIL GTX's rules for a retrieval record, copied: check_source and OFFICIAL_HOSTS from its scripts/pea/hts_history.py.

The offline HTS history applies them to the .source.json this tracker writes beside each download
(usitc_native.download_hts_file), which the ship hands to SAIL GTX's append script. test_ship_history.py checks the
records the tracker writes against this copy, so a change to the record's shape fails here. Both repositories pin the
same hash of the copied text (SAIL_CHECK_SOURCE_SHA256 below; SAIL GTX's scripts/pea/tests/test_hts_history.py): when
SAIL GTX changes its rules, its own test fails until the pin moves, and this copy and pin move with it.
"""
from __future__ import annotations

import hashlib
import re
from typing import Any
from urllib.parse import urlparse

SAIL_CHECK_SOURCE_SHA256 = "f6b08f83a72245da8fe3c9307bbab5b5e8914cb54e5a84eb7626449e098cc132"

OFFICIAL_HOSTS = ('usitc.gov', 'www.usitc.gov', 'hts.usitc.gov')


class HistoryError(Exception):
    """A refusal with its reason."""


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def check_source(edition: str, raw: bytes, source: dict[str, Any]) -> None:
    """A source record names an official USITC address and the exact bytes being parsed."""
    if not isinstance(source, dict) or not isinstance(source.get('url'), str):
        raise HistoryError(f'{edition}: the source record has no url')
    url = urlparse(source['url'])
    if url.scheme != 'https' or url.hostname not in OFFICIAL_HOSTS:
        raise HistoryError(f'{edition}: source is not an official USITC export ({source["url"]})')
    if source.get('sha256') != sha(raw) or source.get('bytes') != len(raw):
        raise HistoryError(f'{edition}: the source record\'s checksum or size differs from the export')
    retrieved = source.get('retrieved_at')
    if retrieved is not None and not (isinstance(retrieved, str) and re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z', retrieved)):
        raise HistoryError(f'{edition}: retrieved_at must be an ISO UTC time or null, got {retrieved!r}')
