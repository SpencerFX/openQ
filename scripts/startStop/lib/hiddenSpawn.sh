# scripts/startStop/lib/hiddenSpawn.sh
# Source this, then use hidden_spawn in place of the old
# "(cd DIR && exec EXE ARGS... > LOG 2>&1) & echo $!" pattern - it starts
# the same process the same way (same cwd, same log file, same args) but
# with no visible console window (see hiddenSpawn.ps1's header for why
# one appeared at all). Prints the real PID to stdout, so callers that
# used to do `echo "$label $!" >> "$PIDFILE"` now do
# `echo "$label $pid" >> "$PIDFILE"` with $pid captured from this.
#
# Usage: hidden_spawn <workdir> <logfile> <append|truncate> <exe> [args...]
HIDDEN_SPAWN_PS1="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/hiddenSpawn.ps1"

hidden_spawn() {
  local workdir="$1" logfile="$2" mode="$3" exe="$4"; shift 4
  powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$HIDDEN_SPAWN_PS1" \
    -WorkDir "$workdir" -LogFile "$logfile" -Mode "$mode" -Exe "$exe" "$@" \
    | tr -d '\r'
}
