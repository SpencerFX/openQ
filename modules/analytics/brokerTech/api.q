//====================================================================
// Directory: modules/analytics/brokerTech/api.q
//
// About:
// Named q entry points behind openDash's /api/brokertech* routes - one
// function per dashboard page, each a window pull + a handful of
// .brk.* section calls, exactly what openDash/gateway/src/brokerTech.js
// used to build as a raw q-string and send over a plain sync IPC call
// (bypassing .util.gw entirely). Moved here, unparameterised-immediate-
// call bodies turned into named functions, so each can be dispatched
// through .oq.gw.brk* (core/gw.q) - .util.gw.asyncExec's queue/reply
// machinery, same wire protocol as .oq.gw.query/.oq.gw.econCal - giving
// this suite's traffic real visibility in System > Query Mon (this HDB
// has no RDB leg to gain, same reasoning as econCal's own migration:
// purely for benchmarking/visibility, not fixing a functional gap).
//
// Loaded on retail_hdb (cfg_proc/modules/retail/hdb.json, the modern
// two-platform default) - AFTER brokerTech.q and brokerTechSourceR.q,
// since every function here calls straight into .brk.src.*/.brk.rev.*/
// etc. The legacy single-platform brokerTech_hdb this also used to load
// on (cfg_proc/modules/brokerTech/hdb.json) has been decommissioned -
// see modules/analytics/brokerTech/README.md.
//
// Namespaces:
//   .brk.api.* - one function per /api/brokertech* page, identical
//                signatures/bodies to brokerTech.js's former inline
//                SUITE/CLUSTER_QUERY/SEGMENT_QUERY/CCY_QUERY/SSI_QUERY/
//                MARGIN_QUERY/AI_RISK_QUERY/VFDT_QUERY/PROFIT_QUERY/
//                HOURLY_QUERY/VOLUME_QUERY/CHURN_QUERY templates
//====================================================================
.brk.info.api.loaded:0b;

