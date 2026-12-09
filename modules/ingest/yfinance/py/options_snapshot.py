#!/usr/bin/env python3
"""
options_snapshot.py - a live NYSE options-chain feed handler, same shape as
feed.py but for option quotes instead of equity bars: on an interval,
pushes a fresh snapshot to the options_m1_yfinance tickerplant.

Unlike feed.py/backfill.py, there is nothing to "catch up" here: yfinance's
Ticker.option_chain(expiry) has no historical as-of parameter, it only ever
returns the chain as it stands RIGHT NOW. So this script has no --days/
--resume, and no bar-completion/dedup logic either - every in-session poll
is simply a fresh point-in-time quote for every contract, always written
(not "only once per contract" the way feed.py emits each bar once).

Universe: a fixed basket of liquid, heavily-optioned NYSE names (not the
full ~2,800-ticker nyse_tickers.csv - most of those don't have listed
options at all, and polling the full chain for all of them would be both
slow and mostly empty - see the 2026-11-16 build note on this comparing a
day's worth of this basket's snapshots to the same basket's eq_m1_yfinance
bars: ~78x the rows, ~111x the bytes, for just 28 names - scaling that to
the full NYSE universe would mean single-digit GB/day from this one
exchange). --tickers overrides the default basket.

Session gating reuses exchanges.py's `nyse` spec (same America/New_York
9:25-16:05 window feed.py's own --exchange nyse uses) - options quotes are
exchange-listed products with the same regular session as the underlying,
so there's nothing to poll outside it.

Usage:
  python options_snapshot.py --sink tp --host localhost --port 5160        # loop forever, in-session only
  python options_snapshot.py --sink tp --host localhost --port 5160 --once # one poll then exit (smoke test)
  python options_snapshot.py --sink csv --out-dir live/options --once      # smoke test, no tp needed
"""

from __future__ import annotations

import argparse
import sys
import time
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import pandas as pd

import exchanges
from core import MODULE_DIR, now_hms

try:  # line-buffer stdout so a redirected log file sees output promptly
    sys.stdout.reconfigure(line_buffering=True)
except AttributeError:  # pragma: no cover - stdout already a non-reconfigurable stream
    pass

DEFAULT_TICKERS = [
    "JPM", "BAC", "WFC", "C", "GS", "MS", "KO", "DIS", "XOM", "CVX",
    "GE", "F", "T", "VZ", "PFE", "HD", "NKE", "MCD", "BA", "CAT",
    "IBM", "GM", "UNH", "V", "MA", "JNJ", "PG", "UPS",
]

SCHEMA_COLS = ["sym", "underlying", "expiry", "strike", "right",
               "bid", "ask", "lastPrice", "volume", "openInterest", "impliedVol", "exchange"]


class RateLimited(Exception):
    """Yahoo returned a 429 ("Too Many Requests") for this ticker. Raised
    rather than logged-and-swallowed like any other per-ticker fetch
    failure: continuing to hammer the remaining ~27 tickers in the same
    poll when Yahoo has already started throttling this IP just extends
    the block - confirmed live 2026-11-16, where this feeder's own
    per-ticker (not batched, unlike feed.py's yf.download) request pattern
    (originally ~4 calls/ticker: .options, .fast_info, .option_chain() x2
    expiries - ~112 calls/poll at the default 28-ticker basket) tripped
    Yahoo's rate limit and then stayed rate-limited continuously for over
    an hour because every subsequent 60s poll kept making the same ~112
    calls into the same block. See run()'s backoff for the other half of
    the fix - fail fast here, back off there.

    Two of those four calls have since been cut (2026-11-16, same
    incident's follow-up - see fetch_spot_prices/_get_expiries below):
    .fast_info is replaced by a single cheap IPC read of the already-live
    eq_m1_yfinance rdb (one query/poll for the whole basket, not a Yahoo
    call per ticker at all), and .options (the expiry-date list, which
    doesn't change intraday) is now cached per ticker for the UTC day.
    That's down to ~2 calls/ticker, ~56 calls/poll."""


def _is_rate_limit(exc: Exception) -> bool:
    return "Too Many Requests" in str(exc) or "Rate limit" in str(exc)


_EXPIRY_CACHE: dict[str, tuple[date, tuple[str, ...]]] = {}


