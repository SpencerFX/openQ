//====================================================================
// Directory: modules/analytics/surveillance/api.q
//
// About:
// Named q entry points behind openDash's /api/surveillance* routes - one
// function per dashboard page, same shape and window-pull convention as
// modules/analytics/brokerTech/api.q (.brk.api.*): a lookbackDays window
// pull via .brk.src.trade/.brk.src.equity/.brk.src.sig, a handful of
// .srv.* calls, one dict back. Dispatched through .oq.gw.srv* (core/gw.q)
// so this traffic shows up in System > Query Mon like every other suite.
//
// Loaded on retail_hdb (cfg_proc/modules/retail/hdb.json) AFTER
// brokerTech.q/brokerTechSourceR.q/api.q AND surveillance.q, since every
// function here calls both .brk.src.*/.brk.executed and .srv.detect.*/
// .srv.alert.*.
//
// Namespaces:
//   .srv.api.* - one function per /api/surveillance* page
//====================================================================
.srv.info.api.loaded:0b;

//@func   | .srv.api.overview
//@param  | lookbackDays | -7 | Window size in days, ending at the newest partition
//@return | 99 | `meta`alerts`byKind`bySeverity`topAccounts dict
//@desc
// Surveillance Overview page: the combined, ranked alert feed across
// every detector, plus rollups by pattern and severity, and the accounts
// appearing in the most distinct alerts (the actual review priority
// list for a compliance analyst).
//@desc
.srv.api.overview:{[lookbackDays]
 if[not `loaded in key `.srv.info; :(enlist `err)!enlist "surveillance.q not loaded on retail_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 w:.brk.executed wAll;
 eq:.brk.src.equity[sDate;eDate];
 s:0!.brk.src.sig[];
 nm:`signalId xkey s;
 addName:{[nm;t] $[`signalId in cols t; (0!t) lj nm; t]};

 alerts:addName[nm;] .srv.alert.all[w;eq];
 byKind:0!select nAlerts:count i, nAccounts:count distinct signalId by kind,severity from alerts;
 bySeverity:0!select nAlerts:count i by severity from alerts;
 topAccounts:addName[nm;] 25 sublist `nPatterns xdesc 0!select nPatterns:count distinct kind,
     nAlerts:count i, kinds:distinct kind by signalId from alerts;

 `meta`alerts`byKind`bySeverity`topAccounts!(
   `sDate`eDate`nPartitions`nTradeRows`nAlerts`nAccountsFlagged`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count alerts; count distinct alerts`signalId; lookbackDays);
   250 sublist `severity`kind xasc alerts;
   byKind;
   bySeverity;
   topAccounts)
 };

//@func   | .srv.api.washTrading
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`pairs`coordinated dict
//@desc
// Wash Trading page: matched-pair detail plus the coordinated-ring rollup.
//@desc
.srv.api.washTrading:{[lookbackDays]
 if[not `loaded in key `.srv.info; :(enlist `err)!enlist "surveillance.q not loaded on retail_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 w:.brk.executed wAll;
 s:0!.brk.src.sig[];
 nmA:`sidA xkey select sidA:signalId, nameA:name from s;
 nmB:`sidB xkey select sidB:signalId, nameB:name from s;

 pairs:(.srv.detect.washTrading w) lj nmA;
 pairs:pairs lj nmB;
 coord:.srv.detect.coordinatedAccounts w;
 coord:coord lj `signalId xkey select signalId,name from s;

 `meta`pairs`coordinated!(
   `sDate`eDate`nPartitions`nTradeRows`nPairs`nCoordinated`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count pairs; count coord; lookbackDays);
   `nMatches xdesc pairs;
   `nCounterparties xdesc coord)
 };

//@func   | .srv.api.churning
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`accounts dict
//@desc
// Churning page: per-account turnover/cost-drag detail.
//@desc
.srv.api.churning:{[lookbackDays]
 if[not `loaded in key `.srv.info; :(enlist `err)!enlist "surveillance.q not loaded on retail_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 w:.brk.executed wAll;
 eq:.brk.src.equity[sDate;eDate];
 s:0!.brk.src.sig[];
 nm:`signalId xkey s;

 accounts:(0!.srv.detect.churning[w;eq]) lj nm;

 `meta`accounts!(
   `sDate`eDate`nPartitions`nTradeRows`nFlagged`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count accounts; lookbackDays);
   `costDragPct xdesc accounts)
 };

//@func   | .srv.api.markingClose
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`accounts dict
//@desc
// Marking the Close page: per-account rollover-clustering detail.
//@desc
.srv.api.markingClose:{[lookbackDays]
 if[not `loaded in key `.srv.info; :(enlist `err)!enlist "surveillance.q not loaded on retail_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 w:.brk.executed wAll;
 s:0!.brk.src.sig[];
 nm:`signalId xkey s;

 accounts:(0!.srv.detect.markingClose w) lj nm;

 `meta`accounts`rolloverUTCMinOfDay`rolloverWindowMin!(
   `sDate`eDate`nPartitions`nTradeRows`nFlagged`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count accounts; lookbackDays);
   `liftRatio xdesc accounts;
   .srv.cfg`rolloverUTCMinOfDay;
   .srv.cfg`rolloverWindowMin)
 };

//@func   | .srv.api.hedging
//@param  | lookbackDays | -7 | Window size in days
//@return | 99 | `meta`violations dict
//@desc
// FIFO / Anti-Hedging page: direct rule-check detail (NFA Compliance Rule 2-43(b)).
//@desc
.srv.api.hedging:{[lookbackDays]
 if[not `loaded in key `.srv.info; :(enlist `err)!enlist "surveillance.q not loaded on retail_hdb"];
 if[0=count .Q.PV; :(enlist `err)!enlist "no partitions under the retail hdbroot"];
 eDate:last .Q.PV;
 sDate:(eDate-lookbackDays) | first .Q.PV;
 wAll:.brk.src.trade[sDate;eDate];
 if[0=count wAll; :(enlist `err)!enlist "no trade rows in the window - widen lookbackDays"];
 w:.brk.executed wAll;
 s:0!.brk.src.sig[];
 nm:`signalId xkey s;

 violations:(.srv.detect.hedgingViolations w) lj nm;

 `meta`violations!(
   `sDate`eDate`nPartitions`nTradeRows`nViolations`nAccounts`lookbackDays!(
     sDate; eDate; count .Q.PV; count w; count violations; count distinct violations`signalId; lookbackDays);
   `overlapMin xdesc violations)
 };

.srv.info.api.loaded:1b;
