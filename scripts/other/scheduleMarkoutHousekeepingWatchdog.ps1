# scripts/other/scheduleMarkoutHousekeepingWatchdog.ps1
# Registers scripts/other/ensureMarkoutHousekeeping.ps1 as a Windows
# Scheduled Task ("openQ_markout_housekeeping_watchdog") that runs every
# 5 minutes, indefinitely, starting now - same shape as
# scheduleMonHousekeepingWatchdog.ps1 (see its own header), applied to
# markout_housekeeping (port 5107), which was found down while the rest
# of markout's pipeline (tp/rdb/idb/hdb/cep) was running.
#
# Run once (idempotent - -Force replaces an existing registration
# rather than erroring).
#
# To remove: Unregister-ScheduledTask -TaskName openQ_markout_housekeeping_watchdog
# To check history: Get-ScheduledTaskInfo -TaskName openQ_markout_housekeeping_watchdog
$ErrorActionPreference = "Stop"

$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\ensureMarkoutHousekeeping.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
  -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew -Hidden

Register-ScheduledTask -TaskName "openQ_markout_housekeeping_watchdog" `
  -Action $action -Trigger $trigger -Settings $settings `
  -Description "Every 5 minutes: start markout_housekeeping (cfg_proc/modules/markout/housekeeping.json) if it isn't already running." `
  -Force

Get-ScheduledTask -TaskName "openQ_markout_housekeeping_watchdog" | Select-Object TaskName, State
