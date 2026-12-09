#!/usr/bin/env python3
"""
scrape_investec.py - pull Investec's "Monthly FX review" series out of
its content hub (listing searched via https://www.investec.com/en_gb/
content-hub-search-results.html?q=FX+Monthly, no login required) and
write the same two staging CSVs to_kdb.py expects as every other
source here.

That search page itself is pure client-side JS (no server-rendered
results at all) - the real backend, found by reading the page's own
inline `elasticSearchParams` script block plus the shared
`window.elasticSearchService` it's handed to (neither is guesswork;
both are read verbatim off the live page/its clientlibs): a POST to
`https://dev-secure-elk.investec.com/prod/es/dotcom/_search/template
?mode=desktop` with `{"id": "dotcom-contenthub", "params": {...,
"query_string": "FX Monthly", "size": 50, ...}}`. Filtering on the
RESPONSE's own `tags` field for `content-hub-tags/newsletter/fx-
monthly-update` (not title text) is what this scraper actually keys
on - confirmed necessary: several real editions have headlines with no
"FX" or "Monthly" in them at all (e.g. "Where next for the USD",
"Brace for impact: US policy continues to move FX markets"), so a
title-text filter alone would silently miss them, while this tag
doesn't. `size=50` against a confirmed `total` of 30 means one request
already returns every match - no real pagination needed at this scale,
though the code still pages via `from` in case the archive grows past
that.

IMPORTANT, per explicit instruction when this scraper was requested:
`to_kdb.py`'s default merge-with-existing-dates behavor (see its own
docstring) is what makes this - and every scraper here - safe to run
without overwriting anything already in the HDB; nothing in this file
does its own destructive write.

`robots.txt` explicitly `Disallow: /*.pdf$` site-wide for every user-
agent - a real, general crawling restriction, unlike the WAF/TLS
issues this module has otherwise treated as fair game to engineer
around. Each edition DOES link a PDF (a "Monthly FX market report...
PDF" download button on the page), but this scraper never requests
it: the article's own HTML page (ends in `.html`, not blocked) already
carries the full text inline, confirmed clean and complete - the PDF
link is a courtesy copy, not fetched here, specifically so this stays
inside what robots.txt actually allows.

Each article page carries a single clean `<script type="application/
ld+json">` block (`@type: "Article"`) with machine-readable `headline`,
`author` (name + jobTitle, sometimes more than one), and
`datePublished` (full ISO8601, not just a date) - used directly rather
than scraping the DOM for any of those three fields. The real prose
body, though, needs real DOM cleanup first: `<main>` also holds the
site's topic tab bar, a "More insight from Investec" recirculation
block, a contact-us form, a "browse other articles" search box, and
the full site footer (confirmed: literally a `<footer>` tag nested
inside `<main>`) - all decomposed before extracting text.

Usage:
  python scrape_investec.py --out-notes notes.csv --out-sentiment sentiment.csv
  python scrape_investec.py --max-items 3              # smoke test
  python scrape_investec.py --since 2025-01-01
"""

from __future__ import annotations

import argparse
import json
import sys
from datetime import datetime
from pathlib import Path

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.investec.com"
SEARCH_URL = "https://dev-secure-elk.investec.com/prod/es/dotcom/_search/template?mode=desktop"
TAG_FILTER = "content-hub-tags/newsletter/fx-monthly-update"
PAGE_SIZE = 50

_SEARCH_PARAMS_BASE = {
    "sortby": "", "sortorder": "", "size": PAGE_SIZE,
    "localefilter": "en_gb", "sitesourcefilter": "", "pagetypefilter": "",
    "contenttypefilter": "", "tagsfilter": [], "tagsandfilter": [],
    "datecreated.min": "", "datecreated.max": "",
    "includepath": ["/content/dotcom/en_gb/focus"],
    "excludetags": [], "contenthubpath": "/content/dotcom/en_gb/focus",
    "tagsort": None, "excludedocs": [], "excludepages": [],
    "returnedfields": ["_id", "pageurl", "title", "toplines", "tags", "imageurl", "content"],
    "sourcefields": [], "getsuggest": True, "gethighlight": True, "getaggregations": True,
    "pinarticlefilter": [""], "editorspickfilter": [""], "pinseriesfilter": False,
    "query_string": "FX Monthly",
}

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def toPublicUrl(pageurl: str) -> str:
    return BASE + pageurl.replace("/content/dotcom", "", 1)


def fetchEditionList() -> list[str]:
    urls, frm = [], 0
    while True:
        params = dict(_SEARCH_PARAMS_BASE, **{"from": frm})
        body = {"id": "dotcom-contenthub", "params": params}
        data = common.postJson(SEARCH_URL, body).json()
        hits = data.get("hits", {}).get("hits", [])
        if not hits:
            break
        for h in hits:
            tags = h.get("fields", {}).get("tags", [])
            if TAG_FILTER not in tags:
                continue
            pageurls = h.get("fields", {}).get("pageurl")
            if not pageurls:
                continue
            urls.append(toPublicUrl(pageurls[0]))
        total = data.get("hits", {}).get("total", {}).get("value", len(hits))
        frm += len(hits)
        if frm >= total:
            break
    return sorted(set(urls))


def fetchArticle(url: str) -> tuple[str, str, datetime | None, str]:
    """Returns (title, author, publishedDate, bodyText)."""
    html = common.get(url).text
    soup = BeautifulSoup(html, "lxml")

    title, author, dt = "", "", None
    ld = soup.find("script", attrs={"type": "application/ld+json"})
    if ld and ld.string:
        try:
            data = json.loads(ld.string)
        except json.JSONDecodeError:
            data = {}
        title = data.get("headline", "")
        authors = data.get("author") or []
        if isinstance(authors, dict):
            authors = [authors]
        author = ", ".join(f"{a.get('name', '')}, {a.get('jobTitle', '')}".strip(", ")
                            for a in authors if a.get("name"))
        pub = data.get("datePublished")
        if pub:
            try:
                dt = datetime.strptime(pub.replace("Z", "+0000"), "%Y-%m-%dT%H:%M:%S%z").replace(tzinfo=None)
            except ValueError:
                dt = None

    main = soup.find("main") or soup
    footer = main.find("footer")
    if footer:
        footer.decompose()
    for tag in main.find_all("nav"):
        tag.decompose()
    for cls in ("content-hub-article-listing", "contact", "content-hub-search-box__background", "tabs-horizontal"):
        for tag in main.select(f"div.{cls}"):
            tag.decompose()
    body = main.get_text(" ", strip=True)
    return title, author, dt, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="investec_notes.csv")
    p.add_argument("--out-sentiment", default="investec_sentiment.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on editions processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip editions before this date")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    print(f"[{now_hms()}] searching content hub for {TAG_FILTER!r} ...")
    urls = fetchEditionList()
    print(f"[{now_hms()}] {len(urls)} edition(s) found")

    if args.max_items is not None:
        urls = urls[: args.max_items]

    notesWritten = sentWritten = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, url in enumerate(urls, 1):
            try:
                title, author, dt, body = fetchArticle(url)
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}]  skip (fetch failed: {ex}): {url}")
                continue
            if dt is None or not body.strip():
                print(f"[{now_hms()}]  skip (no date or empty body): {url}")
                continue
            if since and dt < since:
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or "Monthly FX review")
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Investec", str(noteId), "MonthlyFXReview", title,
                                author, url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Investec", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(urls)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}")


if __name__ == "__main__":
    main()
