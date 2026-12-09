//====================================================================
// Directory: schemas/schema_fxResearch.q
//
// About:
// Schema for the bank-FX-research HDB (C:/data/fxResearch), built by
// modules/ingest/fxResearch/ from two public, no-login research-note
// listings (MUFG Research /fx/, ING Think /market/fx/). openQ-owned,
// same convention as schema_calendar.q: this file is both the on-disk
// table shape AND the CSV loader's type source (load_fxResearch.q
// derives its parse-type string from `meta`).
//
// Tables:
//   fxNote      - one row per published research note/article. Metadata
//                 only (title/author/category/url) - no currency
//                 attribution here, that's fxSentiment's job. Partitioned
//                 by date (= publish date, UTC); `date` is virtual, same
//                 as schema_calendar.q's `econCal`.
//   fxSentiment - one row per (note, currency-or-pair) the note actually
//                 discusses, scored by modules/ingest/fxResearch/py/
//                 sentiment.py's lexicon-based heuristic scorer (NOT a
//                 trained model - transparent, word-list-driven, meant to
//                 be tuned/replaced once there's real signal to validate
//                 against). A note mentioning both EUR/USD as a pair AND
//                 JPY standalone gets 2 rows: one keyed `EURUSD`, one
//                 keyed `JPY` - see sentiment.py's header for exactly how
//                 currency/pair mentions get segmented and attributed.
//   fxAnalyst   - one row per (note, named analyst, currency-or-pair) -
//                 WHO at WHICH bank said WHAT about WHICH currency.
//                 DERIVED, not scraped: built by
//                 modules/ingest/fxResearch/q/build_fxAnalyst.q straight
//                 from fxNote JOIN fxSentiment (author<>"" rows only) -
//                 no separate crawl, since no source here exposes a
//                 richer per-analyst attribution than its own `author`
//                 field already captures. `quote` is fxSentiment's own
//                 per-currency `snippet`: since every source here is a
//                 first-party bank research note (the analyst's own
//                 written text), not third-party reporting, that
//                 scored sentence IS the analyst's own words, not a
//                 paraphrase. `analystPosition` is populated only where
//                 a source's docstring documents a confirmed title
//                 (CIBC/Scotiabank's hardcoded single byline, Investec's
//                 structured name+jobTitle pairs) - blank everywhere
//                 else rather than guessed. See build_fxAnalyst.q's own
//                 header for the exact per-source splitting rules.
//
// noteId: both source sites give every note a unique URL but no numeric
// id - noteId is a stable hash of that URL (py/common.py's noteIdOf),
// so the same note re-scraped always gets the same id. It's the join key
// between fxNote and fxSentiment (one-to-many), and across date
// partitions from fxSentiment back to its owning fxNote.
//
// fxAnalystExternal - DELIBERATELY SEPARATE from everything above, and
// NOT in .oq.schema.tables[] (every generic tool driven by that list -
// core/eod.q, core/housekeeping.q, replay.q, generator.q - assumes a
// date-partitioned table; this one isn't, on purpose, see below). A
// single flat/splayed table living directly under the HDB root
// (C:/data/fxResearch/fxAnalystExternal). Four distinct provenances
// feed it, told apart by `sourceType`:
//   `GoogleAIOverview - hand-entered via q/load_fxAnalystExternal.q from
//     a reviewed CSV built from pasted Google AI Overview answers
//     relaying a quote attributed to a named bank analyst via some
//     THIRD-PARTY outlet (Reuters, Bloomberg, Moneycontrol, Kitco,
//     LinkedIn, ...) - never the bank's own site, and never with a
//     stable `url` to re-fetch or verify against (always blank for
//     these rows). Google's AI Overview UI carries a standing "AI
//     responses may contain mistakes" disclaimer, which this data
//     inherits.
//   `ExchangeRatesUK - actually SCRAPED, by py/scrape_exchangeratesuk.py
//     from exchangerates.org.uk/news (a real site permitting crawling -
//     see that script's own header), which itself paraphrases bank
//     research and quotes named analysts inline (e.g. "Derek Halpenny,
//     MUFG's head of research..., says: ..."). Still third-party, not
//     the bank's own site, hence still external and not in `fxAnalyst` -
//     but with a real article `url` and a real `citedDate`, both
//     verifiable, unlike the AI-Overview rows.
//   `Reuters / `Bloomberg - SCRAPED off the Internet Archive Wayback
//     Machine by py/scrape_reuters_wayback.py / scrape_bloomberg_wayback.py
//     (general FX/macro wire reporting, 2018-2026 backfill), joined
//     noteId-to-noteId against each one's own *_sentiment.csv and
//     flattened to this table's shape by py/build_external_stage.py.
//     Unlike ExchangeRatesUK, these articles are general wire
//     journalism, not a quote attributed to one named bank analyst -
//     `bank`/`analystName`/`analystPosition` are deliberately left
//     blank rather than populated from the article's own byline (that
//     byline is the REPORTER who wrote the piece, e.g. Bloomberg's
//     "Joe Mayes", not a bank analyst being quoted - putting a
//     reporter's name in `analystName` would misrepresent them as a
//     quoted analyst). `quote` is fxSentiment's own per-currency scored
//     snippet; `citedDate` is the article's real publish date recovered
//     from the Wayback capture (never `approxAge` for these two).
// `bank`/`analystName`/`analystPosition`/`currency`/`quote` mirror
// fxAnalyst's own columns for easy side-by-side use. `citedOutlet` is
// who actually published the quote; EITHER `citedDate` (a real calendar
// date) OR `approxAge` (a source's own relative-time label verbatim,
// e.g. "6 months ago" - never converted to a fabricated precise date)
// gives when. `capturedDate` is the one date that's always real: when
// the row was entered here.
//
// centralBanks - official central-bank speeches/remarks (Fed, ECB, BOE,
// BOC, SNB, RBA, BOJ - each via its own modules/ingest/fxResearch/py/
// scrape_<bank>.py), kept as its OWN date-partitioned table (IS in
// .oq.schema.tables[] below) rather than folded into fxNote/fxSentiment/
// fxAnalyst - these are a structurally different provenance (an
// official institution's own remarks, not a commercial bank's research
// desk) that the dashboard/analytics side may want to filter or weight
// separately from fxAnalyst's bank-research population. One row per
// (speech, currency-or-pair) mentioned, same denormalized shape
// fxSentiment itself uses (a note mentioning 0 tracked currencies
// contributes no row at all, same tradeoff fxAnalyst's own note+
// sentiment join already makes) - built by py/build_centralBanks_stage.py
// joining each bank's own *_notes.csv/*_sentiment.csv pair on noteId.
// `centralBank` is the institution (FederalReserve/ECB/BankOfEngland/
// BankOfCanada/SNB/RBA/BankOfJapan); `speaker` is that note's own
// `author` field VERBATIM - some scrapers already bake a role into that
// one string ("Governor Tiff Macklem", "UEDA Kazuo (Governor)"), others
// don't, and this column is never re-split to force a name/role
// distinction none of the 7 scrapers agree on the shape of.
//====================================================================
.oq.schema.info.loaded:0b;

