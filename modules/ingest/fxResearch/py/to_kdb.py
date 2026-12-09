#!/usr/bin/env python3
"""
to_kdb.py - merge one or more source-scraper CSVs (scrape_mufg.py's /
scrape_ing.py's *_notes.csv and *_sentiment.csv - already pipe-delimited
in exactly the stage-file column order load_fxResearch.q expects, no
remapping needed, unlike calendar's to_kdb.py) and load them into the
`fxNote` / `fxSentiment` tables of a kdb+ date-partitioned HDB (default
C:/data/fxResearch).

Each date partition present in a staging file is REWRITTEN WHOLESALE by
q/load_fxResearch.q - so by DEFAULT, before loading, this script reads
back whatever already exists on every date the new data touches
(q/exportDate.q) and merges it in first, for exactly the dates present
in the new data (every OTHER date's existing content is untouched,
there is no full-table scan). A note re-added for a noteId that's
already on that date is replaced, not duplicated. This is what makes
every call here safe regardless of whether the new data happens to be
one source, five, or a single manually-added note for a date that
already has other sources' real content on it.

This safety step is NOT optional-by-default on purpose - it was, twice,
for two different callers (first py/add_manual_note.py adding one
Barclays note, then a plain single-source to_kdb.py call for
scrape_morganstanley.py's output), and both times it silently deleted
real rows from OTHER sources on the overlapping dates - once a single
day's MUFG/ING/Sucden notes, once 93 rows spanning 13 dates across
MUFG/ING/Sucden/Danske, discovered only because the resulting row counts
didn't match expectations. Pass --no-merge-existing only when you are certain the new data is
already a complete day across EVERY source that could possibly touch
those dates - including ones with no scraper at all, like a Barclays
note added via add_manual_note.py. scrape_all.py gathers every
*automated* source together but still leaves this on by default for
exactly that reason: it has no way to know whether a manually-added
note already sits on one of the dates it's about to touch. Skipping
the export/merge step saves a bit of time, at the same risk that
caused both incidents above if that completeness assumption turns out
to be wrong.

Usage:
  python to_kdb.py --notes mufg_notes.csv ing_notes.csv \\
                    --sentiment mufg_sentiment.csv ing_sentiment.csv
  python to_kdb.py --notes mufg_notes.csv --sentiment mufg_sentiment.csv --no-load
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from datetime import datetime
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parents[1]              # modules/ingest/fxResearch/
LOADER_Q = MODULE_DIR / "q" / "load_fxResearch.q"
EXPORT_Q = MODULE_DIR / "q" / "exportDate.q"
ANALYST_Q = MODULE_DIR / "q" / "build_fxAnalyst.q"
SCHEMA_Q = MODULE_DIR.parents[2] / "schemas" / "schema_fxResearch.q"   # openQ/schemas/


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def mergeCsvs(files: list[Path], out: Path) -> int:
    rows = 0
    header = None
    with open(out, "w", newline="", encoding="utf-8") as fout:
        for f in files:
            with open(f, encoding="utf-8") as fin:
                h = fin.readline()
                if header is None:
                    header = h
                    fout.write(h)
                elif h != header:
                    sys.exit(f"header mismatch: {f} has a different column order than {files[0]}")
                for line in fin:
                    if line.strip():
                        fout.write(line)
                        rows += 1
    return rows


def default_q_exe(qhome: str) -> Path:
    exe = "q.exe" if os.name == "nt" else "q"
    arch = "w64" if os.name == "nt" else ("l64" if sys.platform.startswith("linux") else "m64")
    return Path(qhome) / arch / exe


def distinctDates(csvPath: Path) -> set[str]:
    dates = set()
    with open(csvPath, encoding="utf-8") as f:
        next(f)  # header
        for line in f:
            if line.strip():
                dates.add(line.split("|", 1)[0])
    return dates


def exportExistingDate(dateStr: str, table: str, db: str, schema: Path, q: str | None,
                        qhome: str, outCsv: Path, excludeNoteIds: set[str]) -> None:
    """Runs q/exportDate.q for one table/date, then drops any row whose
    noteId is already present in the NEW data about to be loaded - so
    re-scraping/re-adding a note for the same date replaces it instead
    of duplicating it alongside a stale copy. See this module's own
    docstring for why this function exists at all."""
    qexe = Path(q) if q else default_q_exe(qhome)
    qDate = dateStr.replace("-", ".")
    cmd = [str(qexe), str(EXPORT_Q), "-date", qDate, "-db", db,
           "-schema", str(schema), "-table", table, "-out", str(outCsv)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"exportDate.q failed for {table}/{dateStr} (exit {r.returncode}):\n{r.stdout}\n{r.stderr}")

    lines = outCsv.read_text(encoding="utf-8").splitlines()
    if not lines:
        return
    header, rows = lines[0], lines[1:]
    noteIdCol = header.split("|").index("noteId")
    kept = [r for r in rows if r.split("|")[noteIdCol] not in excludeNoteIds]
    if len(kept) != len(rows):
        outCsv.write_text("\n".join([header, *kept]) + "\n", encoding="utf-8")


def noteIdsIn(csvPath: Path) -> set[str]:
    ids = set()
    with open(csvPath, encoding="utf-8") as f:
        header = next(f).rstrip("\n").split("|")
        idCol = header.index("noteId")
        for line in f:
            if line.strip():
                ids.add(line.split("|")[idCol])
    return ids


def run_loader(csv_path: Path, *, db: str, schema: Path, table: str, q: str | None,
               qhome: str, log=print) -> None:
    qexe = Path(q) if q else default_q_exe(qhome)
    if not qexe.exists():
        sys.exit(f"q not found: {qexe} (pass --q / --qhome)")
    cmd = [str(qexe), str(LOADER_Q),
           "-stage", str(csv_path), "-db", db, "-table", table,
           "-schema", schema.as_posix()]
    log(f"[{now_hms()}] loading -> {db} / {table}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"q loader failed for {table} (exit {r.returncode})")


def run_build_analyst(dates: set[str], *, db: str, schema: Path, q: str | None,
                       qhome: str, log=print) -> None:
    """Re-derives fxAnalyst (schemas/schema_fxResearch.q) for exactly the
    dates fxNote/fxSentiment just had written to them - every OTHER
    date's fxAnalyst rows are left untouched, same "amend, don't
    overwrite" contract run_loader's own date-partition rewrite follows.
    A date with no authored note in it is a no-op here (build_fxAnalyst.q
    prints "nothing authored" and exits 0), so this is safe to call after
    every load unconditionally - no need to first check whether this
    particular batch actually had any author data in it."""
    qexe = Path(q) if q else default_q_exe(qhome)
    since = min(dates).replace("-", ".")
    until = max(dates).replace("-", ".")
    cmd = [str(qexe), str(ANALYST_Q), "-db", db, "-schema", schema.as_posix(),
           "-since", since, "-until", until]
    log(f"[{now_hms()}] rebuilding fxAnalyst for {since}..{until}\n  {' '.join(cmd)}")
    r = subprocess.run(cmd, env=dict(os.environ, QHOME=qhome), stdin=subprocess.DEVNULL)
    if r.returncode:
        sys.exit(f"build_fxAnalyst.q failed (exit {r.returncode})")


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--notes", nargs="+", required=True, help="one or more *_notes.csv files")
    p.add_argument("--sentiment", nargs="+", required=True, help="one or more *_sentiment.csv files")
    p.add_argument("--db", default="C:/data/fxResearch")
    p.add_argument("--stage-dir", default=str(MODULE_DIR / ".stage"))
    p.add_argument("--q", default=None)
    p.add_argument("--qhome", default=os.environ.get("QHOME", "C:/q"))
    p.add_argument("--schema", default=None, help="default: schemas/schema_fxResearch.q")
    p.add_argument("--no-load", action="store_true")
    p.add_argument("--keep-stage", action="store_true")
    p.add_argument("--no-merge-existing", action="store_true",
                    help="skip reading back existing same-date rows before loading - only safe "
                         "when the new data is already a complete day across every source "
                         "(see this module's own docstring)")
    return p.parse_args(argv)


def main(argv=None) -> None:
    args = parse_args(argv)
    stage_dir = Path(args.stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    schema = Path(args.schema) if args.schema else SCHEMA_Q

    notesCsv = stage_dir / f"fxNote_{stamp}.csv"
    sentCsv = stage_dir / f"fxSentiment_{stamp}.csv"

    nNotes = mergeCsvs([Path(f) for f in args.notes], notesCsv)
    nSent = mergeCsvs([Path(f) for f in args.sentiment], sentCsv)
    print(f"[{now_hms()}] merged {len(args.notes)} notes file(s) -> {nNotes:,} rows, "
          f"{len(args.sentiment)} sentiment file(s) -> {nSent:,} rows")

    if nNotes == 0 and nSent == 0:
        # Nothing to do - and nothing SAFE to do either: with no dates to
        # scope the merge-existing step to, mergeCsvs's own empty-input-
        # list case leaves existingNotes/existingSent with no header at
        # all, which then fails the real notesCsv/sentCsv's header against
        # it as a mismatch. A source that only ever has new content SOME
        # days (scrape_scotiabank.py's "only ingest if new" polling, in
        # particular) can legitimately produce a fully empty pair of
        # staging files - that's a normal outcome here, not an error.
        print(f"[{now_hms()}] nothing new to load - done")
        if not args.keep_stage:
            notesCsv.unlink(missing_ok=True)
            sentCsv.unlink(missing_ok=True)
        return

    if not args.no_merge_existing and not args.no_load:
        dates = distinctDates(notesCsv) | distinctDates(sentCsv)
        newNoteIds = noteIdsIn(notesCsv)
        print(f"[{now_hms()}] checking {len(dates)} date(s) for existing rows to preserve "
              f"(pass --no-merge-existing to skip this) ...")
        existingNotes = stage_dir / f"fxNote_existing_{stamp}.csv"
        existingSent = stage_dir / f"fxSentiment_existing_{stamp}.csv"
        totalExisting = 0
        for i, dateStr in enumerate(sorted(dates)):
            tmpNotes = stage_dir / f"_tmp_notes_{stamp}_{i}.csv"
            tmpSent = stage_dir / f"_tmp_sent_{stamp}_{i}.csv"
            exportExistingDate(dateStr, "fxNote", args.db, schema, args.q, args.qhome, tmpNotes, newNoteIds)
            exportExistingDate(dateStr, "fxSentiment", args.db, schema, args.q, args.qhome, tmpSent, newNoteIds)
            totalExisting += sum(1 for _ in open(tmpNotes, encoding="utf-8")) - 1
        mergeCsvs([stage_dir / f"_tmp_notes_{stamp}_{i}.csv" for i in range(len(dates))], existingNotes)
        mergeCsvs([stage_dir / f"_tmp_sent_{stamp}_{i}.csv" for i in range(len(dates))], existingSent)
        for i in range(len(dates)):
            (stage_dir / f"_tmp_notes_{stamp}_{i}.csv").unlink(missing_ok=True)
            (stage_dir / f"_tmp_sent_{stamp}_{i}.csv").unlink(missing_ok=True)
        print(f"[{now_hms()}] {totalExisting} existing note(s) on those date(s) will be preserved")

        mergedNotes = stage_dir / f"fxNote_merged_{stamp}.csv"
        mergedSent = stage_dir / f"fxSentiment_merged_{stamp}.csv"
        mergeCsvs([existingNotes, notesCsv], mergedNotes)
        mergeCsvs([existingSent, sentCsv], mergedSent)
        existingNotes.unlink(missing_ok=True)
        existingSent.unlink(missing_ok=True)
        notesCsv.unlink(missing_ok=True)
        sentCsv.unlink(missing_ok=True)
        notesCsv, sentCsv = mergedNotes, mergedSent

    if args.no_load:
        print(f"[{now_hms()}] --no-load: staged only -> {notesCsv}, {sentCsv}")
        return

    touchedDates = distinctDates(notesCsv) | distinctDates(sentCsv)

    run_loader(notesCsv, db=args.db, schema=schema, table="fxNote", q=args.q, qhome=args.qhome)
    run_loader(sentCsv, db=args.db, schema=schema, table="fxSentiment", q=args.q, qhome=args.qhome)
    run_build_analyst(touchedDates, db=args.db, schema=schema, q=args.q, qhome=args.qhome)

    if not args.keep_stage:
        notesCsv.unlink(missing_ok=True)
        sentCsv.unlink(missing_ok=True)
    print(f"[{now_hms()}] done")


if __name__ == "__main__":
    main()
