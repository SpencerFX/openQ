#!/usr/bin/env python3
"""
exchanges.py

Registry of the per-exchange facts the m1 ingest scripts need, keyed by the
symbol that goes in eq_m1_yfinance's `exchange` column:

    key           kdb `exchange value / --exchange argument
    name          human label
    tz            IANA timezone for barTime (tz-stripped) and session gating
    poll_start    local (h, m) to begin polling  (a little before the open)
    poll_end      local (h, m) to stop polling   (a little after the close)
    yahoo_suffix  appended to the native code for the Yahoo ticker
    to_yahoo()    native listing code  -> Yahoo ticker
    build_universe(args) -> DataFrame  (>=1 column `ticker`, plus code/name/... where known)

Add an exchange by appending one ExchangeSpec to EXCHANGES with a
build_universe callable; the four m1_*.py scripts pick everything else up
from here.

Deps: pandas (+ openpyxl for the HKEX universe).
"""

from __future__ import annotations

import csv
import io
import sys
import urllib.request
from dataclasses import dataclass
from datetime import time as _time
from typing import Callable, Optional

import pandas as pd

_UA = {"User-Agent": "Mozilla/5.0 (openQ m1 ingest)"}


def _get(url: str, timeout: int = 60) -> bytes:
    with urllib.request.urlopen(urllib.request.Request(url, headers=_UA), timeout=timeout) as r:
        return r.read()


# --------------------------------------------------------------------------- #
# spec                                                                       #
# --------------------------------------------------------------------------- #
@dataclass(frozen=True)
class ExchangeSpec:
    key: str
    name: str
    tz: str
    poll_start: tuple[int, int]
    poll_end: tuple[int, int]
    yahoo_suffix: str
    _to_yahoo: Callable[["ExchangeSpec", str], str]
    _universe: Callable[["ExchangeSpec", Optional[object]], pd.DataFrame]
    table: str = "eq_m1_yfinance"   # kdb table this exchange's bars land in;
                                    # every venue currently shares eq_m1_yfinance
                                    # (distinguished by the `exchange column) -
                                    # override only to route one to its own table
    exchange_value: str = ""        # value written to the kdb `exchange column;
                                    # "" -> use `key (the usual case)
    _to_sym: Optional[Callable[["ExchangeSpec", str], str]] = None
    # maps a Yahoo ticker -> the symbol stored on disk (parquet filename / kdb
    # `sym). None -> identity. Override to normalise, e.g. FX drops the "=X"
    # so EURUSD=X is saved as EURUSD.

    def to_yahoo(self, code: str) -> str:
        return self._to_yahoo(self, code)

    def to_sym(self, yahoo_ticker: str) -> str:
        return yahoo_ticker if self._to_sym is None else self._to_sym(self, yahoo_ticker)

    @property
    def exch(self) -> str:
        return self.exchange_value or self.key

    def build_universe(self, args=None) -> pd.DataFrame:
        df = self._universe(self, args)
        if "ticker" not in df.columns or df.empty:
            raise SystemExit(f"{self.key}: universe builder produced no tickers")
        return df.drop_duplicates(subset="ticker").reset_index(drop=True)

    def tickers_filename(self) -> str:
        # relative to modules/ingest/yfinance/ : one CSV per exchange under exchanges/
        return f"exchanges/{self.key}_tickers.csv"

    def poll_window(self) -> tuple[_time, _time]:
        return _time(*self.poll_start), _time(*self.poll_end)


# --------------------------------------------------------------------------- #
# ticker formatting                                                          #
# --------------------------------------------------------------------------- #
def _yahoo_hk(spec: ExchangeSpec, code: str) -> str:
    return f"{int(str(code).strip()):04d}{spec.yahoo_suffix}"


def _yahoo_plain(spec: ExchangeSpec, code: str) -> str:
    # US tickers: Yahoo uses '-' where the listing feeds use '.' / '$'
    return str(code).strip().upper().replace(".", "-").replace("$", "-") + spec.yahoo_suffix


def _yahoo_suffix_only(spec: ExchangeSpec, code: str) -> str:
    return str(code).strip().upper() + spec.yahoo_suffix


def _sym_drop_suffix_x(spec: ExchangeSpec, yahoo_ticker: str) -> str:
    # Yahoo FX spot tickers are "<PAIR>=X" (EURUSD=X); store the bare pair.
    t = str(yahoo_ticker).strip()
    return t[:-2] if t.upper().endswith("=X") else t