//@func   | .brk.api.suite
//@param  | lookbackDays | -7 | Window size in days, ending at the newest partition
//@param  | minTrades    | -7 | Minimum trade count for a provider to appear in ranked tables
//@param  | topN         | -7 | Row cap for every ranked/leaderboard table
//@return | 99 | Full Broker Tech dashboard suite dict (meta, summary, revByInstrument, ...)
//@desc
//Main Broker Tech page: book revenue, revenue by instrument, exposure
//concentration + peak concurrent exposure, per-provider profitability/
//drawdown/toxicity rankings, A/B-book routing recommendation + the
//optimisation headline, execution-quality detail, risk breach alerts,
//and the per-broker scorecard - one window pull feeds every section.
//@desc
.brk.api.suite:{[lookbackDays;minTrades;topN]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 eq:.brk.src.equity[sDate;eDate];
 mn:select from .brk.src.monthly[];
 // NB: no explicit column list here - .brk.src.sig[]'s shape varies by
 // target (retail_hdb's carries an extra rawBroker column .brk.broker.tag
 // uses for real broker-code attribution; the legacy single-platform
 // brokerTech_hdb's doesn't have it at all) and a hardcoded select list
 // would either drop a column silently or error outright against the
 // shape it doesn't expect. Every downstream use of s (nm's name-join,
 // bTag's broker-tag lookup) only reads specific columns by name anyway,
 // so extra ones just ride along unused - see q_kdb_gotchas.md.
 s:0!.brk.src.sig[];
 activeIds:exec distinct signalId from w;
 eq:select from eq where signalId in activeIds;
 mn:select from mn where signalId in activeIds;
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 nm:`signalId xkey s;
 addName:{[nm;t] $[`signalId in cols t; (0!t) lj nm; t]};
 lim:{[n;t] $[n<count t; n sublist t; t]};

 summary:.brk.rev.summary w;
 revI:.brk.rev.byInstrument w;
 bookConc:.brk.expo.bookConcentration w;
 peak:.brk.expo.peakConcurrent w;

 perf:addName[nm;] select from .brk.perf.bySignal w where nTrades>=minTrades;
 perfC:select signalId,name,nTrades,winRatePct,profitFactor,expectancy,netProfit,
     grossCommission,grossSwap,totalLots,avgHoldMin,sub5MinPct,tradesPerDay from perf;

 dd:addName[nm;] select from .brk.perf.drawdown eq where nPts>=30;
 ddC:select signalId,name,nPts,netReturnPct,maxDDPct,curDDPct,underwaterSamplePct,
     ddDaysApprox,recoveryFactor from dd;

 toxAll:.brk.tox.score[w;eq];
 tox:addName[nm;] select from toxAll where nTrades>=minTrades;
 toxC:select signalId,name,nTrades,winRatePct,maxDDPct,scalpScore,martingaleScore,
     oneSidedScore,burstScore,tooGoodScore,toxScore,bucket from tox;
 toxBuckets:0!select nProviders:count i by bucket from select from toxAll where nTrades>=minTrades;

 bTag:`signalId xkey .brk.broker.tag s;
 rec:addName[nm;] .brk.book.recommend[w;eq];
 rec:update brokerTag:`UNKNOWN^brokerTag from rec lj bTag;
 routeRoll:0!select nProviders:count i, expectedRev:sum expectedRev,
     bBookRev:sum bBookTotalRev, aBookRev:sum aBookRev, totalLots:sum totalLots,
     rationale:first rationale by route from rec;
 routeRoll:update lotSharePct:?[0<sum totalLots; 100*totalLots%sum totalLots; 0n] from routeRoll;
 allB:sum rec`bBookTotalRev; allA:sum rec`aBookRev; recR:sum rec`expectedRev;
 opt:`allBBookRev`allABookRev`recommendedRev`upliftVsBestExtreme`nSignals`nRouteA`nRouteB`nRouteSplit!(
   allB; allA; recR; recR-allB|allA;
   count rec; `long$sum rec[`route]=`A; `long$sum rec[`route]=`B; `long$sum rec[`route]=`SPLIT);

 // deterministic-formula inputs echoed back so the frontend's A/B what-if
 // simulator can seed its sliders from the desk's actual current policy
 // (.brk.cfg) rather than hardcoding a guess.
 thr:`toxHighThreshold`profitableClientUsd`largeSizeLots`splitHedgeFrac!(
   .brk.cfg`toxHigh; .brk.cfg`profitableClientUsd; .brk.cfg`largeSizeLots; .brk.cfg`splitHedgeFrac);

 // per-broker routing economics - reuses rec (no second .brk.book.recommend
 // pass), same shape as .brk.broker.routing but grouped off what's already computed.
 brokRouting:`recommendedRev xdesc update upliftVsBestExtreme:recommendedRev-allBBookRev|allABookRev from
   0!select nProviders:count i, nRouteA:`long$sum route=`A, nRouteB:`long$sum route=`B,
       nRouteSplit:`long$sum route=`SPLIT, totalLots:sum totalLots,
       allBBookRev:sum bBookTotalRev, allABookRev:sum aBookRev, recommendedRev:sum expectedRev
     by brokerTag from rec;

 // full per-signal routing detail (every active provider, not just topN) -
 // the raw ingredients .brk.book.recommend based its call on, so the
 // frontend can re-derive the route under a different threshold locally.
 recDetail:`bBookTotalRev xdesc select signalId,name,brokerTag,nTrades,toxScore,bucket,
     clientNetProfit,bBookMarketPnl,commissionRev,swapRev,totalLots,bBookTotalRev,aBookRev,
     route,rationale,expectedRev from rec;

 // additional exec-quality signals for the toxicity component drill-down -
 // each a single O(n) group-by pass over the window (same cost class as
 // perf.bySignal / tox.score above), reused across the whole active set.
 expoSig:.brk.expo.bySignal w;
 holdDist:.brk.exec.holdTimeDist w;
 cancelR:.brk.exec.cancelRates w;

 // full per-signal toxicity detail (every active provider, not capped to
 // minTrades/topN) - the 5 tox components joined onto rec's revenue/route
 // fields (zero extra .brk.tox.score/.brk.book.recommend passes) plus the
 // exec-quality context (buy/sell bias, hold time, cancel rate) behind
 // each component.
 toxDetail:rec lj `signalId xkey select signalId, scalpScore, martingaleScore,
     oneSidedScore, burstScore, tooGoodScore, winRatePct, maxDDPct from toxAll;
 toxDetail:toxDetail lj `signalId xkey select signalId, buyLots, sellLots, netLots from expoSig;
 toxDetail:toxDetail lj `signalId xkey select signalId, p50HoldMin:p50, sub5MinPct, maxHoldMin from holdDist;
 toxDetail:toxDetail lj `signalId xkey select signalId, cancelRatePct from cancelR;
 toxDetail:`toxScore xdesc update buyShare:?[0<buyLots+sellLots; 100*buyLots%buyLots+sellLots; 0n] from 0!toxDetail;

 // revenue/exposure at risk by toxicity bucket - "how much B-book revenue
 // sits with HIGH/EXTREME-scored providers".
 toxBucketRev:0!select nProviders:count i, nTrades:sum nTrades, totalLots:sum totalLots,
     clientNetProfit:sum clientNetProfit, bBookRev:sum bBookTotalRev, aBookRev:sum aBookRev,
     avgToxScore:avg toxScore, avgMaxDDPct:avg maxDDPct, avgWinRatePct:avg winRatePct
   by bucket from toxDetail;

 // average component profile per bucket - what's actually driving each
 // bucket (radar-chart friendly).
 toxBucketProfile:0!select nProviders:count i,
     scalpScore:avg scalpScore, martingaleScore:avg martingaleScore,
     oneSidedScore:avg oneSidedScore, burstScore:avg burstScore, tooGoodScore:avg tooGoodScore
   by bucket from toxDetail;

 // the deterministic formula's own tunables, echoed back so the frontend's
 // weight/threshold simulator seeds from the desk's real .brk.cfg.
 toxCfg:`wScalp`wMartingale`wOneSided`wBurst`wTooGood`toxMed`toxHigh`toxExtreme!(
   .brk.cfg`wScalp; .brk.cfg`wMartingale; .brk.cfg`wOneSided; .brk.cfg`wBurst; .brk.cfg`wTooGood;
   .brk.cfg`toxMed; .brk.cfg`toxHigh; .brk.cfg`toxExtreme);

 // order-mix (market vs pending/limit/stop) and stop-slippage - written in
 // .brk.exec.* but never surfaced anywhere until now. Both single O(n)
 // group-by passes, same cost class as cancelR/holdDist above.
 execOrderMix:.brk.exec.orderMix w;
 execStopSlip:.brk.exec.stopSlippage w;

 // full per-signal execution-quality detail (every active provider) -
 // reuses rec (name/brokerTag/toxScore/bucket/bBookTotalRev already on
 // it, zero extra .brk.tox.score/.brk.book.recommend passes) plus every
 // .brk.exec.* signal. Folded, not chained (t lj a lj b lj c parses
 // right-to-left, not left-to-right - see [[q_kdb_gotchas]]).
 execJoins:(
   `signalId xkey select signalId,nOrders,nExecuted,nCancelled,cancelRatePct from cancelR;
   `signalId xkey select signalId,p5,p25,p50,p75,p95,subMinPct,sub5MinPct,maxHoldMin from holdDist;
   `signalId xkey select signalId,marketPct,pendingPct,limitPct,stopPct from execOrderMix;
   `signalId xkey select signalId,nWithStop,nStoppedOut,stopHitRatePct,avgAdverseGapPx,maxAdverseGapPx from execStopSlip);
 execDetail:{x lj y}/[rec;execJoins];
 execDetail:`cancelRatePct xdesc 0!select signalId,name,brokerTag,nTrades,toxScore,bucket,bBookTotalRev,
     nOrders,nExecuted,nCancelled,cancelRatePct,
     marketPct,pendingPct,limitPct,stopPct,
     p5,p25,p50,p75,p95,subMinPct,sub5MinPct,maxHoldMin,
     nWithStop,nStoppedOut,stopHitRatePct,avgAdverseGapPx,maxAdverseGapPx
   from execDetail;

 // book-level execution KPIs, properly volume-weighted (sum-of-sums, not
 // an average-of-per-provider-averages).
 execRollup:`nProviders`nOrders`nExecuted`nCancelled`bookCancelRatePct`nWithStop`nStoppedOut`bookStopHitRatePct!(
   count execDetail; sum execDetail`nOrders; sum execDetail`nExecuted; sum execDetail`nCancelled;
   100*(sum execDetail`nCancelled)%sum execDetail`nOrders;
   sum execDetail`nWithStop; sum execDetail`nStoppedOut;
   ?[0<sum execDetail`nWithStop; 100*(sum execDetail`nStoppedOut)%sum execDetail`nWithStop; 0n]);

 alAll:.brk.alert.breaches[w;eq];
 al:addName[nm;] alAll;
 alByKind:0!select nBreaches:count i by kind,severity from alAll;

 brokScore:.brk.broker.summary[w;eq;s];
 brokPnl:.brk.broker.pnl[w;s];

 `meta`summary`revByInstrument`bookConcentration`peakConcurrent`profitability`drawdown`toxicity`toxBuckets`routing`optimise`routingDetail`thresholds`brokerRouting`toxDetail`toxBucketRev`toxBucketProfile`toxCfg`execDetail`execRollup`alerts`alertsByKind`brokerScorecard`brokerRevenue ! (
   `sDate`eDate`nPartitions`nTradeRows`nEquityRows`nMonthlyRows`nSignals`nActive`lookbackDays`minTrades`topN!(
     sDate; eDate; count .Q.PV; count w; count eq; count mn; count s; count activeIds; lookbackDays; minTrades; topN);
   summary;
   (`best`worst)!(lim[topN;`totalRev xdesc revI]; lim[topN;`totalRev xasc revI]);
   bookConc;
   lim[topN;peak];
   (`winners`losers)!(lim[topN;`netProfit xdesc perfC]; lim[topN;`netProfit xasc perfC]);
   lim[topN;`maxDDPct xasc ddC];
   lim[topN;`toxScore xdesc toxC];
   toxBuckets;
   routeRoll;
   opt;
   recDetail;
   thr;
   brokRouting;
   toxDetail;
   toxBucketRev;
   toxBucketProfile;
   toxCfg;
   execDetail;
   execRollup;
   lim[3*topN;`severity`kind xasc select signalId,name,kind,severity,metric,obsValue,threshold,message from al];
   alByKind;
   brokScore;
   brokPnl)
 };

//@func   | .brk.api.cluster
//@param  | lookbackDays | -7 | Window size in days
//@param  | k            | -7 | Number of k-means clusters
//@param  | minTrades    | -7 | Minimum trade count to include a provider
//@return | 99 | `meta`clients`clusters dict
//@desc
//Client Clusters page: deterministic k-means over behavioural features (.brk.cluster.run).
//@desc
.brk.api.cluster:{[lookbackDays;k;minTrades]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 nm:`signalId xkey 0!select signalId,name,authorName,mtVersion from .brk.src.sig[];

 res:.brk.cluster.run[w;k;minTrades];
 clients:(0!res`clients) lj nm;
 clusters:res`clusters;

 `meta`clients`clusters!(
   `sDate`eDate`nPartitions`nTradeRows`k`minTrades`nClients!(
     sDate; eDate; count .Q.PV; count w; k; minTrades; count clients);
   clients;
   clusters)
 };

//@func   | .brk.api.segment
//@param  | lookbackDays | -7 | Window size in days
//@param  | minTrades    | -7 | Minimum trade count to include a provider
//@return | 99 | `meta`clients`byActivity`bySize`byFreq`bySession dict
//@desc
//Trader Segments page: explicit activity/size/frequency/session-of-day grouping (.brk.segment.*).
//@desc
.brk.api.segment:{[lookbackDays;minTrades]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 eq:.brk.src.equity[sDate;eDate];
 nm:`signalId xkey 0!select signalId,name,authorName,mtVersion from .brk.src.sig[];

 c:select from .brk.segment.classify[w;eq] where nTrades>=minTrades;
 clients:c lj nm;

 byActivity:.brk.segment.summary[c;`activityTier];
 bySize:.brk.segment.summary[c;`sizeTier];
 byFreq:.brk.segment.summary[c;`freqTier];
 bySession:.brk.segment.summary[c;`sessionTier];

 `meta`clients`byActivity`bySize`byFreq`bySession!(
   `sDate`eDate`nPartitions`nTradeRows`minTrades`nClients!(
     sDate; eDate; count .Q.PV; count w; minTrades; count clients);
   clients;
   byActivity;
   bySize;
   byFreq;
   bySession)
 };

//@func   | .brk.api.ccy
//@param  | lookbackDays | -7  | Window size in days
//@param  | ccy          | -11 | Symbol to profile
//@return | 99 | `meta`symbols`headline`holdDist`sizeDist`sessionMix`daily`brokers dict
//@desc
//CCY page: one symbol's behavioural + brokerage profile across every account and underlying brokerage (.brk.ccy.*).
//@desc
.brk.api.ccy:{[lookbackDays;ccy]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 sig:.brk.src.sig[];

 symbols:.brk.ccy.symbols[w];
 p:.brk.ccy.profile[w;ccy];
 brokers:.brk.ccy.brokerBreakdown[w;sig;ccy];

 `meta`symbols`headline`holdDist`sizeDist`sessionMix`daily`brokers!(
   `sDate`eDate`nPartitions`nTradeRows`symbol`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; ccy; lookbackDays);
   symbols;
   p`headline;
   p`holdDist;
   p`sizeDist;
   p`sessionMix;
   p`daily;
   brokers)
 };

//@func   | .brk.api.ssi
//@param  | lookbackDays | -7  | Window size in days
//@param  | topN         | -7  | Number of most-traded symbols in the "Pairs" grouping
//@param  | drillSymbol  | -11 | Symbol for the per-broker "Brokers" drill-down
//@return | 99 | `meta`allSymbols`bySymbol`byBroker dict
//@desc
//SSI (Speculative Sentiment Index) page: long/short split by symbol, plus a per-broker breakdown for one drill-down symbol.
//@desc
.brk.api.ssi:{[lookbackDays;topN;drillSymbol]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 sig:.brk.src.sig[];

 allSymbols:.brk.ccy.symbols[w];
 // `#` (take) CYCLES/repeats when topN exceeds the real row count, rather
 // than just stopping at what's there - with fewer distinct traded
 // symbols in the window than topN, topN#allSymbols silently pads by
 // repeating earlier symbols, which .brk.ssi.bySymbol then faithfully
 // turns into duplicate rows (same `symbol` key, same values) further on.
 // Cap to what's actually available first.
 topSyms:exec symbol from (topN&count allSymbols)#allSymbols;
 bySymbol:.brk.ssi.bySymbol[w;topSyms];
 byBroker:.brk.ssi.byBroker[w;sig;drillSymbol];

 `meta`allSymbols`bySymbol`byBroker!(
   `sDate`eDate`nPartitions`nTradeRows`topN`drillSymbol`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; topN; drillSymbol; lookbackDays);
   allSymbols;
   bySymbol;
   byBroker)
 };

//@func   | .brk.api.margin
//@param  | lookbackDays | -7  | Window size in days
//@param  | brokerTag    | -11 | Broker filter, ` for none (whole book)
//@return | 99 | Book Margin / Profit & Loss dashboard dict
//@desc
//Book Margin page (also serves Profit & Loss): consolidated book margin - today's snapshot, by-pair breakdown, and daily history, raw/routed/ideal variants.
//@desc
.brk.api.margin:{[lookbackDays;brokerTag]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 sig:.brk.src.sig[];
 brokers:`nTrades xdesc select brokerTag,nProviders,nTrades,totalLots from .brk.broker.pnl[wAll;sig];
 w:.brk.broker.filterTrades[wAll;sig;brokerTag];
 if[0=count w; :(enlist `err)!enlist "no trade rows for that broker in this window"];
 eq:.brk.src.equity[sDate;eDate];

 // raw = "if everything were internalised" (.brk.rev.daily's convention,
 // same as the rest of the suite's bBookTotalRev); routed = under the
 // ACTUAL A/B/SPLIT policy .brk.book.recommend would apply (.brk.rev.
 // dailyRouted) - both computed off the same window pull, one extra
 // .brk.book.recommend pass shared between the two routed calls.
 daily:.brk.rev.daily w;
 dailyRouted:.brk.rev.dailyRouted[w;eq];
 dailyIdeal:.brk.rev.dailyIdeal w;
 latestDate:exec max date from daily;
 today:0!select from daily where date=latestDate;
 todayRouted:0!select from dailyRouted where date=latestDate;
 todayIdeal:0!select from dailyIdeal where date=latestDate;
 byPairAll:.brk.rev.dailyByInstrument w;
 byPairAllRouted:.brk.rev.dailyRoutedByInstrument[w;eq];
 byPairAllIdeal:.brk.rev.dailyIdealByInstrument w;
 byPairToday:`totalRev xdesc select from byPairAll where date=latestDate;
 byPairTodayRouted:`routedRev xdesc select from byPairAllRouted where date=latestDate;
 byPairTodayIdeal:`idealRev xdesc select from byPairAllIdeal where date=latestDate;
 // consolidated-book totals across the WHOLE window too, by pair - "which
 // pairs make the desk money" isn't just a today-snapshot question
 byPairWindow:`totalRev xdesc 0!select nTrades:sum nTrades, totalLots:sum totalLots,
     clientNetProfit:sum clientNetProfit, bBookPnl:sum bBookPnl,
     commissionRev:sum commissionRev, swapRev:sum swapRev, totalRev:sum totalRev
   by symbol from byPairAll;
 byPairWindow:update revPerLot:?[totalLots>0; totalRev%totalLots; 0n] from byPairWindow;
 byPairWindowRouted:`routedRev xdesc 0!select nTrades:sum nTrades, totalLots:sum totalLots,
     clientNetProfit:sum clientNetProfit, routedRev:sum routedRev
   by symbol from byPairAllRouted;
 byPairWindowRouted:update revPerLot:?[totalLots>0; routedRev%totalLots; 0n] from byPairWindowRouted;
 byPairWindowIdeal:`idealRev xdesc 0!select nTrades:sum nTrades, totalLots:sum totalLots,
     clientNetProfit:sum clientNetProfit, idealRev:sum idealRev
   by symbol from byPairAllIdeal;
 byPairWindowIdeal:update revPerLot:?[totalLots>0; idealRev%totalLots; 0n] from byPairWindowIdeal;
 thr:`splitHedgeFrac`toxHighThreshold`profitableClientUsd`largeSizeLots!(
   .brk.cfg`splitHedgeFrac; .brk.cfg`toxHigh; .brk.cfg`profitableClientUsd; .brk.cfg`largeSizeLots);

 `meta`brokers`today`todayRouted`todayIdeal`byPairToday`byPairTodayRouted`byPairTodayIdeal`byPairWindow`byPairWindowRouted`byPairWindowIdeal`daily`dailyRouted`dailyIdeal`thresholds ! (
   `sDate`eDate`latestDate`nPartitions`nTradeRows`lookbackDays`brokerTag!(
     sDate; eDate; latestDate; count .Q.PV; count w; lookbackDays; brokerTag);
   brokers;
   today;
   todayRouted;
   todayIdeal;
   byPairToday;
   byPairTodayRouted;
   byPairTodayIdeal;
   byPairWindow;
   byPairWindowRouted;
   byPairWindowIdeal;
   daily;
   dailyRouted;
   dailyIdeal;
   thr)
 };

