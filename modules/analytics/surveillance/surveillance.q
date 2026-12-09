//====================================================================
// Directory: modules/analytics/surveillance/surveillance.q
//
// About:
// Regulatory/market-surveillance analytics for the retail broker flow
// already ingested into retail_hdb (schemas/schema_retail_new.q, via
// modules/analytics/brokerTech/*). Flags account activity that market-
// abuse and broker-conduct regulation treats as a red flag:
//
//   - Wash trading / linked-account offsetting - two accounts trading
//     opposite sides of the same symbol at matched size and time, a
//     classic value-transfer / money-laundering typology FX dealers
//     must monitor for (CFTC/FINRA "market-facing" abuse category).
//   - Coordinated account rings - an account that wash-trades against
//     MULTIPLE counterparties, not just one, suggesting common control
//     of several accounts rather than one isolated relationship.
//   - Excessive churning - trading volume disproportionate to account
//     equity, racking up commission/swap cost drag (CFTC/FINRA
//     "customer-facing" abuse category; NFA Compliance Rule 2-36(c)'s
//     "just and equitable principles of trade" standard, extended to
//     account managers/solicitors by Rule 2-39).
//   - Marking the close - trade activity clustered abnormally tightly
//     around the daily FX rollover, a known manipulation window (FINRA
//     has specifically warned marking-the-close detection must not be
//     limited to an arbitrary volume-share threshold - see this
//     module's README).
//   - FIFO / anti-hedging violations - an account holding simultaneous
//     opposite-direction positions in the same symbol, which NFA
//     Compliance Rule 2-43(b) requires be offset first-in-first-out
//     rather than held open as a hedge. Unlike the other patterns here,
//     this one is a direct rule check, not a statistical heuristic.
//
// This is a surveillance AID, not an adjudication: every output here is
// a candidate for human compliance review, scored and ranked, not a
// finding of wrongdoing - see each function's own header for exactly
// what it measures and what it cannot see (no order-book/L2 data, so
// spoofing/layering/quote-stuffing are out of scope for this dataset).
//
// Loaded on retail_hdb (cfg_proc/modules/retail/hdb.json) AFTER
// brokerTech.q/brokerTechFx.q/brokerTechSourceR.q, since every function
// here takes its trade/equity window from .brk.src.*/.brk.executed
// exactly like modules/analytics/brokerTech/api.q does - one shared
// data-access layer, no second copy of the window-pull logic.
//
// Namespaces:
//   .srv.cfg        - detection thresholds, one dict, same style as .brk.cfg
//   .srv.priv.*      - shared index-pairing helper
//   .srv.detect.*   - one function per surveillance pattern, each
//                     returning a ranked candidate table
//   .srv.alert.*    - combined, ranked alert feed across every pattern
//====================================================================
.srv.info.loaded:0b;

