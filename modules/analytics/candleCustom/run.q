//====================================================================
// Directory: modules/analytics/candleCustom/run.q
//
// About:
// Loads real eq_m1_yfinance bars for one trading day, read-only,
// builds every bar type candleCustom.q (its own sibling file) defines
// against the day's most active symbol (or a given -sym), and prints
// a report comparing them - row counts, a sample of each, the sanity
// invariants each construction is supposed to hold (volume
// conservation, bucket thresholds actually met, brick heights exact),
// and finally candle.q's own 32-pattern library run UNMODIFIED
// against the dollar-bar output, to show the whole point of this
// module concretely: candle.q never needed to change at all, it just
// needed a bar table shaped like its usual input.
//
// Loads the HDB directly, the same "schema stub first, then system l
// against the real root" pattern modules/analytics/brokerTech/run.q
// uses for its own static archive - not a tp/rdb/idb/hdb/cep pipeline
// and not a `-procType` role, like every other modules/*/run.q in this
// repo. STRICTLY READ-ONLY: nothing here writes to -hdbroot, and
// nothing here persists output anywhere (unlike candle/run.q's own
// EOD save) - this is a report/demo script, not a daily job.
//
// Run from the repo root (like every other modules/*/run.q):
//   q modules/analytics/candleCustom/run.q [-hdbroot <path>] [-date <date>]
//     [-sym <symbol>] [-tickBucket <n>] [-volMult <n>] [-dollarMult <n>]
//     [-rangeMult <n>] [-brickMult <n>] [-vpinWin <n>] [-sigmaWindow <n>]
//     [-initBars <n>] [-alpha <f>]
// -hdbroot defaults to C:/data/db1/eq. -date defaults to the newest
// partition actually present under -hdbroot (not "yesterday" - a demo
// archive may not have a row for literally yesterday). -sym defaults
// to the date's highest-volume symbol, so the report always has real
// activity to show regardless of which date is picked; pass -sym to
// pin a specific one instead. -tickBucket (default 50) is bars per
// tick-bucket. -volMult/-dollarMult/-rangeMult/-brickMult (defaults
// 20/20/8/5) scale each bar type's own threshold off the day's own
// average-bar volume/dollar-value/range/move, so the thresholds are
// always sized sensibly to whichever symbol/date actually got picked,
// rather than a fixed number that might be nonsensical for a
// thinly-traded name. -vpinWin (default 10), -sigmaWindow (default
// 20), -initBars (default 20), -alpha (default 0.2) are passed
// straight through to .cc.vpin/.cc.bvc/.cc.imbalanceBars.
//====================================================================

system "l schemas/schema_yfinance.q";
system "l modules/analytics/candleCustom/candleCustom.q";
system "l modules/analytics/candle/candle.q";

args:.Q.opt .z.x;
opt:{[args;k;def] $[k in key args;first args k;def]};

hdbRoot:     opt[args;`hdbroot;"C:/data/db1/eq"];
symArg:      opt[args;`sym;""];
tickBucket:  "J"$opt[args;`tickBucket;"50"];
volMult:     "F"$opt[args;`volMult;"20"];
dollarMult:  "F"$opt[args;`dollarMult;"20"];
rangeMult:   "F"$opt[args;`rangeMult;"8"];
brickMult:   "F"$opt[args;`brickMult;"5"];
vpinWin:     "J"$opt[args;`vpinWin;"10"];
sigmaWindow: "J"$opt[args;`sigmaWindow;"20"];
initBars:    "J"$opt[args;`initBars;"20"];
alpha:       "F"$opt[args;`alpha;"0.2"];

-1 "candleCustom - loading HDB read-only from ",hdbRoot," ...";
system "l ",hdbRoot;
if[0=count .Q.PV;'"no partitions found under ",hdbRoot];

dt:$[`date in key args;"D"$first args`date;max .Q.PV];
-1 "Date: ",string dt;

raw:0!select from eq_m1_yfinance where date=dt;
if[0=count raw;'"no eq_m1_yfinance bars for ",(string dt)," under ",hdbRoot];
-1 "Total bars loaded: ",(string count raw)," across ",(string count distinct raw`sym)," symbol(s)";

pickSym:$[count symArg;`$symArg;
  first exec sym from `totVol xdesc select totVol:sum volume by sym from raw];
