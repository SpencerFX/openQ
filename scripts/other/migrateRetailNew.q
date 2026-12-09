// scripts/other/migrateRetailNew.q
//
// One-time migration: C:/data/retail (the predecessor HDB, :5079, its own
// schema file since deleted) -> C:/data/retail_new (schema_retail_new.q),
// reading the OLD root live via IPC (localhost:5079) one day at a time
// and rewriting it with two type fixes - see schema_retail_new.q's header
// for why:
//   trade.tradeKey        symbol -> string  (unique per row - never belongs
//                                             in the global symbol pool)
//   sig_myfxbook.systemId long   -> symbol  (genuinely reusable identity -
//                                             a real lookup/grouping key)
// Everything else copies through unchanged. Reads go over IPC specifically
// so this script never loads the OLD root's bloated sym_myfxbook domain
// (2GB, 49M entries) into its own process - only that old, now-
// decommissioned process paid that cost, and only once per query.
//
// Run from the openQ repo root (cwd must contain schemas/):
//   C:\q\w64\q.exe scripts\other\migrateRetailNew.q -src :localhost:5079 -dst C:/data/retail_new
//
// POST-CUTOVER NOTE (2026-11-13): the predecessor HDB/gw (:5079/:5125,
// C:/data/retail) have been decommissioned and their cfg_proc configs
// deleted; the migration destination (cfg_proc/modules/retail_new,
// :5126/:5127) was renamed to cfg_proc/modules/retail (retail_hdb/
// retail_gw). This script is kept as a historical/reusable one-time
// migration tool - rerunning it needs a live source on :5079, which no
// longer exists.
//
// trade/equity/growth are partitioned by date - migrated one date at a time
// (one combined IPC round-trip per date for all three) to keep memory flat
// regardless of history length. sig_mql/sig_myfxbook are NOT partitioned
// (provider-identity rosters) - copied once, in full, at the end.

.mig.args:.Q.opt .z.x;
.mig.src:$[`src in key .mig.args; first .mig.args`src; ":localhost:5079"];
.mig.dst:$[`dst in key .mig.args; first .mig.args`dst; "C:/data/retail_new"];
.mig.root:hsym `$.mig.dst;

-1 "[migrate] src=",.mig.src," dst=",.mig.dst;

@[system;"l schemas/schema_retail_new.q";{'"migrateRetailNew.q: run from the openQ repo root (cwd must contain schemas/) - ",x}];

h:hopen `$.mig.src;

/ ---- discover real-data dates (skip pure-stub empty partitions) -----------
/ NB: a bare `exec col from <partitioned table>` on the table's virtual
/ date column raises a genuine kdb+ 'nyi (see q_kdb_gotchas) - `select ...
/ by date` is the safe, server-side-grouped equivalent and also avoids
/ pulling every raw row just to dedupe locally.

-1 "[migrate] discovering dates with real trade/equity/growth rows...";
dTrade:(0!h "select n:count i by date from trade where not null acctId")`date;
dEquity:(0!h "select n:count i by date from equity where not null acctId")`date;
dGrowth:(0!h "select n:count i by date from growth where not null acctId")`date;
dates:asc distinct dTrade,dEquity,dGrowth;
-1 "[migrate] ",(string count dates)," date(s) with real data: ",(string first dates)," -> ",string last dates;

/ ---- per-date: pull all 3 partitioned tables in ONE round trip, fix types, write down --

.mig.pull:{[h;dt] h "{[dt] `trade`equity`growth!((select platform,acctId,tradeKey,kind,action,orderType,symbol,openTime,closeTime,openPrice,closePrice,sl,tp,volume,commission,swap,profit,cancelled,comment,collectedAt,username,systemName,ticket,pips,gainPct,durationSec from trade where date=dt);(select platform,acctId,ts,balance,equity from equity where date=dt);(select platform,acctId,growthPct from growth where date=dt))}[",(string dt),"]" }