//@func   | .brk.api.aiRisk
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`watchlist`importance`validation dict
//@desc
//Predicted Risk Score page: live cold-start toxicity classifier (batch LR, .brk.ml.*) next to the deterministic toxScore.
//@desc
.brk.api.aiRisk:{[lookbackDays]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 eq:.brk.src.equity[sDate;eDate];
 watchlist:.brk.ml.watchlist[w;eq];

 `meta`watchlist`importance`validation!(
   `sDate`eDate`nPartitions`nTradeRows`nScored`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count watchlist; lookbackDays);
   watchlist;
   .brk.ml.importance[];
   .brk.ml.validation[])
 };

//@func   | .brk.api.vfdt
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`watchlist`importance`treeStats`curve`validation dict
//@desc
//Adaptive Toxicity Classifier page: VFDT (Hoeffding Tree) counterpart to .brk.api.aiRisk's batch LR, incrementally trained (.brk.vfdt.*).
//@desc
.brk.api.vfdt:{[lookbackDays]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 eq:.brk.src.equity[sDate;eDate];
 watchlist:.brk.vfdt.watchlist[w;eq];

 `meta`watchlist`importance`treeStats`curve`validation!(
   `sDate`eDate`nPartitions`nTradeRows`nScored`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count watchlist; lookbackDays);
   watchlist;
   .brk.vfdt.importance[];
   .brk.vfdt.treeStats[];
   .brk.vfdt.curve[];
   .brk.vfdt.validation[])
 };

