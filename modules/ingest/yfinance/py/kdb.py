#!/usr/bin/env python3
"""
kdb.py - the kdb+-facing half of the yfinance ingest lib.

  default_q_exe / run_loader   invoke load_yfinance.q on a staging CSV
  stream_parquet_dir           per-symbol Parquet -> one staging CSV in the
                               loader's column order (cadence-aware)
  CsvSink / TpSink             feed.py's two live outputs: a daily CSV in
                               loader-ingestable shape, or an openQ
                               tickerplant `upd
  load_recent_bars / split_seen   the bars a pipeline already holds, so a
                               restarted feed.py doesn't send them again

The staging CSV is always
    <ts_col>,sym,open,high,low,close,volume,exchange
where <ts_col> is barTime (M1, ISO naive UTC) or date (D1, YYYY-MM-DD).
One schema-driven loader, load_yfinance.q, ingests both: it derives the
parse-type string ("PSFFFFJS" / "DSFFFFJS") and the on-disk column order
from the target table's `meta` in schema_yfinance.q, so it needs -schema
alongside -stage/-db/-table.

Deps: pandas ; +qpython, numpy for TpSink ; run_loader needs q + a licence.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import pandas as pd

from core import MODULE_DIR, Cadence, now_hms

LOADER_Q = MODULE_DIR / "q" / "load_yfinance.q"
SCHEMA_Q = MODULE_DIR.parents[2] / "schemas" / "schema_yfinance.q"   # openQ/schemas/

# feed.py is 1-minute only, so its CSV always leads with barTime
CSV_HEADER = ["barTime", "sym", "open", "high", "low", "close", "volume", "exchange"]


# --------------------------------------------------------------------------- #
# batch loader                                                               #
# --------------------------------------------------------------------------- #
def default_q_exe(qhome: str) -> Path:
    exe = "q.exe" if os.name == "nt" else "q"
    arch = "w64" if os.name == "nt" else ("l64" if sys.platform.startswith("linux") else "m64")
    return Path(qhome) / arch / exe


def stream_parquet_dir(hist_dir: Path, csv_path: Path, cad: Cadence,
                       exchange: str, log=print) -> tuple[int, int]:
    """Stream every <SYMBOL>.parquet in hist_dir into one staging CSV at
    csv_path, in cad's loader column order, tagged with `exchange.
    Returns (file count, row count)."""
    files = sorted(Path(hist_dir).glob("*.parquet"))
    if not files:
        sys.exit(f"no Parquet files in {hist_dir} - run:  python backfill.py "
                 f"--exchange {exchange} --cadence {cad.name}")
    out_cols = [cad.ts_col, "sym", "open", "high", "low", "close", "volume", "exchange"]
    rows, header = 0, True
    for i, f in enumerate(files, 1):
        df = pd.read_parquet(f, columns=cad.bar_cols)
        if df.empty:
            continue
        df[cad.ts_col] = pd.to_datetime(df[cad.ts_col])
        df = df.dropna(subset=["close"])
        if df.empty:
            continue
        df["sym"] = f.stem
        df["volume"] = df["volume"].fillna(0).round().astype("int64")
        for c in ("open", "high", "low", "close"):
            df[c] = df[c].astype("float64")
        df["exchange"] = exchange
        df[cad.ts_col] = df[cad.ts_col].dt.strftime(cad.ts_fmt)
        df[out_cols].to_csv(csv_path, mode="w" if header else "a", header=header, index=False)
        header = False
        rows += len(df)
        if i % 500 == 0 or i == len(files):
            log(f"[{now_hms()}] {i}/{len(files)} files, {rows:,} rows")
    return len(files), rows


def run_loader(csv_path: Path, cad: Cadence, *, db: str, table: str,
               q: str | None = None, qhome: str | None = None,
               schema: Path | None = None, log=print) -> None:
    qhome = qhome or os.environ.get("QHOME", "C:/q")
    qexe = Path(q) if q else default_q_exe(qhome)
    if not qexe.exists():
        sys.exit(f"q not found: {qexe} (pass --q / --qhome)")
    schema_q = Path(schema) if schema else SCHEMA_Q
    # cad is accepted for symmetry / future per-cadence loader knobs; the
    # loader itself is schema-driven and reads the shape from `meta table`.
    cmd = [str(qexe), str(LOADER_Q),
           "-stage", str(csv_path), "-db", str(db), "-table", table,
           "-schema", schema_q.as_posix()]
    log(f"[{now_hms()}] loading -> {db}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"q loader failed (exit {r.returncode})")


# --------------------------------------------------------------------------- #
# live sinks (feed.py)                                                       #
# --------------------------------------------------------------------------- #
class CsvSink:
    """Append completed bars to <dir>/<table>_<exchange>_YYYYMMDD.csv (UTC
    date) with the CSV_HEADER columns - exactly what load_yfinance.q
    ingests. No tickerplant / no qpython."""

    def __init__(self, directory: Path, exchange: str, table: str):
        self.dir = Path(directory)
        self.exchange = exchange
        self.table = table
        self.dir.mkdir(parents=True, exist_ok=True)

    def write(self, rows: pd.DataFrame) -> None:
        stem = self.table if self.table.endswith(self.exchange) else f"{self.table}_{self.exchange}"
        path = self.dir / f"{stem}_{datetime.now(timezone.utc):%Y%m%d}.csv"
        new = not path.exists()
        out = rows.copy()
        out["exchange"] = self.exchange
        out["barTime"] = out["barTime"].dt.strftime("%Y-%m-%dT%H:%M:%S")
        out[CSV_HEADER].to_csv(path, mode="a", header=new, index=False)

    def close(self):
        pass


class TpSink:
    """Publish completed bars to an openQ tickerplant via qpython:
    q.sendAsync("upd", <table>, <column-oriented data>) in schema order
    minus the leading `timestamp (core/tp.q's .u.updB prepends it).

    Survives a tickerplant restart (2026-12-03): before each send it checks
    whether the tp has closed the socket, and on a send error it
    reconnects (RECONNECT_RETRIES x RECONNECT_DELAY s, ~10 min) and resends
    the same batch. Before this, a tp restart killed every feeder on that
    tp at its next send (19-20 Nov outage). If the tp stays down past the
    window the error is raised and the feeder exits as it used to."""

    RECONNECT_RETRIES = 120
    RECONNECT_DELAY = 5

    def __init__(self, host: str, port: int, exchange: str, table: str):
        import numpy
        if not hasattr(numpy, "bool"):
            numpy.bool = numpy.bool_
        if not hasattr(numpy, "string_"):
            numpy.string_ = numpy.bytes_
        from qpython import qconnection
        self._np = numpy
        self._qconnection = qconnection
        self.exchange = exchange
        self.table = table
        self.host = host
        self.port = port
        self.q = self._connect(host, port)

    def _connect(self, host, port, retries=3, delay=5):
        import logging
        log = logging.getLogger("feed")
        for a in range(1, retries + 1):
            try:
                q = self._qconnection.QConnection(host=host, port=port, timeout=5)
                q.open()
                if q.is_connected():
                    log.info("connected to tickerplant %s:%d (%s)", host, port, q.protocol_version)
                    return q
            except Exception as e:  # noqa: BLE001
                log.warning("tp connect attempt %d/%d failed: %s", a, retries, e)
            if a < retries:
                time.sleep(delay)
        raise ConnectionError(f"cannot reach tickerplant {host}:{port}")

    def _peer_closed(self) -> bool:
        """True if the tp has closed or reset our socket. The tp never sends
        anything to a publisher, so a readable socket means EOF/reset; this
        catches a restarted tp before we write a batch into a dead socket
        (Windows can accept the first write after the peer has gone)."""
        import select
        import socket
        s = getattr(self.q, "_connection", None)
        if s is None:
            return True
        try:
            readable, _, _ = select.select([s], [], [], 0)
            if not readable:
                return False
            return s.recv(1, socket.MSG_PEEK) == b""
        except (OSError, ValueError):
            return True

    def _reconnect(self) -> None:
        try:
            self.q.close()
        except Exception:  # noqa: BLE001
            pass
        self.q = self._connect(self.host, self.port,
                               retries=self.RECONNECT_RETRIES, delay=self.RECONNECT_DELAY)

    def write(self, rows: pd.DataFrame) -> None:
        np = self._np
        from qpython.qcollection import qlist
        from qpython.qtype import QSYMBOL_LIST
        syms = qlist(np.array(rows["sym"].tolist(), dtype=np.string_), qtype=QSYMBOL_LIST)
        exch = qlist(np.array([self.exchange] * len(rows), dtype=np.string_), qtype=QSYMBOL_LIST)
        bt = [np.datetime64(t, "ns") for t in rows["barTime"].dt.to_pydatetime()]
        data = [
            syms, bt,
            [float(x) for x in rows["open"]], [float(x) for x in rows["high"]],
            [float(x) for x in rows["low"]], [float(x) for x in rows["close"]],
            [int(x) for x in rows["volume"]], exch,
        ]
        import logging
        log = logging.getLogger("feed")
        table = np.string_(self.table)
        if self._peer_closed():
            log.warning("tickerplant %s:%d closed the connection - reconnecting before sending %d row(s)",
                        self.host, self.port, len(rows))
            self._reconnect()
        try:
            self.q.sendAsync("upd", table, data)
        except OSError as e:  # ConnectionResetError/BrokenPipeError/ConnectionAbortedError, socket timeout
            log.warning("send to tickerplant %s:%d failed (%s) - reconnecting and resending %d row(s)",
                        self.host, self.port, e, len(rows))
            self._reconnect()
            self.q.sendAsync("upd", table, data)

    def close(self):
        try:
            self.q.close()
        except Exception:  # noqa: BLE001
            pass


# --------------------------------------------------------------------------- #
# bars already held (feed.py's overlap check)                                #
# --------------------------------------------------------------------------- #
CFG_DIR = MODULE_DIR.parents[2] / "cfg_proc" / "modules" / "yfinance"
_KDB_EPOCH_NS = 946_684_800_000_000_000     # 2000.01.01 in Unix ns

# x: [sym,barTime] -> (syms; bars per sym; every barTime as a long)
_Q_PACK = '{d:exec barTime by sym from x; (key d;count each value d;"j"$raze value d)}'


def _pipeline_ports(table: str, tp_port: int, cfg_dir: Path) -> list[tuple[str, int]]:
    """[(role, port)] holding `table`, from cfg_proc/modules/yfinance/<table>/,
    in the order bars move through it (rdb -> idb -> hdb): reading in that
    order, a bar moved on mid-read is still found at its next stop. Raises if
    tp_port isn't that module's own tickerplant (e.g. a test one)."""
    def cfg(role):
        return json.loads((cfg_dir / table / f"{role}.json").read_text(encoding="utf-8"))
    if cfg("tp")["port"] != tp_port:
        raise ValueError(f"tickerplant port {tp_port} is not {table}'s own ({cfg('tp')['port']})")
    rdb = cfg("rdb")["params"]
    return [("rdb", rdb["port1"]), ("rdb", rdb["port2"]),
            ("idb", cfg("idb")["port"]), ("hdb", cfg("hdb")["port"])]


def _recent_query(role: str, table: str, exchange: str, since: pd.Timestamp) -> str:
    ts = since.strftime("%Y.%m.%dD%H:%M:%S")
    cond = f"exchange=`$\"{exchange}\",barTime>={ts}"
    if role == "hdb":       # a bar's partition is never earlier than its UTC date
        cond = f"date>={since:%Y.%m.%d}," + cond
    if role == "idb":       # staged segments, one at a time
        sel = (f"{{[s] select sym,barTime from .oq.save.readCheckpointed[`{table};s;.oq.idb.root] where {cond}}}")
        segs = '{"I"$string x where x like "[0-9]*"} (),@[key;.oq.idb.root;0#`]'
        return f"{_Q_PACK} (0#select sym,barTime from {table}),raze {sel} each {segs}"
    return f"{_Q_PACK} select sym,barTime from {table} where {cond}"


