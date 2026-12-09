# scripts/other/scheduleRestartAsiaFeedersDaily.ps1 - registers
# openQ_restartAsiaFeeders_daily: weekdays 02:00 local (PST), restarting
# the hkex and nikkei feed.py feeders shortly after each one's own close
# - see runRestartAsiaFeedersDaily.ps1's header for the timing math.
$ErrorActionPreference = "Stop"
$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runRestartAsiaFeedersDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday,Tuesday,Wednesday,Thursday,Friday -At "02:00"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -Hidden
Register-ScheduledTask -TaskName "openQ_restartAsiaFeeders_daily" -Action $action -Trigger $trigger -Settings $settings -Description "Daily post-EOD restart of the hkex and nikkei feed.py feeders to reclaim their 2GB+ memory growth." -Force
Get-ScheduledTask -TaskName "openQ_restartAsiaFeeders_daily" | Select-Object TaskName, State
