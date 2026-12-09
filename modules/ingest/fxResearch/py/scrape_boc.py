#!/usr/bin/env python3
"""
scrape_boc.py - pull Bank of Canada officials' speeches off the BoC's
own public RSS/RDF feed (bankofcanada.ca/feed/?content_type=speeches,
no login) and write the same two staging CSVs to_kdb.py expects as
every other source in this module. Source="BankOfCanada",
category="Speech".

Author extraction: BoC's feed <description> consistently names the
speaking official and their title BEFORE a verb like "speaks"/
"discusses"/"talks about" (e.g. "Senior Deputy Governor Carolyn Rogers
speaks before the Greater Victoria Chamber of Commerce...", "Deputy
Governor Toni Gravelle discusses how the Bank of Canada is
supporting...") - confirmed directly against the real feed. Captured
via regex rather than scraping the page, since the page's own meta
tags don't carry a name at all (confirmed directly: only generic
publication_date/last_modified_date, no author). Body text lives in
<main> - confirmed directly (63 real <p> tags on a real page).

Usage:
  python scrape_boc.py --out-notes boc_notes.csv --out-sentiment boc_sentiment.csv
  python scrape_boc.py --max-items 5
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

FEED_URL = ("https://www.bankofcanada.ca/feed/?content_type=speeches"
            "&post_type%5B0%5D=post&post_type%5B1%5D=page&post_type%5B2%5D=multimedia")
SOURCE = "BankOfCanada"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_AUTHOR_RE = re.compile(
    r"((?:Governor|Deputy Governor|Senior Deputy Governor)\s+[A-Z][\w.\-]+(?:\s+[A-Z][\w.\-]+){0,2})"
    r"\s+(?:speaks|discusses|talks|outlines|explains|addresses)"
)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def authorFromDescription(desc: str) -> str:
    m = _AUTHOR_RE.search(desc or "")
    return m.group(1).strip() if m else ""


def extractBody(html: str) -> str:
    soup = BeautifulSoup(html, "lxml")
    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()
    node = soup.select_one("main")
    paras = node.find_all("p") if node else soup.find_all("p")
    body = "\n".join(t for p in paras if (t := p.get_text(" ", strip=True)))
    return re.sub(r"\n{3,}", "\n\n", body).strip()


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="boc_notes.csv")
    p.add_argument("--out-sentiment", default="boc_sentiment.csv")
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
            try:
                dt = datetime.fromisoformat(item["pubDate"].replace("Z", "+00:00")).replace(tzinfo=None)
            except Exception:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(items)} skip (bad pubDate): {url}")
                skipped += 1
                continue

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

            author = authorFromDescription(item.get("description", ""))
            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(item["title"])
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
