#!/usr/bin/env python3
"""
scrape_ing.py - crawl ING Think's public FX market listing
(https://think.ing.com/market/fx/, no login required - full article body
text is visible without authenticating). Writes the same two staging
CSVs to_kdb.py expects as scrape_mufg.py.

Listing structure (verified 2026-10-16): /market/fx/ server-renders ~21
cards directly (category id 36 = FX, 111|148 excluded - read dynamically
off the page's own "load more" button, not hardcoded, in case ING ever
changes those ids), then a documented JS-driven AJAX endpoint serves the
rest as raw HTML fragments of more cards:
  GET /ajax/ajax_loadmore_cards_cat/{offset}/{limit}/{catInclude}/{catExclude}/
Each card:
  <a href="https://think.ing.com/articles/<slug>/" class="card ... card-article ...">
    <span class="entry-category">FX</span>
    <div class="card-entry-date" data-date-raw="<unix-seconds>">...</div>
    <h3 class="card-title ...">Title</h3>
  </a>

Article page: title in <h1>; author + body text inside .content_builder
(the header container holding title/date/author/teaser/body all shares
one ancestor, read together then split - see fetchArticle below).

Usage:
  python scrape_ing.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_ing.py --max-batches 2                 # smoke test
  python scrape_ing.py --since 2026-09-01
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://think.ing.com"
LISTING = BASE + "/market/fx/"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseCards(html: str) -> list[dict]:
    soup = BeautifulSoup(html, "lxml")
    cards = []
    for a in soup.select("a.card.card-article"):
        href = a.get("href", "")
        if not href:
            continue
        title = a.select_one(".card-title")
        cat = a.select_one(".entry-category")
        dateEl = a.select_one(".card-entry-date[data-date-raw]")
        if not (title and dateEl):
            continue
        cards.append({
            "url": href,
            "title": title.get_text(strip=True),
            "category": cat.get_text(strip=True) if cat else "FX",
            "epoch": int(dateEl["data-date-raw"]),
        })
    return cards


def fetchListingAndButton() -> tuple[list[dict], dict]:
    html = common.get(LISTING).text
    soup = BeautifulSoup(html, "lxml")
    cards = parseCards(html)
    btn = soup.select_one("[data-ee-category-include][data-ee-category-exclude]")
    if not btn:
        raise RuntimeError("load-more button (data-ee-category-include) not found - page structure may have changed")
    opts = {
        "limit": int(btn.get("data-ee-limit", 50)),
        "offset": int(btn.get("data-ee-offset", len(cards))),
        "catInclude": btn["data-ee-category-include"],
        "catExclude": btn["data-ee-category-exclude"],
    }
    return cards, opts


def fetchMoreBatch(offset: int, limit: int, catInclude: str, catExclude: str) -> list[dict]:
    url = f"{BASE}/ajax/ajax_loadmore_cards_cat/{offset}/{limit}/{catInclude}/{catExclude}/"
    # ING's own think_newvi.js (loadMoreCards) sends this header on every
    # loadmore fetch() call - the endpoint now 404s outright without it
    # (confirmed side by side, same URL same moment: 404 without, 200 with),
    # a change from when this was first written. Not a UA/fingerprint block
    # like Sucden's - a plain missing-header check.
    html = common.get(url, headers={"X-Requested-With": "XMLHttpRequest"}).text
    return parseCards(html)


def fetchArticleBody(url: str) -> tuple[str, str]:
    html = common.get(url).text
    soup = BeautifulSoup(html, "lxml")
    # <meta name="author" content="Chris Turner"> in <head> - far more
    # reliable than anything in the visible header (which has no stable
    # byline markup; an earlier text-sniffing heuristic kept matching the
    # "X" share-icon link or a related-article's category pill instead).
    meta = soup.find("meta", attrs={"name": "author"})
    author = meta["content"].strip() if meta and meta.get("content") else ""
    body = soup.select_one(".content_builder")
    if not body:
        return "", author
    blocks = [p.get_text(" ", strip=True) for p in body.find_all(["p", "h2", "h3", "li"])
              if p.get_text(strip=True)]
    return " ".join(blocks), author


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="ing_notes.csv")
    p.add_argument("--out-sentiment", default="ing_sentiment.csv")
    p.add_argument("--max-batches", type=int, default=None, help="cap on loadmore AJAX calls, for smoke-testing")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - stop once a batch's oldest card predates this")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d").replace(tzinfo=timezone.utc) if args.since else None

    print(f"[{now_hms()}] fetching {LISTING} ...")
    cards, opts = fetchListingAndButton()
    print(f"[{now_hms()}] {len(cards)} server-rendered card(s); loadmore opts={opts}")

    offset = opts["offset"]
    batch = 0
    stop = False
    while not stop:
        if args.max_batches is not None and batch >= args.max_batches:
            break
        more = fetchMoreBatch(offset, opts["limit"], opts["catInclude"], opts["catExclude"])
        batch += 1
        if not more:
            print(f"[{now_hms()}] batch {batch}: 0 cards, listing exhausted")
            break
        cards.extend(more)
        offset += len(more)
        oldest = min(datetime.fromtimestamp(c["epoch"], tz=timezone.utc) for c in more)
        print(f"[{now_hms()}] batch {batch}: +{len(more)} cards (total {len(cards)}), oldest={oldest.date()}")
        if since and oldest < since:
            stop = True

    print(f"[{now_hms()}] {len(cards)} note(s) listed, fetching bodies + scoring ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        seen = set()
        for i, card in enumerate(cards, 1):
            if card["url"] in seen:
                continue
            seen.add(card["url"])

            dt = datetime.fromtimestamp(card["epoch"], tz=timezone.utc)
            if since and dt < since:
                continue
            try:
                body, author = fetchArticleBody(card["url"])
            except Exception as e:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {e}): {card['url']}")
                continue

            noteId = common.noteIdOf(card["url"])
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            author = common.cleanField(author)
            title = common.cleanField(card["title"])
            category = common.cleanField(re.sub(r"\s+", "", card["category"]) or "FX")
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "ING", str(noteId), category, title, author,
                                card["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "ING", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(cards):
                print(f"[{now_hms()}] {i}/{len(cards)} notes fetched ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
