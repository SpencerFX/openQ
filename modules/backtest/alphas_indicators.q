//====================================================================
// Directory: modules/backtest/alphas_indicators.q
//
// About:
// Entry-criteria alphas (.bt.alphas.*) built on top of
// modules/backtest/indicators.q's shared .bt.ind.* math - signal only
// (direction, or a `direction`confidence dict), no sizing opinion, no
// risk/TP-SL opinion - those live in this file's two sibling
// extensions (modules/backtest/portfolio_vol.q,
// modules/backtest/risk_tpsl.q respectively). Same contract/shape as
// backtest.q's own four built-in alphas
// (smaCrossover/meanReversion/momentum/candlePattern): {[bars;...params]
// -> direction column (float -1/0/1), or a `direction`confidence dict},
// pure, vectorized, causal (built entirely from .bt.ind.* and q's own
// backward-only rolling functions, so there is nothing here that needs
// its own no-look-ahead argument beyond what indicators.q already
// guarantees).
//
// Loaded by hand (NOT by backtest.q itself - backtest.q only loads
// indicators.q, which this file sits on top of) - whatever wires this
// into the load chain does:
//   system "l modules/backtest/backtest.q";
//   system "l modules/backtest/alphas_indicators.q";
//
// Every alpha below is a thin direction/threshold wrapper around one
// .bt.ind.* indicator - all the actual math (RSI/MACD/Bollinger/
// Stochastic/ADX/CCI/Williams %R/Donchian) lives in indicators.q and is
// reused verbatim, not reimplemented.
//
// .bt.alphas.registry at the bottom is a dict `name!{[bars]->insight}`
// of EVERY alpha in this repo (the 4 pre-existing ones from backtest.q
// plus the 8 new ones here), each a ONE-ARGUMENT function with every
// tunable param already curried in via bracket-projection at a sensible
// default - mirrors how modules/backtest/run.q already builds its own
// alphaFn by hand for the pre-existing 4, generalized so a later sweep
// script can iterate the registry generically with zero per-entry
// special-casing (every entry has the exact same 1-arg shape).
//====================================================================
.oq.info.btAlphasIndicators.loaded:0b;

//--------------------------------------------------------------------
// Alpha models - {[bars;...params] -> direction column, or
// `direction`confidence dict}
//--------------------------------------------------------------------

