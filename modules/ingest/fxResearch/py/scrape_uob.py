#!/usr/bin/env python3
"""
scrape_uob.py - pull UOB Group's daily "FX Insights" PDF series out of
Today's Focus (https://www.uobgroup.com/research/todays-focus.page, no
login required) and write the same two staging CSVs to_kdb.py expects
as every other source here.

The listing page itself only shows TODAY's items (a live, 2-row rolling
snapshot) - the real archive lives in a CSV the page's own tab-filter
JS fetches, found by reading its inline `path` array (uob-listing's
`<script>`, not any of its external .js files): `/assets/web-resources/
research/csv/archive/todays-focus/csv/daily-digest.csv`. That CSV mixes
TWO report types in one feed ("FX Insights" and "Markets Overview") -
this scraper keeps only `report_type == "FX Insights"` rows, 1,230 of
them back to January 2021 at last check. Each row's own
`report_description` field is just one sentence (e.g. "EUR has likely
entered a range-trading phase between 1.1160 and 1.1280.") - far
thinner than the linked PDF itself (confirmed: a 14-page document,
~24,000 characters of real analysis once extracted), so this scraper
fetches and scores the PDF, same as `scrape_mizuho.py`, not the CSV's
own one-line description.

No blocking of any kind found - plain `common.get()` works for the
archive CSV and every PDF fetch.

Every PDF ends with a full disclaimer page (confirmed: the literal
heading "Disclaimer" appears exactly once, always as the last distinct
section) - text from that point on is dropped before scoring, same
spirit as ABN AMRO's "related articles" removal, just a suffix cut
instead of a DOM node. No reliably attributable per-note author found
in the PDF text (the two-column header interleaves "Explore insights"/
nav text with analyst names and titles in a way that isn't safe to
parse positionally) - author is always blank here, same precedent as
Mizuho/Danske/Morgan Stanley.

This scraper has NO built-in year restriction - pass `--since
2026-01-01` (and, if ever needed, filter the upper end by hand) to
scope a run; it is a run-time choice, not something hardcoded here, so
the same scraper also works for scrape_all.py's ordinary incremental
re-scrapes later.

Usage:
  python scrape_uob.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_uob.py --max-items 5                # smoke test
  python scrape_uob.py --since 2026-01-01
"""

from __future__ import annotations

import argparse
import csv
import re
import sys
from datetime import datetime
from io import BytesIO, StringIO
from pathlib import Path

import pdfplumber

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.uobgroup.com"
ARCHIVE_CSV = BASE + "/assets/web-resources/research/csv/archive/todays-focus/csv/daily-digest.csv"
REPORT_TYPE = "FX Insights"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def fetchEditionList() -> list[dict]:
    text = common.get(ARCHIVE_CSV).text
    editions = []
    for row in csv.DictReader(StringIO(text)):
        if row.get("report_type") != REPORT_TYPE:
            continue
        try:
            dt = datetime.strptime(row["date"].strip(), "%d %B %Y")
        except (ValueError, KeyError):
            continue
        url = row["report_url"]
        if not url.startswith("http"):
            url = BASE + url
        editions.append({"url": url, "date": dt, "title": (row.get("report_title") or "").strip()})
    return editions


def extractPdfText(url: str) -> str:
    r = common.get(url, timeout=60.0)
    with pdfplumber.open(BytesIO(r.content)) as pdf:
        pages = [p.extract_text() or "" for p in pdf.pages]
    text = "\n".join(pages)
    cut = re.search(r"\bDisclaimer\b", text)
    return text[: cut.start()] if cut else text


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="uob_notes.csv")
    p.add_argument("--out-sentiment", default="uob_sentiment.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on editions processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip editions before this date")
    p.add_argument("--until", default=None, help="YYYY-MM-DD - skip editions after this date")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None
    until = datetime.strptime(args.until, "%Y-%m-%d") if args.until else None

    print(f"[{now_hms()}] fetching {ARCHIVE_CSV} ...")
    editions = fetchEditionList()
    editions.sort(key=lambda e: e["date"], reverse=True)
    print(f"[{now_hms()}] {len(editions)} {REPORT_TYPE!r} edition(s) found "
          f"({editions[-1]['date'].date()} - {editions[0]['date'].date()})")

    if since:
        editions = [e for e in editions if e["date"] >= since]
    if until:
        editions = [e for e in editions if e["date"] <= until]
    if args.max_items is not None:
        editions = editions[: args.max_items]
    print(f"[{now_hms()}] fetching + scoring {len(editions)} PDF(s) ...")

    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, e in enumerate(editions, 1):
            try:
                body = extractPdfText(e["url"])
            except Exception as ex:  # noqa: BLE001 - keep going past one bad PDF
                print(f"[{now_hms()}]  skip (fetch/parse failed: {ex}): {e['url']}")
                continue
            if not body.strip():
                print(f"[{now_hms()}]  skip (empty body): {e['url']}")
                continue

            noteId = common.noteIdOf(e["url"])
            dateStr = e["date"].strftime("%Y-%m-%d")
            ts = e["date"].strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(f"FX Insights - {e['title']}" if e["title"] else
                                       e["date"].strftime("FX Insights %d %B %Y"))
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "UOB", str(noteId), "FXInsights", title, "",
                                e["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "UOB", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(editions):
                print(f"[{now_hms()}] {i}/{len(editions)} fetched ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
