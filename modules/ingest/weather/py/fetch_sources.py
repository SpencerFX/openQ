#!/usr/bin/env python3
"""
fetch_sources.py - pull live forecasts and recent station observations
for the top 20 US cities (by city-proper population) from NOAA's
National Weather Service API (api.weather.gov - free, no key, US-only;
confirmed live 2026-10-31), stage them into two pipe-delimited CSVs,
and load each into its own table (`wxObservation`, `wxForecast`) of a
kdb+ date-partitioned HDB (default C:/data/weather).

Stdlib-only, same philosophy as modules/ingest/calendar/py/to_kdb.py
and modules/ingest/macroStats/py/fetch_sources.py: urllib + json, no
requests/pandas.

Per city this makes 3-4 live API calls, nothing hard-coded beyond the
city's own coordinates:
  1. GET /points/{lat},{lon}            -> gridId/gridX/gridY, and the
                                            ready-to-use `forecast` and
                                            `observationStations` URLs
  2. GET {forecast}?units=si            -> forecast periods (metric)
  3. GET {observationStations}          -> nearby stations, nearest
                                            first - the nearest one is
                                            resolved live, never
                                            hard-coded to a station id
  4. GET /stations/{id}/observations    -> recent readings for that
                                            station (NWS itself only
                                            retains a rolling ~1-week
                                            window here - this is NOT a
                                            deep historical source, see
                                            schema_weather.q's header)

NWS asks every API consumer to send an identifying User-Agent (not a
key - just a contact string); see UA below.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parents[1]          # modules/ingest/weather/
LOADER_Q = MODULE_DIR / "q" / "load_weather.q"
SCHEMA_Q = MODULE_DIR.parents[2] / "schemas" / "schema_weather.q"   # openQ/schemas/

UA = "openQ-weather-module/1.0 (https://github.com/; contact: openq-ingest@example.com)"

# Top 20 US cities by city-proper population (not metro area) - a
# fixed, openly-documented scope, not an attempt at a nationwide grid.
# (city label, lat, lon) - coordinates are each city's commonly-cited
# downtown/city-center point, not pinpoint-precise - NWS grid cells are
# ~2.5km, so sub-mile precision isn't needed here.
CITIES = [
    ("New_York",      40.7128,  -74.0060),
    ("Los_Angeles",   34.0522, -118.2437),
    ("Chicago",       41.8781,  -87.6298),
    ("Houston",       29.7604,  -95.3698),
    ("Phoenix",       33.4484, -112.0740),
    ("Philadelphia",  39.9526,  -75.1652),
    ("San_Antonio",   29.4241,  -98.4936),
    ("San_Diego",     32.7157, -117.1611),
    ("Dallas",        32.7767,  -96.7970),
    ("Jacksonville",  30.3322,  -81.6557),
    ("Austin",        30.2672,  -97.7431),
    ("Fort_Worth",    32.7555,  -97.3308),
    ("San_Jose",      37.3382, -121.8863),
    ("Columbus",      39.9612,  -82.9988),
    ("Charlotte",     35.2271,  -80.8431),
    ("Indianapolis",  39.7684,  -86.1581),
    ("San_Francisco", 37.7749, -122.4194),
    ("Seattle",       47.6062, -122.3321),
    ("Denver",        39.7392, -104.9903),
    ("Washington_DC", 38.9072,  -77.0369),
]

STAGE_HEADER_OBS = ["date", "city", "stationId", "obsTime", "tempC", "dewpointC",
                     "windDirDeg", "windSpeedKmh", "pressurePa", "relHumidityPct",
                     "visibilityM", "textDescription", "collectedAt"]
STAGE_HEADER_FC = ["date", "city", "periodName", "startTime", "endTime", "isDaytime",
                    "tempC", "windSpeed", "windDirection", "precipProbPct",
                    "shortForecast", "issuedAt", "collectedAt"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def _get_json(url: str, timeout: int = 20) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/geo+json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def _to_utc_iso(ts: str | None) -> str | None:
    """NWS timestamps are ISO8601 with a numeric UTC offset (or Z) -
    normalize every one to naive UTC "YYYY-MM-DDTHH:MM:SS.mmm" so the
    loader's "P"$ parse never has to reason about offsets."""
    if not ts:
        return None
    dt = datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone(timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]


def _num(prop: dict | None) -> str:
    if not prop or prop.get("value") is None:
        return ""
    return str(prop["value"])


def _clean(v: str) -> str:
    return (v or "").replace("|", "/").replace("\n", " ").replace("\r", " ").strip()


