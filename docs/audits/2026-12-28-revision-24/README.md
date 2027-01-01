# Revision 24 and the 2027 horizon

Prepared December 28, 2026. Production's rate rows ended on 2026-12-31 and stopped at Revision 23. This change
registers Revision 24, extends the series to 2027-12-31, and states the law of each 2027 day the sources already fix.

Sources and hashes are in `source-manifest.json`; the row diff against Revision 23 is `json-row-diff.json`.

## Revision 24

The [change record](change_record.txt) lists the Section 232 polysilicon duties and four Chapter 98 items (note 6(g)(i)
and three errata). No Chapter 1-97 rate changes. Every polysilicon item is effective December 4, 2026, three days before
the release, so `policy_effective_date` is 2026-12-04 and Revision 23 ends on December 3.

| Heading | Rate | Goods |
| --- | --- | --- |
| 9903.45.40 | + 15% | polysilicon ingots, doped wafers and compounds, photovoltaic cells and modules |
| 9903.45.41 | 15% including column 1 | the same, from the EU, Japan, South Korea, Taiwan, Switzerland, Liechtenstein |
| 9903.45.42 | + 10% | the same, from the United Kingdom |
| 9903.45.43, .47 | + $21/kg | polysilicon not in ingot form (no ad valorem rate) |
| 9903.45.44, .48 | + $100/kg | ingots, doped wafers and compounds |
| 9903.45.45, .49 | + $0.22/watt | photovoltaic cells |
| 9903.45.46, .50 | + $0.38/watt | photovoltaic modules |

A row holds no weight or wattage. The ten covered HTS numbers carry the ad valorem rate, the per-unit headings as rules
that need the quantity, and **no total** (`calc_status = needs_manual_review`, `total_rate` null). Note 52(f)(9) takes
these articles out of the forced-labor duties. Heading 9903.05.07 does not name them, so Brazil's 25% stays.

## Dated changes inside the horizon

Read from the Revision 24 Chapter 99 text and from Federal Register searches for documents that name a date in 2027 or
later: tariff proclamations and orders since January 2025, and USTR, BIS, CBP and Commerce tariff notices since October
2025. The searches match on terms, so an instrument worded differently would be missed. CBP messages (CSMS) are not
covered.

| Date | Change | Source | In the rows |
| --- | --- | --- | --- |
| 2027-01-01 | Upholstered wooden furniture 25% to 30%; kitchen cabinets and vanities 25% to 50%; not for the agreement countries | Proclamation 11000 clause (1), 91 FR 1039. The HTS still prints 25% | yes |
| 2027-01-01 | Nicaragua, all products: 0% to 10% (15% in 2028); CAFTA-DR originating goods excepted | U.S. note 29(b), 90 FR 60850 | yes |
| 2027-01-10 | The 178 exclusions of 9903.88.69 and .70 have ended (last day January 9) | 91 FR 72610 | yes |
| 2027-01-10 | Maritime duties of 9903.91.12 and .14 begin, + 100% | 91 FR 72608 | yes, as a rule that needs facts: no rate, and no total from that day (below) |
| 2027-02-09 | Section 232 drone components begin | Proclamation 11055 | no: the drone headings (9903.08.21-.26) are not in the table at all |
| 2027-04-18 | The crane contract heading 9903.91.16 stops covering new entries | heading text | no: that heading is not modeled |
| 2027-06-23 | 9903.91.05 (China, 50%) rises by an amount not yet announced | U.S. note 31(f)(ii) | yes: no statutory rate and no total from that day |
| 2027-08-15 | Quartz quota tiers step from 25% / 50% to 23% / 49% | U.S. note 41(e) | yes: both years listed, each with its dates |
| 2027-12-31 | Last day of the 15% tier of note 16 (Annex III) | 91 FR 34085 | the horizon ends that day |

Not changes: AGOA and the Haiti preferences were extended to December 31, 2028 (Public Law 119-103, sections 2008 and
2009). A refined copper duty from 2027 was only a recommendation (Proclamation 10962); no later proclamation imposes it
(superseded: one signed on December 30 does, see ../2026-12-31-2027-basic).

Lapsing on December 31, 2026 and not modeled: the Israel (subchapter VIII), Colombia (XVIII) and Korea (XX) quota
provisions of Chapter 99, and the additional Argentine beef quota (9903.54.01). Special-rate text that points to them is
carried as Revision 24 prints it.

## Duties a row cannot settle

