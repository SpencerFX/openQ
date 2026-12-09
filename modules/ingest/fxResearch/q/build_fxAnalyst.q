// modules/ingest/fxResearch/q/build_fxAnalyst.q
//
// Derives fxAnalyst (schemas/schema_fxResearch.q) from fxNote JOIN
// fxSentiment already sitting in the HDB - NOT a new crawl. Nothing
// else in this pipeline exposes a richer per-analyst attribution than
// each source's own `author` field (see every scrape_*.py's own
// docstring for exactly what that field holds per source), so this
// script leans on that documented shape instead of re-deriving it:
//
//   - CIBC:       author is "Jeremy Stretch" (only when literally found
//                 in the body - scrape_cibc.py) - his title, CIBC's
//                 Head of FX Strategy, is confirmed via public
//                 reporting (not scraped) and hardcoded here too.
//   - Scotiabank: author is "Shaun Osborne" (same "only if found in
//                 body" rule - scrape_scotiabank.py) - his title,
//                 Chief Currency Strategist, confirmed via the site's
//                 own "Our Team" page, hardcoded here too.
//   - Investec:   author is "Name, jobTitle[, Name2, jobTitle2, ...]"
//                 (scrape_investec.py, built straight from the page's
//                 JSON-LD) - split on "," in PAIRS.
//   - ING/Sucden:  author is "Name1, Name2, ..." (a <meta name="author">
//                 tag, PLAIN comma-separated names, no title ever in
//                 it) - split on "," as single names, position blank.
//   - everything else (MUFG/ABNAMRO/BNPParibas/UOB/Danske/Mizuho/
//                 MorganStanley/Barclays): author is one name or blank,
//                 no title ever captured - used as-is, position blank.
//     Rows where author is blank are dropped entirely (no name = no
//     analyst row - no point guessing).
//
// `quote` is fxSentiment's own per-currency `snippet` - the sentence(s)
// sentiment.py's scorer already isolated as the representative text for
// that note+currency. Since every source here is a first-party bank
// research note (written BY the analyst, not reported about them,
// unlike a news article's "X said ..."), that scored sentence already
// IS the analyst's own words - no separate quote-extraction pass needed
// or possible from what's on disk.
//
// Idempotent / incremental-safe the same way load_fxResearch.q is: this
// script only ever WRITES the date partitions it actually touches (via
// -since/-until, or every authored date with neither given) - a date
// outside that range is never read, written, or deleted, so re-running
// this after a later scrape (scoped to roughly that scrape's own
// --since) is "amend", not "overwrite", of the rest of fxAnalyst.
//
// Usage:
//   q build_fxAnalyst.q -db <hdbRoot> -schema <schema.q> [-since YYYY.MM.DD] [-until YYYY.MM.DD]

args:.Q.opt .z.x;
if[not all `db`schema in key args;
  -2 "usage: q build_fxAnalyst.q -db <hdbRoot> -schema <schema.q> [-since YYYY.MM.DD] [-until YYYY.MM.DD]";
  exit 1];

root:hsym `$first args`db;
schemaPath:first args`schema;
system "l ",schemaPath;
system "l ",1_ string root;

since:$[`since in key args; "D"$first args`since; first date];
until:$[`until in key args; "D"$first args`until; last date];

-1 (string .z.p)," building fxAnalyst for ",(string since)," .. ",(string until)," ...";

notes: select noteId, source, author from fxNote where date within (since;until), 0<count each author;
sent:  select date, timestamp, noteId, currency, snippet from fxSentiment where date within (since;until);

joined: ej[`noteId; sent; notes];
if[0=count joined;
  -1 (string .z.p)," nothing authored in that range - done";
  exit 0];

// ---- per-source author-string -> (names;positions) -------------------
explodeAuthor:{[src;auth]
  $[src=`CIBC;
      (enlist "Jeremy Stretch"; enlist "Head of FX Strategy, CIBC Capital Markets");
    src=`Scotiabank;
      (enlist "Shaun Osborne"; enlist "Chief Currency Strategist");
    src=`Investec;
      [parts: trim each "," vs auth;
       nPairs: count[parts] div 2;
       (parts 2*til nPairs; parts 1+2*til nPairs)];
    src in `ING`Sucden;
      [names: trim each "," vs auth;
       (names; count[names]#enlist "")];
    // default: single name, no title
      (enlist auth; enlist "")
   ] };

// NOT `ungroup` - a string (q's "author" words here) is itself a plain
// list of chars, which `ungroup` can't tell apart from a genuinely
// nested column it should explode; it tries to flatten `quote` right
// alongside `names`/`positions` and fails with a length error the
// instant a quote's character count differs from its analyst count
// (always, in practice). Explode by hand instead: replicate each row
// by its own analyst count via `where`, then assign the razed
// names/positions - every other (scalar OR string) column is just
// correctly replicated as a whole, untouched.
pairs: explodeAuthor'[joined`source; joined`author];
names: pairs[;0];
positions: pairs[;1];
rowIx: where count each names;
t: joined rowIx;
t: update analystName: raze names, analystPosition: raze positions from t;

out: select timestamp, bank:source, noteId, analystName, analystPosition,
  currency, quote:snippet, date from t;

// ---- writedown (same contract as load_fxResearch.q) -------------------
colOrder: `timestamp`bank`noteId`analystName`analystPosition`currency`quote;
sortKey: enlist `timestamp;

writeCols:{[dir;t]
  {[dir;t;c] .Q.dd[dir;c] set t c}[dir;t] each cols t;
  (`$(string dir),"/.d") set cols t; };

writePartition:{[root;colOrder;sortKey;dt;t]
  t: colOrder xcols .Q.en[root;] delete date from t;
  dir: .Q.dd[root;] (`$string dt;`fxAnalyst);
  t: sortKey xasc t;
  writeCols[dir;t];
  count t };

byDate: group exec date from out;
nDates: count byDate;
i:0;
{[dt;ix]
  n: writePartition[root;colOrder;sortKey;dt] out ix;
  i+:1;
  if[(0=i mod 250) or i=nDates;
    -1 "  ",(string i),"/",(string nDates)," partitions  (",(string dt),": ",(string n)," rows)"];
 }'[key byDate; value byDate];

-1 (string .z.p)," .Q.chk ",1_ string root;
.Q.chk root;

-1 (string .z.p)," done: ",(string nDates)," partition(s), ",
   (string count out)," fxAnalyst row(s) -> ",(1_ string root);
exit 0
