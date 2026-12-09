// modules/ingest/fxResearch/q/load_fxResearch.q
//
// Ingest a pipe-delimited staging CSV (written by ../py/to_kdb.py) and
// write/overwrite date partitions of one table (-table: `fxNote` or
// `fxSentiment`) in a kdb+ date-partitioned HDB (default C:/data/fxResearch).
//
// SCHEMA-DRIVEN, same convention as modules/ingest/calendar/q/
// load_calendar.q: the on-disk column order and the CSV parse-type
// string are both derived from -table's definition in -schema
// (schemas/schema_fxResearch.q) via `meta` - no hard-coded column list.
//
// One real difference from load_calendar.q: fxNote/fxSentiment both have
// free-text columns declared as a bare `()` stub (title/author/url/
// snippet - same "general empty list" idiom schema_mon.q's `message`/
// `command` columns use). `meta`'s own type-char for such a column comes
// back as a literal space " ", which is not a parse-type letter the CSV
// `0:` mini-language understands - verified directly (a blind "d",mt
// onDisk concatenation produces a syntactically valid char vector, since
// a space is still one char, but 0: has no defined behaviour for it).
// Mapped explicitly to "*" (string) below instead of trusting the blind
// derivation load_calendar.q gets away with (its schema has no `()`
// columns to expose this gap).
//
// Staging CSV (header row required, `|`-delimited - note titles/authors
// never carry a literal `|`, verified against both source sites when
// this loader was built; `to_kdb.py`'s own `_clean` strips any that
// somehow did, same defensive stance as load_calendar.q's):
//   fxNote:      date|timestamp|source|noteId|category|title|author|url|wordCount
//   fxSentiment: date|timestamp|source|noteId|currency|direction|momentum|volatility|confidence|mentionCount|snippet
// Column 1 is always `date` (YYYY-MM-DD), the partition key - dropped
// from the on-disk table (virtual, supplied by the partitioned-DB
// directory name), same as load_calendar.q's own `date` handling.
//
// Each date partition present in the staging file is REWRITTEN WHOLESALE
// from that file - re-running a backfill for the same dates is
// idempotent, same contract as load_calendar.q. Ends with .Q.chk.
//
// Usage:
//   q load_fxResearch.q -stage <csv> -db <hdbRoot> -schema <schema.q> -table fxNote|fxSentiment

args:.Q.opt .z.x;
if[not all `stage`db`schema`table in key args;
  -2 "usage: q load_fxResearch.q -stage <csv> -db <hdbRoot> -schema <schema.q> -table fxNote|fxSentiment";
  exit 1];

stageFile:hsym `$first args`stage;
root:hsym `$first args`db;
tbl:`$first args`table;
schemaPath:first args`schema;
if[()~key stageFile; -2 "stage file not found: ",1_ string stageFile; exit 1];
if[()~key hsym `$schemaPath; -2 "schema file not found: ",schemaPath; exit 1];

system "l ",schemaPath;
if[not tbl in tables `.; -2 (string tbl)," is not a table defined by ",schemaPath; exit 1];

// ---- derive CSV layout + parse types from the schema ------------------
onDisk:cols tbl;                       // on-disk column order (no `date - virtual)
mt:exec c!t from meta tbl;             // column -> kdb type char (or " " for a bare `()` free-text stub)
mt:{$[" "~x;"*";x]} each mt;           // " " (free-text stub) -> "*" (string) - see header
csvCols:enlist[`date],onDisk;          // date,<on-disk cols in schema order>
parseStr:upper "d",mt onDisk;

-1 (string .z.p)," reading ",(1_ string stageFile),"  -> ",(string tbl),
   " (",("," sv string csvCols),"  ",parseStr,")";
raw:csvCols xcol (parseStr; enlist "|") 0: stageFile;

// the header row's `date` field fails "D"$ -> null; drop it, same idiom
// load_calendar.q/load_yfinance.q both use for their own partition key.
raw:?[raw; enlist (not;(null; `date)); 0b; ()];
if[0=count raw; -2 "nothing to load after filtering"; exit 1];

// ---- writedown ------------------------------------------------------
colOrder:onDisk;
sortKey:enlist `timestamp;

writeCols:{[dir;t]
  {[dir;t;c] .Q.dd[dir;c] set t c}[dir;t] each cols t;
  (`$(string dir),"/.d") set cols t; };

writePartition:{[root;tbl;colOrder;sortKey;dt;t]
  t:colOrder xcols .Q.en[root;] delete date from t;
  dir:.Q.dd[root;] (`$string dt;tbl);
  t:sortKey xasc t;
  writeCols[dir;t];
  count t };

byDate:group exec date from raw;
nDates:count byDate;
i:0;
{[dt;ix]
  n:writePartition[root;tbl;colOrder;sortKey;dt] raw ix;
  i+:1;
  if[(0=i mod 250) or i=nDates;
    -1 "  ",(string i),"/",(string nDates)," partitions  (",(string dt),": ",(string n)," rows)"];
 }'[key byDate;value byDate];

-1 (string .z.p)," .Q.chk ",1_ string root;
.Q.chk root;

-1 (string .z.p)," done: ",(string nDates)," partition(s), ",
   (string count raw)," rows -> ",(1_ string root)," / ",string tbl;
exit 0
