//====================================================================
// modules/analytics/traderTools/api.q
//
// Dashboard entry points for traderTools - one window pull per call
// (via .brk.src.trade, see traderTools.q's header for why), then every
// .oq.tt.* panel function runs off that same in-memory table. Mirrors
// brokerTech's api.q convention exactly: guard-first, never `signal to
// the caller - a guard failure returns (enlist`err)!enlist "message" so
// the gateway/Node side can surface it as a 503 instead of crashing the
// async gw pipe.
//====================================================================
.oq.tt.info.api.loaded:0b;

//@func  | .oq.tt.api.priv.kind
//@param  | sigId | -7 | account
//@desc
// `manual`bot`unknown from the trader's own myfxbook tags; mql5 has none.
//@desc
.oq.tt.api.priv.kind:{[sigId]
 if[sigId<o:`long$.brk.src.FXBOOK_OFFSET; :`unknown];
 g:string first exec tags from brokerage_myfxbook where systemId=sigId-o;
 m:g like "*Manual*"; b:g like "*Automated*";
 $[m and not b;`manual; b and not m;`bot; `unknown]};

//@func  | .oq.tt.api.priv.insights
//@desc
// insights.q on this window. The track-record check is left out: it grades an
// account's FIRST 50 trades, and a lookback window may start years later.
//@desc
.oq.tt.api.priv.insights:{[t;sigId]
 r:.oq.tt.ins.run[t;.oq.tt.api.priv.kind sigId];
 r[`insights]:select from r[`insights] where id<>`record;
 r};

//@func  | .oq.tt.api.report
//@param  | sigId        | -7 | Account to profile (brokerTech's synthesized (platform;acctId) id)
//@param  | lookbackDays | -7 | Window size in days
//@desc
// The single-account dashboard page: headline summary, equity curve +
// drawdown, holding-period style mix, instrument mix, hour-of-day/
// day-of-week pattern, martingale ratio, and first-half/second-half
// persistence - everything scoped to one signalId.
//@desc
.oq.tt.api.report:{[sigId;lookbackDays]
 if[not `loaded in key `.oq.tt.info; :(enlist `err)!enlist "traderTools.q not loaded on this hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 lookbackDays:1|lookbackDays;
 // 1) sDate/eDate folded into one 2-element local (dr) - a lambda is
 // capped at 8 total parameters+locals in this kdb+ build (see
 // .oq.tt.summary's own comment); this keeps report at exactly 8 (2
 // params + dr,w,t,platform,eq,dd).
 // 2) the parameter is `sigId`, NOT `signalId` - `trade`/.brk.src.trade
 // already has a `signalId` COLUMN, and a functional select's where-
 // clause resolves a bare name against the table's own columns before
 // the enclosing function's parameters/locals of the same name - `where
 // signalId=signalId` would silently compare the column to itself
 // (always true) and return the whole window instead of filtering to
 // one account. Confirmed the hard way: this exact bug shipped first,
 // passed every panel-function test individually, and only surfaced as
 // "every account returns the full 3.9M-row book" once wired end to end.
 dr:(((last .Q.PV)-lookbackDays)|first .Q.PV; last .Q.PV);
 w:.brk.executed .brk.src.trade[dr 0;dr 1];
 t:select from w where signalId=sigId;
 if[0=count t; :(enlist `err)!enlist "no executed trades for this account in the selected window"];
 platform:`mql`fxbook (sigId>=`long$.brk.src.FXBOOK_OFFSET);
 eq:.oq.tt.equityCurve t;
 dd:.oq.tt.drawdown eq;
 // maxDrawdown/currentDrawdown above are already computed off the FULL
 // eq - only now, after that, do we shrink eq/dd`series for the chart
 // payload itself (see .oq.tt.downsample's header for why: an unsampled
 // series here is what was blanking the dashboard on real accounts).
 // Reuses the eq/dd names rather than adding new ones - this function is
 // already at the 8-total-names cap (see the comment above).
 dd[`series]:.oq.tt.downsample[dd`series;500];
 eq:.oq.tt.downsample[eq;500];
 `meta`summary`equityCurve`drawdown`styleBreakdown`symbolBreakdown`hourOfDay`dayOfWeek`martingale`persistence`insights!(
   `signalId`platform`acctId`sDate`eDate`lookbackDays`nTradeRows!
     (sigId; platform; sigId-`long$.brk.src.FXBOOK_OFFSET*platform=`fxbook;
      dr 0; dr 1; lookbackDays; count t);
   .oq.tt.summary t;
   eq;
   dd;
   .oq.tt.styleBreakdown t;
   .oq.tt.symbolBreakdown t;
   .oq.tt.hourOfDay t;
   .oq.tt.dayOfWeek t;
   .oq.tt.martingale t;
   .oq.tt.persistence t;
   .oq.tt.api.priv.insights[t;sigId])};

//@func  | .oq.tt.api.roster
//@param  | lookbackDays | -7 | Window size in days
//@param  | minTrades    | -7 | Minimum trade count for an account to appear
//@param  | topN         | -7 | Row cap, most active first
//@desc
// Every active account in the window (signalId/platform/acctId/nTrades/
// netProfit/winRate/lastTrade), sorted by trade count - feeds the
// dashboard's account picker. Always the full unfiltered-by-selection
// roster (CCY/SSI's own "always fetch the full population" convention),
// so picking one account never shrinks the picker's own options.
//@desc
.oq.tt.api.roster:{[lookbackDays;minTrades;topN]
 if[not `loaded in key `.oq.tt.info; :(enlist `err)!enlist "traderTools.q not loaded on this hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 lookbackDays:1|lookbackDays;
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 w:.brk.executed .brk.src.trade[sDate;eDate];
 if[0=count w; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 r:0!select nTrades:count i, netProfit:sum profit, winRate:avg profit>0, lastTrade:max closeTime
   by signalId from w;
 r:update platform:`mql`fxbook (signalId>=`long$.brk.src.FXBOOK_OFFSET) from r;
 r:update acctId:signalId-`long$.brk.src.FXBOOK_OFFSET*platform=`fxbook from r;
 r:select from r where nTrades>=minTrades;
 `meta`accounts!(
   `sDate`eDate`lookbackDays`minTrades`nAccounts!(sDate;eDate;lookbackDays;minTrades;count r);
   topN#`nTrades xdesc r)};

.oq.tt.info.api.loaded:1b;