def _get_expiries(t, ticker: str) -> tuple[str, ...]:
    """t.options (the list of listed expiry dates) is looked up fresh by
    yfinance on every access and barely changes intraday - cache it per
    ticker, refreshed once per UTC calendar day, to drop ~28 Yahoo
    calls/poll. May raise (RateLimited or otherwise) on a cache miss -
    callers handle that exactly as a direct `t.options` access would."""
    today = datetime.now(timezone.utc).date()
    cached = _EXPIRY_CACHE.get(ticker)
    if cached is not None and cached[0] == today:
        return cached[1]
    all_exp = t.options
    # 2026-12-01: yfinance 1.7 does NOT raise when Yahoo refuses the crumb
    # (HTTP 429) - it logs "Crumb fetch rate-limited ... continuing without
    # crumb" and .options comes back EMPTY. Every ticker in this basket
    # always has listed options, so an empty list means "blocked", not "no
    # options": raise RateLimited (early stop + backoff in run()) and never
    # cache it - caching the empty result is what kept the feeder at
    # "0 contracts" all day after one blocked lookup (about one snapshot a
    # day; every poll on 12.01 returned nothing).
    if not all_exp:
        raise RateLimited(f"{ticker}: Yahoo returned no option expiries (crumb rate-limited)")
    _EXPIRY_CACHE[ticker] = (today, all_exp)
    return all_exp


def fetch_spot_prices(host: str, ports: list[int], tickers: list[str], log=print) -> dict[str, float]:
    """Latest close per ticker from the live eq_m1_yfinance rdb (tries
    each port in turn, using whichever one's `.oq.rdb.active` is True) -
    reused as this feed's spot price instead of a second Yahoo call
    (t.fast_info) per ticker. One IPC query covers the whole basket, so
    this replaces 28 Yahoo calls/poll with a single already-local read.

    Best-effort by design: on any failure (neither rdb reachable, no
    active instance, query error) returns {} rather than raising - a
    spot-price outage here shouldn't block the options poll itself,
    fetch_one just skips the moneyness filter for tickers with no spot."""
    try:
        import numpy
        if not hasattr(numpy, "bool"):
            numpy.bool = numpy.bool_
        if not hasattr(numpy, "string_"):
            numpy.string_ = numpy.bytes_
        from qpython import qconnection
    except ImportError:
        return {}
    sym_list = "`" + "`".join(tickers)
    query = ("exec sym!close from 0!select close:last close by sym "
             f"from eq_m1_yfinance where sym in {sym_list}")
    for port in ports:
        q = None
        try:
            q = qconnection.QConnection(host=host, port=port, timeout=5)
            q.open()
            if not q.is_connected():
                continue
            try:
                if not bool(q(".oq.rdb.active")):
                    continue
            except Exception:  # noqa: BLE001 - not this rdb's active half, try the other port
                continue
            result = q(query)
            spots: dict[str, float] = {}
            for k, v in zip(result.keys, result.values):
                sym = k.decode() if isinstance(k, bytes) else str(k)
                spots[sym] = float(v)
            return spots
        except Exception as exc:  # noqa: BLE001
            log(f"[{now_hms()}] spot price lookup failed on :{host}:{port} ({exc})")
        finally:
            if q is not None:
                try:
                    q.close()
                except Exception:  # noqa: BLE001
                    pass
    return {}


