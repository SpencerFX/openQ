// scripts/other/cleanupJobStatusFailed.q
//
// One-off cleanup: for a given jobName, keeps only rows whose status
// matches -keepstatus (default SUCCESS) and removes every other row for
// that job - in the mon HDB's jobStatus splay(s) (schemas/schema_mon.q),
// the real published data openDash's JobStatus page reads for history
// (gateway/src/jobStatus.js's histQ, hitting mon_hdb :5023) and, for
// "today" before the next EOD promote, in-flight data (its IDB_Q,
// hitting mon_idb's -idbroot segments directly).
//
// Context: modules/mon/eod_housekeeping.q's scheduled EOD was failing
// every minute for ~15+ minutes (core/save.q's .oq.save.readCheckpointed
// threw `rank on segment 84's corrupted .d files - fixed in core/save.q
// and live-patched onto the running mon idb). Once fixed, the EOD
// succeeded and promoted everything that had accumulated in -idbroot's
// segments straight into C:/data/db1/mon/2026.11.23/jobStatus: 905
// FAILED rows AND the 905 RUNNING rows each failed attempt started with.
// An earlier run of this script (status=FAILED only) deleted the 905
// FAILED rows but left their paired RUNNING rows in place - each of
// those now has no superseding end event, so the dashboard reads every
// one of them as still running. -keepstatus SUCCESS (the default) fixes
// that properly: only the one real SUCCESS row for the day survives,
// everything else (RUNNING and FAILED alike) goes.
//
// Operates directly on the splay files, NOT via IPC into the running
// idb/hdb processes - a partitioned HDB table is read straight off disk
// per query (nothing cached in the hdb process to invalidate), and
// idb's past segments are already-closed splays on disk by the time the
// next checkpoint fires (core/idb.q's .oq.idb.pivotAndHarvest writes
// each segment to disk immediately via .oq.save.eod) - so this never
// touches anything the live processes currently have open for writing.
//
// Run from the openQ repo root:
//   C:\q\w64\q.exe scripts\other\cleanupJobStatusFailed.q -job mon_eod_housekeeping -date 2026.11.23 -keepstatus SUCCESS -dryrun 1
//   C:\q\w64\q.exe scripts\other\cleanupJobStatusFailed.q -job mon_eod_housekeeping -date 2026.11.23 -keepstatus SUCCESS -dryrun 0
// Optional: -hdbroot C:/data/db1/mon -idbroot examples/data/mon/idb_staging (defaults shown)
// Omit -date to scan every date partition; omit -keepstatus to default
// to SUCCESS; pass -keepstatus "" to fall back to the old FAILED-only
// behaviour (keeps everything except FAILED rows).

