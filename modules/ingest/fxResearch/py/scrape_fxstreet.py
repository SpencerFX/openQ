#!/usr/bin/env python3
"""
scrape_fxstreet.py - pull analyst-quote attributions out of
fxstreet.com/news, focused specifically on articles whose URL slug ends
in a bank/FX-firm name (e.g. ".../bank-of-korea-policy-patience-case-
standard-chartered-202610161852", ".../fed-higher-yields-keep-
tightening-path-intact-nordea-202610161800") - FXStreet's convention
for a piece built entirely around one bank's research note, same
editorial pattern py/scrape_exchangeratesuk.py already handles for
exchangerates.org.uk. robots.txt checked first: `/news/<slug>` pages
are not disallowed for `User-agent: *` (only search/images/api/account
and a few paginated-archive path patterns are).

Feeds fxAnalystExternal (q/load_fxAnalystExternal.q -srctype FXStreet),
NOT fxAnalyst - FXStreet is a third-party aggregator paraphrasing bank
research, not the bank's own site, same category as the
exchangerates.org.uk rows already there.

DIFFERENT QUOTE STYLE FROM exchangerates.org.uk, SO A DIFFERENT
EXTRACTION STRATEGY: a bank-ending FXStreet article's byline is always
"FXStreet Insights Team" (site staff) and its JSON-LD carries no
`about`/`keywords` currency tags - checked directly against a live
sample. These pieces also don't consistently use a "Name says: ..."
attribution per quote the way exchangerates.org.uk does; instead they
string together several short double-quoted sentences straight from
the bank's note, with the ONE bank named only in the headline/URL slug,
confirmed against a live sample (zero "Name says:"-style regex matches,
but ten straight-quote marks bracketing short sentences). So this
script:
  1. Resolves the bank straight from the URL slug's trailing segment
     (reusing scrape_exchangeratesuk.py's BANK_ALIASES list) - far more
     reliable here than trying to infer it from body text, since the
     slug IS the ground truth for which bank's note the piece covers.
  2. Still tries the same named-individual "Name[, role] says: ..."
     regex first (imported from scrape_exchangeratesuk.py) in case a
     specific FXStreet piece DOES name a person right next to their
     quote - some do.
  3. Otherwise tries a SECOND named-individual pattern this site uses a
     lot instead: the person is introduced ONCE, up front, by role +
     name + reporting verb WITHOUT an immediately attached quote
     ("Standard Chartered economist Hunter Chan notes that China's Q3
     GDP rose...", confirmed directly against a live example) and the
     piece's actual quoted remarks follow several sentences later as
     their own standalone double-quoted paragraphs with NO per-quote
     attribution at all. extractIntroPerson() resolves the name+role
     from that one introductory sentence; every standalone quote found
     anywhere in the body is then attributed to that SAME person
     (reasonable here specifically because this module's whole bank-
     ending-URL population is, by the site's own editorial convention,
     one article built entirely around one bank's note - see the
     module docstring above) - a generous per-article cap, not the
     tight 2-quote one below, since these are a real named individual's
     own words, not a paraphrased institutional note.
  4. Falls back to plain double-quoted sentences (>= 40 chars, capped at
     2 per article, longest first) attributed to analystName="Anonymous"
     + the slug-resolved bank ONLY when no individual could be resolved
     at all - same convention as every other company-level (no
     individual named) quote already in fxAnalystExternal.
  5. Currency comes from common.mentionsOf() run on EACH quote
     individually (unlike exchangerates.org.uk, which had clean
     per-article JSON-LD currency tags to lean on instead) - blank if
     the quote itself names no currency/pair.

Usage:
  python scrape_fxstreet.py --out ../data/external/fxstreet_quotes.csv
  python scrape_fxstreet.py --max-items 10        # smoke test
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import unicodedata
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from scrape_exchangeratesuk import (  # noqa: E402
    BANK_ALIASES, _ATTR_RE, _GENERIC_NONPERSON_WORDS, bankAliasExact, resolveBank,
)

BASE = "https://www.fxstreet.com"
LISTING = BASE + "/news"
OUTLET = "FXStreet"
MAX_QUOTE_CHARS = 320
MAX_ANONYMOUS_QUOTES_PER_ARTICLE = 2  # a representative excerpt, not bulk reproduction of a short note
MAX_NAMED_QUOTES_PER_ARTICLE = 8      # a real named individual's own words - less reason to cap tightly
MIN_FALLBACK_QUOTE_CHARS = 40

# Three distinct intro-sentence shapes this site uses to name the ONE
# analyst an article is built around, confirmed directly against live
# examples - all three fired on different real articles in the same
# sitemap batch this scraper was tested against, so all three are kept
# (tried in this order, first match wins):
#   1. "<role> <Name> <verb>"      - "Standard Chartered economist Hunter
#      Chan notes that ..."  (role word immediately before the name)
#   2. "<Bank>'s <Name> <verb>"    - "ING's Francesco Pesole notes that
#      ...", "Standard Chartered's Christopher Graham discusses how ..."
#      (confirmed the MORE common shape across this sitemap batch - the
#      bank's own possessive, not a role word, introduces the name)
#   3. "<Name> at <Bank> <verb>"   - a less common but still-seen variant
# Patterns 2/3 build their bank-name alternation from the SAME
# BANK_ALIASES list bankFromUrl's own slug resolution already trusts,
# scoped to the one bank this article's URL slug already resolved to -
# never matched against a DIFFERENT bank's name, which would risk
# attributing one bank's analyst to a rival's article.
_NAME_RE = r"[A-Z][A-Za-zÀ-ſ.\-]+(?:\s+[A-Z][A-Za-zÀ-ſ.\-]+){0,3}"
_ROLE_WORDS = (r"(?:chief\s+fx\s+strategist|chief\s+economist|chief\s+strategist|"
               r"senior\s+economist|senior\s+strategist|senior\s+analyst|"
               r"head\s+of\s+research|head\s+of\s+fx\s+strategy|head\s+of\s+fx\s+research|"
               r"economist|strategist|analyst)")
_OPINION_VERBS = (r"(?:says|say|said|adds|added|notes|noted|explains|explained|"
                   r"writes|wrote|states|stated|argues|argued|comments|commented|"
                   r"believes|believed|cautions|cautioned|warns|warned|"
                   r"expects|expected|sees|seen|highlights|highlighted|"
                   r"forecasts|forecast|flags|flagged|maintains|maintained|"
                   r"suggests|suggested|thinks|thought|discusses|discussed)")
_INTRO_RE = re.compile(
    r"(" + _ROLE_WORDS + r")\s+(" + _NAME_RE + r")\s+" + _OPINION_VERBS + r"\b"
)


# Two name-extraction false-positive classes confirmed directly against
# this same sitemap batch, both needing a guard beyond
# _GENERIC_NONPERSON_WORDS (imported from scrape_exchangeratesuk.py,
# which already rejects generic REPORT-TITLE words like "Weekly"/
# "Outlook"):
#   - bodyTextOf() strips every tag, so the page's own byline boilerplate
#     ("FXStreet Insights Team FXStreet") sits as plain capitalized words
#     directly against a real name that immediately follows it with no
#     separating punctuation left for the regex to anchor on - the name
#     group's own "up to 4 capitalized words" span then greedily starts
#     at the boilerplate instead of the real name ("Team FXStreet
#     Francesco Pesole" instead of "Francesco Pesole"). Stripped by
#     dropping any LEADING word that's one of these known boilerplate
#     tokens, not by tightening the word count (a legitimate 4-word name
#     still needs that much room).
#   - a bank's own named publication/series ("Rabobank's Global Daily
#     notes that ...") has the exact shape of a possessive-intro match
#     but "Global Daily" is a report title, not a person - caught by
#     extending the generic-word reject list with report-series words
#     _GENERIC_NONPERSON_WORDS doesn't already carry.
_NAME_BOILERPLATE_WORDS = {"FXStreet", "Insights", "Team"}
_EXTRA_NONPERSON_WORDS = {"Daily", "Global", "Monthly", "Weekend", "Snapshot", "Watch"}


def _cleanName(name: str) -> str:
    words = name.split()
    while words and words[0] in _NAME_BOILERPLATE_WORDS:
        words = words[1:]
    return " ".join(words)


def _bankAliasAlt(bank: str) -> str:
    aliases = BANK_ALIASES.get(bank, [bank])
    return "|".join(re.escape(a) for a in sorted(set(aliases), key=len, reverse=True))


def _introPossessivePattern(bank: str) -> re.Pattern:
    return re.compile(
        r"(?:" + _bankAliasAlt(bank) + r")[’']s\s+(" + _NAME_RE + r")\s+" + _OPINION_VERBS + r"\b"
    )


def _introAtBankPattern(bank: str) -> re.Pattern:
    return re.compile(
        r"(" + _NAME_RE + r")\s+at\s+(?:" + _bankAliasAlt(bank) + r")\b[^.]{0,40}?" + _OPINION_VERBS + r"\b"
    )


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def _slugify(name: str) -> str:
    s = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode("ascii")
    s = re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")
    return s


# every bank alias, slugified, longest-first so "standard-chartered" is
# tried before any shorter accidental substring
_BANK_SLUGS: list[tuple[str, str]] = sorted(
    ((_slugify(alias), canon) for canon, aliases in BANK_ALIASES.items() for alias in aliases),
    key=lambda t: -len(t[0]),
)


def bankFromUrl(url: str) -> str | None:
    """The article slug (everything between /news/ and the trailing
    -<timestamp>) ends in a bank's slugified name -> that bank. Reusing
    this live example's own shape: .../policy-patience-case-standard-
    chartered-202610161852 -> slug ends in "-standard-chartered"."""
    m = re.search(r"/news/([a-z0-9-]+)-\d{12,}$", url)
    if not m:
        return None
    slug = m.group(1)
    for bankSlug, canon in _BANK_SLUGS:
        if slug == bankSlug or slug.endswith("-" + bankSlug):
            return canon
    return None


SITEMAP = BASE + "/sitemap-news.xml"


def fetchListing() -> list[str]:
    """The rendered /news page only ever carries ~10 articles server-side
    - its "page 2/3" control is pure client-side hash routing
    (href="#page-1") with no query-param or path equivalent (confirmed:
    /news?page=2 and /news/2 both just re-serve the same 10 items), and
    the JS call behind it isn't present in the static HTML to replicate.
    /sitemap-news.xml (named in robots.txt) covers a far wider recent
    window - 221 articles vs. 10 - with no such limit, so that's the
    real discovery source here."""
    xml = common.get(SITEMAP).text
    return sorted(set(re.findall(r'<loc>(https://www\.fxstreet\.com/news/[a-z0-9-]+-\d{12,})</loc>', xml)))


def extractJsonLdDate(html: str) -> str | None:
    for m in re.finditer(r'<script type="application/ld\+json">(.*?)</script>', html, re.S):
        try:
            data = json.loads(m.group(1))
        except json.JSONDecodeError:
            continue
        nodes = data.get("@graph", [data]) if isinstance(data, dict) else [data]
        for n in nodes:
            if isinstance(n, dict) and n.get("@type") in ("NewsArticle", "Article"):
                dt = n.get("datePublished")
                if dt:
                    return dt[:10]
    return None


def bodyTextOf(html: str) -> str:
    html = re.sub(r"<script[^>]*>.*?</script>", " ", html, flags=re.S)
    html = re.sub(r"<style[^>]*>.*?</style>", " ", html, flags=re.S)
    text = re.sub(r"<[^>]+>", " ", html)
    text = (text.replace("&amp;", "&").replace("&#39;", "'").replace("&quot;", '"')
                .replace("&rsquo;", "\u2019").replace("&lsquo;", "\u2018")
                .replace("&rdquo;", "\u201d").replace("&ldquo;", "\u201c")
                .replace("&ndash;", "-").replace("&mdash;", "-").replace("&nbsp;", " "))
    return re.sub(r"\s+", " ", text)


def extractNamedQuotes(text: str) -> list[dict]:
    """Same "Name[, role] says: ..." resolution as scrape_exchangeratesuk.py
    (full-name-then-surname-follow-up, generic-heading rejection) - tried
    first in case a specific piece names an individual."""
    knownPeople: dict[str, tuple[str, str]] = {}
    out = []
    for m in _ATTR_RE.finditer(text):
        subject, roleClause, quote = m.group(1).strip(), (m.group(2) or "").strip(", ").strip(), m.group(3).strip()
        quote = quote[:MAX_QUOTE_CHARS]
        words = subject.split()
        context = text[max(0, m.start() - 220):m.end(1)] + " " + roleClause

        if bankAliasExact(subject):
            continue  # a bank's own name, not a person - the slug-resolved bank covers this case
        if len(words) >= 2:
            if any(w in _GENERIC_NONPERSON_WORDS for w in words):
                continue
            surname = words[-1].lower()
            knownPeople[surname] = (subject, roleClause)
            bank = resolveBank(roleClause) or resolveBank(context)
            if bank:
                out.append({"name": subject, "position": roleClause, "bank": bank, "quote": quote})
            continue
        surname = words[0].lower()
        if surname in knownPeople:
            fullName, roleClause0 = knownPeople[surname]
            bank = resolveBank(roleClause0) or resolveBank(context)
            if bank:
                out.append({"name": fullName, "position": roleClause0, "bank": bank, "quote": quote})
    return out


_QUOTED_RE = re.compile(r'"([^"]{%d,%d})"' % (MIN_FALLBACK_QUOTE_CHARS, 600))


def _acceptName(name: str) -> bool:
    if not name:
        return False
    words = name.split()
    return not (bankAliasExact(name)
                or any(w in _GENERIC_NONPERSON_WORDS or w in _EXTRA_NONPERSON_WORDS for w in words))


def extractIntroPerson(text: str, bank: str) -> dict | None:
    """Resolves the one analyst this article is built around from its own
    introductory sentence, trying all three confirmed shapes (see the
    comment above _INTRO_RE) - independent of where any actual quote
    marks fall. Every captured name is run through `_cleanName` (strips
    leading byline boilerplate the regex has no punctuation left to
    anchor against) before `_acceptName`'s bankAliasExact/generic-word
    guards, which mirror scrape_exchangeratesuk.py's own
    extractNamedQuotes: a miss just means this returns None and the
    caller falls back to Anonymous, the same safe failure direction
    used everywhere else in this module."""
    m = _INTRO_RE.search(text)
    if m:
        role, name = m.group(1).strip(), _cleanName(m.group(2).strip())
        if _acceptName(name):
            return {"name": name, "position": role, "bank": bank}

    m = _introPossessivePattern(bank).search(text)
    if m:
        name = _cleanName(m.group(1).strip())
        if _acceptName(name):
            return {"name": name, "position": "", "bank": bank}

    m = _introAtBankPattern(bank).search(text)
    if m:
        name = _cleanName(m.group(1).strip())
        if _acceptName(name):
            return {"name": name, "position": "", "bank": bank}

    return None


def extractFallbackQuotes(text: str, bank: str, *, name: str = "Anonymous",
                          position: str = "", maxQuotes: int = MAX_ANONYMOUS_QUOTES_PER_ARTICLE) -> list[dict]:
    seen = set()
    candidates = []
    for m in _QUOTED_RE.finditer(text):
        q = m.group(1).strip()
        if q in seen:
            continue
        seen.add(q)
        candidates.append(q)
    candidates.sort(key=len, reverse=True)
    return [{"name": name, "position": position, "bank": bank, "quote": q[:MAX_QUOTE_CHARS]}
            for q in candidates[:maxQuotes]]


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out", default="../data/external/fxstreet_quotes.csv")
    p.add_argument("--max-items", type=int, default=None, help="smoke-test cap on articles processed")
    args = p.parse_args(argv)

    print(f"[{now_hms()}] fetching {LISTING} ...")
    allUrls = fetchListing()
    bankUrls = [(u, bankFromUrl(u)) for u in allUrls]
    bankUrls = [(u, b) for u, b in bankUrls if b]
    print(f"[{now_hms()}] {len(allUrls)} article(s) on the listing, "
          f"{len(bankUrls)} end in a recognised bank name")
    if args.max_items is not None:
        bankUrls = bankUrls[: args.max_items]

    rows = []
    for i, (url, bank) in enumerate(bankUrls, 1):
        try:
            html = common.get(url).text
        except Exception as ex:  # noqa: BLE001 - keep going past one bad fetch
            print(f"[{now_hms()}]  skip (fetch failed: {ex}): {url}")
            continue
        dateStr = extractJsonLdDate(html) or datetime.now().strftime("%Y-%m-%d")
        text = bodyTextOf(html)
        quotes = extractNamedQuotes(text)
        if not quotes:
            introPerson = extractIntroPerson(text, bank)
            if introPerson:
                quotes = extractFallbackQuotes(text, bank, name=introPerson["name"],
                                                position=introPerson["position"],
                                                maxQuotes=MAX_NAMED_QUOTES_PER_ARTICLE)
            else:
                quotes = extractFallbackQuotes(text, bank)
        for q in quotes:
            currencies = common.mentionsOf(q["quote"])
            currency = sorted(currencies)[0] if currencies else ""
            rows.append({
                "bank": q["bank"], "analystName": q["name"], "analystPosition": q["position"],
                "currency": currency, "quote": q["quote"], "citedOutlet": OUTLET,
                "citedDate": dateStr.replace("-", "."), "approxAge": "", "url": url,
            })
        print(f"[{now_hms()}] [{bank}] {url.rsplit('/', 1)[-1][:60]} -> {len(quotes)} quote(s)")

    outPath = Path(args.out)
    outPath.parent.mkdir(parents=True, exist_ok=True)
    cols = ["bank", "analystName", "analystPosition", "currency", "quote", "citedOutlet", "citedDate", "approxAge", "url"]
    with open(outPath, "w", encoding="utf-8", newline="") as f:
        f.write("|".join(cols) + "\n")
        for r in rows:
            f.write("|".join(common.cleanField(str(r[c])) for c in cols) + "\n")

    print(f"[{now_hms()}] done: {len(rows)} candidate quote(s) -> {outPath}")
    print(f"[{now_hms()}] REVIEW before loading, then:\n"
          f"  q load_fxAnalystExternal.q -stage {outPath.as_posix()} -db C:/data/fxResearch "
          f"-schema ../../../../schemas/schema_fxResearch.q -srctype FXStreet")


if __name__ == "__main__":
    main()
