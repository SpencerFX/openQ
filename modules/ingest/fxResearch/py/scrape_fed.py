#!/usr/bin/env python3
"""
scrape_fed.py - pull Federal Reserve officials' speeches off the Fed's
own public RSS feed (federalreserve.gov/feeds/speeches.xml, no login)
and write the same two staging CSVs to_kdb.py expects as every other
source in this module. Source="FederalReserve", category="Speech".

These are a sitting Fed official's own public remarks, published by
the Fed itself for public consumption (not third-party reporting) -
same first-party stance as this module's bank-research sources
(fxAnalyst's own header: "that scored sentence IS the analyst's own
words, not a paraphrase"), just from a central bank instead of a
sell-side desk. A speech mentioning the dollar, say, and scored by
common.scoreBody() IS a quote from that Fed official about the dollar.

RSS item shape (confirmed directly against the real feed): title is
always "<Surname>, <topic>" (e.g. "Waller, The Signaling Value of the
Summary of Economic Projections") - the surname before the first comma
is used as a quick author fallback, but the real speech PAGE's own
og:title meta is preferred when present - it spells out the role too
("Speech by Governor Waller on the economic outlook"), confirmed on a
real page. Body text lives in div#article - confirmed directly (22
real <p> tags on a real speech page); falls back to <main>/whole-page
<p> scan if that selector ever doesn't match (a transcript-only page,
a different template era, etc).

Usage:
  python scrape_fed.py --out-notes fed_notes.csv --out-sentiment fed_sentiment.csv
  python scrape_fed.py --max-items 5      # smoke test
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

FEED_URL = "https://www.federalreserve.gov/feeds/speeches.xml"
SOURCE = "FederalReserve"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_OG_AUTHOR_RE = re.compile(r"Speech by\s+(.+?)\s+on\b", re.IGNORECASE)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def metaOf(soup: BeautifulSoup, *names: str) -> str | None:
    for name in names:
        tag = soup.find("meta", attrs={"property": name}) or soup.find("meta", attrs={"name": name})
        if tag and tag.get("content"):
            return tag["content"].strip()
    return None


def extractArticle(html: str, fallbackAuthor: str) -> tuple[str, str, str]:
    """Returns (title, author, bodyText). Date comes from the RSS feed,
    not this page (see main()) - confirmed the Fed doesn't reliably
    expose a machine-readable publish-date meta tag on every speech
    template era, while the feed's own pubDate always has one."""
    soup = BeautifulSoup(html, "lxml")

    ogTitle = metaOf(soup, "og:title", "twitter:title")
    title = ogTitle or (soup.title.get_text(" ", strip=True) if soup.title else "")

    author = fallbackAuthor
    if ogTitle:
        m = _OG_AUTHOR_RE.search(ogTitle)
        if m:
            author = m.group(1).strip()

    node = soup.select_one("div#article") or soup.select_one("main")
    if node:
        paras = [p.get_text(" ", strip=True) for p in node.find_all("p")]
        body = "\n".join(t for t in paras if t)
    else:
        body = "\n".join(t for p in soup.find_all("p") if (t := p.get_text(" ", strip=True)))
    body = re.sub(r"\n{3,}", "\n\n", body).strip()

    return title, author, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="fed_notes.csv")
    p.add_argument("--out-sentiment", default="fed_sentiment.csv")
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
            fallbackAuthor = item["title"].split(",", 1)[0].strip()
            try:
                dt = parsedate_to_datetime(item["pubDate"]).replace(tzinfo=None)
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

            title, author, body = extractArticle(html, fallbackAuthor)
            if not body.strip():
                print(f"[{now_hms()}] {i}/{len(items)} skip (empty body): {url}")
                skipped += 1
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or item["title"])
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

            print(f"[{now_hms()}] {i}/{len(items)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
