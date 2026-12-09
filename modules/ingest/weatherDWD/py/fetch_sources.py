#!/usr/bin/env python3
"""
fetch_sources.py - pull DWD's (Deutscher Wetterdienst) daily "kl"
(Klimadaten - daily climate summary) station files for a fixed list of
major German cities from opendata.dwd.de (free, no key; confirmed live
2026-10-31), stage them into one pipe-delimited CSV, and load it into
`dwdDaily` of a kdb+ date-partitioned HDB (default C:/data/weatherDWD).

Stdlib-only (urllib + zipfile + csv), same philosophy as
modules/ingest/weather/py/fetch_sources.py and
modules/ingest/macroStats/py/fetch_sources.py.

DIFFERENT SHAPE from both of those: DWD has no per-query REST API for
this data - it publishes one ZIP file per station containing the
station's full "recent" window (~1.5 years) of daily values as a
semicolon-delimited fixed-format text file. So per city this script:
  1. GETs .../climate/daily/kl/recent/tageswerte_KL_<stationId>_akt.zip
  2. unzips it (in memory, via zipfile+io - no temp files on disk)
  3. finds the one `produkt_klima_tag_*.txt` member inside
  4. parses it, converts DWD's own -999(.0) missing-value sentinel to
     an empty field (-> null on load), drops the QN_3/QN_4 QC columns
A single city failing (network error, station ZIP missing) only drops
that city - caught, logged, the run continues, same resilience pattern
as the weather (NWS) module.
"""

from __future__ import annotations

import argparse
import csv
import io
import os
import re
import subprocess
import sys
import urllib.request
import zipfile
from datetime import datetime, timezone
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parents[1]          # modules/ingest/weatherDWD/
LOADER_Q = MODULE_DIR / "q" / "load_weatherDWD.q"
SCHEMA_Q = MODULE_DIR.parents[2] / "schemas" / "schema_weatherDWD.q"   # openQ/schemas/

UA = "openQ-weatherDWD-module/1.0 (https://github.com/; contact: openq-ingest@example.com)"

BASE = "https://opendata.dwd.de/climate_environment/CDC/observations_germany/climate/daily/kl/recent"

# Major German cities' current ("kl" product, still reporting through
# the day this module was built) DWD stations - a fixed, openly-
# documented scope, not an attempt at full station-network coverage.
# Resolved by hand against DWD's own KL_Tageswerte_Beschreibung_
# Stationen.txt (station directory), not guessed. Labels are ASCII
# transliterations (ue/oe for u-umlaut/o-umlaut) to keep staging CSV
# and q symbols encoding-safe, same convention as weather.py's
# underscore-separated city labels.
#
# Dortmund (the usual #8-by-population German city in this list) has
# NO currently-active "kl" station - DWD's own two Dortmund entries
# stopped reporting in 1999/2000 - so Bochum (same Ruhr-area
# conurbation) is substituted; reported honestly here rather than
# silently dropped or faked, same call as macroStats' "Known gaps".
#
# (city label, DWD station id, DWD's own station name)
CITIES = [
    ("Berlin",       "00433", "Berlin-Tempelhof"),
    ("Hamburg",      "01975", "Hamburg-Fuhlsbuettel"),
    ("Muenchen",     "03379", "Muenchen-Stadt"),
    ("Koeln",        "02667", "Koeln/Bonn"),
    ("Frankfurt",    "01420", "Frankfurt/Main"),
    ("Stuttgart",    "04928", "Stuttgart (Schnarrenberg)"),
    ("Duesseldorf",  "01078", "Duesseldorf"),
    ("Essen",        "01303", "Essen-Bredeney"),
    ("Leipzig",      "02932", "Leipzig/Halle"),
    ("Bremen",       "00691", "Bremen"),
    ("Dresden",      "01048", "Dresden-Klotzsche"),
    ("Hannover",     "02014", "Hannover"),
    ("Nuernberg",    "03668", "Nuernberg"),
    ("Duisburg",     "13670", "Duisburg-Baerl"),
    ("Bochum",       "00555", "Bochum"),
]

STAGE_HEADER = ["date", "city", "stationId", "stationName", "tempMeanC", "tempMaxC",
                "tempMinC", "tempMinGroundC", "precipMm", "precipForm", "sunshineHrs",
                "snowDepthCm", "cloudCoverOkta", "vaporPressureHpa", "pressureHpa",
                "humidityPct", "windSpeedMeanMs", "windGustMaxMs", "collectedAt"]

# raw DWD column name -> staging column name (None = drop, e.g. the
# QN_3/QN_4 quality-control level codes and the trailing `eor` marker)
COL_MAP = {
    "STATIONS_ID": None,   # taken from the city/station args, not re-read per row
    "MESS_DATUM":  None,   # -> date, handled specially (YYYYMMDD -> YYYY-MM-DD)
    "QN_3": None, "QN_4": None, "eor": None,
    "FX": "windGustMaxMs", "FM": "windSpeedMeanMs",
    "RSK": "precipMm", "RSKF": "precipForm",
    "SDK": "sunshineHrs", "SHK_TAG": "snowDepthCm",
    "NM": "cloudCoverOkta", "VPM": "vaporPressureHpa", "PM": "pressureHpa",
    "TMK": "tempMeanC", "UPM": "humidityPct", "TXK": "tempMaxC",
    "TNK": "tempMinC", "TGK": "tempMinGroundC",
}


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def _clean_val(raw: str) -> str:
    """DWD's own missing-value sentinel is -999 or -999.0 - normalize
    both (and any stray whitespace) to an empty staging field so the
    loader's numeric parse sees a null, never the literal -999."""
    v = raw.strip()
    if v in ("", "-999", "-999.0"):
        return ""
    return v