//@func  | .bt.alphas.rsi
//@param  | bars | table
//@param  | n | int
//@param  | oversold | float
//@param  | overbought | float
//@desc
//   bars: OHLC bar table
//   n: RSI lookback, in bars
//   oversold: RSI level at/below which the market is faded long (e.g. 30)
//   overbought: RSI level at/above which the market is faded short (e.g. 70)
// Classic mean-reversion: long when RSI <= oversold, short when RSI >=
// overbought, flat in the neutral band between. .bt.ind.rsi already
// fills flat segments to 50 (neutral), so no extra null-handling is
// needed here. Returns direction: 1 (oversold), -1 (overbought), 0
// (neutral band).
//@desc
.bt.alphas.rsi:{[bars;n;oversold;overbought]
  r:.bt.ind.rsi[bars`close;n];
  ?[r<=oversold;1f;?[r>=overbought;-1f;0f]]
 };

//@func  | .bt.alphas.macd
//@param  | bars | table
//@param  | fastN | int
//@param  | slowN | int
//@param  | signalN | int
//@desc
//   bars: OHLC bar table
//   fastN/slowN/signalN: .bt.ind.macd's own EMA windows
// Trend-following signal-line crossover: long while the MACD line is
// above its own signal line, short otherwise - the textbook MACD entry
// rule, with the histogram (macd-signal) itself as the natural 0
// threshold. Returns direction: 1 where macd>signal, else -1.
//@desc
.bt.alphas.macd:{[bars;fastN;slowN;signalN]
  m:.bt.ind.macd[bars`close;fastN;slowN;signalN];
  ?[m[`macd]>m`signal;1f;-1f]
 };

//@func  | .bt.alphas.bbands
//@param  | bars | table
//@param  | n | int
//@param  | k | float
//@desc
//   bars: OHLC bar table
//   n: Bollinger midline SMA window, in bars
//   k: band width, in standard deviations
// Designed as MEAN-REVERSION (fade a band touch), not breakout -
// chosen as the primary .bt.alphas.bbands because Bollinger Bands are
// most commonly taught/used as a volatility-normalized overbought/
// oversold gauge (price touching the outer band is "statistically
// extreme", not "confirmed new trend") - the same fade-the-extreme
// framing .bt.alphas.meanReversion already uses in backtest.q for its
// own z-score band, just with a indicator-native band instead of a raw
// z-score. Long when close <= lower band (fade up), short when close
// >= upper band (fade down), flat inside the band. See
// .bt.alphas.bbandsBreakout below for the opposite framing.
//@desc
.bt.alphas.bbands:{[bars;n;k]
  b:.bt.ind.bbands[bars`close;n;k];
  close:bars`close;
  ?[close<=b`lower;1f;?[close>=b`upper;-1f;0f]]
 };

//@func  | .bt.alphas.bbandsBreakout
//@param  | bars | table
//@param  | n | int
//@param  | k | float
//@desc
//   bars: OHLC bar table
//   n: Bollinger midline SMA window, in bars
//   k: band width, in standard deviations
// Secondary framing of the same indicator as .bt.alphas.bbands, but
// BREAKOUT instead of fade: long when close breaks above the upper
// band (momentum confirmation, not statistical extreme), short when it
// breaks below the lower band, flat inside the band. Returns
// direction: 1 (close>=upper), -1 (close<=lower), 0 (inside).
//@desc
.bt.alphas.bbandsBreakout:{[bars;n;k]
  b:.bt.ind.bbands[bars`close;n;k];
  close:bars`close;
  ?[close>=b`upper;1f;?[close<=b`lower;-1f;0f]]
 };

//@func  | .bt.alphas.stoch
//@param  | bars | table
//@param  | kN | int
//@param  | dN | int
//@param  | oversold | float
//@param  | overbought | float
//@desc
//   bars: OHLC bar table
//   kN/dN: .bt.ind.stoch's own %K window and %D smoothing window
//   oversold: zone below which a bullish %K/%D crossover is honored (e.g. 20)
//   overbought: zone above which a bearish %K/%D crossover is honored (e.g. 80)
// Classic stochastic entry: a %K/%D crossover only counts as a signal
// when it happens inside the oversold or overbought zone (gated, not a
// crossover anywhere in the 0-100 range) - long on %K crossing above
// %D while %K<=oversold (or already above %D while still in the zone),
// short on the mirror condition in the overbought zone, flat otherwise.
// Returns direction: 1, -1, or 0.
//@desc
.bt.alphas.stoch:{[bars;kN;dN;oversold;overbought]
  s:.bt.ind.stoch[bars;kN;dN];
  k:s`k; d:s`d;
  bullish:(k>d) and k<=oversold;
  bearish:(k<d) and k>=overbought;
  ?[bullish;1f;?[bearish;-1f;0f]]
 };

//@func  | .bt.alphas.adxTrend
//@param  | bars | table
//@param  | n | int
//@param  | adxThresh | float
//@desc
//   bars: OHLC bar table
//   n: .bt.ind.adx's own Wilder-smoothing window
//   adxThresh: minimum ADX to call the market "trending" (e.g. 25) -
//        below this, direction is flat regardless of +DI/-DI
// Trend-following: direction is the sign of +DI minus -DI, gated by
// ADX exceeding adxThresh so the alpha stays flat in a non-trending/
// choppy market instead of chasing noise - the one alpha in this file
// that emits a real `direction`confidence dict (like
// .bt.alphas.momentum in backtest.q), with confidence scaled by how
// far ADX is above the threshold, normalized by adxThresh itself and
// capped at 1 (ADX at 2x the threshold or beyond is full conviction).
//@desc
.bt.alphas.adxTrend:{[bars;n;adxThresh]
  a:.bt.ind.adx[bars;n];
  trending:a[`adx]>=adxThresh;
  dir:?[trending;signum a[`plusDI]-a`minusDI;0f];
  conf:?[trending;1f&(a[`adx]-adxThresh)%adxThresh;0f];
  `direction`confidence!(dir;conf)
 };

