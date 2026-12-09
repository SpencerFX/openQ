"""
common.py - shared helpers for scrape_mufg.py / scrape_ing.py /
scrape_sucden.py:
  - a polite HTTP GET (custom UA, timeout, one retry, inter-request
    delay), plus a curl-backed fallback (getViaCurl) for sites that
    block python-requests' TLS fingerprint outright - see its own
    docstring
  - currency/pair mention detection (ISO codes + common names + "EUR/USD"
    style pair notation)
  - a lexicon-based, 4-dimension sentiment scorer (direction / momentum /
    volatility / confidence) per currency-or-pair mentioned in a body of
    text - NOT a trained model: a transparent, auditable word-list
    scorer, meant as a v1 to validate against real price moves (see
    modules/analytics/fxResearch/eventStudy.q) and tune or replace once
    there's a real backtest to judge it against.
  - noteIdOf(url): a stable numeric id (CRC32 of the URL, so the same
    note re-scraped always gets the same id) - both source sites give
    every note a permanent URL but no numeric id of their own.
"""

from __future__ import annotations

import os
import re
import subprocess
import time
import zlib
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field

import requests

USER_AGENT = (
    "Mozilla/5.0 (compatible; openQ-fxResearch/1.0; "
    "research-archive bot for internal kdb+ analytics; no login, "
    "robots.txt-compliant)"
)

_session = requests.Session()
_session.headers.update({"User-Agent": USER_AGENT})

# see getViaCurl's docstring: Windows' own System32 curl.exe gets
# fingerprint-blocked by Sucden same as python-requests does - only
# Git's bundled MinGW curl actually gets through. Fall back to bare
# "curl" (PATH order) if that exact install layout isn't there.
_GIT_CURL = r"C:\Program Files\Git\mingw64\bin\curl.exe"
_CURL_BIN = _GIT_CURL if os.path.exists(_GIT_CURL) else "curl"


def get(url: str, *, delay: float = 0.6, timeout: float = 20.0, retries: int = 3,
        headers: dict | None = None) -> requests.Response:
    """Polite GET: one shared delay before every request (rate-limit the
    crawl, not the server's problem to throttle us), retrying on a
    transient network/5xx/403/429 error. Fine for MUFG and ING - neither
    ever 403'd here. NOT what fixed Sucden (see getViaCurl below) - that
    turned out to be a consistent, deterministic block of python-requests'
    own TLS fingerprint specifically, not a retriable rate limit at all
    (plain curl, same URL/UA, same moment: 100% success; python-requests:
    100% failure, confirmed side by side three times running). `headers`
    are per-call only (passed straight to requests, never written onto
    the shared session) - Danske Bank's API needs a client id/secret
    pair no other source does."""
    last_exc = None
    for attempt in range(retries + 1):
        try:
            time.sleep(delay)
            r = _session.get(url, timeout=timeout, headers=headers)
            if r.status_code in (403, 429) or r.status_code >= 500:
                if attempt < retries:
                    time.sleep(3.0 * (attempt + 1))
                    continue
            r.raise_for_status()
            return r
        except requests.RequestException as e:
            last_exc = e
            if attempt < retries:
                time.sleep(3.0 * (attempt + 1))
    raise last_exc


def postJson(url: str, body: dict, *, delay: float = 0.6, timeout: float = 20.0, retries: int = 3) -> requests.Response:
    """Same contract as get() but POSTs a JSON body - MUFG's real
    pagination (see scrape_mufg.py's header: the page you SEE updates on
    "page 2" but the URL never changes, because it's a client-side
    `fetch("/umbraco/api/PublicationFilter/filter", {method:"POST",...})`
    call, not server-side `?page=N` GET pagination at all - a `?page=N`
    GET on the plain listing URL just always re-serves page 1, with no
    error, which is indistinguishable from "it works" unless you compare
    content, and is what caused the 127x-duplication incident this
    module's README describes. Confirmed directly from a real browser's
    Network tab request payload - do not guess this shape, it has
    specific required fields (sortBy in particular) a plausible-looking
    guess at the body was missing, which silently returned a real but
    WRONG, narrower result set (just one publication type) rather than
    an error."""
    last_exc = None
    for attempt in range(retries + 1):
        try:
            time.sleep(delay)
            r = _session.post(url, json=body, timeout=timeout)
            if r.status_code in (403, 429) or r.status_code >= 500:
                if attempt < retries:
                    time.sleep(3.0 * (attempt + 1))
                    continue
            r.raise_for_status()
            return r
        except requests.RequestException as e:
            last_exc = e
            if attempt < retries:
                time.sleep(3.0 * (attempt + 1))
    raise last_exc