def fetch_city(city: str, lat: float, lon: float, collected: str, log=print):
    """Returns (forecast_rows, obs_rows), each a list of tuples already
    in STAGE_HEADER_* column order."""
    pts = _get_json(f"https://api.weather.gov/points/{lat},{lon}")["properties"]
    forecast_url = pts["forecast"]
    stations_url = pts["observationStations"]

    fc_rows = []
    fc = _get_json(f"{forecast_url}?units=si")["properties"]
    issued = _to_utc_iso(fc.get("updateTime"))
    for p in fc["periods"]:
        start = _to_utc_iso(p["startTime"])
        end = _to_utc_iso(p["endTime"])
        precip = (p.get("probabilityOfPrecipitation") or {}).get("value")
        fc_rows.append([
            start[:10], city, p["name"], start, end,
            "1" if p["isDaytime"] else "0", str(p["temperature"]),
            _clean(p.get("windSpeed")), _clean(p.get("windDirection")),
            "" if precip is None else str(precip),
            _clean(p.get("shortForecast")), issued, collected,
        ])

    obs_rows = []
    stations = _get_json(stations_url)["features"]
    if stations:
        station_id = stations[0]["properties"]["stationIdentifier"]
        obs = _get_json(f"https://api.weather.gov/stations/{station_id}/observations?limit=500")["features"]
        for f in obs:
            pr = f["properties"]
            obs_time = _to_utc_iso(pr.get("timestamp"))
            if not obs_time:
                continue
            obs_rows.append([
                obs_time[:10], city, station_id, obs_time,
                _num(pr.get("temperature")), _num(pr.get("dewpoint")),
                _num(pr.get("windDirection")), _num(pr.get("windSpeed")),
                _num(pr.get("barometricPressure")), _num(pr.get("relativeHumidity")),
                _num(pr.get("visibility")), _clean(pr.get("textDescription")),
                collected,
            ])
    else:
        log(f"[{now_hms()}]   WARNING: no observation station found near {city}")

    return fc_rows, obs_rows


def stage(cities: list, out_dir: Path, log=print) -> tuple[Path, Path, int, int]:
    collected = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    fc_path = out_dir / f"wxForecast_{ts}.csv"
    obs_path = out_dir / f"wxObservation_{ts}.csv"
    n_fc = n_obs = 0
    with open(fc_path, "w", newline="", encoding="utf-8") as ffc, \
         open(obs_path, "w", newline="", encoding="utf-8") as fobs:
        ffc.write("|".join(STAGE_HEADER_FC) + "\n")
        fobs.write("|".join(STAGE_HEADER_OBS) + "\n")
        for city, lat, lon in cities:
            log(f"[{now_hms()}] {city} ...")
            try:
                fc_rows, obs_rows = fetch_city(city, lat, lon, collected, log=log)
            except Exception as e:
                log(f"[{now_hms()}]   FAILED: {e}")
                continue
            for r in fc_rows:
                ffc.write("|".join(r) + "\n")
                n_fc += 1
            for r in obs_rows:
                fobs.write("|".join(r) + "\n")
                n_obs += 1
            log(f"[{now_hms()}]   {len(fc_rows)} forecast periods, {len(obs_rows)} observations")
    return fc_path, obs_path, n_fc, n_obs


def default_q_exe(qhome: str) -> Path:
    exe = "q.exe" if os.name == "nt" else "q"
    arch = "w64" if os.name == "nt" else ("l64" if sys.platform.startswith("linux") else "m64")
    return Path(qhome) / arch / exe


def run_loader(csv_path: Path, *, db: str, table: str, schema: Path, q: str | None,
               qhome: str, log=print) -> None:
    qexe = Path(q) if q else default_q_exe(qhome)
    if not qexe.exists():
        sys.exit(f"q not found: {qexe} (pass --q / --qhome)")
    cmd = [str(qexe), str(LOADER_Q),
           "-stage", str(csv_path), "-db", db, "-table", table,
           "-schema", schema.as_posix()]
    log(f"[{now_hms()}] loading {table} -> {db}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"q loader failed for {table} (exit {r.returncode})")


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--city", default=None,
                   help="comma-separated subset of city labels, e.g. New_York,Chicago (default: all 20)")
    p.add_argument("--db", default="C:/data/weather")
    p.add_argument("--stage-dir", default=str(MODULE_DIR / ".stage"),
                   help="staging CSV dir (must NOT be inside the HDB root)")
    p.add_argument("--q", default=None)
    p.add_argument("--qhome", default=os.environ.get("QHOME", "C:/q"))
    p.add_argument("--schema", default=None, help="default: schemas/schema_weather.q")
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

    print(f"[{now_hms()}] fetching {len(cities)} cities -> {stage_dir}")
    fc_path, obs_path, n_fc, n_obs = stage(cities, stage_dir)
    print(f"[{now_hms()}] staged {n_fc:,} forecast rows, {n_obs:,} observation rows")

    if n_fc == 0 and n_obs == 0:
        sys.exit("nothing staged - every city failed or an unknown --city was given")

    if args.no_load:
        return
    schema = Path(args.schema) if args.schema else SCHEMA_Q
    if n_fc:
        run_loader(fc_path, db=args.db, table="wxForecast", schema=schema, q=args.q, qhome=args.qhome)
    if n_obs:
        run_loader(obs_path, db=args.db, table="wxObservation", schema=schema, q=args.q, qhome=args.qhome)
    if not args.keep_stage:
        fc_path.unlink(missing_ok=True)
        obs_path.unlink(missing_ok=True)
    print(f"[{now_hms()}] done")


if __name__ == "__main__":
    main()
