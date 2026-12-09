//====================================================================
// Directory: core/config.q
//
// About:
// Minimal example process configuration: command-line parameters each
// process role needs, with sensible defaults. A real deployment would
// likely replace this with a proper process registry, but for a single
// tp/rdb/hdb/gw/cep set this flat set of params is all that's needed -
// see rdb.q's .oq.rdb.connectToTP, cep.q's .oq.cep.connectSource, and
// init.q for how they're consumed.
//
// Namespaces:
//   (none of its own - registers every role's CLI params via
//   .util.start.add)
//====================================================================
.oq.info.config.loaded:0b;

.util.start.add[`tplogdir;0b;"*";1b;1b;""];
.util.start.add[`hdbroot;0b;"*";1b;1b;"hdb"];
.util.start.add[`tpaddr;0b;"*";1b;1b;":localhost:5010"];
.util.start.add[`rdbaddr;0b;"*";1b;1b;":localhost:5011"];
.util.start.add[`rdbaddr2;0b;"*";1b;1b;""];
.util.start.add[`hdbaddr;0b;"*";1b;1b;":localhost:5012"];
.util.start.add[`eqhdbaddr;0b;"*";1b;1b;":localhost:5090"];
.util.start.add[`bmode;0b;"I";1b;1b;0i];
.util.start.add[`srcaddr;0b;"*";1b;1b;":localhost:5010"];
.util.start.add[`cepscript;0b;"*";1b;1b;""];
.util.start.add[`idbroot;0b;"*";1b;1b;"idb"];
.util.start.add[`checkpointfreq;0b;"*";1b;1b;"0D00:02:00"];
.util.start.add[`schema;0b;"*";1b;1b;"../schemas/schema.q"];
.util.start.add[`hkscript;0b;"*";1b;1b;""];
.util.start.add[`hkfreq;0b;"*";1b;1b;"0D00:01:00"];
.util.start.add[`idbaddr;0b;"*";1b;1b;""];
.util.start.add[`eodTriggerTime;0b;"*";1b;1b;"08:30:00.000"];
// which UTC day a scheduled EOD promotes, relative to .z.d at trigger time
// (see modules/ingest/yfinance/q/eod_housekeeping.q). 0 = "today"; -1 =
// "the day that just closed" (fx_m1_yfinance, whose 24x5 day ends only at
// 00:00 UTC). Raw string, "J"$-parsed by the hkscript. MUST be registered
// here or .oq.cfg.merge lands it in .util.start.params but .util.start.
// refresh never promotes it into .util.start.CLP - the hkscript then reads
// a null and silently falls back to 0.
.util.start.add[`eodDayOffset;0b;"*";1b;1b;"0"];
// -d1HdbAddr: the sibling daily table's HDB to notify after a promote,
// alongside -hdbaddr (see eod_housekeeping.q's .oq.hk.notifyHdbReload).
// Only meaningful when -d1Table is set. MUST be registered here (same
// reason as eodDayOffset above).
.util.start.add[`d1HdbAddr;0b;"*";1b;1b;""];
// -d1Table: the sibling daily table eod_housekeeping.q's .oq.hk.rollupD1
// derives from each promoted m1 day (futures/rateIndices housekeeping.json).
// Was used by those configs but never registered here until 2026-12-01, so
// it was silently dropped and the rollup never ran (futures_d1 empty from
// 09.05, rateIndices_d1 from 09.04). MUST be registered here (same reason
// as eodDayOffset above).
.util.start.add[`d1Table;0b;"*";1b;1b;""];
// -eodSplitRule: which date-splitting promote eod_housekeeping.q sends the
// idb (core/eodSplit.q). "" = the default (eodDayOffset -1 modules split by
// timestamp, offset-0 modules use .oq.idb.eod); "session" = date each bar
// by the first weekday whose -eodTriggerTime is after barTime, merging late
// bars into their own earlier day (eq_m1_yfinance, 2026-12-01); "arrival"
// / "barTime" = date by that column, duplicates removed (2026-12-07). MUST be
// registered here (same reason as eodDayOffset above).
.util.start.add[`eodSplitRule;0b;"*";1b;1b;""];
.util.start.add[`fhscript;0b;"*";1b;1b;""];
// how often modules/analytics/report/cep.q's .report.refreshSafe timer
// recomputes the cross-module Desk Risk & TCA report. Each refresh re-reads
// the whole trading day's staged rows and re-runs .markout.calc/.impact.calc
// from scratch (transient GBs), so 1-minute was far too aggressive for a
// point-in-time risk view. Raw timespan string, "N"$-parsed; "" / bad ->
// 0D00:05:00. MUST be registered here (same reason as eodDayOffset above).
.util.start.add[`reportFreq;0b;"*";1b;1b;"0D00:05:00"];
.util.start.add[`genFreq;0b;"*";1b;1b;""];
.util.start.add[`eodDate;0b;"*";1b;1b;""];
// mon tickerplant hosting the central `logs table (schemas/schema_mon.q).
// When set, every process loads utils/logToTab.q and forwards a copy of
// each of its own log lines there (see that file). "" disables it; the mon
// tp itself is skipped by init so it never publishes into its own feed.
.util.start.add[`logtabaddr;0b;"*";1b;1b;":localhost:5020"];
// opt-in for a tp with no EOD housekeeping process to call
// .oq.tp.rotateDaily itself, off a plain midnight-UTC timer rather than
// an EOD-triggered IPC call (see core/tp.q's .oq.tp.dailyTimerInit) - 1
// for default/massive/spread; left unset (0) for mon/markout/
// primefinance/the yfinance m1 modules, which already get the call from
// their own housekeeping process and would otherwise rotate twice.
.util.start.add[`dailyRotate;0b;"I";1b;1b;0i];

.oq.info.config.loaded:1b;
