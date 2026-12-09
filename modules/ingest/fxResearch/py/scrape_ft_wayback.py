#!/usr/bin/env python3
"""
scrape_ft_wayback.py - discover archived Financial Times FX/macro
articles via the Internet Archive's CDX index and write the same two
staging CSVs to_kdb.py expects as every other source in this module.
Built from the pasted FT research script, but adapted around TWO
structural realities confirmed directly against the live CDX/Wayback
APIs that make FT meaningfully harder than scrape_reuters_wayback.py/
scrape_bloomberg_wayback.py, not just a copy-paste of either:

1. FT ARTICLE URLS CARRY NO DATE AND NO READABLE SLUG AT ALL - every
   real article lives under www.ft.com/content/<uuid>, e.g.
   ".../content/001d8064-d4b0-11e0-a7ac-00144feab49a". Unlike Reuters'
   topic paths or Bloomberg's dated-slug paths, there is nothing in the
   URL text a keyword filter or a date-range query can use:
     - Confirmed directly: CDX `from`/`to` date-range filtering on this
       prefix 503s/times out even for a single DAY window with a tiny
       limit - the url carries no date correlation, so the archive's
       collapse/date index can't narrow anything, it just has to scan.
     - Confirmed directly: dropping `collapse=urlkey` AND the date
       range makes the SAME query fast (15s for 20k rows) - CDX can
       serve a big flat page of this prefix quickly, just not a
       date-filtered or collapsed one. So discovery here is a flat,
       uncollapsed, resumeKey-paginated walk of the whole /content/
       prefix (discoverPage()), NOT a per-year/per-topic scoped query
       the way the other two sources use - there's no narrower prefix
       to scope to, and no date control: a given run's time coverage is
       whatever this walk happens to surface, not a chosen --start/--end
       window (this module's own --pages knob controls how much of the
       prefix to walk, not which dates).
     - Keyword filtering is therefore done on FETCHED article text
       (title/description/body), not the URL, unlike Reuters/Bloomberg -
       see keywordRe() applied in main() after extract(), not before.
2. FT'S WAYBACK CAPTURES ARE INCONSISTENTLY PAYWALLED/BLOCKED, AND NOT
   MONOTONICALLY BY AGE - confirmed directly on ONE real article's own
   11 captures spanning 2018-2023: its 2019-09-18 capture has the full
   ~5,300-char body and a real byline; capture after capture of the
   SAME url from 2021 onward instead shows FT's own "Subscribe to read"
   gate page (zero metadata, zero body); several 2025/2026 captures of
   OTHER articles show Cloudflare's "Client Challenge" bot-check page
   instead (archive.org's own crawler getting blocked at the edge, not
   FT's paywall at all) - also zero usable content. Unlike Bloomberg's
   "paywall still leaks the lead paragraph" behaviour, an FT paywall/
   challenge hit here leaks NOTHING - no title, no description, no
   author, nothing to score. So unlike the other two scrapers (which
   each just take ONE capture - the latest - per URL), this one tries
   EVERY capture CDX already returned for that URL, OLDEST FIRST (an
   earlier capture is empirically more likely to predate whichever
   paywall/bot-wall tightening blocked a later one), stopping at the
   first one that yields real content - see chooseCaptureOrder() /
   the retry loop in main(). This costs more fetches per URL than
   Reuters/Bloomberg's one-shot approach, by design.

Author extraction: FT's archived pages carry no author meta tag at all
(confirmed directly - every `author`-ish meta name/property checked
came back empty even on a full, unpaywalled capture). Its real
convention instead is a one-line byline AS THE FIRST PARAGRAPH of the
body itself ("Ed Crooks in New York", "Jane Doe and Sujeet Indap in New
York" - confirmed directly) - _BYLINE_RE recognises that shape only
(name[s] + " in " + a place), stripping it out of the body (it's
metadata, not article text, so leaving it in would pollute the first
scored sentence) and using it as `author`. A body whose first line
doesn't match that shape just keeps it as an ordinary opening sentence -
same "drop rather than guess" tolerance every optional field in this
module gets.

Usage:
  python scrape_ft_wayback.py --out-notes ft_notes.csv --out-sentiment ft_sentiment.csv
  python scrape_ft_wayback.py --max-items 5 --pages 1       # smoke test
  python scrape_ft_wayback.py --pages 20                    # bigger discovery walk
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from pathlib import Path
from urllib.parse import urlencode, urlparse

from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

# see scrape_reuters_wayback.py's identical block for why this is here
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

CDX_ENDPOINT = "http://web.archive.org/cdx/search/cdx"
WAYBACK_ROOT = "http://web.archive.org/web"
CONTENT_PREFIX = "www.ft.com/content/"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_DATE_FORMATS = [
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S.%f%z",
    "%Y-%m-%dT%H:%M:%S.%fZ",
    "%Y-%m-%d",
]

# Same word-boundary FX/macro list Bloomberg's own scraper uses - see
# that module's own comment for why substring matching ("euro" inside
# "Europe") was the wrong call. Checked against FETCHED TEXT here, not
# the URL - see module header, point 1.
DEFAULT_KEYWORDS = [
    "forex", "currency", "currencies", "dollar", "euro", "yen", "sterling",
    "pound", "fx", "fed", "federal-reserve", "federal reserve", "ecb",
    "boj", "bank-of-japan", "bank of japan", "bank of england",
    "interest rate", "interest-rate", "inflation", "central bank",
    "central-bank", "yuan", "rmb", "exchange rate", "exchange-rate",
]

# archive.org's own crawler hitting a Cloudflare bot-check, and FT's own
# paywall gate - both leave the page with ONE of these exact <title>
# values and nothing else usable (confirmed directly, see module
# header point 2). Matched case-sensitively against the exact stripped
# title text, not a substring, to avoid ever rejecting a real article
# whose own headline happens to contain one of these words.
_BLOCKED_TITLES = {"Subscribe to read", "Client Challenge", "Just a moment...", "FT.com"}

# A SECOND, title-independent paywall shape confirmed directly: one
# real capture's <title> was the generic "FT.com" (already caught
# above), but another had a seemingly fine custom <title> while its
# "body" (the longest selector match) was actually just FT's
# subscription-tiers boilerplate ("Subscribe to read: <real
# headline>" / per-week price tiers / "Already a subscriber? Sign in
# here") - the real headline leaks into that first line, but there is
# no real article text behind it at all. Checked on the body text
# itself (lowercased substring, not word-boundary - these are fixed
# site strings, not prose that could coincidentally contain them).
_BODY_BLOCK_MARKERS = ("subscribe to read:", "already a subscriber? sign in")


def _isBlockedCapture(title: str, body: str) -> bool:
    if title in _BLOCKED_TITLES:
        return True
    bodyLower = body.lower()
    return any(m in bodyLower for m in _BODY_BLOCK_MARKERS)

# Two confirmed real byline shapes for FT's first-body-line convention
# (see module header) - "<Name[s]> in <City>" tried first (more
# specific), falling back to a BARE name with no city at all
# ("Sujeet Indap", confirmed directly on a different real article) -
# guarded by requiring EVERY word on the line to start with a capital
# (a real opening sentence almost always has at least one lowercase
# function word - "the", "a", "in", "of" - so this is a strong, not
# just convenient, signal that the line is a name list, not prose) plus
# a short max length, not just the word-shape alone.
_BYLINE_WITH_CITY_RE = re.compile(
    r"^([A-Z][A-Za-z.À-ſ'\-]+(?:\s+[A-Z][A-Za-z.À-ſ'\-]+){0,3}"
    r"(?:\s+and\s+[A-Z][A-Za-z.À-ſ'\-]+(?:\s+[A-Z][A-Za-z.À-ſ'\-]+){0,3})?)"
    r"\s+in\s+[A-Z][A-Za-z\s]+$"
)
_BYLINE_NAME_ONLY_RE = re.compile(
    r"^[A-Z][A-Za-z.À-ſ'\-]+(?:\s+(?:and\s+)?[A-Z][A-Za-z.À-ſ'\-]+){0,5}$"
)
_BYLINE_NAME_ONLY_MAX_CHARS = 60


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseDate(value: str | None) -> datetime | None:
    if not value:
        return None
    v = value.strip()
    for fmt in _DATE_FORMATS:
        try:
            return datetime.strptime(v, fmt).replace(tzinfo=None)
        except ValueError:
            continue
    return None


def keywordRe(keywords: list[str]) -> re.Pattern:
    return re.compile(r'\b(' + '|'.join(re.escape(k) for k in keywords) + r')\b', re.IGNORECASE)


def discoverPage(resumeKey: str | None, limit: int, delay: float) -> tuple[list[dict], str | None]:
    """One flat, UNCOLLAPSED, UNFILTERED-BY-DATE page of the /content/
    prefix (see module header point 1 for why neither collapse nor a
    date range is usable here) - returns (records, nextResumeKey),
    nextResumeKey is None once the walk is exhausted. Deliberately no
    per-URL dedup here: a URL this walk happens to re-surface across
    pages just gets re-tried in chooseCaptureOrder()'s own grouping
    step, which is harmless (a real duplicate just collapses there)."""
    params = {
        "url": CONTENT_PREFIX,
        "matchType": "prefix",
        "output": "json",
        "fl": "timestamp,original,statuscode,mimetype",
        "filter": ["statuscode:200", "mimetype:text/html"],
        "limit": limit,
        "showResumeKey": "true",
    }
    if resumeKey:
        params["resumeKey"] = resumeKey
    url = CDX_ENDPOINT + "?" + urlencode(params, doseq=True)
    try:
        payload = common.get(url, delay=delay, timeout=90.0, retries=6).json()
    except Exception as ex:  # noqa: BLE001
        print(f"[{now_hms()}]  CDX page failed: {ex}")
        return [], None

    if not isinstance(payload, list) or len(payload) < 2:
        return [], None

    header = payload[0]
    rows = payload[1:]
    nextKey = None
    # showResumeKey appends an EMPTY row then the resume-key blob as the
    # final two entries when more pages remain - confirmed directly.
    if rows and rows[-1] == []:
        rows = rows[:-1]
    elif len(rows) >= 2 and rows[-2] == []:
        nextKey = rows[-1][0] if rows[-1] else None
        rows = rows[:-2]
    records = []
    for values in rows:
        if not isinstance(values, list) or len(values) != len(header) or not values:
            continue
        record = dict(zip(header, values))
        original = record.get("original", "")
        if urlparse(original).hostname not in {"ft.com", "www.ft.com"}:
            continue
        records.append(record)
    return records, nextKey


def canonicalKey(url: str) -> str:
    """Path-only (query-stripped) - FT's /content/<uuid> carries no
    id-suffix pattern to special-case (the uuid itself IS the whole
    identifier), same shape as Bloomberg's own canonicalKey."""
    p = urlparse(url)
    return f"{p.netloc}{p.path}"


