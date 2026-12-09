#!/usr/bin/env python3
"""
scrape_ecb.py - pull ECB officials' speeches/press material off the
ECB's own combined RSS feed (ecb.europa.eu/rss/press.html - despite the
.html extension this IS the live RSS XML, confirmed directly; it mixes
press releases, speeches and interviews together) and write the same
two staging CSVs to_kdb.py expects as every other source in this
module. Source="ECB", category="Speech" (this module only cares about
central-bank-official remarks, not generic press releases - see the
per-item filter in main()).

RSS item titles are consistently "<Full Name>: <topic>" (e.g.
"Christine Lagarde: IMFC Statement", "Frank Elderson: Ensuring
resilience in the face of uncertainty") - confirmed directly against
the real feed - so the name before the first colon is the author,
reliably, with no page-scraping needed for attribution (the page's own
`author` meta just says "European Central Bank", confirmed directly,
useless for this). Body text lives in <main> - confirmed directly (86
real <p> tags on a real speech page).

A plain press release (no colon in the title, e.g. "ECB publishes
quarterly review...") is skipped - not a named official's own quote,
out of scope for this module's "who said what" purpose.

Usage:
  python scrape_ecb.py --out-notes ecb_notes.csv --out-sentiment ecb_sentiment.csv
  python scrape_ecb.py --max-items 5
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from email.utils import parsedate_to_datetime
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

FEED_URL = "https://www.ecb.europa.eu/rss/press.html"
SOURCE = "ECB"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def splitAuthorTitle(rssTitle: str) -> tuple[str, str] | None:
    """"Christine Lagarde: IMFC Statement" -> ("Christine Lagarde",
    "IMFC Statement"). Returns None for a title with no colon (a plain
    press release, not an attributed official's remarks)."""
    if ":" not in rssTitle:
        return None
    author, _, topic = rssTitle.partition(":")
    author, topic = author.strip(), topic.strip()
    # a real name is a few words of letters/hyphens/apostrophes/periods -
    # cheap sanity check against a release whose title just happens to
    # contain an unrelated colon (e.g. "ECB: policy update")
    if not author or len(author.split()) > 5 or not re.match(r"^[A-Za-z.\-' ]+$", author):
        return None
    return author, topic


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
    p.add_argument("--out-notes", default="ecb_notes.csv")
    p.add_argument("--out-sentiment", default="ecb_sentiment.csv")
    p.add_argument("--delay", type=float, default=1.0)
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap")
    args = p.parse_args(argv)

    print(f"[{now_hms()}] fetching {FEED_URL}")
    items = common.fetchRss(FEED_URL, delay=args.delay, timeout=30.0)
    print(f"[{now_hms()}] {len(items)} item(s) in feed")

    attributed = []
    for item in items:
        parsed = splitAuthorTitle(item["title"])
        if parsed:
            attributed.append((item, *parsed))
    print(f"[{now_hms()}] {len(attributed)}/{len(items)} are attributed-official items (not plain press releases)")

    if args.max_items is not None:
        attributed = attributed[: args.max_items]

    notesWritten = sentWritten = skipped = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, (item, author, topic) in enumerate(attributed, 1):
            url = item["link"]
            try:
                dt = parsedate_to_datetime(item["pubDate"]).replace(tzinfo=None)
            except Exception:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(attributed)} skip (bad pubDate): {url}")
                skipped += 1
                continue

            try:
                html = common.get(url, delay=args.delay, timeout=30.0).text
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(attributed)} skip (fetch failed: {ex}): {url}")
                skipped += 1
                continue

            body = extractBody(html)
            if not body.strip():
                print(f"[{now_hms()}] {i}/{len(attributed)} skip (empty body): {url}")
                skipped += 1
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(topic or item["title"])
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

            print(f"[{now_hms()}] {i}/{len(attributed)} {dateStr}: {author} - {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
