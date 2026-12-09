#!/usr/bin/env python3
"""
modules/mon/pidstat_poller_win.py

Windows-native sibling of pidstat_poller.py. That script's whole collection
mechanism is two `pidstat` shell pipelines (Linux's sysstat tool) - per its
own docstring, `pidstat` was never available on this Windows machine, so it
has never actually been able to stream a real row here. This version
collects the exact same per-process CPU/memory snapshot via `psutil`
instead (works cross-platform, but written for the gap on this machine) and
publishes into the same mon `pidstats` table, via the same qpython
"open a handle, call `upd` over qpython" pattern - so the SystemMon
Resources dashboard page, which only cares about the `pidstats` table
shape, needs no changes to pick this up.

Column-by-column mapping from pidstat_poller.py's schema (schemas/
schema_mon.q's `pidstats`) to what psutil can give on Windows:
  - userPct/sysPct: pidstat gets these straight from the kernel's per-process
    accounting; psutil only exposes cumulative cpu_times() (seconds), so
    these are derived here as (time delta since last poll) / (wall time
    since last poll) * 100 - same "100% = one full core" convention pidstat
    uses, since psutil's cpu_times fields are already per-process totals,
    not divided by core count.
  - guestPct/waitPct: no Windows equivalent (guest-VM time, iowait aren't
    tracked per-process by the OS) - always 0.0, not a parsing gap.
  - cpuPct: psutil's own Process.cpu_percent(), which uses the identical
    "one full core = 100%" convention, so no rescaling needed.
  - minflt/majflt: psutil has no per-process page-fault counters on
    Windows (num_page_faults is POSIX-only) - always 0.0.
  - fdnr: psutil's Process.num_handles() (Windows handle count) stands in
    for pidstat's fd-nr - same "how many OS resource handles" idea, not a
    literal file-descriptor count, since Windows has no fd table.
  - vsz/rss/memPct/threads: direct psutil equivalents, same units.
  - uid: no POSIX uid on Windows - always 0.
  - procType/sym(name)/port: recovered from the process's own argv (psutil
    gives this pre-split, no need for pidstat_poller.py's string-split
    parse_openq_identity) - a direct `init.q -procType ... -name ...
    -port ...` launch exposes these on argv directly; the far more common
    `initFromCfg.q -config <path>` launch instead gets them by reading
    that cfg_proc JSON file (identity_from_config, resolved against the
    *target* process's own cwd, since -config is usually a relative
    path); a handful of openQ-adjacent non-q processes that use neither
    launch style (this poller, the yfinance feed.py handlers, the
    openDash gateway/vite dev server, the startStop/*.sh launcher shells)
    are recognized by cwd/argv pattern instead (classify_openq_other).
    Anything still unidentified after all three is treated as genuinely
    not part of this deployment and rolled into one aggregate
    "Hardware-Other" row per poll (see poll_once) rather than streamed as
    its own blank-labeled row.

Usage:
  python3 pidstat_poller_win.py --host localhost --port 5020 --interval 5
Env var equivalents (CLI flags win if both given): PIDSTAT_HOST,
PIDSTAT_PORT, PIDSTAT_INTERVAL, PIDSTAT_BIN (accepted but unused - kept for
drop-in env-var parity with the Linux poller's env surface).
"""
import argparse
import datetime
import json
import logging
import os
import re
import socket
import sys
import time

import numpy
import psutil

# --- numpy 2.0 compatibility shim for qpython 2.0.0 - see pidstat_poller.py's
# own docstring for why this is needed at all. ---
if not hasattr(numpy, "bool"):
    numpy.bool = numpy.bool_
if not hasattr(numpy, "string_"):
    numpy.string_ = numpy.bytes_

from qpython import qconnection
from qpython.qcollection import qlist
from qpython.qtype import QSYMBOL_LIST

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(levelname)s - %(message)s",
)
log = logging.getLogger("pidstat_poller_win")

# schema_mon.q's `pidstats` column order after `timestamp` (mon_tp auto-stamps
# that one, same as every other openQ schema table) - identical to
# pidstat_poller.py's COLUMNS, kept here only as documentation of the shape
# build_columns below must produce.
COLUMNS = (
    "sym", "pidstatTime", "host", "pid", "uid", "procType", "port",
    "userPct", "sysPct", "guestPct", "waitPct", "cpuPct", "cpuId",
    "minflt", "majflt", "vsz", "rss", "memPct", "threads", "fdnr", "command",
)


