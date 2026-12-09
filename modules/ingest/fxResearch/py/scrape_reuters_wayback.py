#!/usr/bin/env python3
"""
scrape_reuters_wayback.py - discover archived Reuters FX/macro articles
via the Internet Archive's CDX index (no login, no Reuters paywall/bot-
wall involved at all - every fetch here is a GET against
web.archive.org, never reuters.com directly) and write the same two
staging CSVs to_kdb.py expects as every other source in this module.

Two-step pipeline, same shape as the pasted research script this was
built from:
  1. discoverUrls() queries the CDX API (https://web.archive.org/cdx/
     search/cdx) for every archived reuters.com/www.reuters.com capture
     in a date range, filtered to a URL-keyword allowlist (FX/macro
     terms - this is a URL-text filter, same caveat as the original:
     it can't see article body text yet, so it's a coarse pre-filter,
     not the final relevance check).
  2. For each URL's most recent capture, fetch the archived snapshot
     (.../web/<timestamp>id_/<url> - the "id_" modifier returns the
     raw original HTML with no Wayback UI chrome rewritten in) and pull
     title/author/published-date/body text off it the same way
     scrape_investec.py does (JSON-LD first, DOM fallback).

Scored through common.scoreBody() and staged through the same noteId/
cleanField helpers every other source here uses, so Reuters notes sit
in fxNote/fxSentiment identically to a bank's - source="Reuters",
category="NewsArchive" distinguishes them from an actual bank-research
note at query time.

Author extraction: unlike Investec's single clean ld+json Article
block, Reuters' archived pages don't reliably carry a byline in meta
tags - left blank when not found rather than guessed, same tolerance
every scraper here has for an optional field.

Rate/compliance stance: CDX + the id_ snapshot form are the Internet
Archive's own documented public API - no auth, no ToS violation fetching
them. This script is still identifying itself honestly (see common.
USER_AGENT) and pacing requests (--delay, default 2s, plus common.get's
own retry/backoff on 429/5xx) out of courtesy to archive.org's
infrastructure, not because it's rate-limiting-enforced today. Storing/
displaying the extracted Reuters text itself is a separate question from
whether the archive fetch is allowed - this only writes into openQ's own
internal kdb+ analytics store (summary sentiment + optional snippets),
never re-publishes full article bodies anywhere; check Reuters' own
terms before any wider redistribution of the staged text.

Usage:
  python scrape_reuters_wayback.py --out-notes reuters_notes.csv --out-sentiment reuters_sentiment.csv
  python scrape_reuters_wayback.py --max-items 5                 # smoke test
  python scrape_reuters_wayback.py --start 2023-01-01 --end 2023-12-31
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

# Windows' console defaults to cp1252, which can't encode plenty of real
# characters Reuters titles contain (CJK punctuation, smart quotes, etc).
# Confirmed directly: this crashed a real ~16,800-article run 25% of the
# way through on a single title with a full-width comma - same console-
# encoding failure mode as modules/ingest/yfinance's JPX universe build
# hit earlier. errors="replace" over exiting outright: a progress-log
# line being slightly mangled is harmless, losing hours of a long-running
# backfill to one title isn't.
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

CDX_ENDPOINT = "http://web.archive.org/cdx/search/cdx"
WAYBACK_ROOT = "http://web.archive.org/web"
# plain http, not https: confirmed directly (curl, both schemes, same
# query) that a CDX lookup over a huge, heavily-captured domain like
# reuters.com reliably completes in ~16s over http but doesn't finish
# within a 60s timeout over https from this network - not a one-off
# blip, reproduced three times each way. The smoke test's first real
# run (both prefixes) burned ~9 minutes hitting that https timeout
# before falling back to 0 results; http is what actually works here.

# Narrow, path-scoped prefixes rather than the whole reuters.com/
# domain root - confirmed directly: a CDX query across the entire
# domain (millions of captures) reliably 503/504s even with 90s
# timeouts and 6 retries, while the exact same query scoped to just
# .../markets/currencies/ completed in ~15s. Narrower is also MORE
# relevant, not just faster - it targets Reuters' own FX/markets
# sections by URL structure instead of relying on keyword coincidence
# across the entire site (the whole-domain approach is what let three
# defense/energy articles through a smoke test purely because their
# URL slug said "Europe").  /article/us-forex... covers the pre-2020
# URL scheme Reuters used before the current site structure.
DEFAULT_PREFIXES = [
    "www.reuters.com/markets/currencies/",
    "www.reuters.com/markets/europe/",
    "www.reuters.com/business/finance/",
    "www.reuters.com/article/us-forex",
    "www.reuters.com/article/us-global-forex",
]
DEFAULT_KEYWORDS = []  # narrow prefixes above already scope to FX/markets content

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

# a handful of real formats seen in archived Reuters meta tags - tried in
# order, first match wins. Anything else: skip the article rather than
# guess (same stance as load_fxResearch.q's own date handling).
_DATE_FORMATS = [
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S.%f%z",
    "%Y-%m-%dT%H:%M:%S.%fZ",
    "%Y-%m-%d",
]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def parseDate(value: str | None) -> datetime | None:
    if not value:
        return None
    v = value.strip()
    for fmt in _DATE_FORMATS:
        try:
            dt = datetime.strptime(v, fmt)
            return dt.replace(tzinfo=None)
        except ValueError:
            continue
    return None


# archive.org's CDX index for a domain this large includes old WAF/
# vulnerability-scanner probe traffic that got crawled and archived as
# if it were real content - confirmed directly: a smoke-test sample
# came back 100% junk, real article slugs (e.g. ".../us-crypto-
# currencies-analysis-idUSKBN29G0DV/") with a scanner's query-string
# payload prepended (things like `&fl=<"krynos"()>&...`), which the
# keyword filter happily matched because the legitimate trailing slug
# still contained a currency word. None of this is reachable by date/
# body-text filtering alone since it never gets that far - it's an
# invalid HTML page or a 200 full of scanner noise - so it's dropped at
# the URL level instead: angle brackets/quotes/backticks never appear
# in a real Reuters URL, and a path this long doesn't either.
_JUNK_URL_RE = re.compile(r'[<>"\'`]')


def _isJunkUrl(url: str) -> bool:
    return bool(_JUNK_URL_RE.search(url)) or len(url) > 300


def _keywordRe(keywords: list[str]) -> re.Pattern:
    # word-boundary, not substring: a smoke-test run showed "euro" firing
    # on "europe" (3 of 4 sampled hits were defense/energy articles that
    # only matched because their URL slug said "Europe") - \b correctly
    # rejects that, since there's no word/non-word transition between
    # "euro" and the "pe" that follows it inside "europe".
    return re.compile(r'\b(' + '|'.join(re.escape(k) for k in keywords) + r')\b', re.IGNORECASE)


def discoverUrls(prefix: str, start: str, end: str, limit: int,
                  keywordRe: re.Pattern | None, delay: float) -> list[dict]:
    """One CDX query for one URL prefix -> raw capture records, already
    filtered to real reuters.com hosts and (if keywordRe given) a URL-text
    keyword match. Keyword filtering is necessarily coarse - it can't see
    the article body yet - so this is a pre-filter, not the final call on
    relevance."""
    params = {
        "url": prefix,
        "matchType": "prefix",
        "from": start,
        "to": end,
        "output": "json",
        "fl": "timestamp,original,statuscode,mimetype,digest",
        "filter": ["statuscode:200", "mimetype:text/html"],
        "collapse": "urlkey",
        "limit": limit,
    }
    url = CDX_ENDPOINT + "?" + urlencode(params, doseq=True)
    print(f"[{now_hms()}] CDX search: {prefix} ({start}..{end})")
    # a CDX lookup over a domain the size of reuters.com is just flaky on
    # archive.org's own backend - confirmed directly: the identical query
    # returned 200 in 10-27s on some tries and a 504 (their nginx's own
    # gateway timeout) on others, independent of from/to, filter or
    # collapse params. Not fixable client-side beyond being patient -
    # a long per-attempt timeout plus real retries, since a failure here
    # says nothing about whether the NEXT identical attempt will work.
    try:
        payload = common.get(url, delay=delay, timeout=90.0, retries=6).json()
    except Exception as ex:  # noqa: BLE001
        print(f"[{now_hms()}]  CDX search failed for {prefix}: {ex}")
        return []

    if not payload or len(payload) < 2:
        return []
    header = payload[0]
    records = []
    junk = 0
    for values in payload[1:]:
        if not isinstance(values, list) or len(values) != len(header):
            continue
        record = dict(zip(header, values))
        original = record.get("original", "")
        if urlparse(original).hostname not in {"reuters.com", "www.reuters.com"}:
            continue
        if _isJunkUrl(original):
            junk += 1
            continue
        if keywordRe and not keywordRe.search(original):
            continue
        records.append(record)
    if junk:
        print(f"[{now_hms()}]  dropped {junk} junk/scanner-probe capture(s) for {prefix}")
    return records


_CANONICAL_ID_RE = re.compile(r"-id([A-Za-z0-9]+)(?:[?&]|$)")


def canonicalKey(url: str) -> str:
    """Reuters embeds its own permanent article id in the URL slug itself
    (the trailing `-id<CODE>`, e.g. `...-idUSKBN1400I8`) - present and
    IDENTICAL across every variant CDX turns up for the same article: a
    tracking-param copy (`?utm_source=...`), a feedburner-RSS copy
    (`?feedType=RSS&...`), and a differently-slugged redirect target
    (`us-global-forex-bis/shrinking-fx-market...-idUSKBN1400I8` vs
    `us-global-forex-bis-idUSKBN1400I8`) all carry the same id. Confirmed
    directly: a 10-article smoke-test sample had the "Shrinking FX
    market..." BIS piece 3x and a CEE-currencies piece 2x, all sharing
    one id each - deduping on raw URL (the original approach) let all of
    those through as "different" articles, silently 2-3x-weighting that
    content in fxSentiment. Falls back to the full URL when no such id
    is present. Reuters' current (2022+) site structure dropped the -id
    suffix entirely - those URLs are bare dated slugs
    (`/markets/europe/credit-suisse-chairman-...-2022-01-08/`) with NO
    article id anywhere, so the real backfill run hit the same
    duplication this time from a different angle: a single article
    showed up 7 times under /markets/europe/, differing only by
    tracking query strings (?utm_source=..., ?taid=...&utm_campaign=...)
    that the old "fall back to the full URL" behavior treated as 7
    distinct keys. Falling back to the query-stripped PATH instead of
    the full URL (rather than the full raw url) fixes that case too -
    confirmed the path alone IS the real identifier for this site era,
    same way the -id suffix is for the older one. A genuine category-
    index page (`/markets/currencies`, no slug at all) still dedupes
    fine this way, it's just its own single-entry group."""
    m = _CANONICAL_ID_RE.search(url)
    if m:
        return m.group(1)
    p = urlparse(url)
    return f"{p.netloc}{p.path}"


