// scripts/fix_fx_m1_1115.q
// One-off cleanup for the 2026.11.15 fx_m1_yfinance partition: every one of
// its 753,988 rows carries a real ingest `timestamp` from September/October
// 2026, not November - a core/idb.q segment-renumbering bug (see memory
// idb_segment_numbering_bug) replayed old idb_staging segments into this
// date's partition. 2026.11.15 is itself a Sunday (the FX week's thinnest
// hours), and a fresh Yahoo re-fetch confirmed zero real bars exist for it
// across all 28 pairs - same structural gap as 2026.11.29 (ticket 3) - so
// the correct "clean" state is a genuinely empty partition, not a backfill.
// Mirrors load_yfinance.q's own writePartition/writeCols exactly (same
// per-column `set`, trailing `.d`, `p#` on sym) so the result is
// byte-for-byte what that loader would have produced had Yahoo actually
// returned rows to wholesale-replace the old ones with.
root:`:C:/data/db1/efx;
tbl:`fx_m1_yfinance;
dt:2026.11.15;

writeCols:{[dir;t]
  {[dir;t;c] .Q.dd[dir;c] set t c}[dir;t] each cols t;
  (`$(string dir),"/.d") set cols t; };

dir:.Q.dd[root;] (`$string dt;tbl);
before:count get .Q.dd[dir;`sym];
-1 "before: ",(string before)," row(s) in ",(1_ string dir);

onDisk:cols get dir;
-1 "on-disk columns: ",", " sv string onDisk;
empty:flip onDisk!{[dir;c] 0#get .Q.dd[dir;c]}[dir] each onDisk;

writeCols[dir;empty];
.Q.dd[dir;`sym] set `p# get .Q.dd[dir;`sym];

after:count get .Q.dd[dir;`sym];
-1 "after: ",(string after)," row(s) in ",(1_ string dir);
.Q.chk root;
-1 "done";
exit 0
