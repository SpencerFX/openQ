#!/usr/bin/env python3
"""
scrape_rba.py - pull Reserve Bank of Australia officials' speeches off
the RBA's own public RSS feed (rba.gov.au/rss/rss-cb-speeches.xml, no
login) and write the same two staging CSVs to_kdb.py expects as every
other source in this module. Source="RBA", category="Speech".

Author extraction: the feed's own <description> is consistently
"Speech by <Name>, <role>, to <audience>" (confirmed directly against
the real feed: "Speech by Iain Ross AO, Monetary Policy Board member,
to the University of Melbourne Centre for Employment and Labour
Relations Law, Melbourne") - name is everything between "Speech by "
and the first comma, role is the segment after that up to the next
comma/preposition. Body text lives in #content, NOT main/article
(confirmed directly: neither matched at all on a real page, #content
had 76 real <p> tags).

Note: the live feed carried only 1 item at the time this was built -
genuinely a small/infrequently-updated feed, not a parsing bug (its
raw XML has exactly one <item>, confirmed directly) - so expect sparse
results compared to the other central banks here.

Usage:
  python scrape_rba.py --out-notes rba_notes.csv --out-sentiment rba_sentiment.csv
  python scrape_rba.py --max-items 5
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

FEED_URL = "https://www.rba.gov.au/rss/rss-cb-speeches.xml"
SOURCE = "RBA"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_DESC_RE = re.compile(r"^Speech by\s+([^,]+),\s*([^,]+?)\s*,?\s*to\b", re.IGNORECASE)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def authorFromDescription(desc: str) -> str:
    m = _DESC_RE.match(desc or "")
    return m.group(1).strip() if m else ""


def extractBody(html: str) -> str:
    soup = BeautifulSoup(html, "lxml")
    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()
    node = soup.select_one("#content") or soup.select_one("main")
    paras = node.find_all("p") if node else soup.find_all("p")
    body = "\n".join(t for p in paras if (t := p.get_text(" ", strip=True)))
    return re.sub(r"\n{3,}", "\n\n", body).strip()


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="rba_notes.csv")
    p.add_argument("--out-sentiment", default="rba_sentiment.csv")
    p.add_argument("--delay", type=float, default=1.0)
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap")
    args = p.parse_args(argv)

    print(f"[{now_hms()}] fetching {FEED_URL}")
    items = common.fetchRss(FEED_URL, delay=args.delay, timeout=30.0)
    print(f"[{now_hms()}] {len(items)} item(s) in feed")
    if args.max_items is not None:
        items = items[: args.max_items]

    notesWritten = sentWritten = skipped = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, item in enumerate(items, 1):
            url = item["link"]
            # RBA's own feed uses ISO 8601 ("2026-09-22T17:30:00+10:00"),
            # not RFC 822 - confirmed directly (parsedate_to_datetime,
            # right for Fed/BOE's feeds, raised on this one every time).
            try:
                dt = datetime.fromisoformat(item["pubDate"]).replace(tzinfo=None)
            except Exception:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(items)} skip (bad pubDate): {url}")
                skipped += 1
                continue

            author = authorFromDescription(item.get("description", ""))

            try:
                html = common.get(url, delay=args.delay, timeout=30.0).text
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(items)} skip (fetch failed: {ex}): {url}")
                skipped += 1
                continue

            body = extractBody(html)
            if not body.strip():
                print(f"[{now_hms()}] {i}/{len(items)} skip (empty body): {url}")
                skipped += 1
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(item["title"].removeprefix("Speech: ").strip())
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, SOURCE, str(noteId), CATEGORY, title,
                                author, url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, SOURCE, str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(items)} {dateStr}: {author or '?'} - {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