def chooseLatestCapture(records: list[dict]) -> list[dict]:
    """One capture per Reuters article (see canonicalKey) - preferring the
    cleanest URL variant (no tracking query string, shortest), then the
    most recent capture of it."""
    best: dict[str, dict] = {}
    for r in records:
        u, ts = r.get("original"), r.get("timestamp", "")
        if not u or not ts:
            continue
        key = canonicalKey(u)
        cur = best.get(key)
        if cur is None:
            best[key] = r
            continue
        curU = cur["original"]
        betterUrl = ("?" in curU and "?" not in u) or (("?" in curU) == ("?" in u) and len(u) < len(curU))
        if betterUrl or (u == curU and ts > cur.get("timestamp", "")):
            best[key] = r
    return sorted(best.values(), key=lambda r: r.get("timestamp", ""))


def snapshotUrl(record: dict) -> str:
    return f"{WAYBACK_ROOT}/{record['timestamp']}id_/{record['original']}"


def metaOf(soup: BeautifulSoup, *names: str) -> str | None:
    for name in names:
        tag = soup.find("meta", attrs={"property": name}) or soup.find("meta", attrs={"name": name})
        if tag and tag.get("content"):
            return tag["content"].strip()
    return None


# Confirmed directly on a real capture: Reuters' modern template marks
# its newsletter promo box and "Reporting by X; Editing by Y" sign-off
# with distinctive CSS-module class fragments ("promo-box", "sign-off"
# - the hash suffix varies, the fragment doesn't), and appends a FIXED
# "Our Standards: The Thomson Reuters Trust Principles" boilerplate
# <p> to literally every article (exact phrase, safe to match on).
def _bodyParaText(p) -> str:
    cls = " ".join(p.get("class") or [])
    if "promo-box" in cls or "sign-off" in cls:
        return ""
    text = p.get_text(" ", strip=True)
    if text.startswith("Our Standards:"):
        return ""
    return text


