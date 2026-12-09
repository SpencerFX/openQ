#!/usr/bin/env python3
"""
scrape_bloomberg_wayback.py - discover archived Bloomberg FX/macro
articles via the Internet Archive's CDX index and write the same two
staging CSVs to_kdb.py expects as every other source in this module.
Same overall shape as scrape_reuters_wayback.py (see that file's own
docstring for the shared two-step CDX-discovery / id_-snapshot-fetch
design) - built from the pasted Bloomberg research script, adapted the
same way Reuters' was: into fxNote/fxSentiment staging, with the same
CDX-reliability and URL-noise lessons already learned from Reuters
applied up front rather than rediscovered from scratch:

- Per-YEAR prefixes (www.bloomberg.com/news/articles/<year>-), not the
  bare domain or even the bare /news/articles/ path - confirmed
  directly: the whole-domain query 504s like Reuters' did, but
  unlike Reuters, even the un-scoped /news/articles/ path itself came
  back almost entirely link-rot/mangled-encoding junk (other sites'
  broken/mistyped links to Bloomberg, captured verbatim) rather than
  real articles - collapse=urlkey's "one representative per key"
  picking an oddity most of the time, apparently. Scoping to
  .../articles/<year>- fixed both: 11s, no timeout, real slugs.
- Reuters' author/date meta-tag superset (metaOf names below) already
  covers Bloomberg's own tags without changes - confirmed directly
  against a real capture: Bloomberg uses parsely-pub-date/
  parsely-author/sailthru.date, all already in the list Reuters needed.
- canonicalKey here is path-only (query-stripped) with NO id-suffix
  special case - Bloomberg URLs never carry Reuters' old `-idXXXXX`
  pattern at all, only the dated-slug form, in every era checked.

KNOWN, STRUCTURAL limitation (not a bug, nothing to "fix" client-side):
Bloomberg paywalls aggressively, including against archive.org's own
crawler - confirmed directly on real captures: a 2023 article's archived
HTML contained only its first 2 paragraphs (~200 words) before the
paywall cut it off server-side, full text never present in the capture
at all; an older (2018) capture had more (6 paragraphs, ~1500 chars),
so how much survives varies by article/era rather than being uniformly
either full or empty. common.scoreBody() still runs over whatever text
IS present - a teaser's lead paragraph often states the actual
directional thesis anyway - but expect shorter, noisier sentiment
signal here than Reuters' typically-complete articles, and expect a
meaningful fraction of notes to carry only a sentence or two of body.

Rate/compliance stance: same as scrape_reuters_wayback.py - CDX + the
id_ snapshot form are the Internet Archive's own public API, fetched
politely (--delay, retry/backoff on 429/5xx). This only ever writes
short lexicon-sentiment summaries + a capped ~200-char snippet into
openQ's internal kdb+ store, never republishes full article text
anywhere - check Bloomberg's own terms before any wider redistribution
of the staged text, same caveat as Reuters.

Usage:
  python scrape_bloomberg_wayback.py --out-notes bloomberg_notes.csv --out-sentiment bloomberg_sentiment.csv
  python scrape_bloomberg_wayback.py --max-items 5                   # smoke test
  python scrape_bloomberg_wayback.py --start-year 2022 --end-year 2023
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

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

# same list scrape_reuters_wayback.py needed - confirmed directly this
# already covers Bloomberg's own meta tags (parsely-pub-date/
# parsely-author/sailthru.date) with no additions required.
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
            return datetime.strptime(v, fmt).replace(tzinfo=None)
        except ValueError:
            continue
    return None


def yearPrefixes(startYear: int, endYear: int) -> list[str]:
    return [f"www.bloomberg.com/news/articles/{y}-" for y in range(startYear, endYear + 1)]


# Bloomberg's CDX corpus under /news/articles/ is heavily polluted with
# OTHER sites' broken/mistyped links to Bloomberg, captured verbatim as
# if they were real URLs - confirmed directly: a 300-row sample of the
# un-scoped path was ~100% this, not scanner probes like Reuters' junk
# but genuine link-rot (non-breaking hyphens, %-encoded mojibake,
# literal "..." truncation, stray punctuation where a date should be).
# A real slug never needs percent-encoding at all (lowercase ASCII +
# hyphens only) - more than a couple of "%XX" sequences, or a literal
# "...", is enough on its own to call a URL junk without needing an
# exact allow-list shape (which would be brittle against genuine slug
# variety: numbers, apostrophes-as-hyphens, etc).
_JUNK_URL_RE = re.compile(r'[<>"\'`]')


def _isJunkUrl(url: str) -> bool:
    return bool(_JUNK_URL_RE.search(url)) or len(url) > 300 or url.count("%") > 3 or "..." in url


# Unlike Reuters, Bloomberg has no separate FX-specific URL path at all
# ("/markets/currencies/" etc) - every topic lives under the same
# /news/articles/<date>/<slug> shape, confirmed directly: a 10-article
# smoke test with NO keyword filter came back 100% general world news
# (North Korea, Ukraine, a Colombia ceasefire...) and 0 sentiment rows,
# since none of it mentioned a currency at all. A keyword filter is
# unavoidable here where it wasn't for Reuters - applied word-boundary,
# not substring, from the start this time (scrape_reuters_wayback.py
# only learned that the hard way after "euro" matched inside "Europe").
DEFAULT_KEYWORDS = [
    "forex", "currency", "currencies", "dollar", "euro", "yen", "sterling",
    "pound", "fx", "fed", "federal-reserve", "ecb", "boj", "bank-of-japan",
    "interest-rate", "interest-rates", "inflation", "central-bank", "yuan",
    "rmb", "exchange-rate",
]


def keywordRe(keywords: list[str]) -> re.Pattern:
    return re.compile(r'\b(' + '|'.join(re.escape(k) for k in keywords) + r')\b', re.IGNORECASE)


def discoverUrls(prefix: str, limit: int, delay: float, kwRe: re.Pattern | None) -> list[dict]:
    """One CDX query for one year-scoped prefix, filtered (if kwRe given)
    to URLs whose slug/query contains an FX/macro keyword. Still only a
    URL-text pre-filter, same caveat as Reuters' own: it can't see the
    article body yet, so extractArticle()+common.scoreBody() remain the
    real relevance check - this just avoids fetching the ~90% of
    Bloomberg's daily output that's obviously unrelated."""
    params = {
        "url": prefix,
        "matchType": "prefix",
        "output": "json",
        "fl": "timestamp,original,statuscode,mimetype,digest",
        "filter": ["statuscode:200", "mimetype:text/html"],
        "collapse": "urlkey",
        "limit": limit,
    }
    url = CDX_ENDPOINT + "?" + urlencode(params, doseq=True)
    print(f"[{now_hms()}] CDX search: {prefix}")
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
        if urlparse(original).hostname not in {"bloomberg.com", "www.bloomberg.com"}:
            continue
        if _isJunkUrl(original):
            junk += 1
            continue
        if kwRe and not kwRe.search(original):
            continue
        records.append(record)
    if junk:
        print(f"[{now_hms()}]  dropped {junk} junk/link-rot capture(s) for {prefix}")
    return records


def canonicalKey(url: str) -> str:
    """Path-only (query-stripped), no id-suffix special case - Bloomberg
    URLs never carry an id suffix the way Reuters' old template did, in
    every era checked. The dated slug path itself is the real
    identifier, same as Reuters' own 2022+ URLs turned out to be."""
    p = urlparse(url)
    return f"{p.netloc}{p.path}"


