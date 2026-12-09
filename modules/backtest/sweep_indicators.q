//====================================================================
// Directory: modules/backtest/sweep_indicators.q
//
// About:
// Runs every alpha in .bt.alphas.registry (modules/backtest/
// alphas_indicators.q - the 4 original backtest.q alphas plus the 8
// new indicator-based ones: RSI, MACD, Bollinger, Stochastic, ADX,
// CCI, Williams %R, Donchian) against every one of the 63 real FX
// pairs in the EFX archive's fx_m1_dukasCopy table (1-minute bars,
// schema_efx.q - the clean DukasCopy feed, NOT fx_m1_massive's noisier
// 1768-symbol legacy yfinance set), using the full composed pipeline:
//   alpha (entry)         -> .bt.alphas.registry[alphaName]
//   portfolio (sizing)    -> .bt.portfolio.atrRiskSized  (portfolio_vol.q)
//   risk (TP/SL overlay)  -> .bt.risk.bracketTPSL         (risk_tpsl.q)
//   execution             -> .bt.execution.immediate      (backtest.q)
// portfolio and risk share the same atrN/stopMult cfg keys by design
// (see backtest.q's own header note on this) - the stop distance the
// risk stage actually places and the size the portfolio stage computed
// around that same distance stay consistent automatically, driven off
// one cfg dict.
//
// Not a tp/rdb/idb/cep pipeline and not a `-procType` role, same as
// run.q/service.q - a plain script outside core/init.q's machinery,
// strictly READ-ONLY against -efxroot.
//
// Run from the repo root:
//   q modules/backtest/sweep_indicators.q [-efxroot C:/data/db1/efx]
//     [-sDate 2025.01.01] [-eDate 2025.12.31] [-syms all|aud_cad,eur_usd,...]
//     [-alphas all|rsi,macd,...] [-atrN 14] [-stopMult 2] [-rrRatio 2]
//     [-riskPerTrade 0.01] [-maxAbsPos 0.5] [-costBp 1] [-lag 1]
//     [-barsPerYear 132480] [-out scripts/logs/backtest_sweep_results.csv]
// -syms/-alphas default to every symbol/every registry entry. One bad
// (alpha,sym) combo (e.g. a symbol with too little data in the window)
// is caught and skipped rather than aborting the whole sweep - see
// .sweep.priv.safeRun's protected-call idiom below (NOT the broken
// `@[f[args];;handler]` eager-eval pattern - .[f;argList;handler] is
// the correct protected form for a multi-arg call).
//====================================================================

system "l modules/backtest/backtest.q";
system "l schemas/schema_efx.q";

args:.Q.opt .z.x;
opt:{[args;k;def] $[k in key args;first args k;def]};

efxroot: opt[args;`efxroot;"C:/data/db1/efx"];
sDate:   "D"$opt[args;`sDate;"2025.06.01"];
eDate:   "D"$opt[args;`eDate;"2025.11.30"];
symsArg: opt[args;`syms;"all"];
alphasArg: opt[args;`alphas;"all"];
atrN:        "J"$opt[args;`atrN;"14"];
stopMult:    "F"$opt[args;`stopMult;"2"];
rrRatio:     "F"$opt[args;`rrRatio;"2"];
riskPerTrade:"F"$opt[args;`riskPerTrade;"0.01"];
maxAbsPos:   "F"$opt[args;`maxAbsPos;"0.5"];
costBp:      "F"$opt[args;`costBp;"1"];
lag:         "J"$opt[args;`lag;"1"];
barsPerYear: "F"$opt[args;`barsPerYear;"132480"];
outPath:     opt[args;`out;"scripts/logs/backtest_sweep_results.csv"];

// resolve outPath to an ABSOLUTE path now, before loading the archive -
// `system "l ",efxroot` below changes q's own current directory to the
// archive root (same gotcha run.q/service.q's own headers already note
// for repo-root-relative LOADS), so a relative outPath resolved any
// later would silently land under the archive root instead of the repo.
if[not outPath like "?:/*";
  outPath:(ssr[system "cd";"\\";"/"]),"/",outPath
 ];

-1 "Loading EFX archive (read-only): ",efxroot;
system "l ",efxroot;