/ Hand-rolled partitioned write, NOT .Q.dpft - .Q.dpft always enumerates
/ every symbol column via .Q.en, but the ORIGINAL trade/equity/growth on
/ C:/data/retail were never enumerated (confirmed in-process: `symbol`
/ reads back as plain 11h there, vs 20h once .Q.dpft touched it here).
/ That mismatch is what actually broke the cutover: .brk.src.priv.
/ fixProfit's `pairInfo` helper returns a mix of freshly-cast PLAIN
/ symbols (`$6 sublist h, for a currency-pair match) and the ORIGINAL
/ column's symbols unchanged (for a non-pair symbol) in the same `base`
/ column - harmless when both sides are plain (as on the old root), but
/ a genuine kdb+ 'type once one side is enum-backed (20h) and the other
/ is a fresh plain atom (-11h) - confirmed via `distinct type each base`
/ on the live data. Writing plain, unenumerated symbols here (matching
/ the original exactly) avoids the mismatch entirely, same convention
/ fxBookScraper's own .bf.doDate/.mr.writePart already use for this root.
.mig.writePart:{[root;dt;tabName;t]
  if[0=count t; :()];
  t:`acctId xasc t;
  t:update `p#acctId from t;
  tdir:.Q.dd[.Q.dd[root;`$string dt];tabName];
  {[tdir;t;c] (.Q.dd[tdir;c]) set t c}[tdir;t;] each cols t;
  (.Q.dd[tdir;`.d]) set cols t;
  }

.mig.writeDate:{[root;dt;d]
  tr:update tradeKey:string tradeKey from d`trade;
  eq:d`equity;
  gr:d`growth;
  .mig.writePart[root;dt;`trade;tr];
  .mig.writePart[root;dt;`equity;eq];
  .mig.writePart[root;dt;`growth;gr];
  }

n:count dates;
i:0;
t0:.z.p;
while[i<n;
  dt:dates i;
  d:.mig.pull[h;dt];
  .mig.writeDate[.mig.root;dt;d];
  if[0=i mod 50;
    -1 "[migrate] ",(string i+1),"/",(string n),"  ",(string dt),"  elapsed=",string `second$.z.p-t0 ];
  i+:1];
-1 "[migrate] ",(string n)," date(s) written -> ",.mig.dst;

/ ---- non-partitioned rosters: plain copies, systemId stays long (see --
/ schema_retail_new.q's header: tried as symbol, reverted - breaks real
/ arithmetic/membership tests brokerTechSourceR.q does against it). `p#`
/ still applied after sorting for fast grouped lookup - that part's free
/ and works on any sorted simple type, not just symbols.

-1 "[migrate] copying sig_mql / sig_myfxbook / brokerage_myfxbook rosters...";
sm:h "select signalId,mtVersion,name,authorLogin,authorName,accountType,url,firstSeen,lastSeen,broker,server from sig_mql";
sf:h "select systemId,username,systemName,displayName,url,firstSeen,lastSeen,broker,brokerSlug,brokerId,leverage,platform,tags from sig_myfxbook";
sf:`systemId xasc sf;
if[count sf; sf:update `p#systemId from sf];
bm:h "select systemId,username,systemName,url,accountType,currency,broker,brokerSlug,brokerId,leverage,platform,tags,collectedAt from brokerage_myfxbook";
bm:`systemId xasc bm;
if[count bm; bm:update `p#systemId from bm];

.mig.writeSplay:{[root;tname;t]
  d:.Q.dd[root;tname];
  t:.Q.en[root;t];
  {[d;t;c] (.Q.dd[d;c]) set t c}[d;t;] each cols t;
  (.Q.dd[d;`.d]) set cols t;
  -1 "[migrate] ",string[tname]," splay: ",string[count t]," rows -> ",.mig.dst; }

.mig.writeSplay[.mig.root;`sig_mql;sm];
.mig.writeSplay[.mig.root;`sig_myfxbook;sf];
.mig.writeSplay[.mig.root;`brokerage_myfxbook;bm];

-1 "[migrate] .Q.chk ",.mig.dst;
.Q.chk .mig.root;

-1 "[migrate] ALLDONE";
exit 0
