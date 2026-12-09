// schemas/schema_retail_new.q
//
// Serves retail_hdb (cfg_proc/modules/retail/hdb.json, :5126) - the live,
// cut-over HDB at C:/data/retail_new. Originally written as a corrected-
// type sibling of the predecessor HDB's own schema file (ports 5079/5125,
// hdbroot C:/data/retail); that predecessor and its schema file have
// since been decommissioned and deleted (2026-11-13) - comparisons to it
// below are kept for the historical rationale, not because that file
// still exists.
//
// Built by scripts/other/migrateRetailNew.q, the one-time per-day
// migration that read the old root via IPC and rewrote every partition
// here. Column SHAPES are identical to the predecessor schema, plus one
// table added (brokerage_myfxbook - see below) and ONE type actually
// changed:
//
//   trade.tradeKey   `symbol$() -> ()   (a real string, not a sym)
//
// tradeKey is a per-trade hash-like identifier - confirmed 100% unique
// (every row its own value, never repeated) against both the raw
// trade_myfxbook sibling table and this merged `trade` table itself. A
// kdb+ symbol, enumerated or not, is permanently interned into the
// process-wide global symbol pool the instant it's loaded - there is no
// "unintern" - so a column that is unique by construction gets zero
// benefit from the symbol type's whole reason to exist (dedupe/reuse) and
// pays its full memory + GC cost forever. This is what inflated
// retail_hdb's resident memory: confirmed symw (the global symbol pool)
// at 4.4GB and a custom enum domain (sym_myfxbook) grown to 49,091,409
// fully-distinct entries (~2GB) purely from re-ingesting tradeKey values
// - see [[retail-data-quality-findings]] / the sym_myfxbook ingest fix in
// fxBookScraper/q/{backfill_trade_myfxbook,myfxbook_r}.q. Storing tradeKey
// as a plain string (a char-vector per row, column type 0h once populated
// - same convention as any other free-text column in this codebase) means
// it is never touched by `.Q.en`/`.Q.dpft`'s enumeration pass and never
// enters the global symbol pool at all.
//
// sig_myfxbook.systemId was ALSO tried as `symbol$() (the original ask:
// "systemId should be a sym for easy lookup and performance") and reverted
// - confirmed by running the real pipeline against it that this breaks
// brokerTechSourceR.q's `.brk.src.priv.ccyTable` (does arithmetic,
// `systemId+.brk.src.FXBOOK_OFFSET`, to build the universal `signalId` join
// key every other table uses) and `.brk.src.sig`'s union of sig_myfxbook
// against brokerage_myfxbook (`not systemId in exec systemId from
// sig_myfxbook` - a type-identity membership test across both tables'
// systemId columns). systemId is load-bearing as a NUMBER in this
// pipeline; `signalId` (always long, everywhere) is the actual
// high-volume join/group key the rest of the analytics stack uses, and at
// sig_myfxbook's own scale (663 rows) a symbol vs long lookup is not a
// measurable performance difference either way. Kept as `long$(), matching
// the predecessor schema, to avoid a real, demonstrated breakage for no
// real gain.
//
// brokerage_myfxbook ADDED here (the predecessor schema didn't declare it, but
// it's NOT a vestigial raw-platform-split table like trade_myfxbook/etc -
// `.brk.src.priv.ccyTable`/`.brk.src.sig` read it directly and it's a hard
// dependency of the live currency/cent-account-correction pipeline (see
// [[retail-data-quality-findings]]). Missing it is what broke the first
// cutover attempt (`.brk.src.trade` failed outright, 'brokerage_myfxbook -
// undefined variable). Copied through unchanged, including systemId as
// `long$() for the same reason as sig_myfxbook's above.
//
// Everything else - column names, order, every other type - is identical
// to the predecessor schema; see brokerTechSourceR.q's own header for the
// full dataset background (two-platform merge, its adapter role, what's
// on disk but not declared here).
.oq.schema.info.retail.loaded:0b;

trade:([] platform:`symbol$(); acctId:`long$(); tradeKey:(); kind:`symbol$();
  action:`symbol$(); orderType:`symbol$(); symbol:`symbol$();
  openTime:`timestamp$(); closeTime:`timestamp$();
  openPrice:`float$(); closePrice:`float$(); sl:`float$(); tp:`float$();
  volume:`float$(); commission:`float$(); swap:`float$(); profit:`float$();
  cancelled:`long$(); comment:`symbol$(); collectedAt:`timestamp$();
  username:`symbol$(); systemName:`symbol$(); ticket:`symbol$();
  pips:`float$(); gainPct:`float$(); durationSec:`long$());

equity:([] platform:`symbol$(); acctId:`long$(); ts:`timestamp$();
  balance:`float$(); equity:`float$());

growth:([] platform:`symbol$(); acctId:`long$(); growthPct:`float$());

sig_mql:([] signalId:`long$(); mtVersion:`long$(); name:`symbol$();
  authorLogin:`symbol$(); authorName:`symbol$(); accountType:`symbol$();
  url:`symbol$(); firstSeen:`timestamp$(); lastSeen:`timestamp$();
  broker:`symbol$(); server:`symbol$());

// Full on-disk shape (13 cols) - the predecessor schema's stub this was
// copied from only declared the first 7; broker/brokerSlug/brokerId/leverage/
// platform/tags are real columns too (confirmed via `meta` against the
// live retail_hdb) and .brk.src.sig reads `broker` directly - dropping
// them during migration broke that call ('broker, undefined variable).
sig_myfxbook:([] systemId:`long$(); username:`symbol$(); systemName:`symbol$();
  displayName:`symbol$(); url:`symbol$(); firstSeen:`timestamp$(); lastSeen:`timestamp$();
  broker:`symbol$(); brokerSlug:`symbol$(); brokerId:`long$(); leverage:`symbol$();
  platform:`symbol$(); tags:`symbol$());

brokerage_myfxbook:([] systemId:`long$(); username:`symbol$(); systemName:`symbol$();
  url:`symbol$(); accountType:`symbol$(); currency:`symbol$(); broker:`symbol$();
  brokerSlug:`symbol$(); brokerId:`long$(); leverage:`symbol$(); platform:`symbol$();
  tags:`symbol$(); collectedAt:`symbol$());

//@func   | .oq.schema.tables
//@return | 12 | This schema's declared table set (the predecessor schema's 5 + brokerage_myfxbook)
.oq.schema.tables:{[] `trade`equity`growth`sig_mql`sig_myfxbook`brokerage_myfxbook};

.oq.schema.info.retail.loaded:1b;
