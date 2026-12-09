#!/usr/bin/env python3
"""
scrape_exchangeratesuk.py - pull analyst-quote attributions out of
exchangerates.org.uk/news (robots.txt: `Allow: /` for every user-agent,
only a handful of unrelated paths disallowed, plus a dedicated news
sitemap - a real, crawl-permitting site, unlike reuters.com/
bloomberg.com, which this module's README explains were declined for
explicit robots.txt reasons).

Feeds modules/ingest/fxResearch/data/external/ + q/
load_fxAnalystExternal.q -srctype ExchangeRatesUK, NOT fxAnalyst: this
site is a third-party aggregator paraphrasing bank research and quoting
named analysts inline (e.g. "Derek Halpenny, MUFG's head of research
..., says: ..."), not the bank's own site - same category as the
hand-compiled Google-AI-Overview rows already in fxAnalystExternal, but
with a real, verifiable article `url` and a real `citedDate` (both
blank for the AI-Overview rows).

WHY THIS IS HEURISTIC, AND WHAT GUARDS AGAINST MISATTRIBUTION:
Articles here establish an analyst with a full name + role clause once
("Derek Halpenny, MUFG's head of research for global markets EMEA and
international securities, says: ...") and then often refer back to them
by surname alone a sentence or two later ("Halpenny adds: ..."). A naive
per-match regex has no way to resolve that second mention on its own,
so this scraper tracks every full-name-plus-role match it finds PER
ARTICLE in `knownPeople` (surname -> (fullName, roleClause)) and
resolves bare-surname follow-up attributions against that running map -
never across articles, and never guessing a surname it hasn't already
seen spelled out in full within the same piece. A bank name alone as
the subject ("Goldman says: ...", with no person named for that
specific sentence) becomes analystName="Anonymous" with the bank still
recorded - same convention as the hand-compiled external rows already
use for institutional-desk quotes. Institution resolution matches the
role clause (or, failing that, the ~200 characters before the quote)
against a hand-maintained list of known bank/FX-firm names
(BANK_ALIASES below); if nothing matches, the whole candidate is
DROPPED rather than guessed. Every extracted quote is truncated to
~320 characters - a representative excerpt, same spirit as
fxSentiment's own `snippet` field, never a full paragraph.

Currency comes from the article's own JSON-LD `about` block (clean
ISO-ish codes/pairs Exchange Rates UK already tags each article with),
applied to every quote pulled from that article - simpler and more
reliable than trying to re-derive it per-quote from surrounding prose.

Given the heuristic risk above, this script's own CLI encourages a
review pass before loading: run with --out and eyeball
scripts/other's usual `wc -l`/`head`, or just open the CSV, before
handing it to load_fxAnalystExternal.q.

HISTORICAL BACKFILL: --category fx-insights pages through
/news/c/fx-insights.html (page 1), /news/c/fx-insights/2, /3, ... - a
REAL, URL-addressable archive (confirmed live: page 2's own pagination
nav names 408 total pages), unlike fxstreet.com's client-side-only
"page 2/3" control (pure hash routing, no URL equivalent, and its real
API turned out to be gated behind a Cloudflare Turnstile human-
verification challenge - declined on principle, see this module's
README). --max-pages caps it for a smoke test; a full 408-page run is
slow (one request per listing page AND one per article) and belongs in
the background.

Usage:
  python scrape_exchangeratesuk.py --out ../data/external/exchangeratesuk_quotes.csv
  python scrape_exchangeratesuk.py --max-items 10        # smoke test
  python scrape_exchangeratesuk.py --category fx-insights --max-pages 5 --out backfill.csv
  python scrape_exchangeratesuk.py --category fx-insights --out backfill_full.csv   # full 408-page run
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

BASE = "https://www.exchangerates.org.uk"
LISTING = BASE + "/news"
OUTLET = "Exchange Rates UK"

# canonical bank/FX-firm name -> list of substrings that identify it in prose.
# Kept deliberately explicit (no fuzzy matching) - a miss just means the
# quote is dropped, which is the safe failure direction here.
BANK_ALIASES: dict[str, list[str]] = {
    "GoldmanSachs": ["Goldman Sachs", "Goldman"],
    "MUFG": ["MUFG"],
    "ING": ["ING"],
    "UBS": ["UBS"],
    "Danske Bank": ["Danske Bank", "Danske"],
    "Citi": ["Citigroup", "Citi"],
    "HSBC": ["HSBC"],
    "Barclays": ["Barclays"],
    "JPMorgan": ["JPMorgan", "J.P. Morgan", "JP Morgan"],
    "Nomura": ["Nomura"],
    "Deutsche Bank": ["Deutsche Bank"],
    "Rabobank": ["Rabobank"],
    "Societe Generale": ["Societe Generale", "Société Générale"],
    "BBVA": ["BBVA"],
    "TD Securities": ["TD Securities"],
    "Scotiabank": ["Scotiabank"],
    "CIBC Capital Markets": ["CIBC Capital Markets", "CIBC"],
    "Standard Chartered": ["Standard Chartered"],
    "Bank of America": ["Bank of America", "BofA"],
    "Credit Agricole": ["Credit Agricole", "Crédit Agricole"],
    "Nordea": ["Nordea"],
    "ANZ": ["ANZ"],
    "National Australia Bank": ["National Australia Bank", "NAB", "nabCapital"],
    "Commonwealth Bank of Australia": ["Commonwealth Bank of Australia", "CBA"],
    "OCBC Bank": ["OCBC Bank", "OCBC"],
    "Mizuho": ["Mizuho"],
    "MorganStanley": ["Morgan Stanley"],
    "Wells Fargo": ["Wells Fargo"],
    "Credit Suisse": ["Credit Suisse"],
    "UniCredit": ["UniCredit"],
    "Natixis": ["Natixis"],
    "BNPParibas": ["BNP Paribas"],
    "Jefferies": ["Jefferies"],
    "StoneX Group": ["StoneX"],
    "Convera": ["Convera"],
    "Monex USA": ["Monex USA", "Monex"],
    "Saxo": ["Saxo Bank", "Saxo"],
    "XTB": ["XTB"],
    "Absa Bank Ghana": ["Absa Bank Ghana", "Absa"],
    "LMAX Group": ["LMAX Group", "LMAX"],
    "Klarity FX": ["Klarity FX"],
    "Amundi US": ["Amundi"],
    "Brown Brothers Harriman": ["Brown Brothers Harriman"],
    "Investec": ["Investec"],
    "Westpac": ["Westpac"],
    "RBC Capital Markets": ["RBC Capital Markets", "RBC"],
    "SEB": ["SEB"],
    "DNB": ["DNB"],
    "Commerzbank": ["Commerzbank"],
}
# longest-alias-first so "Goldman Sachs" matches before the shorter "Goldman"
_ALIAS_LOOKUP: list[tuple[str, str]] = sorted(
    ((alias, canon) for canon, aliases in BANK_ALIASES.items() for alias in aliases),
    key=lambda t: -len(t[0]),
)

_ATTR_RE = re.compile(
    r"([A-Z][A-Za-z\u00c0-\u017f.\-]+(?:\s+[A-Z][A-Za-z\u00c0-\u017f.\-]+){0,3})"
    r"(,[^.]{0,160}?)?"
    r"\s+(?:says|say|said|adds|added|notes|noted)\s*:?\s*[\u201c\"]([^\u201d\"]{15,600})[\u201d\"]"
)

MAX_QUOTE_CHARS = 320

# report-heading words that otherwise look like a title-case "name" to the
# regex (e.g. "US Equities Weekly Rundown says: ...") - reject outright
# rather than risk attributing a report title to a person.
_GENERIC_NONPERSON_WORDS = {"Weekly", "Rundown", "Report", "Outlook", "Forecast", "Summary",
                            "Review", "Update", "Research", "Economics", "Strategy", "Desk",
                            "Overview", "Briefing", "Note", "Analysis", "Markets", "Insights"}


def bankAliasExact(subject: str) -> str | None:
    """A subject that IS itself a bank/firm name (e.g. "Crédit Agricole
    says: ...") resolves straight to that bank with analystName
    "Anonymous" - never gets treated as a person's name just because
    it's two capitalized words."""
    s = subject.strip()
    for alias, canon in _ALIAS_LOOKUP:
        if s == alias:
            return canon
    return None


_ALIAS_WORDS = {alias for alias, _ in _ALIAS_LOOKUP if " " not in alias}


def subjectContainsBankWord(words: list[str]) -> bool:
    """True if any INDIVIDUAL word of a multi-word "name" the regex
    captured is itself a bank name - confirmed live: a sentence boundary
    the regex doesn't know about ("...vs Sterling. Rabobank's view is
    ...") can merge a trailing word from one sentence with a bank name
    starting the next into a single bogus "name" like "Sterling.
    Rabobank". bankAliasExact only catches the subject being ENTIRELY a
    bank name; this catches it being PARTLY one, which real person names
    essentially never are - safer to drop the whole candidate than
    attribute it to anyone, named or "Anonymous"."""
    return any(w.strip(".,") in _ALIAS_WORDS for w in words)


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def resolveBank(context: str) -> str | None:
    for alias, canon in _ALIAS_LOOKUP:
        if alias in context:
            return canon
    return None


def fetchListing(page: int | None = None) -> list[str]:
    url = LISTING if page is None else f"{LISTING}?page={page}"
    html = common.get(url).text
    urls = sorted(set(re.findall(r'href="(/news/\d+/[^"]+\.html)"', html)))
    return [BASE + u for u in urls]


_CAT_LAST_PAGE_RE = re.compile(r'href="/news/c/[a-z-]+/(\d+)"')


def categoryPageUrl(category: str, page: int) -> str:
    return f"{BASE}/news/c/{category}.html" if page == 1 else f"{BASE}/news/c/{category}/{page}"


def fetchCategoryListing(category: str, maxPages: int | None = None) -> list[str]:
    """Real, URL-addressable pagination (confirmed live - unlike the
    plain /news page's `?page=` param, which silently returns the same
    content regardless of the number given, and unlike fxstreet.com's
    pure-client-side "page 2/3" control). Page 1 itself names the true
    last page in its own pagination nav; stop there (or at maxPages,
    whichever is smaller) rather than guessing."""
    page1Url = categoryPageUrl(category, 1)
    html = common.get(page1Url).text
    lastPages = [int(n) for n in _CAT_LAST_PAGE_RE.findall(html)]
    lastPage = max(lastPages) if lastPages else 1
    if maxPages is not None:
        lastPage = min(lastPage, maxPages)
    print(f"[{now_hms()}] {category!r} category: {lastPage} page(s) to fetch")

    urls: set[str] = set(BASE + u for u in re.findall(r'href="(/news/\d+/[^"]+\.html)"', html))
    for page in range(2, lastPage + 1):
        pageHtml = common.get(categoryPageUrl(category, page)).text
        newOnes = set(BASE + u for u in re.findall(r'href="(/news/\d+/[^"]+\.html)"', pageHtml))
        urls |= newOnes
        if page % 25 == 0 or page == lastPage:
            print(f"[{now_hms()}]  listing page {page}/{lastPage} ({len(urls)} distinct article(s) so far)")
    return sorted(urls)


def dateFromSlug(url: str) -> datetime | None:
    m = re.search(r"/news/\d+/(\d{4}-\d{2}-\d{2})-", url)
    if not m:
        return None
    try:
        return datetime.strptime(m.group(1), "%Y-%m-%d")
    except ValueError:
        # a handful of older slugs have a malformed date (e.g. a literal
        # "2021-19-10", month 19) - not worth guessing which of the two
        # trailing fields is the real day/month, so treat as undated
        # (excluded by the `if dateFromSlug(u)` filter in main()) rather
        # than crashing the whole 4,898-article run over one bad slug.
        return None


def extractJsonLd(html: str) -> dict:
    for m in re.finditer(r'<script type="application/ld\+json">(.*?)</script>', html, re.S):
        try:
            data = json.loads(m.group(1))
        except json.JSONDecodeError:
            continue
        graph = data.get("@graph", [data])
        for node in graph:
            if node.get("@type") == "NewsArticle":
                return node
    return {}


def currencyTagOf(article: dict) -> str:
    about = article.get("about") or []
    names = [a.get("alternateName", "") for a in about if isinstance(a, dict)]
    pairs = [n for n in names if "/" in n]
    if pairs:
        return pairs[0].replace("/", "")
    singles = [n for n in names if n and "/" not in n]
    return singles[0] if singles else ""


def bodyTextOf(html: str) -> str:
    html = re.sub(r"<script[^>]*>.*?</script>", " ", html, flags=re.S)
    html = re.sub(r"<style[^>]*>.*?</style>", " ", html, flags=re.S)
    text = re.sub(r"<[^>]+>", " ", html)
    text = (text.replace("&amp;", "&").replace("&#39;", "'").replace("&quot;", '"')
                .replace("&rsquo;", "\u2019").replace("&lsquo;", "\u2018")
                .replace("&rdquo;", "\u201d").replace("&ldquo;", "\u201c")
                .replace("&ndash;", "-").replace("&mdash;", "-").replace("&nbsp;", " "))
    return re.sub(r"\s+", " ", text)


def extractQuotes(text: str, context_window: int = 220) -> list[dict]:
    """Returns a list of {name, position, bank, quote} dicts, in order of
    appearance. See module docstring for the surname-resolution and
    bank-matching rules."""
    knownPeople: dict[str, tuple[str, str]] = {}  # surname.lower() -> (fullName, roleClause)
    out = []
    for m in _ATTR_RE.finditer(text):
        subject, roleClause, quote = m.group(1).strip(), (m.group(2) or "").strip(", ").strip(), m.group(3).strip()
        quote = quote[:MAX_QUOTE_CHARS]
        words = subject.split()
        contextStart = max(0, m.start() - context_window)
        context = text[contextStart:m.end(1)] + " " + roleClause

        directBank = bankAliasExact(subject)
        if directBank:
            # the "subject" IS a bank/firm name (e.g. "Crédit Agricole
            # says: ...") - never treat that as a person's name just
            # because it happens to be title-cased.
            out.append({"name": "Anonymous", "position": "", "bank": directBank, "quote": quote})
            continue

        if len(words) >= 2:
            if subjectContainsBankWord(words):
                # e.g. "Sterling. Rabobank" - a sentence boundary the
                # regex can't see merged two unrelated words into one
                # bogus "name" - drop rather than misattribute.
                continue
            if any(w in _GENERIC_NONPERSON_WORDS for w in words):
                # a report heading ("US Equities Weekly Rundown says:
                # ..."), not a person - drop it rather than misattribute.
                continue
            # a full name - register/refresh it, then resolve its bank
            surname = words[-1].lower()
            knownPeople[surname] = (subject, roleClause)
            bank = resolveBank(roleClause) or resolveBank(context)
            if not bank:
                continue
            out.append({"name": subject, "position": roleClause, "bank": bank, "quote": quote})
            continue

        surname = words[0].lower()
        if surname in knownPeople:
            fullName, roleClause0 = knownPeople[surname]
            bank = resolveBank(roleClause0) or resolveBank(context)
            if not bank:
                continue
            out.append({"name": fullName, "position": roleClause0, "bank": bank, "quote": quote})
            continue

        # not a known person - maybe the subject IS a bank name itself
        bank = resolveBank(subject) or resolveBank(context)
        if bank:
            out.append({"name": "Anonymous", "position": "", "bank": bank, "quote": quote})
    return out


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out", default="../data/external/exchangeratesuk_quotes.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on articles processed")
    p.add_argument("--since", default=None, help="YYYY-MM-DD - skip articles before this date (by URL date slug)")
    p.add_argument("--category", default=None,
                    help="e.g. fx-insights - page through /news/c/<category>/N for a full historical backfill "
                         "instead of just the current /news listing")
    p.add_argument("--max-pages", type=int, default=None, help="cap on category listing pages fetched (smoke test)")
    args = p.parse_args(argv)

    since = datetime.strptime(args.since, "%Y-%m-%d") if args.since else None

    if args.category:
        urls = fetchCategoryListing(args.category, maxPages=args.max_pages)
    else:
        print(f"[{now_hms()}] fetching {LISTING} ...")
        urls = fetchListing()
    urls = [u for u in urls if dateFromSlug(u) and (since is None or dateFromSlug(u) >= since)]
    urls.sort(key=dateFromSlug, reverse=True)
    if args.max_items is not None:
        urls = urls[: args.max_items]
    print(f"[{now_hms()}] {len(urls)} article(s) to scan")

    rows = []
    for i, url in enumerate(urls, 1):
        try:
            html = common.get(url).text
        except Exception as ex:  # noqa: BLE001 - keep going past one bad fetch
            print(f"[{now_hms()}]  skip (fetch failed: {ex}): {url}")
            continue
        article = extractJsonLd(html)
        dateStr = (article.get("datePublished") or "")[:10] or (dateFromSlug(url) or datetime.now()).strftime("%Y-%m-%d")
        currency = currencyTagOf(article)
        text = bodyTextOf(html)
        quotes = extractQuotes(text)
        for q in quotes:
            rows.append({
                "bank": q["bank"], "analystName": q["name"], "analystPosition": q["position"],
                "currency": currency, "quote": q["quote"], "citedOutlet": OUTLET,
                "citedDate": dateStr.replace("-", "."), "approxAge": "", "url": url,
            })
        if i % 20 == 0 or i == len(urls):
            print(f"[{now_hms()}] {i}/{len(urls)} scanned ({len(rows)} quote(s) found so far)")

    outPath = Path(args.out)
    outPath.parent.mkdir(parents=True, exist_ok=True)
    cols = ["bank", "analystName", "analystPosition", "currency", "quote", "citedOutlet", "citedDate", "approxAge", "url"]
    with open(outPath, "w", encoding="utf-8", newline="") as f:
        f.write("|".join(cols) + "\n")
        for r in rows:
            f.write("|".join(common.cleanField(str(r[c])) for c in cols) + "\n")

    print(f"[{now_hms()}] done: {len(rows)} candidate quote(s) -> {outPath}")
    print(f"[{now_hms()}] REVIEW before loading - this extraction is heuristic (see module docstring). "
          f"Load with: python ../q/load_fxAnalystExternal.q-equivalent, i.e.\n"
          f"  q load_fxAnalystExternal.q -stage {outPath.as_posix()} -db C:/data/fxResearch "
          f"-schema ../../../../schemas/schema_fxResearch.q -srctype ExchangeRatesUK")


if __name__ == "__main__":
    main()
