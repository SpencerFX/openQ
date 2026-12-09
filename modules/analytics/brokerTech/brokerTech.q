//====================================================================
// openQ brokerTech - retail brokerage & risk analytics
//
// Pure batch functions over the retail-brokerage HDB (C:/data/retail,
// schemas/schema_retail.q) - a MetaTrader "Signals" copy-trading
// dataset: per-provider trade blotters (`trade`), intraday equity curves
// (`equity`), headline growth (`growth`) and per-month returns
// (`monthly`), and provider identity (`sig`). No IPC, no live state, the
// same shape every other domain analytics library in this repo
// (modules/analytics/*/*.q, modules/backtest/backtest.q) uses - a table
// (or two) in, a table out. modules/analytics/brokerTech/run.q is the
// only thing that knows where the data actually lives; it loads that HDB
// read-only and feeds these functions.
//
// The analytics deliberately mirror what a real FX/CFD broker risk desk
// watches (the feature set of platforms like tapaas.com): exposure and
// concentration, execution quality and order behaviour, per-client
// (here: per-signal-provider) profitability and drawdown, toxic/abusive
// trader detection, A-book / B-book routing optimisation, instrument-
// level revenue attribution, and risk-threshold breach alerting. Every
// score is a deterministic, documented formula with weights/thresholds
// in .brk.cfg - explainable, not a fitted model (there's no labelled
// "this account was toxic" training set here), the same stance
// primeFinance.q's allocator takes.
//
// "Client" == signal provider == one `signalId`. A provider's `trade`
// rows are their account's orders; the broker, if it internalises
// (B-books) that flow, is the counterparty - so broker market PnL on a
// trade is `neg profit`, and `commission`/`swap` (both stored negative =
// a cost to the client) are broker revenue as `neg commission` /
// `neg swap`. `.brk.notional` (volume * openPrice) is a *relative*
// exposure measure - there's no per-symbol contract-size table here, so
// it ranks and shares correctly but isn't a real currency amount.
//
// Namespaces:
//   .brk.cfg        - all tunable thresholds / blend weights
//   .brk.<helper>   - executed/orders/ledger filters, holdMin, notional,
//                     clamp, pctile
//   .brk.expo.*     - exposure & concentration
//   .brk.exec.*     - execution quality & order behaviour
//   .brk.perf.*     - per-signal profitability, drawdown, monthly stats
//   .brk.tox.*      - toxic / abusive trader scoring
//   .brk.book.*     - A-book / B-book routing recommendation + optimiser
//   .brk.rev.*      - revenue attribution
//   .brk.alert.*    - risk-threshold breach alerts
//   .brk.cluster.*  - client (signal provider) behavioural clustering
//====================================================================
.brk.info.loaded:0b;

// All tunables in one dict (same one-liner style as .prime.cfg /
// .bt.pipelineDefaults). USD-ish figures are in the dataset's own
// account currency, uncorrected.
.brk.cfg:`scalpMaxHoldMin`scalpTradesPerDay`mgScale`burstGapMin`suspiciousWinRate`expectedDDPct`wScalp`wMartingale`wOneSided`wBurst`wTooGood`toxMed`toxHigh`toxExtreme`profitableClientUsd`largeSizeLots`splitHedgeFrac`alertMaxDDPct`alertCancelRate`alertConcTop1Pct`alertToxScore`alertMinEquityPts`alertMinTrades!(5f;20f;1.0;1f;0.90;0.15;0.25;0.25;0.15;0.15;0.20;0.33;0.55;0.75;0f;50f;0.5;0.40;0.50;0.60;0.55;30;10);

//--------------------------------------------------------------------
// Helpers
//--------------------------------------------------------------------

//@func  | .brk.clamp
//@param  | x  | float
//@param  | lo | float
//@param  | hi | float
//@desc
// Clamp x into [lo;hi]. Vectorised.
//@desc
.brk.clamp:{[x;lo;hi] lo|hi&x};

//@func  | .brk.pctile
//@param  | p | float | 0..1
//@param  | x | float list
//@desc
// Nearest-rank percentile (this q build has no `percentile` builtin).
// Nulls dropped; empty input -> 0n.
//@desc
.brk.pctile:{[p;x]
  x:asc x where not null x;
  $[0=count x; 0n; x floor 0.5+p*-1+count x]};

//@func  | .brk.holdMin
//@param  | t | table | .prime-style rows with openTime/closeTime
//@desc
// Hold time in minutes (float) per row: closeTime-openTime, ns -> min.
//@desc
.brk.holdMin:{[t] (`long$(t[`closeTime]-t`openTime))%6e10};

//@func  | .brk.notional
//@param  | t | table | rows with volume/openPrice
//@desc
// Relative traded notional per row: volume (lots) * openPrice. Not a
// real currency amount (no contract-size table) - use for ranking and
// share-of-book, not for a P&L figure.
//@desc
.brk.notional:{[t] t[`volume]*t`openPrice};

//@func  | .brk.executed
//@param  | t | table | raw `trade` rows
//@desc
// Real fills only: kind=`trade and cancelled=0. Everything downstream
// that talks about P&L / hold time / win rate starts here.
//@desc
.brk.executed:{[t] select from t where kind=`trade, cancelled=0};

//@func  | .brk.orders
//@param  | t | table
//@desc
// All order rows (fills + never-executed cancels), kind=`trade. For
// cancel-rate / order-mix behaviour, where the cancels are the point.
//@desc
.brk.orders:{[t] select from t where kind=`trade};

//@func  | .brk.ledger
//@param  | t | table
//@desc
// Balance-operation rows (deposits / withdrawals / credits), kind=`balance.
//@desc
.brk.ledger:{[t] select from t where kind=`balance};

//--------------------------------------------------------------------
// Source-window pulls (.brk.src.*) - overridable per-HDB
//--------------------------------------------------------------------
// Every caller (the gateway's SUITE/CLUSTER_QUERY, run.q) gets its window
// through these four instead of a bare "select ... from trade/equity/sig/
// monthly where date within (...)" - the default bodies below are exactly
// that bare select (schema_retail.q's single-platform shape, `trade`/
// `equity` already keyed by `signalId`, `sig`/`monthly` already in their
// final shape), so nothing changes for that HDB. A differently-shaped HDB
// (e.g. modules/analytics/brokerTech/brokerTechSourceR.q, loaded AFTER
// this file, for the multi-platform C:/data/r source) overrides these four
// to hand back the exact same column shape from whatever its own tables
// actually look like - every other function in this file takes `trades`/
// `equity`/`sig` as a plain parameter and never touches these globals
// directly, so nothing below this section needs to know or care which
// HDB it's running against.
.brk.src.trade:{[sDate;eDate]
  select date,tradeKey,signalId,kind,action,orderType,symbol,openTime,closeTime,
      openPrice,closePrice,sl,tp,volume,commission,swap,profit,cancelled
    from trade where date within (sDate;eDate)};

.brk.src.equity:{[sDate;eDate]
  select date,signalId,ts,balance,equity from equity where date within (sDate;eDate)};

.brk.src.growth:{[sDate;eDate]
  select date,signalId,growthPct from growth where date within (sDate;eDate)};

.brk.src.sig:{[] sig};

.brk.src.monthly:{[] monthly};

//@func   | .brk.src.firstTradeDates
//@param  | sDate | date
//@param  | eDate | date
//@desc
// Each signal's first trade date/time in [sDate;eDate] via a narrow column
// scan - no fixProfit, no other adapter cost - used by .brk.ml.* to find
// genuinely NEW providers without paying the full .brk.src.trade cost just
// to find a min date. Default: `trade` already carries a plain signalId.
//@desc
.brk.src.firstTradeDates:{[sDate;eDate]
  0!select firstTrade:min openTime by signalId from
    select signalId,openTime from trade where date within (sDate;eDate)};

//--------------------------------------------------------------------
// Exposure & concentration (.brk.expo.*)
//--------------------------------------------------------------------

//@func  | .brk.expo.bySymbol
//@param  | trades | table | raw `trade` rows
//@desc
// One row per symbol: trade count, gross relative notional, buy/sell/net
// lots, client P&L, and that symbol's share of the whole book's notional.
//@desc
.brk.expo.bySymbol:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] symbol:`symbol$(); nTrades:`long$(); grossNotional:`float$();
    buyLots:`float$(); sellLots:`float$(); netLots:`float$(); clientPnl:`float$();
    bookSharePct:`float$())];
  t:update notl:.brk.notional t from t;
  // 0! immediately: `r`col` on a still-keyed select result is a KEY
  // lookup, not column access (a symbol key against a symbol/long key
  // column - silently wrong, or 'type)
  r:0!select nTrades:count i, grossNotional:sum notl,
      buyLots:sum volume*action=`buy, sellLots:sum volume*action=`sell,
      netLots:(sum volume*action=`buy)-sum volume*action=`sell,
      clientPnl:sum profit
    by symbol from t;
  tot:sum r`grossNotional;
  r:update bookSharePct:?[tot>0; 100*grossNotional%tot; 0n] from r;
  `grossNotional xdesc r};

//@func  | .brk.expo.bySignal
//@param  | trades | table
//@desc
// One row per signal provider: same measures as .brk.expo.bySymbol but
// grouped by account, plus its share of the whole book.
//@desc
.brk.expo.bySignal:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] signalId:`long$(); nTrades:`long$(); grossNotional:`float$();
    buyLots:`float$(); sellLots:`float$(); netLots:`float$(); clientPnl:`float$();
    bookSharePct:`float$())];
  t:update notl:.brk.notional t from t;
  r:0!select nTrades:count i, grossNotional:sum notl,
      buyLots:sum volume*action=`buy, sellLots:sum volume*action=`sell,
      netLots:(sum volume*action=`buy)-sum volume*action=`sell,
      clientPnl:sum profit
    by signalId from t;
  tot:sum r`grossNotional;
  r:update bookSharePct:?[tot>0; 100*grossNotional%tot; 0n] from r;
  `grossNotional xdesc r};

//@func  | .brk.expo.signalConcentration
//@param  | trades | table
//@desc
// Per signal: how concentrated its own notional is in one instrument -
// number of symbols traded, top instrument and its %, and the symbol
// Herfindahl index (sum of squared shares, 1 = one instrument only).
//@desc
.brk.expo.signalConcentration:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] signalId:`long$(); nSymbols:`long$(); top1Symbol:`symbol$();
    top1SymbolPct:`float$(); symbolHHI:`float$())];
  t:update notl:.brk.notional t from t;
  bs:select notl:sum notl by signalId, symbol from t;
  tt:select tot:sum notl by signalId from bs;
  r:update sharePct:?[tot>0; 100*notl%tot; 0n], shr:?[tot>0; notl%tot; 0n] from bs lj tt;
  select nSymbols:count i,
      top1Symbol:first symbol where sharePct=max sharePct,
      top1SymbolPct:max sharePct,
      symbolHHI:sum shr*shr
    by signalId from 0!r};

//@func  | .brk.expo.bookConcentration
//@param  | trades | table
//@desc
// One-row book-level concentration snapshot: symbol/signal Herfindahl,
// top-1 and top-5 concentration % for both dimensions, and the counts.
//@desc
.brk.expo.bookConcentration:{[trades]
  bySym:.brk.expo.bySymbol trades;
  bySig:.brk.expo.bySignal trades;
  symSh:(0^bySym`bookSharePct)%100;
  sigSh:(0^bySig`bookSharePct)%100;
  `symbolHHI`signalHHI`top1SymbolPct`top5SymbolPct`top1SignalPct`top5SignalPct`nSymbols`nSignals!(
    sum symSh*symSh;
    sum sigSh*sigSh;
    100*max 0f,symSh;
    100*sum 5 sublist desc symSh;
    100*max 0f,sigSh;
    100*sum 5 sublist desc sigSh;
    count bySym;
    count bySig)};

//@func  | .brk.expo.peakConcurrent
//@param  | trades | table
//@desc
// Per symbol: the maximum lots open at the same instant over the window,
// reconstructed from a sweep line over (+volume at openTime, -volume at
// closeTime). A real "peak exposure" number the per-trade rollups can't
// give - a book can trade huge cumulative volume while never holding
// much at once, or vice versa.
//@desc
.brk.expo.peakConcurrent:{[trades]
  t:.brk.executed trades;
  t:select symbol, openTime, closeTime, volume from t
    where not null openTime, not null closeTime, closeTime>=openTime;
  if[not count t;:([] symbol:`symbol$(); peakConcurrentLots:`float$(); peakAt:`timestamp$())];
  ev:(select symbol, tm:openTime, d:volume from t),
     (select symbol, tm:closeTime, d:neg volume from t);
  ev:`symbol`tm xasc ev;
  ev:update run:sums d by symbol from ev;
  `peakConcurrentLots xdesc select
      peakConcurrentLots:max run,
      peakAt:first tm where run=max run
    by symbol from ev};

//--------------------------------------------------------------------
// Execution quality & order behaviour (.brk.exec.*)
//--------------------------------------------------------------------

.brk.priv.pendingTypes:`$("Buy Limit";"Sell Limit";"Buy Stop";"Sell Stop");
.brk.priv.limitTypes:`$("Buy Limit";"Sell Limit");
.brk.priv.stopTypes:`$("Buy Stop";"Sell Stop");

//@func  | .brk.exec.cancelRates
//@param  | orders | table | raw `trade` rows (fills + cancels)
//@desc
// Per signal: order count, executed vs cancelled, cancel rate %. A high
// cancel rate is a classic quote-stuffing / gaming signal - orders
// placed to probe or move the book, not to trade.
//@desc
.brk.exec.cancelRates:{[orders]
  o:.brk.orders orders;
  if[not count o;:([] signalId:`long$(); nOrders:`long$(); nExecuted:`long$();
    nCancelled:`long$(); cancelRatePct:`float$())];
  select nOrders:count i,
      nExecuted:sum cancelled=0, nCancelled:sum cancelled=1,
      cancelRatePct:100*(sum cancelled=1)%count i
    by signalId from o};

//@func  | .brk.exec.orderMix
//@param  | orders | table
//@desc
// Per signal: % market vs pending, and limit vs stop within pending.
//@desc
.brk.exec.orderMix:{[orders]
  o:.brk.orders orders;
  if[not count o;:([] signalId:`long$(); nOrders:`long$(); marketPct:`float$();
    pendingPct:`float$(); limitPct:`float$(); stopPct:`float$())];
  select nOrders:count i,
      marketPct:100*(sum orderType in `Buy`Sell)%count i,
      pendingPct:100*(sum orderType in .brk.priv.pendingTypes)%count i,
      limitPct:100*(sum orderType in .brk.priv.limitTypes)%count i,
      stopPct:100*(sum orderType in .brk.priv.stopTypes)%count i
    by signalId from o};

//@func  | .brk.exec.holdTimeDist
//@param  | trades | table
//@desc
// Per signal: hold-time percentiles (minutes) plus the sub-1-min and
// sub-5-min share - the scalping / latency-gaming lens.
//@desc
.brk.exec.holdTimeDist:{[trades]
  t:.brk.executed trades;
  t:update holdMin:.brk.holdMin t from t;
  t:select from t where not null holdMin, holdMin>=0;
  if[not count t;:([] signalId:`long$(); nTrades:`long$(); p5:`float$(); p25:`float$();
    p50:`float$(); p75:`float$(); p95:`float$(); subMinPct:`float$();
    sub5MinPct:`float$(); maxHoldMin:`float$())];
  select nTrades:count i,
      p5:.brk.pctile[0.05;holdMin], p25:.brk.pctile[0.25;holdMin],
      p50:.brk.pctile[0.50;holdMin], p75:.brk.pctile[0.75;holdMin],
      p95:.brk.pctile[0.95;holdMin],
      subMinPct:100*(sum holdMin<1)%count i,
      sub5MinPct:100*(sum holdMin<=.brk.cfg`scalpMaxHoldMin)%count i,
      maxHoldMin:max holdMin
    by signalId from t};

//@func  | .brk.exec.stopSlippage
//@param  | trades | table
//@desc
// Per signal, over trades that carried a stop (sl>0): how often the exit
// landed at or beyond the stop, and the average/max adverse gap between
// the stop level and the actual close. A proxy for stop-out slippage -
// the raw feed has no requested-vs-filled pair, so this is close price
// vs stop level, not a true slippage measurement.
//@desc
.brk.exec.stopSlippage:{[trades]
  t:.brk.executed trades;
  t:select from t where sl>0, not null closePrice, action in `buy`sell;
  if[not count t;:([] signalId:`long$(); nWithStop:`long$(); nStoppedOut:`long$();
    stopHitRatePct:`float$(); avgAdverseGapPx:`float$(); maxAdverseGapPx:`float$())];
  t:update stoppedOut:?[action=`buy; closePrice<=sl; closePrice>=sl],
      gapPx:?[action=`buy; sl-closePrice; closePrice-sl] from t;
  // parens matter: `max 0f,gapPx where stoppedOut` splits at the comma
  // into two select columns, one of them an unnamed nested list
  select nWithStop:count i,
      nStoppedOut:sum stoppedOut,
      stopHitRatePct:100*(sum stoppedOut)%count i,
      avgAdverseGapPx:avg (gapPx where stoppedOut and gapPx>0),
      maxAdverseGapPx:max (0f,gapPx where stoppedOut)
    by signalId from t};

//--------------------------------------------------------------------
// Per-signal profitability, drawdown, monthly stats (.brk.perf.*)
//--------------------------------------------------------------------

//@func  | .brk.perf.bySignal
//@param  | trades | table
//@desc
// Per signal provider: trade count, win rate, gross/avg win & loss,
// profit factor, expectancy, net P&L, commission & swap totals (as
// stored - negative = client paid), total lots, hold-time stats, first/
// last trade, span, trades/day.
//@desc
.brk.perf.bySignal:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] signalId:`long$(); nTrades:`long$(); nWin:`long$(); nLoss:`long$();
    winRatePct:`float$(); grossWin:`float$(); grossLoss:`float$(); avgWin:`float$();
    avgLoss:`float$(); netProfit:`float$(); grossCommission:`float$(); grossSwap:`float$();
    totalLots:`float$(); avgHoldMin:`float$(); medHoldMin:`float$(); sub5MinPct:`float$();
    firstTrade:`timestamp$(); lastTrade:`timestamp$(); profitFactor:`float$();
    expectancy:`float$(); spanDays:`float$(); tradesPerDay:`float$())];
  t:update holdMin:.brk.holdMin t from t;
  r:select nTrades:count i,
      nWin:sum profit>0, nLoss:sum profit<0,
      winRatePct:100*(sum profit>0)%count i,
      grossWin:sum profit*profit>0, grossLoss:sum profit*profit<0,
      avgWin:avg profit where profit>0, avgLoss:avg profit where profit<0,
      netProfit:sum profit,
      grossCommission:sum commission, grossSwap:sum swap,
      totalLots:sum volume,
      avgHoldMin:avg holdMin, medHoldMin:.brk.pctile[0.5;holdMin],
      sub5MinPct:100*(sum holdMin<=.brk.cfg`scalpMaxHoldMin)%count i,
      firstTrade:min openTime, lastTrade:max closeTime
    by signalId from t;
  r:update profitFactor:?[grossLoss<0; grossWin%abs grossLoss; 0n],
      expectancy:netProfit%nTrades,
      spanDays:(`long$(lastTrade-firstTrade))%864e11 from r;
  update tradesPerDay:?[spanDays>0; nTrades%spanDays; 0n] from 0!r};

