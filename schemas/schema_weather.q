//====================================================================
// Directory: schemas/schema_weather.q
//
// About:
// Schema for the US weather HDB (C:/data/weather), built by
// modules/ingest/weather/ from NOAA's National Weather Service API
// (api.weather.gov - free, no key, US-only, confirmed live 2026-10-31).
// openQ-owned like schema_calendar.q/schema_macroStats.q: this file is
// both the on-disk table shape AND the CSV loader's type source.
//
// Scope: a fixed list of the top 20 US cities by city-proper
// population (not metro-area; see modules/ingest/weather/py/
// fetch_sources.py's CITIES list for the exact set + coordinates used
// to query the API), not a nationwide grid - the API covers all of the
// US, but this module only pulls the cities it's configured for.
//
// Tables:
//   wxObservation - actual station readings (the past), partitioned by
//                   the observation's own UTC date. NWS's
//                   /stations/{id}/observations endpoint only retains
//                   a rolling ~1 week window per station - this is NOT
//                   a deep historical archive the way schema_
//                   macroStats.q's rate series are; depth here only
//                   grows by re-running the ingest regularly.
//   wxForecast    - NWS's own forecast periods (the future, as of the
//                   pull), partitioned by the UTC date the period
//                   STARTS. Re-running overwrites a date's forecast
//                   periods wholesale (same idiom as every other
//                   module here) - so unlike wxObservation this table
//                   does NOT keep a history of how a forecast for a
//                   given date changed call to call; it only ever
//                   holds the latest pull's view of that date, past or
//                   future. Capturing forecast *evolution* (today's
//                   forecast for next Tuesday vs. yesterday's) would
//                   need a non-overwriting ingest design - not what
//                   this module does.
//
// Columns (wxObservation):
//   city          -> this module's own label (e.g. `New_York), not an
//                     NWS field
//   stationId     -> NWS/ICAO station identifier (e.g. `KNYC) - the
//                     nearest station to that city's coordinates,
//                     resolved via the API itself at fetch time, never
//                     hard-coded
//   obsTime       -> the observation's own timestamp (UTC)
//   tempC/dewpointC -> degrees Celsius (NWS observations are metric by
//                     default, no unit conversion needed)
//   windDirDeg    -> wind direction in compass degrees (0-360), float
//                     since NWS sometimes reports it with a decimal
//   windSpeedKmh  -> km/h
//   pressurePa    -> barometric pressure, pascals
//   relHumidityPct-> %
//   visibilityM   -> meters
//   textDescription -> NWS's own short condition text (e.g. `Clear,
//                     `$"Partly Cloudy") - blank on some observations,
//                     that's the source, not a fetch gap
//   collectedAt   -> when the ingest pipeline pulled this row
//
// Columns (wxForecast):
//   city          -> same as above
//   periodName    -> NWS's own period label (e.g. `Today, `Tonight,
//                     `Monday) - not a fixed enum, varies by how many
//                     periods out the pull goes
//   startTime/endTime -> the period's own window (UTC)
//   isDaytime     -> boolean
//   tempC         -> degrees Celsius (requested via `?units=si` -
//                     NWS's forecast endpoint defaults to Fahrenheit
//                     otherwise)
//   windSpeed     -> NWS's own raw string (e.g. `$"19 km/h") - kept
//                     verbatim rather than split into a number + unit,
//                     since the source itself doesn't give a clean
//                     single number (it's sometimes a range, e.g.
//                     "10 to 15 km/h")
//   windDirection -> compass string (e.g. `NW) - NOT the same shape as
//                     wxObservation's windDirDeg (that's degrees,
//                     numeric; this is NWS's forecast-side compass
//                     label, categorical) - two different fields by
//                     design, not an inconsistency
//   precipProbPct -> % chance of precipitation, null when NWS omits it
//   shortForecast -> NWS's own short condition text (e.g. `Sunny,
//                     `$"Partly Cloudy")
//   issuedAt      -> the forecast product's own `updateTime (UTC) -
//                     when NWS generated the forecast this period came
//                     from, not when this pipeline pulled it
//   collectedAt   -> when the ingest pipeline pulled this row
//
// Namespaces:
//   (none of its own - .oq.schema.tables[] is the only convention this
//   file participates in, same as every other schema_*.q)
//====================================================================
.oq.schema.info.loaded:0b;

// Both partitioned by date - `date` is virtual (supplied by the
// partitioned-DB loader), so it's absent here, same convention as
// schema_calendar.q/schema_macroStats.q.
wxObservation:([] city:`symbol$(); stationId:`symbol$(); obsTime:`timestamp$();
  tempC:`float$(); dewpointC:`float$(); windDirDeg:`float$(); windSpeedKmh:`float$();
  pressurePa:`float$(); relHumidityPct:`float$(); visibilityM:`float$();
  textDescription:`symbol$(); collectedAt:`timestamp$());

wxForecast:([] city:`symbol$(); periodName:`symbol$(); startTime:`timestamp$();
  endTime:`timestamp$(); isDaytime:`boolean$(); tempC:`float$(); windSpeed:`symbol$();
  windDirection:`symbol$(); precipProbPct:`float$(); shortForecast:`symbol$();
  issuedAt:`timestamp$(); collectedAt:`timestamp$());

//@func   | .oq.schema.tables
//@return | 11 | List of table names in this HDB
//@desc
//The US weather archive's table set
//@desc
.oq.schema.tables:{[] `wxObservation`wxForecast};

.oq.schema.info.loaded:1b;