def fetch_one(ticker: str, expiries: int, moneyness: float, spot: float | None, log=print) -> pd.DataFrame:
    """Near-the-money calls+puts for a ticker's nearest `expiries` expiry
    dates, filtered to strikes within +/-moneyness of `spot` (looked up
    once per poll for the whole basket - see fetch_spot_prices - rather
    than fetched here per ticker; None skips the moneyness filter, same
    as an unavailable spot always did). Raises RateLimited (instead of
    logging-and-continuing, like every other per-ticker failure here) the
    moment Yahoo 429s this ticker - see that class's docstring for why."""
    import yfinance as yf

    t = yf.Ticker(ticker)
    try:
        all_exp = _get_expiries(t, ticker)
    except RateLimited:
        raise
    except Exception as exc:  # noqa: BLE001
        if _is_rate_limit(exc):
            raise RateLimited(str(exc)) from exc
        log(f"[{now_hms()}] {ticker}: no options ({exc})")
        return pd.DataFrame(columns=SCHEMA_COLS)
    if not all_exp:
        return pd.DataFrame(columns=SCHEMA_COLS)

    frames = []
    for exp in all_exp[:expiries]:
        try:
            chain = t.option_chain(exp)
        except Exception as exc:  # noqa: BLE001
            if _is_rate_limit(exc):
                raise RateLimited(str(exc)) from exc
            log(f"[{now_hms()}] {ticker} {exp}: fetch failed ({exc})")
            continue
        for df, right in ((chain.calls, "C"), (chain.puts, "P")):
            if df is None or df.empty:
                continue
            d = df.copy()
            if spot and moneyness > 0:
                d = d[(d["strike"] >= spot * (1 - moneyness)) & (d["strike"] <= spot * (1 + moneyness))]
            if d.empty:
                continue
            d["underlying"] = ticker
            d["expiry"] = pd.to_datetime(exp).date()
            d["right"] = right
            d["sym"] = d["contractSymbol"]
            d["bid"] = pd.to_numeric(d.get("bid"), errors="coerce")
            d["ask"] = pd.to_numeric(d.get("ask"), errors="coerce")
            d["lastPrice"] = pd.to_numeric(d.get("lastPrice"), errors="coerce")
            d["volume"] = pd.to_numeric(d.get("volume"), errors="coerce").fillna(0).astype("int64")
            d["openInterest"] = pd.to_numeric(d.get("openInterest"), errors="coerce").fillna(0).astype("int64")
            d["impliedVol"] = pd.to_numeric(d.get("impliedVolatility"), errors="coerce")
            frames.append(d[SCHEMA_COLS[:-1]])  # exchange tagged after concat
    if not frames:
        return pd.DataFrame(columns=SCHEMA_COLS)
    out = pd.concat(frames, ignore_index=True)
    out["exchange"] = "nyse"
    return out[SCHEMA_COLS]


def fetch_snapshot(tickers: list[str], expiries: int, moneyness: float, sleep: float,
                    spots: dict[str, float], log=print) -> tuple[pd.DataFrame, bool]:
    """Returns (rows, rate_limited). On the first RateLimited ticker,
    stops immediately and returns whatever was collected so far rather
    than working through the rest of the basket into the same block."""
    frames = []
    for i, tk in enumerate(tickers, 1):
        try:
            f = fetch_one(tk, expiries, moneyness, spots.get(tk), log=log)
        except RateLimited as exc:
            log(f"[{now_hms()}] {i}/{len(tickers)} {tk}: RATE LIMITED ({exc}) - "
                f"stopping this poll early, {len(tickers) - i} ticker(s) skipped")
            rows = pd.concat(frames, ignore_index=True) if frames else pd.DataFrame(columns=SCHEMA_COLS)
            return rows, True
        if not f.empty:
            frames.append(f)
            log(f"[{now_hms()}] {i}/{len(tickers)} {tk}: {len(f)} contracts")
        else:
            log(f"[{now_hms()}] {i}/{len(tickers)} {tk}: 0 contracts")
        if sleep:
            time.sleep(sleep)
    rows = pd.concat(frames, ignore_index=True) if frames else pd.DataFrame(columns=SCHEMA_COLS)
    return rows, False


# --------------------------------------------------------------------------- #
# sinks                                                                      #
# --------------------------------------------------------------------------- #
class OptionsCsvSink:
    """Smoke-test sink: one CSV per run, loader-ingestable shape is not the
    point here (there's no batch loader for this table - see the module
    header) - just a human-readable dump."""

    def __init__(self, out_dir: Path):
        self.dir = Path(out_dir)
        self.dir.mkdir(parents=True, exist_ok=True)

    def write(self, rows: pd.DataFrame) -> Path:
        path = self.dir / f"options_m1_yfinance_{datetime.now(timezone.utc):%Y%m%dT%H%M%S}.csv"
        rows.to_csv(path, index=False)
        return path

    def close(self):
        pass


