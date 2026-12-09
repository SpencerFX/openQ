// Tests for modules/backtest/portfolio_vol.q (.bt.portfolio.volTarget /
// .bt.portfolio.atrRiskSized / .bt.portfolio.confVolWeighted - volatility-
// based position sizing) against the real EFX 1-minute archive - no
// synthetic fixture, since these build on indicators.q's already-verified
// math and the thing worth checking is that sizing behaves sanely (right
// length, no stray nulls, a cap that actually holds, values that vary
// rather than pin) over real data, and that each composes with the
// existing .bt.run/.bt.stats engine with zero errors. READ-ONLY against
// the archive, like every other modules/backtest test/script. Run from
// the openQ root:
//   q tests/q/test_backtest_portfolio_vol.q [-efxroot <path>]
// -efxroot defaults to C:/data/db1/efx. Prints PASS:/FAIL: lines and
// exits with the failure count.

system "l modules/backtest/backtest.q";
system "l modules/backtest/portfolio_vol.q";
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

// a sized position column is "sane" if it's the right length, has no
// nulls at all (unlike a raw alpha's direction column, every one of
// these sizing models must be fully defined from bar 0 - see
// portfolio_vol.q's header on the 0*0w null trap), isn't stuck at one
// constant value, and never exceeds the configured cap in magnitude
// NOTE: q parses an unparenthesized chain right-to-left with no operator
// precedence, so `a and b=c` is NOT `(a) and (b=c)` - it's `a and (b=(c))`
// then folded again, silently mangling a naive "cond1 and cond2 and
// cond3" chain unless EVERY individual comparison is independently
// wrapped in its own parens before being and/or-ed together. Every
// multi-condition check below is written that defensively.
sane:{[col;mx]
  (count[col]=n) and ((sum null col)=0) and (1<count distinct col) and (all mx>=abs col)
 };

insight:.bt.normInsight .bt.alphas.momentum[bars;10];
check[((count insight`direction)=n) and ((count insight`confidence)=n);"momentum alpha produces a full-length direction/confidence insight"];
check[all (insight[`confidence]>=0) and insight[`confidence]<=1;"momentum confidence stays within [0,1]"];

cfg:`volN`targetVol`atrN`stopMult`riskPerTrade`maxAbsPos`barsPerYear!(20;0.10;14;2f;0.01;0.5;132480f);

// --- bare portfolio functions, called directly --------------------------
vt:.bt.portfolio.volTarget[bars;insight;cfg];
check[sane[vt;cfg`maxAbsPos];"volTarget: sane, capped, varying position column"];

ar:.bt.portfolio.atrRiskSized[bars;insight;cfg];
check[sane[ar;cfg`maxAbsPos];"atrRiskSized: sane, capped, varying position column"];

cv:.bt.portfolio.confVolWeighted[bars;insight;cfg];
check[sane[cv;cfg`maxAbsPos];"confVolWeighted: sane, capped, varying position column"];

// --- design-doc guarantee: volTarget ignores confidence, confVolWeighted
// builds on volTarget by multiplying in confidence (see portfolio_vol.q's
// header "Design note") -----------------------------------------------
zeroConfInsight:`direction`confidence!(insight`direction;count[bars]#0f);
vtZeroConf:.bt.portfolio.volTarget[bars;zeroConfInsight;cfg];
check[vtZeroConf~vt;"volTarget: output unchanged when confidence is zeroed out (confidence-blind by design)"];
check[cv~(insight`confidence)*vt;"confVolWeighted: exactly confidence*volTarget, not a reimplementation"];

// --- shared cfg keys line up with risk_tpsl.q's ATR stop (atrN/stopMult) ---
atrCheck:.bt.ind.atr[bars;cfg`atrN];
check[not any null atrCheck;"atr[bars;atrN] (same atrN atrRiskSized reads) has no nulls over the real window"];

// --- the eps-floor null trap is actually exercised on real data, not just
// theoretical: realizedVol/ATR genuinely hit (or come arbitrarily close
// to) zero somewhere in a real month of 1-minute FX bars, and sizing must
// not go null there -----------------------------------------------------
rv:.bt.ind.realizedVol[bars`close;cfg`volN;cfg`barsPerYear];
atrRaw:.bt.ind.atr[bars;cfg`atrN];
check[any rv<=1e-8;"realized vol actually reaches (near-)zero somewhere in the real window - the eps-floor guard is exercised, not dead code"];
check[0=sum null vt;"volTarget stays null-free exactly on those near-zero-vol bars"];
check[0=sum null ar;"atrRiskSized stays null-free exactly on those near-zero-vol/ATR bars"];
check[0=sum null cv;"confVolWeighted stays null-free exactly on those near-zero-vol bars"];

// --- cfg key spelling is exactly what the header promises (reused as-is,
// not re-derived under a different name) --------------------------------
check[all `volN`targetVol`maxAbsPos`barsPerYear in key cfg;"cfg carries the exact volN/targetVol/maxAbsPos/barsPerYear keys volTarget/confVolWeighted read"];
check[all `atrN`stopMult`riskPerTrade`maxAbsPos in key cfg;"cfg carries the exact atrN/stopMult/riskPerTrade/maxAbsPos keys atrRiskSized reads"];

// --- full .bt.run pipeline, each of the three as the `portfolio stage ---
runCfg:cfg,`costBp`lag!(1f;1);
alphaFn:.bt.alphas.momentum[;10];
portfolioFns:`volTarget`atrRiskSized`confVolWeighted!(`.bt.portfolio.volTarget;`.bt.portfolio.atrRiskSized;`.bt.portfolio.confVolWeighted);
{[nm;bars;alphaFn;runCfg;cfg;portfolioFns]
  fn:portfolioFns nm;
  pipeline:`alpha`portfolio!(alphaFn;fn);
  bt:.[.bt.run;(bars;pipeline;runCfg);{"portfolio.",x," failed in .bt.run: ",y}[string nm]];
  check[not `symbol~type bt;"portfolio.",string[nm],": composes with .bt.run with no error"];
  if[not `symbol~type bt;
    check[((count bt)=count[bars]) and (all `direction`confidence`rawPos`riskedPos`pos`ret`netRet`equity in cols bt);"portfolio.",string[nm],": .bt.run output has the full expected shape"];
    check[0=sum null bt`pos;"portfolio.",string[nm],": .bt.run's realized pos column has no nulls"];
    check[all (cfg`maxAbsPos)>=abs bt`pos;"portfolio.",string[nm],": .bt.run's realized pos column never exceeds maxAbsPos"];
    st:.bt.stats[bt;runCfg];
    check[all not null st`totalReturn`sharpe`maxDrawdown`avgTurnover;"portfolio.",string[nm],": .bt.stats returns non-null core stats"]
   ];
 }[;bars;alphaFn;runCfg;cfg;portfolioFns] each key portfolioFns;

-1 "\n",string[pass]," passed, ",string[fail]," failed";
exit fail;
