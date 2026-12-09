#!/usr/bin/env python3
"""
scrape_scotiabank.py - pull Scotiabank Global Banking & Markets' FX
strategy PDFs linked from https://www.gbm.scotiabank.com/en/market-
insights/global-foreign-exchange.html (no login required) and write
the same two staging CSVs to_kdb.py expects as every other source
here.

Structurally different from every other scraper in this module: every
report link on that page is a PINNED "latest" URL (e.g. `https://
scotiaequityresearch.com/FX/G10_FX_Daily.pdf`) whose CONTENT changes
with each new edition while the URL itself never does - confirmed by
re-fetching and comparing. There is no archive or per-edition URL to
page through (unlike MUFG/Sucden/etc - this is the one source here
with no backfill possible at all): each report type only ever has the
single CURRENT edition available, going forward from whenever this
scraper first runs.

That means "only ingest if new" (how this was requested) has to be
done by CONTENT, not URL - this script keeps a small local JSON state
file (default `../data/.state/scotiabank_last_seen.json`) recording
the last-seen `Month Day, Year` date actually printed inside each
report's own PDF text (confirmed present and cleanly regex-matchable
on page 1 of all 7 report types), and skips writing a note for any
report whose extracted date hasn't moved since the last run - exactly
the semantics asked for, and also what keeps a daily Task Scheduler
run cheap and quiet on days nothing changed. (`to_kdb.py`'s own default
merge-by-noteId behavior, where noteId is derived from report-type +
date rather than the constant URL, would independently prevent
duplicate rows even without this state file - the file just avoids
redundant fetch/score work and log noise, it isn't the only thing
keeping this safe.)

8 report links exist on the page; only 7 report types are scraped.
`CAD Technical Overview` and `G10 Technical Overview`'s links
(`CAD_Technical_Overview.pdf` / `FX_Technical_Analysis.pdf`) serve
BYTE-IDENTICAL files as of 2026-10-16 (confirmed via hash) - a content
duplication on Scotiabank's own site, not a bug here. Only one
(`CAD_Technical_Overview.pdf`) is fetched; if they ever diverge, the
other would need adding back as its own report type.

No reliable single byline exists across all 7 types (each names 1-2
analysts from the same small FX strategy team, inconsistently
positioned) - `author` is set to "Shaun Osborne" (Chief Currency
Strategist, confirmed via the page's own "Our Team" section) only when
his name literally appears in that edition's text, left blank
otherwise, same precedent as CIBC/Mizuho/UOB.

Usage:
  python scrape_scotiabank.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_scotiabank.py --force              # ignore state file, re-ingest everything
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime
from io import BytesIO
from pathlib import Path

import pdfplumber

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://scotiaequityresearch.com/FX"
REPORTS = {
    "G10FXDaily": "G10_FX_Daily.pdf",
    "CADWeekly": "CAD_Weekly.pdf",
    "CADTechnicalOverview": "CAD_Technical_Overview.pdf",
    "ForecastSummary": "Forecast_Summary.pdf",
    "MonthlyOutlook": "Monthly_Outlook.pdf",
    "WeeklyFlowsCFTCPositioning": "Weekly_Flows_and_CFTC_Positioning.pdf",
    "FXSnapshot": "FX_Snapshot.pdf",
}

_DATE_RE = re.compile(
    r"(January|February|March|April|May|June|July|August|September|October|November|December)"
    r"\s+(\d{1,2}),?\s+(\d{4})"
)

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def loadState(path: Path) -> dict:
    if path.exists():
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            return {}
    return {}


def saveState(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(state, indent=2), encoding="utf-8")


def fetchReport(filename: str) -> tuple[datetime | None, str]:
    """Returns (date, fullBodyText)."""
    r = common.get(f"{BASE}/{filename}", timeout=60.0)
    with pdfplumber.open(BytesIO(r.content)) as pdf:
        pages = [p.extract_text() or "" for p in pdf.pages]
    firstPage = pages[0]
    m = _DATE_RE.search(firstPage)
    dt = None
    if m:
        try:
            dt = datetime.strptime(f"{m.group(1)[:3]} {m.group(2)} {m.group(3)}", "%b %d %Y")
        except ValueError:
            dt = None
    return dt, "\n".join(pages)


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="scotiabank_notes.csv")
    p.add_argument("--out-sentiment", default="scotiabank_sentiment.csv")
    p.add_argument("--state-file", default=str(Path(__file__).resolve().parents[1] / "data" / ".state" / "scotiabank_last_seen.json"))
    p.add_argument("--force", action="store_true", help="ignore state file, re-ingest every report regardless of date")
    p.add_argument("--since", default=None,
                   help="accepted for CLI compatibility with scrape_all.py - ignored. There's no "
                        "archive to bound here (see module docstring); the state file is what "
                        "decides what's new, not a date cutoff")
    args = p.parse_args(argv)

    statePath = Path(args.state_file)
    state = {} if args.force else loadState(statePath)

    print(f"[{now_hms()}] checking {len(REPORTS)} Scotiabank FX report(s) for new editions ...")
    notesWritten = sentWritten = skipped = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for reportType, filename in REPORTS.items():
            url = f"{BASE}/{filename}"
            try:
                dt, body = fetchReport(filename)
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}]  skip {reportType} (fetch/parse failed: {ex})")
                continue
            if dt is None or not body.strip():
                print(f"[{now_hms()}]  skip {reportType} (no date found or empty body)")
                continue

            dateStr = dt.strftime("%Y-%m-%d")
            if state.get(reportType) == dateStr:
                print(f"[{now_hms()}]  {reportType}: no change ({dateStr})")
                skipped += 1
                continue

            noteId = common.noteIdOf(f"{reportType}|{dateStr}")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(f"{reportType} - {dateStr}")
            author = "Shaun Osborne" if "Shaun Osborne" in body else ""
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Scotiabank", str(noteId), reportType, title,
                                author, url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Scotiabank", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}]  {reportType}: NEW edition ({dateStr}, {wordCount} words)")
            state[reportType] = dateStr

    saveState(statePath, state)
    print(f"[{now_hms()}] done: {notesWritten} new note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} unchanged")


if __name__ == "__main__":
    main()