//@func  | .brk.perf.drawdown
//@param  | equity | table | `equity` rows (signalId, ts, balance, equity)
//@desc
// Per signal, from the intraday equity curve: max & current drawdown %,
// share of samples underwater (a rough time-in-drawdown), an approximate
// underwater duration in days, net return % over the window, and a
// recovery factor (net return / abs max drawdown).
//@desc
.brk.perf.drawdown:{[equity]
  e:`signalId`ts xasc select signalId, ts, equity from equity where not null equity;
  if[not count e;:([] signalId:`long$(); nPts:`long$(); firstEq:`float$(); lastEq:`float$();
    maxDDPct:`float$(); curDDPct:`float$(); underwaterSamplePct:`float$();
    spanDays:`float$(); netReturnPct:`float$(); recoveryFactor:`float$();
    ddDaysApprox:`float$())];
  e:update peak:maxs equity by signalId from e;
  e:update dd:?[peak>0; 100*(equity-peak)%peak; 0n] from e;
  r:select nPts:count i, firstEq:first equity, lastEq:last equity,
      maxDDPct:min dd, curDDPct:last dd,
      underwaterSamplePct:100*(sum dd<0)%count i,
      spanDays:(`long$(max[ts]-min ts))%864e11
    by signalId from e;
  r:update netReturnPct:?[firstEq>0; 100*(lastEq-firstEq)%firstEq; 0n] from r;
  r:update recoveryFactor:?[maxDDPct<0; netReturnPct%abs maxDDPct; 0n],
      ddDaysApprox:(underwaterSamplePct%100)*spanDays from r;
  0!r};

//@func  | .brk.perf.monthlyStats
//@param  | monthly | table | `monthly` rows (signalId, year, month, returnPct, yearlyPct)
//@desc
// Per signal, from the reported per-month returns: month count, mean &
// stdev monthly return %, best/worst month, positive-month share,
// compounded annualised return %, and a monthly Sharpe (mean/stdev * sqrt 12).
//@desc
.brk.perf.monthlyStats:{[monthly]
  m:select from monthly where not null returnPct;
  if[not count m;:([] signalId:`long$(); nMonths:`long$(); avgMonthlyRetPct:`float$();
    monthlyVolPct:`float$(); bestMonthPct:`float$(); worstMonthPct:`float$();
    posMonthPct:`float$(); annualisedRetPct:`float$(); monthlySharpe:`float$())];
  select nMonths:count i,
      avgMonthlyRetPct:avg returnPct,
      monthlyVolPct:dev returnPct,
      bestMonthPct:max returnPct, worstMonthPct:min returnPct,
      posMonthPct:100*(sum returnPct>0)%count i,
      annualisedRetPct:100*(-1+(prd 1+returnPct%100) xexp 12%count i),
      monthlySharpe:?[0f=dev returnPct; 0n; (avg returnPct)%(dev returnPct)*sqrt 12]
    by signalId from m};

//--------------------------------------------------------------------
// Toxic / abusive trader scoring (.brk.tox.*)
//--------------------------------------------------------------------

//@func  | .brk.tox.bucket
//@param  | s | float | a 0..1 toxicity score
//@desc
// LOW / MEDIUM / HIGH / EXTREME by .brk.cfg's toxMed/toxHigh/toxExtreme;
// null -> UNKNOWN. Same shape as primeFinance's .prime.crowd.bucket.
//@desc
.brk.tox.bucket:{[s]
  $[null s;`UNKNOWN;
    s>=.brk.cfg`toxExtreme;`EXTREME;
    s>=.brk.cfg`toxHigh;`HIGH;
    s>=.brk.cfg`toxMed;`MEDIUM;
    `LOW]};

//@func  | .brk.tox.score
//@param  | trades | table
//@param  | equity | table
//@desc
// One row per signal provider with five component scores (each 0..1), a
// weighted composite `toxScore`, and its bucket:
//   scalpScore      - sub-5-min share + trades/day (feed scalping)
//   martingaleScore - avg lot-size ratio after a loss vs after a win
//                     (doubling-down / martingale)
//   oneSidedScore   - directional bias, |2*buyShare - 1|
//   burstScore      - share of consecutive opens < burstGapMin apart
//                     (grid / burst entries)
//   tooGoodScore    - high win rate with little/no drawdown (a book
//                     that never loses is usually exploiting stale
//                     pricing or latency, not skill)
// Weights and thresholds are all in .brk.cfg. Deterministic and
// explainable - no labelled training data exists here to fit against.
//@desc
.brk.tox.score:{[trades;equity]
  perf:.brk.perf.bySignal trades;
  dd:.brk.perf.drawdown equity;
  t:.brk.executed trades;
  ord:`signalId`openTime xasc select signalId, openTime, action, volume, profit from t;
  ord:update pv:prev volume, pp:prev profit by signalId from ord;
  ord:update gapMin:(`long$(openTime-prev openTime))%6e10 by signalId from ord;
  // martingale: lot ratio after a losing trade vs after a winning one
  mg0:update vr:volume%pv, lb:pp<0 from select from ord where pv>0;
  mg:select afterLoss:avg vr where lb, afterWin:avg vr where not lb by signalId from mg0;
  mg:update afterLoss:0^afterLoss, afterWin:1^afterWin from mg;
  mg:update martingaleScore:.brk.clamp[(afterLoss-afterWin)%.brk.cfg`mgScale;0f;1f] from mg;
  // directional bias
  os:select buyShare:(sum action=`buy)%count i by signalId from t;
  os:update oneSidedScore:.brk.clamp[abs (2*buyShare)-1;0f;1f] from os;
  // burst entries
  bu:select burstScore:(sum (gapMin>=0) and gapMin<.brk.cfg`burstGapMin)%count i by signalId from ord;
  // assemble onto the per-signal perf base
  r:0!perf lj `signalId xkey select signalId, maxDDPct from dd;
  r:r lj `signalId xkey select signalId, martingaleScore from mg;
  r:r lj `signalId xkey select signalId, oneSidedScore from os;
  r:r lj `signalId xkey select signalId, burstScore from bu;
  r:update martingaleScore:0^martingaleScore, oneSidedScore:0^oneSidedScore,
      burstScore:0^burstScore, maxDDPct:0^maxDDPct from r;
  r:update
      scalpScore:.brk.clamp[
        (0.7*sub5MinPct%100)
        +0.3*.brk.clamp[(0^tradesPerDay)%.brk.cfg`scalpTradesPerDay;0f;1f];
        0f;1f],
      tooGoodScore:.brk.clamp[
        (.brk.clamp[((winRatePct%100)-0.5)*2;0f;1f])
        *(1f-.brk.clamp[(abs maxDDPct)%100*.brk.cfg`expectedDDPct;0f;1f]);
        0f;1f]
    from r;
  r:update toxScore:
      (.brk.cfg[`wScalp]*scalpScore)
      +(.brk.cfg[`wMartingale]*martingaleScore)
      +(.brk.cfg[`wOneSided]*oneSidedScore)
      +(.brk.cfg[`wBurst]*burstScore)
      +(.brk.cfg[`wTooGood]*tooGoodScore)
    from r;
  `toxScore xdesc update bucket:.brk.tox.bucket each toxScore from
    select signalId, nTrades, winRatePct, maxDDPct, scalpScore, martingaleScore,
      oneSidedScore, burstScore, tooGoodScore, toxScore from r};

//--------------------------------------------------------------------
// A-book / B-book routing (.brk.book.*)
//--------------------------------------------------------------------

//@func  | .brk.book.brokerPnl
//@param  | trades | table
//@desc
// Per signal, the broker-side economics of that provider's flow:
// client net profit, B-book market PnL (neg of it), commission & swap
// revenue (neg of the stored costs), and the two headline totals -
// bBookTotalRev (internalise everything) and aBookRev (hedge the market
// risk, keep only the fee).
//@desc
.brk.book.brokerPnl:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] signalId:`long$(); nTrades:`long$(); clientNetProfit:`float$();
    bBookMarketPnl:`float$(); commissionRev:`float$(); swapRev:`float$();
    totalLots:`float$(); bBookTotalRev:`float$(); aBookRev:`float$())];
  r:select nTrades:count i,
      clientNetProfit:sum profit,
      bBookMarketPnl:neg sum profit,
      commissionRev:neg sum commission,
      swapRev:neg sum swap,
      totalLots:sum volume
    by signalId from t;
  update bBookTotalRev:bBookMarketPnl+commissionRev+swapRev, aBookRev:commissionRev
    from 0!r};

//@func  | .brk.book.recommend
//@param  | trades | table
//@param  | equity | table
//@desc
// Per signal, a deterministic routing call - route in `A`B`SPLIT with a
// one-line rationale and the expected broker revenue under that route:
//   toxScore >= toxHigh            -> A  (don't warehouse sharp flow)
//   client net profit > threshold  -> A  (a consistent winner - hedge)
//   total lots > largeSizeLots     -> SPLIT (partial hedge)
//   otherwise                      -> B  (losing/neutral non-toxic - internalise)
// SPLIT blends aBookRev / bBookTotalRev by cfg`splitHedgeFrac. Same
// stance as primeFinance's allocator: an explainable rule, swappable for
// an optimiser later without changing the signature.
//@desc
.brk.book.recommend:{[trades;equity]
  bp:.brk.book.brokerPnl trades;
  tox:.brk.tox.score[trades;equity];
  r:bp lj `signalId xkey select signalId, toxScore, bucket from tox;
  r:update toxScore:0^toxScore from r;
  r:update route:?[toxScore>=.brk.cfg`toxHigh; `A;
      ?[clientNetProfit>.brk.cfg`profitableClientUsd; `A;
        ?[totalLots>.brk.cfg`largeSizeLots; `SPLIT; `B]]] from r;
  r:update rationale:?[toxScore>=.brk.cfg`toxHigh; `$"high toxicity - pass through, do not warehouse";
      ?[route=`A; `$"consistently profitable client - hedge to LP";
        ?[route=`SPLIT; `$"large size - partial hedge"; `$"losing/neutral non-toxic flow - internalise"]]] from r;
  hf:.brk.cfg`splitHedgeFrac;
  update expectedRev:?[route=`A; aBookRev;
      ?[route=`B; bBookTotalRev; (hf*aBookRev)+(1f-hf)*bBookTotalRev]] from r};

//@func  | .brk.book.optimise
//@param  | trades | table
//@param  | equity | table
//@desc
// Book-level headline: total expected broker revenue under all-B-book,
// under all-A-book, and under .brk.book.recommend's per-signal split,
// plus the uplift of the split over the better of the two extremes and
// the route counts.
//@desc
.brk.book.optimise:{[trades;equity]
  r:.brk.book.recommend[trades;equity];
  allB:sum r`bBookTotalRev;
  allA:sum r`aBookRev;
  rec:sum r`expectedRev;
  `allBBookRev`allABookRev`recommendedRev`upliftVsBestExtreme`nSignals`nRouteA`nRouteB`nRouteSplit!(
    allB; allA; rec; rec-allB|allA;
    count r; sum r[`route]=`A; sum r[`route]=`B; sum r[`route]=`SPLIT)};

//--------------------------------------------------------------------
// Revenue attribution (.brk.rev.*)
//--------------------------------------------------------------------

//@func  | .brk.rev.byInstrument
//@param  | trades | table
//@desc
// Per symbol: broker B-book PnL, commission & swap revenue, total
// revenue, and revenue per lot - "which instruments actually make the
// desk money". Sorted worst-to-best revenue is often the more useful
// read, so this returns it best-first and the caller can reverse.
//@desc
.brk.rev.byInstrument:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] symbol:`symbol$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); bBookPnl:`float$(); commissionRev:`float$();
    swapRev:`float$(); totalRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap
    by symbol from t;
  r:update totalRev:bBookPnl+commissionRev+swapRev from r;
  r:update revPerLot:?[totalLots>0; totalRev%totalLots; 0n] from r;
  `totalRev xdesc 0!r};

//@func  | .brk.rev.bySignal
//@param  | trades | table
//@desc
// Per signal provider: the same revenue breakdown as .brk.rev.byInstrument
// but grouped by account - who the desk earns from.
//@desc
.brk.rev.bySignal:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] signalId:`long$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); bBookPnl:`float$(); commissionRev:`float$();
    swapRev:`float$(); totalRev:`float$())];
  r:select nTrades:count i, totalLots:sum volume,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap
    by signalId from t;
  `totalRev xdesc update totalRev:bBookPnl+commissionRev+swapRev from 0!r};

//@func  | .brk.rev.summary
//@param  | trades | table
//@desc
// One-row book-level revenue snapshot over the window: counts, lots,
// client net P&L, and the B-book / A-book revenue totals. ledgerNet is
// the sum of balance-operation amounts (deposits net of withdrawals) as
// carried in `profit` on kind=`balance rows.
//@desc
.brk.rev.summary:{[trades]
  t:.brk.executed trades;
  ord:.brk.orders trades;
  led:.brk.ledger trades;
  `nSignals`nTrades`nOrders`nCancelled`totalLots`clientNetProfit`bBookPnl`commissionRev`swapRev`bBookTotalRev`aBookRev`ledgerNet!(
    count distinct t`signalId;
    count t;
    count ord;
    `long$sum ord[`cancelled]=1;
    sum t`volume;
    sum t`profit;
    neg sum t`profit;
    neg sum t`commission;
    neg sum t`swap;
    (neg sum t`profit)+(neg sum t`commission)+neg sum t`swap;
    neg sum t`commission;
    sum led`profit)};

//@func  | .brk.rev.daily
//@param  | trades | table
//@desc
// The whole book's consolidated margin (same bBookPnl/commissionRev/
// swapRev/totalRev/revPerLot shape as .brk.rev.byInstrument, and same
// "if everything were internalised" convention as .brk.book.brokerPnl's
// bBookTotalRev - this is NOT already netted against .brk.book.recommend's
// A/B routing split, it's the raw consolidated-book figure), one row per
// calendar date - every provider, every broker, summed together. This is
// the whole point: individual providers trade through many different
// underlying brokerages (see sig_mql's `broker` / .brk.broker.tag), and
// .brk.rev.summary/.byInstrument only ever look at ONE window total, not
// a day-by-day trend - this is what a "Book Margin" dashboard page needs
// for its daily snapshot history.
//@desc
.brk.rev.daily:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] date:`date$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); bBookPnl:`float$(); commissionRev:`float$();
    swapRev:`float$(); totalRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap
    by date from t;
  r:update totalRev:bBookPnl+commissionRev+swapRev from r;
  r:update revPerLot:?[totalLots>0; totalRev%totalLots; 0n] from r;
  `date xasc 0!r};

//@func  | .brk.rev.dailyByInstrument
//@param  | trades | table
//@desc
// .brk.rev.daily's per-(date,symbol) breakdown - "which pairs are making
// the consolidated book money, and on which day" - the by-pair half of
// the same Book Margin dashboard, at daily granularity so the frontend
// can slice either "today, by pair" or "one pair, over time" from one
// query without a second HDB round-trip.
//@desc
.brk.rev.dailyByInstrument:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] date:`date$(); symbol:`symbol$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); bBookPnl:`float$(); commissionRev:`float$();
    swapRev:`float$(); totalRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap
    by date,symbol from t;
  r:update totalRev:bBookPnl+commissionRev+swapRev from r;
  r:update revPerLot:?[totalLots>0; totalRev%totalLots; 0n] from r;
  `date`symbol xasc 0!r};

//@func   | .brk.rev.priv.routedTrades
//@param  | trades | table
//@param  | equity | table
//@desc
// Shared by .brk.rev.dailyRouted/.dailyRoutedByInstrument: joins each
// trade onto its signal's .brk.book.recommend route (a whole-window
// decision, same route applied to every day/trade that signal has - the
// toxScore/clientNetProfit/totalLots the route is based on are themselves
// window-level stats, so there's no meaningful "route for just this one
// day"), then computes each trade's own routed revenue contribution:
//   A     -> commission only (hedged - the desk never sees the client's
//            market P&L or swap, both pass through to the LP)
//   B     -> the full bBookPnl+commission+swap (internalised)
//   SPLIT -> cfg`splitHedgeFrac blend of the two, same as
//            .brk.book.recommend's own book-level SPLIT blend, just
//            applied per trade so it aggregates correctly by day/symbol
//@desc
.brk.rev.priv.routedTrades:{[trades;equity]
  t:.brk.executed trades;
  if[not count t;:t];
  rec:.brk.book.recommend[trades;equity];
  rmap:`signalId xkey select signalId,route from rec;
  t:t lj rmap;
  t:update route:`B^route from t; // a signal .brk.book.recommend never scored (shouldn't happen) defaults to B
  hf:.brk.cfg`splitHedgeFrac;
  update routedRev:?[route=`A;neg commission;
      ?[route=`B;(neg profit)+(neg commission)+(neg swap);
        (hf*neg commission)+(1f-hf)*((neg profit)+(neg commission)+(neg swap))]] from t};

//@func   | .brk.rev.dailyRouted
//@param  | trades | table
//@param  | equity | table
//@desc
// .brk.rev.daily's counterpart under the ACTUAL A/B/SPLIT routing policy
// (.brk.book.recommend) instead of the "everything internalised" totalRev
// convention - "what does the desk actually make per day, given how it
// really routes flow", not the raw consolidated-book figure.
//@desc
.brk.rev.dailyRouted:{[trades;equity]
  t:.brk.rev.priv.routedTrades[trades;equity];
  if[not count t;:([] date:`date$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); routedRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume, clientNetProfit:sum profit,
      routedRev:sum routedRev
    by date from t;
  r:update revPerLot:?[totalLots>0; routedRev%totalLots; 0n] from r;
  `date xasc 0!r};

//@func   | .brk.rev.dailyRoutedByInstrument
//@param  | trades | table
//@param  | equity | table
//@desc
// .brk.rev.dailyRouted's per-(date,symbol) breakdown - same routed-revenue
// convention, split by pair.
//@desc
.brk.rev.dailyRoutedByInstrument:{[trades;equity]
  t:.brk.rev.priv.routedTrades[trades;equity];
  if[not count t;:([] date:`date$(); symbol:`symbol$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); routedRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume, clientNetProfit:sum profit,
      routedRev:sum routedRev
    by date,symbol from t;
  r:update revPerLot:?[totalLots>0; routedRev%totalLots; 0n] from r;
  `date`symbol xasc 0!r};

//@func   | .brk.rev.priv.idealTrades
//@param  | trades | table
//@desc
// Shared by .brk.rev.dailyIdeal/.dailyIdealByInstrument: the THEORETICAL
// BEST-CASE routing, not the deterministic engine's - each signal routed
// to WHICHEVER of A or B actually paid off better over the whole window
// (perfect hindsight, no SPLIT compromise, no toxicity/equity signal
// needed - just .brk.book.brokerPnl's own aBookRev vs bBookTotalRev).
// This is the ceiling .brk.rev.dailyRouted's real, explainable rule is
// being measured against, same "oracle" comparison point used when this
// whole routing story was first built (a per-signal max(A,B) choice beats
// .brk.book.recommend's 3-way rule on raw $, precisely because the rule
// also weighs concentration risk via SPLIT - see [[brokertech-dashboard]]).
//@desc
.brk.rev.priv.idealTrades:{[trades]
  t:.brk.executed trades;
  if[not count t;:t];
  bp:.brk.book.brokerPnl trades;
  rmap:`signalId xkey select signalId, idealRoute:?[aBookRev>bBookTotalRev;`A;`B] from bp;
  t:t lj rmap;
  t:update idealRoute:`B^idealRoute from t; // a signal .brk.book.brokerPnl never scored (shouldn't happen) defaults to B
  update idealRev:?[idealRoute=`A;neg commission;(neg profit)+(neg commission)+(neg swap)] from t};

