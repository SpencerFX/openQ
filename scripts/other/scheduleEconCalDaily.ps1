# scripts/other/scheduleEconCalDaily.ps1
# Registers scripts/other/runEconCalDaily.ps1 as a Windows daily
# Scheduled Task ("openQ_econCal_daily"). Run once (idempotent -
# -Force replaces an existing registration rather than erroring) to set
# up the daily fxStreet re-scrape + econCal reload; re-run it any time
# to change the trigger time below.
#
# 20:00 local - no real dependency to sequence after (unlike
# candlePattern's 18:00, timed around eq_m1_yfinance's own EOD); picked
# to land clear of candlePattern (18:00) and fxResearch (19:30) rather
# than collide with either.
#
# -WindowStyle Hidden from the start - every openQ_* task registered
# earlier without it (candlePattern/fxResearch/the yf reconcile tasks)
# popped a visible console window every time it fired under this
# machine's Interactive-logon tasks; see scheduleMonHousekeepingWatchdog.ps1's
# own note on why -Hidden alone doesn't do this.
#
# To remove: Unregister-ScheduledTask -TaskName openQ_econCal_daily
# To check history: Get-ScheduledTaskInfo -TaskName openQ_econCal_daily
$ErrorActionPreference = "Stop"

$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runEconCalDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Daily -At "20:00"
# -Hidden alone doesn't suppress the console window (that's -WindowStyle
# Hidden above) - it only hides the task's entry from some Task
# Scheduler UI views. Set anyway, same as every other openQ_* task.
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -Hidden

Register-ScheduledTask -TaskName "openQ_econCal_daily" `
  -Action $action -Trigger $trigger -Settings $settings `
  -Description "Daily fxStreet economic-calendar re-scrape (econCalScraper, current year) reloaded into econCal (C:/data/calendar) - picks up actual results for events published since the previous run." `
  -Force

Get-ScheduledTask -TaskName "openQ_econCal_daily" | Select-Object TaskName, State