bars:`timestamp xasc 0!select timestamp,sym,open,high,low,close,volume from raw where sym=pickSym;
if[0=count bars;'"no bars for -sym ",(string pickSym)," on ",string dt];
-1 "Symbol: ",(string pickSym)," - ",(string count bars)," bar(s), ",
  (string sum bars`volume)," total volume";

/ size every threshold off this symbol/date's own activity, so the
/ report means something regardless of which symbol got auto-picked
avgVol:    (sum bars`volume)%count bars;
avgDollar: avg (bars`volume)*bars`close;
avgRange:  avg (bars`high)-bars`low;
avgMove:   avg abs (bars`close)-prev bars`close;
volThresh:    `long$avgVol*volMult;
dollarThresh: avgDollar*dollarMult;
rangeThresh:  avgRange*rangeMult;
brickSize:    avgMove*brickMult;

sec:{[t] -1 ""; -1 "=== ",t," ==="};

sec "1. Time bars (what this replaces)";
-1 "  ",(string count bars)," 1-minute bars, the baseline every bar type below is compared against.";

sec "2. Tick bars (bars-per-bucket approximation - see file header)";
tb:.cc.tickBars[bars;tickBucket];
-1 "  tickBucket=",(string tickBucket)," -> ",(string count tb)," bucket(s)";
show 5 sublist tb;

sec "3. Volume bars";
vb:.cc.volumeBars[bars;volThresh];
-1 "  volThresh=",(string volThresh)," (~",(string volMult)," avg bars) -> ",(string count vb)," bucket(s)";
-1 "  sanity: sum(volume) conserved = ",string (sum vb`volume)=sum bars`volume;
show 5 sublist vb;

sec "4. Dollar bars";
db:.cc.dollarBars[bars;dollarThresh];
-1 "  dollarThresh=",(string dollarThresh)," (~",(string dollarMult)," avg bars) -> ",(string count db)," bucket(s)";
show 5 sublist db;

sec "5. Range bars";
rb:.cc.rangeBars[bars;rangeThresh];
-1 "  rangeThresh=",(string rangeThresh)," (~",(string rangeMult)," avg 1m ranges) -> ",(string count rb)," bucket(s)";
-1 "  sanity: every closed bucket spans >= rangeThresh = ",
  string all 1_(-1_(rb`high)-rb`low)>=rangeThresh;
show 5 sublist rb;

sec "6. Renko bricks";
renko:.cc.renkoBars[bars;brickSize];
-1 "  brickSize=",(string brickSize)," (~",(string brickMult)," avg 1m moves) -> ",(string count renko)," brick(s)";
if[count renko;
  -1 "  sanity: every brick exactly brickSize tall = ",
    string all 1e-9>abs brickSize-abs (renko`close)-renko`open];
show 5 sublist renko;

sec "7. Bulk Volume Classification (feeds imbalance bars + VPIN below)";
bvcT:.cc.bvc[bars;sigmaWindow];
-1 "  sanity: buyVol+sellVol == volume = ",
  string all 1e-6>abs ((bvcT`buyVol)+bvcT`sellVol)-`float$bvcT`volume;
show 5 sublist bvcT;

sec "8. VPIN";
vp:.cc.vpin[bars;volThresh;vpinWin;sigmaWindow];
-1 "  ",(string count vp)," volume bucket(s), vpinWin=",(string vpinWin)," sigmaWindow=",string sigmaWindow;
show 5 sublist vp;

sec "9. Imbalance bars - tick / volume / dollar";
ibT:.cc.imbalanceBars[bars;`tick;initBars;alpha];
ibV:.cc.imbalanceBars[bars;`volume;initBars;alpha];
ibD:.cc.imbalanceBars[bars;`dollar;initBars;alpha];
-1 "  tick:   ",(string count ibT)," bucket(s)";
-1 "  volume: ",(string count ibV)," bucket(s)";
-1 "  dollar: ",(string count ibD)," bucket(s)";

sec "10. candle.q pattern detection, unmodified, run on the dollar bars";
sig:.candle.signals[db;.candle.patternNames];
-1 "  ",(string count sig)," signal(s) fired across ",(string count db)," dollar bar(s)";
if[count sig; show 10 sublist sig];

sec "Summary - same trading day, different lenses";
summary:([] barType:`time`tick`volume`dollar`range`renko`vpinBuckets`imbTick`imbVolume`imbDollar;
  buckets:(count bars;count tb;count vb;count db;count rb;count renko;count vp;count ibT;count ibV;count ibD));
show summary;

exit 0;
