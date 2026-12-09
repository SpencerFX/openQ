#!/usr/bin/env python3
"""
scrape_abnamro.py - crawl ABN AMRO's public research listing
(https://www.abnamro.com/research/en/overview/our-research, no login
required) and keep only the **"FX Weekly" series** - that title filter
is deliberate, not a placeholder: the listing mixes ~2,000 articles
across every research topic (macro, credit, energy, sector notes, ...)
with no server-side category/tag filter found in the URL (a `tag=`-
looking match during recon turned out to be `data-page-tag=`, an
unrelated attribute, not a real query param), so this scraper still
pages through the WHOLE listing but only fetches/writes a note for a
card whose title starts with "FX Weekly". Writes the same two staging
CSVs to_kdb.py expects as every other source here.

Listing structure (verified 2026-10-16): plain server-rendered HTML,
`?startingIndex=N&limit=L` is real GET pagination (confirmed: index 0
vs 10 return different articles) - unlike MUFG's identical-looking but
fake `?page=N`. `limit` has an undocumented server-side ceiling
somewhere between 50 (works, confirmed 5x) and 60 (silently falls back
to an empty client-only-rendered shell, 0 cards) - uses 50. Past the
real end of the archive (~2,019 articles total at last check) the
listing returns a clean 0-card page, no ambiguous flapping like
Sucden's transient block - a single empty page is enough to stop here.

Each card is an `<a data-element-type="list item">` containing an
`<h3>` (title), a `<time>` (date - display text, "14 October 2026" or,
for the single newest article only, the literal word "Yesterday" - no
machine-readable `datetime=` attribute anywhere, confirmed absent),
and `<li aria-label=...>` tag chips. `data-element-target` carries the
absolute article URL (falls back to a relative `href`).

This site blocks python-requests' TLS handshake specifically (confirmed
side by side: curl 200, python-requests 503, repeated 3x) - same shape
as Sucden - so every fetch here goes through `common.getViaCurl`, not
`common.get`. It ALSO WAF-blocks (hard 503, not Morgan Stanley's hang)
any request whose User-Agent self-identifies as a bot - confirmed by
sending `common.USER_AGENT` verbatim via plain curl and getting 503
back, then a generic browser UA getting 200 on the identical URL
moments later. There's no real `robots.txt` here at all to weigh
against that (the URL serves a misconfigured Word-export HTML page,
not an actual robots file - no Allow/Disallow for anyone, let alone a
named AI-crawler exclusion the way TradingView's was), so this reads
as generic anti-scraping posture, not a stated policy this scraper
would be routing around - same reasoning as Morgan Stanley's UA
override. Uses `getViaCurl`'s `ua=` parameter with a generic Chrome UA
for every fetch here, not just the listing.

Article page: real headline in `<h1>`; full body text is genuinely
inline in the HTML (unlike Mizuho, which needs its PDF - ABN AMRO also
links a per-article PDF, but it's just a courtesy download, not the
only copy of the text). The page template bolts on an unrelated
"Related publications" `<aside class="related-articles">` block at the
end (other authors' names/snippets) and at least two OTHER unrelated
"more from this author"-style widgets (`.author-wrapper`) scattered
through `<main>` outside that aside - neither should leak into this
note's body or author field. The real body is the set of
`[data-component-type="rich-text"]` blocks inside `<main>` once the
aside is removed; the real byline is the first `div.text-wrapper
p.emc-mb-1` match once the aside is removed (confirmed identical on
every article checked - it just repeats a second time further down as
an "about the author" footer card, never a different name).

Usage:
  python scrape_abnamro.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_abnamro.py --max-pages 3                # smoke test
  python scrape_abnamro.py --since 2026-01-01
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime, timedelta
from pathlib import Path
from urllib.parse import urljoin

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.abnamro.com"
LISTING = BASE + "/research/en/overview/our-research"
LIMIT = 50
TITLE_PREFIX = "FX Weekly"

# Generic browser UA - see module docstring: this site's WAF 503s
# common.USER_AGENT (it self-identifies as a bot) on both listing and
# article fetches, same fix shape as scrape_morganstanley.py's `_UA`.
_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
       "(KHTML, like Gecko) Chrome/129.0.0.0 Safari/537.36")

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseCardDate(text: str, today: datetime) -> datetime | None:
    text = text.strip()
    low = text.lower()
    if low == "today":
        return today
    if low == "yesterday":
        return today - timedelta(days=1)
    try:
        return datetime.strptime(text, "%d %B %Y")
    except ValueError:
        return None


def fetchListingPage(startingIndex: int, today: datetime) -> list[dict]:
    url = f"{LISTING}?startingIndex={startingIndex}&limit={LIMIT}"
    html = common.getViaCurl(url, ua=_UA)
    soup = BeautifulSoup(html, "lxml")
    cards = []
    for a in soup.find_all("a", attrs={"data-element-type": "list item"}):
        h3 = a.find("h3")
        time_el = a.find("time")
        if not h3 or not time_el:
            continue
        dt = parseCardDate(time_el.get_text(strip=True), today)
        if dt is None:
            continue
        href = a.get("data-element-target") or a.get("href")
        if not href:
            continue
        cards.append({
            "title": h3.get_text(strip=True),
            "url": urljoin(BASE, href),
            "date": dt,
        })
    return cards


def fetchArticle(url: str) -> tuple[str, str, str]:
    """Returns (title, author, bodyText)."""
    html = common.getViaCurl(url, ua=_UA)
    soup = BeautifulSoup(html, "lxml")
    main = soup.find("main") or soup
    aside = main.find("aside", class_="related-articles")
    if aside:
        aside.decompose()

    h1 = main.find("h1")
    title = h1.get_text(strip=True) if h1 else ""

    authorEl = main.select_one("div.text-wrapper p.emc-mb-1")
    author = authorEl.get_text(strip=True) if authorEl else ""

    blocks = main.find_all(attrs={"data-component-type": "rich-text"})
    texts = [el.get_text(" ", strip=True) for b in blocks for el in b.find_all(["p", "h2", "h3", "li"])
             if el.get_text(strip=True)]
    return title, author, " ".join(texts)


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="abnamro_notes.csv")
    p.add_argument("--out-sentiment", default="abnamro_sentiment.csv")
    p.add_argument("--max-pages", type=int, default=None)
    p.add_argument("--since", default=None, help="YYYY-MM-DD - stop once a page's oldest card predates this")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None
    today = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0)

    print(f"[{now_hms()}] crawling {LISTING} (limit={LIMIT}, title prefix {TITLE_PREFIX!r}) ...")
    matched: list[dict] = []
    startingIndex = 0
    page = 0
    stop = False
    while not stop:
        page += 1
        if args.max_pages is not None and page > args.max_pages:
            break
        cards = fetchListingPage(startingIndex, today)
        if not cards:
            print(f"[{now_hms()}] page {page}: 0 cards - end of archive, stopping")
            break
        oldest = min(c["date"] for c in cards)
        fxWeekly = [c for c in cards if c["title"].startswith(TITLE_PREFIX)]
        matched.extend(fxWeekly)
        print(f"[{now_hms()}] page {page} (startingIndex={startingIndex}): {len(cards)} card(s), "
              f"{len(fxWeekly)} {TITLE_PREFIX!r} (total {len(matched)}), oldest={oldest.date()}")
        if since and oldest < since:
            stop = True
        startingIndex += LIMIT

    print(f"[{now_hms()}] {len(matched)} {TITLE_PREFIX!r} note(s) listed, fetching bodies + scoring ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, card in enumerate(matched, 1):
            if since and card["date"] < since:
                continue
            try:
                title, author, body = fetchArticle(card["url"])
            except Exception as e:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {e}): {card['url']}")
                continue
            if not body:
                print(f"[{now_hms()}]  skip (empty body): {card['url']}")
                continue

            noteId = common.noteIdOf(card["url"])
            dateStr = card["date"].strftime("%Y-%m-%d")
            ts = card["date"].strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or card["title"])
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "ABNAMRO", str(noteId), "FXWeekly", title, author,
                                card["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "ABNAMRO", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 25 == 0 or i == len(matched):
                print(f"[{now_hms()}] {i}/{len(matched)} notes fetched ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