def groupByUrlOldestFirst(records: list[dict]) -> dict[str, list[dict]]:
    """Groups every discovered capture by canonicalKey, each group's own
    captures sorted OLDEST-TIMESTAMP-FIRST - see module header point 2
    for why oldest-first, not latest-only, is this scraper's whole
    extraction strategy."""
    groups: dict[str, list[dict]] = {}
    for r in records:
        u, ts = r.get("original"), r.get("timestamp", "")
        if not u or not ts:
            continue
        groups.setdefault(canonicalKey(u), []).append(r)
    for key in groups:
        groups[key].sort(key=lambda r: r.get("timestamp", ""))
    return groups


def snapshotUrl(record: dict) -> str:
    return f"{WAYBACK_ROOT}/{record['timestamp']}id_/{record['original']}"


def metaOf(soup: BeautifulSoup, *names: str) -> str | None:
    for name in names:
        tag = soup.find("meta", attrs={"property": name}) or soup.find("meta", attrs={"name": name})
        if tag and tag.get("content"):
            return tag["content"].strip()
    return None


def authorFromFirstLine(body: str) -> tuple[str, str]:
    """Strips and returns (author, remainingBody) if the body's own
    first line matches either confirmed FT byline shape (see module
    header and the comment above _BYLINE_WITH_CITY_RE) - returns
    ("", body) unchanged otherwise."""
    lines = body.split("\n", 1)
    first = lines[0].strip()
    rest = lines[1].strip() if len(lines) > 1 else ""

    m = _BYLINE_WITH_CITY_RE.match(first)
    if m:
        return m.group(1).strip(), rest

    if len(first) <= _BYLINE_NAME_ONLY_MAX_CHARS and _BYLINE_NAME_ONLY_RE.match(first):
        return first, rest

    return "", body


