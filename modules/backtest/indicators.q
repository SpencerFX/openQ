//====================================================================
// Directory: modules/backtest/indicators.q
//
// About:
// Shared technical-indicator primitives for the backtest engine
// (modules/backtest/backtest.q) - pure, vectorized, causal column-in/
// column-out math (SMA/EMA/RSI/MACD/Bollinger/Stochastic/ATR/ADX/CCI/
// Williams %R/Donchian/ROC/realized vol), no alpha/entry opinion, no
// sizing opinion, no risk opinion. Three independent extensions sit on
// top of this file and call into it rather than reimplementing any of
// this math themselves:
//   modules/backtest/alphas_indicators.q  - entry criteria (.bt.alphas.*)
//   modules/backtest/risk_tpsl.q          - stop-loss/take-profit (.bt.risk.*)
//   modules/backtest/portfolio_vol.q      - volatility-based sizing (.bt.portfolio.*)
// Loaded by backtest.q itself (system "l modules/backtest/indicators.q"),
// the same way backtest.q already loads modules/analytics/candle/candle.q -
// anything that loads backtest.q gets this for free.
//
// Every function takes a bars table (timestamp,sym,open,high,low,close,
// optionally volume - the same shape .bt.run's own `bars` argument uses)
// or a bare column, plus the indicator's own window/param, and returns
// either a single float column or a dict of named float columns (for a
// multi-line indicator like MACD/Bollinger/Stochastic/ADX/Donchian) -
// same length as the input, no nulls (warm-up bars get a sensible
// closed-form value, matching the convention .bt.alphas.momentum and
// mavg/mdev themselves already use elsewhere in this repo: a short
// not-yet-full window, never a null placeholder).
//
// Build notes / gotchas actually hit writing this (see [[q-kdb-gotchas]]):
//   - dyadic max/min don't work on this build in either calling form -
//     every two-argument elementwise max/min below is |/& (elementwise
//     max/min), never max[a;b]/min[a;b].
//   - x^y fills y's NULLS with x - used throughout to seed a `prev`-shifted
//     column's leading null (e.g. prevClose) rather than letting a null
//     propagate through an abs/subtract chain.
//   - $[cond;a;b] only accepts a SCALAR cond on this build; every
//     vector-conditioned branch below is ?[cond;a;b] instead.
//   - a recursive (Wilder-style) smoothed average needs a real scan
//     (\), with every static parameter (the window n) curried into the
//     step function via bracket-projection BEFORE scanning - mirrors
//     .bt.risk.maxDrawdown's existing step/scan pattern in backtest.q.
//     A nested lambda cannot close over an enclosing local, so the step
//     function is written to take every input as an explicit argument.
//====================================================================
.oq.info.btIndicators.loaded:0b;

//--------------------------------------------------------------------
// internal helpers
//--------------------------------------------------------------------

