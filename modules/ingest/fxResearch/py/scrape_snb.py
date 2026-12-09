#!/usr/bin/env python3
"""
scrape_snb.py - pull Swiss National Bank officials' speeches off the
SNB's own public RSS feed (snb.ch/public/rss/en/speeches, no login)
and write the same two staging CSVs to_kdb.py expects as every other
source in this module. Source="SNB", category="Speech". The SNB is a
particularly direct fit for this module's "quotes about currency
value" purpose: it's one of the few central banks whose mandate
explicitly includes FX-market intervention, and its statements say so
in plain language (confirmed directly on a real item: "We are also
willing to be active in the foreign exchange market as necessary to
ensure appropriate monetary conditions").

RSS item titles are consistently "<YYYY-MM-DD> - <Name[ / Name2 / ...]>:
<topic>" (confirmed directly against the real feed; a joint appearance
like a press conference can list 2-3 names, slash-separated) - parsed
directly, no page-scraping needed for attribution. Body text lives in
<main> - confirmed directly (62 real <p> tags on a real speech page).

Usage:
  python scrape_snb.py --out-notes snb_notes.csv --out-sentiment snb_sentiment.csv
  python scrape_snb.py --max-items 5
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

FEED_URL = "https://www.snb.ch/public/rss/en/speeches"
SOURCE = "SNB"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_TITLE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}\s*-\s*(.+?)\s*:\s*(.+)$")


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def splitTitle(rssTitle: str) -> tuple[str, str]:
    """"2026-08-26 - Antoine Martin: Monetary policy and financial
    stability..." -> ("Antoine Martin", "Monetary policy and financial
    stability..."). A joint appearance's "/"-separated names are joined
    with ", " for the single `author` field this module's staging CSV
    has room for."""
    m = _TITLE_RE.match(rssTitle)
    if not m:
        return "", rssTitle
    names, topic = m.group(1), m.group(2)
    author = ", ".join(n.strip() for n in names.split("/") if n.strip())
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
    p.add_argument("--out-notes", default="snb_notes.csv")
    p.add_argument("--out-sentiment", default="snb_sentiment.csv")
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

            author, topic = splitTitle(item["title"])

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
            title = common.cleanField(topic)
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
