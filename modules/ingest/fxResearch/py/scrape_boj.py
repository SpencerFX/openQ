#!/usr/bin/env python3
"""
scrape_boj.py - pull Bank of Japan officials' speeches off the BOJ's
own public speech listing (boj.or.jp/en/about/press/koen_<year>/, no
login, no RSS feed for speeches specifically - confirmed directly,
only a generic "what's new" feed exists, which isn't speech-specific)
and write the same two staging CSVs to_kdb.py expects as every other
source in this module. Source="BankOfJapan", category="Speech".

Unlike every other central bank scraper in this module, BOJ speeches
are PDF-ONLY - confirmed directly: a real speech page's HTML has just
2 real paragraphs (a repeated title, and the one-line byline below),
with the actual remarks living in a linked PDF
(.../koen_2026/data/koYYMMDDa1.pdf) the page never inlines as text.
Extracted via pdfplumber, same library/pattern scrape_mizuho.py's own
extractPdfText() already uses for Mizuho's monthly PDF series.

Author/date extraction: the one real byline paragraph is consistently
"<SURNAME> <Givenname> <role> of the Bank of Japan <Month> <Day>,
<Year>" (confirmed directly across three real speeches spanning 2024
and 2026: "UEDA Kazuo Governor of the Bank of Japan May 27, 2026",
"UCHIDA Shinichi Deputy Governor of the Bank of Japan October 5,
2026") - parsed via regex for name+role. The DATE, though, comes from
the URL filename instead of this byline text: BOJ's own speech URLs
embed it structurally (ko<YY><MM><DD>a.htm, e.g. "ko261015a.htm" =
2026-10-15) - a more reliable source than re-parsing a sentence, and
avoids depending on the byline always ending in a clean date (not
verified across every possible row/edge case the way the filename
pattern is, since it's BOJ's own URL-generation convention, not
free-text).

Usage:
  python scrape_boj.py --out-notes boj_notes.csv --out-sentiment boj_sentiment.csv
  python scrape_boj.py --years 2025,2026 --max-items 5
"""

from __future__ import annotations

import argparse
import re
import sys
from datetime import datetime
from io import BytesIO
from pathlib import Path

import pdfplumber
from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

BASE = "https://www.boj.or.jp"
SOURCE = "BankOfJapan"
CATEGORY = "Speech"

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]

_FILENAME_DATE_RE = re.compile(r"/koen_\d{4}/ko(\d{2})(\d{2})(\d{2})[a-z]\.htm")
# Two name shapes, confirmed directly across eras: 2024-2026 speeches
# use "SURNAME Givenname" (surname in caps, e.g. "KOEDA Junko"), but
# 2018-era ones use plain title case for both words (e.g. "Goushi
# Kataoka") - the first version of this regex only matched the former
# (required its first word all-caps), so every 2018 speech's author
# came back blank. `[A-Z][A-Za-z]+` matches either shape for each word.
_BYLINE_RE = re.compile(
    r"^((?:[A-Z][A-Za-z]+\s+)+[A-Z][a-z]+)\s+(.+?)\s+"
    r"(?:January|February|March|April|May|June|July|August|September|October|November|December)"
    r"\s+\d{1,2},\s+\d{4}\s*$"
)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def listingUrl(year: int) -> str:
    return f"{BASE}/en/about/press/koen_{year}/index.htm"


def fetchSpeechLinks(year: int, delay: float) -> list[dict]:
    url = listingUrl(year)
    try:
        html = common.get(url, delay=delay, timeout=30.0).text
    except Exception as ex:  # noqa: BLE001
        print(f"[{now_hms()}]  listing failed for {year}: {ex}")
        return []
    soup = BeautifulSoup(html, "lxml")
    out = []
    seen = set()
    for a in soup.select("a[href]"):
        href = a.get("href", "")
        if f"/koen_{year}/ko" not in href or not href.lower().endswith(".htm"):
            continue
        full = href if href.startswith("http") else BASE + href
        if full in seen:
            continue
        seen.add(full)
        title = a.get_text(" ", strip=True)
        if title:
            out.append({"url": full, "title": title})
    return out


def dateFromUrl(url: str) -> datetime | None:
    m = _FILENAME_DATE_RE.search(url)
    if not m:
        return None
    yy, mm, dd = m.groups()
    try:
        return datetime(2000 + int(yy), int(mm), int(dd))
    except ValueError:
        return None


def parseByline(text: str) -> tuple[str, str]:
    """Returns (name, role). ("", "") if the byline doesn't match the
    confirmed "<SURNAME> <Givenname> <role> of the Bank of Japan
    <date>" shape (a joint/panel appearance with a different byline
    shape, say) - left blank rather than guessed, same tolerance every
    other optional field in this module gets."""
    m = _BYLINE_RE.match(text.strip())
    if not m:
        return "", ""
    return m.group(1).strip(), m.group(2).strip()