def extractArticle(html: str) -> tuple[str, str, datetime | None, str]:
    """Returns (title, author, publishedDate, bodyText). Mirrors
    scrape_investec.py's JSON-LD-first, DOM-fallback approach, but
    Reuters' archived pages don't reliably carry a clean single Article
    ld+json block the way Investec's do - meta tags are the primary
    source here, ld+json only a bonus when present."""
    soup = BeautifulSoup(html, "lxml")

    title = metaOf(soup, "og:title", "twitter:title")
    if not title and soup.title:
        title = soup.title.get_text(" ", strip=True)

    author = metaOf(soup, "author", "article:author", "parsely-author") or ""

    # "article:published_time" (the modern/Investec-style tag) doesn't
    # exist at all on Reuters' older (pre-~2020) article template - the
    # one every /article/us-forex... capture uses. Confirmed directly
    # against a real 2009 capture: it has none of article:published_time/
    # datePublished/parsely-pub-date/pubdate, but does carry
    # og:article:published_time, sailthru.date and REVISION_DATE, all
    # already in a format parseDate() handles. Tried in this order;
    # first one present wins.
    published = metaOf(soup, "article:published_time", "og:article:published_time",
                        "datePublished", "parsely-pub-date", "pubdate",
                        "sailthru.date", "REVISION_DATE")
    dt = parseDate(published)

    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()

    selectors = [
        '[data-testid="ArticleBody"]', '[data-testid="article-body"]',
        ".article-body__content", ".StandardArticleBody_body", ".ArticleBodyWrapper",
        "article", "main",
    ]
    # Reuters' modern template puts a newsletter promo box, a "Reporting
    # by X; Editing by Y" sign-off and a fixed "Our Standards: The
    # Thomson Reuters Trust Principles" boilerplate <p> INSIDE the same
    # <article> container as the real body - confirmed directly on a
    # real capture. The old "break on the first selector whose joined
    # text exceeds 150 chars" logic is exactly wrong here: for a short
    # wire brief, those three boilerplate paragraphs alone total just
    # over 150 chars, so the loop locked onto "article" and stopped
    # right there, before ever reaching the real paragraphs that follow
    # in the DOM - the REAL bug (not just snippet noise): this doesn't
    # just pollute the text, it can TRUNCATE the body to boilerplate
    # only, degrading sentiment scoring for exactly the articles this
    # happens to. Fixed the same two ways scrape_bloomberg_wayback.py's
    # analogous paywall-prompt bug was: filter known boilerplate
    # paragraphs by class/text before joining, and keep the LONGEST
    # selector's result across the whole list rather than the first
    # one past an arbitrary threshold.
    body = ""
    for sel in selectors:
        node = soup.select_one(sel)
        if not node:
            continue
        text = "\n".join(t for p in node.find_all("p") if (t := _bodyParaText(p)))
        if len(text) > len(body):
            body = text
    if not body:
        body = "\n".join(t for p in soup.find_all("p") if (t := _bodyParaText(p)))
    body = re.sub(r"\n{3,}", "\n\n", body).strip()

    return title or "", author, dt, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="reuters_notes.csv")
    p.add_argument("--out-sentiment", default="reuters_sentiment.csv")
    p.add_argument("--start", default="2018-01-01", help="YYYY-MM-DD")
    p.add_argument("--end", default=datetime.now().strftime("%Y-%m-%d"), help="YYYY-MM-DD")
    p.add_argument("--prefixes", default=",".join(DEFAULT_PREFIXES))
    p.add_argument("--keywords", default=",".join(DEFAULT_KEYWORDS),
                   help="comma-separated URL keywords; blank disables keyword filtering")
    p.add_argument("--limit", type=int, default=5000, help="max CDX results per prefix")
    p.add_argument("--delay", type=float, default=2.0, help="seconds between requests")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on articles fetched")
    p.add_argument("--resume", action="store_true",
                   help="append to existing --out-notes/--out-sentiment, skipping noteIds already "
                        "present in --out-notes rather than re-fetching them. For a run this long "
                        "(hours, against a CDX backend confirmed flaky - see module docstring), "
                        "restarting from scratch after any interruption would re-burn all the "
                        "already-fetched articles' network time for no reason.")
    args = p.parse_args(argv)

    start = args.start.replace("-", "")
    end = args.end.replace("-", "")
    if start > end:
        sys.exit("--start must not be after --end")

    prefixes = [x.strip() for x in args.prefixes.split(",") if x.strip()]
    keywords = [x.strip() for x in args.keywords.split(",") if x.strip()]
    keywordRe = _keywordRe(keywords) if keywords else None

    allRecords: list[dict] = []
    for prefix in prefixes:
        allRecords.extend(discoverUrls(prefix, start, end, args.limit, keywordRe, args.delay))
    records = chooseLatestCapture(allRecords)
    print(f"[{now_hms()}] {len(records)} unique URL(s) discovered")

    if args.max_items is not None:
        records = records[: args.max_items]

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

    before = len(records)
    records = [r for r in records if str(common.noteIdOf(r["original"])) not in existingIds]
    if resuming and before != len(records):
        print(f"[{now_hms()}] {before - len(records)} already-fetched URL(s) skipped, "
              f"{len(records)} remaining")

    mode = "a" if resuming else "w"
    notesWritten = sentWritten = skipped = 0
    with open(args.out_notes, mode, newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, mode, newline="", encoding="utf-8") as fs:
        if not resuming:
            fn.write("|".join(NOTE_HEADER) + "\n")
            fs.write("|".join(SENT_HEADER) + "\n")

        for i, record in enumerate(records, 1):
            originalUrl = record["original"]
            try:
                html = common.get(snapshotUrl(record), delay=args.delay, timeout=45.0).text
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(records)} skip (fetch failed: {ex}): {originalUrl}")
                skipped += 1
                continue

            title, author, dt, body = extractArticle(html)
            if dt is None or not body.strip():
                print(f"[{now_hms()}] {i}/{len(records)} skip (no date or empty body): {originalUrl}")
                skipped += 1
                continue

            noteId = common.noteIdOf(originalUrl)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(title or "Reuters article")
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Reuters", str(noteId), "NewsArchive", title,
                                author, originalUrl, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Reuters", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(records)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