def extractArticle(html: str) -> tuple[str, str, str, datetime | None, str]:
    """Returns (title, author, description, publishedDate, bodyText).
    `title` is "" and bodyText is "" for a blocked/paywalled capture
    (caller checks for _BLOCKED_TITLES and empty body, not this
    function - it just reports faithfully what it found)."""
    soup = BeautifulSoup(html, "lxml")

    rawTitle = metaOf(soup, "og:title", "twitter:title", "parsely-title")
    if not rawTitle and soup.title:
        rawTitle = soup.title.get_text(" ", strip=True)
    title = (rawTitle or "").strip()

    description = metaOf(soup, "og:description", "description", "twitter:description") or ""

    published = metaOf(soup, "article:published_time", "og:article:published_time",
                        "datePublished", "parsely-pub-date", "publish-date")
    dt = parseDate(published)

    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()

    selectors = [
        '[data-component="article-body"]', '[data-testid="article-body"]',
        ".article__content-body", ".article__content", ".article-body",
        "article", "main",
    ]
    body = ""
    for sel in selectors:
        node = soup.select_one(sel)
        if not node:
            continue
        text = "\n".join(t for p in node.find_all("p") if (t := p.get_text(" ", strip=True)))
        if len(text) > len(body):
            body = text
    if not body:
        body = "\n".join(t for p in soup.find_all("p") if (t := p.get_text(" ", strip=True)))
    body = re.sub(r"\n{3,}", "\n\n", body).strip()

    author, body = authorFromFirstLine(body)

    return title, author, description, dt, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="ft_notes.csv")
    p.add_argument("--out-sentiment", default="ft_sentiment.csv")
    p.add_argument("--pages", type=int, default=10,
                   help="how many resumeKey-paginated CDX pages of www.ft.com/content/ to walk "
                        "(see module header point 1 - there's no --start/--end here, this is the "
                        "only discovery-volume knob)")
    p.add_argument("--limit", type=int, default=5000, help="CDX rows requested per page")
    p.add_argument("--delay", type=float, default=2.0, help="seconds between requests")
    p.add_argument("--keywords", default=",".join(DEFAULT_KEYWORDS),
                   help="comma-separated keywords checked against FETCHED title/description/body "
                        "(not the URL - see module header point 1); blank disables filtering")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on candidate URLs processed")
    p.add_argument("--resume", action="store_true",
                   help="append to existing --out-notes/--out-sentiment, skipping noteIds already "
                        "present rather than re-fetching them")
    args = p.parse_args(argv)

    keywords = [x.strip() for x in args.keywords.split(",") if x.strip()]
    kwRe = keywordRe(keywords) if keywords else None

    allRecords: list[dict] = []
    resumeKey: str | None = None
    for pageNum in range(1, args.pages + 1):
        print(f"[{now_hms()}] CDX page {pageNum}/{args.pages} (resumeKey={'yes' if resumeKey else 'none'})")
        records, resumeKey = discoverPage(resumeKey, args.limit, args.delay)
        print(f"[{now_hms()}]  {len(records)} capture(s) this page")
        allRecords.extend(records)
        if not resumeKey:
            print(f"[{now_hms()}]  no more pages")
            break

    groups = groupByUrlOldestFirst(allRecords)
    candidates = sorted(groups.items(), key=lambda kv: kv[1][0].get("timestamp", ""))
    print(f"[{now_hms()}] {len(allRecords)} capture(s) -> {len(candidates)} distinct URL(s)")

    if args.max_items is not None:
        candidates = candidates[: args.max_items]

    existingIds: set[str] = set()
    notesPath = Path(args.out_notes)
    resuming = args.resume and notesPath.exists() and notesPath.stat().st_size > 0
    if resuming:
        with open(notesPath, encoding="utf-8") as f:
            header = next(f).rstrip("\n").split("|")
            idCol = header.index("noteId")
            for line in f:
                if line.strip():
                    existingIds.add(line.split("|")[idCol])
        print(f"[{now_hms()}] --resume: {len(existingIds)} note(s) already in {notesPath}, will skip those")

    mode = "a" if resuming else "w"
    notesWritten = sentWritten = skipped = blocked = 0
    with open(args.out_notes, mode, newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, mode, newline="", encoding="utf-8") as fs:
        if not resuming:
            fn.write("|".join(NOTE_HEADER) + "\n")
            fs.write("|".join(SENT_HEADER) + "\n")

        for i, (key, captures) in enumerate(candidates, 1):
            originalUrl = captures[0]["original"]
            noteId = common.noteIdOf(originalUrl)
            if str(noteId) in existingIds:
                continue

            title = author = description = body = ""
            dt = None
            triedAll = True
            for capture in captures:
                try:
                    html = common.get(snapshotUrl(capture), delay=args.delay, timeout=45.0).text
                except Exception:  # noqa: BLE001
                    continue
                t, a, desc, d, b = extractArticle(html)
                if _isBlockedCapture(t, b) or len(b) < 150:
                    continue
                title, author, description, dt, body = t, a, desc, d, b
                triedAll = False
                break

            if triedAll:
                print(f"[{now_hms()}] {i}/{len(candidates)} skip (every capture blocked/empty, "
                      f"{len(captures)} tried): {originalUrl}")
                blocked += 1
                continue

            if dt is None:
                dt = datetime.now()  # FT's published-date meta is occasionally absent even on a
                                     # real, unpaywalled capture - fall back rather than drop a
                                     # genuinely-extracted article over a missing date meta alone.

            if kwRe and not kwRe.search(f"{title} {description} {body}"):
                skipped += 1
                continue

            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            titleClean = common.cleanField(title or "FT article")
            authorClean = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "FT", str(noteId), "NewsArchive", titleClean,
                                authorClean, originalUrl, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "FT", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(candidates)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, "
          f"{skipped} not-FX-relevant, {blocked} fully blocked/paywalled")


if __name__ == "__main__":
    main()