def parse_openq_identity(cmdline):
    """Recovers -procType/-name/-port from a direct `init.q` invocation's
    argv list. Returns ("", "", None) for anything else - notably an
    `initFromCfg.q -config <path>` invocation, which is how every single
    process in this deployment is actually launched (every cfg_proc/
    modules/*/*.json process this session ever touched starts this way) -
    see identity_from_config below for that case, which is the one that
    actually matters here."""
    proc_type, name, port = "", "", None
    i = 0
    while i < len(cmdline) - 1:
        if cmdline[i] == "-procType":
            i += 1
            proc_type = cmdline[i]
        elif cmdline[i] == "-name":
            i += 1
            name = cmdline[i]
        elif cmdline[i] == "-port":
            i += 1
            try:
                port = int(cmdline[i])
            except ValueError:
                pass
        i += 1
    return proc_type, name, port


def identity_from_config(cmdline, cwd):
    """Recovers -procType/-name/-port for the `initFromCfg.q -config <path>`
    launch style every real process in this deployment actually uses (see
    parse_openq_identity's docstring) by reading the referenced cfg_proc
    JSON file directly - the same file a human would open to find a
    process's name/port, so this is ground truth, not a guess from the
    path string. Falls back to params.port1/port2 (picked via -instance,
    same convention core/rdb.q's dual-instance pivot pair uses) for a
    module like rdb.json that has no single top-level `port`, and suffixes
    `name` with _<instance> for that case - mon_rdb_1/mon_rdb_2, not one
    shared `mon_rdb` for both halves of the pair, matching how every other
    reader already expects to see a dual-instance pair split out.

    `cwd` is the *target* process's own working directory (from
    psutil's Process.cwd()), not this poller's - a `-config` path is
    frequently relative (`../cfg_proc/.../housekeeping.json`), resolved by
    q against wherever that particular q.exe was launched from (core/,
    a data root, ...), which is almost never this poller's own cwd.
    Joining against the poller's cwd instead silently 404s and was the
    actual cause of several real housekeeping/idb/hdb processes showing up
    unlabeled on the Resources dashboard page."""
    if "-config" not in cmdline:
        return "", "", None
    try:
        cfg_path = cmdline[cmdline.index("-config") + 1]
        if cwd and not os.path.isabs(cfg_path):
            cfg_path = os.path.join(cwd, cfg_path)
        with open(cfg_path, "r") as f:
            cfg = json.load(f)
    except Exception:
        return "", "", None
    proc_type = cfg.get("procType", "")
    name = cfg.get("name", "")
    port = cfg.get("port")
    instance = None
    if "-instance" in cmdline:
        try:
            instance = int(cmdline[cmdline.index("-instance") + 1])
        except (ValueError, IndexError):
            instance = None
    params = cfg.get("params", {}) or {}
    if port is None:
        if instance == 2 and "port2" in params:
            port = params.get("port2")
        elif "port1" in params:
            port = params.get("port1")
        elif "port" in params:
            port = params.get("port")
    if instance in (1, 2) and ("port1" in params or "port2" in params) and name:
        name = f"{name}_{instance}"
    return proc_type, name, port


_OPENDASH_GW_RE = re.compile(r"[\\/]openDash[\\/]gateway(?:[\\/]|$)", re.I)
_OPENDASH_WEB_RE = re.compile(r"[\\/]openDash[\\/]openq-dashboard(?:[\\/]|$)", re.I)
_STARTUP_MODULE_RE = re.compile(r"startupAllByModule\.sh\s+(\S+)", re.I)


def classify_openq_other(cmdline, cwd):
    """Best-effort identity for openQ-adjacent processes that are not a
    direct `init.q`/`initFromCfg.q` invocation, so neither
    parse_openq_identity nor identity_from_config can see a -procType/
    -name: this poller itself, the yfinance ingest feed.py handlers
    (modules/ingest/yfinance), the openDash gateway (node index.js) and
    dashboard dev server (vite), and the scripts/startStop/*.sh launcher
    shells. Matched by cwd and script path/args, since none of these take
    identity flags. Returns ("", "", None) for anything not recognizably
    part of this deployment - poll_once folds every such row into a
    single "Hardware-Other" aggregate instead of streaming it as its own
    (often blank-labeled) row."""
    command = " ".join(cmdline)
    cwd = cwd or ""

    if "pidstat_poller" in command.lower():
        return "feeder", "pidstat_poller", None

    if "feed.py" in command.lower() and "--exchange" in cmdline:
        try:
            exch = cmdline[cmdline.index("--exchange") + 1]
        except (ValueError, IndexError):
            exch = "unknown"
        return "feeder", f"yfinance_feed_{exch}", None

    if _OPENDASH_GW_RE.search(cwd) or _OPENDASH_GW_RE.search(command):
        return "gateway", "opendash_gateway", None

    if _OPENDASH_WEB_RE.search(cwd) or _OPENDASH_WEB_RE.search(command):
        return "webdev", "opendash_vite", None

    if re.search(r"startStop[\\/]startupAll(ByModule)?\.sh", command, re.I):
        m = _STARTUP_MODULE_RE.search(command)
        if m:
            return "launcher", f"startupAllByModule:{m.group(1)}", None
        return "launcher", "startupAll", None

    return "", "", None


