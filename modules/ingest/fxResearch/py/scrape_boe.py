#!/usr/bin/env python3
"""
scrape_boe.py - pull Bank of England officials' speeches off the BoE's
own public RSS feed (bankofengland.co.uk/rss/speeches, no login) and
write the same two staging CSVs to_kdb.py expects as every other
source in this module. Source="BankOfEngland", category="Speech".

Author extraction: the page's own og:title is consistently "<topic> -
Speech by <Name>" (confirmed directly on a real page) - split on
" - Speech by " there first; the RSS item's own title/description
sometimes also say "Speech by <Name>" but not always (one real example
had no name anywhere in the RSS item at all, only on the page), so the
page is the reliable source, RSS title is just a secondary fallback.
Body text lives in <main> - confirmed directly (42 real <p> tags on a
real speech page).

Usage:
  python scrape_boe.py --out-notes boe_notes.csv --out-sentiment boe_sentiment.csv
  python scrape_boe.py --max-items 5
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

FEED_URL = "https://www.bankofengland.co.uk/rss/speeches"
SOURCE = "BankOfEngland"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_SPEECH_BY_RE = re.compile(r"\bSpeech by\s+(.+?)\s*$", re.IGNORECASE)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def metaOf(soup: BeautifulSoup, *names: str) -> str | None:
    for name in names:
        tag = soup.find("meta", attrs={"property": name}) or soup.find("meta", attrs={"name": name})
        if tag and tag.get("content"):
            return tag["content"].strip()
    return None


def extractArticle(html: str, fallbackTitle: str) -> tuple[str, str, str]:
    soup = BeautifulSoup(html, "lxml")
    ogTitle = metaOf(soup, "og:title", "twitter:title")
    full = ogTitle or fallbackTitle

    title, author = full, ""
    m = _SPEECH_BY_RE.search(full)
    if m:
        author = m.group(1).strip()
        title = full[: m.start()].rstrip(" -").strip()

    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()
    # <main> isn't always where the real text is - confirmed directly:
    # one real speech's <main> held only "Member of the Monetary Policy
    # Committee" and "Back to top" (2 paragraphs, 9 words total), the
    # actual remarks apparently living in a linked PDF this page never
    # inlines as HTML (same "courtesy copy, not the real content"
    # pattern scrape_investec.py's own docstring already documented for
    # a different source). Keep whichever of <main> or the whole page's
    # <p> scan is longer, rather than trusting <main> unconditionally.
    mainNode = soup.select_one("main")
    mainBody = "\n".join(t for p in (mainNode.find_all("p") if mainNode else [])
                          if (t := p.get_text(" ", strip=True)))
    wholeBody = "\n".join(t for p in soup.find_all("p") if (t := p.get_text(" ", strip=True)))
    body = wholeBody if len(wholeBody) > len(mainBody) else mainBody
    body = re.sub(r"\n{3,}", "\n\n", body).strip()

    return title, author, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="boe_notes.csv")
    p.add_argument("--out-sentiment", default="boe_sentiment.csv")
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

            title, author, body = extractArticle(html, item["title"])
            if not body.strip():
                print(f"[{now_hms()}] {i}/{len(items)} skip (empty body): {url}")
                skipped += 1
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title)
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