def chooseLatestCapture(records: list[dict]) -> list[dict]:
    """One capture per article (see canonicalKey) - preferring the
    cleanest URL variant (no tracking query string, shortest), then the
    most recent capture of it. Identical tie-break logic to
    scrape_reuters_wayback.py's own version."""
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


# Bloomberg's paywall gate renders as 2-3 separate <p> tags with no
# terminal punctuation sitting right before the real lead paragraph
# ("Subscriber Benefit" / "Subscribe" / "Sign In") - confirmed directly
# on a real capture. Since this module's own sentence splitter
# (common.splitSentences) collapses all whitespace including newlines
# before splitting on sentence-ending punctuation, an unpunctuated
# prompt paragraph glues straight onto the next real sentence instead
# of staying separate, polluting every snippet/sentiment-scored
# sentence that follows one. Dropped by exact phrase (name="author"
# bylines slip through too but are harmless noise, not worth a brittle
# exact-match list) plus the one tag that carries a distinctive class.
_PAYWALL_PARAS = {"subscribe", "sign in", "subscriber benefit"}


def _bodyParaText(p) -> str:
    cls = " ".join(p.get("class") or [])
    if "subscriberbenefit" in cls.lower():
        return ""
    text = p.get_text(" ", strip=True)
    if text.lower() in _PAYWALL_PARAS:
        return ""
    return text


