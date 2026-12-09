//====================================================================
// modules/analytics/brokerTech/brokerTechSourceR.q
//
// Adapter that makes the expanded, two-platform retail HDB (C:/data/retail_new,
// schemas/schema_retail_new.q) look like schema_retail.q's original
// single-platform shape to brokerTech.q's UNCHANGED analytics - loaded
// straight after that file in retail_hdb's cfg (cfg_proc/modules/
// retail/hdb.json), it overrides brokerTech.q's four .brk.src.* window-
// pull functions; nothing else in brokerTech.q, or any caller of it,
// changes at all.
//
// Why an adapter instead of touching brokerTech.q's ~1000 lines of
// analytics: every one of those functions already takes `trades`/`equity`/
// `sig` as a plain parameter (never a bare global reference), so the only
// real seam is "how does a window of trade/equity rows, and the provider
// roster, get pulled out of the HDB in the first place" - exactly the four
// functions this file overrides. Same one-shim-at-the-boundary approach as
// modules/ingest/calendar's cast-from-strings symbol literals or
// eqOhlp.js's shared reader class: adapt the data to the proven code, not
// the other way round.
//
// The two platforms, and what's genuinely different about each:
//   mql      - the ORIGINAL mql5.com "Signals" scrape (schema_retail.q's
//              only source until now) - `trade_mql`/`equity_mql`/
//              `growth_mql`/`sig_mql`, unchanged column shape (sig_mql
//              gained 2 columns - broker, server - not used here, see
//              below). Has a real MT4/5 order-blotter concept: pending
//              orders that never fill (kind=`trade, cancelled=1) and
//              intraday equity samples.
//   fxbook   - myfxbook.com system pages - `trade_myfxbook`/
//              `equity_myfxbook`/`growth_myfxbook`/`sig_myfxbook`. No
//              order-blotter concept at all: every trade row IS a real
//              fill (no kind/cancelled columns exist on that platform),
//              equity is one EOD snapshot/day not an intraday curve, and
//              raw $ balance/equity are simply never populated (only
//              growthPct is - that platform's public pages surface %
//              gain, not the underlying dollar figures).
// The ingest pipeline already UNIONS both into `trade`/`equity`/`growth`
// (platform`+`acctId in place of a single signalId; verified row-for-row
// against trade_mql+trade_myfxbook before writing this - see
// econcal/brokertech migration notes) - this file's real work is just the
// signalId synthesis + the myfxbook backfill, not a second union pass.
//
// signalId synthesis: mql's `signalId` (sig_mql, ~1e5-1e6 range currently)
// and myfxbook's `systemId` (sig_myfxbook, ~1e6-1e7 range currently) are
// two independently-assigned counters from unrelated platforms - close
// enough in range today that a future collision is a real risk, not a
// theoretical one. FXBOOK_OFFSET (1e12) is added to every myfxbook id,
// putting it far outside any range either counter could plausibly reach,
// so the combined signalId is permanently collision-free and still a
// plain sortable long - a drop-in replacement for the original signalId
// everywhere brokerTech.q keys or joins on it.
//
// sig.name for myfxbook is `displayName` (e.g. "IC Markets FERRARI2009"),
// not `systemName`/`username` - it's the richest free-text field myfxbook
// exposes, and, usefully, the one most likely to carry a broker name the
// same way mql's sig.name sometimes does ("Scalp IC Markets ECN", ...) -
// so .brk.broker.tag's existing name-parsing (unchanged) picks up real
// broker attribution for myfxbook providers too, for free. mql's own new
// `broker` column (a controlled-vocabulary code like "ICMarketsSC", not
// directly comparable to .brk.broker.keywords' canonical names) is
// intentionally NOT wired in here - a genuine improvement over name-
// parsing, but a separate enhancement from this migration, not required
// for parity with what the dashboards already show.
//====================================================================
.oq.info.brokerTechSourceR.loaded:0b;

.brk.src.FXBOOK_OFFSET:1000000000000; // 1e12 - see header

