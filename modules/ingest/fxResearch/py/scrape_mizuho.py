#!/usr/bin/env python3
"""
scrape_mizuho.py - pull Mizuho Bank's monthly "Forex Medium-Term Outlook"
PDF series (linked from https://www.mizuhogroup.com/bank/insights/
information, no login required) and write the same two staging CSVs
to_kdb.py expects as the other scrapers.

Unlike every other source here, this one is NOT an HTML article archive
at all - it's a recurring monthly PDF report, discussing multiple
currencies per issue (confirmed: USD/JPY then EUR in the first page of
the October 2026 issue alone). Listing structure (verified 2026-10-16):
the single page above already embeds EVERY edition's link in one
server-rendered fetch (103 found, no per-tab request needed) - look for
`<a>` text containing "Forex Medium-Term Outlook", e.g.:
  Forex Medium-Term Outlook(Oct, 2026)(PDF/890KB) -> https://library.mizuhogroup.com/asset/.../bk_FX-Medium-Term-Outlook
Date format in the link text is inconsistent ("Oct, 2026" vs "Dec 2021"
- comma not always present) - parseEditionDate handles both. PDFs are
hosted across two different domains (library.mizuhogroup.com for recent
issues, cdn.prod.website-files.com for older ones) - both fetched the
same way.

No per-note "author" field exists here (nothing reliably attributable
found in the PDF text) - author is always blank for this source, same
precedent as Danske Bank's API having no author field at all.

Each PDF's full extracted text (pdfplumber, every page concatenated) is
run through the exact same common.py `scoreBody` as every other
source - the "per-currency sections" this was asked for are exactly
what `scoreBody`'s existing per-currency-or-pair attribution already
produces (one fxSentiment row per currency actually discussed), no
special per-document-section parsing needed.

Usage:
  python scrape_mizuho.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_mizuho.py --max-items 5                # smoke test
  python scrape_mizuho.py --since 2025-01-01
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from io import BytesIO
from pathlib import Path

import pdfplumber
from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

LISTING = "https://www.mizuhogroup.com/bank/insights/information"
SERIES_MARKER = "Forex Medium-Term Outlook"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_DATE_RE = re.compile(r"\(([A-Za-z]{3,9})[,\s]+(\d{4})\)")


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseEditionDate(linkText: str) -> datetime | None:
    m = _DATE_RE.search(linkText)
    if not m:
        return None
    mon, year = m.group(1)[:3], m.group(2)
    try:
        return datetime.strptime(f"{mon} {year}", "%b %Y")
    except ValueError:
        return None


def fetchEditionList() -> list[dict]:
    html = common.get(LISTING).text
    soup = BeautifulSoup(html, "lxml")
    editions = []
    seen = set()
    for a in soup.find_all("a", href=True):
        text = a.get_text(strip=True)
        if SERIES_MARKER not in text:
            continue
        url = a["href"]
        if not url.startswith("http") or url in seen:
            continue
        dt = parseEditionDate(text)
        if not dt:
            continue
        seen.add(url)
        editions.append({"url": url, "date": dt, "title": text})
    return editions


def extractPdfText(url: str) -> str:
    r = common.get(url, timeout=60.0)
    with pdfplumber.open(BytesIO(r.content)) as pdf:
        pages = [p.extract_text() or "" for p in pdf.pages]
    return " ".join(pages)


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="mizuho_notes.csv")
    p.add_argument("--out-sentiment", default="mizuho_sentiment.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on editions processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip editions before this date")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] fetching {LISTING} ...")
    editions = fetchEditionList()
    editions.sort(key=lambda e: e["date"], reverse=True)
    print(f"[{now_hms()}] {len(editions)} edition(s) of '{SERIES_MARKER}' found")

    if since:
        editions = [e for e in editions if e["date"] >= since]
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
                continue

            noteId = common.noteIdOf(e["url"])
            dateStr = e["date"].strftime("%Y-%m-%d")
            ts = e["date"].strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(re.sub(r"\(PDF/[^)]*\)", "", e["title"]).strip())
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Mizuho", str(noteId), "ForexMediumTermOutlook", title, "",
                                e["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Mizuho", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(editions)}: {title} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
