// modules/ingest/fxResearch/q/exportDate.q
//
// Exports a date's EXISTING on-disk rows for one table back into the
// same pipe-delimited staging-CSV shape load_fxResearch.q reads - the
// exact reverse of that loader. Needed because load_fxResearch.q
// REWRITES A DATE PARTITION WHOLESALE from whatever's in the staging
// file for that date (by design, documented in its own header - every
// scraper here always re-fetches a date's FULL content before writing
// it, so a wholesale rewrite is correct/idempotent for them). A
// single manually-added note for TODAY is not that - it's one row,
// and writing just that one row through the normal loader path
// silently DELETES every other source's rows already on that date.
// Confirmed the hard way: adding one Barclays note for 2026.10.16 wiped
// MUFG/ING/Sucden's same-day rows that scrape_all.py had just loaded,
// with no error or warning at all - the loader has no way to know it
// was only ever handed a partial day. py/add_manual_note.py now calls
// this FIRST (if the target date partition already exists) and merges
// the result with its own new row before loading, so the eventual
// wholesale rewrite covers the union, not just the new note.
//
// Usage:
//   q exportDate.q -date 2026.10.16 -db <hdbRoot> -schema <schema.q> -table fxNote|fxSentiment -out <csv>
// Writes a header-only file (just the column names) if that date has
// no on-disk partition for -table yet - same shape every scraper's own
// output already has, so an empty "existing" file merges in harmlessly.

args:.Q.opt .z.x;
if[not all `date`db`schema`table`out in key args;
  -2 "usage: q exportDate.q -date <YYYY.MM.DD> -db <hdbRoot> -schema <schema.q> -table fxNote|fxSentiment -out <csv>";
  exit 1];

dt:"D"$first args`date;
root:hsym `$first args`db;
tbl:`$first args`table;
schemaPath:first args`schema;
outFile:hsym `$first args`out;

system "l ",schemaPath;
if[not tbl in tables `.; -2 (string tbl)," is not a table defined by ",schemaPath; exit 1];
onDisk:cols tbl;
csvCols:enlist[`date],onDisk;

partDir:.Q.dd[root;] (`$string dt;tbl);
if[()~key partDir;
  outFile 0: enlist "|" sv string csvCols;
  -1 "no existing partition for ",(string dt)," - wrote header-only ",1_ string outFile;
  exit 0];

system "l ",1_ string root;
t:0!select from tbl where date=dt;

// de-enumerate every symbol column before formatting back out as plain
// text (see modules/analytics/fxResearch/eventStudy.q's own comment on
// this exact gotcha - reading an enum column straight back as a string
// via `string` on the raw value would print its underlying int code,
// not the symbol text).
mt:exec c!t from meta t;
symCols:where "s"=mt;
t:![t;();0b;symCols!{[c] `$string c} each symCols];

dateStr:ssr[string dt;".";"-"];

// one column -> one CSV field, column-type-aware so date/timestamp come
// out in the exact dash/D-separated shape load_fxResearch.q's own 0:
// call expects (confirmed round-trips: "P"$ of this exact construction
// gives back the identical timestamp) - everything else (symbol/float/
// int/string) just needs `string`.
fmtCol:{[t;c]
  v:t c;
  tc:type v;
  // the free-text columns (title/author/url/snippet) are ALREADY a
  // list of strings, one char-vector per row - but an on-disk splayed
  // column loads as type 77h (a mapped/nested variant), not the plain
  // 0h an in-memory list of strings would be, so checking tc=0h isn't
  // enough. `string` is atomic and keeps recursing past "this is
  // already a string" down to individual CHARACTERS otherwise,
  // exploding e.g. "FX Daily" into (,"F";,"X";," ";,"D";...) instead of
  // leaving it alone - the exact same trap hit (and fixed the same
  // way) in showExamples.q earlier this session. Check the FIRST
  // element's type instead of the container's: if it's already a char
  // vector (10h), this column is already strings regardless of
  // whether the container reports 0h or 77h - leave it untouched.
  alreadyString:(count v) and 10h=type first v;
  $[tc=14h; ssr[;".";"-"] each string v;
    tc=12h; {[x] (ssr[string `date$x;".";"-"]),"D",(string `second$x),".000000000"} each v;
    alreadyString; v;
    string v]
 };

cols2_9:1_csvCols;  // every column after `date (date itself handled via dateStr, constant per row)
fields:fmtCol[t;] each cols2_9;  // list of per-column string-vectors, same row order as t

rows:{[fields;dateStr;i]
  "|" sv enlist[dateStr],({[x;i] x i}[;i] each fields)
 }[fields;dateStr] each til count t;

outFile 0: enlist["|" sv string csvCols],rows;
-1 (string count t)," row(s) for ",(string dt)," -> ",1_ string outFile;
exit 0
