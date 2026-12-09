#!/usr/bin/env python3
"""
scrape_mufg.py - crawl MUFG Research's public FX note listing
(https://www.mufgresearch.com/fx/, no login required - confirmed: full
article body text is visible without authenticating, only a cookie/
disclaimer banner gates it) and write two staging CSVs for
to_kdb.py:
  --out-notes      one row per note (title/author/category/url/...)
  --out-sentiment  one row per (note, currency-or-pair) scored by
                   common.py's lexicon scorer

Listing structure (verified 2026-10-16, corrected 2026-10-16): pagination
is NOT server-side `/fx/?page=N` GET, despite every page rendering fine
and `?page=N` LOOKING like it works - a real browser's "page 2" click
updates the DOM via client-side JS with the URL never changing at all. A
GET with ?page=N just silently re-serves page 1's content forever (no
error, no empty result - indistinguishable from working unless you
diff content across pages), which is exactly what caused a 127x content
duplication incident the first time this file was built - see the
module's README for the cleanup. The REAL mechanism, confirmed from a
real browser's Network tab request payload:
  POST /umbraco/api/PublicationFilter/filter
  {"categoryId": 8224, "isCategoryPage": true, "categories": [],
   "publications": [], "regions": [], "tags": [], "archived": false,
   "page": N, "searchTerm": "", "sortBy": "date"}
returning the same card-grid HTML fragment as before - every field
above is required; dropping "sortBy" in particular doesn't error, it
silently returns a real but WRONG, narrower result set (notes from one
publication type only). "Showing 1 - 20 of 2522 publications" (same
text, same place) still gives the total to compute how many pages to
request. Each card:
  <div class="card card--horizontal"><a href="/fx/<slug>/">
    <div class="card__content">
      <div class="tags">...</div>
      <div><h5>Category</h5><p>Subtitle</p><h6 class="author">By X</h6></div>
      <h6>Oct 16, 2026<strong></strong></h6>
    </div>
  </a></div>

Article page: title/author/date in .publication-header__content; full
body in .blog-content (every <p>/<h2>/<h3>/<li> inside it). Article
pages themselves ARE real server-rendered pages at real URLs - only the
LISTING turned out to be the trap.

Usage:
  python scrape_mufg.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_mufg.py --max-pages 5                 # smoke test
  python scrape_mufg.py --since 2026-09-01             # stop once a page's
                                                        # oldest note predates this
"""

from __future__ import annotations

import argparse
import csv
import re
import sys
from datetime import datetime
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.mufgresearch.com"
LISTING = BASE + "/fx/"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseDate(text: str) -> datetime:
    # "Oct 16, 2026" - the only format seen across every card/article this
    # session's recon checked.
    return datetime.strptime(text.strip(), "%b %d, %Y")


FILTER_API = BASE + "/umbraco/api/PublicationFilter/filter"
FX_CATEGORY_ID = 8224  # input#CategoryId's value on /fx/ - this page's own category scope


def fetchListingPage(page: int) -> tuple[list[dict], int | None]:
    # NOT real server-side ?page=N GET pagination, despite how it looks -
    # see common.py's postJson docstring and this file's own header for
    # the full story (clicking "page 2" in a real browser updates the
    # DOM via this POST with no URL change at all; a GET with ?page=N
    # just silently re-serves page 1 forever, which is exactly what
    # caused the 127x-duplication incident in this file's own history).
    # Body shape confirmed directly from a real browser's Network tab -
    # every field here is required to get the FULL mixed publication
    # list back; dropping sortBy in particular silently returns a real
    # but narrower result set (one publication type only), not an error.
    body = {
        "categoryId": FX_CATEGORY_ID, "isCategoryPage": True,
        "categories": [], "publications": [], "regions": [], "tags": [],
        "archived": False, "page": page, "searchTerm": "", "sortBy": "date",
    }
    html = common.postJson(FILTER_API, body).text
    soup = BeautifulSoup(html, "lxml")

    total = None
    h6 = soup.find("h6", string=re.compile(r"Showing \d"))
    if h6:
        m = re.search(r"of\s+([\d,]+)\s+publications", h6.get_text())
        if m:
            total = int(m.group(1).replace(",", ""))

    cards = []
    for card in soup.select("div.card.card--horizontal"):
        a = card.find("a", href=True)
        if not a or not a["href"].startswith("/fx/") or a["href"] == "/fx/":
            continue
        content = card.select_one(".card__content")
        if not content:
            continue
        category = content.find("h5")
        subtitle = content.find("p")
        author = content.select_one(".author")
        date_h6 = content.find_all("h6")
        date_h6 = date_h6[-1] if date_h6 else None
        cards.append({
            "url": BASE + a["href"],
            "category": category.get_text(strip=True) if category else "",
            "subtitle": subtitle.get_text(strip=True) if subtitle else "",
            "author": re.sub(r"^By\s+", "", author.get_text(strip=True)) if author else "",
            "dateText": date_h6.find(string=True, recursive=False).strip() if date_h6 and date_h6.find(string=True, recursive=False) else "",
        })
    return cards, total


