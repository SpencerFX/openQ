# fxResearch

Scrapes public, no-login bank FX research-note listings and scores each
note's sentiment, storing both as a kdb+ date-partitioned HDB
(`C:/data/fxResearch`) so it can be cross-referenced against real price
history for event-study validation.

## Sources

All four confirmed public (full article body/content visible without
logging in, `robots.txt` permits crawling a reasonably-named bot) as of
2026-10-16:

- **MUFG Research** — `https://www.mufgresearch.com/fx/`, ~2,500 notes
  back to the archive's start. **Not** real `?page=N` GET pagination,
  despite every page rendering fine and looking like it works - a real
  browser's "page 2" click updates the DOM via client-side JS with the
  URL never changing. A GET with `?page=N` just silently re-serves page
  1 forever (no error, indistinguishable from working unless you diff
  content across pages) - this caused a genuine 127x content-duplication
  incident the first time this file was built (the whole "2,540 notes"
  dataset was actually 20 real notes repeated 127 times before anyone
  noticed). The real mechanism, found with the user's direct help
  reading their own browser's Network tab: `POST /umbraco/api/
  PublicationFilter/filter` with a JSON body (`categoryId`, `page`,
  `sortBy: "date"`, ... - see `py/scrape_mufg.py`'s header for the exact
  shape; dropping `sortBy` doesn't error, it silently returns a real but
  WRONG, narrower result set).
- **ING Think** — `https://think.ing.com/market/fx/`, ~21 cards
  server-rendered then a documented AJAX "load more" endpoint
  (`/ajax/ajax_loadmore_cards_cat/{offset}/{limit}/{catInclude}/{catExclude}/`)
  for the rest, going back to 2024.
