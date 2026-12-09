# scripts/other/scheduleFxResearchDaily.ps1
# Registers scripts/other/runFxResearchDaily.ps1 as a Windows daily
# Scheduled Task ("openQ_fxResearch_daily"). Run once (idempotent -
# -Force replaces an existing registration rather than erroring) to set
# up the daily modules/ingest/fxResearch/py/scrape_all.py incremental
# re-scrape; re-run it any time to change the trigger time below.
#
# 19:30 local - no real dependency to sequence after (unlike
# candlePattern's 18:00, timed around eq_m1_yfinance's own EOD), just
# picked to land clear of that other daily job rather than collide with
# it. Each of the 5 sources publishes on its own schedule through the
# day/week/month regardless, so there's no "wait for upstream data"
# constraint here the way openQ's own EOD-chained jobs have.
#
# To remove: Unregister-ScheduledTask -TaskName openQ_fxResearch_daily
# To check history: Get-ScheduledTaskInfo -TaskName openQ_fxResearch_daily
$ErrorActionPreference = "Stop"

$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runFxResearchDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Daily -At "19:30"
# -Hidden alone doesn't suppress the console window (that's -WindowStyle
# Hidden above) - it only hides the task's entry from some Task Scheduler
# UI views. Set anyway, same as scheduleMonHousekeepingWatchdog.ps1.
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 60) -Hidden

Register-ScheduledTask -TaskName "openQ_fxResearch_daily" `
  -Action $action -Trigger $trigger -Settings $settings `
  -Description "Daily fxResearch incremental re-scrape across MUFG/ING/Sucden/Danske/Mizuho, merged and loaded into C:/data/fxResearch." `
  -Force

Get-ScheduledTask -TaskName "openQ_fxResearch_daily" | Select-Object TaskName, State