def extractPdfText(url: str, delay: float) -> str:
    """BOJ's speech PDFs carry a running header/footer repeated on every
    page (title + speaker name + page number, e.g. "10 Economic
    Activity, Prices, and Monetary Policy in Japan ... KOEDA Junko
    Member of the Policy Board Bank of Japan") - confirmed directly: it
    showed up glued onto a real chart caption in a smoke-test snippet,
    the same boilerplate-pollution failure mode scrape_reuters_wayback.py
    and scrape_bloomberg_wayback.py each hit once already, just from a
    PDF's running header instead of a webpage's UI/footer <p> tags.
    Fixed the same general way: drop any line that recurs across more
    than one page (a real sentence essentially never repeats verbatim
    page to page; a running header/footer always does) rather than
    hardcode any one speech's specific header text, since every
    speech's own header differs (different speaker, different title)."""
    r = common.get(url, delay=delay, timeout=60.0)
    with pdfplumber.open(BytesIO(r.content)) as pdf:
        pageLines = [(p.extract_text() or "").split("\n") for p in pdf.pages]
    if len(pageLines) > 1:
        from collections import Counter
        counts = Counter(line.strip() for lines in pageLines for line in lines if line.strip())
        repeated = {line for line, n in counts.items() if n > 1}
        pageLines = [[ln for ln in lines if ln.strip() not in repeated] for lines in pageLines]
    pages = ["\n".join(lines) for lines in pageLines]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(pages)).strip()


def fetchSpeechPage(url: str, delay: float) -> tuple[str, str, str | None]:
    """Returns (name, role, pdfUrl) - pdfUrl is None if this particular
    page carries no PDF link at all (treated as a skip upstream)."""
    html = common.get(url, delay=delay, timeout=30.0).text
    soup = BeautifulSoup(html, "lxml")
    main = soup.select_one("main")
    paras = [p.get_text(" ", strip=True) for p in main.find_all("p")] if main else []
    name, role = "", ""
    for para in paras:
        name, role = parseByline(para)
        if name:
            break
    pdfLink = soup.select_one('a[href$=".pdf"]')
    pdfUrl = None
    if pdfLink:
        href = pdfLink.get("href", "")
        pdfUrl = href if href.startswith("http") else BASE + href
    return name, role, pdfUrl


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out-notes", default="boj_notes.csv")
    p.add_argument("--out-sentiment", default="boj_sentiment.csv")
    p.add_argument("--years", default=str(datetime.now().year),
                   help="comma-separated years, e.g. 2024,2025,2026")
    p.add_argument("--delay", type=float, default=1.0)
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap")
    args = p.parse_args(argv)

    years = [int(y.strip()) for y in args.years.split(",") if y.strip()]
    speeches: list[dict] = []
    for year in years:
        print(f"[{now_hms()}] fetching {listingUrl(year)}")
        found = fetchSpeechLinks(year, args.delay)
        print(f"[{now_hms()}]  {len(found)} speech(es) listed for {year}")
        speeches.extend(found)

    if args.max_items is not None:
        speeches = speeches[: args.max_items]

    notesWritten = sentWritten = skipped = 0
    with open(args.out_notes, "w", newline="", encoding="utf-8") as fn, \
         open(args.out_sentiment, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        for i, sp in enumerate(speeches, 1):
            url = sp["url"]
            dt = dateFromUrl(url)
            if dt is None:
                print(f"[{now_hms()}] {i}/{len(speeches)} skip (no date in url): {url}")
                skipped += 1
                continue

            try:
                name, role, pdfUrl = fetchSpeechPage(url, args.delay)
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(speeches)} skip (page fetch failed: {ex}): {url}")
                skipped += 1
                continue
            if not pdfUrl:
                print(f"[{now_hms()}] {i}/{len(speeches)} skip (no PDF link): {url}")
                skipped += 1
                continue

            try:
                body = extractPdfText(pdfUrl, args.delay)
            except Exception as ex:  # noqa: BLE001
                print(f"[{now_hms()}] {i}/{len(speeches)} skip (PDF extract failed: {ex}): {pdfUrl}")
                skipped += 1
                continue
            if not body.strip():
                print(f"[{now_hms()}] {i}/{len(speeches)} skip (empty PDF text): {pdfUrl}")
                skipped += 1
                continue

            noteId = common.noteIdOf(url)
            dateStr = dt.strftime("%Y-%m-%d")
            ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
            title = common.cleanField(sp["title"])
            author = common.cleanField(f"{name} ({role})" if name and role else name)
            wordCount = len(body.split())

            fn.write("|".join([dateStr, ts, SOURCE, str(noteId), CATEGORY, title,
                                author, url, str(wordCount)]) + "\n")
            notesWritten += 1

            for ccy, s in common.scoreBody(body).items():
                fs.write("|".join([dateStr, ts, SOURCE, str(noteId), ccy,
                                    f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                    f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                    str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
                sentWritten += 1

            print(f"[{now_hms()}] {i}/{len(speeches)} {dateStr}: {name or '?'} - {title!r} ({wordCount} words)")

    print(f"[{now_hms()}] done: {notesWritten} note(s) -> {args.out_notes}, "
          f"{sentWritten} sentiment row(s) -> {args.out_sentiment}, {skipped} skipped")


if __name__ == "__main__":
    main()
