//====================================================================
// Directory: modules/analytics/fxResearch/eventStudy.q
//
// About:
// Validates modules/ingest/fxResearch's lexicon-based sentiment scores
// (direction/momentum/volatility/confidence per note x currency-or-pair,
// schemas/schema_fxResearch.q's `fxSentiment`) against what the FX
// market actually did afterward - a straight event study: for every
// fxSentiment row whose `currency` key is a real tradeable PAIR (6-char,
// e.g. `EURUSD`, `USDJPY` - see modules/ingest/fxResearch/py/common.py's
// mentionsOf for how a pair mention becomes one key instead of two
// separate currency legs), look up the price at publish time and at
// publish time + each horizon in -horizons (fx_m1_yfinance, efx root),
// and compare the realized move's sign/size against the note's own
// `direction` score.
//
// Deliberately restricted to pair-shaped keys only, not every row in
// fxSentiment: a lone single-currency mention (e.g. `JPY` with no pair
// in the same sentence) would need a base/quote convention decision
// (does "JPY direction +1" mean USD/JPY up or down?) this file doesn't
// make - those rows still exist in fxSentiment for dashboard/archive use,
// just outside this validation pass. A future pass could fold them in
// with an explicit per-currency default-pair + sign convention table.
//
// Join mechanics: `aj` (as-of join) against fx_m1_yfinance's minute bars
// - the same "find the price at-or-before this moment" idiom
// modules/analytics/markout/markOutImpact.q uses for its own forward-
// return calc. entryPx = price at-or-before the note's publish
// timestamp; exitPx[h] = price at-or-before publish+h for each horizon
// h. A pair with no bars covering the note's date (market closed, or
// outside fx_m1_yfinance's loaded date range) gets a null return, not a
// zero - excluded from hit-rate/correlation, not counted as a miss.
//
// Usage (from openQ/core, both HDBs already on disk - no live process
// needed):
//   q ../modules/analytics/fxResearch/eventStudy.q
//     -fxresearch C:/data/fxResearch -efxroot C:/data/db1/efx
//     -horizons 1,4,24 [-minMentions 2] [-minAbsDirection 0.1]
//====================================================================

args:.Q.opt .z.x;
fxresearchRoot:hsym `$$[`fxresearch in key args; first args`fxresearch; "C:/data/fxResearch"];
efxRoot:hsym `$$[`efxroot in key args; first args`efxroot; "C:/data/db1/efx"];
horizonsH:"J"$$[`horizons in key args; "," vs first args`horizons; ("1";"4";"24")];
minMentions:"J"$$[`minMentions in key args; first args`minMentions; "1"];
minAbsDirection:"F"$$[`minAbsDirection in key args; first args`minAbsDirection; "0.0"];

-1 "loading fxResearch (",(1_ string fxresearchRoot),") and efx (",(1_ string efxRoot),") ...";
system "l ",1_ string fxresearchRoot;
sent:0!select from fxSentiment where mentionCount>=minMentions, (abs direction)>=minAbsDirection;
-1 "  ",(string count sent)," fxSentiment row(s) after mentionCount/direction filters";

// pair-shaped keys only: 6 letters, both halves known ISO codes (reuse
// the same list py/common.py's ISO_CODES carries - duplicated here
// deliberately rather than shared, since this is q and that's Python;
// keep both lists in sync if either ever changes).
isoCodes:`USD`EUR`JPY`GBP`AUD`NZD`CAD`CHF`CNY`CNH`HKD`SGD`KRW`INR`IDR`MYR`PHP`THB`TWD`VND`MXN`BRL`ZAR`TRY`SEK`NOK`DKK`PLN`HUF`CZK`RUB;
isPairFull:{[c]
  s:string c;
  if[6<>count s;:0b];
  ((`$s 0 1 2) in isoCodes) and (`$s 3 4 5) in isoCodes
 };
sent:update isPairFull:isPairFull each currency from sent;
pairSent:0!select from sent where isPairFull;
// `currency` comes back enumerated against fxResearch's own sym domain -
// de-enumerate before joining against a DIFFERENT HDB root's (efx's)
// plain `sym` column, or `aj` silently matches nothing (two different
// enum domains can assign the same symbol different integer codes, so
// an enum-vs-enum or enum-vs-plain compare across roots just never hits
// - no error, just every row null). See q_kdb_gotchas memory: enum
// columns must be de-enumerated via `$string col, not `symbol$col.
// same fix for `source` - any enumerated-symbol column read out of this
// HDB is at risk the moment a SECOND root (efx, below) gets `l-ed into
// the same session: both roots share one process-global `sym` domain,
// and loading efx's much larger universe into it can shift what integer
// code `source`'s existing values point at - confirmed live (this
// column silently turned into FX-pair-looking strings after efx loaded,
// with no error at all).
pairSent:update currency:`$string currency, source:`$string source from pairSent;
-1 "  ",(string count pairSent)," row(s) with a real pair key (",("," sv string distinct pairSent`currency),")";

system "l ",1_ string efxRoot;
-1 "  fx_m1_yfinance date range: ",(string min date),"-",string max date;

// as-of price lookup: for each (sym;targetTime), the most recent
// fx_m1_yfinance bar at or before targetTime, via `aj` - aj's right-hand
// table must be sorted by BOTH join columns (sym, then timestamp within
// each sym), not sym alone - sorted once here, reused for entry AND
// every horizon's exit price lookup rather than re-sorting per call.
pxs:`sym`timestamp xasc select sym,timestamp,close from fx_m1_yfinance;

priceAt:{[pxs;sym;t]
  q:([] sym:sym; timestamp:t);
  (aj[`sym`timestamp; q; pxs])`close
 };

entryPx:priceAt[pxs;pairSent`currency;pairSent`timestamp];
pairSent:update entryPx:entryPx from pairSent;

results:raze {[pxs;pairSent;h]
  exitT:pairSent[`timestamp]+`timespan$h*3600*1000000000;
  exitPx:priceAt[pxs;pairSent`currency;exitT];
  ret:log exitPx%pairSent`entryPx;
  ([] horizon:h; currency:pairSent`currency; source:pairSent`source; noteId:pairSent`noteId;
     direction:pairSent`direction; mentionCount:pairSent`mentionCount;
     entryPx:pairSent`entryPx; exitPx:exitPx; realizedRet:ret)
 }[pxs;pairSent] each horizonsH;
results:select from results where not null entryPx, not null exitPx, not null realizedRet;
-1 "  ",(string count results)," (note,horizon) pair(s) with both an entry and exit price";

summary:0!select
  n:count i,
  hitRate:avg signum[direction]=signum realizedRet,
  corr:cor[direction;realizedRet],
  avgRealizedBpsWhenBullish:1e4*avg realizedRet where direction>0,
  avgRealizedBpsWhenBearish:1e4*avg realizedRet where direction<0
  by horizon from results;

-1 "";
-1 "=== Event study: sentiment direction vs realized return, by horizon (hours) ===";
show summary;

summaryBySource:0!select
  n:count i,
  hitRate:avg signum[direction]=signum realizedRet,
  corr:cor[direction;realizedRet]
  by horizon,source from results;
-1 "";
-1 "=== ... broken down by source ===";
show summaryBySource;

exit 0
