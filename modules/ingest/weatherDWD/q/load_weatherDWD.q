// modules/ingest/weatherDWD/q/load_weatherDWD.q
//
// Ingest a pipe-delimited staging CSV of DWD (Deutscher Wetterdienst)
// daily "kl" station rows (written by ../py/fetch_sources.py, which
// itself downloads+unzips+parses DWD's per-station bulk ZIP files -
// see schema_weatherDWD.q's header for why that's a different shape
// from modules/ingest/weather/'s per-city API calls) and write/
// overwrite date partitions of `dwdDaily` in a kdb+ date-partitioned
// HDB (default C:/data/weatherDWD).
//
// SCHEMA-DRIVEN, identical convention to every other loader here
// (load_weather.q, load_macroStats.q, load_calendar.q): the on-disk
// column order and the CSV parse-type string are both derived from
// `dwdDaily`'s definition in -schema (schemas/schema_weatherDWD.q) via
// `meta` - there is no hard-coded column list here.
//
// Staging CSV (header row required, `|`-delimited, column 1 = `date`
// the partition key, columns 2.. = dwdDaily's value columns in schema
// order - see fetch_sources.py's STAGE_HEADER).
//
// Every date partition present in the staging file is REWRITTEN
// WHOLESALE from that file - same idempotent-per-run idiom as every
// other ingest module here. DWD's "recent" ZIP is a rolling ~1.5-year
// window per station, so a re-run adds newer dates and refreshes
// whatever's still in that window; it does not reach further back than
// DWD itself retains in "recent" (use the "historical" archive for
// that - not wired by this module, see the README's "Known gaps").
// Ends with .Q.chk so dwdDaily never 'paths on out-of-range dates.
//
// Usage:
//   q load_weatherDWD.q -stage <csv> -db <hdbRoot> -schema <schema.q>

args:.Q.opt .z.x;
if[not all `stage`db`schema in key args;
  -2 "usage: q load_weatherDWD.q -stage <csv> -db <hdbRoot> -schema <schema.q>";
  exit 1];

stageFile:hsym `$first args`stage;
root:hsym `$first args`db;
tbl:`dwdDaily;
schemaPath:first args`schema;
if[()~key stageFile; -2 "stage file not found: ",1_ string stageFile; exit 1];
if[()~key hsym `$schemaPath; -2 "schema file not found: ",schemaPath; exit 1];

system "l ",schemaPath;
if[not tbl in tables `.; -2 (string tbl)," is not a table defined by ",schemaPath; exit 1];

// ---- derive CSV layout + parse types from the schema ------------------
onDisk:cols tbl;                       // on-disk column order (no `date - virtual)
mt:exec c!t from meta tbl;             // column -> kdb type char
csvCols:enlist[`date],onDisk;
parseStr:upper "d",mt onDisk;

-1 (string .z.p)," reading ",(1_ string stageFile),"  -> ",(string tbl),
   " (",("," sv string csvCols),"  ",parseStr,")";
raw:csvCols xcol (parseStr; enlist "|") 0: stageFile;

// the header row's `date` field fails "D"$ -> null; drop it, same idiom
// as every other loader here.
raw:?[raw; enlist (not;(null; `date)); 0b; ()];
if[0=count raw; -2 "nothing to load after filtering"; exit 1];

// ---- writedown ------------------------------------------------------
colOrder:onDisk;
sortKey:enlist `city;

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
  if[(0=i mod 50) or i=nDates;
    -1 "  ",(string i),"/",(string nDates)," partitions  (",(string dt),": ",(string n)," rows)"];
 }'[key byDate;value byDate];

-1 (string .z.p)," .Q.chk ",1_ string root;
.Q.chk root;

-1 (string .z.p)," done: ",(string nDates)," partition(s), ",
   (string count raw)," rows -> ",(string tbl)," @ ",1_ string root;
exit 0
