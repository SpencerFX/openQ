//====================================================================
// Directory: core/eodSplit.q
//
// About:
// .oq.hk.splitEod / .oq.hk.splitEodBy - the date-splitting EOD promote
// shared by the housekeeping scripts that drive an idb's daily promote:
//   modules/analytics/spread/eod_housekeeping.q
//   modules/ingest/yfinance/q/eod_housekeeping.q (eq/fx/futures/
//     rateIndices/options _m1_yfinance)
// Loaded by those scripts (system "l ../core/eodSplit.q"); the function
// is SENT to the idb and runs there - `.oq.hk.idbH (.oq.hk.splitEod;dt)` -
// so it reads the idb process's own .oq.idb.* / .oq.save.* globals, and a
// running idb picks up changes here without a restart. It must stay
// self-contained (no calls to other .oq.hk.* functions, which only exist
// in the housekeeping process); .oq.hk.splitEod is a projection of
// .oq.hk.splitEodBy, and a projection is sent whole.
//
// Why (added 2026-11-30): core/idb.q's .oq.idb.eod writes EVERY staged
// segment into the one date it is given. Two things put rows from other
// days into staging:
//   - a promote that runs late (after an outage, the next trigger is on a
//     later calendar day): options, fx and futures rows from 11.26 were
//     filed under Sunday 11.29, and options rows under Sunday 11.22;
//   - an rdb restart replays tplog segments still on disk
//     (core/rdb.q .oq.rdb.replayMissedTicks), re-staging rows from days
//     that were promoted long ago.
// Splitting by each row's own date fixes both, per schema table:
//   - rows dated the target            -> the target's partition;
//   - rows dated AFTER the target      -> written back to staging as a
//                                         fresh segment, promoted later;
//   - rows dated BEFORE the target:
//       that date has no rows yet (missing, or an empty .Q.chk stub) ->
//         written as that date's partition;
//       that date already has rows for the table:
//         no mergeKeys -> dropped (a replay of an already-published day;
//           writing would REPLACE the good partition, since
//           .oq.save.publish replaces a table's directory) and counted;
//         mergeKeys    -> merged: rows whose key isn't in the partition
//           yet are added and the partition rewritten (existing rows are
//           never changed); the rest are dropped as replays.
// With mergeKeys, rows sharing a key are also deduplicated (latest
// timestamp kept) before anything is written.
//
// .oq.hk.splitEod (spread, and the yfinance modules with eodDayOffset -1)
// dates rows by their `timestamp` column, with no merge - the drop rule
// assumes a row dated before the target can only be a replay, which holds
// when the promote covers whole UTC days behind the target.
//
// eq_m1_yfinance (added 2026-12-01) calls .oq.hk.splitEodBy with its own
// session rule - a bar belongs to the first weekday whose EOD trigger time
// (08:30 UTC) is after barTime, so a partition holds that day's Asia
// session plus the previous US session - and mergeKeys sym, barTime,
// exchange: Yahoo delivers HKEX/Nikkei closing-auction bars the next
// morning (about 01:20 UTC), after their day's EOD, and they must be
// merged into that day rather than dropped (about 5,000 bars a day).
//====================================================================