.cjs.args:.Q.opt .z.x;
.cjs.get:{[a;k;def] $[k in key a; first a k; def]};
.cjs.jobName:`$.cjs.get[.cjs.args;`job;"mon_eod_housekeeping"];
.cjs.dryRun:0<>"I"$.cjs.get[.cjs.args;`dryrun;"1"];
.cjs.hdbRoot:hsym `$.cjs.get[.cjs.args;`hdbroot;"C:/data/db1/mon"];
.cjs.idbRoot:hsym `$.cjs.get[.cjs.args;`idbroot;"examples/data/mon/idb_staging"];
.cjs.onlyDateStr:.cjs.get[.cjs.args;`date;""];
.cjs.onlyDate:$[0=count .cjs.onlyDateStr;`;`$.cjs.onlyDateStr];
.cjs.keepStatusStr:.cjs.get[.cjs.args;`keepstatus;"SUCCESS"];
.cjs.keepStatus:$[0=count .cjs.keepStatusStr;`;`$.cjs.keepStatusStr];

-1 "[cleanupJobStatusFailed] job=",(string .cjs.jobName)," keepStatus=",(string .cjs.keepStatus)," date=",(string .cjs.onlyDate)," dryRun=",(string .cjs.dryRun)," hdbRoot=",(string .cjs.hdbRoot)," idbRoot=",string .cjs.idbRoot;

//@func   | .cjs.loadSymDomain
//@param  | root | -11 | HDB/idb root holding a top-level `sym` domain file
//@desc
//jobStatus's sym/jobName/status columns are ENUMERATED (type 20h, raw
//int codes against a domain) once read straight off disk the way this
//script does - confirmed directly: `select ... where jobName=\`x` threw
//`type against a perfectly good 98h table until the matching `sym`
//domain was loaded first. \l normally does this automatically when
//loading a whole HDB root; a bare `get` on one partition's splay does
//not, so it has to happen here before any select/where against it.
//@desc
.cjs.loadSymDomain:{[root]
  p:.Q.dd[root;`sym];
  if[not ()~key p; `sym set get p];
 };

//@func   | .cjs.dropMask
//@param  | t | 98 | jobStatus table (or slice of one)
//@return | 1 | boolean vector, aligned to t's rows - true where that row should be removed
//@desc
//If .cjs.keepStatus is set: every .cjs.jobName row whose status isn't
//that one (RUNNING and FAILED alike, e.g. an orphaned start row left
//over from deleting only its paired FAILED end row). Otherwise (empty
//keepStatus): just the FAILED rows, the original narrower behaviour.
//A plain boolean mask (not a filtered sub-table) so the caller can do
//`t where not mask` directly - no table-vs-table set-difference needed.
//@desc
.cjs.dropMask:{[t]
  isJob:t[`jobName]=.cjs.jobName;
  $[.cjs.keepStatus<>`;
    isJob & t[`status]<>.cjs.keepStatus;
    isJob & t[`status]=`FAILED]
 };

//@func   | .cjs.cleanSplay
//@param  | dir | -11 | hsym of a splay directory (date partition or segment) holding `jobStatus`
//@desc
//Rewrites dir/jobStatus in place with .cjs.rowsToDrop's rows removed -
//same enumerate-against-root + `p# sym convention core/save.q's
//.oq.save.saveTable uses, so the result is indistinguishable from one
//save.q itself wrote. root (for .Q.en) is dir's own parent, matching how
//every table under one date/segment partition shares that partition's
//sym domain. Caller must have already loaded root's sym domain (see
//.cjs.loadSymDomain) - this only re-enumerates the WRITE side.
//@desc
.cjs.cleanSplay:{[root;dir]
  p:.Q.dd[dir;`jobStatus];
  if[()~key p; :(dir;0;0)];
  t:@[get;p;{[e] -2 "  could not read ",(string p),": ",e; (::)}];
  if[(::)~t; :(dir;-1;-1)];
  before:count t;
  mask:.cjs.dropMask[t];
  nbad:sum mask;
  if[nbad=0; :(dir;before;0)];
  if[.cjs.dryRun; :(dir;before;nbad)];
  keep:t where not mask;
  keep:.Q.en[root;keep];
  p set keep;
  @[{.Q.dd[x;`sym] set `p#get .Q.dd[x;`sym]};p;{}];
  (dir;before;nbad)
 };

//@func   | .cjs.runHdb
//@desc
//Every date partition directly under -hdbroot that has a jobStatus table
//(or just .cjs.onlyDate, if set).
//@desc
.cjs.runHdb:{[]
  .cjs.loadSymDomain[.cjs.hdbRoot];
  dates:@[key;.cjs.hdbRoot;`$()];
  dates:dates where dates like "[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]";
  if[.cjs.onlyDate<>`; dates:dates where dates=.cjs.onlyDate];
  {[root;dt] .cjs.cleanSplay[root;.Q.dd[root;dt]]}[.cjs.hdbRoot] each dates
 };

//@func   | .cjs.runIdb
//@desc
//Every numbered segment directly under -idbroot that has a jobStatus
//table - today's not-yet-promoted data.
//@desc
.cjs.runIdb:{[]
  .cjs.loadSymDomain[.cjs.idbRoot];
  segs:@[key;.cjs.idbRoot;`$()];
  segs:segs where segs like "[0-9]*";
  {[root;s] .cjs.cleanSplay[root;.Q.dd[root;s]]}[.cjs.idbRoot] each segs
 };

//@func   | .cjs.report
//@param  | label   | -10 | section heading
//@param  | results | 0   | list of (dir;before;nremoved) triples
//@desc
.cjs.report:{[label;results]
  -1 "";
  -1 "-- ",label," --";
  t:([] dir:results[;0]; before:results[;1]; removed:results[;2]);
  changed:select from t where 0<removed;
  if[0=count changed; -1 "  (nothing to remove)"];
  if[0<count changed; show changed];
  :sum changed`removed
 };

hdbResults:@[.cjs.runHdb;`;{[e] -2 "hdb scan failed: ",e; 0#enlist (`;0;0)}];
idbResults:@[.cjs.runIdb;`;{[e] -2 "idb scan failed: ",e; 0#enlist (`;0;0)}];

hdbTotal:.cjs.report["HDB (",(string .cjs.hdbRoot),")";hdbResults];
idbTotal:.cjs.report["IDB staging (",(string .cjs.idbRoot),")";idbResults];

-1 "";
-1 "TOTAL ",(string .cjs.jobName)," rows ",$[.cjs.dryRun;"that WOULD BE removed (dry run)";"removed"],": ",string hdbTotal+idbTotal;
exit 0;
