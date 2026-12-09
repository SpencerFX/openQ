# scripts/startStop/lib/winproc.sh
# Source this from any start/stop script that reads or writes an
# openq-*.pids file.
#
# Why it exists: Git Bash's kill / kill -0 only see MSYS processes, never a
# native Windows PID like q.exe's - `kill -0 <q.exe pid>` is ALWAYS false
# ("No such process"). That silently broke both ends of pidfile tracking:
#   - every startup script's "already running?" guard was always false, so
#     re-running startupEverything.sh relaunched every module (the
#     duplicates died on their taken ports, but the pidfile had already
#     been truncated and refilled with their dead PIDs);
#   - every shutdown script reported every process as "already not
#     running" and stopped nothing (seen on 2026-11-26).
# These helpers check and stop processes by Windows PID instead, and only
# ever act on a PID that is currently a q.exe - a pidfile entry whose PID
# has since been reused by an unrelated process is treated as gone, never
# killed.

# win_q_alive <pid> - true (0) if <pid> is a live q.exe
win_q_alive() {
  local pid="${1:-}"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  tasklist //FI "PID eq $pid" //FO CSV //NH 2>/dev/null | grep -qi "^\"q\.exe\",\"$pid\""
}

# pidfile_any_alive <pidfile> - true (0) if any "<label> <pid>" line in the
# file is a live q.exe
pidfile_any_alive() {
  local f="${1:-}" label pid
  [ -f "$f" ] || return 1
  while read -r label pid; do
    win_q_alive "${pid:-}" && return 0
  done < "$f"
  return 1
}

# win_q_stop <pid> - force-stops a live q.exe (and anything it started);
# true (0) once it's gone, false if it's still alive after ~5s
win_q_stop() {
  local pid="${1:-}" i
  win_q_alive "$pid" || return 0
  taskkill //F //T //PID "$pid" > /dev/null 2>&1
  for i in 1 2 3 4 5; do
    win_q_alive "$pid" || return 0
    sleep 1
  done
  return 1
}