//@func   | .oq.hk.splitEodBy
//@param  | dt        | date | The day being promoted
//@param  | dateFn    | 100  | {[dt;tbl] -> one partition date per row}
//@param  | mergeKeys | 11   | key columns for dedup + merge into earlier
//                     partitions that already have rows; `symbol$() = off
//@desc
//Runs INSIDE the idb. Same steps as .oq.idb.eod - pivot and harvest, read
//every staged segment, write, release the mapped files, clear -idbroot -
//with the per-row date split above. Signals on error, so the calling
//housekeeping process logs FAILED and writes no marker.
//@desc
.oq.hk.splitEodBy:{[dt;dateFn;mergeKeys]
 // Refuse to promote unless the final harvest actually ran (2026-12-02):
 // right after a restart the rdbs can still be replaying, and the 30 Nov
 // 2026 late EOD carried on anyway. Signals, so the housekeeping process
 // logs FAILED, writes no marker and retries on its next tick.
 if[not .oq.idb.pivotAndHarvest[];'"EOD not run: final pivot-and-harvest could not run (rdbs unavailable or not exactly one active) - retry once both rdbs are up"];
 tabs:.oq.schema.tables[];
 data:tabs!{[t] .oq.save.readSegments[t;.oq.idb.root]} each tabs;
 // per table: does the merge apply (every key column present)?
 mk:{[mergeKeys;x] (0<count mergeKeys) and all mergeKeys in cols x}[mergeKeys] each data;
 // dedup on the merge keys, latest timestamp wins
 data:{[mergeKeys;m;x] if[not m; :x];
   if[`timestamp in cols x; x:`timestamp xasc x];
   (cols x) xcols 0!?[x;();mergeKeys!mergeKeys;()]}[mergeKeys]'[value mk;value data];
 data:tabs!data;
 rd:dateFn[dt] each data;
 hasRows:{[d;t] p:.Q.dd[.oq.idb.hdbRoot;(`$string d;t)]; $[()~key p; 0b; 0<@[{count get .Q.dd[x;`sym]};p;{[e]0}]]};
 // per table: dates before dt that are free to write / that already have rows
 early:{[dt;hasRows;t;r] e:distinct r where r<dt; e where not hasRows[;t] each e}[dt;hasRows]'[tabs;value rd];
 busy:{[dt;hasRows;t;r] e:distinct r where r<dt; e where hasRows[;t] each e}[dt;hasRows]'[tabs;value rd];
 own:asc distinct dt,raze early;
 {[data;rd;early;tabs;dt;d]
   w:$[d=dt; tabs; tabs where d in/: early];
   {[data;rd;d;t] t set (data t) where d=rd t}[data;rd;d] each w;
   .oq.save.eod[w;d;.oq.idb.hdbRoot];
   .util.log.ex[`INFO;`.oq.hk.splitEod]"Promoted ",(string d)," (",(", " sv {(string x),":",string count value x} each w),")";
  }[data;rd;early;tabs;dt] each own;
 // merge (or drop) rows for earlier dates that already have rows
 S:@[get;.Q.dd[.oq.idb.hdbRoot;`sym];`symbol$()];
 mergeRes:{[data;rd;mk;mergeKeys;S;t;bz]
   added:0; dropped:0;
   i:0;
   while[i<count bz;
     d:bz i; new:(data t) where d=rd t;
     $[mk t;
       [p:.Q.dd[.oq.idb.hdbRoot;(`$string d;t)];
        old:get ` sv p,`;
        old:flip {[S;c] $[(type c) within 20 76h; S `long$c; c]}[S] each flip old;
        k:{[mergeKeys;x] ?[x;();0b;mergeKeys!mergeKeys]}[mergeKeys];
        add:new where not (k new) in k old;
        dropped+:(count new)-count add;
        if[count add;
          t set (cols old) xcols (cols old)#old,(cols old)#add;
          .oq.save.eod[enlist t;d;.oq.idb.hdbRoot];
          added+:count add;
          .util.log.ex[`INFO;`.oq.hk.splitEod]"Merged ",(string count add)," new row(s) into ",(string d)," ",(string t)," (",(string count old)," already there)"]];
       dropped+:count new];
     i+:1];
   added,dropped}[data;rd;mk;mergeKeys;S]'[tabs;busy];
 merged:mergeRes[;0]; dropped:mergeRes[;1];
 if[0<sum dropped;
   .util.log.ex[`INFO;`.oq.hk.splitEod]"Dropped ",(string sum dropped)," staged row(s) dated before ",(string dt)," already in their day's partition (",(", " sv {(string x),":",string y}'[tabs;dropped]),")"];
 later:{[data;rd;dt;t] (data t) where dt<rd t}[data;rd;dt] each tabs;
 // release every reference to the mapped segment files before removing them
 data:(); rd:();
 {[tab] delete from tab; update `g#sym from tab} each tabs;
 .util.core.gc[];
 segs:@[key;.oq.idb.root;`$()];
 segs:segs where segs like "[0-9]*";
 {[root;s] .util.core.osRmdirTree .Q.dd[root;s]}[.oq.idb.root] each segs;
 .oq.idb.lastSegment:-1;
 if[0<sum count each later;
   tabs set' later;
   seg:.oq.idb.nextSegment[.oq.idb.root];
   .oq.save.eod[tabs;seg;.oq.idb.root];
   .oq.idb.lastSegment:seg;
   {[tab] delete from tab; update `g#sym from tab} each tabs;
   .util.log.ex[`INFO;`.oq.hk.splitEod]"Kept ",(string sum count each later)," row(s) dated after ",(string dt)," as segment ",string seg];
 .util.log.ex[`INFO;`.oq.hk.splitEod]"Promoted ",(string count own)," date(s) up to ",(string dt),$[0<sum merged;", merged ",(string sum merged)," row(s) into earlier dates";""],"; -idbroot cleared";
 };

// default: rows dated by `timestamp (UTC date), no merge - unchanged
// behaviour for spread and the eodDayOffset -1 yfinance modules
.oq.hk.splitEod:.oq.hk.splitEodBy[;{[dt;x] $[`timestamp in cols x; `date$x`timestamp; (count x)#dt]};`symbol$()];

//@func   | .oq.hk.colDateFn
//@param  | c | -11 | timestamp column to date rows by
//@return | 100 | a dateFn for .oq.hk.splitEodBy: each row's UTC date in c
//                 (the target day if the table has no such column)
//@desc
.oq.hk.colDateFn:{[c] {[c;dt;x] $[c in cols x; `date$x c; (count x)#dt]}[c]};

//@func   | .oq.hk.sessionDateFn
//@param  | cut | time | the module's daily EOD trigger time (UTC)
//@return | 100 | a dateFn for .oq.hk.splitEodBy: each row (by barTime,
//                 or timestamp if there is no barTime) belongs to the
//                 first weekday whose `cut` is after it - eq_m1_yfinance's
//                 rule (Asia day D + the previous US session; Friday's US
//                 session goes to Monday). Built here, sent with the call.
//@desc
.oq.hk.sessionDateFn:{[cutT]
 {[cutT;dt;x] if[not count x; :`date$()];
   ts:$[`barTime in cols x; x`barTime; x`timestamp];
   d:(`date$ts)+(`time$ts)>=cutT; w:d mod 7;   / 2000.01.01 was a Saturday: 0=Sat, 1=Sun
   d+?[w=0;2;?[w=1;1;0]]}[cutT]};
