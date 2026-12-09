#!/usr/bin/env python3
"""
scrape_cibc.py - ingest CIBC Capital Markets' FX strategy PDF series
("FX Monthly", and its 2020-2021-era predecessor name "FX Themes and
Trades" - same author, same per-currency format, same file-serving
mechanism, treated as one continuous series here) via known, fixed
`https://economics.cibccm.com/cds?id=<uuid>&flag=E` document URLs.

THIS IS DELIBERATELY NOT a crawler with its own listing discovery,
unlike every other scraper in this module - that was tried first and
hit a real dead end, not a technical block to route around:
  - economics.cibccm.com's own real search API (`/api/search`, a POST
    found by reading the site's Angular JS bundles, not guessed) covers
    Economics/Rates report types in depth back to 2015 - but NO FX-
    labeled ReportType ever appears in it, checked across 2015, 2018,
    2021, 2022, 2023, 2024 and 2025 individually. FX strategy content
    is simply not part of this index.
  - A second endpoint, `/api/ficc/publications`, exists but only ever
    returns ~37 recent items, all Rates-desk, never FX.
  - The public cibccm.com "FICC Strategy" marketing page is a nav
    shell with no report listing at all.
So there is no live, enumerable archive of this series anywhere on
CIBC's own infrastructure that this scraper could page through. The
10 `PublicationId` UUIDs below are every one found via a third-party
events/calendar aggregator (MTS Insights) that happened to link to
them directly - confirmed real (each one is a genuine CIBC FX Monthly/
FX Themes and Trades PDF, verified by fetching and reading it), but
NOT necessarily a complete archive, and there is no mechanism here to
discover new editions automatically. Extending this list means finding
more real URLs the same way (or via the user's own access to wherever
CIBC distributes these - see this module's README for the standing
offer: a browser Network-tab capture from a page that actually lists
them would let this become a real crawler).

Every PDF's first page reliably has this exact shape (confirmed on all
10): bank name, then a one-line series label ("FX STRATEGY" or "FX
MONTHLY" - this drifted over time, not meaningful on its own), then a
bare "<Month> <Year>" line, then the edition's actual headline (e.g.
"FX Monthly - Peaks and Valleys"). Parsed by regex-matching the
Month-Year line rather than a fixed line index, since the label text
above it isn't stable. The lead author, Jeremy Stretch (CIBC's Head of
FX Strategy, confirmed via public reporting - not scraped from the
PDF, which attributes individual CURRENCY sections to different named
analysts and has no single clean byline), is recorded as author only
when his name literally appears in the document's own text.

Usage:
  python scrape_cibc.py --out-notes notes.csv --out-sentiment sentiment.csv
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from io import BytesIO
from pathlib import Path

import pdfplumber

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

CDS_URL = "https://economics.cibccm.com/cds?id={uid}&flag=E"

# (PublicationId UUID, found via MTS Insights - https://www.mtsinsights.com/events/3926/)
KNOWN_UUIDS = [
    "0f632e26-0ff9-496c-86c8-6fc9f08175d6",
    "4be7f0c1-472e-46ca-8552-5554e6997292",
    "c57ac2f8-5413-4be7-ae21-ef36fec61ab7",
    "e27fc772-c3ed-4496-a469-45d16964e4ea",
    "2dba5d2b-d704-4a0f-b6bb-8b5149f7f9fc",
    "63554249-d36a-4bdf-b06c-b7cc9ed55eae",
    "4b9ad29c-3d28-4934-92eb-a565f589322b",
    "fb35850a-d3b9-4921-b896-c60e42190a4f",
    "ea1a3b53-2d19-413f-b3ef-f29d35218670",
    "5ae0fbdd-6abf-484b-9455-44d5745fc9f2",
]

_MONTH_YEAR_RE = re.compile(r"^([A-Za-z]+)\s+(\d{4})$")

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def fetchDoc(uid: str) -> tuple[datetime | None, str, str, str]:
    """Returns (date, seriesLabel, headline, fullBodyText)."""
    url = CDS_URL.format(uid=uid)
    r = common.get(url, timeout=60.0)
    with pdfplumber.open(BytesIO(r.content)) as pdf:
        pages = [p.extract_text() or "" for p in pdf.pages]
    firstPageLines = [l.strip() for l in pages[0].split("\n") if l.strip()]

    dt, seriesLabel, headline = None, "", ""
    for i, line in enumerate(firstPageLines):
        m = _MONTH_YEAR_RE.match(line)
        if m:
            try:
                dt = datetime.strptime(f"{m.group(1)[:3]} {m.group(2)}", "%b %Y")
            except ValueError:
                continue
            seriesLabel = firstPageLines[i - 1] if i > 0 else ""
            headline = firstPageLines[i + 1] if i + 1 < len(firstPageLines) else ""
            break

    body = "\n".join(pages)
    return dt, seriesLabel, headline, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="cibc_notes.csv")
    p.add_argument("--out-sentiment", default="cibc_sentiment.csv")
    args = p.parse_args(argv)

    print(f"[{now_hms()}] fetching {len(KNOWN_UUIDS)} known CIBC FX Monthly / FX Themes and Trades PDF(s) ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, uid in enumerate(KNOWN_UUIDS, 1):
            url = CDS_URL.format(uid=uid)
            try:
                dt, seriesLabel, headline, body = fetchDoc(uid)
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch/parse failed: {ex}): {url}")
                continue
            if dt is None or not body.strip():
                print(f"[{now_hms()}]  skip (no date found or empty body): {url}")
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(f"{seriesLabel} - {headline}".strip(" -") or "FX Monthly")
            author = "Jeremy Stretch" if "Jeremy Stretch" in body else ""
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "CIBC", str(noteId), "FXMonthly", title, author,
                                url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "CIBC", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(KNOWN_UUIDS)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
