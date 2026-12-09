//====================================================================
// Directory: modules/backtest/sweep_timeframes.q
//
// About:
// Multi-timeframe extension of modules/backtest/sweep_indicators.q:
// runs every alpha in .bt.alphas.registry against every real FX pair
// in fx_m1_dukasCopy (schema_efx.q), at EVERY timeframe derivable from
// the 1-minute source (.bt.resample.timeframes - m1/m5/m15/m30/h1/h4/
// d1, see resample.q), using the same composed pipeline
// sweep_indicators.q uses:
//   alpha (entry) -> .bt.alphas.registry[alphaName]
//   portfolio (sizing) -> .bt.portfolio.atrRiskSized
//   risk (TP/SL overlay) -> .bt.risk.bracketTPSL
//   execution -> .bt.execution.immediate
// cfg (atrN/stopMult/rrRatio/...) is held IDENTICAL across every
// timeframe - the standard trading convention that "RSI(14)" means 14
// bars of whatever timeframe you're looking at, not 14 fixed minutes -
// so the comparison across timeframes is apples-to-apples in bar-count
// terms, not wall-clock terms.
//
// Each symbol's 1-minute window is loaded from disk exactly ONCE
// (the expensive part) and resampled to every timeframe in memory
// (cheap) - not re-queried per timeframe.
//
// Not a tp/rdb/idb/cep pipeline, same as run.q/service.q/
// sweep_indicators.q - a plain script outside core/init.q's
// machinery, strictly READ-ONLY against -efxroot.
//
// Run from the repo root:
//   q modules/backtest/sweep_timeframes.q [-efxroot C:/data/db1/efx]
//     [-sDate 2025.01.01] [-eDate 2025.12.31]
//     [-syms all|aud_cad,eur_usd,...] [-alphas all|rsi,macd,...]
//     [-timeframes all|m1,h1,d1,...]
//     [-atrN 14] [-stopMult 2] [-rrRatio 2] [-riskPerTrade 0.01]
//     [-maxAbsPos 0.5] [-costBp 1] [-lag 1] [-barsPerYear 132480]
//     [-out scripts/logs/backtest_sweep_timeframes_results.csv]
// barsPerYear is interpreted PER TIMEFRAME automatically (see
// .sweep.priv.barsPerYearFor below) - a flat 132480 (1-minute's own
// annualization) would badly misstate sharpe at d1/h4/etc, so the
// -barsPerYear flag instead gives the annualization for m1 and every
// other timeframe's is derived from it by the same ratio
// .bt.resample.timeframes' bar sizes imply.
//====================================================================

system "l modules/backtest/backtest.q";
system "l modules/backtest/resample.q";
system "l schemas/schema_efx.q";

args:.Q.opt .z.x;
opt:{[args;k;def] $[k in key args;first args k;def]};