//@func   | .brk.api.profit
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`watchlist`importance`validation dict
//@desc
//Predicted Profitability Score page: batch-LR framework aimed at "will this be worth keeping on the book" (.brk.profit.*).
//@desc
.brk.api.profit:{[lookbackDays]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 eq:.brk.src.equity[sDate;eDate];
 watchlist:.brk.profit.watchlist[w;eq];

 `meta`watchlist`importance`validation!(
   `sDate`eDate`nPartitions`nTradeRows`nScored`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count watchlist; lookbackDays);
   watchlist;
   .brk.profit.importance[];
   .brk.profit.validation[])
 };

//@func   | .brk.api.hourly
//@param  | lookbackDays  | -7 | Window size in days feeding the backtest
//@param  | lookbackWeeks | -7 | Number of weeks of same-hour history behind the seasonal forecast
//@param  | testDays      | -7 | Walk-forward backtest length in days
//@param  | zCut          | -9 | Z-score cutoff flagging an hour as anomalous
//@param  | dateSel       | -14 | Date to compare predicted-vs-actual for, 0Nd for latest available
//@return | 99 | .brk.hourly.dashboard's combined dict (today/heatmap/anomalies/backtest)
//@desc
//Predicted Time of Trading page: desk-wide hourly activity forecast (seasonal-naive time-series model, .brk.hourly.*) - today's predicted-vs-actual, the day-of-week x hour heatmap, flagged anomalous hours, and a walk-forward backtest vs a flat baseline.
//@desc
.brk.api.hourly:{[lookbackDays;lookbackWeeks;testDays;zCut;dateSel]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 .brk.hourly.dashboard[dateSel;lookbackDays;lookbackWeeks;testDays;zCut]
 };

//@func   | .brk.api.volume
//@param  | lookbackDays | -7  | Window size in days
//@param  | brokerTag    | -11 | Broker filter, ` for none (all brokers)
//@return | 99 | `meta`brokers`bySymbol dict
//@desc
//Volume page: trading volume (lots) across every broker (.brk.broker.tag), with a broker filter narrowing the per-symbol breakdown.
//@desc
.brk.api.volume:{[lookbackDays;brokerTag]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 sig:.brk.src.sig[];
 brokers:`totalLots xdesc select brokerTag,nProviders,nTrades,totalLots from .brk.broker.pnl[wAll;sig];
 w:.brk.broker.filterTrades[wAll;sig;brokerTag];
 if[0=count w; :(enlist `err)!enlist "no trade rows for that broker in this window"];
 bySymbol:`totalLots xdesc update totalLots:buyLots+sellLots from .brk.expo.bySymbol w;

 `meta`brokers`bySymbol!(
   `sDate`eDate`nPartitions`nTradeRows`lookbackDays`brokerTag!(
     sDate; eDate; count .Q.PV; count w; lookbackDays; brokerTag);
   brokers;
   bySymbol)
 };