allSyms:exec sym from select distinct sym from fx_m1_dukasCopy;
syms:$[symsArg~"all";allSyms;`$"," vs symsArg];
missingSyms:syms where not syms in allSyms;
if[count missingSyms;'"unknown symbol(s) (not in fx_m1_dukasCopy): ",", " sv string missingSyms];

allAlphas:key .bt.alphas.registry;
alphaNames:$[alphasArg~"all";allAlphas;`$"," vs alphasArg];
missingAlphas:alphaNames where not alphaNames in allAlphas;
if[count missingAlphas;'"unknown alpha(s) (not in .bt.alphas.registry): ",", " sv string missingAlphas];

cfg:`atrN`stopMult`rrRatio`riskPerTrade`maxAbsPos`costBp`lag`barsPerYear!
  (atrN;stopMult;rrRatio;riskPerTrade;maxAbsPos;costBp;lag;barsPerYear);

-1 "";
-1 "=== sweep: ",(string count alphaNames)," alpha(s) x ",(string count syms)," symbol(s) = ",(string (count alphaNames)*count syms)," run(s) ===";
-1 "window: ",(string sDate)," - ",(string eDate),"  cfg: ",.Q.s cfg;
-1 "";

//@func  | .sweep.priv.safeRun
//@param  | pipeline | dict
//@param  | cfg | dict
//@param  | bars | table
//@desc
// Runs one (alpha,symbol) backtest protected against a thrown error -
// a single bad combo (e.g. too few bars for a given indicator's
// warm-up window) is caught and skipped rather than aborting the whole
// sweep. `.[f;argList;handler]` is q's correct protected-call form for
// a multi-argument function - `@[f[a;b;c];;handler]` does NOT work:
// `f[a;b;c]` is evaluated eagerly BEFORE @ ever gets to protect it.
//@desc
.sweep.priv.safeRun:{[pipeline;cfg;bars]
  bt:.[.bt.run;(bars;pipeline;cfg);{[e] (`ERR;e)}];
  if[`ERR~first bt;:(0b;last bt;())];
  st:.[.bt.stats;(bt;cfg);{[e] (`ERR;e)}];
  if[`ERR~first st;:(0b;last st;())];
  tr:.[.bt.tradeStats;(bt;cfg);{[e] (`ERR;e)}];
  if[`ERR~first tr;:(0b;last tr;())];
  (1b;"";st,tr)
 };

//@func  | .sweep.priv.emptyStats
//@desc
// The 13-key stats dict shape (6 from .bt.stats, 8 from .bt.tradeStats,
// `numTrades` shared - the trade-level one wins on join), all null,
// for a combo that had no data or threw - keeps every row of the
// results table the same shape regardless of success/failure.
//@desc
.sweep.priv.emptyStats:`totalReturn`sharpe`maxDrawdown`hitRate`numTrades`avgTurnover`numWins`numLosses`winRate`avgRMultiple`totalRMultiple`avgWinR`avgLossR!(0n;0n;0n;0n;0N;0n;0N;0N;0n;0n;0n;0n;0n);

//@func  | .sweep.priv.runCombo
//@desc
// One (alphaName,symArg) combo against an ALREADY-LOADED bars table
// (the caller loads each symbol's window once and reuses it across
// every alpha, rather than re-querying the partitioned archive once
// per combo). Returns a 1-row result dict - ok:0b and an `err` field
// filled in on failure/no-data, rather than throwing.
//@desc
.sweep.priv.runCombo:{[cfg;bars;alphaName;symArg]
  base:`alphaName`sym`nBars`ok`err!(alphaName;symArg;count bars;0b;"");
  if[0=count bars;:base,.sweep.priv.emptyStats];
  pipeline:`alpha`portfolio`risk`execution!(.bt.alphas.registry[alphaName];`.bt.portfolio.atrRiskSized;`.bt.risk.bracketTPSL;`.bt.execution.immediate);
  res:.sweep.priv.safeRun[pipeline;cfg;bars];
  ok:res 0; err:res 1; st:res 2;
  base:`alphaName`sym`nBars`ok`err!(alphaName;symArg;count bars;ok;err);
  $[ok;base,st;base,.sweep.priv.emptyStats]
 };

-1 "running ",(string (count alphaNames)*count syms)," combo(s), ",(string count syms)," symbol load(s)...";

results:();
si:0;
while[si<count syms;
  symArg:syms si;
  bars:0!select from fx_m1_dukasCopy where date within (sDate;eDate), sym=symArg;
  rowsForSym:{[cfg;bars;symArg;alphaName] .sweep.priv.runCombo[cfg;bars;alphaName;symArg]}[cfg;bars;symArg] each alphaNames;
  results,:rowsForSym;
  -1 "  [",(string si+1),"/",(string count syms),"] ",(string symArg)," (",(string count bars)," bars) done";
  si+:1
 ];

resultsT:([] alphaName:`symbol$(); sym:`symbol$(); nBars:`long$(); ok:`boolean$(); err:();
  totalReturn:`float$(); sharpe:`float$(); maxDrawdown:`float$(); hitRate:`float$();
  numTrades:`long$(); avgTurnover:`float$(); numWins:`long$(); numLosses:`long$();
  winRate:`float$(); avgRMultiple:`float$(); totalRMultiple:`float$(); avgWinR:`float$(); avgLossR:`float$());
resultsT:resultsT upsert results;

nFailed:sum not resultsT`ok;
-1 "";
-1 "=== done: ",(string count resultsT)," run(s), ",(string count[resultsT]-nFailed)," ok, ",(string nFailed)," failed/skipped ===";
if[nFailed>0;
  -1 "failed combos:";
  show select alphaName,sym,err from resultsT where not ok
 ];

ok:select from resultsT where ok;

-1 "";
-1 "=== per-alpha summary across ",(string count syms)," symbol(s) (sorted by median sharpe desc) ===";
summary:`medSharpe xdesc 0!select
  avgTotalReturn:avg totalReturn, medSharpe:med sharpe, avgMaxDD:avg maxDrawdown,
  avgWinRate:avg winRate, avgRMultiple:avg avgRMultiple,
  pctPositive:100f*(sum totalReturn>0f)%count i,
  n:count i
 by alphaName from ok;
show summary;

-1 "";
-1 "writing full detail to ",outPath;
delim:",";
(hsym `$outPath) 0: delim 0: resultsT;
-1 "wrote ",(string count resultsT)," row(s)";

exit 0