// previous close, warm-started at bar 0 with that bar's own close (so
// the first bar's true range collapses to high-low instead of
// propagating a null) - every true-range-based indicator below shares
// this one calc instead of repeating the warm-start fix.
.bt.ind.priv.trueRange:{[bars]
  prevClose:(first bars`close)^prev bars`close;
  (bars[`high]-bars`low)|(abs bars[`high]-prevClose)|abs bars[`low]-prevClose
 };

//@func  | .bt.ind.priv.wilderSmooth
//@param  | x | float column
//@param  | n | int
//@desc
// Wilder's recursive smoothed average: seeded with the simple average of
// the first n values (placed across all of bars 0..n-1, same warm-up
// convention mavg/mdev already use for a short window), then
// avg[i] = (avg[i-1]*(n-1) + x[i]) % n for every bar after that, via a
// real scan (not mavg - this is NOT a plain rolling mean, every later
// value depends on the whole smoothed history, the way RSI/ATR/ADX all
// define their own averages).
//@desc
.bt.ind.priv.wilderSmooth:{[x;n]
  seed:avg n#x;
  rest:n _ x;
  step:{[n;pv;v] ((pv*n-1)+v)%n}[n];
  vals:step\[seed;rest];
  (n#seed),vals
 };

//@func  | .bt.ind.sma
//@param  | close | float column
//@param  | n | int
//@desc
// Simple moving average - a thin, named wrapper over mavg so every
// caller in this file (and alphas_indicators.q) reaches for the same
// spelling instead of bare `n mavg close` scattered around.
//@desc
.bt.ind.sma:{[close;n] n mavg close};

//@func  | .bt.ind.ema
//@param  | close | float column
//@param  | n | int
//@desc
// Exponential moving average, seeded at bar 0 with that bar's own
// value (causal - no look-ahead into bars 1..n-1 the way a "seed with
// the first n-bar SMA" convention would need). alpha = 2/(n+1).
//@desc
.bt.ind.ema:{[close;n]
  alpha:2f%n+1;
  step:{[alpha;pv;x] pv+alpha*x-pv}[alpha];
  (first close),step\[first close;1_close]
 };

//@func  | .bt.ind.rsi
//@param  | close | float column
//@param  | n | int
//@desc
// Wilder's RSI (0-100). Flat segments (avgGain and avgLoss both 0, a
// genuinely undefined ratio) are filled to 50 (neutral) rather than
// left null; a one-sided flat segment (avgLoss 0, avgGain>0) correctly
// floors out at 100 via plain float division by zero (kdb+ gives
// infinity, not an error, for float%0f).
//@desc
.bt.ind.rsi:{[close;n]
  diff:0f^deltas close;
  gain:.bt.ind.priv.wilderSmooth[0f|diff;n];
  loss:.bt.ind.priv.wilderSmooth[0f|neg diff;n];
  50f^100f-100f%1f+gain%loss
 };

//@func  | .bt.ind.macd
//@param  | close | float column
//@param  | fastN | int
//@param  | slowN | int
//@param  | signalN | int
//@return | 99 | `macd`signal`hist dict of float columns
//@desc
// Classic MACD: fast EMA minus slow EMA (the MACD line), its own EMA
// (the signal line), and the difference (the histogram).
//@desc
.bt.ind.macd:{[close;fastN;slowN;signalN]
  macdLine:.bt.ind.ema[close;fastN]-.bt.ind.ema[close;slowN];
  signalLine:.bt.ind.ema[macdLine;signalN];
  `macd`signal`hist!(macdLine;signalLine;macdLine-signalLine)
 };

//@func  | .bt.ind.bbands
//@param  | close | float column
//@param  | n | int
//@param  | k | float
//@return | 99 | `mid`upper`lower dict of float columns
//@desc
// Bollinger Bands: n-bar SMA midline, +-k standard deviations.
//@desc
.bt.ind.bbands:{[close;n;k]
  mid:n mavg close;
  sdv:n mdev close;
  `mid`upper`lower!(mid;mid+k*sdv;mid-k*sdv)
 };

//@func  | .bt.ind.stoch
//@param  | bars | table
//@param  | kN | int
//@param  | dN | int
//@return | 99 | `k`d dict of float columns
//@desc
// Fast stochastic oscillator: %K is close's position within the
// kN-bar high/low range (0-100), %D is a dN-bar SMA of %K.
//@desc
.bt.ind.stoch:{[bars;kN;dN]
  hh:kN mmax bars`high;
  ll:kN mmin bars`low;
  k:100f*(bars[`close]-ll)%1f^hh-ll;
  `k`d!(k;dN mavg k)
 };

//@func  | .bt.ind.atr
//@param  | bars | table
//@param  | n | int
//@desc
// Average True Range, SMA-smoothed (not Wilder's - see .bt.ind.atrWilder
// for that variant). The common "plain" ATR used for stop-distance and
// volatility-sizing elsewhere in this repo's extensions.
//@desc
.bt.ind.atr:{[bars;n] n mavg .bt.ind.priv.trueRange bars};

//@func  | .bt.ind.atrWilder
//@param  | bars | table
//@param  | n | int
//@desc
// Average True Range, Wilder-smoothed - the textbook ATR definition.
// Prefer this one when matching a conventional charting package; prefer
// .bt.ind.atr when a plain rolling mean is simpler to reason about.
//@desc
.bt.ind.atrWilder:{[bars;n] .bt.ind.priv.wilderSmooth[.bt.ind.priv.trueRange bars;n]};

//@func  | .bt.ind.adx
//@param  | bars | table
//@param  | n | int
//@return | 99 | `adx`plusDI`minusDI dict of float columns
//@desc
// Average Directional Index with +DI/-DI, Wilder-smoothed throughout
// (true range, +DM, -DM, and the final DX->ADX smoothing) - the common
// simplified variant most charting packages ship (Wilder's original
// used a running sum for the first n bars before switching to the
// recursive form; this file uses the recursive wilderSmooth seed
// convention consistently instead, the same tradeoff .bt.ind.rsi makes).
//@desc
.bt.ind.adx:{[bars;n]
  upMove:0f^bars[`high]-prev bars`high;
  downMove:0f^(prev bars`low)-bars`low;
  plusDM:?[(upMove>downMove) and upMove>0f;upMove;0f];
  minusDM:?[(downMove>upMove) and downMove>0f;downMove;0f];
  smoothTR:.bt.ind.priv.wilderSmooth[.bt.ind.priv.trueRange bars;n];
  plusDI:100f*.bt.ind.priv.wilderSmooth[plusDM;n]%1f^smoothTR;
  minusDI:100f*.bt.ind.priv.wilderSmooth[minusDM;n]%1f^smoothTR;
  dx:100f*(abs plusDI-minusDI)%1f^plusDI+minusDI;
  `adx`plusDI`minusDI!(.bt.ind.priv.wilderSmooth[dx;n];plusDI;minusDI)
 };

//@func  | .bt.ind.cci
//@param  | bars | table
//@param  | n | int
//@desc
// Commodity Channel Index. Uses the n-bar standard deviation of the
// typical price (mdev) in the denominator rather than Lambert's
// original mean-ABSOLUTE-deviation (no single-pass rolling-mean-
// absolute-deviation builtin exists in q) - same direction/zero-
// crossings as the textbook definition, slightly different magnitude/
// scaling, which is close enough for this file's purpose (an entry
// alpha reacting to +-100-ish extremes, not a magnitude-sensitive one).
//@desc
.bt.ind.cci:{[bars;n]
  tp:(bars[`high]+bars[`low]+bars`close)%3f;
  (tp-n mavg tp)%0.015*1f^n mdev tp
 };

//@func  | .bt.ind.williamsR
//@param  | bars | table
//@param  | n | int
//@desc
// Williams %R (-100 to 0): close's position within the n-bar high/low
// range, inverted and rescaled from .bt.ind.stoch's %K.
//@desc
.bt.ind.williamsR:{[bars;n]
  hh:n mmax bars`high;
  ll:n mmin bars`low;
  -100f*(hh-bars`close)%1f^hh-ll
 };

//@func  | .bt.ind.donchian
//@param  | bars | table
//@param  | n | int
//@return | 99 | `upper`lower`mid dict of float columns
//@desc
// Donchian Channel: n-bar rolling high/low and their midpoint - the
// classic turtle-trading breakout channel, and (via its width) a cheap
// range-based volatility proxy.
//@desc
.bt.ind.donchian:{[bars;n]
  hi:n mmax bars`high;
  lo:n mmin bars`low;
  `upper`lower`mid!(hi;lo;(hi+lo)%2f)
 };

//@func  | .bt.ind.roc
//@param  | close | float column
//@param  | n | int
//@desc
// Rate of change over an n-bar lookback, as a fraction (0.01 = 1%). The
// first n-1 bars compare against bar 0 (a short, not-yet-full window),
// the same warm-up convention .bt.alphas.momentum already uses.
//@desc
.bt.ind.roc:{[close;n]
  ref:(n-1)#first close;
  ref:ref,(neg n-1)_close;
  (close-ref)%ref
 };

//@func  | .bt.ind.realizedVol
//@param  | close | float column
//@param  | n | int
//@param  | barsPerYear | float
//@desc
// Annualized realized volatility: the n-bar rolling standard deviation
// of simple close-to-close returns, scaled by sqrt(barsPerYear) - the
// same annualization convention .bt.stats' sharpe calc uses (see
// backtest.q), so a volatility-sizing model (portfolio_vol.q) and the
// engine's own sharpe are expressed on the same time basis.
//@desc
.bt.ind.realizedVol:{[close;n;barsPerYear]
  ret:0f,1_(close%prev close)-1;
  (n mdev ret)*sqrt barsPerYear
 };

.oq.info.btIndicators.loaded:1b;