//@func | .srv.cfg
//@desc
// Detection thresholds. All illustrative starting points, not back-tested
// against confirmed-abuse ground truth (there is none in this dataset) -
// tune against reviewed cases once a human compliance reviewer starts
// triaging this module's output.
//@desc
.srv.cfg:`washVolTolPct`washVolBucketSize`washMaxGroupPairs`washBucketMinutes`washMinMatches`coordMinCounterparties`churnMinTradesPerDay`churnMinCostDragPct`rolloverUTCMinOfDay`rolloverWindowMin`markingMinTrades`markingMinLift`hedgeMaxGroupSize!(
  15f;    // wash trading: max volume mismatch between two "matched" trades, percent
  0.05;   // wash trading: volume is pre-bucketed to this width (lots) before grouping -
          // see .srv.detect.washPairs's header for why this has to happen before pairing
  2000;   // wash trading: a (symbol,bucket,volBucket) cell producing more candidate
          // pairs than this is skipped outright rather than paired - see same header
  1;      // wash trading: bucket width (minutes) treated as "simultaneous"
  3;      // wash trading: min matched trades between a pair before flagging it
  3;      // coordinated rings: min distinct counterparties before flagging an account
  10f;    // churning: min trades/day before an account is even considered
  5f;     // churning: min (commission+swap)/avgEquity %, over the window, to flag
  1260;   // marking-the-close: rollover time-of-day, minutes since UTC midnight (21:00 UTC)
  5;      // marking-the-close: window (minutes) either side of rollover counted as "near"
  20;     // marking-the-close: min trades before an account is even considered
  3f;     // marking-the-close: min (observed%/expected-by-chance%) ratio to flag
  300);   // hedging check: an (account,symbol) group with more open positions than
          // this is skipped outright rather than paired - see .srv.detect.hedgingViolations

//@func   | .srv.priv.allPairIdx
//@param  | n | -7 | group size
//@return | (-7h;-7h) | parallel (i;j) index vectors, every i<j pair, 0..n-1
//@desc
// Every unique unordered pair of row positions in an n-row group, used by
// every detector below that needs "compare each pair of trades in this
// (account|symbol|bucket) group" without an O(n^2) non-equi join against
// the whole table - grouping first keeps each `each` call's n small.
//@desc
.srv.priv.allPairIdx:{[n]
 if[n<2; :(`long$();`long$())];
 x:til n-1;
 // NB: `n-x-1` parses right-to-left as n-(x-1), NOT (n-x)-1 - the classic
 // q no-precedence gotcha. Parenthesize explicitly rather than rely on
 // left-to-right reading.
 a:raze {[n;x] ((n-x)-1)#x}[n] each x;
 b:raze {[n;x] (x+1)+til (n-x)-1}[n] each x;
 (a;b)
 };

//@func   | .srv.priv.crossIdx
//@param  | nb | -7 | left-list length
//@param  | ns | -7 | right-list length
//@return | (-7h;-7h) | parallel (i;j) index vectors - every (i,j) in 0..nb-1 x 0..ns-1
//@desc
// Full cross product of two index ranges, used to pair every "buy" against
// every "sell" within one bucketed group (.srv.detect.washPairs) - unlike
// .srv.priv.allPairIdx (same-list, i<j, used where every row is comparable
// to every other), this is for two ALREADY-DISJOINT lists where every
// combination is wanted.
//@desc
.srv.priv.crossIdx:{[nb;ns]
 if[(nb<1) or ns<1; :(`long$();`long$())];
 i:raze {[ns;x] ns#x}[ns] each til nb;
 j:raze nb#enlist til ns;
 (i;j)
 };

//--------------------------------------------------------------------
// Wash trading / linked-account offsetting (.srv.detect.washPairs/washTrading)
//--------------------------------------------------------------------

//@func   | .srv.detect.washPairs
//@param  | trades | table | executed trades (.brk.executed .brk.src.trade[...])
//@return | 99 | One row per matched opposite-side trade pair across two DIFFERENT accounts
//@desc
// Groups trades by (symbol, minute-bucket of openTime, rounded volume) -
// "near-simultaneous, near-identical-size, on the same instrument" - then
// crosses the buy side against the sell side within each group, keeping
// pairs from two DIFFERENT accounts whose volumes match within
// .srv.cfg`washVolTolPct. This is the literal signature of a wash trade:
// two accounts crossing the same size at the same moment, so one side's
// "loss" is the other side's matching "gain" - a classic way to move
// value between accounts while it is booked as ordinary trading P&L.
//
// Volume is bucketed to .srv.cfg`washVolBucketSize BEFORE grouping, not
// filtered afterward - grouping by (symbol,bucket) alone, on a busy
// instrument's open, can put thousands of unrelated trades in one group,
// and the i<j all-pairs comparison that scale calls for took down the
// first production run of this detector with a workspace-full crash
// (kdb+ 'wsfull) on the predecessor retail_hdb. Bucketing volume into the grouping key
// itself splits that crowd by size first - only trades already close in
// size land in the same group - and .srv.cfg`washMaxGroupPairs is a hard
// backstop: a (symbol,bucket,volBucket) cell whose buy-count*sell-count
// still exceeds it is skipped outright rather than paired, since a group
// that crowded is almost certainly ordinary liquid-market activity, not
// two accounts deliberately crossing each other.
//@desc
.srv.detect.washPairs:{[trades]
 // tkA/tkB carry trade.tradeKey through - a string (schema_retail_new.q),
 // not a symbol; must match here or an empty (no-pairs-found) result and a
 // real one disagree on type, same class of bug as the table-concat
 // column-type-mismatch gotcha.
 result:([] symbol:`symbol$(); bucket:`minute$(); sidA:`long$(); sidB:`long$();
   tkA:(); tkB:(); volA:`float$(); volB:`float$(); volDiffPct:`float$());
 t:select signalId,action,volume,tradeKey,openTime,symbol from trades where action in `buy`sell;
 if[0<count t;
   vbs:.srv.cfg`washVolBucketSize;
   maxPairs:.srv.cfg`washMaxGroupPairs;
   t:update bucket:`minute$openTime, volBucket:vbs*"j"$0.5+volume%vbs from t;
   buyG:0!select bSid:signalId, bVol:volume, bKey:tradeKey by symbol,bucket,volBucket from t where action=`buy;
   selG:0!select sSid:signalId, sVol:volume, sKey:tradeKey by symbol,bucket,volBucket from t where action=`sell;
   if[(0<count buyG) and 0<count selG;
     j:ej[`symbol`bucket`volBucket;buyG;selG];
     if[0<count j;
       j:update nPairs:(count each bSid)*count each sSid from j;
       j:select from j where 0<nPairs, nPairs<=maxPairs;
       if[0<count j;
         oneGroup:{[row]
           idx:.srv.priv.crossIdx[count row`bSid;count row`sSid];
           ([] sidA:row[`bSid] idx 0; sidB:row[`sSid] idx 1;
             tkA:row[`bKey] idx 0; tkB:row[`sKey] idx 1;
             volA:row[`bVol] idx 0; volB:row[`sVol] idx 1)
           };
         pairs:raze {[sym;bkt;p] update symbol:sym, bucket:bkt from p}'[j`symbol;j`bucket;oneGroup each j];
         pairs:select from pairs where sidA<>sidB;
         if[0<count pairs;
           pairs:update volDiffPct:100*abs[volA-volB]%(volA|volB) from pairs;
           result:select symbol,bucket,sidA,sidB,tkA,tkB,volA,volB,volDiffPct
             from pairs where volDiffPct<=.srv.cfg`washVolTolPct
          ]
        ]
      ]
    ]
  ];
 result
 };