// Partitioned by date - `date` is virtual (supplied by the partitioned-DB
// loader), same as schema_calendar.q's `econCal`.
fxNote:([] timestamp:`timestamp$(); source:`symbol$(); noteId:`long$();
  category:`symbol$(); title:(); author:(); url:(); wordCount:`int$());

// direction/momentum/confidence: -1..+1 (direction/momentum) or 0..1
// (confidence) - see sentiment.py's header for the exact lexicon and
// scoring formula. volatility: 0 (calm) .. 1 (elevated-risk language).
// mentionCount: how many sentences this currency/pair's score was
// averaged over - a 1-sentence score is far noisier than a 20-sentence
// one, so this is the weight any aggregation (event-study, dashboard
// rollup) should use, not a plain unweighted mean across notes.
fxSentiment:([] timestamp:`timestamp$(); source:`symbol$(); noteId:`long$();
  currency:`symbol$(); direction:`float$(); momentum:`float$();
  volatility:`float$(); confidence:`float$(); mentionCount:`int$();
  snippet:());

// bank = source (same symbol domain/name as fxNote/fxSentiment's own
// `source`, just spelled out here since this table's whole point is
// "who said it" - see build_fxAnalyst.q for how analystName/
// analystPosition/quote are each derived.
fxAnalyst:([] timestamp:`timestamp$(); bank:`symbol$(); noteId:`long$();
  analystName:(); analystPosition:(); currency:`symbol$(); quote:());

// NOT date-partitioned, NOT in .oq.schema.tables[] below - see the
// header comment above for why. sourceType is `GoogleAIOverview or
// `ExchangeRatesUK; `url` is always blank for the former (no stable URL
// exists) and always populated for the latter (the scraped article).
fxAnalystExternal:([] capturedDate:`date$(); bank:`symbol$(); analystName:();
  analystPosition:(); currency:`symbol$(); quote:(); citedOutlet:();
  citedDate:`date$(); approxAge:(); sourceType:`symbol$(); url:());

// Partitioned by date, same virtual-`date convention as fxNote/
// fxSentiment - see the header comment above for why this is its own
// table rather than feeding fxNote/fxSentiment/fxAnalyst.
centralBanks:([] timestamp:`timestamp$(); centralBank:`symbol$(); noteId:`long$();
  category:`symbol$(); title:(); speaker:(); url:(); wordCount:`int$();
  currency:`symbol$(); direction:`float$(); momentum:`float$();
  volatility:`float$(); confidence:`float$(); mentionCount:`int$();
  snippet:());

//@func   | .oq.schema.tables
//@return | 11 | List of table names in this HDB
//@desc
//The fxResearch archive's table set
//@desc
.oq.schema.tables:{[] `fxNote`fxSentiment`fxAnalyst`centralBanks};

.oq.schema.info.loaded:1b;