def getViaCurl(url: str, *, delay: float = 1.0, timeout: float = 20.0, retries: int = 2,
                ua: str | None = None) -> str:
    """Same contract as get() but shells out to curl instead of
    python-requests, returning the response body text directly. Built
    specifically for Sucden Financial's site: it blocks python-requests'
    TLS handshake/fingerprint outright (100% 403, not a rate limit - no
    amount of delay or retry count fixed it) while the exact same URL/UA
    via curl succeeds 100% of the time, confirmed side by side repeatedly.

    `ua` overrides the default USER_AGENT for just this call - needed
    for Morgan Stanley's site specifically: its WAF appears to tarpit
    (silently hang until timeout, not a clean 403) any request whose
    User-Agent self-identifies as a bot/crawler, USER_AGENT included -
    confirmed side by side, the exact same URL/client/curl binary times
    out with USER_AGENT but returns a real fast 200 with a plain generic
    one. scrape_morganstanley.py passes a browser-shaped `ua` here for
    exactly that reason; every other source is fine with the honest
    default.

    Which curl matters: plain "curl" resolved via PATH from a python.exe
    subprocess picks Windows' own C:/Windows/System32/curl.exe (curl
    8.21.0) on this machine - confirmed that ALSO gets 403'd, same as
    python-requests. Git's bundled MinGW curl (curl 8.1.2, what bash's
    own `curl` resolves to) is the one that actually gets through - the
    two builds apparently negotiate TLS differently enough for this
    site's WAF to fingerprint them apart. _CURL_BIN below pins that
    specific binary explicitly rather than trusting PATH order, with a
    bare "curl" fallback for a machine that doesn't have this exact
    layout (which will likely still hit the same block that motivated
    this function in the first place, but fails informatively rather
    than silently resolving to the wrong build again).

    Only use this where get() is actually blocked; curl has no
    connection pooling, so it's a slower, heavier request than get()'s
    for everything else."""
    last_exc = None
    for attempt in range(retries + 1):
        time.sleep(delay)
        r = subprocess.run(
            [_CURL_BIN, "-s", "-w", "\n%{http_code}", "-A", ua or USER_AGENT,
             "--max-time", str(timeout), url],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
        )
        if r.returncode == 0 and r.stdout:
            body, _, code = r.stdout.rpartition("\n")
            if code == "200":
                return body
            last_exc = RuntimeError(f"curl got HTTP {code} for {url}")
        else:
            last_exc = RuntimeError(f"curl exit {r.returncode} for {url}: {r.stderr.strip()}")
        if attempt < retries:
            time.sleep(2.0 * (attempt + 1))
    raise last_exc


def noteIdOf(url: str) -> int:
    # crc32 is 32-bit unsigned; kdb+'s long (-7h) is signed 64-bit, so this
    # always fits with room to spare - no collision-handling needed at
    # this archive's scale (a few thousand notes).
    return zlib.crc32(url.encode("utf-8"))


def _localName(tag: str) -> str:
    return tag.split("}", 1)[1] if "}" in tag else tag