//@func   | .srv.detect.washTrading
//@param  | trades | table
//@return | 99 | One row per account-pair with >= washMinMatches matched trades
//@desc
// Rolls .srv.detect.washPairs up to the account-pair level - the unit a
// compliance reviewer actually cares about ("these two accounts keep
// crossing each other"), not the individual matched trade.
//@desc
.srv.detect.washTrading:{[trades]
 m:.srv.detect.washPairs trades;
 empty:([] sidA:`long$(); sidB:`long$(); nMatches:`long$(); matchedVol:`float$();
   nSymbols:`long$(); firstTime:`timestamp$(); lastTime:`timestamp$());
 if[0=count m; :empty];
 m:update pLo:sidA&sidB, pHi:sidA|sidB from m;
 roll:0!select nMatches:count i, matchedVol:sum volA+volB, nSymbols:count distinct symbol,
     firstTime:min bucket, lastTime:max bucket
   by sidA:pLo, sidB:pHi from m;
 `nMatches xdesc select from roll where nMatches>=.srv.cfg`washMinMatches
 };

//@func   | .srv.detect.coordinatedAccounts
//@param  | trades | table
//@return | 99 | One row per account that wash-trades against >= coordMinCounterparties distinct others
//@desc
// An account that matches against one counterparty might be an isolated
// relationship; an account that matches against THREE OR MORE distinct
// counterparties, all via the same wash-trading signature, looks more
// like a ring of commonly-controlled accounts distributing value or
// generating fake volume together.
//@desc
.srv.detect.coordinatedAccounts:{[trades]
 pairs:.srv.detect.washTrading trades;
 empty:([] signalId:`long$(); nCounterparties:`long$(); totalMatches:`long$(); totalMatchedVol:`float$());
 if[0=count pairs; :empty];
 long:(select signalId:sidA, counterparty:sidB, nMatches, matchedVol from pairs),
   (select signalId:sidB, counterparty:sidA, nMatches, matchedVol from pairs);
 roll:0!select nCounterparties:count distinct counterparty, totalMatches:sum nMatches,
     totalMatchedVol:sum matchedVol
   by signalId from long;
 `nCounterparties xdesc select from roll where nCounterparties>=.srv.cfg`coordMinCounterparties
 };

//--------------------------------------------------------------------
// Churning (.srv.detect.churning)
//--------------------------------------------------------------------

//@func   | .srv.detect.churning
//@param  | trades  | table | executed trades
//@param  | equity  | table | .brk.src.equity[...] window
//@return | 99 | One row per account flagged for excessive trading relative to its own equity
//@desc
// Turnover (traded volume) and cost drag (commission+swap) measured
// against the account's own average equity over the window, not against
// a book-wide average - a small account trading a little looks the same
// as a large account trading proportionally little; this flags trading
// that is disproportionate to the account's OWN size, the CFTC's
// "customer-facing abuse" definition of churning.
//@desc
.srv.detect.churning:{[trades;equity]
 perAcct:0!select nTrades:count i, totalVolume:sum volume, grossCommission:sum abs commission,
     grossSwap:sum abs swap, grossProfit:sum profit,
     firstTrade:min openTime, lastTrade:max closeTime
   by signalId from trades;
 avgEq:0!select avgEquity:avg equity by signalId from equity where equity>0;
 m:perAcct lj `signalId xkey avgEq;
 m:update daySpan:1|1+`long$(`date$lastTrade)-`date$firstTrade from m;
 m:update tradesPerDay:nTrades%daySpan,
     turnoverRatio:?[(not null avgEquity) and avgEquity>0; totalVolume%avgEquity; 0n],
     costDragPct:?[(not null avgEquity) and avgEquity>0; 100*(grossCommission+grossSwap)%avgEquity; 0n]
   from m;
 flagged:select from m where nTrades>0, tradesPerDay>=.srv.cfg`churnMinTradesPerDay,
     costDragPct>=.srv.cfg`churnMinCostDragPct;
 `costDragPct xdesc select signalId,nTrades,tradesPerDay,totalVolume,turnoverRatio,
     grossCommission,grossSwap,costDragPct,grossProfit,avgEquity from flagged
 };

