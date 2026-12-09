// Tests for modules/backtest/risk_tpsl.q (stop-loss/take-profit risk-
// stage models .bt.risk.bracketTPSL/.bt.risk.fixedTPSL, plus the
// trade-level stats report .bt.tradeStats - see that file's own header
// for why it's .bt.tradeStats and not .bt.stats.trades: backtest.q
// already defines `.bt.stats` as a plain FUNCTION, and kdb+ can't
// define a dotted child name under an existing non-namespace value).
// Part 1 is hand-computed synthetic bars (exact expected arrays, no
// dependency on real market data). Part 2 is the real EFX archive
// (C:/data/db1/efx, read-only - never written to), confirming the
// mechanism actually does something against real 1-minute FX bars, not
// just a no-op passthrough. Run from the openQ root:
//   q tests/q/test_backtest_risk_tpsl.q -q
// Prints PASS:/FAIL: lines and exits with the failure count.

system "l modules/backtest/backtest.q";
system "l modules/backtest/risk_tpsl.q";

pass:0;fail:0;
check:{[ok;msg] $[1b~ok;[pass+:1;-1 "PASS: ",msg];[fail+:1;-1 "FAIL: ",msg]];};

//--------------------------------------------------------------------
// Part 1: synthetic bars, hand-computed expected riskedPos
//--------------------------------------------------------------------

