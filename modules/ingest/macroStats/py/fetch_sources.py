#!/usr/bin/env python3
"""
fetch_sources.py - pull G10 central-bank policy rates and short-term
money-market reference rates straight from each institution's own free,
key-free API/CSV export (no screen-scraping of rendered HTML anywhere -
every source below is a documented data endpoint, verified against a
live response when this module was built: 2026-10-16), stage them into
one pipe-delimited CSV, and load that into the `macroRate` table of a
kdb+ date-partitioned HDB (default C:/data/macroStats).

Stdlib-only, same philosophy as modules/ingest/calendar/py/to_kdb.py:
urllib for HTTP, csv/json for parsing, no pandas/requests.

Coverage (10 G10 currencies; see "Known gaps" below for what's missing):
  USD  FRED            DFF (policy, Fed Funds Effective Rate) + SOFR (mm)
  EUR  ECB Data Portal  FM.D.U2.EUR.4F.KR.DFR.LEV (policy, deposit
                        facility) + EST.B.EU000A2X2A25.WT (mm, ESTR)
  GBP  BoE Database     IUDBEDR (policy, Bank Rate) + IUDSOIA (mm, SONIA)
  CHF  SNB Data Portal  cube snbgwdzid, dim LZ (policy) / SARON (mm) -
                        one cube serves both
  CAD  BoC Valet        V39079 (policy, target overnight rate) +
                        AVG.INTWO (mm, CORRA)
  AUD  RBA stat table   F1.1, series FIRMMCRT (policy, cash rate target)
                        / FIRMMCRI (mm, interbank overnight cash rate) -
                        monthly, not daily (that's RBA's own granularity)
  JPY  BOJ API          FM01/STRDCLUCON (uncollateralized overnight call
                        rate) tagged `moneyMarket only - BOJ's policy
                        decisions since the end of negative rates set a
                        target *range* on this same rate rather than a
                        single administered number the way the other
                        nine central banks publish one, so there's no
                        separate clean `policyRate series to pull here
  NOK  Norges Bank API  IR/B.KPRA.SD.R (policy, key policy rate) only -
                        see "Known gaps"

Known gaps (NOT fabricated - no endpoint was guessed and shipped):
  NZD  No free CSV/API found for the OCR or any RBNZ wholesale rate -
       RBNZ only publishes XLSX workbooks (B2 series). Needs an XLSX
       parser (openpyxl) added as a follow-up, not wired here.
  SEK  Riksbank's modern SWEA API (api.riksbank.se/swea/v1) is real and
       key-free, but its exact series id for the policy rate / SWESTR
       wasn't confirmed against a live request when this module was
       built - rather than guess an id, SEK is left out entirely.
  NOK money market (NOWA) - the Norges Bank data-warehouse series key
       wasn't found (several plausible SDMX keys all 404'd); only the
       policy rate (KPRA) is wired for NOK.

Usage:
  python fetch_sources.py                       # fetch everything, load
  python fetch_sources.py --currency USD,EUR     # just a subset
  python fetch_sources.py --no-load              # staging file only
  python fetch_sources.py --db C:/data/macroStats
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import os
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parents[1]          # modules/ingest/macroStats/
LOADER_Q = MODULE_DIR / "q" / "load_macroStats.q"
SCHEMA_Q = MODULE_DIR.parents[2] / "schemas" / "schema_macroStats.q"   # openQ/schemas/

STAGE_HEADER = ["date", "currency", "seriesType", "seriesId", "rate",
                "unit", "sourceOrg", "collectedAt"]

UA = "Mozilla/5.0 (compatible; openQ-macroStats/1.0; +https://github.com/)"


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def _get(url: str, timeout: int = 30) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Encoding": "identity"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8-sig", errors="replace")


# ---- one parser per source family -------------------------------------
# Each returns a list of (date_str "YYYY-MM-DD", value_float) tuples.

def fetch_fred(series_id: str) -> list[tuple[str, float]]:
    text = _get(f"https://fred.stlouisfed.org/graph/fredgraph.csv?id={series_id}")
    out = []
    for row in csv.DictReader(io.StringIO(text)):
        v = row.get(series_id, ".")
        if v in (".", "", None):
            continue
        out.append((row["observation_date"], float(v)))
    return out


def fetch_ecb(dataset_key: str) -> list[tuple[str, float]]:
    # dataset_key like "FM/D.U2.EUR.4F.KR.DFR.LEV" -> dataset=FM, key=the rest
    url = f"https://data-api.ecb.europa.eu/service/data/{dataset_key}?format=csvdata"
    text = _get(url)
    out = []
    for row in csv.DictReader(io.StringIO(text)):
        v = row.get("OBS_VALUE", "")
        tp = row.get("TIME_PERIOD", "")
        if not v or not tp:
            continue
        # TIME_PERIOD varies by series frequency: "YYYY-MM-DD" (daily/
        # business), "YYYY-MM" (monthly - e.g. EURIBOR3M), "YYYY" (annual,
        # not hit yet but handled defensively) - normalize every shape to
        # a full calendar date (first of month/year) so the loader's "D"$
        # parse never chokes on a short TIME_PERIOD.
        if len(tp) == 7:
            tp = tp + "-01"
        elif len(tp) == 4:
            tp = tp + "-01-01"
        out.append((tp, float(v)))
    return out


def fetch_boe(series_code: str) -> list[tuple[str, float]]:
    url = ("http://www.bankofengland.co.uk/boeapps/database/_iadb-fromshowcolumns.asp"
           f"?csv.x=yes&Datefrom=01/Jan/1990&Dateto=now&SeriesCodes={series_code}"
           "&CSVF=TT&UsingCodes=Y&VPD=Y&VFD=N")
    text = _get(url)
    lines = text.splitlines()
    try:
        hdr_i = next(i for i, l in enumerate(lines) if l.startswith("DATE,"))
    except StopIteration:
        return []
    out = []
    for row in csv.DictReader(io.StringIO("\n".join(lines[hdr_i:]))):
        v = row.get(series_code, "")
        d = row.get("DATE", "")
        if not v or not d:
            continue
        out.append((datetime.strptime(d, "%d %b %Y").strftime("%Y-%m-%d"), float(v)))
    return out


def fetch_snb(cube_id: str, dim_item: str) -> list[tuple[str, float]]:
    text = _get(f"https://data.snb.ch/api/cube/{cube_id}/data/csv/en")
    lines = text.splitlines()
    try:
        hdr_i = next(i for i, l in enumerate(lines) if l.startswith('"Date"'))
    except StopIteration:
        return []
    out = []
    for row in csv.DictReader(io.StringIO("\n".join(lines[hdr_i:])), delimiter=";"):
        if row.get("D0") != dim_item:
            continue
        v = row.get("Value", "")
        d = row.get("Date", "")
        if not v or not d:
            continue
        out.append((d, float(v)))
    return out


def fetch_boc(series_id: str) -> list[tuple[str, float]]:
    text = _get(f"https://www.bankofcanada.ca/valet/observations/{series_id}/csv")
    lines = text.splitlines()
    try:
        obs_i = next(i for i, l in enumerate(lines) if l.strip() == '"OBSERVATIONS"')
    except StopIteration:
        return []
    out = []
    for row in csv.DictReader(io.StringIO("\n".join(lines[obs_i + 1:]))):
        v = row.get(series_id, "")
        d = row.get("date", "")
        if not v or not d:
            continue
        out.append((d, float(v)))
    return out


def fetch_rba(table_csv_url: str, series_id: str) -> list[tuple[str, float]]:
    text = _get(table_csv_url)
    rows = list(csv.reader(io.StringIO(text)))
    id_row = next(r for r in rows if r and r[0] == "Series ID")
    try:
        col = id_row.index(series_id)
    except ValueError:
        return []
    id_row_idx = rows.index(id_row)
    out = []
    for r in rows[id_row_idx + 1:]:
        if len(r) <= col or not r[0] or not r[col]:
            continue
        try:
            d = datetime.strptime(r[0], "%d/%m/%Y").strftime("%Y-%m-%d")
            v = float(r[col])
        except ValueError:
            continue
        out.append((d, v))
    return out


def fetch_boj(db: str, series_code: str) -> list[tuple[str, float]]:
    url = f"https://www.stat-search.boj.or.jp/api/v1/getDataCode?format=csv&lang=en&db={db}&code={series_code}"
    text = _get(url)
    lines = text.splitlines()
    try:
        hdr_i = next(i for i, l in enumerate(lines) if l.startswith("SERIES_CODE,"))
    except StopIteration:
        return []
    out = []
    for row in csv.DictReader(io.StringIO("\n".join(lines[hdr_i:]))):
        v = row.get("VALUES", "null")
        d = row.get("SURVEY_DATES", "")
        if v in ("null", "", None) or not d:
            continue
        # SURVEY_DATES is YYYYMMDD for daily series, YYYYMM for monthly
        # (IR02/IR04 etc. - no day component) - pad monthly to the 1st so
        # the loader's "D"$ parse never chokes on a 6-char date.
        if len(d) == 8:
            date_str = f"{d[0:4]}-{d[4:6]}-{d[6:8]}"
        elif len(d) == 6:
            date_str = f"{d[0:4]}-{d[4:6]}-01"
        else:
            continue
        out.append((date_str, float(v)))
    return out


def fetch_norgesbank(dataset_key: str) -> list[tuple[str, float]]:
    url = f"https://data.norges-bank.no/api/data/{dataset_key}?format=csv"
    text = _get(url)
    out = []
    for row in csv.DictReader(io.StringIO(text), delimiter=";"):
        v = row.get("OBS_VALUE", "")
        tp = row.get("TIME_PERIOD", "")
        if not v or not tp:
            continue
        out.append((tp, float(v)))
    return out


# ---- the G10 source matrix ---------------------------------------------
# Each entry: (currency, seriesType, seriesId-as-stored, sourceOrg, fetch-call)
SOURCES = [
    ("USD", "policyRate",   "DFF",        "FRED",        lambda: fetch_fred("DFF")),
    ("USD", "moneyMarket",  "SOFR",       "FRED",        lambda: fetch_fred("SOFR")),

    ("EUR", "policyRate",   "ECBDFR",     "ECB",         lambda: fetch_ecb("FM/D.U2.EUR.4F.KR.DFR.LEV")),
    ("EUR", "moneyMarket",  "ESTR",       "ECB",         lambda: fetch_ecb("EST/B.EU000A2X2A25.WT")),

    ("GBP", "policyRate",   "IUDBEDR",    "BOE",         lambda: fetch_boe("IUDBEDR")),
    ("GBP", "moneyMarket",  "SONIA",      "BOE",         lambda: fetch_boe("IUDSOIA")),

    ("CHF", "policyRate",   "SNBPOLRATE", "SNB",         lambda: fetch_snb("snbgwdzid", "LZ")),
    ("CHF", "moneyMarket",  "SARON",      "SNB",         lambda: fetch_snb("snbgwdzid", "SARON")),

    ("CAD", "policyRate",   "V39079",     "BOC",         lambda: fetch_boc("V39079")),
    ("CAD", "moneyMarket",  "CORRA",      "BOC",         lambda: fetch_boc("AVG.INTWO")),

    ("AUD", "policyRate",   "FIRMMCRT",   "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMCRT")),
    ("AUD", "moneyMarket",  "FIRMMCRI",   "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMCRI")),

    ("JPY", "moneyMarket",  "STRDCLUCON", "BOJ",         lambda: fetch_boj("FM01", "STRDCLUCON")),

    ("NOK", "policyRate",   "KPRA",       "NORGESBANK",  lambda: fetch_norgesbank("IR/B.KPRA.SD.R")),

    # ---- round 2: everything else free on these same 6 sources (USD/EUR/
    # CHF/CAD/AUD/JPY) found when scoping "what other rates can we get" -
    # GBP/NOK are NOT extended here: the gilt-yield and NIBOR/gov-bond
    # series codes guessed for them didn't resolve against a live request,
    # and nothing was shipped on a guess (see the module README).
    ("USD", "govBondYield", "DGS3MO",     "FRED",        lambda: fetch_fred("DGS3MO")),
    ("USD", "govBondYield", "DGS2",       "FRED",        lambda: fetch_fred("DGS2")),
    ("USD", "govBondYield", "DGS10",      "FRED",        lambda: fetch_fred("DGS10")),
    ("USD", "bankRate",     "DPRIME",     "FRED",        lambda: fetch_fred("DPRIME")),
    ("USD", "moneyMarket",  "EFFR",       "FRED",        lambda: fetch_fred("EFFR")),
    ("USD", "spread",       "T10Y2Y",     "FRED",        lambda: fetch_fred("T10Y2Y")),

    ("EUR", "termRate",     "EURIBOR3M",  "ECB",         lambda: fetch_ecb("FM/M.U2.EUR.RT.MM.EURIBOR3MD_.HSTA")),
    ("EUR", "govBondYield", "EA10Y",      "ECB",         lambda: fetch_ecb("YC/B.U2.EUR.4F.G_N_A.SV_C_YM.SR_10Y")),

    ("CHF", "bankRate",     "ENG",        "SNB",         lambda: fetch_snb("snbgwdzid", "ENG")),
    ("CHF", "bankRate",     "ZIGBL",      "SNB",         lambda: fetch_snb("snbgwdzid", "ZIGBL")),
    ("CHF", "bankRate",     "ZIG",        "SNB",         lambda: fetch_snb("snbgwdzid", "ZIG")),
    ("CHF", "termRate",     "SARTN",      "SNB",         lambda: fetch_snb("zirepo", "H1")),
    ("CHF", "termRate",     "SAR1W",      "SNB",         lambda: fetch_snb("zirepo", "H2")),
    ("CHF", "termRate",     "SAR2W",      "SNB",         lambda: fetch_snb("zirepo", "H3")),
    ("CHF", "termRate",     "SAR1M",      "SNB",         lambda: fetch_snb("zirepo", "H4")),
    ("CHF", "termRate",     "SAR3M",      "SNB",         lambda: fetch_snb("zirepo", "H5")),
    ("CHF", "termRate",     "SARON1MCMP", "SNB",         lambda: fetch_snb("zirepo", "H6")),
    ("CHF", "termRate",     "SARON3MCMP", "SNB",         lambda: fetch_snb("zirepo", "H7")),
    ("CHF", "termRate",     "SARON6MCMP", "SNB",         lambda: fetch_snb("zirepo", "H8")),

    ("CAD", "govBondYield", "BD.CDN.2YR.DQ.YLD",  "BOC", lambda: fetch_boc("BD.CDN.2YR.DQ.YLD")),
    ("CAD", "govBondYield", "BD.CDN.3YR.DQ.YLD",  "BOC", lambda: fetch_boc("BD.CDN.3YR.DQ.YLD")),
    ("CAD", "govBondYield", "BD.CDN.5YR.DQ.YLD",  "BOC", lambda: fetch_boc("BD.CDN.5YR.DQ.YLD")),
    ("CAD", "govBondYield", "BD.CDN.7YR.DQ.YLD",  "BOC", lambda: fetch_boc("BD.CDN.7YR.DQ.YLD")),
    ("CAD", "govBondYield", "BD.CDN.10YR.DQ.YLD", "BOC", lambda: fetch_boc("BD.CDN.10YR.DQ.YLD")),
    ("CAD", "govBondYield", "BD.CDN.LONG.DQ.YLD", "BOC", lambda: fetch_boc("BD.CDN.LONG.DQ.YLD")),
    ("CAD", "termRate",     "TB.CDN.30D.MID",     "BOC", lambda: fetch_boc("TB.CDN.30D.MID")),
    ("CAD", "termRate",     "TB.CDN.60D.MID",     "BOC", lambda: fetch_boc("TB.CDN.60D.MID")),
    ("CAD", "termRate",     "TB.CDN.90D.MID",     "BOC", lambda: fetch_boc("TB.CDN.90D.MID")),
    ("CAD", "termRate",     "TB.CDN.180D.MID",    "BOC", lambda: fetch_boc("TB.CDN.180D.MID")),
    ("CAD", "termRate",     "TB.CDN.1Y.MID",      "BOC", lambda: fetch_boc("TB.CDN.1Y.MID")),
    ("CAD", "bankRate",     "BR.CDN",             "BOC", lambda: fetch_boc("BR.CDN")),
    ("CAD", "bankRate",     "V80691311",          "BOC", lambda: fetch_boc("V80691311")),

    ("AUD", "termRate",     "FIRMMBAB30", "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMBAB30")),
    ("AUD", "termRate",     "FIRMMBAB90", "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMBAB90")),
    ("AUD", "termRate",     "FIRMMBAB180", "RBA",        lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMBAB180")),
    ("AUD", "termRate",     "FIRMMOIS1",  "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMOIS1")),
    ("AUD", "termRate",     "FIRMMOIS3",  "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMOIS3")),
    ("AUD", "termRate",     "FIRMMOIS6",  "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMOIS6")),
    ("AUD", "termRate",     "FIRMMTN1",   "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMTN1")),
    ("AUD", "termRate",     "FIRMMTN3",   "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMTN3")),
    ("AUD", "termRate",     "FIRMMTN6",   "RBA",         lambda: fetch_rba(
        "https://www.rba.gov.au/statistics/tables/csv/f1.1-data.csv", "FIRMMTN6")),

    ("JPY", "termRate",     "STRDCLUC3M", "BOJ",         lambda: fetch_boj("FM02", "STRDCLUC3M")),
    ("JPY", "bankRate",     "DLDR43TL42YN", "BOJ",       lambda: fetch_boj("IR02", "DLDR43TL42YN")),
    ("JPY", "bankRate",     "DLLR2CIDBNL2", "BOJ",       lambda: fetch_boj("IR04", "DLLR2CIDBNL2")),
]


def stage(currencies: set[str] | None, csv_path: Path, log=print) -> int:
    collected = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]
    rows = 0
    with open(csv_path, "w", newline="", encoding="utf-8") as out:
        out.write("|".join(STAGE_HEADER) + "\n")
        for ccy, series_type, series_id, source_org, fn in SOURCES:
            if currencies and ccy not in currencies:
                continue
            log(f"[{now_hms()}] {ccy} {series_type} {series_id} ({source_org}) ...")
            try:
                obs = fn()
            except Exception as e:  # network/format hiccup on one source shouldn't kill the run
                log(f"[{now_hms()}]   FAILED: {e}")
                continue
            for d, v in obs:
                out.write("|".join([d, ccy, series_type, series_id, f"{v}", "pct",
                                     source_org, collected]) + "\n")
                rows += 1
            log(f"[{now_hms()}]   {len(obs):,} observations")
    return rows


def default_q_exe(qhome: str) -> Path:
    exe = "q.exe" if os.name == "nt" else "q"
    arch = "w64" if os.name == "nt" else ("l64" if sys.platform.startswith("linux") else "m64")
    return Path(qhome) / arch / exe


def run_loader(csv_path: Path, *, db: str, schema: Path, q: str | None,
               qhome: str, table: str = "macroRate", log=print) -> None:
    qexe = Path(q) if q else default_q_exe(qhome)
    if not qexe.exists():
        sys.exit(f"q not found: {qexe} (pass --q / --qhome)")
    cmd = [str(qexe), str(LOADER_Q),
           "-stage", str(csv_path), "-db", db, "-table", table,
           "-schema", schema.as_posix()]
    log(f"[{now_hms()}] loading -> {db}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"q loader failed (exit {r.returncode})")


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--currency", default=None,
                   help="comma-separated subset, e.g. USD,EUR,CAD (default: all wired sources)")
    p.add_argument("--db", default="C:/data/macroStats")
    p.add_argument("--stage-dir", default=str(MODULE_DIR / ".stage"),
                   help="staging CSV dir (must NOT be inside the HDB root)")
    p.add_argument("--q", default=None)
    p.add_argument("--qhome", default=os.environ.get("QHOME", "C:/q"))
    p.add_argument("--schema", default=None, help="default: schemas/schema_macroStats.q")
    p.add_argument("--table", default="macroRate")
    p.add_argument("--no-load", action="store_true")
    p.add_argument("--keep-stage", action="store_true")
    return p.parse_args(argv)


def main(argv=None) -> None:
    args = parse_args(argv)
    currencies = set(c.strip().upper() for c in args.currency.split(",")) if args.currency else None

    stage_dir = Path(args.stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)
    csv_path = stage_dir / f"macroRate_{datetime.now():%Y%m%d_%H%M%S}.csv"

    print(f"[{now_hms()}] fetching {'all' if not currencies else sorted(currencies)} -> {csv_path}")
    rows = stage(currencies, csv_path)
    kb = csv_path.stat().st_size / 1e3
    print(f"[{now_hms()}] staged {rows:,} rows ({kb:.1f} KB)")

    if rows == 0:
        sys.exit("nothing staged - every source failed or an unknown --currency was given")

    if args.no_load:
        return
    schema = Path(args.schema) if args.schema else SCHEMA_Q
    run_loader(csv_path, db=args.db, schema=schema, q=args.q, qhome=args.qhome,
               table=args.table)
    if not args.keep_stage:
        csv_path.unlink(missing_ok=True)
    print(f"[{now_hms()}] done")


if __name__ == "__main__":
    main()
