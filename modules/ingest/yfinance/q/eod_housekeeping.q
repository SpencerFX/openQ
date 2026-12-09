//====================================================================
// Directory: modules/ingest/yfinance/q/eod_housekeeping.q
//
// About:
// -hkscript for a yfinance m1 module's housekeeping process: a wall-clock
// timer that triggers the SAME EOD promotion .oq.idb.eod[dt] performs
// (final pivot-and-harvest, promote a day's segments into the real dated
// HDB partition, clear -idbroot so the next day restarts at segment 0) -
// called directly via IPC on the already-running idb process (-idbaddr),
// NOT by spawning a separate standalone eod.q process.
//
// ONE script, both pipelines - eq_m1_yfinance AND fx_m1_yfinance (and any
// future yfinance m1 table) point their housekeeping.json -hkscript here.
// It never names a table: .oq.hk.table is .oq.schema.tables[] (exactly
// the one table this process's -name <table>_housekeeping resolves to -
// same procType/-name mechanism schema_yfinance.q's header documents), so
// nothing below is eq- or fx-specific beyond the two -params that differ:
//
//   -eodDayOffset  which UTC day to promote, relative to .z.d at trigger:
//                  0  (default, absent from JSON) = "today" - correct when
//                       every bar for the day is already in by the trigger
//                       time. eq_m1_yfinance: HKEX (16:00 HKT / 08:00 UTC)
//                       closes LATER in absolute UTC than Tokyo/Nikkei
//                       (15:30 JST / 06:30 UTC), so one trigger 30 min past
//                       HKEX's close (-eodTriggerTime 08:30 UTC) sees both
//                       venues' full day and nothing more will arrive.
//                  -1 fx_m1_yfinance: FX trades ~24x5, so there is NO
//                       time-of-day before 24:00 UTC when "today" is done -
//                       promoting .z.d would always truncate the tail.
//                       Instead promote the day that just CLOSED, on the
//                       first tick past -eodTriggerTime (00:00:00 UTC - the
//                       FX day ends exactly at the UTC boundary, so no
//                       buffer; same "EOD at 00:00:00 UTC" setting as
//                       modules/mon/) the next morning. By then .z.d has
//                       already rolled, so the target is .z.d - 1.
//   -eodTriggerTime earliest UTC time-of-day the promote may fire (see above).
//
// Deliberately NOT the dashboard's "Run EOD" path (core/eod.q): that one
// reads -idbroot's segments WITHOUT clearing them afterward (see its own
// header - a read-only promote, safe to run manually / for backfill but
// not meant to be looped), so a long-running idb that keeps pivoting into
// the same numbering sequence across a day boundary would have its stale
// segments re-promoted (duplicated) into the next day's partition too.
// .oq.idb.eod avoids that entirely: pivot+read+promote+clear happen as
// one atomic step inside the process that owns -idbroot and the rdb pair,
// with no window for a fresh segment to land mid-promotion the way an
// external orchestrator reading-then-clearing separately would have.
//
// Idempotency is checked against a small marker FILE this script writes
// itself right after a successful .oq.idb.eod call - NOT "does the target
// partition directory already exist", which sounds equivalent but isn't:
// .Q.chk (see load_yfinance.q / schema_yfinance.q headers) stubs an EMPTY
// <table> directory into every sibling table's partitions that lack one,
// so a date can already have a real (empty, unrelated) <table> directory
// on disk from that stubbing alone, well before this script ever runs -
// confirmed directly against the real HDB before relying on directory-
// existence, which would have silently and permanently skipped that
// date's real EOD forever. A dedicated marker (under -hdbroot/.eod_markers/
// <date>, a NON-date-named sibling dir kdb+'s partition scan skips - a
// plain file inside a date partition breaks the HDB loader outright)
// survives a housekeeping restart the same way a directory check would,
// without that false-positive risk.
//====================================================================
system "l ../schemas/schema_yfinance.q";
system "l ../core/eodSplit.q";

