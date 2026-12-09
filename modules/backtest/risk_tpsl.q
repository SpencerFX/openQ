//====================================================================
// Directory: modules/backtest/risk_tpsl.q
//
// About:
// Stop-loss/take-profit risk-stage models for the backtest engine
// (modules/backtest/backtest.q), plus a trade-level (not bar-level)
// stats report. Requires backtest.q (and the indicators.q it loads)
// already loaded - system "l modules/backtest/backtest.q" from the repo
// root, same convention every sibling file in this directory uses. Not
// loaded automatically by backtest.q itself (unlike indicators.q) -
// whatever wires this in does `system "l modules/backtest/risk_tpsl.q"`
// after backtest.q.
//
// .bt.risk.bracketTPSL and .bt.risk.fixedTPSL are both a {[bars;pos;cfg]
// -> riskedPos} risk-stage function, same contract as .bt.risk.none/
// maxPosition/maxDrawdown in backtest.q - pos here is the PRE-risk
// target position stream (the portfolio stage's rawPos, any float
// magnitude/sign, not necessarily +-1).
//
// Entry/re-entry semantics (shared by both functions - see
// .bt.risk.priv.tpsl below for the implementation):
//   - A trade opens on the bar where signum[pos] first goes from 0 to
//     nonzero, OR flips sign relative to the PREVIOUS bar's signum[pos]
//     (the alpha+sizing stream's own transitions, not this risk stage's
//     output) - that bar's close is the entry price, and the stop/
//     target levels are locked in from that bar's ATR (bracketTPSL) or
//     close*stopPct (fixedTPSL), on the correct side for long vs short.
//   - No breach check happens on the entry bar itself - the stop/target
//     are derived FROM that bar's own close, so checking that same bar's
//     high/low against them would be checking a level against the data
//     it was just computed from; breach checking starts the bar after
//     entry, which is also when execution would first actually be
//     resting an order at that level.
//   - On every later bar while signum[pos] is STILL the same nonzero
//     sign as when the trade opened (not a fresh entry trigger), the
//     bar's high/low are checked against the locked stop/target. If
//     breached, that bar's position is forced flat and the trade is
//     marked done; EVERY bar after that, for as long as the signal
//     keeps signaling the same direction with no 0 or sign-flip in
//     between, also outputs flat. This is a deliberate choice: a stop/
//     target hit is NOT re-armed just because the underlying alpha
//     signal never changed its mind - re-entry requires a fresh entry
//     trigger (signal returns to 0 and back, or flips sign), exactly
//     the same transition that opened the original trade. This keeps a
//     single breach from ever being "counted" more than once and avoids
//     immediately re-opening the identical losing trade one bar later.
//   - If a bar's high AND low both breach (stop and target both touched
//     within the same bar, e.g. a gap), that's still just "breached" -
//     flat for that bar - with no attempt to resolve which one would
//     have hit first intrabar (only high/low are available, not tick
//     sequencing).
//   - Long (tradeSign>0): stop BELOW entry, target ABOVE entry. Short
//     (tradeSign<0): mirrored - stop ABOVE entry, target BELOW entry.
//====================================================================
.oq.info.btRiskTpsl.loaded:0b;

//--------------------------------------------------------------------
// internal: shared stateful scan - see the file header for the
// entry/breach/re-entry semantics both public functions below share.
//--------------------------------------------------------------------