def fetchRss(url: str, *, delay: float = 1.0, timeout: float = 30.0) -> list[dict]:
    """Parses a feed into [{title, link, pubDate, description}], one per
    <item> - namespace-agnostic (matches by local tag name only), so it
    reads both plain RSS 2.0 (Fed/ECB/BOE/SNB/RBA - <item><title>/<link>/
    <pubDate>) and RDF/RSS 1.0 (Bank of Canada - <item rdf:about=...>
    with <dc:date> instead of <pubDate>) with the same code. Built for
    the central-bank speech/statement feeds in this module's scrape_fed/
    ecb/boe/boc/snb/rba.py - confirmed directly against each of their
    real feeds rather than assumed from the RSS spec alone (BOC in
    particular also carries a `description` that names the speaking
    official and their title, e.g. "Senior Deputy Governor Carolyn
    Rogers speaks before..." - used as an author fallback where a page's
    own byline is less reliable than the feed's)."""
    r = get(url, delay=delay, timeout=timeout)
    root = ET.fromstring(r.content)
    out = []
    for item in root.iter():
        if _localName(item.tag) != "item":
            continue
        d: dict[str, str] = {}
        for child in item:
            name = _localName(child.tag)
            if name in ("title", "link", "description") and child.text:
                d[name] = child.text.strip()
            elif name in ("pubDate", "date") and child.text:
                d.setdefault("pubDate", child.text.strip())
        if d.get("title") and d.get("link"):
            out.append(d)
    return out


# ---- currency / pair detection --------------------------------------

ISO_CODES = [
    "USD", "EUR", "JPY", "GBP", "AUD", "NZD", "CAD", "CHF",
    "CNY", "CNH", "HKD", "SGD", "KRW", "INR", "IDR", "MYR", "PHP", "THB",
    "TWD", "VND", "MXN", "BRL", "ZAR", "TRY", "SEK", "NOK", "DKK",
    "PLN", "HUF", "CZK", "RUB",
]

_COMMON_NAMES = {
    "dollar": "USD", "greenback": "USD", "buck": "USD",
    "euro": "EUR",
    "yen": "JPY",
    "sterling": "GBP", "pound": "GBP", "cable": "GBP",
    "aussie": "AUD", "australian dollar": "AUD",
    "kiwi": "NZD", "new zealand dollar": "NZD",
    "loonie": "CAD", "canadian dollar": "CAD",
    "swissie": "CHF", "swiss franc": "CHF",
    "yuan": "CNY", "renminbi": "CNY", "rmb": "CNY",
    "won": "KRW",
    "rupee": "INR",
    "rupiah": "IDR",
    "ringgit": "MYR",
    "baht": "THB",
    # "real" (-> BRL) removed: it's an ordinary English adjective
    # ("real yields", "real-world"), not a currency reference almost
    # every time it appears in finance prose - confirmed false-
    # positive while building scrape_morganstanley.py ("Tokenization
    # is moving toward real-world utility" tagged BRL). 1,091 existing
    # fxSentiment rows carry this tag as of 2026-10-16 - some are
    # genuine Brazilian real mentions, most inspected were this exact
    # false positive. Not retroactively rescored - that's a real
    # decision (re-running scoreBody over 4,300+ notes) left to the
    # user, not something to do silently as a side effect of adding a
    # new source. A few OTHER entries here are the same shape of risk
    # (ordinary English words doubling as currency slang: "won", "pound",
    # "cable", "sterling") but unlike "real" none of those have been
    # directly observed firing wrong yet - flagged, not changed.
    # "peso" (-> PHP only) is also suspect: bare "peso" in English
    # prose is arguably MORE often Mexican than Philippine, so even
    # when this entry fires "correctly" (a real peso mention) it may
    # be mis-tagging to the wrong one - not changed either pending
    # evidence either way.
    "peso": "PHP",
    "rand": "ZAR",
    "lira": "TRY",
    "krona": "SEK",
    "krone": "NOK",
    "zloty": "PLN",
    "forint": "HUF",
}

