#!/usr/bin/env python3
"""
scrape_all.py - orchestrates an incremental re-scrape across every
fxResearch source (MUFG, ING, Sucden, Danske, Mizuho, MorganStanley,
ABN AMRO, BNP Paribas, UOB, Investec, Scotiabank) and merges+loads
whatever came back into the kdb+ HDB. Built for a recurring (daily)
Task Scheduler job - see ../scripts/other/runFxResearchDaily.ps1 - but
runs fine by hand too.

CIBC is deliberately NOT here - see scrape_cibc.py's own docstring for
why (a fixed list of known document URLs, not a live source this
orchestrator could usefully re-poll).

Does NOT pass --no-merge-existing to to_kdb.py, even though this
script gathers every automated source together in one call - Barclays
notes (add_manual_note.py) have no scraper and aren't part of this
batch, so a run here can still touch a date Barclays already has
content on. to_kdb.py's default merge-with-existing-rows behavior is
what actually keeps that safe; see its own docstring for the two real
incidents that happened when that step was skipped.

One source failing (a site change, a transient block, MUFG's pagination
getting stuck again, ...) does NOT abort the others - each scraper runs
in its own try/except, same "one module down shouldn't crash the rest"
stance modules/analytics/report/cep.q's own .report.refreshSafe takes.
Whatever succeeded still gets merged+loaded; failures are logged clearly
and reflected in this script's own exit code (non-zero if ANY source
failed, even though the successful ones still made it into the HDB -
Task Scheduler's LastTaskResult should reflect "something needs
attention", not silently hide a dead source forever).

Incremental by default (--since-days, default 10 - a few days'
overlap beyond the shortest realistic gap between runs, cheap since
every loader here rewrites date partitions wholesale, so reprocessing
a date already loaded is a no-op in effect, not a correctness risk).
Pass --full once in a while if you want a real from-scratch backfill
instead (MUFG alone is the better part of an hour at full depth).

Usage:
  python scrape_all.py                      # incremental, last 10 days
  python scrape_all.py --since-days 3        # tighter window
  python scrape_all.py --full                # full historical re-crawl, all sources
  python scrape_all.py --sources mufg,ing    # only these sources this run
  python scrape_all.py --no-load             # stage CSVs only, skip the kdb+ load
"""

from __future__ import annotations

import argparse
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path

PY_DIR = Path(__file__).resolve().parent
DATA_DIR = PY_DIR.parent / "data"
PYTHON = str(PY_DIR.parent / ".venv" / "Scripts" / "python.exe")

# (source key, script, extra args for a --full run beyond --since/--out-*)
SOURCES = {
    "mufg": ("scrape_mufg.py", []),
    "ing": ("scrape_ing.py", []),
    "sucden": ("scrape_sucden.py", []),
    "danske": ("scrape_danske.py", []),
    "mizuho": ("scrape_mizuho.py", []),
    "morganstanley": ("scrape_morganstanley.py", []),
    "abnamro": ("scrape_abnamro.py", []),
    "bnpparibas": ("scrape_bnpparibas.py", []),
    "uob": ("scrape_uob.py", []),
    "investec": ("scrape_investec.py", []),
    "scotiabank": ("scrape_scotiabank.py", []),
}


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def runScraper(key: str, script: str, extraArgs: list[str], since: str | None,
                logDir: Path) -> tuple[bool, Path | None, Path | None]:
    """Runs one scraper as a subprocess (reusing its own CLI rather than
    importing internals - keeps this orchestrator decoupled from each
    scraper's own function signatures, and matches how every scraper is
    already run by hand). Returns (ok, notesCsv, sentCsv)."""
    notesCsv = DATA_DIR / f"{key}_notes.csv"
    sentCsv = DATA_DIR / f"{key}_sentiment.csv"
    logFile = logDir / f"scrape_{key}.log"

    args = [PYTHON, str(PY_DIR / script),
            "--out-notes", str(notesCsv), "--out-sentiment", str(sentCsv)]
    if since:
        args += ["--since", since]
    args += extraArgs

    print(f"[{now_hms()}] [{key}] starting ({script}) ...")
    with open(logFile, "w", encoding="utf-8") as lf:
        r = subprocess.run(args, stdout=lf, stderr=subprocess.STDOUT)

    if r.returncode != 0:
        print(f"[{now_hms()}] [{key}] FAILED (exit {r.returncode}) - see {logFile}")
        return False, None, None
    if not notesCsv.exists() or notesCsv.stat().st_size == 0:
        print(f"[{now_hms()}] [{key}] produced no output - see {logFile}")
        return False, None, None
    rows = sum(1 for _ in open(notesCsv, encoding="utf-8")) - 1
    print(f"[{now_hms()}] [{key}] ok: {rows} note(s)")
    return True, notesCsv, sentCsv


def runLoader(notesCsvs: list[Path], sentCsvs: list[Path]) -> bool:
    args = [PYTHON, str(PY_DIR / "to_kdb.py"),
            "--notes", *[str(p) for p in notesCsvs],
            "--sentiment", *[str(p) for p in sentCsvs]]
    print(f"[{now_hms()}] loading {len(notesCsvs)} source(s) into kdb+ ...")
    r = subprocess.run(args)
    return r.returncode == 0


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--since-days", type=int, default=10,
                   help="incremental window in days (default: 10) - ignored with --full")
    p.add_argument("--full", action="store_true", help="full historical re-crawl, every source")
    p.add_argument("--sources", default=None,
                   help="comma-separated subset, e.g. mufg,ing (default: all 5)")
    p.add_argument("--log-dir", default=str(PY_DIR.parent / "data" / "logs"))
    p.add_argument("--no-load", action="store_true", help="stage CSVs only, skip the kdb+ load")
    args = p.parse_args(argv)

    logDir = Path(args.log_dir)
    logDir.mkdir(parents=True, exist_ok=True)

    since = None if args.full else (datetime.now() - timedelta(days=args.since_days)).strftime("%Y-%m-%d")
    wanted = set(args.sources.split(",")) if args.sources else set(SOURCES)
    unknown = wanted - set(SOURCES)
    if unknown:
        sys.exit(f"unknown source(s): {', '.join(sorted(unknown))} (have: {', '.join(SOURCES)})")

    mode = "FULL historical" if args.full else f"incremental (since {since})"
    print(f"[{now_hms()}] fxResearch scrape_all: {mode}, sources={sorted(wanted)}")

    okNotes, okSent, failed = [], [], []
    for key, (script, extraArgs) in SOURCES.items():
        if key not in wanted:
            continue
        ok, notesCsv, sentCsv = runScraper(key, script, extraArgs, since, logDir)
        if ok:
            okNotes.append(notesCsv)
            okSent.append(sentCsv)
        else:
            failed.append(key)

    if not okNotes:
        sys.exit(f"[{now_hms()}] every source failed ({', '.join(failed)}) - nothing to load, aborting")

    loadOk = True
    if not args.no_load:
        loadOk = runLoader(okNotes, okSent)

    print(f"[{now_hms()}] done: {len(okNotes)}/{len(wanted)} source(s) succeeded"
          + (f" (failed: {', '.join(failed)})" if failed else ""))
    if failed or not loadOk:
        sys.exit(1)


if __name__ == "__main__":
    main()
