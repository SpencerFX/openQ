#!/usr/bin/env python3
"""
scrape_bnpparibas.py - pull BNP Paribas Wealth Management's monthly
"Currencies Focus" note (https://wealthmanagement.bnpparibas/en/
insights/market-strategy/currencies-focus-<month>-<year>.html) and
score each edition's per-currency sentiment, same as every other
source here. One note per month, each discussing 6-8 currencies/pairs
in real depth with explicit numeric 3m/12m targets.

Editions come from the site's own sitemap
(https://wealthmanagement.bnpparibas/en.sitemap.xml, named in
robots.txt - `Allow: /` for every user-agent, no AI-crawler exclusion
of any kind) rather than generating every `<month>-<year>` slug and
probing for 404s: the series has genuine gaps (no August 2025 or
August 2026 edition - confirmed via the sitemap, not an assumption),
so guessing slugs would mean treating a missing month as a scrape
failure instead of what it actually is. The sitemap is the one source
of truth for which editions exist at all.

No blocking of any kind found here - plain `common.get()` (python-
requests, the default `USER_AGENT` included) works fine for both the
sitemap and every article page, unlike Sucden/Morgan Stanley/ABN AMRO.

Each page is plain server-rendered HTML, no JS needed: title in `<h1>`
("Currencies Focus December 2025"), byline in the first non-empty
`div.summary` (a second, always-empty `div.summary` also exists on the
page - take the first match). Byline isn't one fixed person to hardcode
- "Guy Ertz, Deputy Global CIO, ..." through late 2025/early 2026, then
"Gurminder Singh, Investment Strategist, Forex" by mid-2026 (an
apparent author handoff) - read fresh from each page either way. No
published-date metadata anywhere on the page, so
every note is dated to the 1st of its edition month - same convention
`scrape_mizuho.py` uses for its own monthly series. Full body text is
inline in `<main>` with no recirculation/"related articles" cruft to
strip (unlike ABN AMRO) - a small "Contact us / Find a Relationship
Manager" footer snippet is the only trailing boilerplate, left in since
it's harmless to the lexicon scorer. A per-edition PDF is also linked
("DOWNLOAD FULL DOCUMENT") but is just a courtesy copy, not the only
source of the text.

Usage:
  python scrape_bnpparibas.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_bnpparibas.py --max-items 3              # smoke test
  python scrape_bnpparibas.py --since 2025-01-01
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

BASE = "https://wealthmanagement.bnpparibas"
SITEMAP = BASE + "/en.sitemap.xml"
SLUG_RE = re.compile(r"currencies-focus-([a-z]+)-(\d{4})\.html")


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def fetchEditionList() -> list[dict]:
    html = common.get(SITEMAP).text
    editions = []
    for m in re.finditer(r"<loc>([^<]*currencies-focus-[a-z]+-\d{4}\.html)</loc>", html):
        url = m.group(1)
        slug = SLUG_RE.search(url)
        if not slug:
            continue
        try:
            dt = datetime.strptime(f"{slug.group(1)} {slug.group(2)}", "%B %Y")
        except ValueError:
            continue
        editions.append({"url": url, "date": dt})
    editions.sort(key=lambda e: e["date"], reverse=True)
    return editions


def fetchArticle(url: str) -> tuple[str, str, str]:
    """Returns (title, author, bodyText)."""
    html = common.get(url).text
    soup = BeautifulSoup(html, "lxml")
    h1 = soup.find("h1")
    title = h1.get_text(strip=True) if h1 else ""
    author = ""
    for el in soup.select("div.summary"):
        txt = el.get_text(strip=True)
        if txt:
            author = txt
            break
    main = soup.find("main") or soup
    body = main.get_text(" ", strip=True)
    return title, author, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="bnpparibas_notes.csv")
    p.add_argument("--out-sentiment", default="bnpparibas_sentiment.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on editions processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip editions before this date")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] reading {SITEMAP} ...")
    editions = fetchEditionList()
    print(f"[{now_hms()}] {len(editions)} edition(s) found "
          f"({editions[-1]['date'].strftime('%b %Y')} - {editions[0]['date'].strftime('%b %Y')})")
    if since:
        editions = [e for e in editions if e["date"] >= since]
    if args.max_items is not None:
        editions = editions[: args.max_items]

    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(["date", "timestamp", "source", "noteId", "category", "title",
                            "author", "url", "wordCount"]) + "\n")
        fs.write("|".join(["date", "timestamp", "source", "noteId", "currency", "direction",
                            "momentum", "volatility", "confidence", "mentionCount", "snippet"]) + "\n")

        for i, e in enumerate(editions, 1):
            try:
                title, author, body = fetchArticle(e["url"])
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {ex}): {e['url']}")
                continue
            if not body:
                print(f"[{now_hms()}]  skip (empty body): {e['url']}")
                continue

            noteId = common.noteIdOf(e["url"])
            dateStr = e["date"].strftime("%Y-%m-%d")
            ts = e["date"].strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or e["date"].strftime("Currencies Focus %B %Y"))
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "BNPParibas", str(noteId), "CurrenciesFocus", title,
                                author, e["url"], str(wordCount)]) + "\n")
            notesWritten += 1

            scored = common.scoreBody(body)
            for ccy, s in scored.items():
                fs.write("|".join([dateStr, ts, "BNPParibas", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(editions)} {e['date'].strftime('%b %Y')}: "
                  f"{wordCount} words, {len(scored)} currency/pair row(s)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