# --------------------------------------------------------------------------- #
# universe builders                                                          #
# --------------------------------------------------------------------------- #
_HKEX_LOS = "https://www.hkex.com.hk/eng/services/trading/securities/securitieslists/ListOfSecurities.xlsx"
_HKEX_KEEP_DEFAULT = {"Equity"}


def _universe_hkex(spec: ExchangeSpec, args) -> pd.DataFrame:
    keep = set(_HKEX_KEEP_DEFAULT)
    if getattr(args, "include_reits", False):
        keep.add("Real Estate Investment Trusts")
    if getattr(args, "include_trust", False):
        keep.add("Trust")
    if getattr(args, "include_etp", False):
        keep.add("Exchange Traded Products")
    url = getattr(args, "url", None) or _HKEX_LOS
    df = pd.read_excel(io.BytesIO(_get(url)), sheet_name=0, header=2, dtype=str)
    df.columns = [str(c).strip() for c in df.columns]
    df = df.rename(columns={
        "Stock Code": "code", "Name of Securities": "name",
        "Category": "category", "Sub-Category": "subcategory", "Board Lot": "board_lot",
    })
    df = df[df["code"].notna() & df["code"].str.strip().str.len().gt(0)]
    df = df[df["category"].isin(keep)]
    df["code"] = df["code"].str.strip()
    df["ticker"] = df["code"].map(lambda c: spec.to_yahoo(c))
    df["name"] = df["name"].str.strip()
    df["subcategory"] = df.get("subcategory", "").fillna("").str.strip()
    df["board_lot"] = df.get("board_lot", "").fillna("").str.replace(",", "", regex=False).str.strip()
    return df[["ticker", "code", "name", "subcategory", "board_lot"]].sort_values("code")


_NASDAQ_LISTED = "https://www.nasdaqtrader.com/dynamic/SymDir/nasdaqlisted.txt"
_OTHER_LISTED = "https://www.nasdaqtrader.com/dynamic/SymDir/otherlisted.txt"


def _pipe_rows(url: str) -> list[dict]:
    txt = _get(url).decode("utf-8", "replace")
    lines = [ln for ln in txt.splitlines() if ln and not ln.startswith("File Creation Time")]
    return list(csv.DictReader(io.StringIO("\n".join(lines)), delimiter="|"))


def _us_common(rows, code_col, keep_row, include_etfs):
    out = []
    for r in rows:
        if r.get("Test Issue", "").strip() == "Y":
            continue
        if not include_etfs and r.get("ETF", "").strip() == "Y":
            continue
        if not keep_row(r):
            continue
        code = r[code_col].strip()
        if code:
            out.append({"code": code, "name": r.get("Security Name", "").strip()})
    return out


def _universe_nasdaq(spec: ExchangeSpec, args) -> pd.DataFrame:
    inc = getattr(args, "include_etfs", False)
    rows = _us_common(_pipe_rows(_NASDAQ_LISTED), "Symbol", lambda r: True, inc)
    df = pd.DataFrame(rows)
    df["ticker"] = df["code"].map(lambda c: spec.to_yahoo(c))
    return df[["ticker", "code", "name"]].sort_values("code")


def _universe_nyse(spec: ExchangeSpec, args) -> pd.DataFrame:
    inc = getattr(args, "include_etfs", False)
    rows = _us_common(_pipe_rows(_OTHER_LISTED), "ACT Symbol",
                      lambda r: r.get("Exchange", "").strip() == "N", inc)
    df = pd.DataFrame(rows)
    df["ticker"] = df["code"].map(lambda c: spec.to_yahoo(c))
    return df[["ticker", "code", "name"]].sort_values("code")


_JPX_LIST = "https://www.jpx.co.jp/markets/statistics-equities/misc/tvdivq0000001vg2-att/data_j.xlsx"