//--------------------------------------------------------------------
// Marking the close (.srv.detect.markingClose)
//--------------------------------------------------------------------

//@func   | .srv.detect.markingClose
//@param  | trades | table | executed trades
//@return | 99 | One row per account whose trade closes cluster abnormally near the daily FX rollover
//@desc
// For every account, the share of its trade CLOSES that land within
// .srv.cfg`rolloverWindowMin minutes of the daily rollover
// (.srv.cfg`rolloverUTCMinOfDay, default 21:00 UTC) is compared against
// the share that would land there by pure chance if closes were spread
// uniformly across the day. liftRatio is observed/expected - an account
// closing trades near rollover many times more often than chance is a
// candidate for marking-the-close review (used historically to influence
// a reported settlement price or rollover/swap charge).
//
// Per FINRA's own guidance (see this module's directory header),
// marking-the-close is NOT just a last-5-minutes/25%-of-volume pattern -
// this measures concentration at the rollover instant directly, with no
// size threshold, so it does not inherit that known blind spot.
//@desc
.srv.detect.markingClose:{[trades]
 t:select signalId,closeTime from trades where not null closeTime;
 t:update modMin:`int$`minute$closeTime from t;
 rv:`int$.srv.cfg`rolloverUTCMinOfDay;
 win:`int$.srv.cfg`rolloverWindowMin;
 t:update rawDist:abs modMin-rv from t;
 t:update distMin:rawDist & 1440-rawDist from t;
 t:update nearClose:distMin<=win from t;
 roll:0!select nTrades:count i, nNearClose:sum nearClose by signalId from t;
 roll:update pctNearClose:100*nNearClose%nTrades from roll;
 roll:select from roll where nTrades>=.srv.cfg`markingMinTrades;
 expectedPct:100*(2*win+1)%1440;
 roll:update expectedPct:expectedPct, liftRatio:pctNearClose%expectedPct from roll;
 `liftRatio xdesc select from roll where liftRatio>=.srv.cfg`markingMinLift
 };

//--------------------------------------------------------------------
// FIFO / anti-hedging rule check (.srv.detect.hedgingViolations)
//--------------------------------------------------------------------

//@func   | .srv.detect.hedgingViolations
//@param  | trades | table | executed trades
//@return | 99 | One row per pair of same-account, same-symbol, time-overlapping opposite-direction positions
//@desc
// NFA Compliance Rule 2-43(b) requires a US-regulated retail forex dealer
// (FDM) to offset a customer's same-size opposite-direction position
// FIFO rather than let the account carry both sides open as a hedge.
// This function finds every instance of that pattern mechanically - any
// account holding a long and a short position open on the same symbol
// at the same time - with NO jurisdiction awareness.
//
// That matters: confirmed against this platform's real data, this
// pattern is common (thousands of instances, concentrated in a handful
// of very active accounts) - almost certainly because most of this
// dataset's accounts run on non-US brokers (mql5/myfxbook signal
// providers), where hedging is an ordinary, explicitly PERMITTED account
// feature, not a rule violation at all. See
// .srv.detect.concurrentHedgeAccounts and .srv.alert.all for how this
// gets surfaced responsibly - as "concurrent hedge activity to review,"
// not an asserted violation.
//@desc
.srv.detect.hedgingViolations:{[trades]
 t:select signalId,symbol,action,openTime,closeTime,tradeKey from trades where action in `buy`sell;
 grp:0!select action,openTime,closeTime,tradeKey by signalId,symbol from t;
 grp:update n:count each action from grp;
 // n<=hedgeMaxGroupSize: same defensive cap as .srv.detect.washPairs - an
 // account with an extreme number of open positions in one symbol would
 // otherwise cost O(n^2) pairs to check; bounded in practice (one
 // account's own trade count in one symbol), but capped anyway since
 // this exact class of oversight already crashed the predecessor retail_hdb once.
 grp:select from grp where n>=2, n<=.srv.cfg`hedgeMaxGroupSize;
 // tkA/tkB: string, not symbol - see .srv.detect.washPairs's identical note.
 empty:([] signalId:`long$(); symbol:`symbol$(); tkA:(); tkB:();
   openA:`timestamp$(); openB:`timestamp$(); overlapMin:`float$());
 if[0=count grp; :empty];
 oneGroup:{[row]
   idx:.srv.priv.allPairIdx count row`action;
   actA:row[`action] idx 0; actB:row[`action] idx 1;
   oA:row[`openTime] idx 0; oB:row[`openTime] idx 1;
   cA:row[`closeTime] idx 0; cB:row[`closeTime] idx 1;
   ([] actA; actB; openA:oA; openB:oB; closeA:cA; closeB:cB;
     tkA:row[`tradeKey] idx 0; tkB:row[`tradeKey] idx 1)
   };
 pairs:raze {[sid;sym;p] update signalId:sid, symbol:sym from p}'[grp`signalId;grp`symbol;oneGroup each grp];
 if[0=count pairs; :empty];
 pairs:select from pairs where actA<>actB;
 if[0=count pairs; :empty];
 effA:?[null pairs`closeA; 0Wp; pairs`closeA];
 effB:?[null pairs`closeB; 0Wp; pairs`closeB];
 pairs:update effCloseA:effA, effCloseB:effB from pairs;
 pairs:update overlaps:(openA<=effCloseB) and (openB<=effCloseA) from pairs;
 pairs:select from pairs where overlaps;
 if[0=count pairs; :empty];
 overlapStart:pairs[`openA]|pairs[`openB];
 overlapEnd:pairs[`effCloseA]&pairs[`effCloseB];
 pairs:update overlapMin:`float$(overlapEnd-overlapStart)%60000000000 from pairs;
 select signalId,symbol,tkA,tkB,openA,openB,overlapMin from pairs
 };

//@func   | .srv.detect.concurrentHedgeAccounts
//@param  | trades | table
//@return | 99 | One row per account with at least one concurrent-hedge instance
//@desc
// Account-level rollup of .srv.detect.hedgingViolations - the unit
// .srv.alert.all surfaces (one alert per account, not one per overlapping
// pair - a single very active account can otherwise produce thousands of
// near-duplicate rows and bury every other finding). See
// .srv.detect.hedgingViolations's header for the jurisdiction caveat this
// rollup inherits in full: this counts a real, mechanical pattern, not a
// confirmed rule violation.
//@desc
.srv.detect.concurrentHedgeAccounts:{[trades]
 v:.srv.detect.hedgingViolations trades;
 empty:([] signalId:`long$(); nInstances:`long$(); nSymbols:`long$();
   maxOverlapMin:`float$(); totalOverlapMin:`float$());
 if[0=count v; :empty];
 `nInstances xdesc 0!select nInstances:count i, nSymbols:count distinct symbol,
     maxOverlapMin:max overlapMin, totalOverlapMin:sum overlapMin
   by signalId from v
 };

//--------------------------------------------------------------------
// Combined alert feed (.srv.alert.all)
//--------------------------------------------------------------------

//@func   | .srv.alert.all
//@param  | trades | table | .brk.executed .brk.src.trade[sDate;eDate]
//@param  | equity | table | .brk.src.equity[sDate;eDate]
//@return | 99 | signalId,kind,severity,counterpartyId,metric,obsValue,threshold,message - same shape family as .brk.alert.breaches
//@desc
// One row per flagged account per pattern (a wash-trading pair produces
// two rows, one per side, each naming the other as counterpartyId) -
// the single feed the Surveillance Overview page ranks and filters.
// Severity is pattern-specific: HIGH for a direct rule violation
// (hedging) or a wash-trading/ring finding (money-transfer risk is
// serious even at low trade counts), MEDIUM for the statistical
// churning/marking-the-close patterns, which need a human to confirm
// intent before they mean anything on their own.
//@desc
.srv.alert.all:{[trades;equity]
 wash:.srv.detect.washTrading trades;
 coord:.srv.detect.coordinatedAccounts trades;
 churn:.srv.detect.churning[trades;equity];
 mark:.srv.detect.markingClose trades;
 hedge:.srv.detect.concurrentHedgeAccounts trades;

 a1:select signalId:sidA, counterpartyId:sidB, kind:`WASH_TRADING, severity:`HIGH,
     metric:`nMatches, obsValue:`float$nMatches, threshold:`float$.srv.cfg`washMinMatches,
     message:`$"matched opposite-side trades against one counterparty look like wash trading"
   from wash;
 a1b:select signalId:sidB, counterpartyId:sidA, kind:`WASH_TRADING, severity:`HIGH,
     metric:`nMatches, obsValue:`float$nMatches, threshold:`float$.srv.cfg`washMinMatches,
     message:`$"matched opposite-side trades against one counterparty look like wash trading"
   from wash;
 a2:select signalId, counterpartyId:0Nj, kind:`COORDINATED_RING, severity:`HIGH,
     metric:`nCounterparties, obsValue:`float$nCounterparties,
     threshold:`float$.srv.cfg`coordMinCounterparties,
     message:`$"wash-trading signature against multiple distinct counterparties"
   from coord;
 a3:select signalId, counterpartyId:0Nj, kind:`CHURNING, severity:`MEDIUM,
     metric:`costDragPct, obsValue:costDragPct, threshold:`float$.srv.cfg`churnMinCostDragPct,
     message:`$"commission/swap drag high relative to the account's own average equity"
   from churn;
 a4:select signalId, counterpartyId:0Nj, kind:`MARKING_CLOSE, severity:`MEDIUM,
     metric:`liftRatio, obsValue:liftRatio, threshold:`float$.srv.cfg`markingMinLift,
     message:`$"trade closes cluster near the daily rollover far more than chance predicts"
   from mark;
 // MEDIUM, not HIGH - this is ordinary, broker-permitted trading for any
 // account not on a US-regulated FDM, which is most of this dataset (see
 // .srv.detect.hedgingViolations's header). Flagged for review, not
 // asserted as a violation.
 a5:select signalId, counterpartyId:0Nj, kind:`CONCURRENT_HEDGE, severity:`MEDIUM,
     metric:`nInstances, obsValue:`float$nInstances, threshold:1f,
     message:`$"holds simultaneous opposite-direction positions in the same symbol - a rule violation ONLY if this account's broker is a US-regulated FDM (NFA Rule 2-43(b)); ordinary and legal hedging on most other brokers - verify the broker/jurisdiction before treating as a breach"
   from hedge;
 `severity`kind xasc raze (a1;a1b;a2;a3;a4;a5)
 };

.srv.info.loaded:1b;
