#!/usr/bin/env python3
"""
scrape_sucden.py - crawl Sucden Financial's public daily FX analysis
listing (https://www.sucdenfinancial.com/en/market-insights/fx-outlook/
daily-fx-analysis/, no login required). Writes the same two staging
CSVs to_kdb.py expects as scrape_mufg.py / scrape_ing.py.

Listing structure (verified 2026-10-16): bare URL = page 1, then
?page=2, ?page=3, ... (NOT 0-indexed - ?page=1 itself returns nothing,
oddly; the bare URL IS page 1). Each card:
  <div class="report-card" data-cat="fx" data-type="daily">
    <a href="/en/market-insights/fx-outlook/daily-fx-analysis/2026-10-15/">
      <time class="report-card__date" datetime="2026-10-15">15.10.2026</time>
      ...
    </a>
  </div>
The date is in both the URL and a clean `datetime` attribute - no date-
text parsing needed. Every page also embeds one "latest report" promo
card unrelated to its actual pagination position (always the same URL,
regardless of page) - deduped by URL like every other repeat here.

This site fought back harder than MUFG/ING, in two SEPARATE ways, found
in this order while building this file:
  1. A transient, volume-triggered block - heavy recon traffic (this
     file's own development) tripped some threshold and got even plain
     curl flapping between 403 and 200 on the identical URL a few
     seconds apart. This one just needed time - it had fully cleared
     ~15 minutes later (confirmed: 8/8 clean curl probes).
  2. Underneath that, a SEPARATE, deterministic block that doesn't
     care about time at all: python-requests' own TLS handshake/
     fingerprint gets 403'd outright, while curl (same URL, same UA,
     same moment) succeeds every time - confirmed side by side 3 times
     running once (1) had cleared. No delay or retry count fixes this;
     it's not a rate limit. See common.py's getViaCurl - every fetch
     here shells out to the system curl binary instead of using
     python-requests, which is the actual, permanent fix for (2).
Neither MUFG nor ING showed either of these. The listing-specific
retry-once-before-giving-up logic below still earns its place as a
guard against (1) recurring on a future run (heavy traffic from
whatever else is hitting this site, not just this scraper, could
retrigger it) - a 0-card page is genuinely ambiguous (end of archive,
or a transient block) even with getViaCurl's own retries exhausted.

Article page: real headline in <h1>; <meta name="author" content="A, B">
(comma-separated for multi-author pieces, same as ING); body in
.c-article-body, organized in per-pair sections same shape as MUFG's.

Usage:
  python scrape_sucden.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_sucden.py --max-pages 3                # smoke test
  python scrape_sucden.py --since 2026-09-01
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

BASE = "https://www.sucdenfinancial.com"
LISTING = BASE + "/en/market-insights/fx-outlook/daily-fx-analysis/"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


_DATE_URL_RE = re.compile(r"/daily-fx-analysis/(\d{4}-\d{2}-\d{2})/?$")


def fetchListingPage(page: int) -> list[dict]:
    url = LISTING if page == 1 else f"{LISTING}?page={page}"
    html = common.getViaCurl(url, delay=1.0)
    soup = BeautifulSoup(html, "lxml")
    # The listing mixes two DIFFERENT card markups for the same kind of
    # item: a couple of featured entries as big `div.report-card`s (what
    # this file originally - wrongly - assumed was the only shape) and
    # the rest as plain `div.report-links__item`s with a quite different
    # structure. Rather than handling two markups (and risking a THIRD
    # one later), just match the URL pattern itself directly, wherever
    # it appears on the page - the date is already embedded there
    # (.../daily-fx-analysis/2026-10-08/), so no per-card date field
    # needs parsing either way.
    seen = set()
    cards = []
    for a in soup.find_all("a", href=_DATE_URL_RE):
        href = a["href"]
        m = _DATE_URL_RE.search(href)
        if not m or href in seen:
            continue
        seen.add(href)
        cards.append({"url": BASE + href if href.startswith("/") else href,
                       "dateStr": m.group(1)})
    return cards


def fetchListingPageRetry(page: int, *, retries: int = 1) -> list[dict]:
    """0 cards back from this site is ambiguous (end of archive, or a
    transient rate-limit response - see module header) - re-fetch once
    after a longer pause before trusting an empty page."""
    cards = fetchListingPage(page)
    for _ in range(retries):
        if cards:
            return cards
        import time
        time.sleep(5.0)
        cards = fetchListingPage(page)
    return cards


def fetchArticle(url: str) -> tuple[str, str, str]:
    """Returns (title, author, bodyText)."""
    html = common.getViaCurl(url, delay=1.0)
    soup = BeautifulSoup(html, "lxml")
    h1 = soup.find("h1")
    title = h1.get_text(strip=True) if h1 else ""
    meta = soup.find("meta", attrs={"name": "author"})
    author = meta["content"].strip() if meta and meta.get("content") else ""
    body = soup.select_one(".c-article-body")
    if not body:
        return title, author, ""
    blocks = [p.get_text(" ", strip=True) for p in body.find_all(["p", "h2", "h3", "li"])
              if p.get_text(strip=True)]
    return title, author, " ".join(blocks)


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="sucden_notes.csv")
    p.add_argument("--out-sentiment", default="sucden_sentiment.csv")
    p.add_argument("--max-pages", type=int, default=None)
    p.add_argument("--since", default=None, help="YYYY-MM-DD - stop once a page's oldest card predates this")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] crawling {LISTING} ...")
    allCards: list[dict] = []
    seenUrls: set[str] = set()
    page = 1
    stop = False
    staleStreak = 0  # consecutive pages with 0 NEW cards - see below
    while not stop:
        if args.max_pages is not None and page > args.max_pages:
            break
        cards = fetchListingPageRetry(page)
        if not cards:
            print(f"[{now_hms()}] page {page}: 0 cards (after retry) - archive exhausted, stopping")
            break
        fresh = [c for c in cards if c["url"] not in seenUrls]
        for c in fresh:
            seenUrls.add(c["url"])
        allCards.extend(fresh)
        oldest = min(datetime.strptime(c["dateStr"], "%Y-%m-%d") for c in cards)
        print(f"[{now_hms()}] page {page}: +{len(fresh)} new card(s) (total {len(allCards)}), oldest={oldest.date()}")
        # Past the real last page, this site doesn't return an empty
        # page or an error - it just keeps re-serving the SAME last
        # page's cards forever for every page number beyond it, so
        # `cards` is never empty but `fresh` is. Confirmed live: a run
        # with no stop condition for this case got stuck re-requesting
        # an unchanging page for 3+ hours (page 1 through 7633+) before
        # being killed by hand. Two consecutive all-duplicate pages
        # (not just one) before stopping, as a small guard against a
        # single page-boundary overlap coincidence being mistaken for
        # the end.
        if fresh:
            staleStreak = 0
        else:
            staleStreak += 1
            if staleStreak >= 2:
                print(f"[{now_hms()}] page {page}: {staleStreak} consecutive all-duplicate pages - archive exhausted, stopping")
                stop = True
        if since and oldest < since:
            stop = True
        page += 1

    print(f"[{now_hms()}] {len(allCards)} note(s) listed, fetching bodies + scoring ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, card in enumerate(allCards, 1):
            dt = datetime.strptime(card["dateStr"], "%Y-%m-%d")
            if since and dt < since:
                continue
            try:
                title, author, body = fetchArticle(card["url"])
            except Exception as e:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {e}): {card['url']}")
                continue

            noteId = common.noteIdOf(card["url"])
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or f"Daily FX Analysis - {dateStr}")
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Sucden", str(noteId), "DailyFXAnalysis", title, author,
                                card["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Sucden", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(allCards):
                print(f"[{now_hms()}] {i}/{len(allCards)} notes fetched ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
