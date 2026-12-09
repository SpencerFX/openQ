//====================================================================
// Directory: modules/analytics/fxResearch/centralBankEventStudy.q
//
// About:
// Extends eventStudy.q's sentiment-vs-realized-return validation to
// schema_fxResearch.q's `centralBanks` table (official Fed/ECB/BOE/BOC/
// SNB/RBA/BOJ speeches and statements, scored the same lexicon way as
// fxSentiment) - with one addition eventStudy.q doesn't need: a real
// release TIMESTAMP, borrowed from schema_calendar.q's `econCal`.
//
// Why econCal is needed at all: confirmed directly against the real
// archive - 86% of centralBanks rows (461 of 532) carry a timestamp of
// exactly midnight. That's not a real release time, it's the scraper
// recording only the publish DATE off each central bank's own
// speech-listing page (none of the 7 scrape_<bank>.py sources expose
// time-of-day). An event study anchored to midnight on a date the real
// event happened at, say, 14:15 UTC would be reading price up to 14+
// hours stale or fresh relative to the actual release - exactly the
// kind of silent-wrong-number mistake this repo's own house style
// insists on catching rather than shipping. econCal's `time` column
// (its source, fxStreet, does capture real release times for
// Central Banks/Interest Rates category events) supplies what the
// centralBanks scrapers themselves can't.
//
// Matching centralBanks -> econCal: no shared join key exists (two
// independent scrapers, two independent id schemes) - so this matches
// on (country, date, category in `Central Banks`/`Interest Rates`),
// then disambiguates same-day multiples via, in order: (1) the
// centralBanks row's own `speaker` field - if any whitespace token of
// it (4+ chars, so "the"/"of"/titles like "Dr" don't false-match)
// appears in the econCal event text, that's the match; (2) the HIGH-
// importance candidate, if exactly one; (3) the earliest candidate.
// `matchMethod` on the output records which rule actually fired, and
// `matched`:0b (falling back to centralBanks' own, usually-midnight,
// timestamp) is never silently blended in with real matches - every
// summary below is cut both ways so the "does precise timing even
// matter" question has a real, falsifiable answer rather than being
// asserted.
//
// Currency -> pair + sign convention: direction scores are PER
// CURRENCY ("hawkish"/"strengthen" is in the UP lexicon - see
// py/common.py's _DIRECTION_UP/_DOWN), not per pair, so a currency
// quoted as the BASE of its natural pair (EUR/GBP/AUD/NZD - same
// convention openDash's fxEvent.js CCY_PAIR table already uses) needs
// no sign change; a currency quoted as the pair's QUOTE side (JPY in
// USDJPY, CHF in USDCHF, CAD in USDCAD, and USD itself via the same
// EURUSD "dollar proxy" fxEvent.js falls back to) needs its REALIZED
// RETURN sign flipped before comparing to direction - "JPY direction
// +1" (yen strengthens) means USDJPY should FALL, not rise. Restricted
// to the 8 currencies below (EUR/JPY/USD/GBP/CHF/CAD/AUD/NZD cover 496
// of 532 real rows, ~93%) rather than every currency centralBanks
// happens to mention, since fx_m1_yfinance's own coverage and this
// sign convention are both only confirmed for G10-style pairs.
//
// Usage (both HDBs + calendar already on disk - no live process
// needed):
//   q modules/analytics/fxResearch/centralBankEventStudy.q
//     -fxresearch C:/data/fxResearch -calendar C:/data/calendar
//     -efxroot C:/data/db1/efx -horizons 1,4,24
//====================================================================

args:.Q.opt .z.x;
fxresearchRoot: $[`fxresearch in key args; first args`fxresearch; "C:/data/fxResearch"];
calendarRoot:   $[`calendar in key args; first args`calendar; "C:/data/calendar"];
efxRoot:        $[`efxroot in key args; first args`efxroot; "C:/data/db1/efx"];
horizonsH:"J"$$[`horizons in key args; "," vs first args`horizons; ("1";"4";"24")];

-1 "loading centralBanks (",fxresearchRoot,"), econCal (",calendarRoot,"), efx (",efxRoot,") ...";
system "l ",fxresearchRoot;
cb:0!select from centralBanks;
// de-enumerate every symbol column from THIS root right now, before any
// other root loads - eventStudy.q's own header documents why: an
// on-disk symbol column stays enum-TYPED (confirmed: type 20h, not
// plain 11h) even after a plain select materializes it into memory, and
// its underlying int codes point into the one process-global `sym`
// domain every `system"l"`-loaded root shares. Loading calendar/efx
// below shifts what string sits at each of those codes, silently
// corrupting centralBank/currency if they're left enum-typed past that
// point - confirmed the hard way: bankCountry's lookup below returned
// 0 matches out of 532 until this fix, despite the identical lookup
// working in isolation right after loading fxresearch alone.
cb:update centralBank:`$string centralBank, currency:`$string currency from cb;
-1 "  ",(string count cb)," centralBanks row(s)";

system "l ",calendarRoot;
calCats:`$("Central Banks";"Interest Rates");
cal:0!select date,time,country,event,importance from econCal where category in calCats;
// same de-enumeration, same reason, before efx loads next
cal:update country:`$string country, event:`$string event, importance:`$string importance from cal;
-1 "  ",(string count cal)," econCal Central Banks/Interest Rates row(s)";

system "l ",efxRoot;
-1 "  fx_m1_yfinance date range: ",(string min date),"-",string max date;

