//====================================================================
// Directory: schemas/schema_weatherDWD.q
//
// About:
// Schema for the German daily-weather HDB (C:/data/weatherDWD), built
// by modules/ingest/weatherDWD/ from DWD's (Deutscher Wetterdienst)
// open-data server at opendata.dwd.de - confirmed live 2026-10-31.
// DIFFERENT SHAPE from schema_weather.q's NWS source: DWD has no
// per-query REST API here - it publishes whole per-station ZIP files
// of historical fixed-width/semicolon text (one ZIP per station, under
// .../climate/daily/kl/recent/tageswerte_KL_<stationId>_akt.zip), so
// this module downloads+unzips+parses a flat file per station rather
// than calling an endpoint per city the way modules/ingest/weather/
// does. Station coverage is a fixed, openly-documented list of major
// German cities' current "kl" (Klimadaten - daily climate summary)
// stations (see fetch_sources.py's CITIES) - not every DWD station,
// and not every DWD parameter group (DWD also publishes separate
// files for precipitation-only, soil temp, solar, etc. under
// .../climate/daily/ - out of scope for this module).
//
// Table:
//   dwdDaily - one row per (date, city) daily climate summary from that
//              city's DWD "kl" station. Partitioned by date (the
//              observation date, DWD's own MESS_DATUM; virtual `date`
//              column, same convention as every other schema_*.q here).
//
// Columns:
//   city           -> this module's own label (e.g. `` `Berlin ``),
//                      not a DWD field - see fetch_sources.py's CITIES
//   stationId      -> DWD's own 5-digit station id, kept verbatim
//                      (e.g. `` `00433 ``) - zero-padded, stored as a
//                      symbol so the leading zero survives
//   stationName    -> DWD's own station name (e.g. `` `$"Berlin-Tempelhof" ``)
//   tempMeanC/tempMaxC/tempMinC
//                  -> TMK/TXK/TNK - mean/max/min 2m air temp, deg C
//   tempMinGroundC -> TGK - min temp 5cm above ground, deg C (DWD only
//                      reports this at some stations/seasons - null is
//                      the source's own gap, not a parse failure)
//   precipMm       -> RSK - 24h precipitation height, mm
//   precipForm     -> RSKF - DWD's own form code for that precip:
//                      0 no precip, 1 only rain, 4 unknown form, 6 only
//                      rain (fell as rain), 7 only snow, 8 rain+snow
//                      mixed, 9 error/not measured (see DWD's
//                      DESCRIPTION_obsgermany-climate-daily-kl_en.pdf)
//   sunshineHrs    -> SDK - sunshine duration, hours
//   snowDepthCm    -> SHK_TAG - snow depth, cm
//   cloudCoverOkta -> NM - mean cloud cover, in eighths (okta), 0-8
//   vaporPressureHpa -> VPM - mean vapor pressure, hPa
//   pressureHpa    -> PM - mean station-level air pressure, hPa (NOT
//                      reduced to sea level - DWD's own station value)
//   humidityPct    -> UPM - mean relative humidity, %
//   windSpeedMeanMs/windGustMaxMs
//                  -> FM/FX - mean wind speed / max gust, m/s - kept in
//                      DWD's own native unit (m/s), not converted to
//                      km/h, to avoid an unforced conversion error
//   collectedAt    -> when the ingest pipeline pulled this row (not the
//                      same as the observation date - DWD's "recent"
//                      ZIP is a rolling window, so a later pull can add
//                      newer dates but won't revise older ones the way
//                      macroStats sources sometimes do)
//
// DWD's own missing-value sentinel is -999(.0) in the raw text file -
// fetch_sources.py converts every -999/-999.0 to an empty staging field
// (-> null on load), never loads it as a literal -999.
//
// DWD's QN_3/QN_4 quality-control level codes (internal QC metadata,
// not measurements) are deliberately dropped, same "don't ship
// ambiguous non-data columns" call as schema_macroStats.q dropping
// MMTBA.DALL.
//
// Namespaces:
//   (none of its own - .oq.schema.tables[] is the only convention this
//   file participates in, same as every other schema_*.q)
//====================================================================
.oq.schema.info.loaded:0b;

// Partitioned by date - `date` is virtual (supplied by the partitioned-DB
// loader), so it's absent here, same as schema_weather.q's tables.
dwdDaily:([] city:`symbol$(); stationId:`symbol$(); stationName:`symbol$();
  tempMeanC:`float$(); tempMaxC:`float$(); tempMinC:`float$(); tempMinGroundC:`float$();
  precipMm:`float$(); precipForm:`int$(); sunshineHrs:`float$(); snowDepthCm:`float$();
  cloudCoverOkta:`float$(); vaporPressureHpa:`float$(); pressureHpa:`float$();
  humidityPct:`float$(); windSpeedMeanMs:`float$(); windGustMaxMs:`float$();
  collectedAt:`timestamp$());

//@func   | .oq.schema.tables
//@return | 11 | List of table names in this HDB
//@desc
//The German daily-weather (DWD) archive's table set
//@desc
.oq.schema.tables:{[] enlist `dwdDaily};

.oq.schema.info.loaded:1b;