//@func   | .brk.api.churn
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`watchlist`importance`validation dict
//@desc
//Predicted Client Attrition page: batch-LR framework aimed at "is this active account about to go quiet" (.brk.churn.*). eDate is picked as the latest day with >=1000 trades in the last 14, not blindly `last .Q.PV`, to dodge a real ingest-gap tail (see brokertech_dashboard.md).
//@desc
.brk.api.churn:{[lookbackDays]
 if[not `loaded in key `.brk.info; :(enlist `err)!enlist "brokerTech.q not loaded on brokerTech_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 rawE:last .Q.PV;
 recent:0!select nTrades:count i by date from .brk.executed .brk.src.trade[rawE-14;rawE];
 goodDates:exec date from recent where nTrades>=1000;
 eDate:$[count goodDates; max goodDates; rawE];
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 asOf:`timestamp$eDate+1;
 watchlist:.brk.churn.watchlist[w;asOf];

 `meta`watchlist`importance`validation!(
   `sDate`eDate`rawLatestDate`nPartitions`nTradeRows`nScored`lookbackDays!(
     sDate; eDate; rawE; count .Q.PV; count w; count watchlist; lookbackDays);
   watchlist;
   .brk.churn.importance[];
   .brk.churn.validation[])
 };

.brk.info.api.loaded:1b;
