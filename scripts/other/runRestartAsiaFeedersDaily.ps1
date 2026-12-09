# scripts/other/runRestartAsiaFeedersDaily.ps1
# Windows Task Scheduler's entry point for the daily post-EOD restart of
# the hkex and nikkei feed.py feeders (2026-12-03: both found holding
# 2.2GB+ working sets - see scripts/startStop/restartFeeder.ps1's header
# for the full memory-growth background).
#
# Scheduled for 02:00 PST, weekdays. Despite HKEX (Asia/Hong_Kong) and
# Nikkei/JPX (Asia/Tokyo) running on calendars far ahead of Pacific time,
# the arithmetic works out so a flat Mon-Fri 02:00 PST fire lands safely
# after EACH exchange's own close and hours before its next open, every
# trading day, with no weekday special-casing needed:
#   HKEX   close 16:15 HKT -> ~00:15 PST same Pacific weekday  (1h45 buffer)
#   Nikkei close 15:45 JST -> ~22:45 PST previous Pacific day  (3h15 buffer)
# Both exchanges' next session doesn't open again until the following
# Pacific afternoon/evening, so there's no risk of restarting into a live
# session even with the date-line offset.
#
# Registered by scripts/other/scheduleRestartAsiaFeedersDaily.ps1; run
# this file directly to restart both feeders immediately (safe any time
# both markets are actually closed).
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$restart = "$repoRoot\scripts\startStop\restartFeeder.ps1"
$log = "$repoRoot\scripts\logs\task_restartAsiaFeeders.log"

"=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===" | Set-Content -Path $log -Encoding utf8
foreach ($ex in @('hkex', 'nikkei')) {
  "--- $ex ---" | Add-Content -Path $log -Encoding utf8
  & $restart -Exchange $ex *>&1 | Add-Content -Path $log -Encoding utf8
}
exit 0