def recover_identity(cmdline, cwd):
    """Tries the direct init.q flag style first, falls back to reading the
    -config JSON, then to path/arg-based matching for the non-q openQ
    infra that launches neither way - see each function's own docstring.
    Only a process matching none of the three is truly "not openQ"."""
    proc_type, name, port = parse_openq_identity(cmdline)
    if name:
        return proc_type, name, port
    proc_type, name, port = identity_from_config(cmdline, cwd)
    if name:
        return proc_type, name, port
    return classify_openq_other(cmdline, cwd)


HARDWARE_OTHER_SYM = "Hardware-Other"


def poll_once(tracked, min_command_length=0):
    """tracked is a {pid: psutil.Process} cache kept across calls so
    cpu_percent(None)/cpu_times() deltas are meaningful (psutil's own
    documented pattern - the first call after a process is first seen
    always reads 0.0%, exactly like pidstat's own first sample). Returns
    the row list for this poll and the now-current tracked dict (pids that
    exited are dropped, newly-seen pids added).

    A process recover_identity can't tie to openQ (browsers, editors,
    OS services, unrelated side projects on this machine, ...) is not
    streamed as its own row - the Resources dashboard page otherwise
    fills up with hundreds of blank-labeled noise rows. Instead its
    CPU/mem/thread/handle numbers are folded into one aggregate row per
    poll, sym="Hardware-Other", so the page still accounts for all of the
    box's resource usage without pretending non-openQ load is an openQ
    process."""
    now_t = time.time()
    seen = {}
    rows = []
    hw_other = {"n": 0, "userPct": 0.0, "sysPct": 0.0, "cpuPct": 0.0,
                "vsz": 0, "rss": 0, "memPct": 0.0, "threads": 0, "fdnr": 0}
    for p in psutil.process_iter(["pid", "name"]):
        pid = p.pid
        try:
            proc = tracked.get(pid) or p
            with proc.oneshot():
                cmdline = proc.cmdline()
                mem = proc.memory_info()
                cpu_times = proc.cpu_times()
                cpu_pct = proc.cpu_percent(None)
                mem_pct = proc.memory_percent()
                threads = proc.num_threads()
                try:
                    fdnr = proc.num_handles()
                except (AttributeError, psutil.Error):
                    fdnr = -1
            prev = tracked.get(pid)
            if prev is not None and getattr(prev, "_oq_lastSample", None) is not None:
                prevT, prevUser, prevSys = prev._oq_lastSample
                dt = max(now_t - prevT, 1e-6)
                user_pct = max(0.0, (cpu_times.user - prevUser) / dt * 100.0)
                sys_pct = max(0.0, (cpu_times.system - prevSys) / dt * 100.0)
            else:
                user_pct = 0.0
                sys_pct = 0.0
            proc._oq_lastSample = (now_t, cpu_times.user, cpu_times.system)
            # Identity (sym/procType/port) never changes for a running pid,
            # and identity_from_config does a real file read - compute it
            # once per pid, not once per 5s poll.
            identity = getattr(prev, "_oq_identity", None)
            if identity is None:
                try:
                    cwd = proc.cwd()
                except (psutil.Error, OSError):
                    cwd = ""
                identity = recover_identity(cmdline, cwd)
                proc._oq_identity = identity
            else:
                proc._oq_identity = identity
            proc_type, name, port = identity
            seen[pid] = proc

            command = " ".join(cmdline) if cmdline else (p.info.get("name") or "")
            if len(command) < min_command_length:
                continue

            if not name:
                hw_other["n"] += 1
                hw_other["userPct"] += user_pct
                hw_other["sysPct"] += sys_pct
                hw_other["cpuPct"] += cpu_pct
                hw_other["vsz"] += int(mem.vms)
                hw_other["rss"] += int(mem.rss)
                hw_other["memPct"] += mem_pct
                hw_other["threads"] += threads
                if fdnr > 0:
                    hw_other["fdnr"] += fdnr
                continue

            rows.append({
                "sym": name,
                "pidstatTime": datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                "pid": pid,
                "uid": 0,
                "procType": proc_type,
                "port": port,
                "userPct": user_pct,
                "sysPct": sys_pct,
                "guestPct": 0.0,
                "waitPct": 0.0,
                "cpuPct": cpu_pct,
                "cpuId": -1,
                "minflt": 0.0,
                "majflt": 0.0,
                "vsz": int(mem.vms),
                "rss": int(mem.rss),
                "memPct": mem_pct,
                "threads": threads,
                "fdnr": fdnr,
                "command": command,
            })
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
            continue

    if hw_other["n"]:
        rows.append({
            "sym": HARDWARE_OTHER_SYM,
            "pidstatTime": datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
            "pid": 0,
            "uid": 0,
            "procType": "other",
            "port": None,
            "userPct": hw_other["userPct"],
            "sysPct": hw_other["sysPct"],
            "guestPct": 0.0,
            "waitPct": 0.0,
            "cpuPct": hw_other["cpuPct"],
            "cpuId": -1,
            "minflt": 0.0,
            "majflt": 0.0,
            "vsz": hw_other["vsz"],
            "rss": hw_other["rss"],
            "memPct": hw_other["memPct"],
            "threads": hw_other["threads"],
            "fdnr": hw_other["fdnr"],
            "command": f"{hw_other['n']} non-openQ process(es) aggregated",
        })
    return rows, seen


