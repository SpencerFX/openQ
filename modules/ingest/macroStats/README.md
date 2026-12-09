# macroStats: G10 central-bank rate ingest

Pulls policy rates, money-market rates, term rates, government bond
yields, and bank-facing posted rates for 8 of the 10 G10 currencies
straight from the issuing central bank's own free, key-free API or CSV
export - no HTML scraping, no third-party aggregator - into a kdb+
date-partitioned HDB (default `C:/data/macroStats`). Stdlib-only Python
+ one schema-driven q loader, same "batch ingest, no process role of
its own" shape as `modules/ingest/calendar/`.

## Data

`schemas/schema_macroStats.q` defines one table, `macroRate` - one row
per `(date, currency, seriesId)` observation, partitioned by date.

| Column | Type | Notes |
|---|---|---|
| `currency` | symbol | ISO 4217, one of the 10 G10 currencies |
| `seriesType` | symbol | `policyRate` (the central bank's own administered rate), `moneyMarket` (a market-observed OVERNIGHT reference rate), `termRate` (a money-market rate beyond overnight - 1W-6M term fixings, T-bills, bank bills/NCDs, OIS), `govBondYield` (a government bond/gilt yield at a given tenor), `bankRate` (a bank-facing posted rate - prime, deposit, loan, special/sight-deposit rates), or `spread` (a derived curve spread) |
| `seriesId` | symbol | the source's own series code, kept verbatim (e.g. `DFF`, `SOFR`, `V39079`) |
| `rate` | float | the rate, in percent (named `rate`, not `value` - `value` is a locked q builtin and can't be a column name in this table-def syntax, confirmed empirically) |
| `unit` | symbol | `pct` for every row today |
| `sourceOrg` | symbol | which institution/API this came from |
| `collectedAt` | timestamp | when the pipeline pulled this row (not the observation date - a source can revise a prior date on a later pull) |

### Source matrix (8/10 currencies, 59 series, 314,137 rows as of the round-2 load)

Core rate (every wired currency has at least these two):

| CCY | `policyRate` source | `moneyMarket` source |
|---|---|---|
| USD | FRED `DFF` (Fed Funds Effective Rate) | FRED `SOFR` |
| EUR | ECB Data Portal `FM.D.U2.EUR.4F.KR.DFR.LEV` (deposit facility) | ECB `EST.B.EU000A2X2A25.WT` (€STR) |
| GBP | BoE Database `IUDBEDR` (Bank Rate) | BoE `IUDSOIA` (SONIA) |
| CHF | SNB cube `snbgwdzid`, dim `LZ` | SNB cube `snbgwdzid`, dim `SARON` - one cube serves both |
| CAD | BoC Valet `V39079` (target overnight rate) | BoC Valet `AVG.INTWO` (CORRA) |
| AUD | RBA table F1.1, `FIRMMCRT` (cash rate target) | RBA F1.1, `FIRMMCRI` (interbank overnight) - **monthly**, that's RBA's own granularity, not a bug |
| JPY | *(none - see below)* | BOJ API `FM01/STRDCLUCON` (uncollateralized overnight call rate) |
| NOK | Norges Bank API `IR/B.KPRA.SD.R` | *(none - see below)* |

**JPY has no separate `policyRate` row on purpose**: since the end of
negative rates, the BOJ's decisions set a target *range* on the same
overnight call rate `STRDCLUCON` already carries as `moneyMarket`, not a
single administered number the way the other seven do - a second series
here would just be a near-duplicate of the first, not new information.

Round-2 additions (`termRate`/`govBondYield`/`bankRate`/`spread`), all
from the same six sources above - see `SOURCES` in `py/fetch_sources.py`
for the exact series id of every row:

| CCY | `termRate` | `govBondYield` | `bankRate` | `spread` |
|---|---|---|---|---|
| USD | - | 3M, 2Y, 10Y (FRED) | Prime rate (FRED `DPRIME`) | 10Y-2Y (FRED `T10Y2Y`) |
| EUR | 3M EURIBOR | 10Y AAA spot (ECB `YC` dataset) | - | - |
| CHF | SARON tomorrow-next/1W/2W/1M/3M + 1M/3M/6M compound (SNB `zirepo`) | - | special rate, sight-deposit rate below/above threshold (SNB `snbgwdzid`) | - |
| CAD | T-bills 1/2/3/6-month, 1-year (BoC Valet) | 2Y/3Y/5Y/7Y/10Y/long-term benchmark (BoC Valet) | actual Bank Rate + prime rate (BoC Valet) | - |
| AUD | 1/3/6-month bank bills/NCDs, OIS, Treasury notes (RBA F1.1) | - | - | - |
| JPY | 3-month uncollateralized call rate (BOJ `FM02`) | - | a representative 2-year time-deposit rate + a short-term loan rate (BOJ `IR02`/`IR04`) | - |

One thing dropped during verification, not shipped: BoC's
`MMTBA.DALL` ("Bankers' acceptances") looked like a rate from its label
but turned out to be an outstanding-**volume** series (values in the
tens of thousands) when the actual observations were checked - left out
rather than silently mislabeled as a percent.

### Known gaps (not fabricated - no endpoint was guessed and shipped)

- **NZD** - nothing wired. RBNZ only publishes its wholesale rates (incl.
  the OCR) as XLSX workbooks (`B2` series); no free CSV/JSON endpoint was
  found. Needs an XLSX parser (`openpyxl`) added as a follow-up.
- **SEK** - nothing wired. Riksbank's modern SWEA API
  (`api.riksbank.se/swea/v1`) is real and key-free, but this session
  couldn't confirm a live series id for the policy rate or SWESTR before
  time ran out on research - rather than guess one, SEK was left out.
- **NOK `moneyMarket` (NOWA)** - several plausible Norges Bank SDMX series
  keys (`B.NOWA.ON.R`, `B.NOWA.R`, ...) all 404'd against the live API;
  only the policy rate (`KPRA`) is wired for NOK.

Adding any of these is the same recipe as every wired source: find the
real endpoint, verify it with a live `curl`/`WebFetch` first (don't
guess a URL and ship it), add one `fetch_*` function (or reuse an
existing one) plus a `SOURCES` row in `py/fetch_sources.py`.

## Ingest it

```
python py/fetch_sources.py                        # every wired source, full history
python py/fetch_sources.py --currency USD,EUR,CAD  # just a subset
python py/fetch_sources.py --no-load               # staging file only
```

Each run re-pulls each series' **full** available history (these are
small archives - a few thousand rows per series, not millions) and
rewrites every date partition present in the staging file wholesale -
same idempotent-per-run idiom as `modules/ingest/calendar/`. Safe to
re-run on a schedule to pick up today's rate decision or a revised
prior value.

```
python py/fetch_sources.py [--currency USD,EUR,...] [--db C:/data/macroStats]
  [--stage-dir <path>] [--q <q.exe>] [--qhome <QHOME>]
  [--schema <schema_macroStats.q>] [--table macroRate] [--no-load] [--keep-stage]
```

Under the hood: `py/fetch_sources.py` has one small parser per source
family (FRED CSV, ECB SDMX-CSV, BoE's legacy IADB CSV endpoint, SNB's
cube API, BoC's Valet API, RBA's multi-header-row stat-table CSV, BOJ's
2026-vintage Time-Series Data Search API, Norges Bank's SDMX-CSV data
warehouse), normalizes every source into the same `(date, rate)` shape,
and writes one combined `|`-delimited staging file - same convention as
`modules/ingest/calendar/py/to_kdb.py` - then runs
`q/load_macroStats.q`, which is schema-driven exactly like that
module's loader: column order and CSV parse types both come from
`meta macroRate`, nothing hard-coded.

A single source failing (a timeout, a format change) only drops that
one series - it's caught and logged, the run continues and loads
whatever did succeed.

## Query it

`cfg_proc/modules/macroStats/hdb.json` fronts the archive with the
generic `hdb` role (port 5081):

```
q initFromCfg.q -config ../cfg_proc/modules/macroStats/hdb.json
```

```q
/ the latest rate on file for every wired series
select lastDate:max date, lastRate:last rate by currency,seriesType,seriesId,sourceOrg from macroRate

/ USD policy vs. money-market spread over the last 30 calendar days
t:select from macroRate where date>.z.d-30, currency=`USD
select date,seriesType,rate from t where seriesType in `policyRate`moneyMarket
```