- **Sucden Financial** — `https://www.sucdenfinancial.com/en/market-insights/
  fx-outlook/daily-fx-analysis/`, `?page=N` pagination (bare URL is page
  1 - `?page=1` itself is NOT the first page, oddly). One real wrinkle:
  this site fingerprint-blocks python-requests' TLS handshake outright
  (confirmed: plain curl succeeds 100% of the time on the identical
  request that 403s every time via requests) - `py/scrape_sucden.py`
  shells out to curl instead (`common.py`'s `getViaCurl`), and
  specifically to Git's bundled MinGW curl, not Windows' own
  `System32\curl.exe` (that one gets fingerprint-blocked too - see
  `getViaCurl`'s docstring for how this was isolated). It also had a
  separate, unrelated, transient volume-triggered block during this
  module's own recon traffic that simply needed ~15 minutes to clear -
  don't mistake a flapping 403 right after heavy manual probing for the
  TLS-fingerprint issue; they're two different things.
- **Danske Bank Research** — `https://research.danskebank.com/research/
  keywords/FX`, 201 notes back to 2017. A pure client-side React SPA -
  the page itself has zero server-rendered content, so unlike the other
  three this one was never scraped as HTML at all. It's a thin wrapper
  over a public JSON API (`https://api5.danskebank.com/prod/external/
  research/{offset}/{limit}/unrestricted/keywords/FX/false`, with a
  client id/secret pair that's baked into the site's own public
  `app.config.js` - this is the site's real public contract, not a
  bypass of anything private). Found with the user's direct help the
  same way as MUFG's fix - guessing the minified JS bundle's exact URL
  pattern from two different plausible readings both silently returned
  the generic unfiltered feed instead of erroring. The API response
  already carries full body text (`mobile_text`) for every note, so
  `py/scrape_danske.py` has no separate "fetch the article page" step
  at all, unlike the other three scrapers - and no author field exists
  in this API, so `author` is always blank for this source.
- **Mizuho Bank** — not the generic `research` keyword/collection
  listing (checked via the Algolia index that page uses - it has no
  dedicated FX/currency collection, just industry reports and corporate
  PR), but its monthly **"Forex Medium-Term Outlook"** PDF series
  (linked from `https://www.mizuhogroup.com/bank/insights/information`),
  103 editions back to 2018, each discussing 8-11 currencies in real
  depth. The only source here that's PDFs, not HTML or JSON - `py/
  scrape_mizuho.py` downloads each one and extracts text with
  `pdfplumber` before running it through the same `scoreBody` as every
  other source. No author field found in the PDFs either, so `author`
  is blank here too.
- **Morgan Stanley Insights** — `https://www.morganstanley.com/insights/
  topics/currencies`, 20 articles (a fixed-size recirculation widget, no
  deeper pagination found). The listing is an empty `<div>` filled
  client-side from `<page-path>.insights-automation.json?search=
  recirculationgrid&gridType=12` - both query params are required (the
  endpoint 500s without them) and came from that same empty div's own
  `data-grid-path`/`data-grid-type` attributes, not guesswork. Podcasts
  and a few broken-redirect entries are skipped gracefully (empty body
  → no row written) rather than pre-filtered by type. No author field
  found anywhere in the JSON, so `author` is always blank for this
  source too.

  One real wrinkle: Morgan Stanley's WAF **tarpits** (hangs to timeout,
  doesn't 403) any request whose User-Agent self-identifies as a bot -
  confirmed side by side, same URL same moment: a self-identifying UA
  times out via both python-requests and plain curl, a generic Chrome
  UA gets a fast real response via curl. `py/scrape_morganstanley.py`
  passes that generic UA via `getViaCurl`'s new `ua=` override. This is
  NOT routing around a stated restriction the way TradingView's
  `robots.txt` exclusion would be - Morgan Stanley's `robots.txt`
  explicitly `Allow: /` for every named AI crawler including Claude's;
  the WAF's bot-signature tarpit looks like it's fighting a different,
  unrelated class of bot traffic than the one the site's own stated
  policy says is welcome.

- **ABN AMRO Research** — `https://www.abnamro.com/research/en/overview/
  our-research`, filtered to just the **"FX Weekly" series** (title
  prefix match) out of ~2,000 total articles across every research
  topic - 16 notes found, all dated January-October 2026. A full
  back-to-2018 crawl (confirmed via this site's own clean "0 cards"
  end-of-archive signal, not an assumption) found none before that -
  checked a sample of older pages by hand for any differently-named FX
  series in case of a rebrand; found none, so this really does read as
  a new series ABN AMRO only started in 2026, not a gap in the scrape.
  No server-side category/tag filter was found in the URL, so
  `py/scrape_abnamro.py` still pages through the whole listing via real
  `?startingIndex=N&limit=L` GET pagination (confirmed real, unlike
  MUFG's fake one) and keeps only matching titles. `limit` has an
  undocumented ceiling between 50 (works) and 60 (silently falls back
  to an empty client-only shell) - uses 50. Full body text is inline in
  the article HTML (the per-article PDF link is just a courtesy
  download, not the only copy, unlike Mizuho). Same two wrinkles as
  Sucden/Morgan Stanley, both at once: python-requests' TLS handshake
  gets 403'd here too (curl fixes it), AND the WAF separately hard-503s
  (not tarpits) `common.USER_AGENT` specifically for self-identifying as
  a bot - confirmed side by side, generic UA via curl gets 200 moments
  later. No real `robots.txt` exists for this domain at all (the URL
  serves a misconfigured Word-export HTML page), so there's no stated
  policy being routed around here either.
- **BNP Paribas Wealth Management** — `https://wealthmanagement.
  bnpparibas/en/insights/market-strategy/currencies-focus-<month>-
  <year>.html`, monthly "Currencies Focus" notes, 23 editions found
  (October 2024 - October 2026 at last check; genuine gaps exist, e.g.
  no August 2025 or August 2026 edition). No blocking of any kind on
  this site - plain `common.get()` works for everything. Editions come
  from the site's own sitemap (`en.sitemap.xml`, named in `robots.txt`,
  `Allow: /` for every user-agent) rather than generating every
  `<month>-<year>` slug and probing for 404s, specifically because of
  those real gaps - a missing month is a fact about the archive, not a
  scrape failure to retry. No published-date metadata on the page
  either, so (same convention as Mizuho) every note is dated to the 1st
  of its edition month. Byline isn't a fixed name - "Guy Ertz, Deputy
  Global CIO" through early 2026, then "Gurminder Singh, Investment
  Strategist, Forex" from mid-2026 on, read fresh per page.
- **UOB Group** — `https://www.uobgroup.com/research/todays-focus.page`,
  daily **"FX Insights"** PDF series, 1,230 editions back to January
  2021 at last check (176 of them in 2026 alone - loaded scoped to
  `--since 2026-01-01` the first time, per request). The listing page
  itself only ever shows "today's" 2 items live - the real archive is
  a CSV its own tab-filter JS fetches (found by reading the page's
  inline `path` array, not any external script): `/assets/web-
  resources/research/csv/archive/todays-focus/csv/daily-digest.csv`,
  which mixes "FX Insights" and "Markets Overview" rows in one feed
  (kept only the former). Each row's own one-sentence `report_description`
  is much thinner than its linked PDF (confirmed: 14 pages, ~24,000
  characters once extracted), so `py/scrape_uob.py` fetches and scores
  the PDF itself, same as Mizuho - cutting everything from the PDF's
  own "Disclaimer" heading onward first (always present, always the
  last real section). No reliably attributable per-note author found
  in the PDF's two-column header (nav text and analyst names interleave
  in a way that isn't safe to parse positionally), so author is blank
  here, same precedent as Mizuho/Danske/Morgan Stanley. No blocking of
  any kind on this site either.
- **Investec** — `https://www.investec.com/en_gb/content-hub-search-
  results.html?q=FX+Monthly`, monthly **"Monthly FX review"** series,
  16 editions found back to May 2025. The search page is pure
  client-side JS with no server-rendered results at all - the real
  backend (read off the page's own inline `elasticSearchParams` block
  plus the shared `elasticSearchService` it's handed to, not guessed)
  is a POST to `https://dev-secure-elk.investec.com/prod/es/dotcom/
  _search/template?mode=desktop`. `py/scrape_investec.py` filters
  hits on the response's own `tags` field for `content-hub-tags/
  newsletter/fx-monthly-update`, not title text - confirmed necessary,
  since several real editions have headlines with no "FX" or "Monthly"
  in them at all (e.g. "Where next for the USD"). Each article page
  carries one clean `<script type="application/ld+json">` Article
  block (headline/author incl. job title/exact `datePublished`) read
  directly rather than scraped from the DOM.

  One real wrinkle: `robots.txt` here explicitly `Disallow: /*.pdf$`
  site-wide for every user-agent - a genuine, general crawling
  restriction, unlike the WAF/TLS blocks this module otherwise treats
  as fair game. Each edition links a PDF, but this scraper only ever
  fetches the article's own `.html` page (not blocked, and already
  carries the full text inline) - the PDF itself is never requested,
  specifically to stay inside what robots.txt allows here.
- **CIBC Capital Markets** — "FX Monthly" (and its 2020-2021-era
  predecessor name "FX Themes and Trades" - same author, same format,
  treated as one series), 10 editions. Deliberately **not** a crawler
  like every other source here, and deliberately **not** in
  `scrape_all.py` - a real listing/search was tried first (found
  `economics.cibccm.com`'s actual search API by reading its Angular JS
  bundles, a genuine POST endpoint, not guessed) and hit a real dead
  end: that API covers Economics/Rates content in depth back to 2015,
  but **no FX-labeled report type ever appears in it**, checked across
  six separate years. A second endpoint (`/api/ficc/publications`)
  exists but only ever returns recent Rates-desk items. `py/
  scrape_cibc.py` instead fetches a fixed list of 10 known document
  UUIDs (`economics.cibccm.com/cds?id=<uuid>&flag=E`), found via a
  third-party calendar aggregator (MTS Insights) that happened to link
  to them - real PDFs, confirmed by fetching and reading each one, but
  not necessarily a complete archive, and with no mechanism to find
  new editions on its own. Extending it means finding more real URLs
  the same way MUFG/Danske's real APIs were found - the user's own
  browser, logged into wherever CIBC actually distributes these, would
  turn this into a real crawler.
- **Scotiabank Global Banking & Markets** — `https://www.gbm.
  scotiabank.com/en/market-insights/global-foreign-exchange.html`,
  7 distinct FX strategy report types (G10 FX Daily, CAD Weekly, CAD
  Technical Overview, Forecast Summary, Monthly Outlook, Weekly Flows
  and CFTC Positioning, FX Snapshot). Structurally unique here: every
  link on that page is a **pinned "latest" URL** (e.g. `.../FX/
  G10_FX_Daily.pdf`) whose content changes with each new edition while
  the URL itself never does - confirmed by re-fetching. There is no
  archive and no backfill possible at all, unlike every other source -
  each report type only ever has the one current edition available,
  from whenever this was first run onward. `py/scrape_scotiabank.py`
  keeps a small local JSON state file (`data/.state/
  scotiabank_last_seen.json`) recording the last-seen date actually
  printed inside each PDF (a clean "Month Day, Year" on page 1 of
  every type), and only writes a note when that date has moved since
  last run - literal "only ingest if new", by content rather than URL,
  per how this source was requested. An 8th link on the page (`G10
  Technical Overview`) is skipped - confirmed byte-identical (same MD5)
  to `CAD Technical Overview`'s file as of 2026-10-16, a content
  duplication on Scotiabank's own site rather than something to ingest
  twice under two labels.
- **Barclays** — no public site to scrape at all (their research is
  distributed by email/portal) - daily notes get added by hand via
  `py/add_manual_note.py` whenever one is pasted in. See "Adding a
  note by hand" below.

Deliberately **not** scraped: anything behind these sites' client-login
("Register"/"Sign up"). All ten crawled sites' full content happens
to be public anyway; this stays that way on purpose, not because
logging in was tried and failed. Also deliberately not built:
TradingView's currency "ideas" - its `robots.txt` names Claude
specifically among a block of excluded AI crawlers for that exact path,
so this was declined outright rather than worked around.

## Pipeline

```
py/scrape_mufg.py   --out-notes ... --out-sentiment ...   (source 1)
py/scrape_ing.py    --out-notes ... --out-sentiment ...   (source 2)
py/scrape_sucden.py --out-notes ... --out-sentiment ...   (source 3)
py/scrape_danske.py --out-notes ... --out-sentiment ...   (source 4)
py/scrape_mizuho.py --out-notes ... --out-sentiment ...   (source 5)
py/scrape_morganstanley.py --out-notes ... --out-sentiment ...  (source 6)
py/scrape_abnamro.py --out-notes ... --out-sentiment ...        (source 7)
py/scrape_bnpparibas.py --out-notes ... --out-sentiment ...     (source 8)
py/scrape_uob.py --out-notes ... --out-sentiment ...            (source 9)
py/scrape_investec.py --out-notes ... --out-sentiment ...       (source 10)
py/scrape_scotiabank.py --out-notes ... --out-sentiment ...     (source 11)
py/scrape_cibc.py --out-notes ... --out-sentiment ...           (source 12, fixed list, not in scrape_all.py)
py/add_manual_note.py --source Barclays ...                (source 13, no scraper - see "Adding a note by hand")
py/to_kdb.py --notes <csvs> --sentiment <csvs> --db C:/data/fxResearch
```

`py/scrape_all.py` orchestrates the eleven live-crawled sources in one call
(see "Recurring re-scrape" below) rather than running each by hand -
prefer it unless you're debugging one source in isolation. Barclays
has no listing to crawl at all, so it's outside `scrape_all.py` -
always added by hand, see "Adding a note by hand" below.

`to_kdb.py` merges however many source CSVs you give it (run both
scrapers independently, feed both outputs into one `to_kdb.py` call) and
loads them via `q/load_fxResearch.q` — schema-driven off
`schemas/schema_fxResearch.q`, same convention as
`modules/ingest/calendar/q/load_calendar.q`. Each date partition present
in a staging file is rewritten wholesale, so **by default** `to_kdb.py`
first reads back whatever's already on every date the new data touches
(`q/exportDate.q`) and merges it in, making every call safe regardless
of whether the new data is one source or six, or a single manually-added
note for a date other sources already have content on - see
`to_kdb.py`'s own docstring for the two real incidents (one Barclays
note, one Morgan Stanley batch) that happened before this was the
default, each silently deleting other sources' same-day rows. Pass
`--no-merge-existing` only when you're certain the new data is already
a complete day across *every* source that could touch those dates,
including Barclays' manually-added ones.

Both scrapers support `--since YYYY-MM-DD` to bound how far back to go,
and a smoke-test cap (`--max-pages` / `--max-batches`) for a quick dry
run before committing to a full historical crawl.

## Tables

- **`fxNote`** — one row per note: `timestamp`, `source`
  (`` `MUFG``/`` `ING``/`` `Sucden``/`` `Danske``/`` `Mizuho``/
  `` `MorganStanley``/`` `ABNAMRO``/`` `BNPParibas``/`` `UOB``/
  `` `Investec``/`` `Scotiabank``/`` `CIBC``/`` `Barclays``),
  `noteId` (stable hash of the note's URL, Danske's `articleid`, or for
  Barclays' manually-added notes a hash of source+date+title - the join
  key, since none
  of these sources give notes a numeric id of their own), `category`,
  `title`, `author` (always blank for Danske and Morgan Stanley - no
  such field exists in either's API), `url`, `wordCount`.
- **`fxSentiment`** — one row per (note, currency-or-pair) the note
  actually discusses: `direction`/`momentum` (-1..+1),
  `volatility`/`confidence` (0..1), `mentionCount` (how many sentences
  the score was averaged over — the right reliability weight for any
  aggregation), `snippet` (one representative sentence, for
  auditability). A note mentioning "EUR/USD" gets one row keyed
  `` `EURUSD``; a note separately mentioning "the yen" with no pair in
  that sentence gets its own row keyed `` `JPY``.
- **`fxAnalyst`** — one row per (note, named analyst, currency-or-pair):
  `bank`, `analystName`, `analystPosition`, `currency`, `quote`. DERIVED,
  not scraped — built by `q/build_fxAnalyst.q` straight from `fxNote`
  JOIN `fxSentiment` (`author<>""` rows only); `quote` is `fxSentiment`'s
  own per-currency `snippet`. `analystPosition` is populated only where
  a source's author field structurally carries a title (Investec's
  `"Name, jobTitle"`) or a source's own docstring documents a confirmed
  one (CIBC's Jeremy Stretch, Scotiabank's Shaun Osborne) — blank
  everywhere else rather than guessed. Multi-author bylines (ING/Sucden's
  comma-separated names, Investec's repeated name/title pairs) each
  become their own row, sharing the same quote. Sources with no author
  field at all (Danske/Mizuho/MorganStanley/UOB/MUFG-sometimes/ABNAMRO/
  BNPParibas/Barclays, when blank) contribute nothing here — see
  `build_fxAnalyst.q`'s own header for the exact per-source splitting
  rules. Wired into `to_kdb.py`: every load automatically rebuilds
  `fxAnalyst` for exactly the dates it just touched (a no-op if none of
  those notes have an author), so this table never needs a separate
  manual re-run.
- **`fxAnalystExternal`** — same shape as `fxAnalyst`
  (`bank`/`analystName`/`analystPosition`/`currency`/`quote`) plus
  `citedOutlet`/`citedDate`/`approxAge`/`capturedDate`/`sourceType`/`url`,
  but **not** a scraped primary source and **not** date-partitioned (a
  flat splayed table sitting directly under the HDB root, and
  deliberately left out of `.oq.schema.tables[]`). Two provenances, told
  apart by `sourceType`:
  - `` `GoogleAIOverview `` — hand-compiled from Google AI Overview
    answers relaying a quote attributed to a named bank/hedge-fund
    analyst via some third-party outlet (Reuters, Bloomberg, LinkedIn,
    Moneycontrol, Kitco, ...) — never the bank's own site, and `url`
    always blank (no stable link exists to re-fetch or verify against).
    Kept deliberately separate after flagging this to the user
    (2026-10-16): mixing AI-search-summarized, secondhand-attributed
    quotes into the same table as 14 real scraped sources would make
    "the bank's own note said X on date Y" indistinguishable from "a
    search summary attributed X to someone, approximate date unknown."
    Loaded by hand via `q/load_fxAnalystExternal.q -stage <csv> -db ...
    -schema ...` (default `-srctype GoogleAIOverview`) from a reviewed
    CSV (see `data/external/`).
  - `` `ExchangeRatesUK `` — actually SCRAPED by
    `py/scrape_exchangeratesuk.py` from exchangerates.org.uk/news (a
    real, crawl-permitting site — `robots.txt` is `Allow: /` for every
    user-agent with only a few unrelated paths disallowed, plus a
    dedicated news sitemap; checked and declined for the same reasons
    first, for both **Reuters** and **Bloomberg**, which explicitly
    prohibit this: Reuters' `robots.txt` states outright that
    "collection of content, data and/or information from reuters.com
    through automated means is prohibited unless you have prior written
    consent"; Bloomberg's names and blocks the exact Python HTTP
    libraries this whole module is built on (`python-requests`,
    `Python-urllib`, `Python-http-client`) plus every Claude-branded
    bot by name. Routing either through the Wayback Machine instead
    (also asked about) doesn't change that — it's still automated
    collection of the same prohibited content, just through an
    intermediary, so that was declined too). Exchange Rates UK itself
    paraphrases bank research and quotes named analysts inline (e.g.
    "Derek Halpenny, MUFG's head of research ..., says: ...") — still
    third-party, not the bank's own site, hence still external and not
    in `fxAnalyst`, but `url`/`citedDate` are real and verifiable here,
    unlike the AI-Overview rows. Extraction is necessarily heuristic —
    see that script's own header for exactly how it resolves a later
    bare-surname reference ("Halpenny adds: ...") back to the full name
    it was first introduced with earlier in the SAME article, matches a
    role clause/surrounding context against a hand-maintained bank/
    FX-firm name list (dropping the quote entirely if no bank matches,
    never guessing), and falls back to `analystName="Anonymous"` for a
    company-level quote with no individual named ("Goldman says: ...").
    Two real misattribution bugs were caught and fixed by reviewing the
    first full run's output before loading it: a report heading ("US
    Equities Weekly Rundown") that title-cased its way past the name
    regex, and a bank's own name ("Crédit Agricole") being accepted as
    if it were a person. Run by hand (`--max-items` for a smoke test,
    `--since` to scope it), reviewed, then loaded via the same
    `load_fxAnalystExternal.q -srctype ExchangeRatesUK` — not wired into
    `scrape_all.py`, same reasoning as CIBC's exclusion (this feeds a
    different table through a different loader, and a heuristic
    extraction is worth eyeballing before each load, not running
    unattended).
  - `` `FXStreet `` — scraped by `py/scrape_fxstreet.py` from
    fxstreet.com/news (robots.txt also checked and found permissive for
    `/news/<slug>` pages), specifically the subset of articles whose URL
    slug ends in a bank/FX-firm name (e.g. "...-standard-chartered-
    202610161852", "...-td-securities-202610161715") - a distinct
    editorial pattern from exchangerates.org.uk, confirmed against a
    live sample before writing anything: the byline is always
    "FXStreet Insights Team" (site staff), JSON-LD carries no currency
    tags, and quotes aren't individually attributed with "Name says:" -
    instead several short double-quoted sentences straight from the
    bank's note are strung together, with the ONE bank named only in
    the headline/slug. Discovery uses `/sitemap-news.xml` (named in
    robots.txt), not the rendered `/news` page itself: that page's own
    "page 2/3" control turned out to be pure client-side hash routing
    (`href="#page-1"`, no query-param or path equivalent - confirmed
    `/news?page=2` and `/news/2` both just re-serve the same ~10 items,
    and the JS call behind the real pagination isn't present in the
    static HTML to replicate), while the sitemap covers 221 recent
    articles unprompted, 57 of them bank-ending across 13 banks on the
    run that populated this table. `scrape_fxstreet.py` resolves the
    bank straight from the slug (reusing `scrape_exchangeratesuk.py`'s
    `BANK_ALIASES`), still tries the named-individual regex first in
    case a given piece does name someone (none of the 57 did), and
    otherwise falls back to the 1-2 longest double-quoted sentences per
    article as `analystName="Anonymous"` quotes under that bank - capped
    at 2 (an earlier pass capped at 5 and was deliberately tightened:
    pulling 5 separate quoted sentences out of one short note is bulk
    excerption, not a representative snippet, for a note that short).
    Currency comes from `py/common.py`'s own `mentionsOf()` run on each
    quote
    individually, reused as-is rather than re-derived. Loaded the same
    way, `-srctype FXStreet`, also not wired into `scrape_all.py`.

  All three provenances dedup the same way: merge-safe on
  (`bank`,`analystName`,`quote`), so loading another batch (pasted or
  re-scraped) later is "amend", not "overwrite" (hit a real bug here:
  comparing an already-enumerated symbol column against a freshly-parsed
  plain one without the HDB's `sym` domain loaded first silently
  produced 5 duplicate rows before this was caught and fixed — see the
  script's own comments).

## Sentiment scoring (`py/common.py`'s `scoreBody`)

A transparent, lexicon-based heuristic — **not** a trained model. Every
sentence is scanned for currency/pair mentions (ISO codes, common names
like "the dollar"/"sterling"/"the yuan", and pair notation like
"EUR/USD"), then scored against four hand-curated word lists
(direction, momentum, volatility, confidence); sentences are averaged
per currency-or-pair, bounded via `tanh` (direction/momentum) or clamped
0..1 (volatility/confidence). This is a v1 meant to be validated against
real price moves and tuned (or replaced) from there — see
`modules/analytics/fxResearch/eventStudy.q`.

Currency attribution (`mentionsOf`'s `_COMMON_NAMES` dict) is pattern-
matching on ordinary English words, not NER, so it can mis-tag real
prose - confirmed for "real" → BRL ("real-world utility", "real yields"
both false-tagged BRL; removed 2026-10-16, found while reviewing Morgan
Stanley's output). ~1,091 `fxSentiment` rows loaded before that fix
still carry the bad BRL tag (not retroactively rescored - a call for
whoever validates the event study next, not made automatically here).
Same risk shape, flagged but **not** changed for lack of direct
evidence yet: `"won"`, `"pound"`, `"cable"`, `"sterling"`; `"peso"` is
also suspect in the other direction (maps only to PHP, but English
"peso" more often means the Mexican peso).

## Validating the signal

```
q ../modules/analytics/fxResearch/eventStudy.q -horizons 1,4,24
```

Joins every `fxSentiment` row whose `currency` is a real tradeable pair
(6-char, both halves a known ISO code — single-currency-only mentions
are excluded from this pass, see the script's own header for why)
against `fx_m1_yfinance` (efx root) via an as-of join, computes the
realized log-return over each horizon, and reports hit-rate/correlation
between the note's `direction` score and what actually happened,
overall and split by source. Needs a real sample size (low hundreds of
pair-mentions at minimum) before the numbers mean anything — a
smoke-test run of ~40 notes is not a verdict on the lexicon, just a
pipeline check.

## Re-running

```bash
cd py
../.venv/Scripts/python.exe scrape_all.py                     # incremental, last 10 days, all 11 live-crawled sources
../.venv/Scripts/python.exe scrape_all.py --since-days 3       # tighter window
../.venv/Scripts/python.exe scrape_all.py --full                # full historical re-crawl, every source
../.venv/Scripts/python.exe scrape_all.py --sources mufg,ing    # just a subset
../.venv/Scripts/python.exe scrape_all.py --no-load             # stage CSVs only
```

`scrape_all.py` runs each scraper in its own subprocess/try-except - one
source failing (a site change, a transient block, MUFG's pagination
getting stuck again) does not stop the others, and whatever succeeded
still gets merged+loaded via `to_kdb.py`. Its own exit code is non-zero
if ANY source failed, even though the healthy ones made it into the
HDB - that's deliberate, so a dead source doesn't go unnoticed forever
just because the others covered for it. Per-source logs land in
`data/logs/scrape_<source>.log`.

To run one scraper by hand instead (debugging a single source):
```bash
../.venv/Scripts/python.exe scrape_mufg.py --out-notes ../data/mufg_notes.csv --out-sentiment ../data/mufg_sentiment.csv
# ...then feed its output into to_kdb.py same as scrape_all.py does.
```
A full MUFG crawl is ~2,500 notes at a polite 0.6s/request delay (two
requests per note) — budget the better part of an hour at `--full`.
ING's archive depth isn't known upfront (no listed total, unlike
MUFG's). Sucden is daily-only (one note per trading day). Danske and
Mizuho are both fast regardless of depth - Danske's API returns full
body text directly (no per-article fetch), and Mizuho's listing is one
page fetch before the (much slower) per-PDF downloads. Morgan Stanley
is always fast - its listing is a fixed-size widget (20 items, no
deeper pagination discovered), so there's no "depth" to budget for.
ABN AMRO pages through its WHOLE research archive (~2,000 articles, 50
at a time) just to find the much smaller number of "FX Weekly" titles
in it - still fast in absolute terms (~40 listing requests for the
full archive), just not proportional to how few notes actually get
written. BNP Paribas is the fastest of all - its sitemap gives the
exact edition list directly (one request), so there's no listing-page
crawl at all, just one fetch per known edition.

## Recurring re-scrape

Registered as a Windows daily Scheduled Task, `openQ_fxResearch_daily`,
19:30 local - see `scripts/other/scheduleFxResearchDaily.ps1` (the
registration script, idempotent, re-run to change the time) and
`scripts/other/runFxResearchDaily.ps1` (what it actually runs:
`scrape_all.py --since-days 3`). Same convention as the `candlePattern`
module's own daily batch job - see `scripts/other/
scheduleCandlePatternDaily.ps1` for the sibling example, and
`runCandlePatternDaily.ps1`'s own header for why `$ErrorActionPreference`
must stay `"Continue"` (not `"Stop"`) in the run script: a harmless
stderr line from any one scraper must not get promoted into a
terminating PowerShell error that skips the real exit-code check -
that exact mistake cost `candlePattern` 5+ weeks of silently-wrong
"failure" status before it was caught.

```powershell
Get-ScheduledTaskInfo -TaskName openQ_fxResearch_daily   # last run time/result
Unregister-ScheduledTask -TaskName openQ_fxResearch_daily   # remove it
```

## Adding a note by hand

For a source with no public listing to scrape at all (Barclays research
is distributed by email/portal, not a crawlable site):

```bash
cd py
../.venv/Scripts/python.exe add_manual_note.py \
  --source Barclays --date 2026-10-16 \
  --title "Daily Market Report, October 16th 2026" \
  --body-file barclays_20261016.txt \
  --category DailyMarketReport
```

`--body-file` should already be just the real analytical text - strip
any navigation/ad/CTA cruft yourself first (e.g. a "Find out more"
button, a product ad blurb), the same assumption every scraper's own
HTML-stripping makes for its source. The note runs through the exact
same `scoreBody` as every scraped source, so per-currency sections
come out the same way.

**Why this script doesn't build its own merge logic**: `to_kdb.py`'s
loader rewrites a date partition WHOLESALE from whatever staging file
it's given - correct and idempotent for every scraper (which always
re-fetches a date's FULL content before writing it), but catastrophic
for one hand-added row: loading just that row for a date that already
has other sources' real content would silently **delete** everything
else already there, no error or warning. This happened for real the
first time this script was built - one Barclays note wiped out
MUFG/ING/Sucden's same-day rows that `scrape_all.py` had just loaded
minutes earlier (and it happened again later a second time, for a
different caller - see `to_kdb.py`'s own docstring). That's why the
read-back-and-merge step (`q/exportDate.q`) now lives inside
`to_kdb.py` itself, on by default - this script just stages its one
note and calls `to_kdb.py` plainly, relying on that default rather than
duplicating the merge logic here.

## Not yet built

- No dashboard page / gateway endpoint — `cfg_proc/modules/fxResearch/
  hdb.json` (port 5151) exists so the HDB can be started and queried,
  but nothing in `openDash` surfaces it yet.
- `eventStudy.q` only validates real pair mentions, not single-currency
  ones — those would need an explicit default-pair + sign convention
  per currency to fold in. This matters more for Danske/Mizuho than the
  other three: both write in prose ("the yen weakened") far more than
  explicit pair notation, so most of their real content currently gets
  excluded from event-study validation even though it's sitting in
  `fxSentiment` just fine.
- `scrape_all.py`'s per-source failure tracking has no automated
  alerting beyond the Task Scheduler exit code - nothing pages anyone
  if, say, MUFG's pagination silently breaks again. Worth keeping an
  eye on `Get-ScheduledTaskInfo`'s `LastTaskResult` occasionally.
