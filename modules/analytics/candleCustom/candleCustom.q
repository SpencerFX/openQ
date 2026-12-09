//====================================================================
// Directory: modules/analytics/candleCustom/candleCustom.q
//
// About:
// Information-driven bar construction - alternatives to fixed-clock-
// interval (time) bars, following the "information-driven bars"
// chapter of Lopez de Prado's Advances in Financial Machine Learning
// (tick/volume/dollar bars, range/Renko bars, tick/volume/dollar
// imbalance bars) plus VPIN (Easley/Lopez de Prado/O'Hara, 2012),
// built the same way via Bulk Volume Classification.
//
// Why this exists: a fixed 1-minute (or 1-hour, or 1-day) bar samples
// the market at a constant rate in CLOCK time, regardless of how much
// actually happened in that minute. A quiet pre-market minute and a
// minute straddling an earnings print both become "one bar." Every
// function in this file instead closes a bar once some activity
// statistic (volume traded, dollar value traded, price range covered,
// or signed order-flow imbalance) crosses a threshold - sampling in
// "activity time" instead of clock time. candle.q's own 32-pattern
// library runs unmodified against any of these bar tables, since it
// only ever needs sym/timestamp/open/high/low/close/volume columns in
// the right shape (see .candle.prepare) - this module's job is only
// to produce that shape differently, not to re-implement pattern
// detection.
//
// A real constraint, stated up front rather than glossed over: this
// repo's own real market data (eq_m1_yfinance/fx_m1_yfinance/
// fx_m1_dukasCopy) is 1-MINUTE OHLCV, not signed, trade-level ticks.
// The literature's tick/volume/dollar/imbalance bars and VPIN are all
// defined over individual trades with a known buy/sell side. Every
// function below is built to accept any OHLCV bar table as its input
// granularity (an m1 bar standing in for "one observation," the same
// substitution candle.q's own run.q already makes when it aggregates
// m1 bars up to coarser timeframes) and documents, function by
// function, exactly where that substitution is an approximation:
//   - volume bars / dollar bars: a real aggregation of real volume/
//     price data - NOT an approximation, just a different grouping
//     than clock time.
//   - tick bars: a genuine approximation - "ticks" here are m1 bars,
//     not real trade prints, so this measures "bar count" activity,
//     not "trade count" activity. Included for completeness/parity
//     with the literature, not presented as equivalent to a real
//     tick-bar construction.
//   - range bars / Renko: a real construction over real high/low/
//     close - no trade-level data needed at all for these two.
//   - imbalance bars / VPIN: BOTH need a buy/sell split per
//     observation. With no real signed trades available, every
//     function here gets that split via Bulk Volume Classification
//     (BVC) - P[buy] = Phi(deltaPrice / sigma), a standard-normal CDF
//     of the standardized bar-to-bar price change - a published,
//     principled estimator, but still an estimator, not ground truth.
//     Real trade-level tick/quote data would let .cc.bvc be swapped
//     for an actual tick-rule/quote-rule classifier with everything
//     downstream (imbalance bars, VPIN) unchanged.
//
// Input/output shape convention (matches candle.q exactly): every
// public function takes a SINGLE SYMBOL's own bars (sorted by
// timestamp) and returns a bar table in the same open/high/low/close/
// volume shape, now indexed by its own bucket boundaries instead of
// clock time. Feed a multi-symbol table in and the activity
// thresholds would mix symbols together nonsensically - same reason
// candle/run.q splits a multi-symbol table via `group sym` before
// calling anything in candle.q, and this module's own run.q does the
// same before calling anything here.
//
// Pure batch functions over an already-fetched table - no IPC, no
// live state, the same shape every other domain analytics library in
// this repo (modules/analytics/*/*.q) uses.
//====================================================================
.oq.info.candleCustom.loaded:0b;

//--------------------------------------------------------------------
// Private helpers
//--------------------------------------------------------------------

