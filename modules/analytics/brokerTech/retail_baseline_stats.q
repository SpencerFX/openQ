//====================================================================
// modules/analytics/brokerTech/retail_baseline_stats.q
//
// HISTORICAL - targets the predecessor HDB (port 5079, hdbroot
// C:/data/retail), which has since been decommissioned and its
// cfg_proc config deleted (2026-11-13; see [[retail-data-quality-
// findings]]). Rerunning as-is needs a live process on :5079, which no
// longer exists - point `h:hopen` at retail_hdb's current address
// (:5126) and adjust table/column names for schema_retail_new.q's shape
// if reusing this against the live data.
//
// Ad hoc baseline statistical analysis of the retail archive's `trade`
// table: duration, profitability, size, and a brokerage breakdown +
// coverage check (how much of the book actually carries a known
// brokerage). Read-only throughout - every .scratch.* write lands in
// the remote HDB process's own namespace as a disposable working
// variable, nothing is written to disk.
//
// WHY IPC INSTEAD OF A DIRECT HDB LOAD (like run.q does for brokerTech
// over C:/data/retail): at the time this was written, C:/data/r itself
// was not present on this machine's filesystem (verified - `ls`/
// Test-Path both report it missing) even though the already-running
// predecessor HDB process (cfg_proc config since deleted, port 5079)
// still served it correctly from memory, per its own log
// ("HDB load complete ... dates: 2014.07.08 ..", most recently
// 2026-09-13). A fresh process pointed at that path would fail to
// start. Querying the live process is not a workaround chosen for
// convenience - it's the only way to reach this data right now, and
// worth flagging to whoever owns that box: **on-disk retail archive
// root C:/data/r appears to be gone (deleted, unmounted, or moved) even
// though its serving process is still up.**
//
// Originally run from the repo root, with the predecessor HDB up on :5079:
//   q modules/analytics/brokerTech/retail_baseline_stats.q
//====================================================================

h:hopen `:localhost:5079;
qq:{[h;s] h s};                      // send one query string, get the result back
run:{[h;s] h s; };                   // same, but for a side-effecting statement (discard result)

-1 "connected to the predecessor HDB :5079";
-1 "date range: ",(.Q.s1 qq[h;"first .Q.PV"])," .. ",.Q.s1 qq[h;"last .Q.PV"];
-1 "";

// ---- one-time remote setup: a multi-point percentile helper that
// sorts once per call instead of once per percentile (.brk.pctile,
// brokerTech.q's own helper, is single-percentile and would re-sort
// the whole column for every one of the 7-8 points pulled below) ----
run[h;"pctl:{[x;ps] x:asc x where not null x; n:count x; ps!x floor 0.5+ps*-1+n}"];
PS:0.01 0.05 0.25 0.50 0.75 0.95 0.99;

// ==================================================================
// Pull the full archive's EXECUTED trades once (kind=`trade,
// cancelled=0 - .brk.executed) into a server-side scratch var; every
// section below re-uses it with no further IPC round trip for the raw
// rows, only for aggregates.
// ==================================================================
hdr:{[s] -1 ""; -1 "=================================================================="; -1 s; -1 "=================================================================="};

hdr "PULLING FULL ARCHIVE (kind=`trade, cancelled=0)";
n:qq[h;"count .scratch.T:.brk.executed .brk.src.trade[first .Q.PV;last .Q.PV]"];
-1 (string n)," executed trade rows";
run[h;".scratch.T:update platform:`mql`fxbook signalId>=.brk.src.FXBOOK_OFFSET, holdMin:(`long$closeTime-openTime)%6e10 from .scratch.T"];

// ==================================================================
// A. COVERAGE - how much of the book carries a known brokerage
// ==================================================================
hdr "A. BROKERAGE DATA COVERAGE";

-1 "-- providers by platform (sig_mql / sig_myfxbook row counts) --";
show qq[h;"`platform xasc ([]platform:`mql`fxbook; nProviders:(count sig_mql;count sig_myfxbook))"];

-1 "";
-1 "-- mql: real broker/server column population (sig_mql.broker/.server) --";
show qq[h;"select nProviders:count i, nBroker:sum not null broker, nServer:sum not null server, brokerCoveragePct:100*avg not null broker from sig_mql"];

-1 "";
-1 "-- myfxbook: no broker column exists (predecessor schema stub) - only the name-parse heuristic (.brk.broker.tag on displayName) applies --";
show qq[h;"select nProviders:count i, nNamedBroker:sum brokerTag<>`UNKNOWN, namedPct:100*avg brokerTag<>`UNKNOWN from .brk.broker.tag select signalId:systemId, name:displayName from sig_myfxbook"];

-1 "";
-1 "-- mql name-parse vs mql's OWN real broker column: does .brk.broker.tag even fire on mql names, and how often does it AGREE with the real code? --";
show qq[h;"select nProviders:count i, nNameParsed:sum tag<>`UNKNOWN, nRealBroker:sum not null broker, nBoth:sum (tag<>`UNKNOWN) and not null broker from update tag:.brk.broker.tagName each name from sig_mql"];

