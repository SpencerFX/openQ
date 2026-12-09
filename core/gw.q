//====================================================================
// Directory: core/gw.q
//
// About:
// Gateway routing: decides whether a query needs to fan out to the RDB
// (today's in-memory data), the HDB (prior days' on-disk data), or both,
// based purely on whether the requested time range crosses the start of
// today - then hands off to utils/gateway.q's generic fan-out engine.
//
// Namespaces:
//   .oq.gw.*    - RDB/HDB routing decision, client query entry point, and
//                 .init - the full startup sequence
//====================================================================
.oq.info.gw.loaded:0b;

//@func   | .oq.gw.todayStart
//@return | -12 | UTC timestamp for the start of today
//@desc
//The RDB/HDB boundary: data from today lives in the RDB, prior days on the HDB
//@desc
.oq.gw.todayStart:{[] `timestamp$`date$.z.p};

//@func   | .oq.gw.chooseServers
//@param  | sTime | -12 | Start time, ` for open-ended
//@param  | eTime | -12 | End time, ` for open-ended
//@return | 11 | Server type(s) to route to
//@desc
//RDB if the range reaches into today, HDB if it reaches before today, both if it spans the boundary
//@desc
.oq.gw.chooseServers:{[sTime;eTime]
 boundary:.oq.gw.todayStart[];
 needsRDB:$[eTime~`;1b;eTime>=boundary];
 needsHDB:$[sTime~`;1b;sTime<boundary];
 raze (needsHDB#enlist `hdb),needsRDB#enlist `rdb
 };

//@func   | .oq.gw.query
//@param  | table  | -11 | Table to query
//@param  | sCols  | 0   | Columns to return, ` for all
//@param  | sTime  | -12 | Start time (UTC), ` for open-ended
//@param  | eTime  | -12 | End time (UTC), ` for open-ended
//@param  | symb   | 0   | Sym or sym-pattern filter, ` for all
//@param  | whereC | 0   | Extra where-clause list, ` for none
//@desc
//Client entry point (called as an async message on the gateway): routes and queues the query
//@desc
.oq.gw.query:{[table;sCols;sTime;eTime;symb;whereC]
 serverType:.oq.gw.chooseServers[sTime;eTime];
 call:(`.oq.query.query;table;sCols;sTime;eTime;symb;whereC);
 .util.gw.asyncExec[call;serverType];
 };

//@func   | .oq.gw.symRoster
//@param  | table | -11 | Table to scan
//@desc
//Client entry point (called as an async message on the gateway): routes
//.oq.query.symRoster to the HDB only. Unlike .oq.gw.query, this doesn't
//route by time range - a symbol/exchange roster barely changes intraday,
//so the last EOD-promoted day on the HDB is sufficient and this avoids
//needing the RDB to be up too (.util.gw.asyncExec rejects a query up front
//if any requested server type has zero active connections).
//
//table is passed enlisted, not bare - `(`.oq.query.symRoster;table)` with
//table a plain symbol atom collapses to a homogeneous 2-item SYMBOL VECTOR
//(both elements are type -11h), not a general/mixed list, since q only
//keeps a list "general" (0h) when its element types can't unify. .perm.
//readOnlyTrp's functional-form detection (core/utils/perm.q) needs a
//general list to recognise "call the first element as a function" - a
//collapsed symbol vector looks like plain data instead and fails with a
//content-free 'type deep inside reval. Enlisting table (a LIST, not an
//atom) makes the two elements permanently un-unifiable, forcing 0h.
//@desc
.oq.gw.symRoster:{[table]
 .util.gw.asyncExec[(`.oq.query.symRoster;enlist table);enlist`hdb];
 };

//@func   | .oq.gw.econCal
//@param  | sD   | -14 | Start date (inclusive)
//@param  | eD   | -14 | End date (inclusive)
//@param  | ctys | 11  | Country symbols to keep, empty = all
//@param  | imps | 11  | Importance symbols to keep, empty = all
//@param  | cats | 11  | Category symbols to keep, empty = all
//@desc
//Client entry point for the Economic Calendar page's filtered range query
//(.oq.query.econCal, modules/ingest/calendar/q/query.q) - routed to the
//HDB only, same reasoning as .oq.gw.symRoster but for a different cause:
//econCal is a pure batch-scraped archive (modules/ingest/calendar/), no
//live feed and no RDB at all, ever - there's no "today" leg to reach for.
//Unlike .oq.gw.query/.oq.gw.symRoster's table-name args, sD/eD are DATE
//atoms and ctys/imps/cats are (possibly empty) SYMBOL VECTORS, never bare
//symbol atoms - the call list can't accidentally collapse into a
//homogeneous vector the way .oq.gw.symRoster's could (see its own comment),
//so no enlist-wrapping is needed here.
//@desc
.oq.gw.econCal:{[sD;eD;ctys;imps;cats]
 .util.gw.asyncExec[(`.oq.query.econCal;sD;eD;ctys;imps;cats);enlist`hdb];
 };

//@func   | .oq.gw.brkSuite
//@param  | lookbackDays | -7 | Window size in days
//@param  | minTrades    | -7 | Minimum trade count for a provider to appear in ranked tables
//@param  | topN         | -7 | Row cap for every ranked/leaderboard table
//@desc
//Client entry point for the Broker Tech main dashboard
//(.brk.api.suite, modules/analytics/brokerTech/api.q) - routed to the
//HDB only, same reasoning as .oq.gw.econCal: retail_hdb (the standalone
//brokerTech_hdb this once also ran on has been decommissioned - see
//modules/analytics/brokerTech/README.md) is a pure batch analytics HDB,
//no live feed, no RDB leg ever - routed through this gw purely for
//System > Query Mon visibility/benchmarking, not to fix a functional
//gap (user request, same rationale as econCal).
//None of the 12 .oq.gw.brk* calls risk the 2-element functional-form
//symbol-collapse gotcha (see .oq.gw.symRoster's own comment) - every
//call list here has either 3+ elements or, where it has exactly 2
//(brkAiRisk/brkVfdt/brkProfit/brkChurn), a symbol paired with a LONG,
//never two elements of the same atomic type - so none need enlist-wrapping.
//@desc
.oq.gw.brkSuite:{[lookbackDays;minTrades;topN]
 .util.gw.asyncExec[(`.brk.api.suite;lookbackDays;minTrades;topN);enlist`hdb];
 };

//@func   | .oq.gw.brkCluster
//@param  | lookbackDays | -7 | Window size in days
//@param  | k            | -7 | Number of k-means clusters
//@param  | minTrades    | -7 | Minimum trade count to include a provider
//@desc
//Client entry point for the Client Clusters page (.brk.api.cluster)
//@desc
.oq.gw.brkCluster:{[lookbackDays;k;minTrades]
 .util.gw.asyncExec[(`.brk.api.cluster;lookbackDays;k;minTrades);enlist`hdb];
 };

//@func   | .oq.gw.brkSegment
//@param  | lookbackDays | -7 | Window size in days
//@param  | minTrades    | -7 | Minimum trade count to include a provider
//@desc
//Client entry point for the Trader Segments page (.brk.api.segment)
//@desc
.oq.gw.brkSegment:{[lookbackDays;minTrades]
 .util.gw.asyncExec[(`.brk.api.segment;lookbackDays;minTrades);enlist`hdb];
 };

//@func   | .oq.gw.brkCcy
//@param  | lookbackDays | -7  | Window size in days
//@param  | ccy          | -11 | Symbol to profile
//@desc
//Client entry point for the CCY page (.brk.api.ccy)
//@desc
.oq.gw.brkCcy:{[lookbackDays;ccy]
 .util.gw.asyncExec[(`.brk.api.ccy;lookbackDays;ccy);enlist`hdb];
 };

//@func   | .oq.gw.brkSsi
//@param  | lookbackDays | -7  | Window size in days
//@param  | topN         | -7  | Number of most-traded symbols in the "Pairs" grouping
//@param  | drillSymbol  | -11 | Symbol for the per-broker "Brokers" drill-down
//@desc
//Client entry point for the SSI page (.brk.api.ssi)
//@desc
.oq.gw.brkSsi:{[lookbackDays;topN;drillSymbol]
 .util.gw.asyncExec[(`.brk.api.ssi;lookbackDays;topN;drillSymbol);enlist`hdb];
 };

//@func   | .oq.gw.brkMargin
//@param  | lookbackDays | -7  | Window size in days
//@param  | brokerTag    | -11 | Broker filter, ` for none
//@desc
//Client entry point for the Book Margin / Profit & Loss pages (.brk.api.margin)
//@desc
.oq.gw.brkMargin:{[lookbackDays;brokerTag]
 .util.gw.asyncExec[(`.brk.api.margin;lookbackDays;brokerTag);enlist`hdb];
 };

//@func   | .oq.gw.brkAiRisk
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Predicted Risk Score page (.brk.api.aiRisk)
//@desc
.oq.gw.brkAiRisk:{[lookbackDays]
 .util.gw.asyncExec[(`.brk.api.aiRisk;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.brkVfdt
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Adaptive Toxicity Classifier page (.brk.api.vfdt)
//@desc
.oq.gw.brkVfdt:{[lookbackDays]
 .util.gw.asyncExec[(`.brk.api.vfdt;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.brkProfit
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Predicted Profitability Score page (.brk.api.profit)
//@desc
.oq.gw.brkProfit:{[lookbackDays]
 .util.gw.asyncExec[(`.brk.api.profit;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.brkHourly
//@param  | lookbackDays  | -7  | Window size in days feeding the backtest
//@param  | lookbackWeeks | -7  | Number of weeks of same-hour history behind the seasonal forecast
//@param  | testDays      | -7  | Walk-forward backtest length in days
//@param  | zCut          | -9  | Z-score cutoff flagging an hour as anomalous
//@param  | dateSel       | -14 | Date to compare predicted-vs-actual for, 0Nd for latest available
//@desc
//Client entry point for the Predicted Time of Trading page (.brk.api.hourly)
//@desc
.oq.gw.brkHourly:{[lookbackDays;lookbackWeeks;testDays;zCut;dateSel]
 .util.gw.asyncExec[(`.brk.api.hourly;lookbackDays;lookbackWeeks;testDays;zCut;dateSel);enlist`hdb];
 };

//@func   | .oq.gw.brkVolume
//@param  | lookbackDays | -7  | Window size in days
//@param  | brokerTag    | -11 | Broker filter, ` for none
//@desc
//Client entry point for the Volume page (.brk.api.volume)
//@desc
.oq.gw.brkVolume:{[lookbackDays;brokerTag]
 .util.gw.asyncExec[(`.brk.api.volume;lookbackDays;brokerTag);enlist`hdb];
 };

//@func   | .oq.gw.brkChurn
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Predicted Client Attrition page (.brk.api.churn)
//@desc
.oq.gw.brkChurn:{[lookbackDays]
 .util.gw.asyncExec[(`.brk.api.churn;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.ttReport
//@param  | signalId     | -7 | Account to profile
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Trader Tools per-account dashboard
//(.oq.tt.api.report, modules/analytics/traderTools/api.q) - routed to
//the HDB only, same reasoning as .oq.gw.brkSuite: retail_hdb is a pure
//batch analytics HDB, no live feed, no RDB leg ever. 3-element call
//list (function symbol + 2 longs) - no risk of the 2-element functional-
//form symbol-collapse gotcha (see .oq.gw.symRoster's own comment).
//@desc
.oq.gw.ttReport:{[signalId;lookbackDays]
 .util.gw.asyncExec[(`.oq.tt.api.report;signalId;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.ttRoster
//@param  | lookbackDays | -7 | Window size in days
//@param  | minTrades    | -7 | Minimum trade count for an account to appear
//@param  | topN         | -7 | Row cap, most active first
//@desc
//Client entry point for the Trader Tools account picker
//(.oq.tt.api.roster, modules/analytics/traderTools/api.q).
//@desc
.oq.gw.ttRoster:{[lookbackDays;minTrades;topN]
 .util.gw.asyncExec[(`.oq.tt.api.roster;lookbackDays;minTrades;topN);enlist`hdb];
 };

//@func   | .oq.gw.srvOverview
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Surveillance Overview page (.srv.api.overview,
//modules/analytics/surveillance/api.q) - routed to the HDB only, same
//reasoning as the rest of the retail_gw suite: retail_hdb is a pure
//batch analytics HDB, no RDB leg ever.
//@desc
.oq.gw.srvOverview:{[lookbackDays]
 .util.gw.asyncExec[(`.srv.api.overview;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.srvWashTrading
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Wash Trading page (.srv.api.washTrading)
//@desc
.oq.gw.srvWashTrading:{[lookbackDays]
 .util.gw.asyncExec[(`.srv.api.washTrading;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.srvChurning
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Churning page (.srv.api.churning)
//@desc
.oq.gw.srvChurning:{[lookbackDays]
 .util.gw.asyncExec[(`.srv.api.churning;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.srvMarkingClose
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the Marking the Close page (.srv.api.markingClose)
//@desc
.oq.gw.srvMarkingClose:{[lookbackDays]
 .util.gw.asyncExec[(`.srv.api.markingClose;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.srvHedging
//@param  | lookbackDays | -7 | Window size in days
//@desc
//Client entry point for the FIFO / Anti-Hedging page (.srv.api.hedging)
//@desc
.oq.gw.srvHedging:{[lookbackDays]
 .util.gw.asyncExec[(`.srv.api.hedging;lookbackDays);enlist`hdb];
 };

//@func   | .oq.gw.init
//@desc
//Full startup sequence for a gw process: registers the RDB and HDB
//backends utils/gateway.q's fan-out engine routes to. Reads its own
//params from .util.start.CLP so callers (init.q/initFromCfg.q) don't need
//to know which CLI params a gw needs.
//@desc
.oq.gw.init:{[]
 .util.servers.add `$.util.start.CLP[`rdbaddr][`val];
 .util.servers.add `$.util.start.CLP[`hdbaddr][`val];
 .util.log.ex[`INFO;`.oq.gw.init]"Gateway started: ",string .util.start.CLP[`name][`val];
 };

.oq.info.gw.loaded:1b;
