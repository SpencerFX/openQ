# scripts/startStop/lib/hiddenSpawn.ps1
#
# Starts one process with NO visible console window - the fix for every
# nohup/disown'd q.exe, node.exe, and python.exe popping its own console
# onto the desktop once it detaches from the (invisible) agent console
# that launched it. Routes through cmd.exe so plain shell redirection
# (>, >>, 2>&1) still works exactly like the "(cmd ...) &" pattern this
# replaces - cmd.exe runs hidden too, so whatever it execs inherits that
# same hidden console instead of allocating its own.
#
# Params:
#   -WorkDir  working directory for the launched process
#   -LogFile  file to redirect stdout+stderr into
#   -Mode     "append" (>>) or "truncate" (>)
#   -Exe      executable to run (bare name on PATH, or a full/relative path)
#   remaining args: passed through to Exe as-is, each individually quoted
#
# Prints the real Windows PID of the launched process to stdout - callers
# capture this exactly where they used to capture bash's $!.
param(
  [Parameter(Mandatory=$true)][string]$WorkDir,
  [Parameter(Mandatory=$true)][string]$LogFile,
  [Parameter(Mandatory=$true)][string]$Mode,
  [Parameter(Mandatory=$true)][string]$Exe,
  [Parameter(ValueFromRemainingArguments=$true)][string[]]$RestArgs
)

$redir = if ($Mode -eq 'append') { '>>' } else { '>' }

# Quoting a bare .cmd/.bat name here (even one with no spaces, like
# "npm.cmd") defeats cmd.exe's own batch-file association/context setup -
# confirmed directly: quoted, npm.cmd's internal %~dp0 comes back wrong
# and it tries to require node_modules\npm\bin\npm-cli.js relative to
# $WorkDir instead of its own install directory, crashing with
# MODULE_NOT_FOUND; unquoted, it resolves correctly. Only quote when the
# exe token actually contains a space (a real path like "C:\Program
# Files\q\q.exe") - every bare command name (npm.cmd, q.exe, python.exe)
# has none and must stay unquoted.
#
# An unquoted RELATIVE path with forward slashes (startupEverything.sh's
# ".venv/Scripts/python.exe" for the yfinance feeders) breaks the other
# way: cmd.exe reads "/Scripts" as a switch and tries to run ".venv" -
# "'.venv' is not recognized as an internal or external command". So turn
# forward slashes into backslashes first; a bare name has none and is left
# exactly as it was.
if ($Exe.Contains('/')) { $Exe = $Exe.Replace('/', '\') }
$quotedExe =if ($Exe -match ' ') { '"' + $Exe.Replace('"','""') + '"' } else { $Exe }
$quotedArgs = @()
if ($RestArgs) {
  $quotedArgs = $RestArgs | ForEach-Object { '"' + $_.Replace('"','""') + '"' }
}
$quotedLog = '"' + $LogFile.Replace('"','""') + '"'

$inner = $quotedExe
if ($quotedArgs.Count -gt 0) { $inner += ' ' + ($quotedArgs -join ' ') }
$inner += " $redir $quotedLog 2>&1"
# cmd.exe's /c has a well-known quirk: when the command tail starts with a
# quote, it mis-parses unless the WHOLE tail is wrapped in one more outer
# quote pair (verified directly - without this, cmd exits 1 with "The
# filename, directory name, or volume label syntax is incorrect" and never
# even opens the redirect target). Also: -ArgumentList must be a single
# string here, not an array - Start-Process re-escapes an array's elements
# (backslash-style), which mangles a tail we've already quoted ourselves.
$cmdLine = '"' + $inner + '"'

$p = Start-Process -FilePath 'cmd.exe' -ArgumentList "/d /c $cmdLine" `
  -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru

# Report the launched program's own PID (q.exe, python.exe, node.exe), not
# the hidden cmd.exe wrapper's: the pidfiles and shutdown scripts check and
# stop that PID as a q.exe (lib/winproc.sh). Until 2026-11-30 this printed
# $p.Id, so every pidfile held cmd.exe PIDs. cmd.exe's only other child is
# its conhost.exe. If no child appears within ~3s (the launch failed and
# cmd.exe already exited), fall back to cmd.exe's PID, which the callers
# then simply see as not running.
$childId = $null
for ($i = 0; $i -lt 30 -and -not $childId; $i++) {
  $c = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne 'conhost.exe' } | Select-Object -First 1
  if ($c) { $childId = $c.ProcessId } else { Start-Sleep -Milliseconds 100 }
}
if ($childId) { Write-Output $childId } else { Write-Output $p.Id }