-1 "";
-1 "-- trade-weighted coverage: what share of EXECUTED TRADES belongs to a provider with a known brokerage (mql: real broker column; fxbook: name-parse) --";
show qq[h;"m:select signalId,tag:?[not null broker;`known;`UNKNOWN] from select signalId,broker from sig_mql; f:select signalId,tag:?[tag=`UNKNOWN;`UNKNOWN;`known] from update tag:.brk.broker.tagName each name from select signalId:systemId+.brk.src.FXBOOK_OFFSET,name:displayName from sig_myfxbook; ref:`signalId xkey m,f; j:update knownBroker:tag=`known from .scratch.T lj ref; select nTrades:count i,nWithKnownBroker:sum knownBroker,coveragePct:100*avg knownBroker by platform from 0!j"];

// ==================================================================
// B. TRADE DURATION (minutes) - .brk.holdMin
// ==================================================================
hdr "B. TRADE DURATION (minutes)";

-1 "-- whole book --";
show qq[h;"r:pctl[.scratch.T`holdMin;",.Q.s1[PS],"]; `p1`p5`p25`p50`p75`p95`p99!value r"];
show qq[h;"select n:count i, meanMin:avg holdMin, sub1MinPct:100*avg holdMin<1, sub5MinPct:100*avg holdMin<=5, over1dPct:100*avg holdMin>1440, over1wPct:100*avg holdMin>10080 from .scratch.T where not null holdMin"];

-1 "";
-1 "-- by platform --";
show qq[h;"select n:count i, meanMin:avg holdMin, medianMin:.brk.pctile[0.5;holdMin], p95Min:.brk.pctile[0.95;holdMin], sub5MinPct:100*avg holdMin<=5, over1dPct:100*avg holdMin>1440 by platform from .scratch.T where not null holdMin"];

// ==================================================================
// C. PROFITABILITY (per trade, raw $ `profit`)
// ==================================================================
hdr "C. PROFITABILITY (per-trade profit, $)";

-1 "-- whole book --";
show qq[h;"r:pctl[.scratch.T`profit;",.Q.s1[PS],"]; `p1`p5`p25`p50`p75`p95`p99!value r"];
show qq[h;"gw:sum .scratch.T[`profit] where .scratch.T[`profit]>0; gl:sum .scratch.T[`profit] where .scratch.T[`profit]<0; `n`winRatePct`avgProfit`stdevProfit`grossWin`grossLoss`profitFactor!(count .scratch.T; 100*avg .scratch.T[`profit]>0; avg .scratch.T`profit; dev .scratch.T`profit; gw; gl; gw%abs gl)"];

-1 "";
-1 "-- by platform --";
show qq[h;"select n:count i, winRatePct:100*avg profit>0, avgProfit:avg profit, medianProfit:.brk.pctile[0.5;profit], grossWin:sum profit*profit>0, grossLoss:sum profit*profit<0 by platform from .scratch.T"];

-1 "";
-1 "-- profit per lot (profit/volume) - normalises out size, whole book --";
show qq[h;"pl:.scratch.T[`profit]%.scratch.T`volume; pl:pl where (0<>.scratch.T`volume) and not null pl; r:pctl[pl;",.Q.s1[PS],"]; `p1`p5`p25`p50`p75`p95`p99!value r"];

// ==================================================================
// D. TRADE SIZE (volume, lots)
// ==================================================================
hdr "D. TRADE SIZE (volume, lots)";

-1 "-- whole book --";
show qq[h;"r:pctl[.scratch.T`volume;",.Q.s1[PS],"]; `p1`p5`p25`p50`p75`p95`p99!value r"];
show qq[h;"select n:count i, meanLots:avg volume, medianLots:.brk.pctile[0.5;volume], totalLots:sum volume from .scratch.T"];

-1 "";
-1 "-- by platform (sanity check - the two platforms report volume on different scales/conventions) --";
show qq[h;"select n:count i, meanLots:avg volume, medianLots:.brk.pctile[0.5;volume], p95Lots:.brk.pctile[0.95;volume], maxLots:max volume by platform from .scratch.T"];

// ==================================================================
// E. BROKERAGE BREAKDOWN
// ==================================================================
hdr "E. BROKERAGE BREAKDOWN - mql platform, REAL broker column (sig_mql.broker)";

