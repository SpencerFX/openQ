#!/usr/bin/env python3
"""
feed.py - live 1-minute OHLCV feed handler for one --exchange's universe:
polls Yahoo Finance over exchanges/<key>_tickers.csv and, once a minute bar
is complete, streams it on. All exchange-specific facts (timezone, session
window, the `exchange symbol, the target table) come from exchanges.py.
Replaces m1_feed.py.

Two clocks, deliberately: the exchange-LOCAL tz (exchanges.py
poll_start/poll_end, in_session()) governs when this process polls at all -
a wall-clock question. The stored barTime is UTC / tz-stripped
(core.normalise), matching every other date decision in this repo, so
"today"'s partition means the same UTC day everywhere.

Two sinks (--sink), both in kdb.py:
  csv   append completed bars to <csv-dir>/<table>_<key>_YYYYMMDD.csv -
        exactly what load_yfinance.q ingests. No tickerplant.
  tp    openQ tickerplant: qpython handle, `upd` in schema order (minus
        the leading `timestamp, which core/tp.q's .u.updB prepends).

Only bars strictly before the current minute are emitted, each
(sym, minute) at most once per process (tracked in last_pub).

Overlap check (--sink tp): last_pub starts empty, and Yahoo's first answer
after a restart is the whole latest session - usually the previous one, all
of it already stored (about 1.1M bars a day across nasdaq and nyse). So
before its first send the process asks the pipeline (rdbs, idb staging, HDB)
which bars it already holds and skips exactly those; anything missing is
still sent. --force turns the check off and sends the overlap too.

Yahoo quotes are delayed (~15 min for HK) and its 1m bars are best-effort -
a delayed-bar collector, not a real-time feed. Swap core.fetch_today() for
a broker/vendor source for true real time; the sinks and bar-completion
logic are source-agnostic.

Deps: yfinance, pandas  (+ qpython, numpy for --sink tp)
Usage:
  python feed.py --exchange hkex --sink csv --csv-dir live
  python feed.py --exchange nyse --sink tp --host localhost --port 5060
  python feed.py --exchange nyse --sink tp --port 5060 --force   # re-send bars already stored
Env fallbacks (CLI wins): M1_FEED_HOST, M1_FEED_PORT, M1_FEED_INTERVAL, M1_FEED_TICKERS
"""

from __future__ import annotations

import argparse
import logging
import os
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import pandas as pd

import exchanges
from core import MODULE_DIR, fetch_today, load_tickers
from kdb import load_recent_bars, make_sink, split_seen

logging.basicConfig(level=logging.INFO, format="%(asctime)s - %(levelname)s - %(message)s")
log = logging.getLogger("feed")

# A `period=1d,interval=1m` poll should only ever return bars from the
# current (or, right at a session boundary, the immediately prior)
# trading day. Confirmed live 2026-11-16: during a run of Yahoo rate-
# limiting (see options_snapshot.py's RateLimited handling for the same
# root issue elsewhere in this ingest family), a `nasdaq` poll came back
# with 533,636 bars dated 2026-11-13 - a full trading day, 3 days stale,
# almost certainly a cached response served instead of a fresh one.
# completed_new()'s own "newer than last_pub" check didn't catch it: a
# symbol that had been failing/rate-limited for a while has a stale
# last_pub too, so an old-but-still-"newer-than-last_pub" cached bar
# sails straight through and gets published as if it were fresh. This is
# an absolute floor instead, independent of any one symbol's own publish
# history - generous enough to not trip over a single session's worth of
# legitimate lag, tight enough to catch a multi-day-stale batch like this
# one. The fix for the Nov-13 incident itself (merged as a one-time
# completeness backfill, not discarded - see dataQuality.q's own header
# for the duplicate-detection half of this) is NOT this check's job:
# this only stops it from happening silently again.
MAX_BAR_AGE = timedelta(hours=36)


def in_session(now_local: datetime, spec: exchanges.ExchangeSpec, enforce: bool) -> bool:
    if not enforce:
        return True
    if now_local.weekday() >= 5:
        return False
    start, end = spec.poll_window()
    return start <= now_local.time() <= end


def reject_stale(bars: pd.DataFrame) -> pd.DataFrame:
    """Drops (and loudly logs) any bar older than MAX_BAR_AGE - see that
    constant's docstring for why this exists as its own absolute-floor
    check, separate from completed_new()'s per-symbol last_pub tracking."""
    if bars.empty:
        return bars
    floor = pd.Timestamp(datetime.now(timezone.utc).replace(tzinfo=None)) - MAX_BAR_AGE
    stale = bars["barTime"] < floor
    if stale.any():
        n = int(stale.sum())
        oldest = bars.loc[stale, "barTime"].min()
        syms = sorted(bars.loc[stale, "sym"].unique())[:10]
        log.warning("dropping %d stale bar(s), oldest %s (floor %s) - Yahoo likely served "
                    "cached/old data; affected sym(s) incl. %s%s", n, oldest, floor, syms,
                    "..." if stale.sum() > len(syms) else "")
    return bars[~stale]


