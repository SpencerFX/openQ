// modules/ingest/fxResearch/q/load_fxAnalystExternal.q
//
// Loads a reviewed, pipe-delimited CSV of Goldman-Sachs/UBS-style
// "Google AI Overview" analyst quotes into the flat (non-partitioned)
// fxAnalystExternal table living directly under the HDB root - see
// schema_fxResearch.q's own header for why this table is kept
// deliberately separate from fxNote/fxSentiment/fxAnalyst (all real
// scraped primary sources) rather than folded into any of them.
//
// Input CSV columns (header required, `|`-delimited):
//   bank|analystName|analystPosition|currency|quote|citedOutlet|citedDate|approxAge|url
// citedDate is YYYY.MM.DD or blank; at most one of citedDate/approxAge
// should be set per row (a real date when the source gave one, its own
// relative-time label verbatim otherwise - never both, never a
// fabricated date derived from the relative label). `url` is blank for
// hand-compiled Google-AI-Overview rows (no stable URL exists) and the
// real article URL for a genuine scrape (-srctype ExchangeRatesUK).
//
// MERGE-SAFE: if fxAnalystExternal already exists on disk, existing
// rows are kept and only rows from this CSV not already present (by
// bank+analystName+quote) are appended - re-running this loader after
// pasting in another batch of quotes, or re-running the
// exchangerates.org.uk scraper, is "amend", not "overwrite", same
// contract every other loader in this module follows. `capturedDate` is
// stamped as today (.z.d) for whatever's newly appended; existing rows'
// own capturedDate is left untouched.
//
// Usage:
//   q load_fxAnalystExternal.q -stage <csv> -db <hdbRoot> -schema <schema.q> [-srctype GoogleAIOverview|ExchangeRatesUK]

args:.Q.opt .z.x;
if[not all `stage`db`schema in key args;
  -2 "usage: q load_fxAnalystExternal.q -stage <csv> -db <hdbRoot> -schema <schema.q> [-srctype GoogleAIOverview|ExchangeRatesUK]";
  exit 1];

stageFile:hsym `$first args`stage;
root:hsym `$first args`db;
schemaPath:first args`schema;
srcType:`$ $[`srctype in key args; first args`srctype; "GoogleAIOverview"];
if[()~key stageFile; -2 "stage file not found: ",1_ string stageFile; exit 1];

system "l ",schemaPath;

tbl:`fxAnalystExternal;
onDisk:cols tbl;                        // capturedDate,bank,...,sourceType,url

parseStr:"S**S**D**";                   // bank|analystName|analystPosition|currency|quote|citedOutlet|citedDate|approxAge|url
csvCols:`bank`analystName`analystPosition`currency`quote`citedOutlet`citedDate`approxAge`url;

-1 (string .z.p)," reading ",(1_ string stageFile)," -> fxAnalystExternal (sourceType: ",(string srcType),")";
raw:csvCols xcol (parseStr; enlist "|") 0: stageFile;
raw:update capturedDate:.z.d, sourceType:srcType from raw;
raw:onDisk xcols raw;

// load the root itself (not just the schema) ONLY AFTER reading the
// CSV - `\l` on a directory changes q's current directory as a side
// effect, which would otherwise break a relative -stage path. Loading
// the root is what actually loads `sym` as a global: without it, an
// enumerated column read back off disk has no domain to resolve
// against, and `string`/display on its atoms silently falls back to
// the bare numeric index ("1721" instead of "UBS") instead of erroring
// - a much worse failure mode than it sounds, since index-string
// "equality" is meaningless across runs (the same symbol can land at a
// different index depending on when it was enumerated), so comparisons
// built on it look plausible right up until they're wrong.
system "l ",1_ string root;

dir:.Q.dd[root;] enlist tbl;
existing:$[()~key dir; 0#raw; onDisk xcols get dir];
// de-enumerate back to PLAIN symbols right away. Columns written by a
// previous run of this script come back off disk already enumerated
// (type -20h) against root's sym domain, while `raw` (fresh off the
// CSV) is always plain (-11h). Concatenating the two AS-IS before
// re-enumerating - the bug this comment replaces - produces a column
// that's secretly a type-0h MIXED list (some atoms -11h, some -20h);
// `distinct`/`group by` then silently fail to treat equal-text atoms
// of different types as equal, which is exactly how 5 pasted-twice
// quotes made it onto disk as 5 duplicate rows before this was caught.
// Converting through `string` first keeps both sides uniformly plain,
// and `.Q.en[root]` is applied exactly once, at the very end, to the
// already-uniform result.
existing:update bank:`$string bank, currency:`$string currency,
  sourceType:`$string sourceType from existing;

key3:{(string x`bank; x`analystName; x`quote)};
already:distinct flip key3 existing;
newRows:raw where not (flip key3 raw) in already;

-1 (string .z.p)," ",(string count existing)," existing row(s), ",
   (string count raw)," row(s) in this CSV, ",(string count newRows)," genuinely new";

out:existing,newRows;
out:.Q.en[root] out;

{[dir;t] {[dir;t;c] .Q.dd[dir;c] set t c}[dir;t] each cols t;
  (`$(string dir),"/.d") set cols t}[dir;out];

-1 (string .z.p)," .Q.chk ",1_ string root;
.Q.chk root;

-1 (string .z.p)," done: ",(string count out)," total fxAnalystExternal row(s) -> ",1_ string root;
exit 0
