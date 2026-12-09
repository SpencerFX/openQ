//====================================================================
// Directory: modules/ingest/calendar/q/query.q
//
// About:
// Server-side counterpart to openDash gateway/src/calendar.js's query -
// used to be a whole inline lambda built client-side and sent as raw q
// source text over a direct QSession to calendar_hdb; moved here (loaded
// on calendar_hdb via cfg_proc/modules/calendar/hdb.json's `libraries`,
// and callable through openQ's own gw via core/gw.q's .oq.gw.econCal) so
// the Economic Calendar page's traffic is visible in System > Query Mon
// like the yfinance-family Charts pages, per user request ("for the
// purposes of benchmarking data, let's have it routed through the
// gateway"). econCal is a pure batch-scraped archive with no live/rdb
// component (see .oq.gw.econCal's own header) - this exists purely for
// gw-routing/benchmarking visibility, not to fix a real "blind to today"
// gap the way the eq/fx yfinance switch did.
//
// Namespaces:
//   .oq.query.econCal - the econCal-specific filtered range query
//====================================================================
.oq.info.calendarQuery.loaded:0b;

//@func   | .oq.query.econCal
//@param  | sD   | -14 | Start date (inclusive)
//@param  | eD   | -14 | End date (inclusive)
//@param  | ctys | 11  | Country symbols to keep, empty = all
//@param  | imps | 11  | Importance symbols to keep, empty = all
//@param  | cats | 11  | Category symbols to keep, empty = all
//@return | 99   | `minDate`maxDate`rows - the archive's real min/max date
//                (so the frontend's range picker can clamp to what's
//                actually there) plus the filtered, date/time-sorted rows
//@desc
//Economic-calendar range query with optional country/importance/category
//filters - the one econCal-specific query the Economic Calendar page needs;
//.oq.query.query's generic table/cols/time/sym/where shape has no room for
//three independent multi-value filters plus a whole-archive bounds
//aggregate, so this is its own named function (see .oq.gw.econCal)
//@desc
.oq.query.econCal:{[sD;eD;ctys;imps;cats]
 bounds:select minDate:min date, maxDate:max date from select date from econCal;
 t:select date,time,country,currency,category,event,importance,
     actual,consensus,previous,revised,unit,potency,
     allDay,tentative,preliminary,report,speech,eventId
   from econCal where date within (sD;eD);
 if[count ctys; t:select from t where country in ctys];
 if[count imps; t:select from t where importance in imps];
 if[count cats; t:select from t where category in cats];
 `minDate`maxDate`rows!(first bounds`minDate; first bounds`maxDate; `date`time xasc t)
 };

.oq.info.calendarQuery.loaded:1b;