Where neither the tariff number nor the origin decides whether a duty is owed, or how much, the row states the duty as a
rule that names the facts, adds nothing for it to any rate, and carries no total (`additional_duty_unsettled`).

- **Ship-to-shore gantry cranes, 9903.91.14.** U.S. note 31(l) covers cranes configured as a high- or low-profile steel
  superstructure and designed to unload intermodal containers, that are products of China, contain listed Chinese
  components, or come from a Chinese-owned maker. The only tariff number is 8426.19.00.00, "Other", for every origin.
- **Intermodal chassis, 9903.91.12.** Note 31(k) covers chassis, their subassemblies and parts, of China. The numbers are
  8716.39.00.90, 8716.90.30 and 8716.90.50, which also hold other trailers and their parts (heading 9903.91.13). No
  number is chassis alone.
- **Polysilicon, 9903.45.40-.50.** Every number also owes a duty per kilogram or per watt, so none has a total. On the
  numbers that are polysilicon goods by name, the ad valorem heading stays applied. On four it is a question too: 2804.61.00
  also holds polysilicon that is not an ingot, which owes $21/kg and no percentage (note 42(a)(i)), and 2804.61.00,
  3818.00.00.91, 8541.42.00.80 and 8541.43.00.80 also hold goods not made from polysilicon, which owe neither (note 42(e)).
- **Kitchen cabinets, 9903.76.03,** only where `needs_fact` in `config/policy_params.yaml` lists the number.

Before this change the tracker put the maritime 100% inside the total. Rows built earlier still do, for the one day the
duty was in force (November 9, 2025).

Every rule in the build was then searched for the same fault: a duty that starts or rises in these windows, turns on
facts, and is inside a stated total. The two maritime headings were the only ones.

## Why 2027-12-31

SAIL's row picker (`findRateForDate`) ignores `valid_until`. It reads the newest row through December 31 of that row's
`effective_date` year. Two consequences, both now built in:

- every January 1 opens a window of its own, whether or not a law changes that day (`revision_legal_segments`);
- a horizon that ends mid-year would still be answered to December 31 by the row before it, so the last covered day is a
  December 31 and each dated change is its own window.

The windows are: Revision 23 from 2026-11-10 and 2026-11-12; Revision 24 from 2026-12-04, 2027-01-01, 2027-01-10 and
2027-06-23. The 2026-11-12 split is the shipment contract's `audit_until`, which this change leaves where it was: the
executable shipment rules do not cover polysilicon or anything after that date.

## What can still change before or after January 1

- Last year's wood increase was postponed by a proclamation signed on December 31. If that happens again, change or
  remove `rate_steps` in `config/policy_params.yaml` and rebuild Revision 24.
- The 2027 Basic edition was not published on December 28. It is a new revision and needs its own build.
- Two claimed Japan rates have stepped down every January 1 since 2020: 1704.10.00.00 (now 1.2%) and 1704.90.10.00 (now
  1.35%). The 2027 rates are not in Revision 24, so the rows keep the 2026 ones until the 2027 Basic edition.
- Section 301 actions proposed on December 3 and a proposed Brazil change have hearings in January. None is in force.

## Corrected on the way

- The agreement rates for wood (9903.76.20-.24) were not applied: the parser names origins by census code and the engine
  looked them up by ISO code, and only the first EU member was read. Rows from the EU, Japan, Korea, Taiwan and the United
  Kingdom carried 25%. Fixed for the revisions built from here on; earlier revisions keep the old value until rebuilt.
- The same lookup fails for automobiles and parts (9903.94.31-.69). **Not fixed here.**
- Mobile industrial equipment (note 16(c)(xi), 92 numbers) carried + 25% from every origin. The 37 origins heading
  9903.82.22 names owe 15% in total since June 8, 2026 (Proclamation 11032 clause 2(b)): the daily rates chose the metals
  rate by list alone, and only the shipment rules read that heading. The rows now state it as a floor, like list (x).
  Revisions 10 to 22 keep the old value until rebuilt.
- Origins without normal trade relations owe + 25% on lists (ix) and (x) (9903.82.12; 9903.82.17 for Russia and list (x)).
  The rows give them the 15% floor against Column 2, which is 0, 5 or 15%. **Not fixed here.**
- `effective_date` could be left empty when a revision's first rows come from the empty schema.

Tests: `tests/test_rates_2027.R`, `tests/test_s232_xi_partner_rates.R`, `tests/python/test_section301_sources.py`, and
`scripts/check_rates_windows.mts`, which asks SAIL's own picker for each date on built rows or on production.