class OptionsTpSink:
    """Publish one poll's rows to the options_m1_yfinance tickerplant.
    Mirrors kdb.py's TpSink but in this table's own column order (schema
    order minus the leading `timestamp - core/tp.q's .u.updB prepends it)."""

    def __init__(self, host: str, port: int, table: str = "options_m1_yfinance"):
        import numpy
        if not hasattr(numpy, "bool"):
            numpy.bool = numpy.bool_
        if not hasattr(numpy, "string_"):
            numpy.string_ = numpy.bytes_
        from qpython import qconnection
        self._np = numpy
        self.table = table
        self.q = self._connect(qconnection, host, port)

    def _connect(self, qconnection, host, port, retries=3, delay=5):
        import logging
        log = logging.getLogger("options_snapshot")
        for a in range(1, retries + 1):
            try:
                q = qconnection.QConnection(host=host, port=port, timeout=5)
                q.open()
                if q.is_connected():
                    log.info("connected to tickerplant %s:%d", host, port)
                    return q
            except Exception as e:  # noqa: BLE001
                log.warning("tp connect attempt %d/%d failed: %s", a, retries, e)
            if a < retries:
                time.sleep(delay)
        raise ConnectionError(f"cannot reach tickerplant {host}:{port}")

    def write(self, rows: pd.DataFrame) -> None:
        np = self._np
        from qpython.qcollection import qlist
        from qpython.qtype import QSYMBOL_LIST

        def sym_col(s):
            return qlist(np.array(s.tolist(), dtype=np.string_), qtype=QSYMBOL_LIST)

        data = [
            sym_col(rows["sym"]),
            sym_col(rows["underlying"]),
            [np.datetime64(d, "D") for d in rows["expiry"]],
            [float(x) for x in rows["strike"]],
            sym_col(rows["right"]),
            [float(x) if pd.notna(x) else float("nan") for x in rows["bid"]],
            [float(x) if pd.notna(x) else float("nan") for x in rows["ask"]],
            [float(x) if pd.notna(x) else float("nan") for x in rows["lastPrice"]],
            [int(x) for x in rows["volume"]],
            [int(x) for x in rows["openInterest"]],
            [float(x) if pd.notna(x) else float("nan") for x in rows["impliedVol"]],
            sym_col(rows["exchange"]),
        ]
        self.q.sendAsync("upd", np.string_(self.table), data)

    def close(self):
        try:
            self.q.close()
        except Exception:  # noqa: BLE001
            pass


def in_session(now_local: datetime, spec: exchanges.ExchangeSpec, enforce: bool) -> bool:
    if not enforce:
        return True
    if now_local.weekday() >= 5:
        return False
    start, end = spec.poll_window()
    return start <= now_local.time() <= end


