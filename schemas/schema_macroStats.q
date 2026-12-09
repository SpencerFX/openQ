//====================================================================
// Directory: schemas/schema_macroStats.q
//
// About:
// Schema for the G10-currency macro rates HDB (C:/data/macroStats),
// built by modules/ingest/macroStats/ from each currency's own central
// bank (or its designated benchmark administrator) - no scraping of
// HTML in the fragile sense: every source below is either a documented,
// key-free REST/CSV API or a stable flat-file CSV export, verified
// against a live response when this module was built (2026-10-16), not
// guessed. Like schema_calendar.q, this archive is openQ-owned - this
// file is both the on-disk table shape AND the CSV loader's type source
// (load_macroStats.q derives its parse-type string from this table's
// `meta`, same convention as load_yfinance.q/load_calendar.q).
//
// Table:
//   macroRate - one row per (date, currency, seriesId) observation of
//               either a central bank's administered policy rate or a
//               short-term money-market reference rate for that
//               currency. Partitioned by date (the observation date;
//               virtual `date` column, same convention as schema_
//               calendar.q's econCal and schema_retail.q's trade).
//
// Columns:
//   currency   -> ISO 4217 code, one of the 10 G10 currencies: USD EUR
//                 JPY GBP CHF CAD AUD NZD SEK NOK
//   seriesType -> `policyRate (the central bank's own administered
//                 rate - what gets set at a rate decision), `moneyMarket
//                 (a market-observed OVERNIGHT reference rate -
//                 SOFR/ESTR/SONIA/SARON/CORRA/TONA/etc.), `termRate (a
//                 money-market rate beyond overnight - EURIBOR 3M, SARON
//                 1W-6M, T-bills, bank bills/NCDs, OIS, BOJ 3M call
//                 rate), `govBondYield (a government bond/gilt yield at
//                 a given tenor), `bankRate (a bank-facing posted rate -
//                 prime rate, deposit rates by term, loan rates, SNB
//                 sight-deposit/special rates) or `spread (a derived
//                 curve spread, e.g. US 10Y-2Y)
//   seriesId   -> the source's own series code (kept verbatim, e.g.
//                 `DFF, `SOFR, `V39079, `IUDBEDR - see each fetcher in
//                 modules/ingest/macroStats/py/fetch_sources.py for
//                 exactly what each code means and where it's
//                 documented)
//   rate       -> the rate, in percent (e.g. 4.5 = 4.50%) - named `rate`,
//                 not `value`: `value` is a locked q builtin and cannot
//                 be used as a column name in this table-def syntax
//                 ('assign at parse time - confirmed empirically)
//   unit       -> `pct for every row today; kept as a column (not
//                 hard-coded) in case a future series needs another
//                 unit
//   sourceOrg  -> which institution/API this came from: `FRED `ECB
//                 `BOE `BOJ `SNB `BOC `RBA `NORGESBANK (RBNZ and
//                 Riksbank are NOT yet wired - see the module README's
//                 "Known gaps" section; no fabricated endpoint was
//                 shipped for either)
//   collectedAt-> when the ingest pipeline pulled this row (not the
//                 same as the observation date - a source can backfill
//                 or revise a prior date's value on a later pull)
//
// Namespaces:
//   (none of its own - .oq.schema.tables[] is the only convention this
//   file participates in, same as every other schema_*.q)
//====================================================================
.oq.schema.info.loaded:0b;

// Partitioned by date - `date` is virtual (supplied by the partitioned-DB
// loader), so it's absent here, same as schema_calendar.q's econCal.
macroRate:([] currency:`symbol$(); seriesType:`symbol$(); seriesId:`symbol$();
  rate:`float$(); unit:`symbol$(); sourceOrg:`symbol$(); collectedAt:`timestamp$());

//@func   | .oq.schema.tables
//@return | 11 | List of table names in this HDB
//@desc
//The G10 macro-rates archive's table set
//@desc
.oq.schema.tables:{[] enlist `macroRate};

.oq.schema.info.loaded:1b;
