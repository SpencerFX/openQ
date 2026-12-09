# weatherDWD: DWD (Germany) daily climate ingest

Pulls DWD's (Deutscher Wetterdienst) own daily climate-summary ("kl")
files for 15 major German cities from its open-data server
(`opendata.dwd.de` - free, no key, confirmed live 2026-10-31) into a
kdb+ date-partitioned HDB (default `C:/data/weatherDWD`). Stdlib-only
Python + one schema-driven q loader, same "batch ingest, no process
role of its own" shape as `modules/ingest/calendar/`,
`modules/ingest/macroStats/` and `modules/ingest/weather/`.

## A different shape from `weather` (NWS)

`modules/ingest/weather/` calls a live REST API per city. DWD has no
such endpoint for this data - it publishes **whole files**: one ZIP
per station under
`.../climate_environment/CDC/observations_germany/climate/daily/kl/recent/tageswerte_KL_<stationId>_akt.zip`,
each containing that station's full "recent" window
(~1.5 years) as a semicolon-delimited fixed-format text file (plus a
pile of German-language metadata files this module ignores). So
`fetch_sources.py` downloads+unzips+parses a bulk file per station,
rather than issuing a query - there is no "subset of fields" or "date
range" request to make; DWD decides what's in the file.

## Data

`schemas/schema_weatherDWD.q` defines **one** table, `dwdDaily`,
partitioned by date. DWD's own `-999`/`-999.0` missing-value sentinel
is converted to an empty staging field (-> null on load) before it
ever reaches kdb+; the `QN_3`/`QN_4` quality-control level codes
(metadata about the measurement, not a measurement) are dropped.

| Column | Source field | Notes |
|---|---|---|
| `city` | - | this module's own label (e.g. `` `Berlin ``), not a DWD field |
| `stationId` | `STATIONS_ID` | DWD's own 5-digit id, kept verbatim |
| `stationName` | - | DWD's own station name, hand-resolved against its station directory |
| `tempMeanC`/`tempMaxC`/`tempMinC` | `TMK`/`TXK`/`TNK` | 2m air temp, deg C |
| `tempMinGroundC` | `TGK` | min temp 5cm above ground, deg C - null is DWD's own gap at some stations/seasons |
| `precipMm` | `RSK` | 24h precipitation height, mm |
| `precipForm` | `RSKF` | DWD's form code: 0 none, 1 only rain, 4 unknown, 6 only rain, 7 only snow, 8 mixed, 9 error/not measured |
| `sunshineHrs` | `SDK` | sunshine duration, hours |
| `snowDepthCm` | `SHK_TAG` | snow depth, cm |
| `cloudCoverOkta` | `NM` | mean cloud cover, eighths (0-8) |
| `vaporPressureHpa` | `VPM` | mean vapor pressure, hPa |
| `pressureHpa` | `PM` | mean station-level air pressure, hPa (not sea-level-reduced) |
| `humidityPct` | `UPM` | mean relative humidity, % |
| `windSpeedMeanMs`/`windGustMaxMs` | `FM`/`FX` | mean wind speed / max gust, **m/s** (DWD's native unit, not converted) |

### Cities (15 major German cities, by city-proper population)

Berlin, Hamburg, Muenchen, Koeln, Frankfurt, Stuttgart, Duesseldorf,
Essen, Leipzig, Bremen, Dresden, Hannover, Nuernberg, Duisburg, Bochum
- see `py/fetch_sources.py`'s `CITIES` list for the exact station id
used for each.

**Known gap:** Dortmund (normally #8 in this list by population) has
no currently-active DWD "kl" station - its two historical stations
stopped reporting in 1999/2000 - so Bochum (same Ruhr-area conurbation)
is substituted. Reported here rather than silently dropped or faked.

Labels are ASCII transliterations (`Muenchen`, `Koeln`, `Duesseldorf`,
`Nuernberg`) rather than the German spelling with umlauts, to keep the
staging CSV and q symbols encoding-safe - same convention as the
`weather` module's underscore-separated city labels.

## Ingest it

```
python py/fetch_sources.py                     # all 15 cities
python py/fetch_sources.py --city Berlin,Hamburg # a subset
python py/fetch_sources.py --no-load            # staging only
```

Per station this downloads one ZIP, unzips it in memory, and parses
the one `produkt_klima_tag_*.txt` member inside - no temp files
written to disk. A single station failing (network error, ZIP missing)
only drops that city - caught, logged, the run continues.

```
python py/fetch_sources.py [--city Berlin,...] [--db C:/data/weatherDWD]
  [--stage-dir <path>] [--q <q.exe>] [--qhome <QHOME>]
  [--schema <schema_weatherDWD.q>] [--no-load] [--keep-stage]
```

`q/load_weatherDWD.q` is schema-driven exactly like every other loader
here (column order + CSV parse types come from `meta`, nothing
hard-coded).

## Query it

`cfg_proc/modules/weatherDWD/hdb.json` (port 5086) fronts the archive:

```
q initFromCfg.q -config ../cfg_proc/modules/weatherDWD/hdb.json
```

```q
/ latest day on file, every city (use an explicit date - "where
/ date=max date" against a partitioned table needs the date resolved
/ first, same gotcha as modules/ingest/weather/)
select city,tempMeanC,tempMaxC,tempMinC,precipMm from dwdDaily where date=2026.10.30

/ this year's rainiest day per city
select precipMm:max precipMm by city from dwdDaily where date.year=2026
```

## Known gaps

- Only the "kl" (daily climate summary) product is wired - DWD also
  publishes separate per-parameter archives (precipitation-only, soil
  temperature, solar, 10-minute/hourly/subdaily resolutions, etc.)
  under the same `.../climate/` tree; none of those are ingested here.
- Only DWD's "recent" window (~1.5 years rolling) is wired - DWD also
  publishes a much longer `historical/` archive per station
  (`tageswerte_KL_<stationId>_<start>_<end>_hist.zip`, often back to
  the 1800s-1900s); not wired by this module.
- 15 cities, not full station-network coverage (DWD operates ~2,000+
  stations across all its parameter groups).
