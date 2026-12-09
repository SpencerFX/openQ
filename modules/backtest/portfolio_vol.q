//====================================================================
// Directory: modules/backtest/portfolio_vol.q
//
// About:
// Volatility-based portfolio-construction extensions for the backtest
// engine (modules/backtest/backtest.q) - three more
// {[bars;insight;cfg] -> rawPos} models alongside the two shipped in
// backtest.q itself (.bt.portfolio.direction / .bt.portfolio.
// confidenceWeighted), all using the shared indicator library
// (modules/backtest/indicators.q, .bt.ind.*) to scale size by recent
// realized volatility or ATR instead of sizing blindly to +-1.
// Loaded by whatever loads backtest.q + indicators.q first (this file
// is NOT loaded by backtest.q itself - see the orchestrator's wiring).
//
// Design note - confidence and vol-targeting don't duplicate:
//   .bt.portfolio.volTarget ignores insight`confidence entirely (full
//   vol-targeted size at direction's sign) - the vol-targeting analogue
//   of .bt.portfolio.direction in backtest.q, which likewise ignores
//   confidence. .bt.portfolio.confVolWeighted is the vol-targeting
//   analogue of .bt.portfolio.confidenceWeighted: it multiplies
//   volTarget's own output by confidence, built literally on top of
//   volTarget (not a reimplementation) exactly the way
//   confidenceWeighted's relationship to direction works in
//   backtest.q. This mirrors that exact pair instead of inventing a
//   third, genuinely-different confidence semantics.
//
// Guard-rail actually verified empirically on this build (see
// [[q-kdb-gotchas]] for the rest of this list):
//   - float%0f is 0w (infinity), NOT an error and NOT null - fine on
//     its own. But 0f*0w IS 0n (null) - confirmed via `show 0*0w` at a
//     q prompt. Since direction is 0f whenever an alpha is flat, a
//     naive `direction*(targetVol%realizedVol)` computed on a
//     zero-vol bar would multiply 0 by infinity and silently inject a
//     null into rawPos. Every division below therefore floors its
//     denominator away from exact zero with .bt.portfolio.priv.eps|
//     BEFORE the multiply, so the ratio itself is always a large-but-
//     finite number, never literally 0w - 0*large-finite stays 0, not
//     null.
//   - That null-avoidance matters doubly because of a second confirmed
//     quirk: `&` (min) propagates a null operand (5.0&0n is 0n), but
//     `|` (max) instead DISCARDS a null operand and returns the other
//     side unchanged (5.0|0n is 5f, not null/5f-ish) - confirmed via
//     `show 5.0&0n; show 5.0|0n` at a q prompt. That means the standard
//     clip idiom used throughout this repo, (neg m)|(m&pos), does NOT
//     reliably neutralize a null pos - a null fed into m&pos stays
//     null, and the outer |0n then silently resolves to (neg m), i.e.
//     a null position would turn into -maxAbsPos, not 0 and not a
//     clipped version of whatever the real (non-null) answer should
//     have been. So nulls must never reach the clip in the first
//     place - the eps-floor above is load-bearing, not cosmetic.
//====================================================================
.oq.info.btPortfolioVol.loaded:0b;

// floor for any denominator below, kept well under any realistic
// realized-vol or ATR-stop-fraction value so it only ever bites on a
// genuine exact-zero warm-up bar, never distorts a real reading.
.bt.portfolio.priv.eps:1e-8;

