# scripts/other/runRestartUsFeedersDaily.ps1
# Windows Task Scheduler's entry point for the daily post-close restart of
# the nasdaq and nyse feed.py feeders (2026-12-03: both found holding
# 2.3-2.6GB working sets - see scripts/startStop/restartFeeder.ps1's
# header for the full memory-growth background).
#
# Scheduled for 14:00 PST, weekdays - NASDAQ/NYSE close 16:05 ET, which is
# always exactly 13:05 PT (both zones observe DST together, so unlike the
# Asia pair there's no seasonal drift to account for); 14:00 is a clean
# ~1h buffer after close and hours before the next 6:25 AM PT open.
#
# Registered by scripts/other/scheduleRestartUsFeedersDaily.ps1; run this
# file directly to restart both feeders immediately (safe any time the
# US market is actually closed).
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$restart = "$repoRoot\scripts\startStop\restartFeeder.ps1"
$log = "$repoRoot\scripts\logs\task_restartUsFeeders.log"

"=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===" | Set-Content -Path $log -Encoding utf8
foreach ($ex in @('nasdaq', 'nyse')) {
  "--- $ex ---" | Add-Content -Path $log -Encoding utf8
  & $restart -Exchange $ex *>&1 | Add-Content -Path $log -Encoding utf8
}
exit 0