def _universe_jpx(spec: ExchangeSpec, args) -> pd.DataFrame:
    """JPX 'listed issues' file (data_j.xlsx - JPX switched this from .xls
    to .xlsx at the same resource ID at some point; confirmed by checking
    the real page, not guessed). Fixed positional layout: 0 date, 1 code,
    2 name, 3 market/product segment, 4-9 sector/scale. Keep the
    domestic-stock segments (Prime / Standard / Growth, all tagged with
    the substring 内国株式); drop ETF/ETN, REIT, PRO Market, foreign."""
    url = getattr(args, "url", None) or _JPX_LIST
    raw = pd.read_excel(io.BytesIO(_get(url)), dtype=str)   # needs openpyxl for .xlsx
    raw = raw.rename(columns={raw.columns[1]: "code", raw.columns[2]: "name",
                              raw.columns[3]: "segment"})
    raw = raw[raw["code"].notna() & raw["code"].str.strip().str.len().gt(0)]
    if not getattr(args, "all_segments", False):
        raw = raw[raw["segment"].astype(str).str.contains("内国株式", na=False)]
    raw["code"] = raw["code"].str.strip()
    raw["ticker"] = raw["code"].map(lambda c: spec.to_yahoo(c))
    raw["name"] = raw["name"].str.strip()
    raw["subcategory"] = raw["segment"].str.strip()
    return raw[["ticker", "code", "name", "subcategory"]].sort_values("code")


def _universe_lse(spec: ExchangeSpec, args) -> pd.DataFrame:
    src = getattr(args, "universe_file", None)
    if not src:
        raise SystemExit(
            "lse: pass --universe-file <csv> with a `code column (LSE TIDM), e.g. exported "
            "from https://www.londonstockexchange.com/reports?tab=instruments"
        )
    df = pd.read_csv(src, dtype=str)
    col = next((c for c in df.columns if c.strip().lower() in ("code", "tidm", "symbol")), None)
    if col is None:
        raise SystemExit("lse: --universe-file needs a code/TIDM/symbol column")
    df = df.rename(columns={col: "code"})
    df["code"] = df["code"].str.strip()
    df = df[df["code"].str.len().gt(0)]
    df["ticker"] = df["code"].map(lambda c: spec.to_yahoo(c))
    if "name" not in df.columns:
        df["name"] = ""
    return df[["ticker", "code", "name"]].sort_values("code")


# A fixed, tiny universe: the CBOE/ICE US Treasury constant-maturity yield
# indices Yahoo publishes (quoted in percent; no volume). Not downloadable
# from anywhere - the list IS the universe.
_RATE_INDICES = [
    ("^IRX", "US 13-week Treasury bill (discount rate)"),
    ("^FVX", "US 5-year Treasury yield"),
    ("^TNX", "US 10-year Treasury yield"),
    ("^TYX", "US 30-year Treasury yield"),
]


def _universe_rate_indices(spec: ExchangeSpec, args) -> pd.DataFrame:
    return pd.DataFrame(
        [{"ticker": t, "code": t, "name": n} for t, n in _RATE_INDICES]
    )


# Another fixed list: the liquid CME Group / ICE US continuous front-month
# futures Yahoo serves ("=F" tickers). Not downloadable - curated here.
_US_FUTURES = [
    # equity index
    ("ES=F", "index", "E-mini S&P 500"),
    ("NQ=F", "index", "E-mini Nasdaq 100"),
    ("YM=F", "index", "E-mini Dow"),
    ("RTY=F", "index", "E-mini Russell 2000"),
    ("NKD=F", "index", "Nikkei 225 (CME)"),
    # rates
    ("ZQ=F", "rate", "30-Day Fed Funds"),
    ("ZT=F", "rate", "2-Year T-Note"),
    ("ZF=F", "rate", "5-Year T-Note"),
    ("ZN=F", "rate", "10-Year T-Note"),
    ("TN=F", "rate", "Ultra 10-Year T-Note"),
    ("ZB=F", "rate", "30-Year T-Bond"),
    ("UB=F", "rate", "Ultra T-Bond"),
    ("SR3=F", "rate", "3-Month SOFR"),
    # energy
    ("CL=F", "energy", "WTI Crude Oil"),
    ("BZ=F", "energy", "Brent Crude Oil"),
    ("NG=F", "energy", "Natural Gas"),
    ("RB=F", "energy", "RBOB Gasoline"),
    ("HO=F", "energy", "NY Harbor ULSD"),
    # metals
    ("GC=F", "metal", "Gold"),
    ("SI=F", "metal", "Silver"),
    ("HG=F", "metal", "Copper"),
    ("PL=F", "metal", "Platinum"),
    ("PA=F", "metal", "Palladium"),
    # grains / softs / livestock
    ("ZC=F", "ag", "Corn"),
    ("ZW=F", "ag", "Chicago SRW Wheat"),
    ("KE=F", "ag", "KC HRW Wheat"),
    ("ZS=F", "ag", "Soybeans"),
    ("ZM=F", "ag", "Soybean Meal"),
    ("ZL=F", "ag", "Soybean Oil"),
    ("ZO=F", "ag", "Oats"),
    ("ZR=F", "ag", "Rough Rice"),
    ("HE=F", "ag", "Lean Hogs"),
    ("LE=F", "ag", "Live Cattle"),
    ("GF=F", "ag", "Feeder Cattle"),
    ("CC=F", "ag", "Cocoa (ICE US)"),
    ("KC=F", "ag", "Coffee (ICE US)"),
    ("CT=F", "ag", "Cotton (ICE US)"),
    ("SB=F", "ag", "Sugar No. 11 (ICE US)"),
    ("OJ=F", "ag", "Orange Juice (ICE US)"),
    # fx
    ("6E=F", "fx", "Euro FX"),
    ("6J=F", "fx", "Japanese Yen"),
    ("6B=F", "fx", "British Pound"),
    ("6C=F", "fx", "Canadian Dollar"),
    ("6A=F", "fx", "Australian Dollar"),
    ("6S=F", "fx", "Swiss Franc"),
    ("6N=F", "fx", "New Zealand Dollar"),
    ("6M=F", "fx", "Mexican Peso"),
    ("DX=F", "fx", "US Dollar Index (ICE US)"),
    # crypto
    ("BTC=F", "crypto", "Bitcoin (CME)"),
    ("ETH=F", "crypto", "Ether (CME)"),
]