//@func  | .bt.risk.priv.tpslStep
//@param  | rr | float (curried - rrRatio)
//@param  | state | (heldPos;entryPx;stopPx;targetPx;tradeSign;active)
//@param  | x | (pos;sgn;isNew;close;high;low;dist) for one bar
//@desc
// One bar of the scan. state[0] (heldPos) is write-only output, read
// back out after the scan via states[;0] - only state[1..5] actually
// feed the next bar's decision, same convention .bt.risk.maxDrawdown
// uses in backtest.q (its own "equity" is likewise both carried forward
// and read out). A nested lambda can't close over an enclosing local,
// so rrRatio is curried in via bracket-projection before scanning,
// exactly like .bt.risk.maxDrawdown's own step[cfg`ddLimit].
//@desc
.bt.risk.priv.tpslStep:{[rr;state;x]
  pos:x 0; sgn:x 1; isNew:x 2; cl:x 3; hi:x 4; lo:x 5; d:x 6;
  entryPx:state 1; stopPx:state 2; targetPx:state 3; tradeSign:state 4; active:state 5;
  if[isNew;
    stopPx:cl-sgn*d;
    targetPx:cl+sgn*d*rr;
    :(pos;cl;stopPx;targetPx;sgn;1b)
   ];
  if[sgn=0f;
    :(0f;entryPx;stopPx;targetPx;0f;0b)
   ];
  / continuing the same-sign signal (not a fresh entry trigger)
  if[active;
    breached:$[tradeSign>0f;(lo<=stopPx) or hi>=targetPx;(hi>=stopPx) or lo<=targetPx];
    if[breached; :(0f;entryPx;stopPx;targetPx;tradeSign;0b)];
    :(pos;entryPx;stopPx;targetPx;tradeSign;1b)
   ];
  / already stopped out earlier in this same-sign run - stay flat
  (0f;entryPx;stopPx;targetPx;tradeSign;0b)
 };

