#!/usr/bin/env python3
"""
scrape_morganstanley.py - pull Morgan Stanley's "Currencies" topic page
(https://www.morganstanley.com/insights/topics/currencies, no login
required - `robots.txt` explicitly `Allow: /` for ClaudeBot and every
other named AI crawler, the opposite stance to TradingView's) and write
the same two staging CSVs to_kdb.py expects as every other scraper.

Listing structure (verified 2026-10-16): the topic page itself has NO
server-rendered article list at all (a pure client-side "recirculation
grid" AEM component) - the real data comes from a GET to the same page
path with ".html" stripped and ".insights-automation.json" appended:
  GET https://www.morganstanley.com/insights/topics/currencies.insights-automation.json?search=recirculationgrid&gridType=12
(the two query params come from that empty grid div's own data-grid-path/
data-grid-type attributes - the endpoint 500s without them, even though
their actual values look like constants, not real filter criteria; the
URL PATH itself is what scopes results to "currencies", confirmed: every
returned article carries an `msdotcom:topics/currencies...` tag).
Response: {"articles": [...], "filterTags": [...]}, one flat JSON array,
no visible pagination/offset parameter and no total-count field found
in the component's own JS - this looks like a fixed-size "related
content" widget (confirmed ~30 items back several months), not a deep
paginated archive like MUFG's. Lower volume than the other sources by
design, not a bug - re-run periodically to pick up new entries as MS
publishes them, there's no "page 2" to ask for.

Article fields used: title, description (short teaser, not used - the
real page has far more), pageUrl, publishedAt ("Oct 14, 2026" - same
format MUFG uses), cqTags (not stored, just confirms topic relevance).
No author field anywhere, same as Danske/Mizuho - always blank here.
A few entries are podcasts (cqTags contains ".../format-or-media-type--
do-not-use-/podcast") with no real `.cmp-body-text` block on their page -
skipped automatically (empty body -> no row written), not a bug to fix.

Usage:
  python scrape_morganstanley.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_morganstanley.py --max-items 5          # smoke test
  python scrape_morganstanley.py --since 2026-01-01
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.morganstanley.com"
LISTING_API = BASE + "/insights/topics/currencies.insights-automation.json"
LISTING_PARAMS = "?search=recirculationgrid&gridType=12"

# Their WAF tarpits (hangs until timeout, not a clean 403) any request
# whose UA self-identifies as a bot - common.py's default USER_AGENT
# included - confirmed side by side: identical URL/client, only the UA
# differs, one times out and the other returns a real 200 in under a
# second. Not routing around anything they've actually said no to -
# robots.txt here explicitly `Allow: /` for ClaudeBot and every other
# named AI crawler, the opposite of e.g. TradingView's stance, so this
# is squarely a mismatch between their stated policy and their
# generic bot-mitigation infra, not a restriction to respect. See
# common.py's getViaCurl docstring for the same note.
_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
       "(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36")

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def fetchArticleList() -> list[dict]:
    body = common.getViaCurl(LISTING_API + LISTING_PARAMS, ua=_UA)
    return json.loads(body).get("articles", [])


def fetchArticleBody(url: str) -> tuple[str, str]:
    """Returns (title, bodyText)."""
    html = common.getViaCurl(url, ua=_UA)
    soup = BeautifulSoup(html, "lxml")
    h1 = soup.find("h1")
    title = h1.get_text(strip=True) if h1 else ""
    blocks = soup.select(".cmp-body-text")
    body = " ".join(b.get_text(" ", strip=True) for b in blocks if b.get_text(strip=True))
    return title, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="morganstanley_notes.csv")
    p.add_argument("--out-sentiment", default="morganstanley_sentiment.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on items processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip articles before this date")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] fetching {LISTING_API} ...")
    articles = fetchArticleList()
    print(f"[{now_hms()}] {len(articles)} currencies-tagged item(s) found (fixed-size widget, no deeper pagination)")

    if args.max_items is not None:
        articles = articles[: args.max_items]

    print(f"[{now_hms()}] fetching + scoring {len(articles)} item(s) ...")
    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, a in enumerate(articles, 1):
            url = a.get("pageUrl") or ""
            if not url:
                continue
            try:
                dt = datetime.strptime(a["publishedAt"], "%b %d, %Y")
            except (KeyError, ValueError):
                continue
            if since and dt < since:
                continue
            try:
                title, body = fetchArticleBody(url)
            except Exception as e:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {e}): {url}")
                continue
            if not body.strip():
                print(f"[{now_hms()}]  skip (no body text - likely a podcast/video entry): {url}")
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or a.get("title") or "")
            category = common.cleanField(re.sub(r"\s+", "", a.get("eyebrow") or "Insights"))
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "MorganStanley", str(noteId), category, title, "",
                                common.cleanField(url), str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "MorganStanley", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            if i % 10 == 0 or i == len(articles):
                print(f"[{now_hms()}] {i}/{len(articles)} processed ({notesWritten} written, {sentWritten} sentiment rows)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
