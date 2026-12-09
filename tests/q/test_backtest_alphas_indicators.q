// Tests for modules/backtest/alphas_indicators.q (RSI/MACD/Bollinger/
// Stochastic/ADX/CCI/Williams %R/Donchian entry alphas, plus
// .bt.alphas.registry) against the real EFX 1-minute archive - no
// synthetic fixture, since these alphas are thin wrappers over
// indicators.q's already-verified math and the thing worth checking is
// that they behave sanely (right length, no stray nulls, signals that
// actually vary) over real data, and that every registry entry
// composes with the existing .bt.run/.bt.stats engine with zero
// errors. READ-ONLY against the archive, like every other
// modules/backtest test/script. Run from the openQ root:
//   q tests/q/test_backtest_alphas_indicators.q [-efxroot <path>]
// -efxroot defaults to C:/data/db1/efx. Prints PASS:/FAIL: lines and
// exits with the failure count.

system "l modules/backtest/backtest.q";
system "l modules/backtest/alphas_indicators.q";
system "l schemas/schema_efx.q";

args:.Q.opt .z.x;
opt:{[args;k;def] $[k in key args;first args k;def]};
efxroot:opt[args;`efxroot;"C:/data/db1/efx"];
system "l ",efxroot;

pass:0;fail:0;
check:{[ok;msg] $[1b~ok;[pass+:1;-1 "PASS: ",msg];[fail+:1;-1 "FAIL: ",msg]];};

symArg:`aud_cad;
bars:0!select from fx_m1_dukasCopy where date within (2020.01.01;2020.01.31), sym=symArg;
n:count bars;
check[n=31668;"loaded the confirmed-good aud_cad 2020.01 window (31668 bars)"];

dirOf:{[r] $[99h=type r;r`direction;r]};

// a direction/confidence column is "sane" if it's the right length, has
// at most a small handful of nulls (early warm-up bars), and isn't
// stuck at one constant value the whole window. Every and/or operand
// below is deliberately its own fully parenthesized boolean - q folds
// dyadic and/or right-to-left with no real operator precedence, so an
// unparenthesized raw (non-boolean) scalar like nMax touching "and"
// gets silently treated as numeric min() instead of erroring, which
// quietly defeated this file's own first draft of this very check -
// catching this is the whole point of writing it carefully.
sane:{[col;nMax]
  ((count[col]=n) and ((sum null col)<=nMax)) and (1<count distinct col)
 };

// --- bare alpha functions, called directly -----------------------------
check[sane[.bt.alphas.rsi[bars;14;30;70];0];"rsi: sane direction column"];
check[sane[dirOf .bt.alphas.macd[bars;12;26;9];0];"macd: sane direction column"];
check[sane[.bt.alphas.bbands[bars;20;2];0];"bbands: sane direction column"];
check[sane[.bt.alphas.bbandsBreakout[bars;20;2];0];"bbandsBreakout: sane direction column"];
check[sane[dirOf .bt.alphas.stoch[bars;14;3;20;80];0];"stoch: sane direction column"];
adxRes:.bt.alphas.adxTrend[bars;14;25];
check[99h=type adxRes;"adxTrend: returns a direction/confidence dict"];
check[sane[adxRes`direction;0];"adxTrend: sane direction column"];
check[(count[adxRes`confidence]=n) and (sum null adxRes`confidence)=0 and all (adxRes[`confidence]>=0) and all adxRes[`confidence]<=1;"adxTrend: confidence in [0,1], no nulls"];
check[all (adxRes[`direction]=0f) or adxRes[`confidence]>0;"adxTrend: flat bars (direction=0) match a non-trending gate"];
check[sane[.bt.alphas.cci[bars;20;100];0];"cci: sane direction column"];
check[sane[.bt.alphas.williamsR[bars;14;-80;-20];0];"williamsR: sane direction column"];
check[sane[.bt.alphas.donchian[bars;20];0];"donchian: sane direction column"];

// williamsR direction should actually agree with the raw indicator's
// own oversold/overbought zones (sign/threshold-mapping sanity, not
// just "it varies") - this is the trap this file's own doc comment
// calls out (oversold is the MORE NEGATIVE bound)
// wrDir[cond] below is NOT a boolean filter - indexing a vector with a
// boolean vector treats the 0/1s as literal positions 0 and 1, not a
// mask (that's `where`/`?` territory) - so every zone-agreement check
// here goes through `where` to actually select the matching bars.
wr:.bt.ind.williamsR[bars;14];
wrDir:.bt.alphas.williamsR[bars;14;-80;-20];
check[all 1f=wrDir where wr<=-80;"williamsR: direction=1 exactly where raw wr<=oversold(-80)"];
check[all -1f=wrDir where wr>=-20;"williamsR: direction=-1 exactly where raw wr>=overbought(-20)"];

// rsi direction should agree with the raw indicator's own zones
rsiRaw:.bt.ind.rsi[bars`close;14];
rsiDir:.bt.alphas.rsi[bars;14;30;70];
check[all 1f=rsiDir where rsiRaw<=30;"rsi: direction=1 exactly where raw rsi<=oversold(30)"];
check[all -1f=rsiDir where rsiRaw>=70;"rsi: direction=-1 exactly where raw rsi>=overbought(70)"];

// --- registry shape --------------------------------------------------
expectedKeys:`sma`meanrev`momentum`candle`rsi`macd`bbands`stoch`adxTrend`cci`williamsR`donchian;
check[(asc key .bt.alphas.registry)~asc expectedKeys;"registry has exactly the expected 12 keys"];

// the error string calling f with argList throws, or "" if it ran clean
// (f's own real return value is discarded either way - only whether it
// threw matters here). MUST protected-call via .[...] with f and argList
// passed separately, unevaluated - NOT `errOf0 f[argList]`-style eager
// application, which evaluates f[argList] BEFORE errOf0 (or any
// @[...]/.[...] it might wrap around that already-computed value) ever
// runs, so a real error there would already have propagated as an
// uncaught top-level failure, aborting this whole script instead of
// being caught as a tidy FAIL line.
discardOkRun:{[f;argList] f . argList; ""};
errOf:{[f;argList] .[discardOkRun;(f;argList);{x}]};

// --- every registry entry runs standalone and through the full pipeline ---
cfg:`costBp`lag`maxAbsPos`ddLimit`phaseIn!(1f;1;0.5;0.05;5);
statsCfg:enlist[`barsPerYear]!enlist 132480f;
{[nm;bars;cfg;statsCfg]
  fn:.bt.alphas.registry nm;
  e1:errOf[{[bars;fn] dirOf fn bars};(bars;fn)];
  check[""~e1;"registry[`",string[nm],"]: callable as a plain {[bars]} function, no error (",e1,")"];
  d:dirOf fn bars;
  check[sane[d;0];"registry[`",string[nm],"]: sane direction column, called directly"];
  e2:errOf[{[bars;cfg;statsCfg;fn] .bt.stats[.bt.run[bars;(enlist `alpha)!enlist fn;cfg];statsCfg]};(bars;cfg;statsCfg;fn)];
  check[""~e2;"registry[`",string[nm],"]: composes with .bt.run/.bt.stats with no error (",e2,")"];
  bt:.bt.run[bars;(enlist `alpha)!enlist fn;cfg];
  st:.bt.stats[bt;statsCfg];
  // each and-operand its own parenthesized boolean - see sane's own
  // comment above for why that matters on this build
  check[((count bt)=n) and (all `direction`confidence`rawPos`riskedPos`pos`ret`netRet`equity in cols bt);"registry[`",string[nm],"]: .bt.run output has the full expected shape"];
  // `momentum` is a PRE-EXISTING backtest.q alpha (not part of this
  // file). It used to ship a direction column typed as signum's own INT
  // output (6h, not float), which - joined with .bt.execution.immediate's
  // float 0-pad under lag>=1 - produced a general/mixed-type position
  // list; `deltas` of THAT leaves bar 0 null (unlike a same-typed vector,
  // implicitly 0-filled), poisoning .bt.run's cumulative equity scan
  // forever after. Fixed directly in backtest.q (1f*signum roc) once this
  // file's own testing surfaced it - no longer exempted here.
  check[all not null st`totalReturn`sharpe`maxDrawdown`avgTurnover;"registry[`",string[nm],"]: .bt.stats returns non-null core stats"];
 }[;bars;cfg;statsCfg] each key .bt.alphas.registry;

-1 "\n",string[pass]," passed, ",string[fail]," failed";
exit fail;