def build_columns(rows, host):
    syms = qlist(numpy.array([r["sym"] for r in rows], dtype=numpy.string_), qtype=QSYMBOL_LIST)
    hosts = qlist(numpy.array([host] * len(rows), dtype=numpy.string_), qtype=QSYMBOL_LIST)
    proc_types = qlist(numpy.array([r["procType"] for r in rows], dtype=numpy.string_), qtype=QSYMBOL_LIST)
    pidstat_times = [
        numpy.datetime64(datetime.datetime.strptime(r["pidstatTime"], "%Y-%m-%d %H:%M:%S"), "ns")
        for r in rows
    ]
    return [
        syms,
        pidstat_times,
        hosts,
        [r["pid"] for r in rows],
        [r["uid"] for r in rows],
        proc_types,
        [r["port"] if r["port"] is not None else 0 for r in rows],
        [r["userPct"] for r in rows],
        [r["sysPct"] for r in rows],
        [r["guestPct"] for r in rows],
        [r["waitPct"] for r in rows],
        [r["cpuPct"] for r in rows],
        [r["cpuId"] for r in rows],
        [r["minflt"] for r in rows],
        [r["majflt"] for r in rows],
        [r["vsz"] for r in rows],
        [r["rss"] for r in rows],
        [r["memPct"] for r in rows],
        [r["threads"] for r in rows],
        [r["fdnr"] for r in rows],
        [r["command"] for r in rows],
    ]


def connect(host, port, retries=3, retry_delay=5):
    for attempt in range(1, retries + 1):
        log.info("Connecting to KDB+ at %s:%d (attempt %d/%d)", host, port, attempt, retries)
        try:
            q = qconnection.QConnection(host=host, port=port, timeout=5)
            q.open()
            if q.is_connected():
                log.info("Successfully connected to KDB+: %s", q.protocol_version)
                return q
        except Exception as e:
            log.warning("Connection attempt %d failed: %s", attempt, e)
        if attempt < retries:
            time.sleep(retry_delay)
    raise ConnectionError(f"Could not connect to KDB+ at {host}:{port} after {retries} attempts")


def stream(q, host, interval, min_command_length):
    log.info("Starting pidstat (psutil/Windows) polling at %ds intervals", interval)
    tracked = {}
    iteration = 0
    # Priming pass: cpu_percent(None)'s first call always returns 0.0 (no
    # prior sample to diff against) - matches pidstat's own first sample
    # being meaningless too, so this isn't skipped work, just makes
    # iteration 1's numbers as real as every later one's.
    _, tracked = poll_once(tracked, min_command_length)
    time.sleep(1)
    while True:
        iteration += 1
        rows, tracked = poll_once(tracked, min_command_length)
        if rows:
            data = build_columns(rows, host)
            q.sendAsync("upd", numpy.string_("pidstats"), data)
            log.info("Streamed %d process record(s) to KDB+ table 'pidstats'", len(rows))
        else:
            log.warning("No process records this iteration - nothing streamed")
        log.info("Completed iteration %d", iteration)
        time.sleep(interval)


def main():
    parser = argparse.ArgumentParser(description="Stream psutil-based CPU/memory snapshots into an openQ mon tickerplant (Windows)")
    parser.add_argument("--host", default=os.environ.get("PIDSTAT_HOST", "localhost"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("PIDSTAT_PORT", "5020")))
    parser.add_argument("--interval", type=int, default=int(os.environ.get("PIDSTAT_INTERVAL", "5")))
    parser.add_argument("--min-command-length", type=int, default=0)
    args = parser.parse_args()

    this_host = socket.gethostname()
    q = connect(args.host, args.port)
    try:
        stream(q, this_host, args.interval, args.min_command_length)
    except KeyboardInterrupt:
        log.info("Received keyboard interrupt. Shutting down...")
    finally:
        q.close()
        log.info("Closed KDB+ connection")


if __name__ == "__main__":
    sys.exit(main())
