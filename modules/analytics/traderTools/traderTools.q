//====================================================================
// modules/analytics/traderTools/traderTools.q
//
// Per-account trade analytics: give it one signalId (the same
// collision-free (platform;acctId) id brokerTech.q's whole suite already
// keys on - see brokerTechSourceR.q's header) and it answers "what does
// this ONE trader's history actually look like" - equity curve,
// drawdown, holding-period style mix, instrument mix, time-of-day/week
// pattern, revenge-sizing (martingale) behaviour, and a first-half vs
// second-half persistence check. Same one-account questions the retail
// research report series (examples/data/retailResearch*.html, Parts
// III/V) already answered in aggregate across the whole book - this
// reruns that same methodology scoped to a single account, on demand.
//
// Deliberately reuses brokerTech.q's proven window-pull rather than
// pulling straight from `trade`: .brk.src.trade already carries the
// signalId synthesis (brokerTechSourceR.q, loaded first on retail_hdb)
// and the mql contract-multiplier bug fix (.brk.src.priv.fixProfit) - a
// second, independent implementation of either would risk drifting out
// of sync with brokerTech's, producing a DIFFERENT profit/signalId for
// the same physical account depending which dashboard page you're on.
// Load order (cfg_proc/modules/retail/hdb.json): brokerTech.q,
// brokerTechSourceR.q, brokerTech's api.q, THEN this file - .brk.src.*/
// .brk.holdMin/.brk.executed/.brk.clamp/.brk.pctile must already exist.
//
// Every "compute" function below is a pure function of a table already
// filtered to one signalId (never a bare global, never re-filters by
// signalId itself) - same convention as brokerTech.q, and the reason a
// single window pull (api.q) can feed every panel without re-querying.
//
// Namespace map:
//   .oq.tt.cfg      - style-bucket breakpoints/labels, martingale min-N
//   .oq.tt.style    - holding-period bucket label from a holdMin vector
//   .oq.tt.summary/equityCurve/drawdown/styleBreakdown/symbolBreakdown/
//     hourOfDay/dayOfWeek/martingale/persistence - one panel each,
//     `t` (single-account executed rows) or `eq` (that account's own
//     equityCurve output) in, a table or dict out
//   .oq.tt.api.*    - dashboard entry points (api.q)
//====================================================================
.oq.tt.info.loaded:0b;

//@func  | .oq.tt.cfg
//@desc
// styleBreaks/styleLabels: identical bucket scheme to the "Cut Short,
// Held Long" report (Part V) - Scalp <5min, Short 5-60min, Intraday
// 1h-1d, Swing 1-7d, Position 7d+ - kept in sync deliberately, so a
// style label means the same thing everywhere in this codebase.
// martingaleMinN: minimum after-loss AND after-win sample count before
// .oq.tt.martingale reports a ratio rather than a null (a ratio built on
// 1-2 trades either side is noise, not a behavioural signal).
//@desc
.oq.tt.cfg:`styleBreaks`styleLabels`martingaleMinN!
  (0 5 60 1440 10080f; `Scalp`Short`Intraday`Swing`Position; 5);

//@func  | .oq.tt.style
//@param  | holdMin | float list | per-row hold time in minutes (.brk.holdMin)
//@desc
// Holding-period bucket label per row - see .oq.tt.cfg.
//@desc
.oq.tt.style:{[holdMin] .oq.tt.cfg[`styleLabels] .oq.tt.cfg[`styleBreaks] bin holdMin};