def load_recent_bars(table: str, exchange: str, host: str, tp_port: int,
                     since: pd.Timestamp, log, cfg_dir: Path = CFG_DIR) -> dict:
    """{sym: int64 array of barTimes (Unix ns)} for every `exchange` bar since
    `since` (naive UTC) in the rdbs, idb staging and HDB. Read-only. Never
    raises: a source that can't be read is logged and left out, so the worst
    case is that its bars are sent again - the EOD drops them."""
    import numpy as np
    if not hasattr(np, "bool"):
        np.bool = np.bool_
    if not hasattr(np, "string_"):
        np.string_ = np.bytes_
    from qpython import qconnection
    try:
        sources = _pipeline_ports(table, tp_port, Path(cfg_dir))
    except Exception as e:  # noqa: BLE001
        log.warning("overlap check off - can't find %s's processes: %s", table, e)
        return {}
    seen: dict = {}
    for role, port in sources:
        q = None
        try:
            q = qconnection.QConnection(host=host, port=port, timeout=60)
            q.open()
            syms, counts, times = q.sendSync(_recent_query(role, table, exchange, since))
            times = np.asarray(times, dtype="int64") + _KDB_EPOCH_NS
            ends = np.cumsum(np.asarray(counts, dtype="int64"))
            for sym, part in zip(syms, np.split(times, ends[:-1]) if len(ends) else []):
                sym = sym.decode() if isinstance(sym, bytes) else str(sym)
                seen.setdefault(sym, []).append(part)
            log.info("overlap check: %s :%d holds %d %s bar(s) since %s", role, port, len(times), exchange, since)
        except Exception as e:  # noqa: BLE001
            log.warning("overlap check: couldn't read %s :%d (%s) - any bars only it holds will be sent again",
                        role, port, e)
        finally:
            try:
                if q is not None:
                    q.close()
            except Exception:  # noqa: BLE001
                pass
    return {s: np.concatenate(parts) for s, parts in seen.items()}


def split_seen(bars: pd.DataFrame, seen: dict) -> pd.DataFrame:
    """bars minus the exact (sym, barTime) pairs in `seen`. Exact, not "newer
    than the latest one held": bars missing from the middle of a session and
    late closing-auction bars must still go through."""
    import numpy as np
    if bars.empty or not seen:
        return bars
    t = bars["barTime"].to_numpy().astype("datetime64[ns]").astype("int64")
    keep = np.ones(len(bars), dtype=bool)
    for sym, idx in bars.groupby("sym", sort=False).indices.items():
        held = seen.get(sym)
        if held is not None:
            keep[idx] = ~np.isin(t[idx], held)
    return bars[keep].reset_index(drop=True)


def make_sink(kind: str, *, csv_dir: Path, host: str, port: int, exchange: str, table: str):
    if kind == "csv":
        return CsvSink(csv_dir, exchange, table)
    if kind == "tp":
        return TpSink(host, port, exchange, table)
    raise SystemExit(f"unknown --sink {kind!r} (csv|tp)")
