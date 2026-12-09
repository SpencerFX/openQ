#!/usr/bin/env python3
"""
add_manual_note.py - ingest ONE manually-supplied note (pasted text,
emailed research, anything with no scrapable URL) through the exact
same scoring/staging path as every scraper here, then load it into
C:/data/fxResearch via to_kdb.py. For sources with no public listing
to crawl (e.g. Barclays research, typically distributed by
email/portal rather than a public site) - this is the "one-off by
hand" counterpart to scrape_all.py's automated sources, not a
replacement for building a real scraper where one's actually possible.

Body text goes in a file (--body-file), not a CLI arg - these are
long, and shells mangle multi-paragraph text passed inline. Strip any
navigation/ad/footer cruft yourself before passing it in (e.g. "Find
out more" CTAs, product ad blurbs) - this script trusts --body-file is
already just the real analytical content, the same assumption every
scraper's own HTML-stripping makes for its source.

noteId has no URL to hash here (every other source's noteIdOf hashes
the note's own URL) - uses source+date+title instead, so re-running
this for the exact same note is still idempotent: to_kdb.py replaces a
matching noteId rather than duplicating it (see its own docstring -
this script relies on to_kdb.py's default merge-with-existing
behavior for that, no separate merge logic needed here anymore).

Usage:
  python add_manual_note.py --source Barclays --date 2026-10-16 \\
    --title "Daily Market Report, October 16th 2026" \\
    --body-file barclays_20261016.txt \\
    --category DailyMarketReport
"""

from __future__ import annotations

import argparse
import subprocess
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

PY_DIR = Path(__file__).resolve().parent
PYTHON = str(PY_DIR.parent / ".venv" / "Scripts" / "python.exe")

NOTE_HEADER = ["date", "timestamp", "source", "noteId", "category", "title", "author", "url", "wordCount"]
SENT_HEADER = ["date", "timestamp", "source", "noteId", "currency", "direction", "momentum",
               "volatility", "confidence", "mentionCount", "snippet"]


def now_hms() -> str:
    return datetime.now().strftime("%H:%M:%S")


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--source", required=True)
    p.add_argument("--date", required=True, help="YYYY-MM-DD")
    p.add_argument("--title", required=True)
    p.add_argument("--body-file", required=True)
    p.add_argument("--category", default="Manual")
    p.add_argument("--author", default="")
    p.add_argument("--url", default="")
    p.add_argument("--time", default="00:00:00", help="HH:MM:SS, default midnight")
    p.add_argument("--db", default="C:/data/fxResearch")
    p.add_argument("--qhome", default="C:/q")
    p.add_argument("--no-load", action="store_true")
    args = p.parse_args(argv)

    dt = datetime.strptime(f"{args.date} {args.time}", "%Y-%m-%d %H:%M:%S")
    body = Path(args.body_file).read_text(encoding="utf-8")
    if not body.strip():
        sys.exit(f"--body-file {args.body_file} is empty")

    noteId = common.noteIdOf(f"{args.source}|{args.date}|{args.title}")
    dateStr = dt.strftime("%Y-%m-%d")
    ts = dt.strftime("%Y-%m-%dD%H:%M:%S.000000000")
    wordCount = len(body.split())

    stageDir = PY_DIR.parent / ".stage"
    stageDir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    notesCsv = stageDir / f"manual_notes_{stamp}.csv"
    sentCsv = stageDir / f"manual_sentiment_{stamp}.csv"

    sentRows = 0
    with open(notesCsv, "w", newline="", encoding="utf-8") as fn, \
         open(sentCsv, "w", newline="", encoding="utf-8") as fs:
        fn.write("|".join(NOTE_HEADER) + "\n")
        fs.write("|".join(SENT_HEADER) + "\n")

        fn.write("|".join([dateStr, ts, args.source, str(noteId), common.cleanField(args.category),
                            common.cleanField(args.title), common.cleanField(args.author),
                            common.cleanField(args.url), str(wordCount)]) + "\n")

        for ccy, s in common.scoreBody(body).items():
            fs.write("|".join([dateStr, ts, args.source, str(noteId), ccy,
                                f"{s['direction']:.4f}", f"{s['momentum']:.4f}",
                                f"{s['volatility']:.4f}", f"{s['confidence']:.4f}",
                                str(s["mentionCount"]), common.cleanField(s["snippet"])]) + "\n")
            sentRows += 1

    print(f"[{now_hms()}] staged 1 note ({wordCount} words, {sentRows} currency/pair row(s)) "
          f"-> {notesCsv.name}, {sentCsv.name}")

    if args.no_load:
        return

    # to_kdb.py merges with whatever's already on dateStr by default -
    # see its own docstring for why that default matters here.
    r = subprocess.run([PYTHON, str(PY_DIR / "to_kdb.py"),
                        "--notes", str(notesCsv), "--sentiment", str(sentCsv),
                        "--db", args.db, "--qhome", args.qhome])
    if r.returncode != 0:
        sys.exit(f"to_kdb.py failed (exit {r.returncode})")
    print(f"[{now_hms()}] done")


if __name__ == "__main__":
    main()