//@func  | .bt.alphas.cci
//@param  | bars | table
//@param  | n | int
//@param  | thresh | float
//@desc
//   bars: OHLC bar table
//   n: .bt.ind.cci's own lookback
//   thresh: |CCI| level at which the market is faded (e.g. 100)
// Threshold reversal, same shape as .bt.alphas.rsi: long when CCI <=
// -thresh (oversold), short when CCI >= +thresh (overbought), flat in
// between. Returns direction: 1, -1, or 0.
//@desc
.bt.alphas.cci:{[bars;n;thresh]
  c:.bt.ind.cci[bars;n];
  ?[c<=neg thresh;1f;?[c>=thresh;-1f;0f]]
 };

//@func  | .bt.alphas.williamsR
//@param  | bars | table
//@param  | n | int
//@param  | oversold | float
//@param  | overbought | float
//@desc
//   bars: OHLC bar table
//   n: .bt.ind.williamsR's own lookback
//   oversold: level (e.g. -80) at/below which the market is faded long
//   overbought: level (e.g. -20) at/above which the market is faded short
// Threshold reversal on Williams %R's -100..0 scale - note oversold is
// the MORE NEGATIVE bound (near -100) and overbought the LESS NEGATIVE
// bound (near 0), the opposite ordering from RSI/CCI's thresholds, so
// callers must pass oversold < overbought with both negative (e.g.
// oversold:-80, overbought:-20). Returns direction: 1 (wr<=oversold),
// -1 (wr>=overbought), 0 (neutral band).
//@desc
.bt.alphas.williamsR:{[bars;n;oversold;overbought]
  w:.bt.ind.williamsR[bars;n];
  ?[w<=oversold;1f;?[w>=overbought;-1f;0f]]
 };

//@func  | .bt.alphas.donchian
//@param  | bars | table
//@param  | n | int
//@desc
//   bars: OHLC bar table
//   n: .bt.ind.donchian's own channel lookback
// Classic turtle-style channel breakout: long when close makes a new
// n-bar high (close at/above the rolling upper channel), short when it
// makes a new n-bar low (close at/below the rolling lower channel),
// flat (holds no fresh opinion) inside the channel - unlike the other
// alphas here this is pure momentum/breakout, not reversion. Returns
// direction: 1 (new high), -1 (new low), 0 (inside channel).
//@desc
.bt.alphas.donchian:{[bars;n]
  d:.bt.ind.donchian[bars;n];
  close:bars`close;
  ?[close>=d`upper;1f;?[close<=d`lower;-1f;0f]]
 };

//--------------------------------------------------------------------
// Registry - name!{[bars]->insight}, every tunable param curried in at
// a sensible default via bracket-projection. Every entry has the exact
// same 1-argument shape so a sweep script can iterate this generically.
//--------------------------------------------------------------------

//@func  | .bt.alphas.registry
//@desc
// `name!{[bars]->direction or `direction`confidence dict}` dict of
// every alpha in this repo (the 4 pre-existing ones in backtest.q plus
// the 8 new ones in this file), each pre-curried to a sensible default
// so every entry is callable as plain {[bars]} with no per-entry
// special-casing - mirrors modules/backtest/run.q's own hand-built
// alphaFn for the pre-existing 4, generalized for a later sweep script.
//@desc
.bt.alphas.registry:(`sma`meanrev`momentum`candle`rsi`macd`bbands`stoch`adxTrend`cci`williamsR`donchian)!(
  .bt.alphas.smaCrossover[;5;20];
  .bt.alphas.meanReversion[;20;1.5];
  .bt.alphas.momentum[;10];
  .bt.alphas.candlePattern[;`hammer];
  .bt.alphas.rsi[;14;30;70];
  .bt.alphas.macd[;12;26;9];
  .bt.alphas.bbands[;20;2];
  .bt.alphas.stoch[;14;3;20;80];
  .bt.alphas.adxTrend[;14;25];
  .bt.alphas.cci[;20;100];
  .bt.alphas.williamsR[;14;-80;-20];
  .bt.alphas.donchian[;20]);

.oq.info.btAlphasIndicators.loaded:1b;