run[h;"m:`signalId xkey select signalId,broker from sig_mql where not null broker"];
run[h;".scratch.TM:(select from .scratch.T where platform=`mql) lj m"];
-1 "-- top 20 brokers by executed trade count (mql only, real broker field, ",(string qq[h;"count select from .scratch.TM where not null broker"])," / ",(string qq[h;"count select from .scratch.T where platform=`mql"])," mql trades attributed) --";
run[h;"top20:20 sublist `nTrades xdesc select nProviders:count distinct signalId, nTrades:count i, medianHoldMin:.brk.pctile[0.5;holdMin], winRatePct:100*avg profit>0, avgProfit:avg profit, medianProfit:.brk.pctile[0.5;profit], medianLots:.brk.pctile[0.5;volume], totalLots:sum volume by broker from .scratch.TM where not null broker"];
-1 "(split into narrower prints - one wide table truncates in an 80-col console)";
show qq[h;"select nProviders,nTrades,medianHoldMin,winRatePct from top20"];
show qq[h;"select avgProfit,medianProfit,medianLots,totalLots from top20"];

-1 "";
-1 "-- avgProfit vs medianProfit diverge hardest for Exness ($417 vs $0.84) - is that a broker effect or one whale account? --";
show qq[h;"5 sublist `avgProfit xdesc select nTrades:count i, avgProfit:avg profit, medianProfit:.brk.pctile[0.5;profit], maxProfit:max profit by signalId from .scratch.TM where broker=`Exness"];

hdr "E2. BROKERAGE BREAKDOWN - cross-platform name-parse (.brk.broker.tag, mql+fxbook)";
run[h;"m2:update tag:.brk.broker.tagName each name from sig_mql"];
run[h;"f2:update tag:.brk.broker.tagName each name, signalId:systemId+.brk.src.FXBOOK_OFFSET from select systemId,name:displayName from sig_myfxbook"];
run[h;"tagref:`signalId xkey (select signalId,tag from m2),(select signalId,tag from f2)"];
run[h;".scratch.TT:.scratch.T lj tagref"];
show qq[h;"select nProviders:count i by tag from tagref"];
-1 "";
-1 "-- top 15 named brokers by executed trade count (excluding UNKNOWN), cross-platform --";
show qq[h;"15 sublist `nTrades xdesc select nProviders:count distinct signalId, nTrades:count i, medianHoldMin:.brk.pctile[0.5;holdMin], winRatePct:100*avg profit>0, avgProfit:avg profit, medianLots:.brk.pctile[0.5;volume] by tag from .scratch.TT where not null tag, tag<>`UNKNOWN"];

// ==================================================================
// F. CURRENCY NORMALIZATION CHECK - are the $ figures above actually
// comparable across accounts funded in different currencies (JPY, EUR,
// AUD, ...)? snap_mql (a single-day, 2026.09.09, per-account snapshot -
// not historical) carries both a `currency` code AND balanceUsd/
// equityUsd/profitUsd - genuinely USD-converted totals - per mql
// account. There is no non-Usd counterpart column on snap_mql to diff
// against directly, so this compares snap_mql.balanceUsd to the RAW
// balance already sitting in the (uncorrected) `equity` table for the
// same accounts: if `trade`/`equity`'s raw $ figures were still in the
// account's native currency, that ratio would equal the real FX rate
// (e.g. ~1.08 for EUR, ~1.27 for GBP); if the ratio is 1.000, the raw
// figures are ALREADY USD.
// ==================================================================
hdr "F. CURRENCY NORMALIZATION CHECK (mql)";

-1 "-- mql accounts by currency (snap_mql.currency, single most-recent snapshot) --";
show qq[h;"`n xdesc select n:count i by currency from snap_mql"];

-1 "";
-1 "-- ratio of raw equity.balance to snap_mql.balanceUsd, by currency - 1.000 median everywhere means";
-1 "   the raw `trade`/`equity` $ figures are ALREADY USD-normalized upstream (by mql5.com itself), not";
-1 "   left in the account's native currency - `currency` is informational only, no conversion needed --";
show qq[h;"nonUsd:exec signalId from select from snap_mql where currency<>`USD; e:.brk.src.equity[2026.08.01;2026.09.09]; raw:select rawBalance:last balance by signalId from (select from e where signalId in nonUsd, not null balance); snp:`signalId xkey select signalId,currency,balanceUsd from snap_mql; j:raw lj snp; j:update ratio:balanceUsd%rawBalance from j; select n:count i, medianRatio:.brk.pctile[0.5;ratio], minRatio:min ratio, maxRatio:max ratio by currency from 0!j"];

-1 "";
-1 "-- myfxbook: does the SAME check even apply? snap_myfxbook has `currency`/`broker` columns declared";
-1 "   but they are 100% unpopulated in this archive - no per-account currency signal exists to check";
-1 "   against, so myfxbook's $ figures carry an UNVERIFIED currency-normalization risk (myfxbook.com's";
-1 "   own convention, unlike mql5's Signals marketplace, does not automatically normalise to USD) --";
show qq[h;"select nTotal:count i, nCurrency:sum currency<>`, nBroker:sum not null broker from snap_myfxbook"];

// ---- cleanup: leave the remote process as we found it ----
run[h;"delete T,TM,TT from `.scratch"];
hclose h;
-1 "";
-1 "done.";
exit 0