def fetch_station(city: str, station_id: str, station_name: str, collected: str,
                   log=print) -> list[list[str]]:
    url = f"{BASE}/tageswerte_KL_{station_id}_akt.zip"
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=30) as r:
        blob = r.read()

    zf = zipfile.ZipFile(io.BytesIO(blob))
    members = [n for n in zf.namelist() if n.startswith("produkt_klima_tag_")]
    if not members:
        raise RuntimeError(f"no produkt_klima_tag_*.txt in {url}")
    text = zf.read(members[0]).decode("latin-1")

    rows = []
    reader = csv.DictReader(io.StringIO(text), delimiter=";")
    for rec in reader:
        rec = {k.strip(): v for k, v in rec.items()}
        mess = rec.get("MESS_DATUM", "").strip()
        if len(mess) != 8:
            continue
        date = f"{mess[0:4]}-{mess[4:6]}-{mess[6:8]}"

        out = {c: "" for c in STAGE_HEADER}
        out["date"] = date
        out["city"] = city
        out["stationId"] = station_id
        out["stationName"] = station_name
        out["collectedAt"] = collected
        for raw_col, val in rec.items():
            dest = COL_MAP.get(raw_col)
            if dest:
                out[dest] = _clean_val(val)
        rows.append([out[c] for c in STAGE_HEADER])
    return rows


def stage(cities: list, out_dir: Path, log=print) -> tuple[Path, int]:
    collected = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    path = out_dir / f"dwdDaily_{ts}.csv"
    n = 0
    with open(path, "w", newline="", encoding="utf-8") as f:
        f.write("|".join(STAGE_HEADER) + "\n")
        for city, station_id, station_name in cities:
            log(f"[{now_hms()}] {city} (station {station_id}) ...")
            try:
                rows = fetch_station(city, station_id, station_name, collected, log=log)
            except Exception as e:
                log(f"[{now_hms()}]   FAILED: {e}")
                continue
            for r in rows:
                f.write("|".join(r) + "\n")
                n += 1
            log(f"[{now_hms()}]   {len(rows)} daily rows")
    return path, n


def default_q_exe(qhome: str) -> Path:
    exe = "q.exe" if os.name == "nt" else "q"
    arch = "w64" if os.name == "nt" else ("l64" if sys.platform.startswith("linux") else "m64")
    return Path(qhome) / arch / exe


def run_loader(csv_path: Path, *, db: str, schema: Path, q: str | None,
               qhome: str, log=print) -> None:
    qexe = Path(q) if q else default_q_exe(qhome)
    if not qexe.exists():
        sys.exit(f"q not found: {qexe} (pass --q / --qhome)")
    cmd = [str(qexe), str(LOADER_Q),
           "-stage", str(csv_path), "-db", db, "-schema", schema.as_posix()]
    log(f"[{now_hms()}] loading dwdDaily -> {db}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"q loader failed (exit {r.returncode})")


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--city", default=None,
                   help="comma-separated subset of city labels, e.g. Berlin,Hamburg (default: all 15)")
    p.add_argument("--db", default="C:/data/weatherDWD")
    p.add_argument("--stage-dir", default=str(MODULE_DIR / ".stage"),
                   help="staging CSV dir (must NOT be inside the HDB root)")
    p.add_argument("--q", default=None)
    p.add_argument("--qhome", default=os.environ.get("QHOME", "C:/q"))
    p.add_argument("--schema", default=None, help="default: schemas/schema_weatherDWD.q")
    p.add_argument("--no-load", action="store_true")
    p.add_argument("--keep-stage", action="store_true")
    return p.parse_args(argv)


def main(argv=None) -> None:
    args = parse_args(argv)
    wanted = set(c.strip() for c in args.city.split(",")) if args.city else None
    cities = [c for c in CITIES if not wanted or c[0] in wanted]
    if not cities:
        sys.exit(f"no matching city in --city (known: {', '.join(c[0] for c in CITIES)})")

    stage_dir = Path(args.stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)

    print(f"[{now_hms()}] fetching {len(cities)} station(s) -> {stage_dir}")
    path, n = stage(cities, stage_dir)
    print(f"[{now_hms()}] staged {n:,} rows")

    if n == 0:
        sys.exit("nothing staged - every station failed or an unknown --city was given")

    if args.no_load:
        return
    schema = Path(args.schema) if args.schema else SCHEMA_Q
    run_loader(path, db=args.db, schema=schema, q=args.q, qhome=args.qhome)
    if not args.keep_stage:
        path.unlink(missing_ok=True)
    print(f"[{now_hms()}] done")


if __name__ == "__main__":
    main()