//@func  | .bt.portfolio.volTarget
//@param  | bars | table
//@param  | insight | dict
//@param  | cfg | dict
//@desc
//   cfg: reads `volN` (int, lookback for .bt.ind.realizedVol),
//        `targetVol` (float, annualized target, e.g. 0.10 for 10%/yr),
//        `maxAbsPos` (float, hard cap - same key .bt.risk.maxPosition
//        uses), `barsPerYear` (float, annualization factor)
// Classic vol-targeting: size inversely proportional to recent
// realized volatility, scaled so the position's own expected
// annualized vol roughly matches targetVol. Ignores confidence (see
// this file's header design note) - pairs with
// .bt.portfolio.confVolWeighted the way .bt.portfolio.direction pairs
// with .bt.portfolio.confidenceWeighted in backtest.q. realizedVol is
// floored away from exact 0 before dividing (see header) so a flat
// (direction 0) bar during warm-up stays exactly 0, never 0n.
//@desc
.bt.portfolio.volTarget:{[bars;insight;cfg]
  rv:.bt.ind.realizedVol[bars`close;cfg`volN;cfg`barsPerYear];
  rvSafe:.bt.portfolio.priv.eps|rv;
  raw:(insight`direction)*(cfg`targetVol)%rvSafe;
  mx:cfg`maxAbsPos;
  (neg mx)|mx&raw
 };

//@func  | .bt.portfolio.atrRiskSized
//@param  | bars | table
//@param  | insight | dict
//@param  | cfg | dict
//@desc
//   cfg: reads `atrN` (int, ATR lookback), `stopMult` (float, ATR
//        multiplier for the stop distance - SAME key spelling
//        risk_tpsl.q's ATR-based stop-loss uses, so one shared cfg
//        dict keeps sizing and the actual stop distance mutually
//        consistent), `riskPerTrade` (float, e.g. 0.01 for 1%),
//        `maxAbsPos` (float, cap)
// Risk-based position sizing tied to an ATR stop distance: sizes so
// that if price moves stopMult*ATR against the position, the loss
// equals exactly riskPerTrade of notional. stopDistanceFraction (the
// stop distance expressed as a fraction of price) is floored away
// from exact 0 before dividing (see header), same reasoning as
// volTarget - an ATR of 0 on an early warm-up bar must not turn into
// an infinite size multiplied by a 0 direction and silently going
// null.
//@desc
.bt.portfolio.atrRiskSized:{[bars;insight;cfg]
  atr:.bt.ind.atr[bars;cfg`atrN];
  closeSafe:.bt.portfolio.priv.eps|bars`close;
  stopDistFrac:.bt.portfolio.priv.eps|(cfg[`stopMult]*atr)%closeSafe;
  sizeMag:cfg[`maxAbsPos]&(cfg`riskPerTrade)%stopDistFrac;
  raw:(insight`direction)*(insight`confidence)*sizeMag;
  mx:cfg`maxAbsPos;
  (neg mx)|mx&raw
 };

//@func  | .bt.portfolio.confVolWeighted
//@param  | bars | table
//@param  | insight | dict
//@param  | cfg | dict
//@desc
//   cfg: same `volN`/`targetVol`/`maxAbsPos`/`barsPerYear` keys as
//        .bt.portfolio.volTarget (reused unchanged, not reread here)
// The confidence-aware companion to .bt.portfolio.volTarget: builds on
// it directly (calls it, does not recompute realizedVol itself) and
// multiplies its output by insight`confidence - the vol-targeting
// analogue of how .bt.portfolio.confidenceWeighted relates to
// .bt.portfolio.direction in backtest.q. confidence is always within
// [0,1] (.bt.normInsight defaults it to 1f; .bt.alphas.momentum caps
// its own at 1f&abs roc), so multiplying volTarget's already-capped
// output by confidence can only shrink it - but the clip is repeated
// here anyway for the same defensive reason the other two functions
// in this file repeat it: never trust a single formula line, however
// obviously bounded, to be the only thing standing between a caller
// and a maxAbsPos breach.
//@desc
.bt.portfolio.confVolWeighted:{[bars;insight;cfg]
  vt:.bt.portfolio.volTarget[bars;insight;cfg];
  raw:(insight`confidence)*vt;
  mx:cfg`maxAbsPos;
  (neg mx)|mx&raw
 };

.oq.info.btPortfolioVol.loaded:1b;