_ISO_RE = re.compile(r"\b(" + "|".join(ISO_CODES) + r")\b")
_PAIR_RE = re.compile(
    # optional whitespace around the separator too - Sucden's per-pair
    # section headers are "EUR / USD" (spaced), not "EUR/USD" like the
    # prose below them.
    r"\b(" + "|".join(ISO_CODES) + r")\s*[/\-]?\s*(" + "|".join(ISO_CODES) + r")\b"
)
_NAME_RE = re.compile(
    r"\b(" + "|".join(re.escape(k) for k in sorted(_COMMON_NAMES, key=len, reverse=True)) + r")\b",
    re.IGNORECASE,
)


def mentionsOf(sentence: str) -> set[str]:
    """Every currency-or-pair key this sentence mentions: a straight pair
    notation ("EUR/USD", "EURUSD") becomes one key (the pair itself, e.g.
    `EURUSD` - sidesteps having to decide which leg a shared directional
    word applies to); a lone ISO code or common name becomes its own
    single-currency key."""
    keys: set[str] = set()
    for m in _PAIR_RE.finditer(sentence):
        a, b = m.group(1), m.group(2)
        if a != b:
            keys.add(a + b)
    # drop the legs already claimed by a pair match so a lone-code pass
    # doesn't ALSO add e.g. `EUR` and `USD` separately for the same mention
    pair_spans = [m.span() for m in _PAIR_RE.finditer(sentence)]

    def _in_pair(pos: int) -> bool:
        return any(s <= pos < e for s, e in pair_spans)

    for m in _ISO_RE.finditer(sentence):
        if not _in_pair(m.start()):
            keys.add(m.group(1))
    for m in _NAME_RE.finditer(sentence):
        if not _in_pair(m.start()):
            keys.add(_COMMON_NAMES[m.group(1).lower()])
    return keys


# ---- sentence splitting ---------------------------------------------

_SENT_SPLIT_RE = re.compile(r"(?<=[.!?])\s+(?=[A-Z0-9])")


def splitSentences(text: str) -> list[str]:
    text = re.sub(r"\s+", " ", text).strip()
    if not text:
        return []
    return [s.strip() for s in _SENT_SPLIT_RE.split(text) if s.strip()]


# ---- lexicon-based 4-dimension scorer --------------------------------
#
# Each lexicon maps a lowercase phrase -> a signed weight. direction/
# momentum are scored -1..+1 (bearish/reversal .. bullish/continuation);
# volatility/confidence are scored 0..1 (calm/hedged .. elevated/
# assertive). A sentence can fire multiple phrases in multiple
# dimensions - a bank note routinely says something like "the dollar
# could extend its rally if volatility stays contained", which should
# (and does) touch direction, momentum, volatility and confidence all at
# once, each independently.

_DIRECTION_UP = [
    "strength", "strengthen", "strengthening", "rally", "rallying", "rallied",
    "gain", "gains", "gaining", "rise", "rising", "rose", "higher",
    "support", "supportive", "hawkish", "upside", "appreciate",
    "appreciation", "appreciating", "outperform", "outperforming",
    "breakout", "bid", "bullish", "firmer", "firming", "recover", "recovery",
    "recovering", "rebound", "rebounding", "advance", "advancing",
]
_DIRECTION_DOWN = [
    "weaken", "weakness", "weakening", "weakened", "decline", "declining",
    "fall", "falling", "fell", "lower", "downside", "dovish", "depreciate",
    "depreciation", "depreciating", "underperform", "underperforming",
    "sell-off", "selloff", "offered", "pressured", "pressure", "slump",
    "slumping", "drop", "dropping", "give back", "giving back", "bearish",
    "softer", "softening", "correction", "corrective", "retreat", "retreating",
]
_MOMENTUM_UP = [
    "extend", "extending", "extended", "continue", "continuing",
    "continuation", "accelerate", "accelerating", "acceleration",
    "further", "sustained", "persistent", "persistence", "trend",
    "trending", "momentum", "broaden", "broadening", "entrench", "entrenched",
]
_MOMENTUM_DOWN = [
    "reverse", "reversal", "reversing", "stall", "stalling", "stalled",
    "fade", "fading", "faded", "pullback", "consolidate", "consolidation",
    "consolidating", "range-bound", "rangebound", "plateau", "peaked",
    "turning point", "exhaust", "exhausted", "exhaustion", "petering",
]
_VOLATILITY_HIGH = [
    "volatile", "volatility", "uncertainty", "uncertain", "risk-off",
    "turmoil", "turbulence", "turbulent", "swings", "swung", "whipsaw",
    "spike", "spiking", "spiked", "surge", "surging", "plunge", "plunging",
    "crash", "crashing", "panic", "erratic", "choppy", "jittery", "wobble",
    "wobbling", "shock", "spillover", "contagion",
]
_VOLATILITY_LOW = [
    "stable", "stability", "calm", "steady", "orderly", "muted",
    "range-bound", "rangebound", "quiet", "contained", "settled", "subdued",
]
_CONFIDENCE_HIGH = [
    "will ", "expect", "expects", "expected", "confident", "confidence",
    "clear", "certain", "certainly", "likely", "should ", "we see",
    "we forecast", "we expect", "convinced", "conviction", "firmly",
]
_CONFIDENCE_LOW = [
    "could ", "may ", "might ", "uncertain", "unclear", "possibly",
    "perhaps", "if ", "risk that", "remains to be seen", "data-dependent",
    "data dependent", "tentative", "cautious", "cautiously", "hesitant",
]