def extractArticle(html: str) -> tuple[str, str, datetime | None, str]:
    """Returns (title, author, publishedDate, bodyText). See this
    module's docstring for the confirmed, real meta-tag names and the
    paywall-teaser body-length caveat."""
    soup = BeautifulSoup(html, "lxml")

    title = metaOf(soup, "og:title", "twitter:title", "parsely-title")
    if not title and soup.title:
        title = soup.title.get_text(" ", strip=True)

    author = metaOf(soup, "author", "article:author", "parsely-author", "sailthru.author") or ""

    published = metaOf(soup, "article:published_time", "og:article:published_time",
                        "datePublished", "parsely-pub-date", "pubdate",
                        "sailthru.date", "iso-8601-publish-date")
    dt = parseDate(published)

    for tag in soup(["script", "style", "noscript", "svg", "nav", "footer", "header"]):
        tag.decompose()

    selectors = [
        '[data-component="body-content"]', '[data-testid="article-body"]',
        '[data-component="article-body"]', ".body-content", ".article-body",
        "article", "main",
    ]
    body = ""
    for sel in selectors:
        node = soup.select_one(sel)
        if not node:
            continue
        paras = [t for p in node.find_all("p") if (t := _bodyParaText(p))]
        text = "\n".join(paras)
        if len(text) > len(body):
            body = text
    if not body:
        body = "\n".join(t for p in soup.find_all("p") if (t := _bodyParaText(p)))
    body = re.sub(r"\n{3,}", "\n\n", body).strip()

    return title or "", author, dt, body


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="bloomberg_notes.csv")
    p.add_argument("--out-sentiment", default="bloomberg_sentiment.csv")
    p.add_argument("--start-year", type=int, default=2018)
    p.add_argument("--end-year", type=int, default=datetime.now().year)
    p.add_argument("--prefixes", default=None,
                   help="comma-separated override; default is one prefix per year in "
                        "[--start-year, --end-year]")
    p.add_argument("--limit", type=int, default=5000, help="max CDX results per prefix")
    p.add_argument("--delay", type=float, default=2.0, help="seconds between requests")
    p.add_argument("--keywords", default=",".join(DEFAULT_KEYWORDS),
                   help="comma-separated URL keywords; blank disables keyword filtering "
                        "(NOT recommended - see module docstring: Bloomberg has no FX-specific "
                        "URL path the way Reuters does, so an unfiltered run is ~90% unrelated "
                        "general news, confirmed directly)")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on articles fetched")
    p.add_argument("--resume", action="store_true",
                   help="append to existing --out-notes/--out-sentiment, skipping noteIds already "
                        "present rather than re-fetching them - see scrape_reuters_wayback.py's "
                        "own --resume for why this matters for a run this long.")
    args = p.parse_args(argv)

    prefixes = ([x.strip() for x in args.prefixes.split(",") if x.strip()]
                if args.prefixes else yearPrefixes(args.start_year, args.end_year))
    keywords = [x.strip() for x in args.keywords.split(",") if x.strip()]
    kwRe = keywordRe(keywords) if keywords else None

    allRecords: list[dict] = []
    for prefix in prefixes:
        allRecords.extend(discoverUrls(prefix, args.limit, args.delay, kwRe))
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
            title = common.cleanField(title or "Bloomberg article")
            author = common.cleanField(author)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, "Bloomberg", str(noteId), "NewsArchive", title,
                                author, originalUrl, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, "Bloomberg", str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(records)} {dateStr}: {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