def completed_new(bars: pd.DataFrame, last_pub: dict) -> pd.DataFrame:
    """bars.barTime is naive UTC (core.normalise) - so the cutoff must be
    too, whatever exchange-local tz governs this process's session gating.
    Keep only bars strictly before the current minute, not absolutely
    stale (reject_stale), and newer than the last one already emitted for
    that symbol."""
    if bars.empty:
        return bars
    cutoff = pd.Timestamp(datetime.now(timezone.utc).replace(tzinfo=None)).floor("min")
    bars = bars[bars["barTime"] < cutoff]
    bars = reject_stale(bars)
    if bars.empty:
        return bars
    keep = bars["barTime"] > bars["sym"].map(lambda s: last_pub.get(s, pd.Timestamp.min))
    return bars[keep].sort_values(["barTime", "sym"]).reset_index(drop=True)


def run(sink, tickers, spec, tzinfo, interval, batch_size, enforce_session, once=False,
        load_seen=None):
    """load_seen: () -> {sym: barTimes already stored}, called once, when the
    first bars arrive (not at startup: a feeder restarted overnight first
    polls hours later, after the EOD has moved everything). None = no check."""
    seen: dict = {}
    last_pub: dict[str, pd.Timestamp] = {}
    it = 0
    while True:
        it += 1
        now_local = datetime.now(tzinfo)
        if not in_session(now_local, spec, enforce_session):
            log.info("iter %d: outside %s session (%s) - idling",
                     it, spec.key, now_local.strftime("%a %H:%M %Z"))
        else:
            new = completed_new(fetch_today(tickers, batch_size, log, spec.to_sym), last_pub)
            if len(new) and load_seen is not None:
                seen, load_seen = load_seen(), None
            fresh = split_seen(new, seen)
            if len(fresh) < len(new):
                log.info("iter %d: skipped %d bar(s) already stored (--force sends them)",
                         it, len(new) - len(fresh))
            if len(fresh):
                sink.write(fresh)
            # skipped bars count as published too; from here last_pub covers
            # the symbol, so its entry in seen is no longer needed
            for s, t in new.groupby("sym")["barTime"].max().items():
                last_pub[s] = t
                seen.pop(s, None)
            if len(fresh):
                log.info("iter %d: emitted %d bar(s) across %d symbol(s), latest %s",
                         it, len(fresh), fresh["sym"].nunique(), fresh["barTime"].max())
            else:
                log.info("iter %d: no new completed bars", it)
        if once:
            return
        nxt = (datetime.now() + timedelta(seconds=interval)).replace(microsecond=0)
        time.sleep(max(2.0, (nxt - datetime.now()).total_seconds()))


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Live 1m OHLCV feed handler for one --exchange's universe")
    p.add_argument("--exchange", required=True, choices=exchanges.keys())
    p.add_argument("--tickers", default=os.environ.get("M1_FEED_TICKERS"),
                   help="default: exchanges/<key>_tickers.csv")
    p.add_argument("--sink", choices=("csv", "tp"), default="csv")
    p.add_argument("--csv-dir", default=str(MODULE_DIR / "live"))
    p.add_argument("--host", default=os.environ.get("M1_FEED_HOST", "localhost"))
    p.add_argument("--port", type=int, default=int(os.environ.get("M1_FEED_PORT", "5060")))
    p.add_argument("--interval", type=int, default=int(os.environ.get("M1_FEED_INTERVAL", "60")))
    p.add_argument("--batch-size", type=int, default=40)
    p.add_argument("--no-session", action="store_true", help="poll regardless of trading hours")
    p.add_argument("--once", action="store_true", help="one poll then exit (smoke test)")
    p.add_argument("--force", action="store_true",
                   help="send every bar on the first poll, even those already stored (no overlap check)")
    return p.parse_args(argv)


def main(argv=None) -> None:
    args = parse_args(argv)
    spec = exchanges.get(args.exchange)
    tzinfo = ZoneInfo(spec.tz)
    tickers_path = Path(args.tickers) if args.tickers else MODULE_DIR / spec.tickers_filename()
    tickers = load_tickers(tickers_path)
    log.info("loaded %d %s tickers from %s", len(tickers), spec.key, tickers_path)

    sink = make_sink(args.sink, csv_dir=Path(args.csv_dir), host=args.host, port=args.port,
                     exchange=spec.exch, table=spec.table)
    load_seen = None
    if args.sink == "tp" and not args.force:
        def load_seen():
            since = (pd.Timestamp(datetime.now(timezone.utc).replace(tzinfo=None)) - MAX_BAR_AGE).floor("min")
            return load_recent_bars(spec.table, spec.exch, args.host, args.port, since, log)
    elif args.force:
        log.info("--force: overlap check off, bars already stored will be sent again")
    try:
        run(sink, tickers, spec, tzinfo, args.interval, args.batch_size,
            not args.no_session, once=args.once, load_seen=load_seen)
    except KeyboardInterrupt:
        log.info("shutting down")
    finally:
        sink.close()


if __name__ == "__main__":
    main()