// jobStatus tracking for the scheduled EOD promote (.oq.hk.run). Same
// best-effort contract as this file's own .util.log.ex calls: a process
// with no mon tickerplant handle still runs the EOD, it just doesn't get
// a `jobStatus` row. Guarded so a missing/broken jobStatus.q can never
// stop the housekeeping script loading - .oq.hk.run checks `run in key
// `.mon.job before using it and falls back to the plain promote.
@[{system "l ../modules/mon/jobStatus.q"};`;
  {[e].util.log.ex[`WARN;`eodHousekeeping]"jobStatus.q not loaded - scheduled EODs will run untracked: ",e}];

.oq.hk.info.eodHousekeeping.loaded:0b;

.oq.hk.idbAddr:`$.util.start.CLP[`idbaddr][`val];
.oq.hk.hdbRoot:.util.core.toHsym .util.start.CLP[`hdbroot][`val];
.oq.hk.eodTriggerTime:"T"$.util.start.CLP[`eodTriggerTime][`val];

// -hdbaddr is optional - the m1 table's own HDB to notify right after a
// successful promote, instead of waiting on its up-to-60s self-reload timer
// (core/hdb.q's .oq.hdb.checkReload). Absent => skip (unchanged behavior).
.oq.hk.hdbAddr:@[{`$.util.start.CLP[`hdbaddr][`val]};`;{[e]`}];
// -tpaddr is optional - this table's own tp, told to rotate its on-disk
// tplog right after a successful promote (core/tp.q's .oq.tp.rotateDaily)
// so each day gets a clean, dated boundary file instead of the tplog
// growing forever and every rdb restart replaying months of history (see
// core/tp.q's own header on .oq.tp.rotateDaily for the full story).
// Absent => skip, same as -hdbaddr above.
.oq.hk.tpAddr:@[{`$.util.start.CLP[`tpaddr][`val]};`;{[e]`}];
// same idea for -d1Table's own HDB, only meaningful when -d1Table is set
.oq.hk.d1HdbAddr:@[{`$.util.start.CLP[`d1HdbAddr][`val]};`;{[e]`}];
// -eodDayOffset is optional (gen_cfg.py only emits it when non-zero, e.g.
// fx's -1); absent / unparseable => 0 = promote .z.d. .oq.cfg.merge lands
// the JSON number as a string, so "J"$ it back.
.oq.hk.dayOffset:{o:@[{"J"$.util.start.CLP[`eodDayOffset][`val]};`;0N]; $[null o;0;o]}[];
// -eodSplitRule is optional: "session" (eq_m1_yfinance) sends the idb the
// session-dated, merging split promote (core/eodSplit.q .oq.hk.splitEodBy
// with .oq.hk.sessionDateFn on -eodTriggerTime, keys sym/barTime/exchange).
// "arrival" (fx, futures) and "barTime" (rateIndices), added 2026-12-07:
// date rows by that column's UTC date (arrival = `timestamp), with the same
// keys - removes the duplicate bars an rdb's tplog replay or a feeder's
// re-send puts in staging (futures/rateIndices 12.03: 2.5x and 15x).
// Not for options: its keys are different.
// Absent => ` (the offset-based choice in promote below, unchanged).
.oq.hk.splitRule:@[{`$.util.start.CLP[`eodSplitRule][`val]};`;{[e]`}];
if[not .oq.hk.splitRule in ``session`arrival`barTime;
  '"eod_housekeeping: unknown -eodSplitRule ",string .oq.hk.splitRule];

// -d1Table is optional - the sibling daily table to derive a (sym,
// exchange) OHLC rollup into from this date's just-promoted m1 partition,
// once .oq.idb.eod succeeds (see .oq.hk.rollupD1 below). Absent for
// eq_m1_yfinance deliberately: eq_d1_yfinance is NOT this repo's table
// (schema_eq.q's own header - a separate "stockData" project owns it),
// so nothing here may ever write to it. ` (null symbol) = disabled.
.oq.hk.d1Table:@[{`$.util.start.CLP[`d1Table][`val]};`;{[e]`}];

// the one table this <table>_housekeeping process owns, via the same
// -name resolution schema_yfinance.q uses (.oq.schema.tables[] -> exactly
// one entry for a *_housekeeping -name). Refuse to load rather than guess
// if that isn't true.
.oq.hk.owned:.oq.schema.tables[];
if[1<>count .oq.hk.owned;
  '"eod_housekeeping: -name must be <table>_housekeeping resolving to exactly one schema table, got: ",", " sv string .oq.hk.owned];
.oq.hk.table:first .oq.hk.owned;
.oq.hk.jobName:`$string[.oq.hk.table],"_eod_housekeeping";

.oq.hk.idbH:0Ni;
// set fresh by .oq.hk.run right before promote (below) reads it - promote
// is a real niladic function so it can't see .oq.hk.run's own `target`
// local, only true globals (see .oq.hk.run's own comment on why)
.oq.hk.priv.target:0Nd;

//@func   | .oq.hk.eodConnect
//@desc
//Reuses .oq.hk.idbH while it's a genuinely live handle (checked against
//key .z.W, not just non-null), else reopens via .util.ipc.hopen.
//@desc
.oq.hk.eodConnect:{[]
 if[(not null .oq.hk.idbH) and .oq.hk.idbH in key .z.W;:(::)];
 .oq.hk.idbH:@[.util.ipc.hopen;.oq.hk.idbAddr;
   {[a;e].util.log.ex[`WARN;`.oq.hk.eodConnect]"Could not connect to idb ",(string a)," for scheduled EOD: ",e;0Ni}[.oq.hk.idbAddr]];
 };

//@func   | .oq.hk.markerFile
//@param  | dt | date
//@return | -11 | hsym of dt's marker file under -hdbroot/.eod_markers
//@desc
//Written right after a successful .oq.idb.eod call for dt - the sole
//idempotency signal, so a housekeeping restart can't re-fire a promote
//for an already-published date (which would collide with
//.oq.save.publish's atomic rename). Lives under a NON-date-named sibling
//directory so the standard partitioned-directory scan skips it (see this
//file's header).
//@desc
.oq.hk.markerFile:{[dt] .Q.dd[.oq.hk.hdbRoot;] (`$".eod_markers";`$string dt)};

//@func   | .oq.hk.alreadyPromoted
//@param  | dt | date
//@return | -1 | true if .oq.hk.markerFile[dt] exists
//@desc
//The authoritative idempotency check - reads a marker this script itself
//controls (not internal state), so a housekeeping restart mid-day can't
//cause a duplicate .oq.idb.eod call.
//@desc
.oq.hk.alreadyPromoted:{[dt] not ()~key .oq.hk.markerFile[dt]};

//@func   | .oq.hk.hasForeignData
//@param  | dt | date
//@return | -1 | true if dt's .oq.hk.table partition already has real rows
//                from something OTHER than this script's own .oq.idb.eod
//@desc
//A second, independent safety check alongside .oq.hk.alreadyPromoted:
//that one only catches a date THIS script already promoted; this one
//catches a date something ELSE already populated first - concretely,
//modules/ingest/yfinance/ backfill.py + to_kdb.py (--cadence m1) as a
//historical bulk-loader, which can legitimately already cover -hdbroot's
//most recent dates (including "today"). Without this check, a scheduled
//.oq.idb.eod call would silently overwrite a fully legitimate, already-
//complete trading day's real data with whatever this book's own live
//idb/rdb pipeline happened to accumulate for the same date - which could
//be far less, or nothing at all, if the live feed only started partway
//through the day (or hasn't started yet). No marker file means THIS
//script never touched dt; real rows already present means someone/
//something else did.
//@desc
.oq.hk.hasForeignData:{[dt]
 p:.Q.dd[.oq.hk.hdbRoot;] (`$string dt;.oq.hk.table);
 if[()~key p;:0b];
 0<@[{count get .Q.dd[x;`sym]};p;{[e]0}]
 };

//@func   | .oq.hk.rollupD1
//@param  | dt | date
//@desc
//Only when -d1Table is set: derive dt's daily OHLC bar per (sym,
//exchange) from the m1 partition .oq.idb.eod[dt] just wrote, and write
//it into -d1Table's own partition for dt - same low-level writedown
//load_yfinance.q's writeCols uses (per-column `set`, a trailing `.d`,
//`p#` on sym), just reading the m1 columns straight off disk instead of
//from a staging CSV, since the data this derives from already landed one
//promote call ago. Replaces the old manual "re-fetch d1 history from
//Yahoo" path for any table that opts in (see this file's -d1Table
//comment above for why eq_m1_yfinance never does).
//
//2026-12-01: this had never actually run - -d1Table was not registered in
//core/config.q, so .oq.hk.d1Table was always null (futures_d1 empty from
//09.05, rateIndices_d1 from 09.04, filled only by manual backfills). Fixed
//two things it would then have hit: the d1 table is not defined in this
//process (the schema only defines the one table it owns), so the d1
//columns are the fixed d1 layout from schema_yfinance.q; and the m1 sym/
//exchange columns come off disk enumerated against -hdbroot's sym file,
//which this process has not loaded, so they are decoded through it.
//@desc
.oq.hk.rollupD1:{[dt]
 if[.oq.hk.d1Table=`;:(::)];
 dirM1:.Q.dd[.oq.hk.hdbRoot;] (`$string dt;.oq.hk.table);
 if[()~key dirM1;:(::)];
 S:get .Q.dd[.oq.hk.hdbRoot;`sym];
 m1c:`sym`barTime`open`high`low`close`volume`exchange;
 m1:flip m1c!{[d;S;c] v:get .Q.dd[d;c]; $[(type v) within 20 76h; S `long$v; v]}[dirM1;S] each m1c;
 if[0=count m1;:(::)];
 agg:0!select open:first open,high:max high,low:min low,close:last close,volume:sum volume by sym,exchange from `barTime xasc m1;
 // d1 layout shared by futures/rateIndices/fx_d1_yfinance (schema_yfinance.q)
 outT:`sym`open`high`low`close`volume`exchange xcols `sym xasc .Q.en[.oq.hk.hdbRoot;] agg;
 dirD1:.Q.dd[.oq.hk.hdbRoot;] (`$string dt;.oq.hk.d1Table);
 {[dirD1;outT;c] .Q.dd[dirD1;c] set outT c}[dirD1;outT] each cols outT;
 (`$(string dirD1),"/.d") set cols outT;
 .Q.dd[dirD1;`sym] set `p# get .Q.dd[dirD1;`sym];
 .util.log.ex[`INFO;`.oq.hk.rollupD1]"Wrote ",(string count outT)," daily bar(s) to ",(string .oq.hk.d1Table)," for ",string dt;
 };

//@func   | .oq.hk.notifyHdbReload
//@desc
//Best-effort: ask -hdbaddr (and -d1HdbAddr, if -d1Table is set) to reload
//right after a successful promote, rather than waiting on the HDB's own
//up-to-60s self-reload timer (core/hdb.q's .oq.hdb.checkReload). Deliberately
//SYNC, not .oq.save.notifyReload's async-then-close - confirmed directly
//(by watching the target hdb's own log) that a fire-and-forget async call
//immediately followed by hclose can drop the message before the OS has
//flushed it, exactly like jobStatus.q's .mon.job.priv.publish documents for
//the same async-then-exit shape. Sync blocks until .oq.hdb.loadHDB has
//actually run, so there's no such race; the reload itself only takes as
//long as a normal HDB load, and this runs once per promote, not per tick.
//An absent/unreachable address, or an error from the remote call, is a
//no-op here, never an error; the self-reload timer is still the fallback.
//@desc
.oq.hk.notifyHdbReload:{[]
 addrs:(.oq.hk.hdbAddr;$[.oq.hk.d1Table=`;`;.oq.hk.d1HdbAddr]) except `;
 {[a]
   h:@[.util.ipc.hopen;a;{[a;e].util.log.ex[`WARN;`.oq.hk.notifyHdbReload]"Could not reach hdb ",(string a)," to notify reload: ",e;0Ni}[a]];
   if[null h;:(::)];
   @[.util.ipc.sync[h];(`.oq.hdb.loadHDB;::);{[e].util.log.ex[`WARN;`.oq.hk.notifyHdbReload]"Failed to notify hdb to reload: ",e}];
   @[hclose;h;{}];
  } each addrs;
 };

