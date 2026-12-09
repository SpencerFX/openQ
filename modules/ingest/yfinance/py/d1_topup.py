"""Scheduled daily-bar top-up for one yfinance exchange (added 2026-12-01).

    python py/d1_topup.py --exchange futures --db C:/data/db1/futures [--days 7] [--min-ratio 0.9]

1. Fetches the last --days of daily bars from Yahoo into a NEW folder,
   hist_d1_topup/<exchange>/<run timestamp>/, retrying inside this one
   process: a new yfinance process's first batch fails while its crumb
   request is rate limited, so a single pass can silently miss symbols.
   Stops when every symbol has a file, or after 3 attempts in a row that add
   none (those symbols have no data, e.g. delisted).
2. Stages it with to_kdb.py --no-load.
3. Loads it with q/load_yfinance.q -minRatio: per date only this exchange's
   rows are replaced, and a date whose staged symbol count is below
   --min-ratio of the partition's current count (or of the latest earlier
   partition's, for a new date) is skipped and kept as it is.

Why not the housekeeping rollup (.oq.hk.rollupD1): for futures, Yahoo's
daily and 1-minute series of the same =F ticker follow different contract
months for about half the symbols (ZW=F ~25 points apart every day), and
futures_d1's history back to 2010 is Yahoo daily - so its top-up stays on
Yahoo daily to keep one consistent source (decision 2026-12-01).

Exit code: the loader's (0 ok; 2 = every date failed the guard), or 1 if
nothing could be fetched or staged.
"""
import argparse, re, subprocess, sys, time
from datetime import date, datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
import exchanges  # noqa: E402
from core import cadence, fetch_history, load_tickers, merge_write  # noqa: E402

SCHEMA = ROOT.parent.parent.parent / "schemas" / "schema_yfinance.q"


def log(msg):
    print(f"[{datetime.now():%H:%M:%S}] {msg}", flush=True)


def fetch(ex, days, out):
    spec = exchanges.get(ex)
    cad = cadence("d1")
    syms = load_tickers(ROOT / spec.tickers_filename(), 0)
    idle = 0
    for attempt in range(1, 21):
        todo = [s for s in syms if not (out / f"{spec.to_sym(s)}.parquet").exists()]
        if not todo or idle >= 3:
            break
        # core.fetch_history IGNORES days for d1 (no start -> period=max, the
        # whole history): pass an explicit start. Learned the hard way on
        # 2026-12-01, when the first run loaded futures_d1 back to 1997.
        start = (date.today() - timedelta(days=days)).isoformat()
        hist = fetch_history(todo, cad, start=start, batch_size=10, sleep=3)
        rows = sum(merge_write(out / f"{spec.to_sym(t)}.parquet", f, cad) for t, f in hist.items())
        got = sum(1 for f in hist.values() if len(f))
        idle = 0 if got else idle + 1
        log(f"{ex} d1 attempt {attempt}: +{got} symbols ({rows} rows), {len(todo) - got} left")
        if len(todo) - got:
            time.sleep(45)
    n = len(list(out.glob("*.parquet")))
    log(f"{ex} d1 fetched {n}/{len(syms)} symbols into {out}")
    return n


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--exchange", required=True)
    p.add_argument("--db", required=True, help="HDB root, e.g. C:/data/db1/futures")
    p.add_argument("--days", type=int, default=7)
    p.add_argument("--min-ratio", type=float, default=0.9)
    p.add_argument("--q", default="C:/q/w64/q.exe")
    p.add_argument("--no-load", action="store_true", help="fetch and stage only; print the staged date range")
    a = p.parse_args()

    out = ROOT / "hist_d1_topup" / a.exchange / datetime.now().strftime("%Y%m%d_%H%M%S")
    out.mkdir(parents=True, exist_ok=True)
    if fetch(a.exchange, a.days, out) == 0:
        log("nothing fetched - not loading"); return 1

    stage_dir = ROOT / ".stage_topup"
    r = subprocess.run([sys.executable, str(HERE / "to_kdb.py"), "--exchange", a.exchange, "--cadence", "d1",
                        "--hist-dir", str(out), "--stage-dir", str(stage_dir), "--no-load", "--keep-stage"],
                       cwd=str(ROOT), capture_output=True, text=True)
    print(r.stdout, end=""); print(r.stderr, end="", file=sys.stderr)
    m = re.search(r"-> (\S+\.csv)\s+\(table (\w+)\)", r.stdout)
    if r.returncode != 0 or not m:
        log("staging failed - not loading"); return 1
    csv, table = m.group(1), m.group(2)
    if not Path(csv).is_absolute():
        csv = str(ROOT / csv)
    dates = sorted({ln.split(",", 1)[0] for ln in open(csv, encoding="utf-8").read().splitlines()[1:] if ln})
    log(f"staged dates: {len(dates)} ({dates[0] if dates else '-'} .. {dates[-1] if dates else '-'})")
    if dates and dates[0] < (date.today() - timedelta(days=a.days + 3)).isoformat():
        log("staged dates reach further back than --days - refusing to load"); return 1
    if a.no_load:
        log("--no-load: not loading"); return 0

    cmd = [a.q, str(ROOT / "q" / "load_yfinance.q"), "-stage", csv, "-db", a.db, "-table", table,
           "-schema", str(SCHEMA), "-minRatio", str(a.min_ratio)]
    log("loading: " + " ".join(cmd))
    r = subprocess.run(cmd, cwd=str(ROOT), stdin=subprocess.DEVNULL)
    log(f"loader exit {r.returncode}")
    return r.returncode


if __name__ == "__main__":
    sys.exit(main())
