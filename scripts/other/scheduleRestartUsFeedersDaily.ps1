# scripts/other/scheduleRestartUsFeedersDaily.ps1 - registers
# openQ_restartUsFeeders_daily: weekdays 14:00 local (PST), restarting the
# nasdaq and nyse feed.py feeders shortly after NYSE/Nasdaq close
# (16:05 ET = 13:05 PT year-round) - see runRestartUsFeedersDaily.ps1's
# header.
$ErrorActionPreference = "Stop"
$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runRestartUsFeedersDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday,Tuesday,Wednesday,Thursday,Friday -At "14:00"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -Hidden
Register-ScheduledTask -TaskName "openQ_restartUsFeeders_daily" -Action $action -Trigger $trigger -Settings $settings -Description "Daily post-close restart of the nasdaq and nyse feed.py feeders to reclaim their 2GB+ memory growth." -Force
Get-ScheduledTask -TaskName "openQ_restartUsFeeders_daily" | Select-Object TaskName, State