// --- fixedTPSL: long side, breach then flat-then-fresh-reentry -------
close1:100.0 99.8 99.5 99.0 98.5 100.0 100.0 100.0 101.0 102.5;
high1:close1+0.05; low1:close1-0.05;
n1:count close1;
bars1:([] timestamp:n1#.z.p; sym:n1#`test; open:close1; high:high1; low:low1; close:close1);
pos1:1.0 1.0 1.0 1.0 1.0 0.0 1.0 1.0 1.0 1.0;
cfgPct:`stopPct`rrRatio!(0.01;2f);
rp1:.bt.risk.fixedTPSL[bars1;pos1;cfgPct];
exp1:1.0 1.0 1.0 0.0 0.0 0.0 1.0 1.0 1.0 0.0;
check[exp1~rp1;"fixedTPSL: long entry(100)/stop(99,1%)/target(102,2%) - stop hit bar3, flat through bar5, fresh entry bar6, target hit bar9"];

// --- fixedTPSL: short side, mirrored stop/target placement -----------
close2:100.0 100.2 100.5 101.0 101.0 101.0;
high2:close2+0.05; low2:close2-0.05;
n2:count close2;
bars2:([] timestamp:n2#.z.p; sym:n2#`test; open:close2; high:high2; low:low2; close:close2);
pos2:-1.0 -1.0 -1.0 -1.0 -1.0 -1.0;
rp2:.bt.risk.fixedTPSL[bars2;pos2;cfgPct];
exp2:-1.0 -1.0 -1.0 0.0 0.0 0.0;
check[exp2~rp2;"fixedTPSL: short entry(100)/stop ABOVE at 101 (mirrored) - breached bar3, stays flat"];

// --- fixedTPSL: re-entry gating - a signal that never returns to 0 or
// flips sign must NOT re-arm after a stop hit -------------------------
close3:100.0 99.0 99.0 99.0 99.0;
high3:close3+0.05; low3:close3-0.05;
n3:count close3;
bars3:([] timestamp:n3#.z.p; sym:n3#`test; open:close3; high:high3; low:low3; close:close3);
pos3:1.0 1.0 1.0 1.0 1.0; // constant long signal, never 0, never flips
rp3:.bt.risk.fixedTPSL[bars3;pos3;cfgPct];
exp3:1.0 0.0 0.0 0.0 0.0;
check[exp3~rp3;"fixedTPSL: once stopped, stays flat forever without a fresh 0->nonzero or sign-flip trigger, even though the raw signal never changed"];

// --- bracketTPSL: ATR-based stop, constant-range bars so ATR is a
// known constant (0.02) at the entry bar, independent of what happens
// to high/low on later bars (ATR is causal/backward-looking) ----------
closeB:10#100.0;
highB:closeB+0.01; lowB:closeB-0.01;
lowB[3]:99.90; // bar3: low breaches entry-locked stop (100 - 2*0.02 = 99.96)
nB:count closeB;
barsB:([] timestamp:nB#.z.p; sym:nB#`test; open:closeB; high:highB; low:lowB; close:closeB);
posB:10#1.0;
cfgAtr:`atrN`stopMult`rrRatio!(3;2f;2f);
rpB:.bt.risk.bracketTPSL[barsB;posB;cfgAtr];
expB:1.0 1.0 1.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0;
check[expB~rpB;"bracketTPSL: constant-range bars give ATR=0.02 at entry, stopMult=2 -> stop at 99.96, breached bar3's low 99.90, stays flat (no fresh signal after)"];

// --- bracketTPSL: short side mirror, target breach instead of stop ---
closeS:10#100.0;
highS:closeS+0.01; lowS:closeS-0.01;
highS[4]:100.20; // target for a short at stopMult*rrRatio*atr = 2*2*0.02 = 0.08 below entry -> target=99.92; use a big high spike as the STOP side check instead
// for short: stop ABOVE entry (100+0.04=100.04), target BELOW (100-0.08=99.92)
posS:10#(-1.0);
barsS:([] timestamp:nB#.z.p; sym:nB#`test; open:closeS; high:highS; low:lowS; close:closeS);
rpS:.bt.risk.bracketTPSL[barsS;posS;cfgAtr];
expS:-1.0 -1.0 -1.0 -1.0 0.0 0.0 0.0 0.0 0.0 0.0;
check[expS~rpS;"bracketTPSL: short side mirrors long - stop ABOVE entry at 100.04, breached bar4's high 100.20, stays flat"];

//--------------------------------------------------------------------
// Part 2: real EFX archive (C:/data/db1/efx, read-only) - confirms the
// mechanism is actually active against real 1-minute FX bars, not a
// no-op passthrough, and that .bt.tradeStats produces sane numbers.
//--------------------------------------------------------------------

system "l schemas/schema_efx.q";
efxroot:"C:/data/db1/efx";
-1 "Loading EFX archive (read-only): ",efxroot;
system "l ",efxroot;

symArg:`aud_cad;
bars:0!select from fx_m1_dukasCopy where date within (2020.01.01;2020.01.31), sym=symArg;
check[31668=count bars;"loaded the confirmed-good aud_cad 2020.01 window (31668 bars)"];

insight:.bt.normInsight .bt.alphas.smaCrossover[bars;5;20];
rawPos:.bt.portfolio.direction[bars;insight;()!()];
check[count[rawPos]=count bars;"smaCrossover+direction gives one rawPos per bar"];

// stopMult=2/rrRatio=2 at a 14-bar ATR - realistic scale for a FX pair
// (aud_cad's own 14-bar ATR averages ~0.00012, vs a ~0.90 price)
cfgBracket:`atrN`stopMult`rrRatio!(14;2f;2f);
rpBracket:.bt.risk.bracketTPSL[bars;rawPos;cfgBracket];
check[count[rpBracket]=count bars;"bracketTPSL output length matches bars"];
check[not any null rpBracket;"bracketTPSL produces no nulls"];
check[all rpBracket in -1 0 1f;"bracketTPSL only ever outputs -1, 0, or the passed-through +-1 rawPos"];
flatBracket:sum (rpBracket=0f) and rawPos<>0f;
check[flatBracket>0;"bracketTPSL actually forces bars flat (",string[flatBracket]," of ",(string count bars),") - not a no-op passthrough"];

// 0.001 (0.1%) is sized to this pair's real intrabar volatility (1% was
// checked and found far too wide to ever breach on this window - a
// parameter-scale fact about FX, not a bug in the mechanism, confirmed
// separately against hand-computed synthetic bars above)
cfgFixed:`stopPct`rrRatio!(0.001;2f);
rpFixed:.bt.risk.fixedTPSL[bars;rawPos;cfgFixed];
check[count[rpFixed]=count bars;"fixedTPSL output length matches bars"];
check[not any null rpFixed;"fixedTPSL produces no nulls"];
flatFixed:sum (rpFixed=0f) and rawPos<>0f;
check[flatFixed>0;"fixedTPSL actually forces bars flat (",string[flatFixed]," of ",(string count bars),") at a realistic stopPct - not a no-op passthrough"];

// full pipeline with bracketTPSL wired in as the risk stage, then the
// trade-level stats report
pipeline:`alpha`portfolio`risk`execution!(
  {[b] .bt.alphas.smaCrossover[b;5;20]};
  `.bt.portfolio.direction;
  {[b;p;c] .bt.risk.bracketTPSL[b;p;c]};
  `.bt.execution.immediate);
cfgFull:`costBp`lag`atrN`stopMult`rrRatio!(1f;1;14;2f;2f);
bt:.bt.run[bars;pipeline;cfgFull];
check[count[bt]=count bars;".bt.run with bracketTPSL wired in as the risk stage preserves row count"];

tr:.bt.tradeStats[bt;cfgFull];
check[((tr`numWins)+(tr`numLosses))=tr`numTrades;"tradeStats: numWins+numLosses equals numTrades exactly (win iff tradeRet>0)"];
check[tr[`numTrades]>0;"tradeStats found at least one trade over the window"];
check[(tr[`winRate]>=0f) and tr[`winRate]<=1f;"tradeStats: winRate is a fraction in [0,1]"];
check[not null tr`avgRMultiple;"tradeStats: avgRMultiple is not null"];
check[(tr[`avgRMultiple]>-10f) and tr[`avgRMultiple]<10f;"tradeStats: avgRMultiple is a plausible small number, not e.g. 10000"];
check[tr[`avgWinR]>0f;"tradeStats: avgWinR is positive (wins are, by definition, a positive realized return over a positive risk)"];
check[tr[`avgLossR]<=0f;"tradeStats: avgLossR is non-positive (losses are a non-positive realized return over a positive risk)"];
check[not any null (tr`numTrades;tr`numWins;tr`numLosses;tr`winRate;tr`avgRMultiple;tr`totalRMultiple;tr`avgWinR;tr`avgLossR);"tradeStats: no null anywhere in the result dict"];

-1 "\n",string[pass]," passed, ",string[fail]," failed";
exit fail;
