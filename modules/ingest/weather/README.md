# weather: NWS forecast + observation ingest

Pulls live forecasts and recent station observations for the top 20 US
cities (by city-proper population) from NOAA's National Weather Service
API (`api.weather.gov` - free, no key, US-only; confirmed live
2026-10-31) into a kdb+ date-partitioned HDB (default
`C:/data/weather`). Stdlib-only Python + one schema-driven q loader,
same "batch ingest, no process role of its own" shape as
`modules/ingest/calendar/` and `modules/ingest/macroStats/`.

## Data

`schemas/schema_weather.q` defines **two** tables, both partitioned by
date:

- **`wxObservation`** - actual station readings. NWS's own
  `/stations/{id}/observations` endpoint only retains a rolling **~1
  week** window per station - this is NOT a deep historical archive
  the way `macroStats` is; depth here only grows by re-running the
  ingest regularly (e.g. on a daily cron).
- **`wxForecast`** - NWS's own forecast periods, partitioned by the
  date the period *starts*. A re-run **overwrites** that date's
  periods with NWS's latest view - this table does not keep a history
  of how a forecast for a given date changed call to call, only the
  latest pull's view of it.

| Table | Column | Notes |
|---|---|---|
| both | `city` | this module's own label (e.g. `` `New_York ``), not an NWS field |
| `wxObservation` | `stationId` | nearest station to that city's coordinates - resolved live via the API at fetch time, never hard-coded |
| `wxObservation` | `obsTime` | the observation's own UTC timestamp |
| `wxObservation` | `tempC`/`dewpointC` | °C (NWS observations are metric by default) |
| `wxObservation` | `windDirDeg` | compass degrees, 0-360 |
| `wxObservation` | `windSpeedKmh` | km/h |
| `wxObservation` | `pressurePa` | barometric pressure, pascals |
| `wxObservation` | `relHumidityPct` | % |
| `wxObservation` | `visibilityM` | meters |
| `wxObservation` | `textDescription` | NWS's own short condition text - blank on some real observations, that's the source, not a gap |
| `wxForecast` | `periodName` | NWS's own label (`` `Today ``, `` `Tonight ``, `` `Monday ``, ...) |
| `wxForecast` | `startTime`/`endTime` | the period's own UTC window |
| `wxForecast` | `tempC` | °C (requested via `?units=si` - the endpoint defaults to Fahrenheit otherwise) |
| `wxForecast` | `windSpeed` | NWS's own raw string (e.g. `` `$"19 km/h" ``) - kept verbatim since the source itself sometimes gives a range ("10 to 15 km/h"), not split into a clean number |
| `wxForecast` | `windDirection` | compass string (e.g. `` `NW ``) - categorical, NOT the same shape as `wxObservation.windDirDeg` (numeric degrees) by design |
| `wxForecast` | `precipProbPct` | % chance of precipitation, null when NWS omits it |
| `wxForecast` | `issuedAt` | the forecast product's own `updateTime` - when NWS generated it, not when this pipeline pulled it |

### Cities (top 20 by city-proper population, not metro area)

New York, Los Angeles, Chicago, Houston, Phoenix, Philadelphia, San
Antonio, San Diego, Dallas, Jacksonville, Austin, Fort Worth, San Jose,
Columbus, Charlotte, Indianapolis, San Francisco, Seattle, Denver,
Washington DC - see `py/fetch_sources.py`'s `CITIES` list for the exact
label + coordinates used for each.

## Ingest it

```
python py/fetch_sources.py                        # all 20 cities
python py/fetch_sources.py --city New_York,Chicago # a subset
python py/fetch_sources.py --no-load               # staging only
```

Per city this makes 3-4 live calls, nothing hard-coded beyond the
city's coordinates: `/points/{lat},{lon}` (to get the gridpoint and the
ready-to-use `forecast`/`observationStations` URLs) → the forecast
endpoint itself → the nearby-stations list (nearest first, resolved
live) → that station's recent observations. A single city failing
(timeout, no station found) only drops that city - caught, logged, the
run continues.

```
python py/fetch_sources.py [--city New_York,...] [--db C:/data/weather]
  [--stage-dir <path>] [--q <q.exe>] [--qhome <QHOME>]
  [--schema <schema_weather.q>] [--no-load] [--keep-stage]
```

`q/load_weather.q` is schema-driven exactly like every other loader
here (column order + CSV parse types come from `meta`, nothing
hard-coded) and handles **both** tables from one file - pass `-table
wxObservation` or `-table wxForecast`; `fetch_sources.py` calls it
once per table per run.

## Query it

`cfg_proc/modules/weather/hdb.json` (port 5082) fronts the archive:

```
q initFromCfg.q -config ../cfg_proc/modules/weather/hdb.json
```

```q
/ current conditions, every city (use an explicit date - "where
/ date=max date" against a partitioned table needs the date resolved
/ first, a real gotcha hit building this)
select lastObs:max obsTime, tempC:last tempC, windSpeedKmh:last windSpeedKmh,
  textDescription:last textDescription by city from wxObservation where date=2026.10.31

/ tonight's forecast, every city that has one on today's date partition
select city,tempC,shortForecast from wxForecast where date=.z.d, periodName=`Tonight
```