//--------------------------------------------------------------------
// centralBank -> econCal country code
//--------------------------------------------------------------------
/ q has no reliable continuation of a top-level (non-function-body)
/ statement across a line break - this dict literal must stay on one line
bankCountry:`FederalReserve`ECB`BankOfEngland`BankOfCanada`SNB`RBA`BankOfJapan!`US`EMU`UK`CA`CH`AU`JP;
cb:update country:bankCountry centralBank from cb;
cb:select from cb where not null country;
-1 "  ",(string count cb)," row(s) with a mapped econCal country";

//--------------------------------------------------------------------
// Match each centralBanks row to its real econCal release time
//--------------------------------------------------------------------
cal:`country`date xasc cal;
calByCD:{[cal;ctry;dt] select from cal where country=ctry, date=dt}[cal];

speakerTokens:{[s]
  toks:" " vs upper s;
  toks where 4<=count each toks
 };

matchOne:{[calByCD;cb1]
  cands:calByCD[cb1`country;cb1`date];
  n:count cands;
  if[n=0; :(0Nt;`none)];
  if[n=1; :(first cands`time;`onlyCandidate)];
  spk:speakerTokens cb1`speaker;
  evTxt:upper string cands`event;
  matchedIdx:-1;
  if[count spk;
    i:0;
    do[count evTxt;
      txt:evTxt[i];
      found:0b;
      j:0;
      do[count spk;
        if[txt like "*",spk[j],"*"; found:1b];
        j+:1];
      if[found and matchedIdx=-1; matchedIdx:i];
      i+:1]
   ];
  if[matchedIdx>=0; :(cands[`time][matchedIdx];`speakerName)];
  hiMask:cands[`importance]=`HIGH;
  if[1=sum hiMask; :(first cands[`time][where hiMask]; `highImportance)];
  (first asc cands`time; `earliest)
 };

matches:matchOne[calByCD] each cb;
cb:update matchedTime:first each matches, matchMethod:last each matches from cb;
cb:update matched:not null matchedTime from cb;
cb:update preciseTimestamp:?[matched;`timestamp$date+matchedTime;timestamp] from cb;

-1 "";
-1 "=== Match quality ===";
show select n:count i by matchMethod from cb;
-1 "matched overall: ",string avg cb`matched;

//--------------------------------------------------------------------
// Currency -> pair + sign (base-quoted currencies need no flip; a
// currency quoted on the pair's QUOTE side needs its realized return
// sign flipped before comparing to direction - see file header)
//--------------------------------------------------------------------
/ a space-separated numeric list with a leading "-" on some tokens is
/ ambiguous between "a new negative-literal element" and "subtract from
/ the previous element" - a comma-separated literal sidesteps that
/ entirely, unlike the plain symbol list above (no sign ambiguity there)
pairOf:  `EUR`GBP`AUD`NZD`JPY`CHF`CAD`USD!`EURUSD`GBPUSD`AUDUSD`NZDUSD`USDJPY`USDCHF`USDCAD`EURUSD;
signOf:  `EUR`GBP`AUD`NZD`JPY`CHF`CAD`USD!(1f;1f;1f;1f;-1f;-1f;-1f;-1f);

cb:update pair:pairOf currency, sgn:signOf currency from cb;
study:select from cb where not null pair, not null direction, mentionCount>=1;
-1 "";
-1 "  ",(string count study)," row(s) with a supported currency->pair mapping";

//--------------------------------------------------------------------
// aj against fx_m1_yfinance - same as-of "price at or before this
// moment" idiom as eventStudy.q/markOutImpact.q. pxs sorted once by
// (sym,timestamp), reused for entry and every horizon's exit lookup.
//--------------------------------------------------------------------
pxs:`sym`timestamp xasc select sym,timestamp,close from fx_m1_yfinance;
priceAt:{[pxs;sym;t]
  q:([] sym:sym; timestamp:t);
  (aj[`sym`timestamp; q; pxs])`close
 };

study:update entryPx:priceAt[pxs;pair;preciseTimestamp] from study;

results:raze {[pxs;study;h]
  exitT:study[`preciseTimestamp]+`timespan$h*3600*1000000000;
  exitPx:priceAt[pxs;study`pair;exitT];
  rawRet:log exitPx%study`entryPx;
  alignedRet:(study`sgn)*rawRet;
  ([] horizon:h; currency:study`currency; pair:study`pair; centralBank:study`centralBank;
     matched:study`matched; matchMethod:study`matchMethod; direction:study`direction;
     mentionCount:study`mentionCount; entryPx:study`entryPx; exitPx:exitPx;
     realizedRet:rawRet; alignedRet:alignedRet)
 }[pxs;study] each horizonsH;
results:select from results where not null entryPx, not null exitPx, not null alignedRet;
-1 "  ",(string count results)," (note,horizon) pair(s) with both an entry and exit price";

summary:0!select
  n:count i,
  hitRate:avg signum[direction]=signum alignedRet,
  corr:cor[direction;alignedRet],
  avgAlignedBpsWhenBullish:1e4*avg alignedRet where direction>0,
  avgAlignedBpsWhenBearish:1e4*avg alignedRet where direction<0
  by horizon from results;

-1 "";
-1 "=== Central bank sentiment vs realized FX return, by horizon (hours) ===";
show summary;

-1 "";
-1 "=== ... does a real econCal timestamp actually matter? matched vs midnight-fallback ===";
byMatch:0!select
  n:count i,
  hitRate:avg signum[direction]=signum alignedRet,
  corr:cor[direction;alignedRet]
  by horizon,matched from results;
show byMatch;

-1 "";
-1 "=== ... broken down by currency ===";
byCcy:0!select
  n:count i,
  hitRate:avg signum[direction]=signum alignedRet,
  corr:cor[direction;alignedRet]
  by horizon,currency from results;
show byCcy;

exit 0