def _universe_us_futures(spec: ExchangeSpec, args) -> pd.DataFrame:
    return pd.DataFrame(
        [{"ticker": t, "code": t, "sector": g, "name": n} for t, g, n in _US_FUTURES]
    )


# A third fixed list: the standard FX spot desk universe - the seven USD
# majors plus the liquid G10 crosses. Not downloadable - the list IS the
# universe, same reasoning as the rate indices above. Yahoo ticker is
# "<PAIR>=X"; the "=X" is dropped for the stored `sym (spec._to_sym), so
# EURUSD=X lands as `EURUSD.
_FX_PAIRS = [
    # USD majors
    ("EURUSD=X", "major", "Euro / US Dollar"),
    ("USDJPY=X", "major", "US Dollar / Japanese Yen"),
    ("GBPUSD=X", "major", "British Pound / US Dollar"),
    ("USDCHF=X", "major", "US Dollar / Swiss Franc"),
    ("USDCAD=X", "major", "US Dollar / Canadian Dollar"),
    ("AUDUSD=X", "major", "Australian Dollar / US Dollar"),
    ("NZDUSD=X", "major", "New Zealand Dollar / US Dollar"),
    # EUR crosses
    ("EURGBP=X", "cross", "Euro / British Pound"),
    ("EURJPY=X", "cross", "Euro / Japanese Yen"),
    ("EURCHF=X", "cross", "Euro / Swiss Franc"),
    ("EURAUD=X", "cross", "Euro / Australian Dollar"),
    ("EURCAD=X", "cross", "Euro / Canadian Dollar"),
    ("EURNZD=X", "cross", "Euro / New Zealand Dollar"),
    # GBP crosses
    ("GBPJPY=X", "cross", "British Pound / Japanese Yen"),
    ("GBPCHF=X", "cross", "British Pound / Swiss Franc"),
    ("GBPAUD=X", "cross", "British Pound / Australian Dollar"),
    ("GBPCAD=X", "cross", "British Pound / Canadian Dollar"),
    ("GBPNZD=X", "cross", "British Pound / New Zealand Dollar"),
    # JPY crosses
    ("CHFJPY=X", "cross", "Swiss Franc / Japanese Yen"),
    ("CADJPY=X", "cross", "Canadian Dollar / Japanese Yen"),
    ("AUDJPY=X", "cross", "Australian Dollar / Japanese Yen"),
    ("NZDJPY=X", "cross", "New Zealand Dollar / Japanese Yen"),
    # other G10 crosses
    ("AUDNZD=X", "cross", "Australian Dollar / New Zealand Dollar"),
    ("AUDCAD=X", "cross", "Australian Dollar / Canadian Dollar"),
    ("AUDCHF=X", "cross", "Australian Dollar / Swiss Franc"),
    ("NZDCAD=X", "cross", "New Zealand Dollar / Canadian Dollar"),
    ("NZDCHF=X", "cross", "New Zealand Dollar / Swiss Franc"),
    ("CADCHF=X", "cross", "Canadian Dollar / Swiss Franc"),
]


def _universe_fx(spec: ExchangeSpec, args) -> pd.DataFrame:
    return pd.DataFrame(
        [{"ticker": t, "code": spec.to_sym(t), "group": g, "name": n} for t, g, n in _FX_PAIRS]
    )


