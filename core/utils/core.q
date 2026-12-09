//====================================================================
// Directory: core/utils/core.q
//
// About:
// Small generic utility belt used throughout: defensive type-checking,
// a logged GC wrapper, password-masking for connection strings, and a
// wrapped script loader.
//
// Namespaces:
//   .util.core.* - checkTypes, gc, obfus, osMove, osRmdir, osRmdirTree,
//                  ensureDir, toHsym, absPath, loadScript, minus22
//====================================================================
.util.core.info.loaded:0b;

//@func   | .util.core.checkTypes
//@param  | types  | 0 | List of allowed type lists, one per arg
//@param  | params | 0 | List of arg values to check
//@desc
//Signals an error if any param's type is not in its corresponding allowed-type list
//@desc
.util.core.checkTypes:{[types;params]
 bad:where not {type[y] in x}'[types;params];
 if[count bad;
    .util.log.exSig[`ERROR;`.util.core.checkTypes]"Argument(s) at position(s) ",(", " sv string bad)," have invalid type(s): ",", " sv string type each params bad
   ];
 };

//@func   | .util.core.gc
//@desc
//Runs garbage collection, logging before/after memory usage
//@desc
.util.core.gc:{[]
 before:.Q.w[]`used;
 .Q.gc[];
 after:.Q.w[]`used;
 .util.log.ex[`INFO;`.util.core.gc]"GC freed ",string[(before-after)%1024*1024]," MB";
 };

//@func   | .util.core.obfus
//@param  | conn | -11 | Connection sym, e.g. `:host:port:user:pass
//@return | -11 | Same connection sym with the password segment masked
//@desc
//Masks the password portion of a connection string before logging
//@desc
.util.core.obfus:{[conn]
 parts:":" vs string conn;
 if[4>count parts;:conn];
 `$":" sv (3#parts),enlist "***"
 };

//@func   | .util.core.osMove
//@param  | src  | -11 | Source hsym path
//@param  | dest | -11 | Destination hsym path
//@desc
//Atomically renames src to dest, using the right shell command for the OS
//@desc
.util.core.osMove:{[src;dest]
 srcS:1_string src;
 destS:1_string dest;
 cmd:$["w"=first string .z.o;"move \"",srcS,"\" \"",destS,"\"";"mv ",srcS," ",destS];
 @[system;cmd;{[e].util.log.exSig[`ERROR;`.util.core.osMove]"Failed to move ",e}];
 };

//@func   | .util.core.osRmdir
//@param  | dir | -11 | hsym directory path
//@desc
//Removes an (expected-empty) directory, using the right shell command for the OS - the
//counterpart to .util.core.osMove for a caller that moves a directory's contents out of it
//piece by piece (e.g. merging into an already-existing destination - see .oq.hk.saveHealth)
//rather than renaming the whole thing in one atomic move.
//@desc
.util.core.osRmdir:{[dir]
 dirS:1_string dir;
 cmd:$["w"=first string .z.o;"rd \"",dirS,"\"";"rmdir ",dirS];
 @[system;cmd;{[e].util.log.exSig[`ERROR;`.util.core.osRmdir]"Failed to remove ",e}];
 };

//@func   | .util.core.osRmdirTree
//@param  | dir | -11 | hsym directory path
//@desc
//Recursively removes dir and everything under it, using the right shell
//command for the OS - unlike .util.core.osRmdir (which expects dir to
//already be empty), this is for a caller that genuinely wants a whole
//subtree gone (e.g. idb.q's -idbroot segment directories, each holding a
//full set of per-table column files, at EOD - see .oq.idb.eod). No-op,
//not an error, if dir doesn't exist.
//@desc
.util.core.osRmdirTree:{[dir]
 dirS:1_string dir;
 cmd:$["w"=first string .z.o;"rd /s /q \"",dirS,"\"";"rm -rf ",dirS];
 @[system;cmd;{[e].util.log.exSig[`ERROR;`.util.core.osRmdirTree]"Failed to remove ",e}];
 };

//@func   | .util.core.ensureDir
//@param  | dir | -11 | hsym directory path
//@desc
//Creates dir (and any missing ancestors) if it doesn't already exist, via kdb+'s own
//set-auto-creates-parent-directories behavior - avoids needing an OS-specific mkdir.
//Unlike `set` on a data file, an OS-level `move`/`mv` into a not-yet-existing directory
//tree fails outright, so callers that shell out (e.g. .util.core.osMove) need this first.
//@desc
.util.core.ensureDir:{[dir]
 marker:`$(string dir),"/.keep";
 marker set ();
 @[hdel;marker;{}];
 };