//@func  | .oq.tt.summary
//@param  | t | table | one account's executed trade rows
//@desc
// Headline stats for the account - same formula set as
// .brk.perf.bySignal, just a single row (this table is already scoped
// to one signalId, so no `by` grouping). Returns a 1-row dict, not a
// table, so api.q can splice it straight into the report dict.
//@desc
.oq.tt.summary:{[t]
  if[not count t; :`nTrades`nWin`nLoss`winRatePct`netProfit`grossWin`grossLoss`avgWin`avgLoss
      `profitFactor`expectancy`totalLots`avgHoldMin`medHoldMin`nSymbols`firstTrade`lastTrade
      `spanDays`tradesPerDay!(0;0;0;0n;0f;0f;0f;0n;0n;0n;0n;0f;0n;0n;0;0Np;0Np;0n;0n)];
  // built via exec (no `by`) rather than named-local arithmetic: a lambda
  // is capped at 8 total parameters+locals in this kdb+ build - the
  // original one-local-per-figure version (11 names) silently produced a
  // malformed function that threw 'length on every call (see traderTools
  // module's own commit notes / q_kdb_gotchas.md) - `r` (a dict, amended
  // in place below) plus `hm` keeps this at 3 total (t,hm,r).
  hm:.brk.holdMin t;
  r:exec nTrades:count i, nWin:sum profit>0, nLoss:sum profit<0, netProfit:sum profit,
      grossWin:sum profit*profit>0, grossLoss:sum profit*profit<0,
      avgWin:avg profit where profit>0, avgLoss:avg profit where profit<0,
      totalLots:sum volume, nSymbols:count distinct symbol,
      firstTrade:min openTime, lastTrade:max closeTime
    from t;
  r[`avgHoldMin]:avg hm; r[`medHoldMin]:.brk.pctile[0.5;hm];
  r[`winRatePct]:100*r[`nWin]%r`nTrades;
  r[`profitFactor]:?[r[`grossLoss]<0; r[`grossWin]%abs r`grossLoss; 0n];
  r[`expectancy]:r[`netProfit]%r`nTrades;
  r[`spanDays]:(`float$r[`lastTrade]-r`firstTrade)%864e11;
  r[`tradesPerDay]:?[r[`spanDays]>0; r[`nTrades]%r`spanDays; 0n];
  r};

//@func  | .oq.tt.downsample
//@param  | t | table | any table, already in display order
//@param  | n | long  | target row cap
//@desc
// Evenly-strided row picker (first and last row always kept) so a chart
// series stops growing with the account's trade count. This is what was
// actually blanking the dashboard - not a failed query, but equityCurve/
// drawdown shipping one row PER TRADE (50K+ rows, a 1-2MB JSON payload,
// re-fetched every 30s auto-refresh) into a Recharts AreaChart, which
// froze the tab mid-render on a several-thousand-point SVG path. Applied
// only to the two chart series in api.report - every scalar stat
// (.oq.tt.summary, drawdown's own maxDrawdown/currentDrawdown) is still
// computed off the FULL table before this runs.
//@desc
.oq.tt.downsample:{[t;n]
  if[count[t]<=n; :t];
  step:(count[t]-1)%(n-1);
  t `long$0.5+step*til n};

