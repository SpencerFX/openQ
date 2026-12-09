// modules/ingest/macroStats/q/load_macroStats.q
//
// Ingest a pipe-delimited staging CSV of G10 central-bank rate rows
// (written by ../py/fetch_sources.py) and write/overwrite date
// partitions of the `macroRate` table in a kdb+ date-partitioned HDB
// (default C:/data/macroStats).
//
// SCHEMA-DRIVEN, same convention as modules/ingest/calendar/q/
// load_calendar.q and modules/ingest/yfinance/q/load_yfinance.q: the
// on-disk column order and the CSV parse-type string are both derived
// from -table's definition in -schema (schemas/schema_macroStats.q) via
// `meta` - there is no hard-coded column list here, so a schema change
// (a new column) needs no change here.
//
// Staging CSV (header row required, `|`-delimited - no source in this
// module ever emits a literal `|` in a value, all fields are numeric
// codes/rates, so this sidesteps CSV quoting entirely, same reasoning
// as load_calendar.q):
//   date|currency|seriesType|seriesId|rate|unit|sourceOrg|collectedAt
// Column 1 is `date` (YYYY-MM-DD), the partition key - dropped from the
// on-disk table, same as -table's own schema stub. Columns 2.. are
// -table's value columns in schema order.
//
// Each fetch_sources.py run re-pulls each series' FULL available
// history (these archives are small - a few thousand rows per series,
// not millions), so like load_calendar.q, every date partition present
// in the staging file is REWRITTEN WHOLESALE from that file - re-running
// (to pick up a revised/backfilled value, or a freshly added series) is
// idempotent with no extra bookkeeping. Ends with .Q.chk so this table
// doesn't 'path on out-of-range dates.
//
// Usage:
//   q load_macroStats.q -stage <csv> -db <hdbRoot> -schema <schema.q> [-table macroRate]

args:.Q.opt .z.x;
if[not all `stage`db`schema in key args;
  -2 "usage: q load_macroStats.q -stage <csv> -db <hdbRoot> -schema <schema.q> [-table macroRate]";
  exit 1];

stageFile:hsym `$first args`stage;
root:hsym `$first args`db;
tbl:`$$[`table in key args; first args`table; "macroRate"];
schemaPath:first args`schema;
if[()~key stageFile; -2 "stage file not found: ",1_ string stageFile; exit 1];
if[()~key hsym `$schemaPath; -2 "schema file not found: ",schemaPath; exit 1];

system "l ",schemaPath;
if[not tbl in tables `.; -2 (string tbl)," is not a table defined by ",schemaPath; exit 1];

// ---- derive CSV layout + parse types from the schema ------------------
onDisk:cols tbl;                       // on-disk column order (no `date - virtual)
mt:exec c!t from meta tbl;             // column -> kdb type char
csvCols:enlist[`date],onDisk;          // date,currency,seriesType,...,collectedAt
parseStr:upper "d",mt onDisk;

-1 (string .z.p)," reading ",(1_ string stageFile),"  -> ",(string tbl),
   " (",("," sv string csvCols),"  ",parseStr,")";
raw:csvCols xcol (parseStr; enlist "|") 0: stageFile;

// the header row's `date` field fails "D"$ -> null; drop it, the same
// idiom load_calendar.q/load_yfinance.q use for their own partition-key
// column.
raw:?[raw; enlist (not;(null; `date)); 0b; ()];
if[0=count raw; -2 "nothing to load after filtering"; exit 1];

// ---- writedown ------------------------------------------------------
colOrder:onDisk;
sortKey:`currency`seriesId;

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
i:0;                                   // top-level global - visible to the
                                        // lambda below with no param needed
{[dt;ix]
  n:writePartition[root;tbl;colOrder;sortKey;dt] raw ix;
  i+:1;
  if[(0=i mod 250) or i=nDates;
    -1 "  ",(string i),"/",(string nDates)," partitions  (",(string dt),": ",(string n)," rows)"];
 }'[key byDate;value byDate];

-1 (string .z.p)," .Q.chk ",1_ string root;
.Q.chk root;

-1 (string .z.p)," done: ",(string nDates)," partition(s), ",
   (string count raw)," rows -> ",1_ string root;
exit 0