efxroot: opt[args;`efxroot;"C:/data/db1/efx"];
sDate:   "D"$opt[args;`sDate;"2025.01.01"];
eDate:   "D"$opt[args;`eDate;"2025.12.31"];
symsArg: opt[args;`syms;"all"];
alphasArg: opt[args;`alphas;"all"];
tfArg:   opt[args;`timeframes;"all"];
atrN:        "J"$opt[args;`atrN;"14"];
stopMult:    "F"$opt[args;`stopMult;"2"];
rrRatio:     "F"$opt[args;`rrRatio;"2"];
riskPerTrade:"F"$opt[args;`riskPerTrade;"0.01"];
maxAbsPos:   "F"$opt[args;`maxAbsPos;"0.5"];
costBp:      "F"$opt[args;`costBp;"1"];
lag:         "J"$opt[args;`lag;"1"];
barsPerYearM1: "F"$opt[args;`barsPerYear;"132480"];
outPath:     opt[args;`out;"scripts/logs/backtest_sweep_timeframes_results.csv"];

// resolve outPath to an ABSOLUTE path now, before loading the archive -
// `system "l ",efxroot` below changes q's own current directory to the
// archive root (same gotcha run.q/service.q/sweep_indicators.q's own
// headers already note for repo-root-relative LOADS), so a relative
// outPath resolved any later would silently land under the archive
// root instead of the repo.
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

allTF:key .bt.resample.timeframes;
tfNames:$[tfArg~"all";allTF;`$"," vs tfArg];
missingTF:tfNames where not tfNames in allTF;
if[count missingTF;'"unknown timeframe(s) (not in .bt.resample.timeframes): ",", " sv string missingTF];

//@func  | .sweep.priv.barsPerYearFor
//@desc
// barsPerYearM1 scaled by the ratio of m1's bar size to this
// timeframe's bar size, so sharpe's annualization is correct at every
// timeframe (e.g. d1's barsPerYear comes out ~252, not 132480).
//@desc
.sweep.priv.barsPerYearFor:{[barsPerYearM1;tfName] barsPerYearM1*(.bt.resample.timeframes`m1)%.bt.resample.timeframes tfName};

//@func  | .sweep.priv.emptyStats
//@desc  | same 13-key null-stats shape sweep_indicators.q uses.
.sweep.priv.emptyStats:`totalReturn`sharpe`maxDrawdown`hitRate`numTrades`avgTurnover`numWins`numLosses`winRate`avgRMultiple`totalRMultiple`avgWinR`avgLossR!(0n;0n;0n;0n;0N;0n;0N;0N;0n;0n;0n;0n;0n);

//@func  | .sweep.priv.safeRun
//@desc  | protected multi-stage run - see sweep_indicators.q's own
//          header note on why .[f;argList;handler], never
//          @[f[args];;handler] (eager-eval, doesn't actually protect).
.sweep.priv.safeRun:{[pipeline;cfg;bars]
  bt:.[.bt.run;(bars;pipeline;cfg);{[e] (`ERR;e)}];
  if[`ERR~first bt;:(0b;last bt;())];
  st:.[.bt.stats;(bt;cfg);{[e] (`ERR;e)}];
  if[`ERR~first st;:(0b;last st;())];
  tr:.[.bt.tradeStats;(bt;cfg);{[e] (`ERR;e)}];
  if[`ERR~first tr;:(0b;last tr;())];
  (1b;"";st,tr)
 };

//@func  | .sweep.priv.runCombo
//@desc  | one (timeframe,alphaName) combo against an already-resampled
//          bars table for one symbol.
.sweep.priv.runCombo:{[cfgBase;tfName;barsPerYearM1;bars;alphaName;symArg]
  cfg:cfgBase,enlist[`barsPerYear]!enlist .sweep.priv.barsPerYearFor[barsPerYearM1;tfName];
  base:`timeframe`alphaName`sym`nBars`ok`err!(tfName;alphaName;symArg;count bars;0b;"");
  if[0=count bars;:base,.sweep.priv.emptyStats];
  pipeline:`alpha`portfolio`risk`execution!(.bt.alphas.registry[alphaName];`.bt.portfolio.atrRiskSized;`.bt.risk.bracketTPSL;`.bt.execution.immediate);
  res:.sweep.priv.safeRun[pipeline;cfg;bars];
  ok:res 0; err:res 1; st:res 2;
  base:`timeframe`alphaName`sym`nBars`ok`err!(tfName;alphaName;symArg;count bars;ok;err);
  $[ok;base,st;base,.sweep.priv.emptyStats]
 };

cfgBase:`atrN`stopMult`rrRatio`riskPerTrade`maxAbsPos`costBp`lag!(atrN;stopMult;rrRatio;riskPerTrade;maxAbsPos;costBp;lag);

-1 "";
-1 "=== sweep: ",(string count alphaNames)," alpha(s) x ",(string count syms)," symbol(s) x ",(string count tfNames)," timeframe(s) = ",(string (count alphaNames)*(count syms)*count tfNames)," run(s) ===";
-1 "window: ",(string sDate)," - ",(string eDate),"  timeframes: ",", " sv string tfNames;
-1 "";

results:();
si:0;
while[si<count syms;
  symArg:syms si;
  m1bars:0!select from fx_m1_dukasCopy where date within (sDate;eDate), sym=symArg;
  ti:0;
  while[ti<count tfNames;
    tfName:tfNames ti;
    tfBars:$[tfName=`m1;m1bars;.bt.resample.bars[m1bars;.bt.resample.timeframes tfName]];
    rowsForTf:{[cfgBase;tfName;barsPerYearM1;tfBars;symArg;alphaName] .sweep.priv.runCombo[cfgBase;tfName;barsPerYearM1;tfBars;alphaName;symArg]}[cfgBase;tfName;barsPerYearM1;tfBars;symArg] each alphaNames;
    results,:rowsForTf;
    ti+:1
   ];
  -1 "  [",(string si+1),"/",(string count syms),"] ",(string symArg)," (",(string count m1bars)," m1 bars) - ",(string count tfNames)," timeframe(s) done";
  si+:1
 ];

resultsT:([] timeframe:`symbol$(); alphaName:`symbol$(); sym:`symbol$(); nBars:`long$(); ok:`boolean$(); err:();
  totalReturn:`float$(); sharpe:`float$(); maxDrawdown:`float$(); hitRate:`float$();
  numTrades:`long$(); avgTurnover:`float$(); numWins:`long$(); numLosses:`long$();
  winRate:`float$(); avgRMultiple:`float$(); totalRMultiple:`float$(); avgWinR:`float$(); avgLossR:`float$());
resultsT:resultsT upsert results;

nFailed:sum not resultsT`ok;
-1 "";
-1 "=== done: ",(string count resultsT)," run(s), ",(string count[resultsT]-nFailed)," ok, ",(string nFailed)," failed/skipped ===";

ok:select from resultsT where ok;

-1 "";
-1 "=== per-timeframe, per-alpha summary (sorted by timeframe, then median sharpe desc) ===";
summary:`timeframe xasc `medSharpe xdesc 0!select
  avgTotalReturn:avg totalReturn, medSharpe:med sharpe, avgMaxDD:avg maxDrawdown,
  avgWinRate:avg winRate, avgRMultiple:avg avgRMultiple,
  pctPositive:100f*(sum totalReturn>0f)%count i,
  n:count i
 by timeframe, alphaName from ok;
show summary;

-1 "";
-1 "=== best alpha per timeframe, by median sharpe (xasc/xdesc are stable sorts, so this relies on summary's own medSharpe-desc order within each timeframe group) ===";
show 0!select first alphaName, first medSharpe, first avgTotalReturn, first avgRMultiple by timeframe from summary;

-1 "";
-1 "writing full detail to ",outPath;
delim:",";
(hsym `$outPath) 0: delim 0: resultsT;
-1 "wrote ",(string count resultsT)," row(s)";

exit 0
