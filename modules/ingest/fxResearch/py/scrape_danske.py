#!/usr/bin/env python3
"""
scrape_danske.py - pull Danske Bank Research's FX-keyword-tagged
publications (https://research.danskebank.com/research/keywords/FX, a
pure client-side React SPA - the page itself has no server-rendered
content at all) via its underlying public JSON API, and write the same
two staging CSVs to_kdb.py expects as the other scrapers.

Found with the user's direct help (DevTools Network tab, since nothing
in the minified JS bundle made the exact request shape guessable - two
different guesses at the URL pattern both silently returned the generic
unfiltered "highlights" feed instead of erroring):
  GET https://api5.danskebank.com/prod/external/research/{offset}/{limit}/unrestricted/keywords/FX/false
  headers: X-IBM-Client-Id / X-IBM-Client-Secret (public values baked
    into the site's own /research/app.config.js - this is the site's
    real public API contract, not a bypass of anything private)
Response: {"count": <total>, "articles": [...]}. Confirmed stable
pagination via offset (0, 50, 100, ... - request limit=50 at a time to
keep request count low; verified offset=190/limit=50 correctly returns
the tail of a 201-article archive spanning back to 2017).

Article shape (no separate "fetch the article page" step needed, unlike
MUFG/ING/Sucden - the listing call itself returns full body text):
  articleid, title, published_date, keywords, categoryInfo
  ([{category, subcategory}, ...]), published_url (a PDF, not an HTML
  page - never dereferenced here), summary (short HTML teaser),
  mobile_text (the real body - substantial HTML, ~3.3-3.7k chars for
  every "FX Forecast Update" piece checked). No author field at all in
  this API - author is always blank for this source.

Usage:
  python scrape_danske.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_danske.py --max-items 20              # smoke test
  python scrape_danske.py --since 2026-01-01
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

API = "https://api5.danskebank.com/prod/external/research"
HEADERS = {
    "X-IBM-Client-Id": "057ea00d22a7f9ae790844e0e7da60cc",
    "X-IBM-Client-Secret": "a567643524353356dbcdf184703c7742",
}

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_TAG_RE = re.compile(r"<[^<]+?>")


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def stripHtml(html: str) -> str:
    text = _TAG_RE.sub(" ", html or "")
    return re.sub(r"\s+", " ", text).strip()


def fetchPage(offset: int, limit: int) -> dict:
    r = common.get(f"{API}/{offset}/{limit}/unrestricted/keywords/FX/false", headers=HEADERS)
    return r.json()


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="danske_notes.csv")
    p.add_argument("--out-sentiment", default="danske_sentiment.csv")
    p.add_argument("--limit", type=int, default=50, help="page size for the API itself")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on total items fetched")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - stop once a page's oldest item predates this")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] fetching Danske Bank FX-keyword articles ...")
    first = fetchPage(0, args.limit)
    total = first.get("count", 0)
    print(f"[{now_hms()}] {total} publication(s) tagged FX")

    allArticles: list[dict] = list(first.get("articles", []))
    offset = len(allArticles)
    while offset < total:
        if args.max_items is not None and offset >= args.max_items:
            break
        page = fetchPage(offset, args.limit)
        got = page.get("articles", [])
        if not got:
            print(f"[{now_hms()}] offset {offset}: 0 articles - stopping")
            break
        allArticles.extend(got)
        oldest = min(datetime.fromisoformat(a["published_date"]) for a in got)
        print(f"[{now_hms()}] offset {offset}: +{len(got)} (total {len(allArticles)}), oldest={oldest.date()}")
        offset += len(got)
        if since and oldest < since:
            break

    if args.max_items is not None:
        allArticles = allArticles[: args.max_items]

    print(f"[{now_hms()}] {len(allArticles)} note(s) fetched, scoring ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, a in enumerate(allArticles, 1):
            dt = datetime.fromisoformat(a["published_date"])
            if since and dt < since:
                continue
            body = stripHtml(a.get("mobile_text") or a.get("summary") or "")
            if not body:
                continue

            noteId = common.noteIdOf(a["articleid"])
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            cats = a.get("categoryInfo") or []
            category = common.cleanField(
                re.sub(r"\s+", "", (cats[0].get("subcategory") or cats[0].get("category") or "FX")) if cats else "FX"
            )
            title = common.cleanField(a.get("title") or "")
            url = common.cleanField(a.get("published_url") or "")
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Danske", str(noteId), category, title, "",
                                url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Danske", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(allArticles):
                print(f"[{now_hms()}] {i}/{len(allArticles)} notes processed ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
