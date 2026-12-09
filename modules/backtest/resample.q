//====================================================================
// Directory: modules/backtest/resample.q
//
// About:
// Resamples a 1-minute OHLCV bar table (the shape .bt.run/.bt.ind.*
// already expect: timestamp,sym,open,high,low,close,volume, one
// symbol, time order) up to a coarser bar size - M5/M15/M30/H1/H4/D1
// etc - so the SAME indicator/alpha/risk/portfolio code
// (modules/backtest/backtest.q, indicators.q, alphas_indicators.q,
// risk_tpsl.q, portfolio_vol.q) can be run unchanged against multiple
// timeframes (modules/backtest/sweep_timeframes.q). Pure, read-only,
// no IPC - same shape every other file in this module uses.
//
// `timespanSize xbar timestampCol` buckets a timestamp column directly
// on this build (confirmed empirically - no cast/epoch-math workaround
// needed, unlike several other temporal gotchas elsewhere in this
// repo), so the resample itself is one aggregating select.
//====================================================================
.oq.info.btResample.loaded:0b;

//@func  | .bt.resample.bars
//@param  | bars | table
//@param  | barSize | timespan
//@desc
//   bars: a 1-minute OHLCV table (timestamp,sym,open,high,low,close,
//         volume), one symbol, already time-ordered
//   barSize: the target bar width, e.g. 0D00:05:00 (5min), 0D01:00:00
//         (1h), 1D00:00:00 (daily) - anything >= the source bar width
// Standard OHLCV resample: open=first, high=highest, low=lowest,
// close=last, volume=sum, grouped into barSize-wide buckets. Drops any
// column beyond the 7 every pipeline stage actually reads
// (ask_exchange/bid_exchange from fx_m1_dukasCopy aren't meaningfully
// aggregatable) - callers that need those should read them from the
// original 1-minute bars directly, not from a resampled table.
//@desc
.bt.resample.bars:{[bars;barSize]
  0!select open:first open, high:max high, low:min low, close:last close, volume:sum volume
    by sym, timestamp:barSize xbar timestamp from bars
 };

//@func  | .bt.resample.timeframes
//@desc
// The standard timeframe name -> bar-size dict this module's sweep
// script iterates over by default - every size derivable from a
// 1-minute source without interpolating data that was never there.
//@desc
.bt.resample.timeframes:`m1`m5`m15`m30`h1`h4`d1!(
  0D00:01:00;0D00:05:00;0D00:15:00;0D00:30:00;0D01:00:00;0D04:00:00;1D00:00:00);

.oq.info.btResample.loaded:1b;
