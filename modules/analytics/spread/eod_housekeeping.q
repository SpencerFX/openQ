//====================================================================
// Directory: modules/analytics/spread/eod_housekeeping.q
//
// About:
// -hkscript for the spread module's housekeeping process
// (cfg_proc/modules/spread/housekeeping.json): a wall-clock timer that
// promotes each completed UTC day's `spreadQuote` rows from the running
// spread idb's staging area (-idbaddr) into the dated HDB partition under
// -hdbroot. A copy of modules/analytics/markout/eod_housekeeping.q (same
// marker-file idempotency, foreign-data guard and jobStatus wrapping -
// see that file's header for the full background), with one difference
// in the promote step, below. Triggers at the same time as the fx EOD
// (fx_m1_yfinance's housekeeping, 00:00:00.000 UTC, promoting .z.d-1).
//
// Added 2026-11-30: spread had an eod.json (a one-shot job nobody ever
// ran) but no housekeeping process, so -idbroot had accumulated every
// segment since 2026-10-07 (14,000+ directories) and the HDB was empty.
// markout's header from 2026-10-08 refers to "spread's own copy of this
// file", but that copy was never created.
//
// Why not plain .oq.idb.eod: it writes EVERY staged segment into the one
// date it is given, then clears -idbroot. With weeks of never-promoted
// backlog that would file all of it under a single date. So the promote
// sends the spread idb core/eodSplit.q's .oq.hk.splitEod instead: the same
// pivot / read / write / clear, but each staged row goes to its own date
// (see that file for the exact rules).
// After the first run this is an ordinary nightly promote of one day.
//====================================================================
system "l ../schemas/schema_spread.q";
// the date-splitting promote (.oq.hk.splitEod), sent to the idb below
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
// -tpaddr is optional - spread's own tp, told to rotate its on-disk
// tplog right after a successful promote (core/tp.q's
// .oq.tp.rotateDaily). Absent => skip.
.oq.hk.tpAddr:@[{`$.util.start.CLP[`tpaddr][`val]};`;{[e]`}];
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
//.oq.save.publish's atomic rename).
//@desc
.oq.hk.markerFile:{[dt] .Q.dd[.oq.hk.hdbRoot;] (`$".eod_markers";`$string dt)};

//@func   | .oq.hk.alreadyPromoted
//@param  | dt | date
//@return | -1 | true if .oq.hk.markerFile[dt] exists
//@desc
.oq.hk.alreadyPromoted:{[dt] not ()~key .oq.hk.markerFile[dt]};

//@func   | .oq.hk.hasForeignData
//@param  | dt | date
//@return | -1 | true if dt's partition already holds real rows for any
//                schema table from something other than this script
//@desc
//Second, independent safety check alongside .oq.hk.alreadyPromoted:
//that one catches a date THIS script promoted; this one catches a date
//something ELSE populated first (e.g. a manual spread_eod run, or a
//restored partition). Without it, a scheduled .oq.idb.eod call for an
//already-published date would fail .oq.save.publish's atomic rename.
//When it fires, .oq.hk.run drops a marker so the date goes quiet rather
//than being re-checked (and re-logged) every tick. Checks each table's
//`sym column file (spreadQuote carries one).
//@desc
.oq.hk.hasForeignData:{[dt]
 any {[dt;t]
   p:.Q.dd[.oq.hk.hdbRoot;] (`$string dt;t);
   $[()~key p; 0b; 0<@[{count get .Q.dd[x;`sym]};p;{[e]0}]]
  }[dt] each .oq.schema.tables[]
 };

//@func   | .oq.hk.run
//@desc
//Timer callback (registered on -hkfreq by .oq.hk.init, core/housekeeping.q).
//A no-op every tick except the first, each UTC day, once time-of-day has
//passed -eodTriggerTime and the day that just ended (.z.d - 1) isn't
//already promoted / already populated - then calls .oq.idb.eod[target]
//on the live spread idb (-idbaddr) and, only once that returns without
//error, writes target's marker file.
//@desc
//@func   | .oq.hk.notifyTpRotate
//@desc
//Best-effort: asks -tpaddr to rotate its on-disk tplog right now
//(core/tp.q's .oq.tp.rotateDaily), giving each day a clean, dated
//boundary file instead of the tplog growing unbounded. An
//absent/unreachable address, or an error from the remote call, is a
//no-op here, never an error.
//@desc
.oq.hk.notifyTpRotate:{[]
 if[.oq.hk.tpAddr=`;:(::)];
 h:@[.util.ipc.hopen;.oq.hk.tpAddr;{[a;e].util.log.ex[`WARN;`.oq.hk.notifyTpRotate]"Could not reach tp ",(string a)," to notify daily rotation: ",e;0Ni}[.oq.hk.tpAddr]];
 if[null h;:(::)];
 @[.util.ipc.sync[h];(`.oq.tp.rotateDaily;::);{[e].util.log.ex[`WARN;`.oq.hk.notifyTpRotate]"Failed to notify tp to rotate: ",e}];
 @[hclose;h;{}];
 };

.oq.hk.run:{[]
 target:.z.d-1;
 if[(`time$.z.p)<.oq.hk.eodTriggerTime;:(::)];
 if[.oq.hk.alreadyPromoted[target];:(::)];
 if[.oq.hk.hasForeignData[target];
   .util.log.ex[`INFO;`.oq.hk.run]"Scheduled EOD for ",(string target)," not needed: its spread partition already has data (e.g. a manual spread_eod run) - marking done, not overwriting.";
   @[{[dt] .oq.hk.markerFile[dt] set ()};target;{[e].util.log.ex[`WARN;`.oq.hk.run]"Failed to write skip-marker: ",e}];
   :(::)];
 .oq.hk.eodConnect[];
 if[null .oq.hk.idbH;:(::)];
 // the promote + marker write, as one niladic unit so .mon.job.run can
 // wrap it (RUNNING row on entry, SUCCESS/FAILED on exit -> the mon
 // `jobStatus` table -> the dashboard's JobStatus page). target reaches
 // promote via a real GLOBAL (.oq.hk.priv.target), not a closure read of
 // .oq.hk.run's own local - promote has to be genuinely niladic (passed
 // as a plain function VALUE below, no brackets) or `f[]` inside @'s
 // wrapper is no longer the only place it runs, and the eager-call bug
 // found (and fixed) in mon's own copy of this file reappears here too:
 // see modules/mon/eod_housekeeping.q's .oq.hk.run for the full writeup.
 .oq.hk.priv.target:target;
 promote:{[]
   t:.oq.hk.priv.target;
   .oq.hk.idbH (.oq.hk.splitEod;t);
   .oq.hk.markerFile[t] set ();
   .oq.hk.notifyTpRotate[];
   };
 ok:@[{[f] $[`run in key `.mon.job;.mon.job.run[`spread_eod_housekeeping;f];f[]]; 1b};promote;
   {[e].util.log.ex[`ERROR;`.oq.hk.run]"Scheduled EOD failed: ",e;0b}];
 if[not ok;:(::)];
 .util.log.ex[`INFO;`.oq.hk.run]"Scheduled EOD triggered for ",string target;
 };

.oq.hk.info.eodHousekeeping.loaded:1b;