//@func  | .cc.priv.prep
//@param | bars | table | one symbol's own OHLCV bars
//@return | 98 | bars, timestamp-sorted
//@desc
// Shared precondition for every public function below: sort by
// timestamp, and hard-fail on a multi-symbol table rather than
// silently mixing two symbols' activity into one threshold - the same
// single-symbol discipline candle.q's own .candle.prepare documents,
// made an explicit error here instead of a silent correctness bug.
//@desc
.cc.priv.prep:{[bars]
  t:$[`timestamp in cols bars;`timestamp xasc bars;bars];
  if[(`sym in cols t)and not 1=count distinct t`sym;
    '"candleCustom expects one symbol's own bars per call - group by sym first (candle/run.q's own `group sym` convention)"];
  t
  };

//@func  | .cc.priv.bucketAgg
//@param | bars | table | prepped single-symbol bars, timestamp-sorted
//@param | bID  | long list | one bucket id per row of bars, non-decreasing
//@return | 98 | one row per bucket: timestamp(last)/sym(first)/OHLC/volume/numBars
//@desc
// The OHLC rollup every bucketed-bar function below shares: standard
// open=first/high=max/low=min/close=last/volume=sum, grouped by the
// caller's own bucket id. numBars (how many source bars fed each
// bucket) is kept on the output specifically so a reader can see how
// coarse/fine each bar type ran on a given threshold, without having
// to requery.
//@desc
.cc.priv.bucketAgg:{[bars;bID]
  t:update bucket:bID from bars;
  0!select timestamp:last timestamp, sym:first sym, open:first open,
    high:max high, low:min low, close:last close, volume:sum volume,
    numBars:count i by bucket from t
  };

//@func  | .cc.priv.erf
//@param | x | float list | any real value(s)
//@return | 9 | erf(x), the Gauss error function, elementwise
//@desc
// Abramowitz & Stegun 7.1.26 rational approximation (max abs error
// ~1.5e-7) - there's no builtin erf in this q build, and this is the
// standard closed-form numerical approximation rather than a series
// expansion, so it stays a single vectorized pass with no loop.
//@desc
.cc.priv.erf:{[x]
  s:?[x<0f;-1f;1f];
  ax:abs x;
  t:1f%(1f+(0.3275911*ax));
  poly:((((1.061405429*t)-1.453152027)*t)+1.421413741)*t;
  poly:((poly-0.284496736)*t)+0.254829592;
  poly:poly*t;
  y:1f-(poly*exp[neg[ax*ax]]);
  s*y
  };

//@func  | .cc.priv.normCDF
//@param | z | float list | standardized value(s)
//@return | 9 | Phi(z), the standard normal CDF, elementwise
//@desc
// Phi(z) = 0.5*(1+erf(z/sqrt(2))) - the textbook identity relating the
// normal CDF to erf, used by .cc.bvc as the "probability this bar's
// volume was buy-initiated" estimator.
//@desc
.cc.priv.normCDF:{[z] 0.5*(1f+.cc.priv.erf[z%sqrt[2f]])};

//@func  | .cc.priv.rollingStd
//@param | x | float list | a series
//@param | n | long | trailing window length
//@return | 9 | trailing n-bar sample std dev of x, same length as x
//@desc
// var = E[x^2]-E[x]^2 over a trailing window via two mavg passes (q
// has no builtin moving-stdev) - the |0f guard absorbs the tiny
// negative variance floating-point roundoff can otherwise produce
// right at a window boundary, before the sqrt.
//@desc
.cc.priv.rollingStd:{[x;n]
  m1:n mavg x;
  m2:n mavg (x*x);
  v:m2-(m1*m1);
  sqrt (v|0f)
  };

//--------------------------------------------------------------------
// Threshold bars: tick / volume / dollar
//--------------------------------------------------------------------

//@func  | .cc.tickBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | tickThresh | long | bars per bucket
//@return | 98 | OHLCV, one row per tickThresh-bar bucket
//@desc
// The approximation flagged in the file header: closes a bucket every
// tickThresh INPUT BARS, not every tickThresh real trades. Included
// for parity with the tick-bar literature; prefer .cc.volumeBars or
// .cc.dollarBars when the data is m1 bars rather than real ticks,
// since those two measure real traded activity, not just row count.
//@desc
.cc.tickBars:{[bars;tickThresh]
  t:.cc.priv.prep bars;
  n:count t;
  bID:(til n) div `long$tickThresh;
  .cc.priv.bucketAgg[t;bID]
  };

//@func  | .cc.volumeBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | volThresh | long | shares/contracts per bucket
//@return | 98 | OHLCV, one row per volThresh-volume bucket
//@desc
// Closes a bucket once cumulative traded volume since the last bucket
// boundary reaches volThresh. A single m1 bar whose own volume alone
// exceeds volThresh can close more than one bucket's worth in one
// step (bucket id is cumVol div volThresh, not a strict one-bar-at-a-
// time walk) - acceptable here since the atomic unit is already a
// whole m1 bar's volume, not a splittable single trade.
//@desc
.cc.volumeBars:{[bars;volThresh]
  t:.cc.priv.prep bars;
  cumVol:sums t`volume;
  bID:`long$cumVol div `long$volThresh;
  .cc.priv.bucketAgg[t;bID]
  };

//@func  | .cc.dollarBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | dollarThresh | float | notional $ traded per bucket
//@return | 98 | OHLCV, one row per dollarThresh-notional bucket
//@desc
// Same construction as .cc.volumeBars, bucketed on cumulative
// volume*close (per-bar notional) instead of raw volume. Lopez de
// Prado's preferred default over volume bars: robust to a symbol's
// own price level drifting over a long sample (a stock that 5x's in
// price trades the "same" dollar activity on far fewer shares).
//@desc
.cc.dollarBars:{[bars;dollarThresh]
  t:.cc.priv.prep bars;
  dv:(t`volume)*(t`close);
  cumDv:sums dv;
  bID:`long$cumDv div `float$dollarThresh;
  .cc.priv.bucketAgg[t;bID]
  };

//--------------------------------------------------------------------
// Range bars / Renko - price-movement sampling, no volume needed
//--------------------------------------------------------------------

//@func  | .cc.rangeBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | rangeThresh | float | price range per bucket, same units as close
//@return | 98 | OHLCV, one row per range-threshold bucket
//@desc
// Closes a bucket once (running bucket high - running bucket low)
// reaches rangeThresh. Genuinely path-dependent (each bucket's own
// high/low reset at the previous bucket's close), so this walks the
// bars with an explicit loop rather than a vectorized group-by, the
// same shape primeFinance.q's own sweep/recall loops use for the same
// reason - a `fresh` flag reseeds the running high/low cleanly on the
// bar immediately after a bucket closes, rather than relying on any
// particular null-handling behavior of |/&.
//@desc
.cc.rangeBars:{[bars;rangeThresh]
  t:.cc.priv.prep bars;
  n:count t;
  hi:t`high; lo:t`low;
  bID:(); bucketNum:0; bucketHi:hi[0]; bucketLo:lo[0]; fresh:0b;
  i:0;
  do[n;
    if[fresh; bucketHi:hi[i]; bucketLo:lo[i]; fresh:0b];
    bucketHi:bucketHi|hi[i];
    bucketLo:bucketLo&lo[i];
    bID,:bucketNum;
    if[(bucketHi-bucketLo)>=`float$rangeThresh;
      bucketNum+:1;
      fresh:1b];
    i+:1];
  .cc.priv.bucketAgg[t;bID]
  };

//@func  | .cc.renkoBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | brickSize | float | fixed brick height, same units as close
//@return | 98 | timestamp/sym/open/high/low/close/volume/direction, one row per brick
//@desc
// Classic Renko construction over closes: a new brick forms every
// time price has moved a full brickSize beyond the last brick's own
// close, bricks always stack (a close that jumps 3 bricks in one bar
// emits 3 brick rows from that one bar, each a fixed brickSize tall).
// Variable output row count per input row rules out a group-by - this
// is an explicit walk-and-emit loop, each emitted brick split off the
// triggering bar's own volume (vol div nBricks) as the least-bad
// allocation across bricks without a real intrabar volume profile.
// Strips out time entirely (direction-only bricks), which is the
// whole point: the cleanest possible trend/reversal structure, at the
// cost of no longer knowing how long any brick actually took to form.
//@desc
.cc.renkoBars:{[bars;brickSize]
  t:.cc.priv.prep bars;
  n:count t;
  cl:t`close; ts:t`timestamp; sy:t`sym; vol:t`volume;
  brickSize:`float$brickSize;
  out:([] timestamp:`timestamp$(); sym:`symbol$(); open:`float$();
    high:`float$(); low:`float$(); close:`float$(); volume:`long$();
    direction:`symbol$());
  lastClose:cl[0];
  i:0;
  do[n;
    diff:cl[i]-lastClose;
    nBricks:`long$abs[diff] div brickSize;
    if[nBricks>0;
      sgn:?[diff>0f;1f;-1f];
      perBrickVol:vol[i] div nBricks;
      j:0;
      do[nBricks;
        brickOpen:lastClose;
        brickClose:lastClose+(sgn*brickSize);
        out,:enlist `timestamp`sym`open`high`low`close`volume`direction!
          (ts[i];sy[i];brickOpen;brickOpen|brickClose;brickOpen&brickClose;
           brickClose;perBrickVol;?[sgn>0f;`up;`down]);
        lastClose:brickClose;
        j+:1];
      ];
    i+:1];
  out
  };

//--------------------------------------------------------------------
// Bulk Volume Classification - the buy/sell split every imbalance bar
// and VPIN below is built on, in the absence of real signed trades.
//--------------------------------------------------------------------

//@func  | .cc.bvc
//@param | bars | table | one symbol's own OHLCV bars
//@param | sigmaWindow | long | trailing window for the price-change std dev
//@return | 98 | bars plus buyFrac/buyVol/sellVol columns
//@desc
// Bulk Volume Classification (Easley/Lopez de Prado/O'Hara): splits
// EACH bar's own volume into a buy-initiated and sell-initiated
// portion via buyFrac = Phi((close-prevClose)/sigma), sigma a
// trailing std dev of the bar-to-bar price change. A big up-bar gets
// classified almost entirely buy, a big down-bar almost entirely
// sell, a flat bar close to a 50/50 split - without ever seeing a
// real signed trade. The first sigmaWindow-ish bars (no full trailing
// window yet, sigma null/zero) fall back to buyFrac=0.5 rather than
// an undefined or divide-by-zero z-score.
//@desc
.cc.bvc:{[bars;sigmaWindow]
  t:.cc.priv.prep bars;
  cl:t`close;
  chg:cl-prev cl;
  sigma:.cc.priv.rollingStd[chg;`long$sigmaWindow];
  z:?[(sigma=0f)|null sigma;0Nf;chg%sigma];
  buyFrac:?[null z;0.5;.cc.priv.normCDF z];
  vol:t`volume;
  buyVol:vol*buyFrac;
  sellVol:vol*(1f-buyFrac);
  update buyFrac:buyFrac, buyVol:buyVol, sellVol:sellVol from t
  };

//@func  | .cc.vpin
//@param | bars | table | one symbol's own OHLCV bars
//@param | volThresh | long | volume per bucket (same role as .cc.volumeBars)
//@param | winN | long | number of trailing buckets VPIN averages over
//@param | sigmaWindow | long | passed through to .cc.bvc
//@return | 98 | one row per volume bucket: volume/buyVol/sellVol/imbalance/vpin
//@desc
// VPIN (Volume-Synchronized Probability of Informed Trading): classify
// every bar's volume via .cc.bvc FIRST, then bucket into fixed-volume
// buckets (same construction as .cc.volumeBars) and sum buy/sell
// volume within each. imbalance = |buyVol-sellVol| per bucket; vpin =
// a trailing winN-bucket average of imbalance, divided by the FIXED
// bucket size volThresh (the textbook denominator - using the actual
// realized per-bucket volume instead would shift VPIN slightly
// whenever a bucket's real volume overshoots volThresh, the same
// m1-bar-granularity rounding .cc.volumeBars already documents).
// Reads as a toxicity signal the same way .brk.tox.score does in
// brokerTech.q, just computed off market-wide order flow instead of
// one broker's own client book.
//@desc
.cc.vpin:{[bars;volThresh;winN;sigmaWindow]
  t:.cc.bvc[bars;sigmaWindow];
  cumVol:sums t`volume;
  bID:`long$cumVol div `long$volThresh;
  tb:update bucket:bID from t;
  buckets:0!select timestamp:last timestamp, sym:first sym,
    volume:sum volume, buyVol:sum buyVol, sellVol:sum sellVol
    by bucket from tb;
  buckets:update imbalance:abs[buyVol-sellVol] from buckets;
  buckets:update vpin:(`long$winN) mavg (imbalance%`float$volThresh) from buckets;
  0!buckets
  };

//--------------------------------------------------------------------
// Imbalance bars - tick / volume / dollar, one adaptive engine
//--------------------------------------------------------------------

//@func  | .cc.imbalanceBars
//@param | bars | table | one symbol's own OHLCV bars
//@param | kind | symbol | `tick`volume`dollar - what each bar's "weight" is
//@param | initBars | long | warm-up length (bars) used to seed the first threshold
//@param | alpha | float | EWMA smoothing factor (0,1] for the adaptive threshold
//@return | 98 | OHLCV, one row per imbalance-triggered bucket
//@desc
// Lopez de Prado's information-driven imbalance bars: assign every
// bar a signed "run" b (tick rule off close-to-close direction,
// carrying the previous sign forward through a zero change) and a
// weight (1 for `tick, volume for `volume, volume*close for `dollar).
// Accumulate theta = sum(b*weight) since the last bucket close; close
// the bucket the moment |theta| reaches an expected-imbalance
// threshold = E[bucket length]*|2*P[buy]-1|, where both E[bucket
// length] and P[buy] are EWMA-updated off each just-closed bucket's
// own realized values (seeded from the first initBars bars). A bucket
// closes FASTER while one side of the tape is dominating (large
// |2P-1|) and SLOWER during balanced two-sided flow - the adaptive
// behavior plain volume/dollar bars don't have. 1f| on the threshold
// floors it at 1.0 weight-unit as a practical guard against it
// collapsing toward 0 (and buckets closing every single bar) during a
// stretch of near-exactly-50/50 flow; that floor is an implementation
// safeguard, not part of the original formula.
//@desc
.cc.imbalanceBars:{[bars;kind;initBars;alpha]
  t:.cc.priv.prep bars;
  n:count t;
  initBars:`long$initBars; alpha:`float$alpha;
  if[n<(initBars+2);
    '"candleCustom.imbalanceBars needs at least initBars+2 bars to seed and run"];
  cl:t`close; vol:t`volume;
  dv:vol*cl;
  weight:$[kind=`tick;1f+(0f*`float$vol);kind=`volume;`float$vol;
    kind=`dollar;dv;'"imbalanceBars: kind must be `tick, `volume, or `dollar"];
  chg:cl-prev cl;
  bRaw:?[chg>0f;1f;?[chg<0f;-1f;0Nf]];
  bRaw[0]:1f;
  b:bRaw;
  i:1;
  do[n-1;
    if[null b[i]; b[i]:b[i-1]];
    i+:1];
  signedW:b*weight;

  tExp:`float$initBars;
  pBuy:avg 0.5*(1f+b[til initBars]);
  bID:(); bucketNum:0; theta:0f; bucketStart:0;
  i:0;
  do[n;
    theta+:signedW[i];
    bID,:bucketNum;
    thresh:1f|(tExp*abs[(2f*pBuy)-1f]);
    if[(abs theta)>=thresh;
      / q has no operator precedence (strictly right-to-left), so
      / i-bucketStart+1 parses as i-(bucketStart+1), not (i-bucketStart)+1 -
      / needs the explicit inner parens
      tLen:`float$((i-bucketStart)+1);
      pBuyThis:avg 0.5*(1f+b[bucketStart+til `long$tLen]);
      tExp:(alpha*tLen)+((1f-alpha)*tExp);
      pBuy:(alpha*pBuyThis)+((1f-alpha)*pBuy);
      bucketStart:i+1;
      theta:0f;
      bucketNum+:1];
    i+:1];
  .cc.priv.bucketAgg[t;bID]
  };

.oq.info.candleCustom.loaded:1b;