//@func   | .oq.hk.notifyTpRotate
//@desc
//Best-effort, same shape as .oq.hk.notifyHdbReload above: asks -tpaddr to
//rotate its on-disk tplog right now (core/tp.q's .oq.tp.rotateDaily),
//giving each day a clean, dated boundary file instead of the tplog
//growing unbounded. An absent/unreachable address, or an error from the
//remote call, is a no-op here, never an error - a missed rotation just
//means that day's segments stay named the old way; nothing is lost.
//@desc
.oq.hk.notifyTpRotate:{[]
 if[.oq.hk.tpAddr=`;:(::)];
 h:@[.util.ipc.hopen;.oq.hk.tpAddr;{[a;e].util.log.ex[`WARN;`.oq.hk.notifyTpRotate]"Could not reach tp ",(string a)," to notify daily rotation: ",e;0Ni}[.oq.hk.tpAddr]];
 if[null h;:(::)];
 @[.util.ipc.sync[h];(`.oq.tp.rotateDaily;::);{[e].util.log.ex[`WARN;`.oq.hk.notifyTpRotate]"Failed to notify tp to rotate: ",e}];
 @[hclose;h;{}];
 };

//@func   | .oq.hk.run
//@desc
//Timer callback (registered on -hkfreq by .oq.hk.init, core/housekeeping.q):
//a no-op every tick except the first one, each day, where UTC time-of-day
//has passed -eodTriggerTime and the target day (.z.d + -eodDayOffset)
//isn't already promoted / already populated - then calls .oq.idb.eod on
//the live idb process (-idbaddr) and, only once that returns without
//error, writes the target day's marker file.
//@desc
.oq.hk.run:{[]
 target:.z.d+.oq.hk.dayOffset;
 if[(`time$.z.p)<.oq.hk.eodTriggerTime;:(::)];
 if[.oq.hk.alreadyPromoted[target];:(::)];
 if[.oq.hk.hasForeignData[target];
   .util.log.ex[`WARN;`.oq.hk.run]"Skipping scheduled EOD for ",(string target),": its ",(string .oq.hk.table)," partition already has real data from something other than this script (e.g. the historical backfill loader) - not overwriting. Discarding this pipeline's own staged idb data for the same window instead (see .oq.idb.discardStaged) and marking done.";
   .oq.hk.eodConnect[];
   $[null .oq.hk.idbH;
     .util.log.ex[`WARN;`.oq.hk.run]"Could not reach idb to discard staged data for ",(string target)," - it will keep accumulating unpromoted until this connects";
     @[.oq.hk.idbH;(`.oq.idb.discardStaged;::);{[e].util.log.ex[`WARN;`.oq.hk.run]"Failed to discard staged idb data for ",(string target),": ",e}]];
   @[{[dt] .oq.hk.markerFile[dt] set ()};target;{[e].util.log.ex[`WARN;`.oq.hk.run]"Failed to write skip-marker: ",e}];
   :(::)];
 .oq.hk.eodConnect[];
 if[null .oq.hk.idbH;:(::)];
 // the promote + marker write, as one niladic unit so .mon.job.run can
 // wrap it (RUNNING row on entry, SUCCESS/FAILED on exit -> the mon
 // `jobStatus` table -> the dashboard's JobStatus page). A signal from
 // here (idb returned `FAILED, or the marker write threw) leaves no
 // marker file, so the next tick retries the whole promote - unchanged
 // from before jobStatus tracking. jobStatus.q absent => run it plain.
 //
 // target has to reach promote via a real GLOBAL (.oq.hk.priv.target),
 // not a closure read of .oq.hk.run's own local - confirmed the hard way
 // in the mon copy of this script: `promote[target]` intending a
 // deferred, bound projection actually made a full, IMMEDIATE call (one
 // param, one arg), so promote ran - and could throw - while still
 // constructing @'s own argument, before @'s trap even existed, turning
 // the intended `@[f;x;errFn]` protected call into plain 2-arg indexing
 // with no protection. promote is genuinely niladic now, passed as a
 // plain function VALUE (no brackets), so `f[]` inside the wrapper is the
 // only place it runs, safely inside @'s protection.
 .oq.hk.priv.target:target;
 promote:{[]
   t:.oq.hk.priv.target;
   // Modules that promote YESTERDAY (eodDayOffset -1: fx, futures,
   // options) use the date-splitting promote (core/eodSplit.q): plain
   // .oq.idb.eod filed every staged row - tplog replays and, after an
   // outage, whole earlier days - under the one target date (options
   // 11.22/11.29, fx and futures 11.29; fixed 2026-11-30). Its "drop rows
   // dated before the target whose day already has data" rule is only
   // safe when the promote window covers whole UTC days behind the target,
   // so a pre-target row can only be a replay. Offset-0 modules (eq at
   // 08:30 UTC, rateIndices at 23:00 UTC) legitimately stage the previous
   // UTC day's rows, so they keep .oq.idb.eod.
   // eq (-eodSplitRule session, 2026-12-01): dated by trading session on
   // barTime instead, and rows for an earlier day that already has data
   // are merged (new bars only) rather than dropped - Yahoo's HKEX/Nikkei
   // closing-auction bars arrive the next morning, after their day's EOD.
   $[.oq.hk.splitRule=`session;
     .oq.hk.idbH (.oq.hk.splitEodBy;t;.oq.hk.sessionDateFn .oq.hk.eodTriggerTime;`sym`barTime`exchange);
     .oq.hk.splitRule in `arrival`barTime;
     .oq.hk.idbH (.oq.hk.splitEodBy;t;.oq.hk.colDateFn $[.oq.hk.splitRule=`arrival;`timestamp;`barTime];`sym`barTime`exchange);
     .oq.hk.dayOffset<0;
     .oq.hk.idbH (.oq.hk.splitEod;t);
     [r:.oq.hk.idbH (`.oq.idb.eod;t); if[`FAILED~r;'"idb .oq.idb.eod returned `FAILED"]]];
   .oq.hk.markerFile[t] set ();
   @[.oq.hk.rollupD1;t;{[e].util.log.ex[`WARN;`.oq.hk.rollupD1]"d1 rollup failed for ",(string t),": ",e}];
   // niladic - called with f[], not @[f;x;...], for the exact reason this
   // file's own header comment on `promote` explains: @[f;x;errFn] with a
   // niladic f is a rank error, not a protected call. Every step inside
   // .oq.hk.notifyHdbReload/.oq.hk.notifyTpRotate already traps its own
   // errors, so no wrapper is needed here at all.
   .oq.hk.notifyHdbReload[];
   .oq.hk.notifyTpRotate[];
   };
 ok:@[{[f] $[`run in key `.mon.job;.mon.job.run[.oq.hk.jobName;f];f[]]; 1b};promote;
   {[e].util.log.ex[`ERROR;`.oq.hk.run]"Scheduled EOD failed: ",e;0b}];
 if[not ok;:(::)];
 .util.log.ex[`INFO;`.oq.hk.run]"Scheduled EOD triggered for ",(string .oq.hk.table)," ",string target;
 };

.oq.hk.info.eodHousekeeping.loaded:1b;