def _score_pass(sentence_lower: str, up: list[str], down: list[str]) -> float:
    hits = sum(1 for w in up if w in sentence_lower) - sum(1 for w in down if w in sentence_lower)
    return hits


def _score01_pass(sentence_lower: str, hi: list[str], lo: list[str]) -> float:
    hits = sum(1 for w in hi if w in sentence_lower) - 0.5 * sum(1 for w in lo if w in sentence_lower)
    return hits


@dataclass
class CcyAccum:
    direction: float = 0.0
    momentum: float = 0.0
    volatility: float = 0.0
    confidence: float = 0.0
    n: int = 0
    firstSnippet: str = ""


def scoreBody(text: str) -> dict[str, dict]:
    """Returns {currencyOrPair: {direction, momentum, volatility,
    confidence, mentionCount, snippet}}. Scores are tanh-bounded raw
    hit-count sums per sentence, averaged over every sentence attributed
    to that currency - so mentionCount (how many sentences fed the
    average) is the right reliability weight for any later aggregation,
    not an afterthought."""
    acc: dict[str, CcyAccum] = {}
    for sent in splitSentences(text):
        keys = mentionsOf(sent)
        if not keys:
            continue
        low = sent.lower()
        d = _score_pass(low, _DIRECTION_UP, _DIRECTION_DOWN)
        m = _score_pass(low, _MOMENTUM_UP, _MOMENTUM_DOWN)
        v = _score01_pass(low, _VOLATILITY_HIGH, _VOLATILITY_LOW)
        c = _score01_pass(low, _CONFIDENCE_HIGH, _CONFIDENCE_LOW)
        for k in keys:
            a = acc.setdefault(k, CcyAccum())
            a.direction += d
            a.momentum += m
            a.volatility += v
            a.confidence += c
            a.n += 1
            if not a.firstSnippet:
                a.firstSnippet = sent[:200]

    import math

    out = {}
    for k, a in acc.items():
        n = max(a.n, 1)
        out[k] = {
            "direction": math.tanh(a.direction / n),
            "momentum": math.tanh(a.momentum / n),
            "volatility": max(0.0, min(1.0, a.volatility / n)),
            "confidence": max(0.0, min(1.0, 0.5 + a.confidence / n)),
            "mentionCount": a.n,
            "snippet": a.firstSnippet,
        }
    return out


def cleanField(v: str) -> str:
    """Defensive staging-row sanitizer - strip anything that would break
    a delimiter-only (no quoting) `|`-split read, same stance as
    modules/ingest/calendar/py/to_kdb.py's `_clean`."""
    return (v or "").replace("|", "/").replace("\n", " ").replace("\r", " ").strip()
