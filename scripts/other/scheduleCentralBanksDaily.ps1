# scripts/other/scheduleCentralBanksDaily.ps1
# Registers scripts/other/runCentralBanksDaily.ps1 as a Windows daily
# Scheduled Task ("openQ_centralBanks_daily"). Run once (idempotent -
# -Force replaces an existing registration rather than erroring) to set
# up the daily Fed/ECB/BOE/BOC/SNB/RBA/BOJ re-scrape + centralBanks
# reload; re-run it any time to change the trigger time below.
#
# 20:30 local - no real dependency to sequence after; picked to land
# clear of candlePattern (18:00), fxResearch (19:30) and econCal
# (20:00) rather than collide with any of them.
#
# -WindowStyle Hidden from the start - every openQ_* task registered
# before this convention was adopted popped a visible console window
# every time it fired under this machine's Interactive-logon tasks; see
# scheduleMonHousekeepingWatchdog.ps1's own note on why -Hidden alone
# doesn't do this.
#
# To remove: Unregister-ScheduledTask -TaskName openQ_centralBanks_daily
# To check history: Get-ScheduledTaskInfo -TaskName openQ_centralBanks_daily
$ErrorActionPreference = "Stop"

$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runCentralBanksDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Daily -At "20:30"
# -Hidden alone doesn't suppress the console window (that's -WindowStyle
# Hidden above) - it only hides the task's entry from some Task
# Scheduler UI views. Set anyway, same as every other openQ_* task.
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -Hidden

Register-ScheduledTask -TaskName "openQ_centralBanks_daily" `
  -Action $action -Trigger $trigger -Settings $settings `
  -Description "Daily Fed/ECB/BOE/BOC/SNB/RBA/BOJ speech re-scrape, joined and reloaded into centralBanks (C:/data/fxResearch) - a separate pipeline from openQ_fxResearch_daily, which never touches this table." `
  -Force

Get-ScheduledTask -TaskName "openQ_centralBanks_daily" | Select-Object TaskName, State