//@func   | .brk.src.priv.fixProfit
//@param  | t | table
//@desc
// Fixes a real mql5.com data bug found analyzing this exact `trade`
// window: some broker-suffixed symbol variants (GBPUSDm, EURUSDm, ...)
// report `profit` computed with the wrong contract multiplier - off by
// 4-5 orders of magnitude from what (closePrice-openPrice)*volume
// implies (a 0.04-lot GBPUSDm trade reporting -$588,846 instead of the
// ~-$33 the price move and lot size actually justify). Confirmed NOT
// random noise: every inflated example shares a broker-suffix variant of
// a plain currency pair, and the plain (unsuffixed) symbol's own trades
// are internally consistent (near-zero MAD around their median implied
// multiplier) - so the true multiplier is recoverable by borrowing it
// from whichever variant of that base pair is self-consistent.
//
// Deliberately conservative on two axes, each earned by a false-positive
// found building this:
//   - only symbols matching a plain 6-uppercase-letter currency-pair
//     shape (EURUSD, GBPUSDm - not #DE40/USOIL.S/BTCUSD-style symbols,
//     which were never part of the evidence for this bug and blew up
//     wildly wrong when the same correction was tried on them anyway
//   - only the too-LARGE-multiplier direction (ratio>1000 vs the
//     symbol's trusted reference), and only applied if the recomputed
//     value is actually smaller in magnitude than the original ("do no
//     harm"). The symmetric too-small-multiplier direction has no
//     confirmed real case and instead caught legitimate large-volume
//     trades (a real trade can have unusually large `volume`, in which
//     case the low implied multiplier is volume being genuinely large,
//     not profit being wrong - rederiving profit from that same bad-
//     looking volume then makes it worse, not better)
// Rows this can't judge (no plain-pair reference, e.g. crosses with too
// few clean trades) are left at their original reported profit -
// unverified, not confirmed clean. See q_kdb_gotchas.md.
//@desc
.brk.src.priv.fixProfit:{[t]
  dir:1-2*t[`action]=`sell;
  pd:(t[`closePrice]-t[`openPrice])*dir;
  denom:pd*t[`volume];
  valid:(t[`openPrice]>0) and (t[`closePrice]>0) and (t[`volume]>0) and (1e-9<abs denom) and not null t[`profit];
  implied:?[valid;t[`profit]%denom;0n];
  pairInfo:{[s]
    h:string s;
    isP:(count[h]>=6) and (all (6 sublist h) in .Q.A) and not (3 sublist h)~3 sublist 3 _ h;
    (isP; $[isP;`$6 sublist h;s])
   };
  // pairInfo is a pure function of the symbol value alone - resolve each of the
  // few thousand DISTINCT symbols once and map back, instead of a scalar `each`
  // over every row (8.9M rows / 365d took 32s before this; symbols are ~2.6k).
  usym:distinct t`symbol;
  upi:pairInfo each usym;
  isPairMap:usym!first each upi;
  baseMap:usym!last each upi;
  isPair:isPairMap t`symbol;
  base:baseMap t`symbol;
  t:t,'([]priceDiff:pd;valid:valid;implied:implied;base:base;isPair:isPair);
  vt:select from t where valid, isPair;
  perSym:0!select medImplied:med implied, n:count i by symbol from vt;
  vt2:vt lj `symbol xkey perSym;
  vt2:update ad:abs implied-medImplied from vt2;
  madT:0!select madVal:med ad by symbol from vt2;
  perSym:perSym lj `symbol xkey madT;
  perSym:update relMad:madVal%abs medImplied from perSym;
  perSym:update isClean:(relMad<0.05) and n>=20 from perSym;
  cleanSyms:exec symbol from perSym where isClean;
  refMap:0!select refMult:med implied by base from vt where symbol in cleanSyms;
  t:t lj `base xkey refMap;
  t:update ratio:abs implied%refMult from t;
  t:update candidate:priceDiff*volume*refMult from t;
  t:update isCorrupted:isPair and valid and (not null refMult) and (ratio>1000) and (abs[candidate]<abs profit) from t;
  update profit:?[isCorrupted;candidate;profit] from t};

//@func   | .brk.src.priv.ccyParts
//@param  | c | symbol | a brokerage_myfxbook.currency string
//@return | list | (base ISO currency; divisor) - divisor 100 for cent accounts
//@desc
// "USC Cent"/"USD Cent"/"EUR Cent"/... and the bare cent codes (USC, EUC, GBC,
// AUC, CHC, CAC, CNT) are cent accounts: profit is reported in CENTS and volume in
// cent-lots (1 cent-lot = 0.01 standard lot) - both need /100 (verified against
// implied lots = profit/(priceMove*100000) on USD-quote pairs: ~150 of ~165
// cent accounts sit at exactly 100x). Anything unrecognised (MBT, GLD, LTC, ...
// non-fiat "currencies") passes through unchanged and is converted at rate 1.
//@desc
.brk.src.priv.ccyParts:{[c]
  s:string c;
  sfx:" Cent"~neg[5] sublist s;
  b:$[sfx; `$(count[s]-5) sublist s; c];
  isCent:sfx or b in `USC`EUC`GBC`AUC`CHC`CAC`CNT;
  b:$[b=`USC;`USD; b=`EUC;`EUR; b=`GBC;`GBP; b=`AUC;`AUD; b=`CHC;`CHF; b=`CAC;`CAD; b=`CNT;`USD; b=`RUR;`RUB; b];
  (b; $[isCent;100f;1f])};

//@func   | .brk.src.priv.ccyTable
//@return | table | signalId, ccy (base currency), cdiv (100 for cent accounts)
//@desc
// Per-myfxbook-account currency + cent divisor from brokerage_myfxbook. mql5
// accounts are absent (sig_mql has no currency field) and are treated as USD.
//@desc
.brk.src.priv.ccyTable:{[]
  // currency is an ENUM column - cast to plain symbol or ccy comes out a mixed-type list
  cu:select signalId:systemId+.brk.src.FXBOOK_OFFSET, currency:`$string currency from brokerage_myfxbook;
  u:distinct cu`currency;
  p:.brk.src.priv.ccyParts each u;
  m:([currency:u] ccy:first each p; cdiv:last each p);
  select signalId, ccy, cdiv from cu lj m};

//@func   | .brk.src.priv.flagBadVolume
//@param  | t | table | needs signalId, volume, openPrice, closePrice
//@desc
// A myfxbook scraper column mix-up puts the PRICE into `volume` for many gold/
// index/crypto trades (XAUUSD buy at 4552.93 with volume 4552.93; NAS100 at 24081
// with volume 24081) - 74k trades / 344 accounts in a 180d window, which made
// totalLots absurd (max 1.2M "lots" per trade). Flags volume>=20 that sits within 1%
// of the trade's own open or close price (>=20 keeps a legitimate 1.08-lot
// EURUSD from matching its own price). Also flags any volume>=1000 lots: a residual
// set carries some OTHER price/number in the column (EURUSD "4055 lots") that isn't
// within 1% of its own row's prices, and no real retail trade is 1000+ standard lots.
// Genuine large sizes (e.g. a 200-lot gold account) are deliberately left alone.
// Run BEFORE any unit scaling.
//@desc
.brk.src.priv.flagBadVolume:{[t]
  v:t`volume; o:t`openPrice; c:t`closePrice;
  update vBad:(v>=1000) or (v>=20) and ((abs[v-o]<0.01*o) or (abs[v-c]<0.01*c)) from t};

//@func   | .brk.src.priv.fixCurrency
//@param  | t | table | needs signalId, date, profit, commission, swap, volume
//@desc
// Converts myfxbook profit/commission/swap from the ACCOUNT's own currency into
// USD (cent accounts /100, then monthly-average <ccy>_usd from brokerTechFx.q,
// forward-filled past its last month, static approximation as last resort) and
// rescales cent-lot volume to standard lots. mql5 rows (no currency data) are
// assumed USD and left untouched. Without this, cent/JPY accounts summed as if
// they were dollars: ~60% of the headline myfxbook client loss was unit noise.
//@desc
.brk.src.priv.fixCurrency:{[t]
  if[not `usdPer in key `.brk.fx; 'brokerTechFx_not_loaded];
  t:t lj `signalId xkey .brk.src.priv.ccyTable[];
  t:update mth:`month$date from t;
  t:t lj .brk.fx.usdPer;
  t:update rate:?[not null rate; rate; ?[not null .brk.fx.lastRate ccy; .brk.fx.lastRate ccy;
      ?[not null .brk.fx.staticUsd ccy; .brk.fx.staticUsd ccy; 1f]]] from t;
  t:update fac:rate%?[null cdiv;1f;cdiv], vdiv:?[null cdiv;1f;cdiv] from t;
  t:update profit:profit*fac, commission:commission*fac, swap:swap*fac, volume:volume%vdiv from t;
  `ccy`cdiv`mth`rate`fac`vdiv _ t};

//@func   | .brk.src.priv.imputeVolume
//@param  | t | table | needs signalId, symbol, volume, vBad (from flagBadVolume)
//@desc
// Replaces flagged volumes with the median CLEAN volume for the same account+symbol,
// else the account's overall clean median, else the symbol's window-wide clean median,
// else 0.01. Run AFTER fixCurrency so every median is in standard lots. Profit is
// never touched here - only lot-based metrics (size tiers, exposure, SPLIT routing).
//@desc
.brk.src.priv.imputeVolume:{[t]
  sm:select symMed:med volume by signalId,symbol from t where not vBad, volume>0;
  am:select acctMed:med volume by signalId from t where not vBad, volume>0;
  gm:select gMed:med volume by symbol from t where not vBad, volume>0;
  t:t lj sm; t:t lj am; t:t lj gm;
  t:update volume:?[vBad; ?[not null symMed;symMed;?[not null acctMed;acctMed;?[not null gMed;gMed;0.01]]]; volume] from t;
  `symMed`acctMed`gMed`vBad _ t};

//@func   | .brk.src.trade
//@param  | sDate | date
//@param  | eDate | date
//@desc
// Overrides brokerTech.q's default: the merged `trade` table's window,
// with signalId synthesized from (platform;acctId) and myfxbook's missing
// kind/cancelled/orderType backfilled (see header - it has no pending-
// order concept, so every row is a real, non-cancelled fill; its orderType
// is unknown but every fill maps onto the same `Buy`/`Sell "market" bucket
// .brk.exec.orderMix already recognises). Also runs .brk.src.priv.fixProfit
// to correct the mql contract-multiplier bug described there before any
// downstream analytics ever see `profit`.
//@desc
.brk.src.trade:{[sDate;eDate]
  t:select date,tradeKey,platform,acctId,kind,action,orderType,symbol,openTime,closeTime,
      openPrice,closePrice,sl,tp,volume,commission,swap,profit,cancelled
    from trade where date within (sDate;eDate);
  t:.brk.src.priv.fixProfit t;
  t:update signalId:acctId+(platform=`fxbook)*.brk.src.FXBOOK_OFFSET from t;
  // unit fixes, order matters: flag price-in-volume rows on the RAW volume, then
  // convert currency/cent-lots, then impute the flagged volumes in standard lots
  t:.brk.src.priv.flagBadVolume t;
  t:.brk.src.priv.fixCurrency t;
  t:.brk.src.priv.imputeVolume t;
  // NB: "col^fillval" (the ^ fill operator) raises 'nyi here when col comes
  // straight off a partitioned-table select (even with no attribute set,
  // confirmed via meta) - a kdb+ build limitation, not a type/logic bug.
  // The ternary form below works unconditionally, so use it for every
  // null-fill in this file rather than ^ - see q_kdb_gotchas.
  t:update kind:?[null kind;`trade;kind], cancelled:?[null cancelled;0;cancelled] from t;
  t:update orderType:?[(platform=`fxbook) and null orderType;
      `Buy`Sell[action=`sell]; orderType] from t;
  select date,tradeKey,signalId,kind,action,orderType,symbol,openTime,closeTime,
      openPrice,closePrice,sl,tp,volume,commission,swap,profit,cancelled from t};

//@func   | .brk.src.equity
//@param  | sDate | date
//@param  | eDate | date
//@desc
// Overrides brokerTech.q's default: the merged `equity` table's window,
// signalId synthesized the same way as .brk.src.trade. myfxbook rows carry
// a null balance/equity (see header) - propagates as null through
// .brk.perf.drawdown exactly like a real mql gap would, not a special case.
//@desc
.brk.src.equity:{[sDate;eDate]
  e:select date,platform,acctId,ts,balance,equity from equity where date within (sDate;eDate);
  e:update signalId:acctId+(platform=`fxbook)*.brk.src.FXBOOK_OFFSET from e;
  select date,signalId,ts,balance,equity from e};

//@func   | .brk.src.firstTradeDates
//@param  | sDate | date
//@param  | eDate | date
//@desc
// Overrides brokerTech.q's default: same narrow-scan idea, but the merged
// `trade` table has no plain signalId - synthesize it from platform+acctId
// exactly like .brk.src.trade, without paying for fixProfit or any other
// column this doesn't need.
//@desc
.brk.src.firstTradeDates:{[sDate;eDate]
  t:select date,platform,acctId,openTime from trade where date within (sDate;eDate);
  t:update signalId:acctId+(platform=`fxbook)*.brk.src.FXBOOK_OFFSET from t;
  0!select firstTrade:min openTime by signalId from t};

//@func   | .brk.src.growth
//@param  | sDate | date
//@param  | eDate | date
//@desc
// Overrides brokerTech.q's default: the merged `growth` table's window,
// signalId synthesized the same way. Not currently pulled by the gateway
// (see brokerTech.js's own header - "Provider Growth" is an unbuilt
// dashboard idea), kept symmetric with trade/equity for when it is.
//@desc
.brk.src.growth:{[sDate;eDate]
  g:select date,platform,acctId,growthPct from growth where date within (sDate;eDate);
  g:update signalId:acctId+(platform=`fxbook)*.brk.src.FXBOOK_OFFSET from g;
  select date,signalId,growthPct from g};

//@func   | .brk.src.sig
//@desc
// Overrides brokerTech.q's default: sig_mql + sig_myfxbook unioned into
// schema_retail.q's original 9-column `sig` shape (signalId synthesized
// the same way as trade/equity/growth), PLUS one extra column beyond that
// original shape: `rawBroker`, each platform's own structured broker-code
// field (sig_mql.broker / sig_myfxbook.broker) passed through unmapped -
// .brk.broker.tag does the raw-code-to-canonical-name resolution (see its
// header). Both source tables carry this field for 98%+ of providers
// (confirmed against the real data - 4412/4488 mql, 653/663 myfxbook),
// yet .brk.broker.tag's old NAME-only parsing was resolving barely 5% of
// the whole roster - the other ~95% is exactly why so many accounts
// showed up UNKNOWN before this. Recomputed on every call rather than
// cached at load time - both source tables are a few thousand rows,
// cheap to union fresh, and this sidesteps any question of whether
// sig_mql/sig_myfxbook are guaranteed loaded yet by the time this file's
// own top-level statements would otherwise run (they aren't touched at
// load time at all here - only inside this function body, called long
// after the HDB has fully started).
//@desc
.brk.src.sig:{[]
  m:select signalId,mtVersion,name,authorLogin,authorName,accountType,url,firstSeen,lastSeen,
      rawBroker:broker
    from sig_mql;
  f:select signalId:systemId+.brk.src.FXBOOK_OFFSET,
      mtVersion:0Nj, name:displayName, authorLogin:username, authorName:username,
      accountType:`myfxbook, url, firstSeen, lastSeen, rawBroker:broker
    from sig_myfxbook;
  // brokerage_myfxbook (broker/leverage/currency per myfxbook system, ~14.5k
  // systems vs sig_myfxbook's 663) covers most traded myfxbook accounts that
  // sig_myfxbook doesn't - without these rows every one of them fell to
  // `UNKNOWN in every per-broker rollup. Only systems absent from
  // sig_myfxbook are added (sig_myfxbook stays authoritative where both
  // exist); firstSeen/lastSeen are null since brokerage_myfxbook has none.
  b:select signalId:systemId+.brk.src.FXBOOK_OFFSET,
      mtVersion:0Nj, name:systemName, authorLogin:username, authorName:username,
      accountType:`myfxbook, url, firstSeen:0Np, lastSeen:0Np, rawBroker:broker
    from brokerage_myfxbook where not systemId in exec systemId from sig_myfxbook;
  m,f,b};

//@func   | .brk.src.monthly
//@desc
// Overrides brokerTech.q's default: C:/data/r has no per-month-returns
// table on either platform (schema_retail.q's `monthly` doesn't exist
// here) - an empty stub in the original 5-column shape. Only ever
// consumed for a diagnostic row count in the gateway's SUITE query
// (.brk.perf.monthlyStats, the only real reader, isn't wired into any
// dashboard yet), so an always-empty table is a correct, not a degraded,
// answer for this source.
//@desc
.brk.src.monthly:{[] ([] signalId:`long$(); year:`long$(); month:`long$();
  returnPct:`float$(); yearlyPct:`float$())};

.oq.info.brokerTechSourceR.loaded:1b;