//@func   | .util.core.toHsym
//@param  | path | 10 | File path, absolute or relative, with or without a leading colon
//@return | -11 | hsym-style symbol (guaranteed to start with a colon)
//@desc
//Normalizes a plain path string into the `:path form kdb+ file operations expect
//@desc
.util.core.toHsym:{[path]
 `$$[":"=first path;path;":",path]
 };

//@func   | .util.core.absPath
//@param  | path | 10 | File path, absolute or relative
//@return | 10 | path unchanged if already absolute, else joined with the
//               process's current working directory
//@desc
//Resolves a relative path once, at call time, to an absolute one. Needed
//anywhere a path gets handed to a REPEATED system"l" - loading an on-disk
//HDB root changes the process's working directory as a side effect (a
//kdb+ quirk, not documented as such), so a second system"l" against the
//same relative path silently resolves against the wrong directory and
//fails with "cannot find the path". A path used in system"l" only once
//(e.g. a schema file) doesn't need this - see .oq.hdb.init, the one
//caller that does, for why.
//@desc
.util.core.absPath:{[path]
 isAbs:("/"=first path) or (2<=count path) and ":"=path 1;
 $[isAbs;path;(system "cd"),"/",path]
 };

//@func   | .util.core.loadScript
//@param  | file | 10 | Path to script
//@desc
//Loads a script via system"l", logging and signaling on failure
//@desc
.util.core.loadScript:{[file]
 .util.log.ex[`INFO;`.util.core.loadScript]"Loading script: ",file;
 @[system;"l ",file;{[file;e].util.log.exSig[`ERROR;`.util.core.loadScript]"Failed to load ",file," with: ",e}[file]];
 };

//@func   | .util.core.minus22
//@param  | data | 0 | Any value
//@return | -7 | Approximate serialized byte size
//@desc
//Returns the -22! (serialized size) of a value, or 0Nj if it cannot be measured
//@desc
.util.core.minus22:{[data]
 @[-22!;data;{0Nj}]
 };

//@func   | .util.core.fileCreatedUtc
//@param  | f | -11 | hsym of a file
//@return | -12 | the file's creation time (UTC), or 0Np if it can't be read
//@desc
//q has no file-time primitive; asks PowerShell (Windows only - anywhere
//else, or on any failure, returns 0Np so callers fall back). About 0.5s, so
//only for one-off use such as .util.core.tplogsToReplay at a restart.
//@desc
.util.core.fileCreatedUtc:{[f]
 cmd:"powershell -NoProfile -NonInteractive -Command \"[IO.File]::GetCreationTimeUtc('",ssr[1_string f;"/";"\\"],"').ToString('yyyy.MM.ddTHH:mm:ss.fff')\"";
 r:@[system;cmd;{[e] ()}];
 r:r where 0<count each r;
 $[count r; @[{`timestamp$"Z"$x};first r;{[e] 0Np}]; 0Np]
 };

//@func   | .util.core.tplogsToReplay
//@param  | logDir | -11 | hsym of a tickerplant's log directory
//@param  | cur    | -11 | file name of the tp's current log (.u.L's last part)
//@return | 11 | the log files to replay, in time order
//@desc
//Which tplog files an rdb/cep should replay when it (re)connects
//(core/rdb.q and core/cep.q .replayMissedTicks). Added 2026-12-01: the old
//rule - every file whose NAME sorts at or before the current one - replays
//every file on disk, because the daily files core/tp.q's .u.rotateDaily
//opens after each successful EOD ("<module>_<YYYY.MM.DD>") sort before the
//10-minute "tp<bucket>" files. That re-staged weeks of already-promoted
//rows on every restart (eq_m1_yfinance 11.30: 7.7M rows of 11.19 to
//11.26; options/fx/futures 11.29).
//A daily file is created at the moment of the rotation, i.e. right after
//that day's EOD promote, so everything before it is already in the HDB.
//Replays the latest daily file (at or before the current log) plus every
//tp<bucket> file whose bucket starts after its creation time and is not
//after the current log (core/tp.q names files in local time; converted to
//UTC here). Falls back to the file date's local midnight if the creation
//time can't be read (replays at most part of one already-promoted day),
//and to the old name rule when the directory has no daily file at all.
//Known limit: two rotations on the same LOCAL date (a late EOD at a
//restart, then the 00:00 UTC one at 16:00 PST) reuse one daily file, so
//its creation time is the earlier rotation and the replay starts there -
//more rows than needed, never fewer.
//@desc
.util.core.tplogsToReplay:{[logDir;cur]
 logs:key logDir;
 logs:logs where not null logs;
 n:string logs; cs:string cur;
 isTp:{(x like "tp*") and (25=count x) and all (2_x) in .Q.n} each n;
 isDay:n like "*_[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]";
 legacy:{[logs;cur] l:logs where logs<=cur; l iasc l}[logs;cur];
 if[not any isDay; :legacy];
 // core/tp.q names both kinds of file from .z.Z, i.e. LOCAL time; the
 // daily file's creation time is UTC. Shift local names to UTC with this
 // machine's current offset (the tp is co-located - see the callers).
 off:0D00:01 xbar 0D00:00:30+.z.p-.z.P;
 tpTs:{[off;x] off+("D"$8#2_x)+"N"$(2#10_x),":",(2#12_x),":",(2#14_x)}[off];
 dayD:{[x] "D"$-10#x};
 // the current log's position in time
 curT:$[{(x like "tp*") and (25=count x) and all (2_x) in .Q.n} cs; tpTs cs;
        cs like "*_[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]"; 0Wp;
        0Np];
 if[null curT; :legacy];
 days:logs where isDay; dd:dayD each string days;
 // a daily current log: it is itself the latest rotation
 if[curT=0Wp; days:days where dd<=dayD cs; dd:dayD each string days];
 if[0=count days; :legacy];
 i:first idesc dd;
 latest:days i;
 t0:.util.core.fileCreatedUtc .Q.dd[logDir;latest];
 if[null t0; t0:off+`timestamp$dd i];   / local midnight of the file's date, in UTC
 tps:logs where isTp; tt:tpTs each string tps;
 keep:(tt>t0) & tt<=curT;
 k:tps where keep;
 r:latest,k iasc tt where keep;   / daily first, then tp buckets in time order
 .util.log.ex[`INFO;`.util.core.tplogsToReplay]"Replaying from the last EOD rotation (",(string latest)," created ",(string t0),"): ",(string count r)," of ",(string count logs)," file(s)";
 r
 };

.util.core.info.loaded:1b;