//@func  | .bt.risk.priv.tpsl
//@param  | bars | table
//@param  | pos | float
//@param  | dist | float column (stop distance in price units, same length as bars)
//@param  | rr | float (rrRatio)
//@desc
// Shared driver for bracketTPSL/fixedTPSL - they differ only in how
// `dist` (the stop distance, in price units) is computed. dist is only
// ever read on a bar where a fresh entry fires (isNew), so for
// fixedTPSL (dist:stopPct*close) that's exactly stopPct*entryPx since
// entryPx IS that bar's close.
//@desc
.bt.risk.priv.tpsl:{[bars;pos;dist;rr]
  sgn:signum pos;
  prevSgn:0f^prev sgn;
  isNew:(sgn<>0f) and sgn<>prevSgn;
  step:.bt.risk.priv.tpslStep[rr];
  states:step\[(0f;0f;0f;0f;0f;0b);flip (pos;sgn;isNew;bars`close;bars`high;bars`low;dist)];
  states[;0]
 };

//--------------------------------------------------------------------
// public risk-stage models
//--------------------------------------------------------------------

//@func  | .bt.risk.bracketTPSL
//@param  | bars | table
//@param  | pos | float
//@param  | cfg | dict
//@desc
//   cfg: reads `atrN` (int, ATR lookback), `stopMult` (float, ATR
//        multiplier for stop distance), `rrRatio` (float, reward:risk
//        ratio - target distance = stopMult*rrRatio*ATR). These exact
//        key names (atrN, stopMult) are shared with portfolio_vol.q's
//        ATR-based position sizing, so one cfg dict keeps the stop
//        distance and the position sizing mutually consistent.
// ATR-based stop-loss/take-profit overlay - see the file header for the
// full entry/breach/re-entry semantics. Returns riskedPos.
//@desc
.bt.risk.bracketTPSL:{[bars;pos;cfg]
  atr:.bt.ind.atr[bars;cfg`atrN];
  dist:(cfg`stopMult)*atr;
  .bt.risk.priv.tpsl[bars;pos;dist;cfg`rrRatio]
 };

//@func  | .bt.risk.fixedTPSL
//@param  | bars | table
//@param  | pos | float
//@param  | cfg | dict
//@desc
//   cfg: reads `stopPct` (float, e.g. 0.01 for 1%), `rrRatio` (float,
//        reward:risk ratio - target distance = stopPct*rrRatio of the
//        entry price).
// Simpler percentage-based stop-loss/take-profit overlay, no ATR
// dependency - same entry/breach/re-entry semantics as bracketTPSL (see
// the file header), just a flat percentage-of-entry-price stop distance
// instead of an ATR-based one. Returns riskedPos.
//@desc
.bt.risk.fixedTPSL:{[bars;pos;cfg]
  dist:(cfg`stopPct)*bars`close;
  .bt.risk.priv.tpsl[bars;pos;dist;cfg`rrRatio]
 };

//--------------------------------------------------------------------
// trade-level stats - the actual risk:reward report .bt.stats' own
// bar-level hitRate/numTrades (see backtest.q) can't give.
//--------------------------------------------------------------------

//@func  | .bt.tradeStats
//@param  | bt | table
//@param  | cfg | dict
//@desc
// NOTE ON NAME: the spec for this function asked for `.bt.stats.trades`,
// but backtest.q already defines `.bt.stats` as a plain FUNCTION, not a
// namespace/dict - and kdb+ genuinely cannot define a dotted child name
// under an existing non-namespace value (confirmed with a minimal
// repro: `.bt.stats:{1};.bt.stats.trades:{1}` raises a load-time error
// whose signaled text is just the new name itself, right where the
// second assignment is parsed - not a runtime/logic error, a structural
// one). Since backtest.q can't be edited here (another agent owns it),
// this is named `.bt.tradeStats` instead to avoid that collision.
//   bt: .bt.run's full output table (has pos,close,high,low,netRet -
//       ATR is recomputed here from bt's own high/low/close, so the
//       pipeline's output schema never needs to change for this).
//   cfg: reads `atrN`, `stopMult` (the same keys bracketTPSL reads -
//        used here purely to express each trade's "risk" in return
//        terms, independent of which risk stage - if any - actually
//        ran).
// A "trade" is one maximal contiguous run of bars where signum[pos] is
// constant and nonzero (a sign change, or a drop to exactly 0, ends a
// trade - `differ` flags every such boundary, cumulated into a group id
// via `sums`). Per trade: realized return is the COMPOUNDED product of
// (1+netRet) over the trade's bars, minus 1 (matching .bt.run's own
// equity-curve compounding convention, not a plain sum of netRet); risk
// is the stop distance in return terms AT ENTRY (stopMult*atr[entryBar]
// /close[entryBar]); R-multiple is realized return / risk. A trade is a
// "win" iff its realized return is strictly positive (so numWins +
// numLosses always equals numTrades exactly - no breakeven bucket).
// Returns a dict: numTrades,numWins,numLosses,winRate,avgRMultiple,
// totalRMultiple,avgWinR,avgLossR.
//@desc
.bt.tradeStats:{[bt;cfg]
  atr:.bt.ind.atr[bt;cfg`atrN];
  sgn:signum bt`pos;
  grp:sums differ sgn;
  t:select from ([] grp;sgn;close:bt`close;netRet:bt`netRet;atr) where sgn<>0f;
  / 0! unkeys the "by grp" result - a keyed table's `tbl`col looks up col
  / as a KEY VALUE (type-mismatches against grp's own int key), not a
  / column name, so every column read below needs the plain form.
  tr:0!select tradeRet:(prd 1+netRet)-1,entryClose:first close,entryAtr:first atr by grp from t;
  / a trade entered during a genuinely flat/stale-price stretch (true
  / range - and so ATR - exactly 0 for cfg`atrN bars running, seen in
  / practice on a thin/illiquid real pair) gives risk:0f, and
  / tradeRet%0f is +-infinity - one such trade then poisons avg/sum
  / across every OTHER trade too (and, one level up, a sweep's
  / cross-symbol average). Floor the denominator away from exact zero,
  / same eps-flooring convention portfolio_vol.q already uses for its
  / own ATR/vol divisions, so this degrades to a large-but-finite
  / R-multiple instead of a real infinity.
  eps:1e-8;
  risk:eps|(cfg[`stopMult]*tr`entryAtr)%tr`entryClose;
  r:tr[`tradeRet]%risk;
  win:tr[`tradeRet]>0f;
  winIdx:where win;
  lossIdx:where not win;
  nTrades:count tr;
  nWins:count winIdx;
  nLosses:count lossIdx;
  `numTrades`numWins`numLosses`winRate`avgRMultiple`totalRMultiple`avgWinR`avgLossR!(
    nTrades;
    nWins;
    nLosses;
    $[nTrades=0;0n;nWins%nTrades];
    $[nTrades=0;0n;avg r];
    $[nTrades=0;0n;sum r];
    $[0=count winIdx;0n;avg r winIdx];
    $[0=count lossIdx;0n;avg r lossIdx])
 };

.oq.info.btRiskTpsl.loaded:1b;