def fetchArticleBody(url: str) -> tuple[str, str]:
    """Returns (bodyText, author) - author is re-read from the article
    page itself (more reliable than the listing card's byline, which is
    sometimes blank for multi-author pieces)."""
    html = common.get(url).text
    soup = BeautifulSoup(html, "lxml")
    author = ""
    details = soup.select_one(".publication-header__details")
    if details:
        a = details.find("a")
        if a:
            author = a.get_text(strip=True)
    body = soup.select_one(".blog-content")
    if not body:
        return "", author
    blocks = [p.get_text(" ", strip=True) for p in body.find_all(["p", "h2", "h3", "li"])
              if p.get_text(strip=True)]
    return " ".join(blocks), author


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="mufg_notes.csv")
    p.add_argument("--out-sentiment", default="mufg_sentiment.csv")
    p.add_argument("--max-pages", type=int, default=None)
    p.add_argument("--since", default=None, help="YYYY-MM-DD - stop once a page's oldest card predates this")
    p.add_argument("--delay", type=float, default=0.6)
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] fetching page 1 to discover total pages ...")
    cards, total = fetchListingPage(1)
    total_pages = args.max_pages or ((total + 19) // 20 if total else 1)
    print(f"[{now_hms()}] {total} publications, {total_pages} page(s) to crawl")

    # Found the hard way: this site can get stuck silently re-serving
    # page 1's content for EVERY ?page=N value, with no error, no empty
    # result, nothing to distinguish it from genuine pagination short of
    # comparing content - confirmed across python-requests, plain curl,
    # AND curl with a full realistic Chrome header set, so it's not a
    # client-fingerprint thing like Sucden's block; root cause unclear
    # (volume-triggered server/CDN behavior is the leading guess - this
    # run came after ~5,000+ requests to this same site earlier the same
    # session - but not confirmed). A run that hit this silently wrote
    # the SAME 20 real notes 127 times over before anyone noticed - see
    # modules/ingest/fxResearch/README.md for the cleanup. Guard against
    # it ever happening silently again: abort hard the moment any page
    # beyond the first returns an identical first-card URL to page 1's.
    firstCardUrl = cards[0]["url"] if cards else None
    seenUrls: set[str] = set()

    all_cards: list[dict] = []
    for page in range(1, total_pages + 1):
        if page > 1:
            cards, _ = fetchListingPage(page)
        if not cards:
            print(f"[{now_hms()}] page {page}: no cards, stopping")
            break
        if page > 1 and firstCardUrl and cards[0]["url"] == firstCardUrl:
            sys.exit(f"[{now_hms()}] page {page} returned the SAME first card as page 1 "
                      f"({firstCardUrl}) - pagination is stuck server-side, not advancing. "
                      f"Aborting rather than silently writing duplicate data (see scrape_mufg.py's "
                      f"comment on this exact failure mode). Try again later.")
        fresh = [c for c in cards if c["url"] not in seenUrls]
        for c in fresh:
            seenUrls.add(c["url"])
        all_cards.extend(fresh)
        oldest = min((parseDate(c["dateText"]) for c in cards if c["dateText"]), default=None)
        print(f"[{now_hms()}] page {page}/{total_pages}: {len(cards)} cards ({len(fresh)} new), oldest={oldest}")
        if since and oldest and oldest < since:
            print(f"[{now_hms()}] oldest card on this page predates --since {args.since}, stopping")
            break

    print(f"[{now_hms()}] {len(all_cards)} note(s) listed, fetching bodies + scoring ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, card in enumerate(all_cards, 1):
            try:
                dt = parseDate(card["dateText"])
            except ValueError:
                print(f"[{now_hms()}]  skip (bad date {card['dateText']!r}): {card['url']}")
                continue
            if since and dt < since:
                continue
            try:
                body, articleAuthor = fetchArticleBody(card["url"])
            except Exception as e:  # noqa: BLE001 - keep crawling past one bad page
                print(f"[{now_hms()}]  skip (fetch failed: {e}): {card['url']}")
                continue

            noteId = common.noteIdOf(card["url"])
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            author = common.cleanField(articleAuthor or card["author"])
            title = common.cleanField(f"{card['category']}: {card['subtitle']}" if card["subtitle"] else card["category"])
            category = common.cleanField(re.sub(r"\s+", "", card["category"]) or "FX")
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "MUFG", str(noteId), category, title, author,
                                card["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "MUFG", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(all_cards):
                print(f"[{now_hms()}] {i}/{len(all_cards)} notes fetched ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