//@func   | .brk.rev.dailyIdeal
//@param  | trades | table
//@desc
// .brk.rev.dailyRouted's ceiling: per-day consolidated revenue under
// perfect-hindsight per-signal A/B routing (.brk.rev.priv.idealTrades),
// no SPLIT, no equity table needed.
//@desc
.brk.rev.dailyIdeal:{[trades]
  t:.brk.rev.priv.idealTrades trades;
  if[not count t;:([] date:`date$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); idealRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume, clientNetProfit:sum profit,
      idealRev:sum idealRev
    by date from t;
  r:update revPerLot:?[totalLots>0; idealRev%totalLots; 0n] from r;
  `date xasc 0!r};

//@func   | .brk.rev.dailyIdealByInstrument
//@param  | trades | table
//@desc
// .brk.rev.dailyIdeal's per-(date,symbol) breakdown.
//@desc
.brk.rev.dailyIdealByInstrument:{[trades]
  t:.brk.rev.priv.idealTrades trades;
  if[not count t;:([] date:`date$(); symbol:`symbol$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); idealRev:`float$(); revPerLot:`float$())];
  r:select nTrades:count i, totalLots:sum volume, clientNetProfit:sum profit,
      idealRev:sum idealRev
    by date,symbol from t;
  r:update revPerLot:?[totalLots>0; idealRev%totalLots; 0n] from r;
  `date`symbol xasc 0!r};

//--------------------------------------------------------------------
// Risk-threshold breach alerts (.brk.alert.*)
//--------------------------------------------------------------------

//@func  | .brk.alert.breaches
//@param  | trades | table
//@param  | equity | table
//@desc
// One row per (signal, breached threshold): kind in
// `DRAWDOWN`CANCEL_RATE`CONCENTRATION`TOXICITY, a severity, the metric
// name, its value, the threshold it crossed, and a message. Same shape
// as primeFinance's .prime.alerts - a monitoring feed can consume it
// directly. Thresholds are .brk.cfg's alert* entries.
//@desc
.brk.alert.breaches:{[trades;equity]
  perf:.brk.perf.bySignal trades;
  dd:.brk.perf.drawdown equity;
  tox:.brk.tox.score[trades;equity];
  cr:.brk.exec.cancelRates trades;
  conc:.brk.expo.signalConcentration trades;
  // spine is the UNION of providers seen in trades OR in the equity
  // curve - a provider that blew up and then stopped trading still has
  // no `perf` row, but its drawdown must not be silently skipped.
  ids:distinct raze (exec signalId from perf; exec signalId from dd);
  m:([] signalId:ids);
  m:m lj `signalId xkey select signalId, nTrades from perf;
  m:m lj `signalId xkey select signalId, nPts, maxDDPct, curDDPct from dd;
  m:m lj `signalId xkey select signalId, toxScore, bucket from tox;
  m:m lj `signalId xkey select signalId, cancelRatePct from cr;
  m:m lj `signalId xkey select signalId, top1Symbol, top1SymbolPct from conc;
  m:update nTrades:0^nTrades, nPts:0^nPts from m;
  ddLim:neg 100*.brk.cfg`alertMaxDDPct;
  crLim:100*.brk.cfg`alertCancelRate;
  ccLim:100*.brk.cfg`alertConcTop1Pct;
  txLim:.brk.cfg`alertToxScore;
  minPts:.brk.cfg`alertMinEquityPts;
  minTr:.brk.cfg`alertMinTrades;
  // NB: a select column literally named `value` triggers 'assign (it's a
  // builtin) - so the observed figure is `obsValue`, not `value`.
  // Alerts gate on nPts / nTrades so a 2-sample equity curve or a
  // handful of trades can't raise a spurious breach.
  a1:select signalId, kind:`DRAWDOWN, severity:`HIGH, metric:`maxDDPct,
      obsValue:maxDDPct, threshold:ddLim, message:`$"equity drawdown beyond limit"
    from m where nPts>=minPts, maxDDPct<ddLim;
  a2:select signalId, kind:`CANCEL_RATE, severity:`MEDIUM, metric:`cancelRatePct,
      obsValue:cancelRatePct, threshold:crLim, message:`$"order cancel rate abnormally high"
    from m where nTrades>=minTr, cancelRatePct>crLim;
  a3:select signalId, kind:`CONCENTRATION, severity:`MEDIUM, metric:`top1SymbolPct,
      obsValue:top1SymbolPct, threshold:ccLim, message:`$"single-instrument concentration high"
    from m where nTrades>=minTr, top1SymbolPct>ccLim;
  a4:select signalId, kind:`TOXICITY, severity:`HIGH, metric:`toxScore,
      obsValue:toxScore, threshold:txLim, message:`$"composite toxicity above threshold"
    from m where nTrades>=minTr, toxScore>=txLim;
  `severity`kind xasc raze (a1;a2;a3;a4)};

//--------------------------------------------------------------------
// Per-brokerage rollups (.brk.broker.*)
//--------------------------------------------------------------------
// The retail archive carries no broker/exchange field - it's mql5.com
// Signals data, and mql5 doesn't publish which broker a signal account
// runs on. But a good fraction of providers name their broker right in
// sig.name ("Scalp IC Markets ECN", "R Factor Broker FPMarkets", "EA
// Happy News Eightcap", ...). .brk.broker.tag parses that; everything
// below groups the per-signal analytics by the parsed tag. A provider
// whose name discloses nothing lands in `UNKNOWN - still a bucket, just
// an unnamed one.

// (canonical broker; lowercase like-patterns that map to it). Ordered
// most-specific first; the first canonical with any pattern match wins.
// Names are matched space-padded (" ",lower name," ") so a short token
// like "icm" or "xm" only matches on a word boundary, not mid-word.
.brk.broker.keywords:(
  (`$"IC Markets";  ("*ic markets*";"*icmarkets*";"*ic-markets*";"* icm *";"* icm ";" icm *"));
  (`Pepperstone;    ("*pepperstone*";"*papperstone*"));
  (`FPMarkets;      ("*fpmarkets*";"*fp markets*"));
  (`Eightcap;       (enlist "*eightcap*"));
  (`Exness;         (enlist "*exness*"));
  (`Vantage;        (enlist "*vantage*"));
  (`Tickmill;       (enlist "*tickmill*"));
  (`Darwinex;       (enlist "*darwinex*"));
  (`OANDA;          (enlist "*oanda*"));
  (`RoboForex;      ("*roboforex*";"*robo forex*"));
  (`Alpari;         (enlist "*alpari*"));
  (`FXTM;           (enlist "* fxtm *"));
  (`Fusion;         ("*fusion market*";"* fusion *"));
  (`Blueberry;      (enlist "*blueberry*"));
  (`XM;             ("* xm *";"* xm group*";" xm *")));

//@func  | .brk.broker.tagName
//@param  | nm | symbol | a provider's sig.name
//@desc
// The broker canonical for one name, or `UNKNOWN. See .brk.broker.keywords.
//@desc
.brk.broker.tagName:{[nm]
  s:" ",(lower string nm)," ";
  hits:{[s;e] $[any s like/: e 1; e 0; `]}[s] each .brk.broker.keywords;
  idx:where not null hits;
  $[0=count idx; `UNKNOWN; hits first idx]};

// (canonical broker; lowercase like-patterns) for matching the STRUCTURED
// broker-code fields (sig_mql.broker / sig_myfxbook.broker via .brk.src.
// sig[]'s optional `rawBroker` column) - unlike .brk.broker.keywords
// (built for free-text names, space-padded to protect short tokens like
// "xm" from mid-word false positives), a broker CODE is a controlled
// vocabulary, so plain unpadded substring matching is safe. Found by
// surveying retail_hdb's real distinct broker codes (436 raw variants
// across both platforms; 98%+ of providers on both platforms actually
// carry one) - ordered most-specific first so a look-alike-but-different
// broker (ICE Markets / ICM Capital vs IC Markets, RoboMarkets vs
// RoboForex) is never swallowed by a broader pattern checked later.
// Deliberately not exhaustive of the full long tail (436 raw variants,
// many n<5) - covers every broker with meaningful volume; a genuinely
// rare/unrecognised code still falls through to name-parsing, then
// `UNKNOWN, same as before this existed. See brokertech_dashboard.md for
// the real before/after UNKNOWN-rate numbers.
.brk.broker.rawPatterns:(
  (`$"ICE Markets";     (enlist "icemarkets"));
  (`$"ICM Capital";     (enlist "icmcapital"));
  (`$"IC Markets";      ("icmarkets";"ic trading"));
  (`Pepperstone;        (enlist "pepperstone"));
  (`$"FP Markets";      ("fpmarkets";"fp markets"));
  (`Eightcap;           (enlist "eightcap"));
  (`Exness;             (enlist "exness"));
  (`$"VT Markets";      (enlist "vtmarkets"));
  (`Vantage;            (enlist "vantage"));
  (`RoboMarkets;        (enlist "robomarkets"));
  (`RoboForex;          ("roboforex";"robo forex"));
  (`Tickmill;           (enlist "tickmill"));
  (`Darwinex;           (enlist "darwinex"));
  (`OANDA;              (enlist "oanda"));
  (`Alpari;             (enlist "alpari"));
  (`FXTM;               ("fxtm";"forextimefxtm"));
  (`Fusion;             (enlist "fusion"));
  (`Blueberry;          (enlist "blueberry"));
  (`XM;                 (enlist "xm"));
  (`FBS;                (enlist "fbs"));
  (`Axi;                ("axitrader";"axiory";"axi"));
  (`Headway;            (enlist "headway"));
  (`Weltrade;           (enlist "weltrade"));
  (`$"Capital Point Trading"; (enlist "capitalpointtrading"));
  (`$"TradeMax Global"; ("trademaxglobal";"tmgm"));
  (`$"HF Markets";      ("hfmarkets";"hf markets"));
  (`$"Lite Finance";    ("litefinance";"lite finance";"liteforex"));
  (`FTMO;               (enlist "ftmo"));
  (`FxPro;              (enlist "fxpro"));
  (`InstaForex;         (enlist "instaforex"));
  (`$"Ultima Markets";  ("ultimamarkets";"ultima markets"));
  (`$"PU Prime";        ("puprime";"pu prime"));
  (`Bybit;              (enlist "bybit"));
  (`Swissquote;         (enlist "swissquote"));
  (`Admirals;           ("admiralsgroup";"admiralssc";"admiral markets"));
  (`$"Global Prime";    ("globalprime";"global prime"));
  (`AMarkets;           (enlist "amarkets"));
  (`Valetax;            (enlist "valetax"));
  (`$"Moneta Markets";  ("monetamarkets";"moneta markets"));
  (`$"MEX Atlantic";    ("mexatlantic";"mex atlantic"));
  (`ThinkMarkets;       (enlist "thinkmarkets"));
  (`JustMarkets;        ("justmarkets";"just2trade"));
  (`GoMarkets;          (enlist "gomarkets"));
  (`AvaTrade;           (enlist "avatrade"));
  (`TitanFX;            (enlist "titanfx"));
  (`Dukascopy;          (enlist "dukascopy"));
  (`LMAX;               (enlist "lmax"));
  (`OctaFX;             ("octafx";"octa"));
  (`Deriv;              (enlist "deriv"));
  (`FXCM;               (enlist "fxcm"));
  (`$"Maxrich Group";   (enlist "maxrichgroup"));
  (`$"FP Trading";      (enlist "fptradingllc"));
  (`$"Neotech Financial"; (enlist "neotechfinancialservices"));
  (`$"BlackBull Markets"; ("blackbullmarkets";"blackbull markets"));
  (`$"Hantec Markets";  ("hantecmarkets";"hantec markets"));
  (`$"EC Markets";      (enlist "ecmarkets"));
  (`$"EBC Financial Group"; (enlist "ebcfinancialgroup"));
  (`StarTrader;         ("startrader";"star trader"));

  // --- extended 2026-09-17: every remaining raw code that showed up as
  // UNKNOWN despite carrying a real rawBroker value (275 distinct codes,
  // 838 providers - see brokertech_dashboard.md for how these were found:
  // .brk.broker.tag was resolving a rawBroker code for the vast majority
  // of "UNKNOWN" providers, it just wasn't in this list yet). Same
  // most-specific-first ordering rule as above - the handful of very
  // short/generic patterns at the very end (ig, xs, bcr, ...) are placed
  // deliberately last so any longer code that happens to contain them as
  // a substring (e.g. "BigGlobalMarkets" contains "ig") resolves to its
  // OWN, earlier, more specific entry first.
  (`$"4xCube";          (enlist "4xcube"));
  (`$"Alfa-Forex";      (enlist "alfaforex"));
  (`Elev8;              (enlist "elev8"));
  (`$"Forex Club";      (enlist "forexclub"));
  (`Monex;              (enlist "monex"));
  (`eGlobal;            (enlist "eglobal"));
  (`InstaFinance;       (enlist "instafinance"));
  (`FINAM;              ("finam";"finamforex"));
  (`$"Fortune Prime Global"; ("fortuneprime";"fortune prime"));
  (`$"Gaitame Finest";  (enlist "gaitamefinest"));
  (`Infinox;            (enlist "infinox"));
  (`Finex;              (enlist "finexbisnissolusi"));
  (`$"Valbury Asia Futures"; (enlist "valburyasiafutures"));
  (`XPMT5;              (enlist "xpmt5"));
  (`Coinexx;            (enlist "coinexx"));
  (`$"Key to Markets";  ("keytomarkets";"key to markets"));
  (`$"Mohicans Markets"; (enlist "mohicansmarkets"));
  (`$"Trijaya Pratama Futures"; (enlist "trijayapratamafutures"));
  (`WeMasterTrade;      (enlist "wemastertrade"));
  (`ActivTrades;        (enlist "activtrades"));
  (`$"Orbis Securities"; (enlist "orbissecurities"));
  (`LandPrime;          (enlist "landprime"));
  (`$"ACY Securities";  (enlist "acysecurities"));
  (`Dupoin;             (enlist "dupoin"));
  (`$"Exclusive Markets"; ("exclusivemarkets";"exclusive markets"));
  (`$"FPM Trading";     (enlist "fpmtrading"));
  (`$"GBE Brokers";     (enlist "gbe"));
  (`DidiMax;            (enlist "didimax"));
  (`QuickPro;           (enlist "quickpro"));
  (`iFunds;             (enlist "ifunds"));
  (`$"Blaze Markets";   (enlist "blazemarkets"));
  (`DooPrime;           (enlist "dootechnology"));
  (`Earnex;             (enlist "earnex"));
  (`Exispro;            (enlist "exispro"));
  (`$"FXTRADING.com";   (enlist "fxtrading.com"));
  (`$"GTC Global";      (enlist "gtcglobal"));
  (`$"MYFX Markets";    (enlist "myfx"));
  (`OvalX;              (enlist "oval"));
  (`$"Trading Pro International"; (enlist "tradingprointernational"));
  (`$"Wingo Group";     (enlist "wingogroup"));
  (`$"Xelite Markets";  (enlist "xelitemarkets"));
  (`xChief;             (enlist "xchief"));
  (`AquaFunded;         (enlist "aquafunded"));
  (`$"BCM Markets";     (enlist "bcmmarkets"));
  (`$"BCS Forex";       (enlist "bcsforex"));
  (`Bitget;             (enlist "bitget"));
  (`$"CMC Markets";     (enlist "cmcmarkets"));
  (`$"CWG Markets";     (enlist "cwgmarkets"));
  (`$"Clear Investimentos"; (enlist "clearinvestimentos"));
  (`$"D Prime";         ("dprime";"d prime"));
  (`Equiti;             (enlist "equiti"));
  (`$"Finotive Markets"; (enlist "finotivemarkets"));
  (`Innohedge;          (enlist "innohedge"));
  (`InterStellar;       (enlist "interstellar"));
  (`Lirunex;            (enlist "lirunex"));
  (`$"Maxain Group";    (enlist "maxaingroup"));
  (`$"Raise Global";    (enlist "raiseglobal"));
  (`$"Windsor Brokers"; (enlist "windsorbrokers"));
  (`$"Zeal Capital Market"; (enlist "zealcapitalmarket"));
  (`AAAFX;              (enlist "aaafx"));
  (`$"Blackwell Global"; (enlist "blackwellglobal"));
  (`$"DLS Markets";     (enlist "dlsmarkets"));
  (`$"Equity Edge";     (enlist "equityedge"));
  (`FXGiants;           (enlist "fxgiants"));
  (`$"Grand Markets";   (enlist "grandmarkets"));
  (`$"IntBusiness Futures"; (enlist "intbusinessfutures"));
  (`Leverate;           (enlist "leverate"));
  (`$"MRG Mega";        (enlist "mrgmega"));
  (`$"Make Capital";    (enlist "makecapital"));
  (`Neex;               (enlist "neex"));
  (`OneRoyal;           (enlist "oneroyal"));
  (`PlexyTrade;         (enlist "plexytrade"));
  (`$"Rann Forex";      (enlist "rannforex"));
  (`$"STP Trading";     (enlist "stptrading"));
  (`$"TD Markets";      (enlist "tdmarkets"));
  (`$"TM Financials";   (enlist "tmfinancials"));
  (`$"Up Global Markets"; (enlist "upglobalmarkets"));
  (`Upcomers;           (enlist "upcomers"));
  (`$"Varchev Finance"; (enlist "varchev"));
  (`WeTrade;            (enlist "wetrade"));
  (`Afterprime;         (enlist "afterprime"));
  (`$"AudaCity Capital"; (enlist "audacity"));
  (`$"BOSSA FX";        (enlist "bossafx"));
  (`$"Bitrage Capital Markets"; (enlist "bitragecapitalmarkets"));
  (`BullWaves;          (enlist "bullwaves"));
  (`$"CPT Markets";     (enlist "cptmarkets"));
  (`$"Capital.com";     (enlist "capital.com"));
  (`CribMarket;         (enlist "cribmarket"));
  (`$"Cronos Markets";  (enlist "cronosmarkets"));
  (`$"DBG Markets";     (enlist "dbgmarkets"));
  (`$"Equal Markets";   (enlist "equalmarkets"));
  (`$"FTM Brokers";     (enlist "ftmbrokers"));
  (`FXCC;               (enlist "fxcc"));
  (`FXOpen;             (enlist "fxopen"));
  (`$"FOREX.com";       (enlist "forex.com"));
  (`Forex4you;          (enlist "forex4you"));
  (`Fyntura;            (enlist "fyntura"));
  (`$"Genial Investimentos"; (enlist "genialinvestimentos"));
  (`$"Handal Semesta";  (enlist "handalsemesta"));
  (`IronFX;             (enlist "ironfx"));
  (`$"JT Markets";      (enlist "jtmarkets"));
  (`$"KVB Futures";     (enlist "kvbfutures"));
  (`$"KVB Prime";       (enlist "kvbprime"));
  (`$"King William Street Fund"; (enlist "kingwilliamstreet"));
  (`M4Markets;          (enlist "m4markets"));
  (`Markets4you;        (enlist "markets4you"));
  (`$"Neo Markets";     (enlist "neomarkets"));
  (`NomoTrade;          (enlist "nomotrade"));
  (`OrbiTrade;          (enlist "orbitrade"));
  (`$"Ox Securities";   ("oxsecurities";"ox securities"));
  (`$"Power Trading";   (enlist "powertrading"));
  (`$"Prime Codex";     (enlist "primecodex"));
  (`$"Purple Trading";  ("purpletrading";"purple trading"));
  (`$"Rockfort Markets"; (enlist "rockfortmarkets"));
  (`$"Sterling Gent Trading"; (enlist "sterlinggent"));
  (`$"Switch Markets";  (enlist "switchmarkets"));
  (`$"TP Trades Group"; (enlist "tptradesgroup"));
  (`TeleTrade;          (enlist "teletrade"));
  (`TradeSmart;         (enlist "tradesmart"));
  (`Tradeview;          (enlist "tradeview"));
  (`$"Trading.com";     (enlist "trading.commarkets"));
  (`Vellouris;          (enlist "vellouris"));
  (`TegasFX;            (enlist "tegasfx"));
  (`$"ACCM International"; (enlist "accmintl"));
  (`ATFX;               (enlist "atfx"));
  (`$"AUS Commercial";  (enlist "auscommercial"));
  (`AIPrime;            (enlist "aiprime"));
  (`$"Amillex Global";  (enlist "amillexglobal"));
  (`$"Anzo Capital";    (enlist "anzocapital"));
  (`$"Aron Markets";    (enlist "aronmarkets"));
  (`$"Assets Global";   (enlist "assetsglobal"));
  (`$"Auric International Markets"; (enlist "auricinternational"));
  (`$"Aurora Explore";  (enlist "auroraexplore"));
  (`$"Aurum Markets";   (enlist "aurummarkets"));
  (`$"Autu Securities"; (enlist "autusecurities"));
  (`$"BAB Markets";     (enlist "babmarkets"));
  (`$"Big Global Markets"; (enlist "bigglobalmarkets"));
  (`$"Blue Guardian";   (enlist "blueguardian"));
  (`$"Bulge Group";     (enlist "bulgegroup"));
  (`$"CFI Financial";   (enlist "cfi"));
  (`$"CG Trade";        (enlist "cgtrade"));
  (`$"CMG Australia";   (enlist "cmgaustralia"));
  (`$"Decode Global";   (enlist "decodeglobal"));
  (`$"Dominion Markets"; (enlist "dominionmarkets"));
  (`$"E8 Markets";      (enlist "e8markets"));
  (`$"Easy Trading Online"; (enlist "easytradingonline"));
  (`EtoMarkets;         (enlist "etomarkets"));
  (`Exbina;             (enlist "exbina"));
  (`$"FIBO Group";      (enlist "fibo"));
  (`ForexIMF;           (enlist "foreximf"));
  (`Fintokei;           (enlist "fintokei"));
  (`$"First Prudential Markets"; (enlist "firstprudential"));
  (`$"Fot Markets";     (enlist "fotmarkets"));
  (`FundedNext;         (enlist "fundednext"));
  (`$"Funded Trading Plus"; (enlist "fundedtradingplus"));
  (`$"Gerchik & Co";    (enlist "gerchik"));
  (`GetLeveraged;       (enlist "getleveraged"));
  (`$"Ginzo Network";   (enlist "ginzonetwork"));
  (`GoatFunded;         (enlist "goatfunded"));
  (`$"Golden River Holding"; (enlist "goldenriver"));
  (`$"Grand Capital";   (enlist "grandcapital"));
  (`$"INGOT Brokers";   (enlist "ingot"));
  (`Investizo;          (enlist "investizo"));
  (`$"JDR Securities";  (enlist "jdrsecurities"));
  (`$"JM Financial";    (enlist "jmfinancial"));
  (`$"KCM Trade";       (enlist "kcmtrade"));
  (`$"Kama Capital";    (enlist "kamacapital"));
  (`$"Karios Markets";  (enlist "kariosmarkets"));
  (`Libertex;           (enlist "libertex"));
  (`$"Lotas Capital";   (enlist "lotascapital"));
  (`MarketsVox;         (enlist "marketsvox"));
  (`MetaQuotes;         (enlist "metaquotes"));
  (`$"Ming Tak International"; (enlist "mingtak"));
  (`Monaxa;             (enlist "monaxa"));
  (`NMarkets;           (enlist "nmarkets"));
  (`$"Neuron Markets";  (enlist "neuronmarkets"));
  (`$"New Era Capital Markets"; (enlist "newera"));
  (`NextTrade;          (enlist "nexttrade"));
  (`NordFX;             ("nord fx";"nordfx"));
  (`OEXN;               (enlist "oexn"));
  (`$"Pusula Yatirim";  (enlist "pusulayatirim"));
  (`$"Performance Ronnaru"; (enlist "performanceronnaru"));
  (`$"Phillip Nova";    (enlist "phillipnova"));
  (`PureMGlobal;        (enlist "puremglobal"));
  (`$"RKX Financial";   (enlist "rkxfinancial"));
  (`$"Rallyville Markets"; (enlist "rallyvillemarkets"));
  (`$"Scandinavian Capital"; (enlist "scandinaviancapital"));
  (`$"StarBridge Capital"; (enlist "starbridgecapital"));
  (`$"Strathos Capital"; (enlist "strathoscapital"));
  (`Strifor;            (enlist "strifor"));
  (`SuperFin;           (enlist "superfin"));
  (`T4Trade;            (enlist "t4trade"));
  (`TopFX;              (enlist "topfx"));
  (`ThePropTrade;       (enlist "theproptrade"));
  (`$"Trade Nation";    (enlist "tradenation"));
  (`$"Trade24/7";       (enlist "tradetwentyfour7"));
  (`Tradehall;          (enlist "tradehall"));
  (`$"Traders Trust";   (enlist "traders trust"));
  (`TradersWay;         (enlist "tradersway"));
  (`Trive;              (enlist "triveeurope"));
  (`$"UEXO Global";     (enlist "uexoglobal"));
  (`Valutrade;          (enlist "valutrade"));
  (`$"WCG Group";       (enlist "wcggroup"));
  (`$"WM Markets";      (enlist "wmmarkets"));
  (`$"XS.com";          (enlist "xsfintech"));
  (`$"XWealth Ventures"; (enlist "xwealthventures"));
  (`$"Zero Markets";    (enlist "zeromarkets"));
  (`ePlanet;            (enlist "eplanet"));
  (`tastyfx;            (enlist "tastyfx"));
  (`AXPM;               (enlist "axpm"));
  (`BCR;                (enlist "bcr"));
  (`$"JFD Group";       (enlist "jfd"));
  (`$"NCE Securities";  (enlist "nce"));
  (`PFD;                (enlist "pfd"));
  (`Rico;               (enlist "rico"));
  (`Vanto;              (enlist "vanto"));
  (`Vebson;             (enlist "vebson"));
  (`Ava;                (enlist "ava"));
  (`Maxco;              (enlist "maxco"));
  (`Treten;             (enlist "treten"));
  (`Levels;             (enlist "levels"));
  (`FXTF;               (enlist "fxtf"));
  (`ADSS;               (enlist "adss"));
  (`$"XS.com";          (enlist "xs"));
  (`IG;                 (enlist "ig")));

//@func  | .brk.broker.tagRawCode
//@param  | code | symbol | sig_mql.broker / sig_myfxbook.broker's raw value (or null)
//@desc
// Structured-code counterpart to .brk.broker.tagName - see .brk.broker.
// rawPatterns. myfxbook's bare "IC" shorthand is handled as an exact
// special case (a loose "*ic*" substring would wrongly swallow "ICE
// Markets"/"ICM Capital", which DO appear in the real data - see
// rawPatterns' header). Null in -> `UNKNOWN, same as an unrecognised code.
//@desc
.brk.broker.tagRawCode:{[code]
  if[null code; :`UNKNOWN];
  s:lower string code;
  if[s~"ic"; :`$"IC Markets"];
  // rawPatterns' entries are bare substrings ("icmarkets", not
  // "*icmarkets*") for readability - `like` needs the wildcards, so wrap
  // them here rather than in the (much larger, easier-to-scan) table.
  hits:{[s;e] $[any s like/: "*",/:(e 1),\:"*"; e 0; `]}[s] each .brk.broker.rawPatterns;
  idx:where not null hits;
  $[0=count idx; `UNKNOWN; hits first idx]};

//@func  | .brk.broker.tag
//@param  | sig | table | `sig`-shaped (signalId, name, ...), optionally with a `rawBroker` column
//@return | table | signalId, brokerTag
//@desc
// Broker canonical per provider: the STRUCTURED `rawBroker` code (see
// .brk.broker.tagRawCode) if `sig` carries one and it resolves, else
// parsed from sig.name (.brk.broker.tagName), else `UNKNOWN. `rawBroker`
// is optional - a `sig` without that column (the legacy single-platform
// default) falls straight to name-parsing exactly as before this existed.
//@desc
.brk.broker.tag:{[sig]
  rb:$[`rawBroker in cols sig; sig`rawBroker; count[sig]#`];
  // resolve each DISTINCT raw code once (hundreds, not one per roster row -
  // the roster is ~19k rows and this runs several times per suite call),
  // and only name-parse the rows the code left `UNKNOWN.
  ur:distinct rb;
  fromCode:`symbol$(ur!.brk.broker.tagRawCode each ur) rb;
  i:where fromCode=`UNKNOWN;
  if[count i; fromCode[i]:.brk.broker.tagName each (sig`name) i];
  ([] signalId:sig`signalId; brokerTag:fromCode)};

//@func  | .brk.broker.priv.join
//@desc
// Internal: 0! a per-signal analytics table and left-join the broker tag,
// filling `UNKNOWN where a provider isn't in sig or didn't parse.
//@desc
.brk.broker.priv.join:{[t;sig]
  update brokerTag:`UNKNOWN^brokerTag from (0!t) lj `signalId xkey .brk.broker.tag sig};

//@func  | .brk.broker.filterTrades
//@param  | trades | table  | raw .brk.src.trade-shaped rows (kind column intact)
//@param  | sig    | table  | `sig`-shaped (signalId, name, ...)
//@param  | tag    | symbol | one of .brk.broker.roster's brokerTag values (or `UNKNOWN);
//                             empty symbol ` = no filter, return trades unchanged
//@desc
// Restricts a raw trade window down to just the providers tagged with one
// broker (see .brk.broker.tag) - the building block for a per-broker view
// of anything downstream that takes a raw trades table, e.g. .brk.rev.
// daily/.dailyByInstrument/.dailyRouted/.dailyIdeal. Takes the RAW window
// (not .brk.executed'd yet) since every .brk.rev.*/.brk.book.* function
// calls .brk.executed itself. Param deliberately NOT named brokerTag - a
// qSQL clause below references the brokerTag COLUMN, and a same-named
// lambda parameter would shadow it (the parameter wins over the column),
// silently turning `where brokerTag=brokerTag` into an always-true no-op.
//@desc
.brk.broker.filterTrades:{[trades;sig;tag]
  if[tag=`; :trades];
  ids:exec signalId from .brk.broker.tag sig where brokerTag=tag;
  select from trades where signalId in ids};

//@func  | .brk.broker.roster
//@param  | sig | table
//@desc
// One row per broker tag: provider count, first/last seen across its
// providers, and the list of provider names.
//@desc
.brk.broker.roster:{[sig]
  s:.brk.broker.priv.join[select signalId, name, firstSeen, lastSeen from sig; sig];
  `nProviders xdesc 0!select nProviders:count i, firstSeen:min firstSeen,
      lastSeen:max lastSeen, providers:name
    by brokerTag from s};

//@func  | .brk.broker.pnl
//@param  | trades | table
//@param  | sig    | table
//@desc
// Per broker tag: the broker-side revenue breakdown (client net P&L,
// B-book PnL, commission & swap revenue, total revenue) summed across
// that broker's providers - .brk.rev.bySignal rolled up a level.
//@desc
.brk.broker.pnl:{[trades;sig]
  r:.brk.broker.priv.join[.brk.rev.bySignal trades; sig];
  `totalRev xdesc 0!select nProviders:count i, nTrades:sum nTrades, totalLots:sum totalLots,
      clientNetProfit:sum clientNetProfit, bBookPnl:sum bBookPnl,
      commissionRev:sum commissionRev, swapRev:sum swapRev, totalRev:sum totalRev
    by brokerTag from r};

//@func  | .brk.broker.perf
//@param  | trades | table
//@param  | sig    | table
//@desc
// Per broker tag: pooled win rate / profit factor / expectancy / net
// P&L across all its providers' trades, plus the average per-provider
// hold time and trades/day.
//@desc
.brk.broker.perf:{[trades;sig]
  p:.brk.broker.priv.join[.brk.perf.bySignal trades; sig];
  r:select nProviders:count i, nTrades:sum nTrades,
      grossWin:sum grossWin, grossLoss:sum grossLoss, netProfit:sum netProfit,
      nWin:sum nWin, totalLots:sum totalLots,
      avgProviderHoldMin:avg avgHoldMin, avgProviderTradesPerDay:avg tradesPerDay
    by brokerTag from p;
  r:update winRatePct:100*nWin%nTrades,
      profitFactor:?[grossLoss<0; grossWin%abs grossLoss; 0n],
      expectancy:netProfit%nTrades from r;
  `netProfit xdesc 0!r};

//@func  | .brk.broker.exec
//@param  | trades | table
//@param  | sig    | table
//@desc
// Per broker tag: pooled order count, executed/cancelled, and cancel
// rate % across its providers - the quote-stuffing lens by broker.
//@desc
.brk.broker.exec:{[trades;sig]
  c:.brk.broker.priv.join[.brk.exec.cancelRates trades; sig];
  `cancelRatePct xdesc 0!select nProviders:count i, nOrders:sum nOrders,
      nExecuted:sum nExecuted, nCancelled:sum nCancelled,
      cancelRatePct:100*(sum nCancelled)%sum nOrders
    by brokerTag from c};

//@func  | .brk.broker.risk
//@param  | trades | table
//@param  | equity | table
//@param  | sig    | table
//@desc
// Per broker tag: worst & average provider max-drawdown (over providers
// with >= alertMinEquityPts samples), average time underwater, average &
// max composite toxicity, and how many of its providers score HIGH+ tox.
//@desc
.brk.broker.risk:{[trades;equity;sig]
  dd:.brk.broker.priv.join[.brk.perf.drawdown equity; sig];
  tx:.brk.broker.priv.join[.brk.tox.score[trades;equity]; sig];
  a:select nProvidersWithCurve:count i, worstMaxDDPct:min maxDDPct,
      avgMaxDDPct:avg maxDDPct, avgUnderwaterPct:avg underwaterSamplePct
    by brokerTag from dd where nPts>=.brk.cfg`alertMinEquityPts;
  b:select avgToxScore:avg toxScore, maxToxScore:max toxScore,
      nHighTox:`long$sum toxScore>=.brk.cfg`toxHigh
    by brokerTag from tx;
  0!a lj b};

//@func  | .brk.broker.routing
//@param  | trades | table
//@param  | equity | table
//@param  | sig    | table
//@desc
// Per broker tag: how .brk.book.recommend's routing calls distribute
// (nRouteA/B/SPLIT), the all-B / all-A / recommended revenue for that
// broker's slice, and the uplift of the recommended split over the
// better extreme.
//@desc
.brk.broker.routing:{[trades;equity;sig]
  r:.brk.broker.priv.join[.brk.book.recommend[trades;equity]; sig];
  x:0!select nProviders:count i,
      nRouteA:`long$sum route=`A, nRouteB:`long$sum route=`B,
      nRouteSplit:`long$sum route=`SPLIT,
      allBBookRev:sum bBookTotalRev, allABookRev:sum aBookRev,
      recommendedRev:sum expectedRev
    by brokerTag from r;
  `recommendedRev xdesc update upliftVsBestExtreme:recommendedRev-allBBookRev|allABookRev from x};

//@func  | .brk.broker.summary
//@param  | trades | table
//@param  | equity | table
//@param  | sig    | table
//@desc
// One consolidated scorecard row per broker tag - the headline figures
// from pnl / perf / exec / risk / routing joined together.
//@desc
.brk.broker.summary:{[trades;equity;sig]
  p:.brk.broker.pnl[trades;sig];
  pf:.brk.broker.perf[trades;sig];
  ex:.brk.broker.exec[trades;sig];
  rk:.brk.broker.risk[trades;equity;sig];
  rt:.brk.broker.routing[trades;equity;sig];
  r:`brokerTag xkey select brokerTag, nProviders, nTrades, totalLots,
      clientNetProfit, totalRev from p;
  r:r lj `brokerTag xkey select brokerTag, winRatePct, profitFactor, expectancy from pf;
  r:r lj `brokerTag xkey select brokerTag, cancelRatePct from ex;
  r:r lj `brokerTag xkey select brokerTag, avgMaxDDPct, avgToxScore, nHighTox from rk;
  r:r lj `brokerTag xkey select brokerTag, nRouteA, nRouteB, nRouteSplit, recommendedRev from rt;
  `totalRev xdesc 0!r};

//--------------------------------------------------------------------
// Client clustering (.brk.cluster.*)
//--------------------------------------------------------------------
// Behavioural segmentation of signal providers ("clients") - trade size,
// time-of-day mix, instrument diversity, hold-time/duration, headline
// profitability, and profitability-by-trade-size - via a from-scratch
// k-means over standardised (z-scored) features. Seeding is a deterministic
// farthest-point traversal (no RNG anywhere in this namespace), so the same
// window always produces the same clusters - a rerun-friendly property the
// usual random-init k-means doesn't have, and consistent with every other
// score in this library being a documented formula, not a fitted model.
// Cluster names are derived, not hand-labelled: each centroid's 2 most
// distinctive (highest |z|) features pick a phrase from
// .brk.cluster.priv.phrase.

//@func  | .brk.cluster.features
//@param  | trades | table | raw `trade` rows
//@desc
// Per-signal behavioural feature vector: avgLots/totalLots (size),
// medHoldMin (duration), nSymbols/symbolHHI/top1Symbol (instrument
// diversity, via .brk.expo.signalConcentration), asianPct/londonPct/nyPct/
// dominantSession (time-of-day mix over 3 equal 8h UTC blocks - a relative
// clustering feature, not a literal FX session definition), winRatePct/
// profitFactor/expectancy/netProfit (headline profitability, via
// .brk.perf.bySignal), and sizeProfitBias - this account's own average
// profit on trades above its own median lot size minus its own trades at or
// below it (positive = wins its big trades more; negative = wins its small
// ones more).
//@desc
.brk.cluster.features:{[trades]
  t:.brk.executed trades;
  if[not count t; :([] signalId:`long$(); nTrades:`long$(); winRatePct:`float$();
    profitFactor:`float$(); expectancy:`float$(); netProfit:`float$(); totalLots:`float$();
    avgHoldMin:`float$(); medHoldMin:`float$(); nSymbols:`long$(); top1Symbol:`symbol$();
    top1SymbolPct:`float$(); symbolHHI:`float$(); asianPct:`float$(); londonPct:`float$();
    nyPct:`float$(); dominantSession:`symbol$(); avgLots:`float$(); smallAvgProfit:`float$();
    largeAvgProfit:`float$(); sizeProfitBias:`float$())];
  allIds:([] signalId:exec asc distinct signalId from t);

  perf:.brk.perf.bySignal trades;
  conc:.brk.expo.signalConcentration trades;

  // time-of-day mix: 3 equal 8h UTC blocks (not literal FX session
  // definitions - just enough resolution to separate an Asia-hours book
  // from a US-hours one for clustering purposes).
  ts:update hr:(`time$openTime) div 3600000 from t;
  ts:update session:?[hr<8;`Asian;?[hr<16;`London;`NewYork]] from ts;
  sess:0!select n:count i by signalId,session from ts;
  tot:`signalId xkey select tot:sum n by signalId from sess;
  sess:update pct:100*n%tot from sess lj tot;
  asianP:select signalId,asianPct:pct from sess where session=`Asian;
  londonP:select signalId,londonPct:pct from sess where session=`London;
  nyP:select signalId,nyPct:pct from sess where session=`NewYork;

  // profitability by trade size: split each provider's own trades at its
  // own median lot size, compare average profit above vs at-or-below it.
  sz:update volMed:med volume by signalId from t;
  sz:update sizeBucket:?[volume<=volMed;`small;`large] from sz;
  szAgg:select avgProfit:avg profit by signalId,sizeBucket from sz;
  smallP:select signalId,smallAvgProfit:avgProfit from 0!szAgg where sizeBucket=`small;
  largeP:select signalId,largeAvgProfit:avgProfit from 0!szAgg where sizeBucket=`large;

  // NB: "t lj a lj b lj c" is NOT left-to-right accumulation - q has no
  // operator precedence, so a chain of infix binary calls groups right-to-
  // left ("t lj (a lj (b lj c))"), which is nonsense for lj (the right arg
  // must already be a keyed table). Fold explicitly instead.
  joins:(
    `signalId xkey select signalId,nTrades,winRatePct,profitFactor,expectancy,netProfit,
        totalLots,avgHoldMin,medHoldMin from perf;
    `signalId xkey select signalId,nSymbols,top1Symbol,top1SymbolPct,symbolHHI from conc;
    `signalId xkey asianP;
    `signalId xkey londonP;
    `signalId xkey nyP;
    `signalId xkey smallP;
    `signalId xkey largeP);
  f:{x lj y}/[allIds;joins];
  f:update nTrades:0^nTrades, totalLots:0^totalLots, asianPct:0^asianPct,
      londonPct:0^londonPct, nyPct:0^nyPct, smallAvgProfit:0^smallAvgProfit,
      largeAvgProfit:0^largeAvgProfit from f;
  update avgLots:?[nTrades>0; totalLots%nTrades; 0n],
      sizeProfitBias:largeAvgProfit-smallAvgProfit,
      dominantSession:?[asianPct>=londonPct; ?[asianPct>=nyPct;`Asian;`NewYork]; ?[londonPct>=nyPct;`London;`NewYork]]
    from f};

//@func  | .brk.cluster.priv.zscore
//@param  | x | float list
//@desc
// Standardise a feature column to z-scores; a constant column (dev=0) maps
// to all-zero rather than dividing by zero.
//@desc
.brk.cluster.priv.zscore:{[x] d:dev x; $[d=0; 0f*x; (x-avg x)%d]};

//@func  | .brk.cluster.priv.dist2
//@param  | Fs | list of float lists | m feature columns, each length n
//@param  | c  | float list | one length-m centroid
//@desc
// Squared Euclidean distance from every one of the n rows to centroid c,
// vectorised across all n at once (no per-row loop).
//@desc
.brk.cluster.priv.dist2:{[Fs;c] sum {(x-y)*(x-y)}'[Fs;c]};

//@func  | .brk.cluster.priv.initCentroids
//@param  | Fs | list of float lists
//@param  | k  | long
//@desc
// Deterministic farthest-point-first seeding: the first centroid is the
// point farthest from the global mean, then each next one is whichever
// remaining point is farthest from its nearest already-chosen centroid. No
// randomness anywhere - the same Fs always seeds (and therefore clusters)
// the same way.
//@desc
.brk.cluster.priv.initCentroids:{[Fs;k]
  mean0:avg each Fs;
  d0:.brk.cluster.priv.dist2[Fs;mean0];
  idxs:enlist d0?max d0;
  i:1;
  while[i<k;
    cs:{x@\:y}[Fs] each idxs;
    Dall:.brk.cluster.priv.dist2[Fs] each cs;
    minD:min each flip Dall;
    minD:@[minD;idxs;:;-1f];
    idxs,:minD?max minD;
    i+:1];
  {x@\:y}[Fs] each idxs};

//@func  | .brk.cluster.priv.kmeans
//@param  | Fs    | list of float lists
//@param  | k     | long | clamped here to [1; count first Fs]
//@param  | iters | long
//@desc
// Lloyd's algorithm from the deterministic seed above, run for a fixed
// iteration count (small k / small n here always converges well inside 25
// passes). An empty cluster keeps its previous centroid rather than
// producing a null. Returns a dict of the final centroids and the length-n
// cluster assignment (0-based, parallel to Fs's rows).
//@desc
.brk.cluster.priv.kmeans:{[Fs;k;iters]
  n:count first Fs;
  k:1|k&n;
  C:.brk.cluster.priv.initCentroids[Fs;k];
  i:0;
  while[i<iters;
    D:.brk.cluster.priv.dist2[Fs] each C;
    assign:{x?min x} each flip D;
    C:{[Fs;assign;old;ci] sel:where assign=ci; $[0=count sel; old ci; avg each Fs@\:sel]}[Fs;assign;C] each til k;
    i+:1];
  D:.brk.cluster.priv.dist2[Fs] each C;
  assign:{x?min x} each flip D;
  `centroids`assign!(C;assign)};

// (feature; sign of z; short descriptive phrase) - .brk.cluster.priv.label
// picks a cluster's 2 most distinctive features and looks each one up here.
.brk.cluster.priv.phrase:([]
  feat:`avgLots`avgLots`medHoldMin`medHoldMin`symbolHHI`symbolHHI`asianPct`londonPct`nyPct`profitFactor`profitFactor`sizeProfitBias`sizeProfitBias;
  sign:1 -1 1 -1 1 -1 1 1 1 1 -1 1 -1;
  phrase:("large size";"small size";"swing/position";"scalper";"single-instrument";"diversified";
    "Asian-session";"London-session";"NY-session";"high profit-factor";"low profit-factor";
    "wins big trades";"wins small trades"));

//@func  | .brk.cluster.priv.label
//@param  | featCols | symbol list | feature columns, in the same order as z
//@param  | z        | float list  | one centroid's standardised feature vector
//@desc
// Human-readable tag from a centroid's 2 most distinctive (highest |z|)
// features, e.g. "large size, scalper". Falls back to "mixed profile" if
// neither top feature has a phrase for that sign (z near 0 either way).
//@desc
.brk.cluster.priv.label:{[featCols;z]
  top:2 sublist idesc abs z;
  phr:{[featCols;z;i]
    f:featCols i; s:`long$signum z i;
    r:exec phrase from .brk.cluster.priv.phrase where feat=f, sign=s;
    $[count r; first r; ""]
  }[featCols;z] each top;
  // phr's items are variable-length char vectors ("" vs "large size") - <>
  // needs matching lengths, so filter on count instead of comparing to "".
  phr:phr where 0<count each phr;
  $[count phr; ", " sv phr; "mixed profile"]};

//@func  | .brk.cluster.run
//@param  | trades    | table
//@param  | k         | long | requested cluster count (UI should restrict to roughly [2;12]; this clamps to [1; nClients])
//@param  | minTrades | long | drop low-activity providers before clustering (noise)
//@desc
// Deterministic k-means client segmentation. Builds .brk.cluster.features,
// z-scores 8 of them (size, duration, symbol concentration, 3-way session
// mix, profit factor, size-profit bias), clusters, then labels each cluster
// from its centroid. Returns `clients` (one row per provider: every raw
// feature + clusterId + label) and `clusters` (one row per cluster: mean
// raw features, provider count, summed net profit/lots, label).
//@desc
.brk.cluster.run:{[trades;k;minTrades]
  f:.brk.cluster.features trades;
  f:select from f where nTrades>=minTrades;
  if[0=count f; :(`clients`clusters)!(f;([] clusterId:`long$(); label:`$()))];

  featCols:`avgLots`medHoldMin`symbolHHI`asianPct`londonPct`nyPct`profitFactor`sizeProfitBias;
  // fill nulls (e.g. profitFactor is 0n for a provider with zero losing
  // trades, medHoldMin/symbolHHI can be 0n for a degenerate few-trade
  // account) before z-scoring - kdb+ float arithmetic propagates nulls, so
  // one null cell would otherwise null out an entire standardised column.
  f:update avgLots:0f^avgLots, medHoldMin:0f^medHoldMin, symbolHHI:0f^symbolHHI,
      asianPct:0f^asianPct, londonPct:0f^londonPct, nyPct:0f^nyPct,
      profitFactor:.brk.clamp[10f^profitFactor;0f;10f], sizeProfitBias:0f^sizeProfitBias
    from f;
  raw:value flip featCols#f;
  Fs:.brk.cluster.priv.zscore each raw;

  k:1|k&count f;
  res:.brk.cluster.priv.kmeans[Fs;k;25];
  labels:.brk.cluster.priv.label[featCols] each res`centroids;

  clients:update clusterId:res`assign from f;
  clients:update label:labels clusterId from clients;

  clusterSummary:0!select nProviders:count i, avgLots:avg avgLots, medHoldMin:avg medHoldMin,
      nSymbols:avg nSymbols, symbolHHI:avg symbolHHI, asianPct:avg asianPct, londonPct:avg londonPct,
      nyPct:avg nyPct, profitFactor:avg profitFactor, sizeProfitBias:avg sizeProfitBias,
      winRatePct:avg winRatePct, netProfit:sum netProfit, totalLots:sum totalLots
    by clusterId from clients;
  clusterSummary:`nProviders xdesc update label:labels clusterId from clusterSummary;
  (`clients`clusters)!(clients;clusterSummary)};

//--------------------------------------------------------------------
// Explicit trader segmentation (.brk.segment.*)
//--------------------------------------------------------------------
// .brk.cluster.run answers "which behavioural archetypes exist" via
// unsupervised k-means over 8 blended, z-scored features - useful, but
// nobody on a risk desk asks "show me cluster 3", they ask "show me the
// high-frequency, large-size Asian-session accounts". .brk.segment.*
// answers THAT question instead: 4 independent, named, human-readable
// axes (not a blend), each a risk desk can reason about and filter on
// directly:
//   activityTier - total trade COUNT this window (how much engagement,
//                  in absolute terms)
//   sizeTier     - average lots PER TRADE (how big a footprint each trade
//                  leaves - independent of how often they trade)
//   freqTier     - trades/day, i.e. PACE (an account can be high-activity
//                  (many trades, long history) but low-frequency (spread
//                  thin over a long window), or the reverse - few trades
//                  so far but firing very fast; activityTier and freqTier
//                  deliberately do not have to agree)
//   sessionTier  - dominant 8h-UTC-block session, straight off
//                  .brk.cluster.features - categorical, not a tier
// The 3 numeric tiers are quartile cuts of THIS WINDOW's own population
// (.brk.pctile), not fixed thresholds - what counts as "high frequency"
// shifts as the book grows, and a hardcoded cutoff would silently stop
// meaning what it used to.

//@func  | .brk.segment.priv.tier
//@param  | x | float vector | the column to bucket (this window's own population)
//@desc
// Quartile-tiers x into Low/Medium/High/VeryHigh off ITS OWN p25/p50/p75
// (nulls -> `Unknown, never silently dropped into a real bucket).
//@desc
.brk.segment.priv.tier:{[x]
  v:x where not null x;
  if[0=count v; :count[x]#`Unknown];
  p25:.brk.pctile[0.25;v]; p50:.brk.pctile[0.5;v]; p75:.brk.pctile[0.75;v];
  `Low`Medium`High`VeryHigh (x>p75)+(x>p50)+(x>p25)};

//@func  | .brk.segment.classify
//@param  | trades | table
//@param  | equity | table
//@desc
// One row per signal: .brk.cluster.features' size/duration/session mix,
// tradesPerDay (from .brk.perf.bySignal, not part of .cluster.features),
// desk economics (.brk.rev.bySignal) and toxicity (.brk.tox.score) joined
// on, then the 4 segmentation columns above computed on top - so every
// grouping can be read next to what it's actually worth/costing the desk,
// not just a headcount.
//@desc
.brk.segment.classify:{[trades;equity]
  f:.brk.cluster.features trades;
  perf:`signalId xkey select signalId,tradesPerDay from .brk.perf.bySignal trades;
  rev:`signalId xkey select signalId,clientNetProfit,totalRev from .brk.rev.bySignal trades;
  tox:`signalId xkey select signalId,toxScore,bucket from .brk.tox.score[trades;equity];
  f:0!((0!f) lj perf) lj rev;
  f:0!f lj tox;
  f:update tradesPerDay:0f^tradesPerDay, clientNetProfit:0f^clientNetProfit,
      totalRev:0f^totalRev, toxScore:0f^toxScore, bucket:`LOW^bucket from f;
  update
    activityTier:.brk.segment.priv.tier nTrades,
    sizeTier:.brk.segment.priv.tier avgLots,
    freqTier:.brk.segment.priv.tier tradesPerDay,
    sessionTier:dominantSession
  from f};

//@func  | .brk.segment.summary
//@param  | classified | table  | .brk.segment.classify's output
//@param  | dim        | symbol | `activityTier`sizeTier`freqTier`sessionTier
//@desc
// One row per bucket of the chosen dimension: population, trading stats,
// and desk economics - "42 accounts, 1.2M lots, $340k desk revenue, avg
// toxicity 0.31", not just a headcount. `dim` is spliced in already-
// resolved (see [[q_kdb_gotchas]] on functional-select where-phrases) -
// this is the group-by-existing-column idiom, not a where-phrase, so
// there's no local-variable-shadowing hazard here, but the habit of
// resolving a local to a concrete value before handing it to `?` is kept
// anyway.
//@desc
.brk.segment.summary:{[classified;dim]
  r:0!?[classified;();(enlist dim)!enlist dim;
    `nProviders`nTrades`totalLots`avgLots`avgHoldMin`tradesPerDay`winRatePct`clientNetProfit`totalRev`toxScore!
      ((count;`i);(sum;`nTrades);(sum;`totalLots);(avg;`avgLots);(avg;`avgHoldMin);(avg;`tradesPerDay);
       (avg;`winRatePct);(sum;`clientNetProfit);(sum;`totalRev);(avg;`toxScore))];
  `nProviders xdesc r};

//--------------------------------------------------------------------
// Per-currency / per-symbol analysis (.brk.ccy.*)
//--------------------------------------------------------------------
// Every other page in this file slices by ACCOUNT (a signal provider) or
// by BROKER (.brk.broker.tag). This is the missing third axis: pick ONE
// symbol (EURUSD, XAUUSD, ...) and see how it trades across every account
// and every underlying brokerage at once - behavioural mix (hold time,
// size), who trades it (brokerage breakdown), and how much of the window
// it's actually been active in (daily trend, first/last seen).

//@func  | .brk.ccy.symbols
//@param  | trades | table | raw `trade` rows
//@desc
// One row per traded symbol this window - the dropdown's own population,
// sorted by activity (nTrades desc) so the most-traded pairs sort first.
//@desc
.brk.ccy.symbols:{[trades]
  t:.brk.executed trades;
  if[not count t;:([] symbol:`symbol$(); nTrades:`long$(); nProviders:`long$(); totalLots:`float$())];
  `nTrades xdesc 0!select nTrades:count i, nProviders:count distinct signalId, totalLots:sum volume
    by symbol from t};

//@func  | .brk.ccy.priv.holdBucket
//@param  | m | float | hold time in minutes
//@desc
// Named hold-time band - the same <=5min scalp line .brk.cfg`scalpMaxHoldMin
// uses elsewhere, extended to a full spread of bands for a histogram.
//@desc
.brk.ccy.priv.holdBucket:{[m]
  $[null m;`Unknown; m<=5;`$"<=5m"; m<=30;`$"5-30m"; m<=120;`$"30m-2h"; m<=1440;`$"2-24h"; `$">24h"]};

//@func  | .brk.ccy.priv.sizeBucket
//@param  | lots | float | trade volume in lots
//@desc
// Named lot-size band using real FX trading vocabulary (a "standard lot"
// is 100k units of base currency, "mini" 10k, "micro" 1k) rather than an
// abstract quartile (contrast .brk.segment.priv.tier) - a lot size already
// means something concrete to a trader or broker, no need to relativise it.
//@desc
.brk.ccy.priv.sizeBucket:{[lots]
  $[null lots;`Unknown; lots<0.1;`Micro; lots<1;`Mini; lots<5;`Standard; lots<20;`Large; `Whale]};

//@func  | .brk.ccy.profile
//@param  | trades | table  | raw `trade` rows
//@param  | ccy    | symbol | e.g. `EURUSD - NOT named `symbol` (would
//                             shadow the `symbol` COLUMN referenced in
//                             this function's own `where symbol=ccy`,
//                             see [[q_kdb_gotchas]]) and NOT named `sym`
//                             EITHER: `sym` is kdb+'s own reserved global
//                             for a partitioned HDB's on-disk symbol
//                             enumeration domain - a local parameter of
//                             that exact name shadows it, and every
//                             `symbol=ccy` comparison below then fails
//                             trying to resolve the (enumerated) `symbol`
//                             column against the wrong, shadowed `sym` -
//                             a distinct trap from the ordinary shadowing
//                             one above, and specific to partitioned data.
//@desc
// One consolidated profile for a single symbol, across every account and
// broker that traded it this window:
//   headline   - nProviders/nTrades/totalLots/avg&medLots/avg&medHoldMin/
//                winRatePct/profitFactor/expectancy/clientNetProfit/
//                bBookPnl/commissionRev/swapRev/totalRev/revPerLot/
//                buyPct (directional bias)/firstDate/lastDate/spanDays
//                (spanDays = how much of the window this symbol actually
//                HAS data for - "duration available", not the requested
//                window length)
//   holdDist   - named hold-time bands: nTrades/pct/totalLots per band
//   sizeDist   - named lot-size bands: nTrades/pct/totalLots per band
//   sessionMix - Asian/London/NewYork % of this symbol's OWN trade count
//   daily      - nTrades/totalLots/netProfit per calendar date - when
//                this symbol was actually active, not just that it was
//                at some point in the window
//@desc
.brk.ccy.profile:{[trades;ccy]
  t:.brk.executed trades;
  t:select from t where symbol=ccy;
  if[not count t; :`headline`holdDist`sizeDist`sessionMix`daily!(
    1#([] symbol:enlist ccy; nProviders:0; nTrades:0; totalLots:0f; avgLots:0n; medLots:0n;
        avgHoldMin:0n; medHoldMin:0n; winRatePct:0n; profitFactor:0n; expectancy:0n;
        clientNetProfit:0f; bBookPnl:0f; commissionRev:0f; swapRev:0f; totalRev:0f;
        revPerLot:0n; buyPct:0n; firstDate:0Nd; lastDate:0Nd; spanDays:0);
    ([] band:`$(); nTrades:`long$(); pct:`float$(); totalLots:`float$());
    ([] band:`$(); nTrades:`long$(); pct:`float$(); totalLots:`float$());
    ([] session:`$(); nTrades:`long$(); pct:`float$());
    ([] date:`date$(); nTrades:`long$(); totalLots:`float$(); netProfit:`float$()))];
  t:update holdMin:.brk.holdMin t from t;
  n:count t;

  h:select nProviders:count distinct signalId, nTrades:count i, totalLots:sum volume,
      avgLots:avg volume, medLots:.brk.pctile[0.5;volume],
      avgHoldMin:avg holdMin, medHoldMin:.brk.pctile[0.5;holdMin],
      winRatePct:100*(sum profit>0)%count i,
      grossWin:sum profit*profit>0, grossLoss:sum profit*profit<0,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap,
      buyPct:100*(sum action=`buy)%count i,
      firstDate:`date$min openTime, lastDate:`date$max closeTime
    from t;
  h:update profitFactor:?[grossLoss<0; grossWin%abs grossLoss; 0n],
      expectancy:clientNetProfit%nTrades,
      totalRev:bBookPnl+commissionRev+swapRev,
      spanDays:1+`long$(lastDate-firstDate)
    from h;
  h:update revPerLot:?[totalLots>0; totalRev%totalLots; 0n] from h;
  h:0!update symbol:ccy from h;

  hd:update band:.brk.ccy.priv.holdBucket each holdMin from t;
  holdDist:0!select nTrades:count i, totalLots:sum volume by band from hd;
  holdDist:0!update pct:100*nTrades%n from holdDist;

  sd:update band:.brk.ccy.priv.sizeBucket each volume from t;
  sizeDist:0!select nTrades:count i, totalLots:sum volume by band from sd;
  sizeDist:0!update pct:100*nTrades%n from sizeDist;

  ts:update hr:(`time$openTime) div 3600000 from t;
  ts:update session:?[hr<8;`Asian;?[hr<16;`London;`NewYork]] from ts;
  sessionMix:0!select nTrades:count i by session from ts;
  sessionMix:0!update pct:100*nTrades%n from sessionMix;

  daily:`date xasc 0!select nTrades:count i, totalLots:sum volume, netProfit:sum profit by date from t;

  `headline`holdDist`sizeDist`sessionMix`daily!(h;holdDist;sizeDist;sessionMix;daily)};

//@func  | .brk.ccy.brokerBreakdown
//@param  | trades | table
//@param  | sig    | table
//@param  | ccy    | symbol | see .brk.ccy.profile's header - not `symbol`
//                             (shadows the column) or `sym` (kdb+'s own
//                             reserved partitioned-HDB enum-domain name)
//@desc
// Which underlying brokerages trade this symbol, and how much of the
// symbol's economics comes from each - .brk.broker.tag joined onto just
// this symbol's executed trades (contrast .brk.broker.pnl, which does the
// same join over the WHOLE book, every symbol at once).
//@desc
.brk.ccy.brokerBreakdown:{[trades;sig;ccy]
  t:.brk.executed trades;
  t:select from t where symbol=ccy;
  if[not count t;:([] brokerTag:`symbol$(); nProviders:`long$(); nTrades:`long$(); totalLots:`float$();
    clientNetProfit:`float$(); bBookPnl:`float$(); commissionRev:`float$(); swapRev:`float$(); totalRev:`float$())];
  bt:update brokerTag:`UNKNOWN^brokerTag from (0!t) lj `signalId xkey .brk.broker.tag sig;
  r:0!select nProviders:count distinct signalId, nTrades:count i, totalLots:sum volume,
      clientNetProfit:sum profit, bBookPnl:neg sum profit,
      commissionRev:neg sum commission, swapRev:neg sum swap
    by brokerTag from bt;
  `totalRev xdesc update totalRev:bBookPnl+commissionRev+swapRev from r};

//--------------------------------------------------------------------
// Speculative Sentiment Index (.brk.ssi.*)
//--------------------------------------------------------------------
// A real SSI (FXCM/myfxbook-style) is computed from a LIVE snapshot of
// currently-open positions - how much long vs short exposure is open
// RIGHT NOW. This archive doesn't have that: it's a trade-HISTORY
// record, not a live position feed - checked directly, every real
// buy/sell row already carries a closeTime; only `balance ledger rows
// (deposit/withdrawal) and a handful of malformed blank-action rows
// ever have a null closeTime, so "null closeTime" is NOT a usable
// "still open" flag here. The honest proxy computed below instead:
// recent position-OPENING direction - of everything opened in the
// window, what share was long vs short, by VOLUME (the standard SSI
// convention - a 100-lot position moves the number more than a 0.01-lot
// one does) and by trade count side by side, so both are visible rather
// than silently picking one. Not a live snapshot; a recent-flow proxy -
// the frontend says so.

//@func  | .brk.ssi.bySymbol
//@param | trades  | table
//@param | symbols | symbol vector | which symbols to include, in the
//                                   order results should come back in
//                                   (e.g. the top N from .brk.ccy.symbols)
//@desc
// One row per requested symbol, in the given order: buy/sell split by
// volume and by trade count, plus the raw lots/counts behind each %.
// A requested symbol with zero buy/sell activity in the window still
// gets a row (all zeros/nulls), so the caller's symbol list and the
// result list always line up 1:1.
//@desc
.brk.ssi.bySymbol:{[trades;symbols]
  ord:([] symbol:symbols; ord:til count symbols);
  t:.brk.executed trades;
  t:select from t where action in `buy`sell, symbol in symbols;
  r:0!select nTrades:count i, totalLots:sum volume, nProviders:count distinct signalId,
      buyLots:sum volume*action=`buy, sellLots:sum volume*action=`sell,
      buyN:sum action=`buy, sellN:sum action=`sell
    by symbol from t;
  full:ord lj `symbol xkey r;
  full:update nTrades:0^nTrades, totalLots:0^totalLots, nProviders:0^nProviders,
      buyLots:0^buyLots, sellLots:0^sellLots, buyN:0^buyN, sellN:0^sellN
    from full;
  full:update buyPctVol:?[totalLots>0; 100*buyLots%totalLots; 0n],
      sellPctVol:?[totalLots>0; 100*sellLots%totalLots; 0n],
      buyPctCount:?[nTrades>0; 100*buyN%nTrades; 0n],
      sellPctCount:?[nTrades>0; 100*sellN%nTrades; 0n]
    from full;
  `ord xasc full};

//@func  | .brk.ssi.byBroker
//@param | trades | table
//@param | sig    | table
//@param | ccy    | symbol | NOT named `symbol`/`sym` - see .brk.ccy.profile's
//                            header for both reasons why
//@desc
// One symbol's buy/sell split broken out by underlying brokerage
// (.brk.broker.tag) instead of pooled across all of them - the
// per-broker sentiment view (mirrors .brk.ccy.brokerBreakdown's join
// pattern, just against buy/sell shares instead of revenue).
//@desc
.brk.ssi.byBroker:{[trades;sig;ccy]
  t:.brk.executed trades;
  t:select from t where action in `buy`sell, symbol=ccy;
  if[not count t;:([] brokerTag:`symbol$(); nTrades:`long$(); totalLots:`float$();
    nProviders:`long$(); buyPctVol:`float$(); sellPctVol:`float$();
    buyPctCount:`float$(); sellPctCount:`float$())];
  bt:update brokerTag:`UNKNOWN^brokerTag from (0!t) lj `signalId xkey .brk.broker.tag sig;
  r:0!select nTrades:count i, totalLots:sum volume, nProviders:count distinct signalId,
      buyLots:sum volume*action=`buy, sellLots:sum volume*action=`sell,
      buyN:sum action=`buy, sellN:sum action=`sell
    by brokerTag from bt;
  r:update buyPctVol:?[totalLots>0; 100*buyLots%totalLots; 0n],
      sellPctVol:?[totalLots>0; 100*sellLots%totalLots; 0n],
      buyPctCount:?[nTrades>0; 100*buyN%nTrades; 0n],
      sellPctCount:?[nTrades>0; 100*sellN%nTrades; 0n]
    from r;
  `nTrades xdesc r};

//--------------------------------------------------------------------
// Predicted Risk Score - cold-start ML classifier (.brk.ml.*)
//--------------------------------------------------------------------
// Productionizes the classifier prototyped in openq-notebook/Untitled.ipynb:
// given only a provider's first `earlyDays` of trading, predict the
// probability their behaviour eventually crosses .brk.tox.score's HIGH/
// EXTREME bucket - a genuine walk-forward, out-of-time-validated leading
// indicator, not a restatement of the deterministic score. The model
// (logistic regression on standardized features, trained offline against
// retail_hdb - see .brk.ml.trainingDataset and brokertech_dashboard.md
// for the validation methodology/numbers) is reimplemented here as a
// plain weighted sum + sigmoid, so live scoring needs no python process.

//@func  | .brk.ml.priv.slope
//@param | v | float list | a signal's netPnl, already ordered by openTime
//@desc
// OLS slope of the CUMULATIVE sum of v against trade index (0,1,2,...) -
// is this account's running P&L trending up or down over its own early
// trades. 0 for fewer than 2 points.
//@desc
.brk.ml.priv.slope:{[v]
  c:sums v; n:count c;
  if[n<2; :0f];
  xi:til n; xm:avg xi; ym:avg c; d:xi-xm; s:sum d*d;
  $[s=0; 0f; (sum d*c-ym)%s]};

//@func  | .brk.ml.priv.windowFeatures
//@param | e | table | executed trade rows (any window - early or full)
//@desc
// One row per signalId: the same raw ingredients .brk.tox.score computes
// (scalp/martingale/one-sided/burst shares) plus size/duration/trend
// stats, scoped to whatever slice of trades is passed in. Shared by the
// offline training-set builder and the live scorer, so a live score is
// always computed the exact same way the model was trained.
//@desc
.brk.ml.priv.windowFeatures:{[e]
  if[not count e; :([] signalId:`long$(); nTrades:`long$(); winRatePct:`float$();
    avgPnl:`float$(); pnlStd:`float$(); avgLots:`float$(); lotsStd:`float$();
    avgHoldMin:`float$(); medHoldMin:`float$(); sub5MinPct:`float$(); buyShare:`float$();
    oneSidedRaw:`float$(); nSymbols:`long$(); tradesPerDay:`float$();
    martingaleRaw:`float$(); burstRaw:`float$(); cumPnlSlope:`float$())];
  e:update netPnl:profit+(0^commission)+0^swap, holdMin:.brk.holdMin e from e;
  ord:`signalId`openTime xasc e;
  ord:update pv:prev volume, pp:prev profit, gapMin:(`long$(openTime-prev openTime))%6e10 by signalId from ord;
  mg0:update vr:volume%pv, lb:pp<0 from select from ord where pv>0;
  mg:select afterLoss:avg vr where lb, afterWin:avg vr where not lb by signalId from mg0;
  mg:update afterLoss:0^afterLoss, afterWin:1^afterWin from mg;
  mg:update martingaleRaw:.brk.clamp[(afterLoss-afterWin)%.brk.cfg`mgScale;0f;1f] from mg;
  bu:select burstRaw:(sum (gapMin>=0) and gapMin<.brk.cfg`burstGapMin)%count i by signalId from ord;
  g:select netPnl by signalId from ord;
  g:update cumPnlSlope:.brk.ml.priv.slope each netPnl from g;
  r:select nTrades:count i,
      winRatePct:100*(sum profit>0)%count i,
      avgPnl:avg netPnl, pnlStd:dev netPnl,
      avgLots:avg volume, lotsStd:dev volume,
      avgHoldMin:avg holdMin, medHoldMin:.brk.pctile[0.5;holdMin],
      sub5MinPct:100*(sum holdMin<=.brk.cfg`scalpMaxHoldMin)%count i,
      buyShare:(sum action=`buy)%count i,
      nSymbols:count distinct symbol,
      spanDays:0.001+(`long$(max[openTime]-min openTime))%864e11
    by signalId from e;
  r:update oneSidedRaw:.brk.clamp[abs (2*buyShare)-1;0f;1f], tradesPerDay:nTrades%spanDays from r;
  r:0!r;
  r:r lj `signalId xkey select signalId,martingaleRaw from mg;
  r:r lj `signalId xkey select signalId,burstRaw from bu;
  r:r lj `signalId xkey 0!select signalId,cumPnlSlope from g;
  update martingaleRaw:0^martingaleRaw, burstRaw:0^burstRaw, cumPnlSlope:0^cumPnlSlope,
      pnlStd:0^pnlStd, lotsStd:0^lotsStd
    from r};

//@func  | .brk.ml.trainingDataset
//@param | sDate      | date  | pull window start
//@param | eDate      | date  | pull window end
//@param | cohortEnd  | timestamp | only providers whose TRUE first trade is before this
//@param | earlyDays  | long  | length of the cold-start feature window
//@param | labelDays  | long  | length of the outcome window right after it
//@param | minEarly   | long  | min trades in the early window to trust the features
//@param | minLabel   | long  | min trades in the label window to trust the outcome
//@desc
// One row per eligible signal: cold-start features from their first
// `earlyDays` of trading, the deterministic .brk.tox.score computed on
// that SAME early slice (`earlyToxScore`/`earlyBucket` - what the rule
// itself would already say at that point), and the ground-truth outcome -
// .brk.tox.score computed on the following `labelDays` (`futureToxScore`/
// `futureBucket`/`label`). `.brk.src.firstTradeDates` (not .brk.src.trade)
// finds each signal's true first trade so an account merely resuming
// activity inside [sDate;eDate] is never mistaken for a brand-new one.
// This is the offline table pulled into python to fit/validate the model
// - not called by the live dashboard.
//@desc
.brk.ml.trainingDataset:{[sDate;eDate;cohortEnd;earlyDays;labelDays;minEarly;minLabel]
  ft:select from .brk.src.firstTradeDates[sDate;eDate] where firstTrade<cohortEnd;
  ids:exec signalId from ft;
  ftk:`signalId xkey ft;
  trades:select from .brk.src.trade[sDate;eDate] where signalId in ids;
  equity:select from .brk.src.equity[sDate;eDate] where signalId in ids;
  t:.brk.executed trades;
  t:t lj ftk;
  t:update earlyEnd:firstTrade+earlyDays*1D, labelEnd:firstTrade+(earlyDays+labelDays)*1D from t;
  eqj:equity lj ftk;
  eqj:update earlyEnd:firstTrade+earlyDays*1D, labelEnd:firstTrade+(earlyDays+labelDays)*1D from eqj;
  early:select from t where openTime within (firstTrade;earlyEnd-1);
  late:select from t where openTime within (earlyEnd;labelEnd-1);
  earlyEq:select from eqj where ts within (firstTrade;earlyEnd-1);
  lateEq:select from eqj where ts within (earlyEnd;labelEnd-1);
  ef:.brk.ml.priv.windowFeatures early;
  ef:select from ef where nTrades>=minEarly;
  earlyTox:select signalId,earlyToxScore:toxScore,earlyBucket:bucket from .brk.tox.score[early;earlyEq];
  lateTox:.brk.tox.score[late;lateEq];
  lateTox:select signalId,labelNTrades:nTrades,futureToxScore:toxScore,futureBucket:bucket
    from lateTox where nTrades>=minLabel;
  d:ef lj `signalId xkey earlyTox;
  d:d lj `signalId xkey lateTox;
  d:d lj ftk;
  d:select from d where not null futureBucket;
  // "high-risk" = crosses .brk.cfg's own toxMed cut (MEDIUM/HIGH/EXTREME) -
  // the rule's OWN definition of "worth a risk desk's attention", not an
  // arbitrary quantile. HIGH/EXTREME alone is real but too rare in this
  // book (~0.3% of accounts) for a meaningful held-out evaluation; MEDIUM+
  // runs close to 7% and is still exactly what the rule itself considers
  // elevated risk - see brokertech_dashboard.md for the base-rate check
  // that led to this choice.
  update label:`long$futureBucket in `MEDIUM`HIGH`EXTREME from d};

//@func | .brk.ml.priv.MODEL
//@desc
// Trained logistic-regression weights on z-scored features - `mean`/`std`
// standardize a raw feature, `coef` (fit on the standardized value) then
// doubles directly as a feature-importance ranking. See .brk.ml.importance
// and brokertech_dashboard.md for the real training run this came from.
//@desc
// Trained 2026-09-14 on 811 accounts (retail_hdb, first-trade cohorts
// 2021-09-03..2025-05-30, earlyDays=30, labelDays=150) - logistic
// regression, class_weight=balanced, standardized features. See
// brokertech_dashboard.md for the full walk-forward validation run this
// came from (train_risk_classifier.py in openq-notebook/).
.brk.ml.priv.MODEL:`intercept`coef`mean`std!(-0.677128;`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(-0.004169;0.254586;0.434175;0.024642;0.671581;-0.578296;0.669359;-1.309883;0.664757;0.145054;0.471298;-0.271158;0.105814;0.506623;0.356127;0.425870);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(170.871763;67.571271;-176.960144;561.013249;77.531993;71.722689;5015.018461;2603.350185;9.845229;0.522860;0.267158;5.750925;39.500865;0.151901;0.145585;-105.617678);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(406.300977;18.969105;6091.322452;8892.203820;1113.795011;1018.480391;21574.367085;23262.723987;16.691008;0.186798;0.265123;5.805275;669.888288;0.295481;0.180699;4427.319987));

//@func | .brk.ml.priv.WARN_CUT
//@desc
// mlProb threshold marking the model's own top-decile risk band in the
// training data (see brokertech_dashboard.md) - used by .brk.ml.watchlist
// to flag "the model already has this account in its riskiest 10%, and
// the rule hasn't caught up yet."
//@desc
.brk.ml.priv.WARN_CUT:0.745649;

//@func  | .brk.ml.score
//@param | feat | table | signalId + the raw feature columns .brk.ml.priv.windowFeatures produces
//@desc
// Applies .brk.ml.priv.MODEL natively: z-score each feature, weighted sum,
// sigmoid. Returns signalId + mlProb (0..1).
//@desc
.brk.ml.score:{[feat]
  m:.brk.ml.priv.MODEL;
  fs:key m`coef;
  z:m[`intercept]+sum {[m;feat;f] m[`coef;f]*(feat[f]-m[`mean;f])%m[`std;f]}[m;feat] each fs;
  ([] signalId:feat`signalId; mlProb:1%1+exp neg z)};

//@func  | .brk.ml.predict
//@param | trades | table
//@desc
// Live cold-start score for every CURRENTLY active provider in `trades`,
// using the exact same window-feature pipeline training used (just fed
// the caller's live window instead of a historical early slice). Requires
// .brk.cfg's alertMinTrades - the same "enough data to trust it" bar the
// alerting logic already uses - before a signal gets scored at all.
//@desc
.brk.ml.predict:{[trades]
  e:.brk.executed trades;
  feat:.brk.ml.priv.windowFeatures e;
  feat:select from feat where nTrades>=.brk.cfg`alertMinTrades;
  .brk.ml.score feat};

//@func  | .brk.ml.importance
//@desc
// Feature-importance panel: .brk.ml.priv.MODEL's coefficients (fit on
// standardized features, so already directly comparable) ranked by
// magnitude, with sign (positive = pushes the risk probability up).
//@desc
.brk.ml.importance:{[]
  m:.brk.ml.priv.MODEL;
  fs:key m`coef;
  t:([] feature:fs; coef:m[`coef] fs);
  `absCoef xdesc update absCoef:abs coef from t};

//@func  | .brk.ml.watchlist
//@param | trades | table
//@param | equity | table
//@desc
// Per provider: predicted risk probability (mlProb) alongside the CURRENT
// deterministic .brk.tox.score/bucket, plus `aheadOfRule` (mlProb minus
// the rule's own 0..1 score) and `earlyWarning` (mlProb already at/above
// .brk.cfg's toxHigh cut while the rule itself still reads LOW/MEDIUM) -
// the ranked list of accounts the model is catching before the rule does.
//@desc
.brk.ml.watchlist:{[trades;equity]
  ml:.brk.ml.predict trades;
  tox:select signalId,toxScore,bucket from .brk.tox.score[trades;equity];
  r:ml lj `signalId xkey tox;
  r:update toxScore:0^toxScore, bucket:`UNKNOWN^bucket from r;
  r:update aheadOfRule:mlProb-toxScore,
      earlyWarning:(mlProb>=.brk.ml.priv.WARN_CUT) and bucket in `LOW`UNKNOWN
    from r;
  `earlyWarning`mlProb xdesc 0!r};

//@func | .brk.ml.priv.VALIDATION
//@desc
// Headline stats from the offline walk-forward validation: 10 rolling
// out-of-time folds (train = accounts that started before a chronological
// cutoff, test = accounts that started after it - cutoff walked forward
// through 10 quantiles of the cohort's own first-trade dates), each
// scoring precision@decile vs that fold's own base rate. Real numbers
// from the 2026-09-14 training run - see brokertech_dashboard.md and
// openq-notebook/train_risk_classifier.py. Populated after training; not
// recomputed live.
//@desc
.brk.ml.priv.VALIDATION:`nFolds`meanAuc`stdAuc`meanPrecisionAtDecile`stdPrecisionAtDecile`meanBaseRate`lift`nAccounts`gbtAuc`logitAucSameFold`earlyDays`labelDays!
  (10;0.749298;0.034741;0.218857;0.057535;0.073085;2.994570;811;0.788636;0.722727;30;150);

//@func  | .brk.ml.validation
//@desc  | The training-time validation summary above, for the UI's stat tiles.
//@desc
.brk.ml.validation:{[] .brk.ml.priv.VALIDATION};

//====================================================================
// .brk.vfdt.* - Adaptive Toxicity Classifier (Predicted Risk Score's
// second, complementary model): a VFDT / Hoeffding Tree, trained
// INCREMENTALLY one account at a time in true chronological order
// (by firstTrade) rather than .brk.ml's single batch fit. Same feature
// pipeline and cold-start task as .brk.ml (.brk.ml.priv.windowFeatures,
// same 30-day-early/150-day-label definition, same MEDIUM+ label), so
// the two models are directly comparable - the point of shipping both
// isn't "which one wins", it's contrasting a global batch fit against
// a classifier that never needs a retrain pipeline and could keep
// learning forever as new accounts arrive.
//
// Trained 2026-09-17 on 1203 accounts (retail_hdb, full history,
// river's HoeffdingTreeClassifier, grace_period=25, delta=0.01,
// split_criterion=hellinger - see openq-notebook/train_vfdt_classifier.py
// for why: this label is ~9.6% positive, and the default info-gain
// criterion never grew past 2 splits / scored ~0.49 AUC (no better than
// random) at these same settings - Hellinger-distance splitting
// (Cieslak & Chawla 2008) is the standard fix for exactly this kind of
// skew and got the tree to 8 splits / ~0.60 AUC. Evaluated
// PREQUENTIALLY (predict-then-learn on every account, in order - the
// only honest way to score a streaming model, since a real deployment
// never gets to peek at a shuffled test fold): 87.7% running accuracy,
// 0.60 running AUC, both still climbing at the end of the stream (see
// .brk.vfdt.curve) - real learning, not yet converged. Deliberately
// below .brk.ml's batch AUC of 0.75: a greedy top-down tree finds one
// threshold at a time and never revisits it, while the logistic
// regression combines all 16 globally-standardized features' smooth
// contributions at once - an honest, expected gap between the two
// paradigms, not a bug in either.
//====================================================================
.brk.info.vfdt.loaded:0b;

//@func | .brk.vfdt.priv.classify1
//@param | feat | dict | one row of .brk.ml.priv.windowFeatures's output
//@desc
// AUTO-GENERATED from the fitted HoeffdingTreeClassifier - a direct
// translation of its splits/leaves into nested $[...]. Do not hand-edit;
// retrain via train_vfdt_classifier.py and paste the regenerated body in.
// Returns this leaf's P(eventually MEDIUM+ toxic).
//@desc
.brk.vfdt.priv.classify1:{[feat]
  $[(feat`lotsStd) <= 48.863264;
    $[(feat`sub5MinPct) <= 36.363636;
      $[(feat`sub5MinPct) <= 15.856236;
        $[(feat`avgHoldMin) <= 26265.381167;
          $[(feat`lotsStd) <= 0.276846;
            $[(feat`martingaleRaw) <= 0.363636;
              $[(feat`pnlStd) <= 2051.409230;
                0.015670f;
                0.971513f];
              $[(feat`burstRaw) <= 0.026738;
                0.397442f;
                0.018815f]];
            0.224519f];
          0.238149f];
        0.176763f];
      0.276122f];
    0.320293f]
 };

//@func  | .brk.vfdt.score
//@param | feat | table | signalId + the raw feature columns .brk.ml.priv.windowFeatures produces
//@desc
// Applies .brk.vfdt.priv.classify1 row by row (a tree has no closed-form
// vectorization the way the LR's weighted sum does - each row walks its
// own path). Returns signalId + vfdtProb (0..1).
//@desc
.brk.vfdt.score:{[feat]
  ([] signalId:feat`signalId; vfdtProb:.brk.vfdt.priv.classify1 each feat)};

//@func  | .brk.vfdt.predict
//@param | trades | table
//@desc
// Live score for every currently active provider in `trades`, same
// window-feature pipeline and alertMinTrades gate as .brk.ml.predict.
//@desc
.brk.vfdt.predict:{[trades]
  e:.brk.executed trades;
  feat:.brk.ml.priv.windowFeatures e;
  feat:select from feat where nTrades>=.brk.cfg`alertMinTrades;
  .brk.vfdt.score feat};

//@func | .brk.vfdt.priv.WARN_CUT
//@desc
// vfdtProb threshold marking the training-time top-decile band (see
// train_vfdt_classifier.py's prequential run) - same "already in the
// model's riskiest 10%" idea as .brk.ml.priv.WARN_CUT, own cut since the
// two models score on different scales.
//@desc
.brk.vfdt.priv.WARN_CUT:0.286377;

//@func  | .brk.vfdt.watchlist
//@param | trades | table
//@param | equity | table
//@desc
// Same shape as .brk.ml.watchlist: vfdtProb next to the current
// deterministic .brk.tox.score/bucket, `aheadOfRule` and `earlyWarning`.
//@desc
.brk.vfdt.watchlist:{[trades;equity]
  ml:.brk.vfdt.predict trades;
  tox:select signalId,toxScore,bucket from .brk.tox.score[trades;equity];
  r:ml lj `signalId xkey tox;
  r:update toxScore:0^toxScore, bucket:`UNKNOWN^bucket from r;
  r:update aheadOfRule:vfdtProb-toxScore,
      earlyWarning:(vfdtProb>=.brk.vfdt.priv.WARN_CUT) and bucket in `LOW`UNKNOWN
    from r;
  `earlyWarning`vfdtProb xdesc 0!r};

//@func | .brk.vfdt.priv.TREE_STATS
//@desc
// Structure of the fitted tree (see brokerTech.q header above) - depth,
// node/branch/leaf counts, and how many times each feature was chosen as
// a split (a tree's own natural feature-importance measure, unlike the
// LR's coefficients).
//@desc
.brk.vfdt.priv.TREE_STATS:`depth`nNodes`nBranches`nLeaves`splitUsage!
  (7;17;8;9;([] feature:`lotsStd`sub5MinPct`avgHoldMin`martingaleRaw`pnlStd`burstRaw; nSplits:2 2 1 1 1 1));

//@func  | .brk.vfdt.treeStats
//@desc  | The fitted tree's structure summary above, for the UI's tree panel.
//@desc
.brk.vfdt.treeStats:{[] .brk.vfdt.priv.TREE_STATS};

//@func  | .brk.vfdt.importance
//@desc
// Split-usage ranking, in the same feature/coef-ish shape .brk.ml.importance
// uses so the UI can reuse one bar-panel layout for both.
//@desc
.brk.vfdt.importance:{[]
  `nSplits xdesc .brk.vfdt.priv.TREE_STATS`splitUsage};

//@func | .brk.vfdt.priv.CURVE
//@desc
// The prequential (predict-then-learn) accuracy/AUC curve from training,
// sampled every 25 accounts in chronological order - the real signature
// plot of an incremental classifier: does it actually get better as it
// sees more of the stream. auc is 0n before both classes have appeared
// yet. See openq-notebook/train_vfdt_classifier.py.
//@desc
.brk.vfdt.priv.CURVE:([] n:25 50 75 100 125 150 175 200 225 250 275 300 325 350 375 400 425 450 475 500 525 550 575 600 625 650 675 700 725 750 775 800 825 850 875 900 925 950 975 1000 1025 1050 1075 1100 1125 1150 1175 1200 1203;
  acc:0.96 0.94 0.9067 0.89 0.88 0.8933 0.8857 0.875 0.8711 0.872 0.8655 0.8633 0.8646 0.8629 0.8693 0.875 0.88 0.8844 0.8884 0.894 0.8971 0.8945 0.8957 0.89 0.888 0.8862 0.8859 0.8886 0.8897 0.888 0.8826 0.8812 0.8739 0.8729 0.872 0.8722 0.8735 0.8747 0.8738 0.874 0.8702 0.8714 0.8707 0.8727 0.8711 0.8722 0.8749 0.8767 0.877;
  auc:0.25 0.3156 0.5263 0.5444 0.5327 0.4841 0.4948 0.4914 0.4869 0.4807 0.4795 0.5072 0.529 0.5148 0.4889 0.485 0.4854 0.4843 0.4853 0.4927 0.4965 0.4845 0.4943 0.4878 0.49 0.4906 0.4927 0.4909 0.4856 0.4802 0.4784 0.469 0.4715 0.4983 0.5112 0.5225 0.5221 0.5222 0.5306 0.547 0.5525 0.567 0.5793 0.5883 0.5911 0.5918 0.5965 0.6005 0.6014);

//@func  | .brk.vfdt.curve
//@desc  | The prequential learning-curve table above, for the UI's chart.
//@desc
.brk.vfdt.curve:{[] .brk.vfdt.priv.CURVE};

//@func | .brk.vfdt.priv.VALIDATION
//@desc
// Headline stats from the prequential training run - see brokerTech.q's
// header above and train_vfdt_classifier.py. Populated after training;
// not recomputed live (same convention as .brk.ml.priv.VALIDATION).
//@desc
.brk.vfdt.priv.VALIDATION:`nAccounts`baseRate`prequentialAccuracy`prequentialAuc`precisionAtDecile`lift`warnCut!
  (1203;0.096426;0.876974;0.601446;0.183333;1.901293;0.286377);

//@func  | .brk.vfdt.validation
//@desc  | The training-time validation summary above, for the UI's stat tiles.
//@desc
.brk.vfdt.validation:{[] .brk.vfdt.priv.VALIDATION};

.brk.info.vfdt.loaded:1b;

//====================================================================
// .brk.profit.* - Predicted Profitability Score: same cold-start
// framework as .brk.ml (Predicted Risk Score) - batch logistic
// regression on .brk.ml.priv.windowFeatures, walk-forward out-of-time
// validated - but predicting the opposite side of the desk's interest:
// not "will this account become a risk problem", but "will this
// account be profitable to keep on the B-book". The two scores are
// deliberately independent (a toxic account isn't necessarily a big
// bBookPnl generator, and a profitable-to-B-book account isn't
// necessarily toxic), so reading them together is the point - see
// .brk.book.recommend, whose own A/B routing decision already turns on
// exactly this same clientNetProfit/bBookPnl distinction, just using
// CURRENT-window history instead of a cold-start prediction of it.
//====================================================================
.brk.info.profit.loaded:0b;

//@func  | .brk.profit.trainingDataset
//@param | sDate      | date  | pull window start
//@param | eDate      | date  | pull window end
//@param | cohortEnd  | timestamp | only providers whose TRUE first trade is before this
//@param | earlyDays  | long  | length of the cold-start feature window
//@param | labelDays  | long  | length of the outcome window right after it
//@param | minEarly   | long  | min trades in the early window to trust the features
//@param | minLabel   | long  | min trades in the label window to trust the outcome
//@desc
// One row per eligible signal: the SAME cold-start features
// .brk.ml.trainingDataset uses (.brk.ml.priv.windowFeatures on the first
// `earlyDays), and the ground-truth outcome - this time the desk's own
// bBookPnl/commissionRev/swapRev accounting (see .brk.rev.summary) summed
// over the following `labelDays, not a toxicity bucket. label=1 means the
// client was a net LOSER over that future window (futureBBookPnl>0 -
// .brk.rev.*'s sign convention: bBookPnl is the desk's market P&L, the
// negative of the client's), i.e. this account would have been profitable
// to keep on the B-book. Deliberately excludes commission/swap from the
// label itself even though they're tracked - those are near-guaranteed
// desk revenue regardless of client outcome, so the genuinely uncertain
// (and genuinely interesting to predict) part is who ends up a net loser.
//@desc
.brk.profit.trainingDataset:{[sDate;eDate;cohortEnd;earlyDays;labelDays;minEarly;minLabel]
  ft:select from .brk.src.firstTradeDates[sDate;eDate] where firstTrade<cohortEnd;
  ids:exec signalId from ft;
  ftk:`signalId xkey ft;
  trades:select from .brk.src.trade[sDate;eDate] where signalId in ids;
  t:.brk.executed trades;
  t:t lj ftk;
  t:update earlyEnd:firstTrade+earlyDays*1D, labelEnd:firstTrade+(earlyDays+labelDays)*1D from t;
  early:select from t where openTime within (firstTrade;earlyEnd-1);
  late:select from t where openTime within (earlyEnd;labelEnd-1);
  ef:.brk.ml.priv.windowFeatures early;
  ef:select from ef where nTrades>=minEarly;
  lateProfit:select labelNTrades:count i, futureClientNetProfit:sum profit,
      futureBBookPnl:neg sum profit, futureCommissionRev:neg sum commission,
      futureSwapRev:neg sum swap
    by signalId from late;
  lateProfit:0!update futureTotalRev:futureBBookPnl+futureCommissionRev+futureSwapRev from lateProfit;
  lateProfit:select from lateProfit where labelNTrades>=minLabel;
  d:ef lj `signalId xkey lateProfit;
  d:d lj ftk;
  d:select from d where not null futureTotalRev;
  update label:`long$futureBBookPnl>0 from d};

//@func | .brk.profit.priv.MODEL
//@desc
// Trained 2026-09-17 on 1203 accounts (retail_hdb, full history, first-
// trade cohorts before 2025-06-01, earlyDays=30, labelDays=150) - logistic
// regression, class_weight=balanced, standardized features, same shape as
// .brk.ml.priv.MODEL. Walk-forward out-of-time validated: mean AUC 0.641
// (std 0.018 across 10 folds - noticeably more stable than .brk.ml's own
// 0.035 std, likely because this label's ~27% average fold base rate gives
// every fold far more positive examples than toxicity's ~7% does). See
// brokertech_dashboard.md and openq-notebook/train_profit_classifier.py.
//@desc
.brk.profit.priv.MODEL:`intercept`coef`mean`std!(-0.011508;`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(0.053239;-0.641320;0.378195;0.243884;0.580687;-0.519614;0.192570;0.243504;0.160439;-0.181578;0.140686;0.167456;0.090592;-0.015927;-0.201504;-0.449146);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(160.297589;64.132548;-8.294141;278.073741;146.492706;118.915714;9263.310544;7228.126351;11.348010;0.514698;0.273656;5.935162;60.535252;0.172057;0.129330;-0.248919);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope!(355.074698;19.693956;272.972931;1554.923361;1415.541282;1152.397657;59012.500697;64105.905400;17.337125;0.192337;0.271940;5.991886;995.799121;0.309432;0.170063;322.493366));

//@func | .brk.profit.priv.WARN_CUT
//@desc
// profitProb threshold marking the model's own top-decile band in the
// training data - used by .brk.profit.watchlist to flag "the model already
// thinks this account's riskiest 10% for turning into a net loser" -
// "warn" here means an opportunity flag (worth keeping on the B-book), the
// mirror image of what a warning means on Predicted Risk Score.
//@desc
.brk.profit.priv.WARN_CUT:0.740428;

//@func  | .brk.profit.score
//@param | feat | table | signalId + the raw feature columns .brk.ml.priv.windowFeatures produces
//@desc
// Applies .brk.profit.priv.MODEL natively: z-score each feature, weighted
// sum, sigmoid. Returns signalId + profitProb (0..1) - the modeled
// probability this account becomes a net-losing client (profitable to
// the B-book) over the next 150 days.
//@desc
.brk.profit.score:{[feat]
  m:.brk.profit.priv.MODEL;
  fs:key m`coef;
  z:m[`intercept]+sum {[m;feat;f] m[`coef;f]*(feat[f]-m[`mean;f])%m[`std;f]}[m;feat] each fs;
  ([] signalId:feat`signalId; profitProb:1%1+exp neg z)};

//@func  | .brk.profit.predict
//@param | trades | table
//@desc
// Live cold-start score for every CURRENTLY active provider in `trades`,
// same window-feature pipeline and alertMinTrades gate as .brk.ml.predict.
//@desc
.brk.profit.predict:{[trades]
  e:.brk.executed trades;
  feat:.brk.ml.priv.windowFeatures e;
  feat:select from feat where nTrades>=.brk.cfg`alertMinTrades;
  .brk.profit.score feat};

//@func  | .brk.profit.importance
//@desc  | Same shape as .brk.ml.importance - .brk.profit.priv.MODEL's coefficients ranked by magnitude.
//@desc
.brk.profit.importance:{[]
  m:.brk.profit.priv.MODEL;
  fs:key m`coef;
  t:([] feature:fs; coef:m[`coef] fs);
  `absCoef xdesc update absCoef:abs coef from t};

//@func  | .brk.profit.watchlist
//@param | trades | table
//@param | equity | table
//@desc
// Per provider: predicted profitProb next to the CURRENT desk economics
// (.brk.rev.bySignal's totalRev for this window) so a desk can see, for
// every currently active account, "does the model expect this one to keep
// being (or start being) worth the book" alongside what it's actually
// earned so far. `aheadOfCurrent` compares profitProb against whether the
// account is ALREADY net-revenue-positive today; `opportunity` flags the
// model's own top decile among accounts that aren't yet.
//@desc
.brk.profit.watchlist:{[trades;equity]
  ml:.brk.profit.predict trades;
  rev:select signalId,totalRev,clientNetProfit from .brk.rev.bySignal trades;
  r:ml lj `signalId xkey rev;
  r:update totalRev:0^totalRev, clientNetProfit:0^clientNetProfit from r;
  r:update aheadOfCurrent:profitProb-(`float$totalRev>0),
      opportunity:(profitProb>=.brk.profit.priv.WARN_CUT) and not totalRev>0
    from r;
  `opportunity`profitProb xdesc 0!r};

//@func | .brk.profit.priv.VALIDATION
//@desc
// Headline stats from the offline walk-forward validation - see
// brokerTech.q's header above and openq-notebook/train_profit_classifier.py.
// Same 10-fold rolling out-of-time protocol as .brk.ml.priv.VALIDATION.
//@desc
.brk.profit.priv.VALIDATION:`nFolds`meanAuc`stdAuc`meanPrecisionAtDecile`stdPrecisionAtDecile`meanBaseRate`lift`nAccounts`gbtAuc`logitAucSameFold`earlyDays`labelDays!
  (10;0.641131;0.018436;0.403863;0.113983;0.265883;1.518952;1203;0.669382;0.616750;30;150);

//@func  | .brk.profit.validation
//@desc  | The training-time validation summary above, for the UI's stat tiles.
//@desc
.brk.profit.validation:{[] .brk.profit.priv.VALIDATION};

.brk.info.profit.loaded:1b;

//====================================================================
// .brk.hourly.* - Predicted Trading Hours: a desk-wide hourly activity
// forecast, not a per-account classifier like .brk.ml/.brk.profit/.brk.vfdt.
// A seasonal-naive time-series model: predicted trade count/volume for a
// given hour = the median of that same (day-of-week, hour-of-day) bucket
// over the trailing N same-weekday occurrences. Entirely native q - the
// "model" IS the aggregation query, no offline python training step. Used
// to (a) show the desk's real weekly activity rhythm (the heatmap) and
// (b) flag hours where TODAY's actual activity deviates meaningfully from
// what history says to expect - a liquidity/staffing planning tool and a
// simple anomaly detector in one.
//====================================================================
.brk.info.hourly.loaded:0b;

//@func  | .brk.hourly.priv.dow
//@param | d | date
//@desc  | kdb+ epoch day-of-week index: 0=Saturday .. 6=Friday (2000.01.01, day 0, was a Saturday)
//@desc
.brk.hourly.priv.dow:{[d] `long$d mod 7};

//@func  | .brk.hourly.priv.hourly
//@param | sDate | date
//@param | eDate | date
//@desc
// Per (date,dow,hour) executed-trade counts/volume over the window - the
// raw granular series every forecast/heatmap function here aggregates.
//@desc
.brk.hourly.priv.hourly:{[sDate;eDate]
  t:.brk.executed .brk.src.trade[sDate;eDate];
  t:update dow:.brk.hourly.priv.dow `date$openTime, hr:`long$openTime.hh from t;
  0!select nTrades:count i, totalLots:sum volume by date,dow,hr from t};

//@func  | .brk.hourly.priv.fillHours
//@param | t | table | keyed or unkeyed, has an `hr` column - one row per hour PRESENT in the data
//@desc
// Left-joins onto the full 0..23 hour domain so a silent all-zero hour
// still shows as 0, not missing. `pad` is a throwaway value column - a
// keyed table needs at least one (an all-key, zero-value-column table
// isn't constructible via `n!t`/`xkey` in kdb+ - both signal a length
// error), so this adds one just to make `full` valid, then drops it.
//@desc
.brk.hourly.priv.fillHours:{[t]
  full:([hr:til 24] pad:24#0);
  delete pad from 0^0!full lj `hr xkey 0!t};

//@func  | .brk.hourly.priv.forecastDow
//@param | hourly        | table | .brk.hourly.priv.hourly's output
//@param | targetDate    | date  | the day being forecast
//@param | lookbackWeeks | long  | how many trailing same-weekday occurrences to use
//@desc
// Seasonal-naive forecast: median nTrades/totalLots per hour, over the
// last `lookbackWeeks` occurrences of targetDate's own day-of-week, using
// only history strictly before targetDate (never peeks at the day itself
// or anything after it).
//@desc
.brk.hourly.priv.forecastDow:{[hourly;targetDate;lookbackWeeks]
  td:.brk.hourly.priv.dow targetDate;
  hist:select from hourly where date<targetDate, date>=targetDate-7*lookbackWeeks, dow=td;
  r:0!select predNTrades:med nTrades, predLots:med totalLots,
      sdNTrades:1|dev nTrades, nObs:count i
    by hr from hist;
  .brk.hourly.priv.fillHours r};

//@func  | .brk.hourly.priv.forecastFlat
//@param | hourly       | table
//@param | targetDate   | date
//@param | lookbackDays | long
//@desc
// A simpler baseline with no day-of-week awareness - plain median per
// hour over the trailing `lookbackDays` calendar days. Only used in
// .brk.hourly.backtest to show the seasonal model's real lift; never
// shipped as the live forecast.
//@desc
.brk.hourly.priv.forecastFlat:{[hourly;targetDate;lookbackDays]
  hist:select from hourly where date<targetDate, date>=targetDate-lookbackDays;
  r:0!select flatPred:med nTrades by hr from hist;
  .brk.hourly.priv.fillHours r};

//@func  | .brk.hourly.forecastForDate
//@param | asOfDate      | date | the day to compare predicted-vs-actual for
//@param | lookbackDays  | long | how much trade history to pull (must cover 7*lookbackWeeks)
//@param | lookbackWeeks | long | trailing same-weekday occurrences the forecast uses
//@desc
// Predicted-vs-actual, by hour, for any chosen day - the forecast still
// only ever uses history strictly BEFORE asOfDate (.brk.hourly.priv.
// forecastDow's own guarantee), so picking an old date here is a genuine
// out-of-sample look at "how good would this forecast have been", not
// just a display of stored history. `isPast` marks which hours of
// asOfDate have fully elapsed: every hour if asOfDate is strictly before
// the real calendar day (the normal case when looking at history), or
// only the hours before the real current time if asOfDate happens to BE
// the real calendar day (so a still-in-progress hour doesn't look
// artificially anomalous against its full-hour forecast). `zScore` is how
// many of that hour's own historical standard deviations actual is away
// from predicted.
//@desc
//@func  | .brk.hourly.priv.forecastForDateH
//@param | hourly        | table | .brk.hourly.priv.hourly's output, must cover [asOfDate-lookbackDays;asOfDate]
//@param | asOfDate      | date
//@param | lookbackWeeks | long
//@desc
// Same computation as .brk.hourly.forecastForDate but takes an
// already-fetched hourly table instead of pulling its own - lets
// .brk.hourly.dashboard fetch the trade data ONCE and reuse it across all
// four panels instead of each one re-scanning overlapping date ranges
// (see brokertech_dashboard.md - this was the fix for the dashboard timing
// out on cache misses, especially historical dates).
//@desc
.brk.hourly.priv.forecastForDateH:{[hourly;asOfDate;lookbackWeeks]
  now:.z.p;
  realToday:`date$now;
  fc:`hr xkey .brk.hourly.priv.forecastDow[hourly;asOfDate;lookbackWeeks];
  act:`hr xkey select hr,actualNTrades:nTrades,actualLots:totalLots
    from .brk.hourly.priv.fillHours select from hourly where date=asOfDate;
  r:0^0!fc lj act;
  r:update zScore:(actualNTrades-predNTrades)%sdNTrades from r;
  currentHour:$[asOfDate<realToday; 24; `long$(`time$now) div 3600000];
  `hr xasc update asOfDate:asOfDate, currentHour:currentHour, isPast:hr<currentHour from r};

.brk.hourly.forecastForDate:{[asOfDate;lookbackDays;lookbackWeeks]
  .brk.hourly.priv.forecastForDateH[.brk.hourly.priv.hourly[asOfDate-lookbackDays;asOfDate];asOfDate;lookbackWeeks]};

//@func  | .brk.hourly.forecastToday
//@param | lookbackDays  | long
//@param | lookbackWeeks | long
//@desc
// .brk.hourly.forecastForDate for the latest day retail_hdb actually has
// trade rows for (last .Q.PV, same convention every other .brk.src.*
// consumer uses) - NOT necessarily the literal calendar date, since this
// book's ingest can lag a day or more behind real time.
//@desc
.brk.hourly.forecastToday:{[lookbackDays;lookbackWeeks]
  .brk.hourly.forecastForDate[last .Q.PV;lookbackDays;lookbackWeeks]};

//@func  | .brk.hourly.heatmap
//@param | sDate | date
//@param | eDate | date
//@desc
// Historical average trade count/volume by (day-of-week, hour) over the
// window - the analytics heatmap, independent of any forecast.
//@desc
.brk.hourly.priv.heatmapH:{[hourly]
  0!select avgNTrades:avg nTrades, avgLots:avg totalLots, nDays:count i by dow,hr from hourly};

.brk.hourly.heatmap:{[sDate;eDate]
  .brk.hourly.priv.heatmapH .brk.hourly.priv.hourly[sDate;eDate]};

//@func  | .brk.hourly.anomalies
//@param | lookbackDays  | long
//@param | lookbackWeeks | long
//@param | zCut          | float | |zScore| at/above this is flagged
//@desc
// Today's already-elapsed hours whose actual count deviates from the
// seasonal forecast by at least zCut standard deviations (and has at
// least 3 historical observations behind it, so a fresh/thin bucket
// can't trigger a spurious flag).
//@desc
.brk.hourly.priv.anomaliesH:{[hourly;asOfDate;lookbackWeeks;zCut]
  r:.brk.hourly.priv.forecastForDateH[hourly;asOfDate;lookbackWeeks];
  `hr xasc select from r where isPast, nObs>=3, (abs zScore)>=zCut};

.brk.hourly.anomalies:{[lookbackDays;lookbackWeeks;zCut]
  asOfDate:last .Q.PV;
  .brk.hourly.priv.anomaliesH[.brk.hourly.priv.hourly[asOfDate-lookbackDays;asOfDate];asOfDate;lookbackWeeks;zCut]};

//@func  | .brk.hourly.priv.backtestDay
//@param | hourly        | table
//@param | lookbackWeeks | long
//@param | d             | date
//@desc  | One backtest day's actual-vs-both-forecasts comparison, all 24 hours.
//@desc
.brk.hourly.priv.backtestDay:{[hourly;lookbackWeeks;d]
  fc:`hr xkey .brk.hourly.priv.forecastDow[hourly;d;lookbackWeeks];
  flat:`hr xkey select hr,flatPred from .brk.hourly.priv.forecastFlat[hourly;d;7*lookbackWeeks];
  act:`hr xkey select hr,actualNTrades:nTrades from .brk.hourly.priv.fillHours select from hourly where date=d;
  r:0^0!(fc lj flat) lj act;
  ([] date:24#d; hr:r`hr; predNTrades:r`predNTrades; flatPred:r`flatPred; actualNTrades:r`actualNTrades)};

//@func  | .brk.hourly.backtest
//@param | lookbackDays  | long | total trade history to pull
//@param | lookbackWeeks | long | trailing same-weekday occurrences per forecast
//@param | testDays      | long | how many of the most recent COMPLETE (i.e. not today) days to backtest
//@desc
// Walk-forward backtest: for each of the last `testDays` complete days,
// forecast it (both the seasonal day-of-week model and the flat
// no-seasonality baseline) using only data strictly before it, then
// compare to what actually happened. Real out-of-sample validation for
// this page, same spirit as the other AI dashboards' walk-forward folds -
// see brokertech_dashboard.md.
//@desc
.brk.hourly.priv.backtestH:{[hourly;lookbackWeeks;testDays]
  today:`date$.z.p;
  testDates:today-1+neg til testDays;
  detail:raze .brk.hourly.priv.backtestDay[hourly;lookbackWeeks] each testDates;
  // symmetric MAPE, not plain MAPE: hourly trade counts have plenty of
  // genuine zeros (overnight), and plain MAPE's %actual denominator
  // explodes toward infinity on every one of them - a single quiet hour
  // can dominate the whole average. sMAPE's denominator uses the average
  // of |actual| and |pred| instead, so it stays bounded (0-200%) even
  // when actual is 0.
  perDay:0!select
      mae:avg abs actualNTrades-predNTrades,
      smape:100*avg (abs actualNTrades-predNTrades)%1|((abs actualNTrades)+abs predNTrades)%2,
      flatMae:avg abs actualNTrades-flatPred
    by date from detail;
  `nDays`meanMae`meanSmape`meanFlatMae`liftVsFlat!(
    count perDay; avg perDay`mae; avg perDay`smape; avg perDay`flatMae;
    (avg perDay`flatMae)%avg perDay`mae)};

.brk.hourly.backtest:{[lookbackDays;lookbackWeeks;testDays]
  today:`date$.z.p;
  .brk.hourly.priv.backtestH[.brk.hourly.priv.hourly[today-lookbackDays;today-1];lookbackWeeks;testDays]};

//@func  | .brk.hourly.dashboard
//@param | asOfDate      | date | day to compare predicted-vs-actual for; null date (0Nd) = latest available
//@param | lookbackDays  | long
//@param | lookbackWeeks | long
//@param | testDays      | long
//@param | zCut          | float
//@desc
// Single entry point for the whole Predicted Time of Trading dashboard.
// forecastForDate/heatmap/anomalies/backtest each independently re-scan
// .brk.executed via .brk.hourly.priv.hourly over largely overlapping date
// ranges - profiled at ~11-14s EACH, summing to ~45-50s when called
// sequentially (as the gateway originally did), which crossed the
// gateway's 45s IPC timeout on any cache miss (every historical-date pick
// is a guaranteed miss; "today" only looked fine because repeated polling
// kept it warm in the gateway's cache). Fetching the trade data ONCE for
// the union of every panel's date range and deriving all four panels from
// that single in-memory table cuts this to one scan (~15s) - see
// brokertech_dashboard.md for the full incident writeup.
//@desc
.brk.hourly.dashboard:{[asOfDate;lookbackDays;lookbackWeeks;testDays;zCut]
  eDate:last .Q.PV;
  hSDate:eDate-90;
  realAsOf:$[null asOfDate; eDate; asOfDate];
  realToday:`date$.z.p;
  wStart:min(realAsOf-lookbackDays; eDate-lookbackDays; realToday-lookbackDays; hSDate);
  wEnd:max(realAsOf; eDate; realToday-1);
  hourly:.brk.hourly.priv.hourly[wStart;wEnd];
  today:.brk.hourly.priv.forecastForDateH[hourly;realAsOf;lookbackWeeks];
  heatmapT:.brk.hourly.priv.heatmapH select from hourly where date within (hSDate;eDate);
  anomaliesT:.brk.hourly.priv.anomaliesH[hourly;eDate;lookbackWeeks;zCut];
  backtestT:.brk.hourly.priv.backtestH[select from hourly where date within (realToday-lookbackDays;realToday-1);lookbackWeeks;testDays];
  `meta`today`heatmap`anomalies`backtest!(
    `heatmapStart`heatmapEnd`lookbackDays`lookbackWeeks`testDays`zCut`latestDate!(
      hSDate; eDate; lookbackDays; lookbackWeeks; testDays; zCut; eDate);
    today; heatmapT; anomaliesT; backtestT)};

.brk.info.hourly.loaded:1b;

//====================================================================
// .brk.churn.* - Predicted Client Attrition: probability a currently
// active provider goes completely quiet (zero trades) for the next
// `churnGapDays`, given only their trailing `obsDays` of behaviour as of
// some cutoff. Same methodology as .brk.ml.* (Predicted Risk Score) -
// offline logistic regression on standardized features, walk-forward
// out-of-time validated - reimplemented here as a plain weighted sum +
// sigmoid for live scoring. The walk-forward split here is by CUTOFF
// DATE rather than account cohort-start date: .brk.churn.trainingDataset
// samples many cutoffs per account (this model will repeatedly re-score
// the same live accounts over time in production, so training rows work
// the same way), so temporal folds have to walk forward through cutoff
// dates, not first-trade dates, to stay a clean out-of-time split. See
// .brk.churn.trainingDataset and brokertech_dashboard.md.
//====================================================================

//@func  | .brk.churn.priv.cutoffFeatures
//@param | trades       | table | executed trades for the accounts of interest, any span
//@param | cutoff       | date  | the "as of" observation point
//@param | obsDays      | long  | trailing feature-window length ending at cutoff
//@param | churnGapDays | long  | how many days of silence after cutoff counts as churned
//@param | minObs       | long  | min trades in the observation window to trust the features
//@desc
// One row per signalId with >= minObs trades in [cutoff-obsDays;cutoff) -
// .brk.ml.priv.windowFeatures on that trailing slice (the exact same
// engagement/behaviour features Predicted Risk Score uses) plus
// `daysSinceLastAtCutoff` (the most literal churn signal there is - how
// long since this account's last trade, as of the cutoff itself), and
// `churned`:1 if the account has NO trade at all in the following
// churnGapDays, else 0. Caller must only pass cutoffs where
// cutoff+churnGapDays is already fully in the past (see
// .brk.churn.trainingDataset's own guard) - otherwise an account that's
// simply still active right now, just past the end of pulled history,
// gets mislabeled as churned.
//@desc
.brk.churn.priv.cutoffFeatures:{[trades;cutoff;obsDays;churnGapDays;minObs]
  cutoffTs:`timestamp$cutoff;
  obsStart:cutoffTs-obsDays*1D;
  labelEnd:cutoffTs+churnGapDays*1D;
  obs:select from trades where openTime within (obsStart;cutoffTs-1);
  feat:.brk.ml.priv.windowFeatures obs;
  feat:select from feat where nTrades>=minObs;
  // max openTime|closeTime, not bare openTime: a position opened long
  // before this window but only CLOSED (settled) recently is real
  // activity too - a signal that only opens trades and never closes them
  // for months isn't "recent" just because closeTime lags, but the
  // reverse case (long-held position finally closed) genuinely is. Found
  // by inspecting a live watchlist entry with a 407-day daysSinceLast on
  // an account whose 41 trades all opened 2025-07-25..31 but closed
  // together on 2026-07-24 - see brokertech_dashboard.md. Capped at
  // cutoffTs-1: a position still open AT the cutoff can have a closeTime
  // that only happens later (that's real, historical hindsight, not yet
  // knowable as of cutoff) - using the raw closeTime there would leak
  // future information into a feature that's supposed to be strictly
  // as-of-cutoff, and did produce a NEGATIVE daysSinceLastAtCutoff in
  // testing before this cap was added.
  lastAtCutoff:0!select lastAtCutoff:(cutoffTs-1)&max openTime|closeTime by signalId from obs;
  feat:feat lj `signalId xkey lastAtCutoff;
  feat:update daysSinceLastAtCutoff:(`long$(cutoffTs-lastAtCutoff))%864e11 from feat;
  ids:exec signalId from feat;
  fut:select from trades where signalId in ids, openTime within (cutoffTs;labelEnd-1);
  activeIds:distinct exec signalId from fut;
  update cutoffDate:cutoff, churned:`long$not signalId in activeIds from feat};

//@func  | .brk.churn.trainingDataset
//@param | sDate        | date | pull window start
//@param | eDate        | date | pull window end
//@param | cutoffDates  | date list | candidate "as of" observation points
//@param | obsDays      | long
//@param | churnGapDays | long
//@param | minObs       | long
//@desc
// Razes .brk.churn.priv.cutoffFeatures over every cutoff in cutoffDates
// that leaves a fully-observed label window (cutoff+churnGapDays<=eDate),
// silently dropping any cutoff too close to eDate to trust - this is the
// guard .brk.churn.priv.cutoffFeatures itself relies on the caller for.
// This is the offline table pulled into python to fit/validate the model
// - not called by the live dashboard.
//@desc
.brk.churn.trainingDataset:{[sDate;eDate;cutoffDates;obsDays;churnGapDays;minObs]
  validCutoffs:cutoffDates where (cutoffDates+churnGapDays)<=eDate;
  trades:.brk.executed .brk.src.trade[sDate;eDate];
  raze .brk.churn.priv.cutoffFeatures[trades;;obsDays;churnGapDays;minObs] each validCutoffs};

//@func | .brk.churn.priv.MODEL
//@desc
// Trained logistic-regression weights on z-scored features - `mean`/`std`
// standardize a raw feature, `coef` (fit on the standardized value) then
// doubles directly as a feature-importance ranking. See
// .brk.churn.importance and brokertech_dashboard.md for the real
// training run this came from (train_churn_classifier.py in
// openq-notebook/).
//@desc
// Trained 2026-09-17 on 39,910 (signalId,cutoff) rows / 3,138 accounts
// (retail_hdb, 2021-01-01..2026-09-15, obsDays=60, churnGapDays=60) -
// logistic regression, class_weight=balanced, standardized features.
// daysSinceLastAtCutoff dominates (expected for churn - this is the same
// recency signal every RFM-style churn model leans on), but the
// behavioural features carry real independent weight too (avgPnl,
// avgHoldMin, cumPnlSlope, winRatePct). This is the SECOND training run:
// the first computed daysSinceLastAtCutoff from bare openTime, which
// understated recency for accounts holding positions open a long time
// before closing them (max openTime|closeTime, capped at cutoffTs-1 to
// avoid leaking a still-open position's eventual future close time into
// the feature) - see brokertech_dashboard.md for the full incident.
.brk.churn.priv.MODEL:`intercept`coef`mean`std!(-1.263101;`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope`daysSinceLastAtCutoff!(0.024282;-0.395288;-0.887471;-0.109860;0.078559;-0.132226;0.769327;-0.512876;0.223469;-0.213383;0.174856;0.167528;0.056925;0.110178;0.027182;0.659407;1.747706);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope`daysSinceLastAtCutoff!(239.985367;65.023419;-2.612865;563.230949;281.966113;197.110254;5717.594581;3117.778076;10.994139;0.533961;0.275966;5.285718;10.417810;0.174112;0.131036;-9.937225;2.190860);`nTrades`winRatePct`avgPnl`pnlStd`avgLots`lotsStd`avgHoldMin`medHoldMin`sub5MinPct`buyShare`oneSidedRaw`nSymbols`tradesPerDay`martingaleRaw`burstRaw`cumPnlSlope`daysSinceLastAtCutoff!(641.223119;19.454593;1999.238184;7465.942105;8482.637815;4043.561035;32871.038108;33474.511187;18.582419;0.191674;0.274613;5.838478;326.208600;0.306998;0.170582;2480.152377;6.887226));

//@func | .brk.churn.priv.WARN_CUT
//@desc
// churnProb threshold marking the model's own top-decile attrition risk
// in the training data (see brokertech_dashboard.md) - used by
// .brk.churn.watchlist to flag "the model thinks this account, despite
// trading right now, is in its riskiest 10% for going quiet."
//@desc
.brk.churn.priv.WARN_CUT:0.449038;

//@func  | .brk.churn.score
//@param | feat | table | signalId + the raw feature columns .brk.churn.priv.cutoffFeatures produces
//@desc
// Applies .brk.churn.priv.MODEL natively: z-score each feature, weighted
// sum, sigmoid. Returns signalId + churnProb (0..1).
//@desc
.brk.churn.score:{[feat]
  m:.brk.churn.priv.MODEL;
  fs:key m`coef;
  z:m[`intercept]+sum {[m;feat;f] m[`coef;f]*(feat[f]-m[`mean;f])%m[`std;f]}[m;feat] each fs;
  ([] signalId:feat`signalId; churnProb:1%1+exp neg z)};

//@func  | .brk.churn.predict
//@param | trades | table | recent trades (must cover at least the last obsDays for currently active accounts)
//@param | asOf   | timestamp | the live "now" cutoff (last .Q.PV's end-of-day, in practice)
//@desc
// Live churn score for every CURRENTLY active provider in `trades`, using
// the exact same feature pipeline training used (.brk.ml.priv.
// windowFeatures plus recency-at-cutoff). Requires .brk.cfg's
// alertMinTrades in the window - the same "enough data to trust it" bar
// the rest of the AI dashboards use.
//@desc
.brk.churn.predict:{[trades;asOf]
  e:.brk.executed trades;
  feat:.brk.ml.priv.windowFeatures e;
  feat:select from feat where nTrades>=.brk.cfg`alertMinTrades;
  lastAtCutoff:0!select lastAtCutoff:(asOf-1)&max openTime|closeTime by signalId from e;
  feat:feat lj `signalId xkey lastAtCutoff;
  feat:update daysSinceLastAtCutoff:(`long$(asOf-lastAtCutoff))%864e11 from feat;
  .brk.churn.score feat};

//@func  | .brk.churn.importance
//@desc
// Feature-importance panel: .brk.churn.priv.MODEL's coefficients (fit on
// standardized features, so already directly comparable) ranked by
// magnitude, with sign (positive = pushes attrition probability up).
//@desc
.brk.churn.importance:{[]
  m:.brk.churn.priv.MODEL;
  fs:key m`coef;
  t:([] feature:fs; coef:m[`coef] fs);
  `absCoef xdesc update absCoef:abs coef from t};

//@func  | .brk.churn.watchlist
//@param | trades | table
//@param | asOf   | timestamp
//@desc
// Every currently active provider (traded within the live feature
// window), ranked by predicted attrition probability, alongside
// `daysSinceLast`/`nTrades` for context and `earlyWarning` (churnProb
// at/above .brk.churn.priv.WARN_CUT) - the accounts the desk should
// proactively re-engage before they actually go quiet.
//@desc
.brk.churn.watchlist:{[trades;asOf]
  ch:.brk.churn.predict[trades;asOf];
  e:.brk.executed trades;
  lastSeen:0!select lastAtCutoff:(asOf-1)&max openTime|closeTime, nTrades:count i by signalId from e;
  r:ch lj `signalId xkey lastSeen;
  r:update daysSinceLast:(`long$(asOf-lastAtCutoff))%864e11,
      earlyWarning:churnProb>=.brk.churn.priv.WARN_CUT
    from r;
  `earlyWarning`churnProb xdesc 0!r};

//@func | .brk.churn.priv.VALIDATION
//@desc
// Headline stats from the offline walk-forward validation: 10 rolling
// out-of-time folds by cutoff date (train = rows whose cutoff is before
// a chronological boundary, test = rows whose cutoff is after it -
// boundary walked forward through 10 quantiles of the dataset's own
// cutoff dates), each scoring precision@decile vs that fold's own base
// rate. Populated after training; not recomputed live. See
// brokertech_dashboard.md and openq-notebook/train_churn_classifier.py.
//@desc
.brk.churn.priv.VALIDATION:`nFolds`meanAuc`stdAuc`meanPrecisionAtDecile`stdPrecisionAtDecile`meanBaseRate`lift`nRows`gbtAuc`logitAucSameFold`obsDays`churnGapDays!
  (10;0.925889;0.004561;0.187103;0.032646;0.022930;8.159675;39910;0.960335;0.918583;60;60);

//@func  | .brk.churn.validation
//@desc  | The training-time validation summary above, for the UI's stat tiles.
//@desc
.brk.churn.validation:{[] .brk.churn.priv.VALIDATION};

.brk.info.churn.loaded:1b;

.brk.info.loaded:1b;
