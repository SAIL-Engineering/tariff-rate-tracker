# 2027 Basic Edition

Prepared December 31, 2026. In force from January 1, 2027. This adds the revision `2027_basic`, the two Section 232
actions that start in January and that no edition prints yet, and three corrections found on the way.

Sources and hashes are in `source-manifest.json`, the row diff against Revision 24 in `json-row-diff.json`, and USITC's
[change record](change_record.txt) beside them. The proclamations are in `resources/legal_evidence/proclamation-2026-12-*`:
they were on whitehouse.gov and not yet in the Federal Register.

USITC dates the release 12/31/2026. The edition's duty changes are all dated January 1, 2027, which is the date registered.

## What changes, and when

| Date | Change | Source | In the rows |
| --- | --- | --- | --- |
| 2027-01-01 | Nicaragua + 10%: the only general rate the edition changes | note 29(b); heading 9903.89.01 | yes |
| 2027-01-01 | Refined copper (7403.11-.13, .19, .21, .22, .29.01) + 15%, every origin, full value, on top of special rates | proclamation of 2026-12-30, heading 9903.82.27 | yes; the edition does not print it |
| 2027-01-01 | Upholstered furniture 30%, kitchen cabinets 50%, except agreement countries | Proclamation 11000 | yes; the edition still prints 25% |
| 2027-01-01 | Japan, 1704.10.00 to 0.8% and 1704.90.10 to 0.9%; Colombia free on 88 numbers, Panama on 12 | Special column | carried as the edition prints it |
| 2027-01-01 | Rwanda and South Africa leave AGOA | proclamation of 2026-12-30 | `gn_program_countries.csv`; general note 16(a) still lists both |
| 2027-01-10 | The 178 exclusions of 9903.88.69/.70 have ended; maritime 9903.91.12/.14 begin (a question, no total) | 91 FR 72610, 72608 | yes |
| 2027-01-11 | Anthracite coal 2701.11.00: + 100%; UK + 10%; EU, Japan, Liechtenstein, South Korea, Switzerland, Taiwan 15% in total | proclamation of 2026-12-21, note 54, 9903.82.65-.67 | yes; the edition does not print it |
| 2027-06-23 | 9903.91.05 rises by an amount not announced | note 31(f)(ii) | yes: no total from that day |
| not set | Canadian passenger vehicles and core parts to 35% | proclamation of 2026-12-31, clause (4): the date comes from a Federal Register notice | **no: rebuild when the notice names the date** |

The edition also deletes the quota provisions of Chapter 99 subchapters XV, XVII, XVIII and XX (232 rows). None is modeled.

Refined copper leaves the forced-labor duties (note 52(f)(1) as amended) and stays inside Brazil's 25% (note 50(a)(vi)
is not amended); anthracite stays inside both. Neither changes a rate: all eight subheadings are already on both lists of
products those duties exclude.

## Windows and rows

Revision 23: 2026-11-10, 2026-11-12. Revision 24: 2026-12-04 only, to December 31. 2027 Basic: 2027-01-01, 01-10, 01-11
and 06-23, to 2027-12-31.

## Corrected on the way

- **Revision names.** About 30 places accepted only ids that start with 2025 or 2026. For a 2027 edition most stopped the build;
  the China Section 301 step would have used the pre-2025 product lists without a word. One test now answers it
  (`src/revision_ids.R`, `.py`). The `scripts/audit_*.py` tools still read 2025 and 2026 only; the build does not run them.
- **Split numbers.** Note 16 keeps naming a statistical number after it is split. On January 1 that would have dropped the
  metals duty from 7616.99.5155/.5191 (50%) and 8536.90.8540/.8590 (25%). Numbers split on July 1, 2026 had already
  lost it: pump parts 8413.91.9055/.9060/.9096 (from China, 26.25% in total against 50% in Revision 10) and machines
  8479.89.9599. 8708.29.5160 and 8479.90.9596 were split too and kept theirs through another list. A listed number that left the schedule
  now stands for the numbers USITC's change record moved its goods to (`resources/hts_statistical_transfers.csv`, made by
  `statistical_transfers.py`). Each of these successors takes goods only from listed numbers.
  This reads the duty as following the goods: a 484(f) split does not amend a proclamation.
- **USMCA and the metals duties.** The daily rates lowered 9903.82.02-.26 by the USMCA share on goods of Canada and Mexico
  outside chapters 72, 73 and 76 (Mexican copper bars, 7407.10.30, stated 0%). Note 16(b) collects those duties "in
  addition to any special rate of duty". They are now stated in full, and the 15% total of 9903.82.10 stays a total when
  USMCA removes column 1. The unclaimed (statutory) rates were right. Budget Lab upstream made the same correction
  (7dcf23b4).

Revisions 5 to 22 keep the last two faults until they are rebuilt; this build covers Revision 23 on.

The shipment contract's `audit_until` stays at 2026-11-12. It bounds the executable shipment rules, which the rates
build does not write, and not the daily rates.

Tests: `tests/test_hts_2027_basic.R` runs the edition through the build's own path for every origin;
`scripts/check_rates_windows.mts` checks built rows, and production after a push.