//@func  | .oq.tt.equityCurve
//@param  | t | table | one account's executed trade rows
//@desc
// Cumulative realized P&L ordered by close time - a trade-level running
// total, not the account's real balance/equity (that would need
// .brk.src.equity too, and myfxbook's is sparse/EOD-only - see
// brokerTechSourceR.q's header). Deliberately self-contained: works
// identically for both platforms, always available whenever there are
// trades at all.
//@desc
.oq.tt.equityCurve:{[t]
  if[not count t; :([] closeTime:`timestamp$(); profit:`float$(); cumProfit:`float$())];
  `closeTime xasc select closeTime, profit, cumProfit:sums profit from t};

//@func  | .oq.tt.drawdown
//@param  | eq | table | .oq.tt.equityCurve output
//@desc
// Dollar drawdown off the running P&L peak (not a %, unlike
// .brk.perf.drawdown's balance-based version - a trade-P&L curve
// legitimately crosses zero, where "% of peak" stops meaning anything).
// Returns the underwater series (for an area chart) plus the two
// headline numbers a caller usually wants without re-scanning it.
//@desc
.oq.tt.drawdown:{[eq]
  if[not count eq; :`series`maxDrawdown`currentDrawdown!(([] closeTime:`timestamp$(); dd:`float$()); 0f; 0f)];
  e:update peak:maxs cumProfit from eq;
  e:update dd:cumProfit-peak from e;
  `series`maxDrawdown`currentDrawdown!(select closeTime, dd from e; min e`dd; last e`dd)};

//@func  | .oq.tt.styleBreakdown
//@param  | t | table | one account's executed trade rows
//@desc
// Trade count/net P&L/win rate/avg hold by holding-period bucket - the
// per-account version of the "Cut Short, Held Long" report's headline
// table. Always returns all 5 buckets in order, zero-filled if unused,
// so a chart never has to guess at missing categories.
//@desc
.oq.tt.styleBreakdown:{[t]
  labs:.oq.tt.cfg`styleLabels;
  if[not count t; :([] style:labs; nTrades:5#0; netProfit:5#0f; winRate:5#0n; avgHoldMin:5#0n)];
  t:update style:.oq.tt.style .brk.holdMin t from t;
  r:0!select nTrades:count i, netProfit:sum profit, winRate:avg profit>0, avgHoldMin:avg .brk.holdMin t
    by style from t;
  r:(([]style:labs)) lj `style xkey r;
  update nTrades:0^nTrades, netProfit:0^netProfit from r};

//@func  | .oq.tt.symbolBreakdown
//@param  | t | table | one account's executed trade rows
//@desc
// Per-instrument trade count/net P&L/win rate/avg lots, sorted by
// |netProfit| descending so the caller's topN slice always shows the
// symbols that actually moved the account's P&L, winners and losers
// both - not just the most-traded ones.
//@desc
.oq.tt.symbolBreakdown:{[t]
  if[not count t; :([] symbol:`symbol$(); nTrades:`long$(); netProfit:`float$(); winRate:`float$(); avgLots:`float$())];
  r:0!select nTrades:count i, netProfit:sum profit, winRate:avg profit>0, avgLots:avg volume by symbol from t;
  `absNet xdesc update absNet:abs netProfit from r};

//@func  | .oq.tt.hourOfDay
//@param  | t | table | one account's executed trade rows
//@desc
// Trade count/win rate by UTC hour-of-open - same shape as the "Retail
// Trading Rhythms" report's Part I, scoped to one account. All 24 hours
// always present (zero-filled) for a clean bar chart x-axis.
//@desc
.oq.tt.hourOfDay:{[t]
  if[not count t; :([] hod:til 24; nTrades:24#0; winRate:24#0n)];
  r:0!select nTrades:count i, winRate:avg profit>0 by hod:`hh$openTime from t;
  r:(([]hod:til 24)) lj `hod xkey r;
  update nTrades:0^nTrades from r};

//@func  | .oq.tt.dayOfWeek
//@param  | t | table | one account's executed trade rows
//@desc
// Trade count/win rate by day of week, Monday first - same wdNames-mod-7
// trick as the Part I report (q has no builtin day-name function; kdb+'s
// epoch 2000.01.01 is a Saturday).
//@desc
.oq.tt.dayOfWeek:{[t]
  wdNames:`Sat`Sun`Mon`Tue`Wed`Thu`Fri;
  order:`Mon`Tue`Wed`Thu`Fri`Sat`Sun;
  if[not count t; :([] dow:order; nTrades:7#0; winRate:7#0n)];
  r:0!select nTrades:count i, winRate:avg profit>0 by dow:wdNames (`date$openTime) mod 7 from t;
  r:(([]dow:order)) lj `dow xkey r;
  update nTrades:0^nTrades from r};

//@func  | .oq.tt.martingale
//@param  | t | table | one account's executed trade rows
//@desc
// Revenge-sizing check: average trade size (volume) immediately after a
// losing trade vs immediately after a winning one, in strict open-time
// order. martingaleRatio>1 means the account sizes UP after a loss - the
// same signal the "Breakeven Trap" report (Part IV) found predicted
// continued losing. Requires >=cfg`martingaleMinN samples on BOTH sides
// or returns nulls - a ratio from a handful of trades is noise.
//@desc
.oq.tt.martingale:{[t]
  minN:.oq.tt.cfg`martingaleMinN;
  if[count[t]<2*minN; :`avgVolAfterLoss`avgVolAfterWin`martingaleRatio`nAfterLoss`nAfterWin!(0n;0n;0n;0;0)];
  o:`openTime xasc t;
  o:update prevProfit:prev profit from o;
  o:1_o; // drop the first row - no prev trade to condition on
  nAfterLoss:sum o[`prevProfit]<0; nAfterWin:sum o[`prevProfit]>=0;
  avgVolAfterLoss:avg o[`volume] where o[`prevProfit]<0;
  avgVolAfterWin:avg o[`volume] where o[`prevProfit]>=0;
  ok:(nAfterLoss>=minN) and (nAfterWin>=minN) and avgVolAfterWin>0;
  `avgVolAfterLoss`avgVolAfterWin`martingaleRatio`nAfterLoss`nAfterWin!(
    avgVolAfterLoss; avgVolAfterWin; ?[ok; avgVolAfterLoss%avgVolAfterWin; 0n]; nAfterLoss; nAfterWin)};

//@func  | .oq.tt.persistence
//@param  | t | table | one account's executed trade rows
//@desc
// Splits the account's OWN trading span in half by open time (not a
// fixed calendar window - a young account's "H1" might be 3 weeks) and
// compares win rate/net P&L each half - the per-account version of the
// "Does Winning Persist?" report (Part III), minus the cross-account
// correlation that only makes sense pooled across many accounts. Needs
// >=20 trades total (>=10/half is too thin to call either half's win
// rate meaningful) or returns nulls.
//@desc
.oq.tt.persistence:{[t]
  if[count[t]<20; :`h1NTrades`h1NetProfit`h1WinRate`h2NTrades`h2NetProfit`h2WinRate`improved!(0;0n;0n;0;0n;0n;0b)];
  mid:.brk.pctile[0.5;t`openTime]; // median open time - splits by trade count, not calendar time
  h1:select from t where openTime<mid; h2:select from t where openTime>=mid;
  h1w:avg h1[`profit]>0; h2w:avg h2[`profit]>0;
  `h1NTrades`h1NetProfit`h1WinRate`h2NTrades`h2NetProfit`h2WinRate`improved!(
    count h1; sum h1`profit; h1w; count h2; sum h2`profit; h2w; h2w>=h1w)};

.oq.tt.info.loaded:1b;