def poll_once(sink, tickers: list[str], args) -> tuple[bool, bool]:
    """One fetch-and-write cycle. Returns (got_rows, rate_limited) - both
    are surfaced (not just rate_limited) so --once's exit code can tell
    Task Scheduler whether this run actually captured anything, not just
    whether it completed without crashing. That distinction didn't matter
    under the old continuous-loop mode (one bad poll among ~78/day was
    noise), but once this is the ONLY poll of the day (see
    runOptionsSnapshotDaily.ps1), "ran" and "got data" need to be
    distinguishable in LastTaskResult."""
    t0 = time.time()
    spots = fetch_spot_prices(args.eq_host, args.eq_rdb_ports, tickers)
    if not spots:
        print(f"[{now_hms()}] no spot prices from eq rdb (:{args.eq_host} ports {args.eq_rdb_ports}) - "
              f"moneyness filter skipped this poll")
    rows, rate_limited = fetch_snapshot(tickers, args.expiries, args.moneyness, args.sleep, spots)
    elapsed = time.time() - t0
    if rows.empty:
        print(f"[{now_hms()}] no option rows fetched ({elapsed:.1f}s)")
        return False, rate_limited

    rows.insert(0, "timestamp", pd.Timestamp.now(tz="UTC").tz_localize(None))
    bytes_est = rows.memory_usage(deep=True).sum()
    print(f"[{now_hms()}] {len(rows):,} contract rows, {len(tickers)} tickers, "
          f"{rows['underlying'].nunique()} with data, {elapsed:.1f}s, ~{bytes_est/1024:.0f} KB in-memory")

    if isinstance(sink, OptionsCsvSink):
        path = sink.write(rows)
        print(f"[{now_hms()}] wrote {path}")
    else:
        sink.write(rows)
        print(f"[{now_hms()}] pushed {len(rows):,} rows -> tp")
    return True, rate_limited


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--tickers", help="comma-separated override for the default NYSE basket")
    p.add_argument("--expiries", type=int, default=2, help="nearest N expiries per ticker (default 2)")
    p.add_argument("--moneyness", type=float, default=0.10, help="keep strikes within +/-this fraction of spot (default 0.10 = 10%%)")
    p.add_argument("--sleep", type=float, default=1.5, help="seconds between tickers within one poll (default 1.5 - "
                   "this feed is ~2 Yahoo calls/ticker (.options, cached daily, + .option_chain() x expiries), "
                   "unlike feed.py's single batched yf.download call, so it still needs a gentler pace to avoid "
                   "tripping Yahoo's rate limit)")
    p.add_argument("--interval", type=int, default=300, help="seconds between polls in loop mode (default 300)")
    p.add_argument("--max-backoff-mult", type=int, default=8,
                   help="cap on the interval multiplier applied after consecutive rate-limited polls (default 8)")
    p.add_argument("--sink", choices=["csv", "tp"], default="csv")
    p.add_argument("--out-dir", default=str(MODULE_DIR / "live" / "options"))
    p.add_argument("--host", default="localhost")
    p.add_argument("--port", type=int, default=5160)
    p.add_argument("--eq-host", default="localhost",
                   help="host for the live eq_m1_yfinance rdb used as this feed's spot-price source (default: localhost)")
    p.add_argument("--eq-rdb-ports", default="5061,5116",
                   help="comma-separated active/standby rdb ports to try for spot prices (default: 5061,5116 - "
                   "eq_m1_yfinance's rdb port1/port2)")
    p.add_argument("--no-session", action="store_true", help="poll regardless of trading hours")
    p.add_argument("--once", action="store_true", help="one poll then exit (smoke test)")
    args = p.parse_args()
    args.eq_rdb_ports = [int(x) for x in args.eq_rdb_ports.split(",")]

    tickers = [t.strip().upper() for t in args.tickers.split(",")] if args.tickers else DEFAULT_TICKERS
    spec = exchanges.get("nyse")
    tzinfo = ZoneInfo(spec.tz)
    print(f"[{now_hms()}] options feed: {len(tickers)} NYSE tickers, nearest {args.expiries} expiries, "
          f"strikes within {args.moneyness:.0%} of spot, {args.interval}s interval"
          + (", session-gated" if not args.no_session else ", session gating OFF"))

    sink = OptionsCsvSink(args.out_dir) if args.sink == "csv" else OptionsTpSink(args.host, args.port)
    # Exponential backoff on consecutive rate-limited polls: 2026-11-16,
    # this feed tripped Yahoo's rate limit once and then stayed blocked
    # for over an hour because every subsequent poll, 60s apart, made the
    # same ~112 calls straight back into the same block - each failed
    # poll just extended it further. A poll that gets ANY data back
    # resets the streak, so a transient block backs off but a real
    # rate limit doesn't get hammered every `--interval` seconds forever.
    consecutive_rate_limited = 0
    got_rows = True  # --once against an outside-session clock tick is a no-op, not a failure
    try:
        it = 0
        while True:
            it += 1
            now_local = datetime.now(tzinfo)
            if not in_session(now_local, spec, not args.no_session):
                print(f"[{now_hms()}] iter {it}: outside {spec.key} session "
                      f"({now_local.strftime('%a %H:%M %Z')}) - idling")
                consecutive_rate_limited = 0
            else:
                print(f"[{now_hms()}] iter {it}:")
                got_rows, rate_limited = poll_once(sink, tickers, args)
                consecutive_rate_limited = consecutive_rate_limited + 1 if rate_limited else 0
            if args.once:
                return 0 if got_rows else 1
            mult = min(args.max_backoff_mult, 2 ** consecutive_rate_limited) if consecutive_rate_limited else 1
            wait = args.interval * mult
            if mult > 1:
                print(f"[{now_hms()}] rate-limited {consecutive_rate_limited} poll(s) in a row - "
                      f"backing off to {wait}s before the next attempt")
            nxt = (datetime.now() + timedelta(seconds=wait)).replace(microsecond=0)
            time.sleep(max(2.0, (nxt - datetime.now()).total_seconds()))
    except KeyboardInterrupt:
        print(f"[{now_hms()}] shutting down")
        return 0
    finally:
        sink.close()


if __name__ == "__main__":
    sys.exit(main())