# --------------------------------------------------------------------------- #
# registry                                                                   #
# --------------------------------------------------------------------------- #
EXCHANGES: dict[str, ExchangeSpec] = {
    "hkex": ExchangeSpec(
        key="hkex", name="Hong Kong Exchange", tz="Asia/Hong_Kong",
        poll_start=(9, 15), poll_end=(16, 15), yahoo_suffix=".HK",
        _to_yahoo=_yahoo_hk, _universe=_universe_hkex,
    ),
    "nasdaq": ExchangeSpec(
        key="nasdaq", name="Nasdaq", tz="America/New_York",
        poll_start=(9, 25), poll_end=(16, 5), yahoo_suffix="",
        _to_yahoo=_yahoo_plain, _universe=_universe_nasdaq,
    ),
    "nyse": ExchangeSpec(
        key="nyse", name="New York Stock Exchange", tz="America/New_York",
        poll_start=(9, 25), poll_end=(16, 5), yahoo_suffix="",
        _to_yahoo=_yahoo_plain, _universe=_universe_nyse,
    ),
    "lse": ExchangeSpec(
        key="lse", name="London Stock Exchange", tz="Europe/London",
        poll_start=(7, 55), poll_end=(16, 35), yahoo_suffix=".L",
        _to_yahoo=_yahoo_suffix_only, _universe=_universe_lse,
    ),
    # Japan (Tokyo Stock Exchange, from the JPX listed-issues file).
    "nikkei": ExchangeSpec(
        key="nikkei", name="Tokyo Stock Exchange (JPX)", tz="Asia/Tokyo",
        poll_start=(8, 55), poll_end=(15, 45), yahoo_suffix=".T",
        _to_yahoo=_yahoo_suffix_only, _universe=_universe_jpx,
    ),
    # Not a venue: the CBOE US Treasury yield indices (^IRX/^FVX/^TNX/^TYX).
    # Routed to its own table rateIndices_m1_yfinance; `exchange column = rateidx.
    # tz/session are the US cash bond hours, for live-feed gating only.
    "rateidx": ExchangeSpec(
        key="rateidx", name="CBOE US Treasury yield indices", tz="America/New_York",
        poll_start=(8, 0), poll_end=(17, 15), yahoo_suffix="",
        _to_yahoo=_yahoo_suffix_only, _universe=_universe_rate_indices,
        table="rateIndices_m1_yfinance",
    ),
    # Not a venue: curated CME Group / ICE US continuous front-month futures
    # ("=F" tickers). Own table futures_m1_yfinance; `exchange column = futures.
    # Globex runs ~23h/day so the poll window is wide (weekday check still
    # applies - misses the Sunday-evening reopen; use --no-session for that).
    "futures": ExchangeSpec(
        key="futures", name="US futures (CME Group / ICE US front-month)", tz="America/New_York",
        poll_start=(0, 0), poll_end=(23, 59), yahoo_suffix="",
        _to_yahoo=_yahoo_suffix_only, _universe=_universe_us_futures,
        table="futures_m1_yfinance",
    ),
    # Not a venue: FX spot - the 7 USD majors + liquid G10 crosses. Own table
    # fx_m1_yfinance; `exchange column = `yfinance (not `fx - a source tag, set
    # via exchange_value). Yahoo ticker "<PAIR>=X"; stored `sym drops the "=X"
    # (_to_sym), so EURUSD=X -> `EURUSD. FX trades ~24h/weekday (Sun 5pm ET
    # open to Fri 5pm ET close) so the poll window is wide, same caveat as
    # futures - the weekday check still applies and misses the Sunday-evening
    # reopen; use --no-session for that.
    "fx": ExchangeSpec(
        key="fx", name="FX spot (majors + G10 crosses)", tz="America/New_York",
        poll_start=(0, 0), poll_end=(23, 59), yahoo_suffix="",
        _to_yahoo=_yahoo_suffix_only, _universe=_universe_fx,
        table="fx_m1_yfinance", exchange_value="yfinance", _to_sym=_sym_drop_suffix_x,
    ),
}


def get(key: str) -> ExchangeSpec:
    try:
        return EXCHANGES[key.lower()]
    except KeyError:
        sys.exit(f"unknown --exchange '{key}'. known: {', '.join(sorted(EXCHANGES))}")


def keys() -> list[str]:
    return sorted(EXCHANGES)
