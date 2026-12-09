#!/usr/bin/env python3
"""
build_centralBanks_stage.py - join each central-bank scraper's own
*_notes.csv (date/timestamp/source/noteId/category/title/author/url/
wordCount) with its *_sentiment.csv (date/timestamp/source/noteId/
currency/direction/momentum/volatility/confidence/mentionCount/snippet)
on noteId, and write ONE combined staging CSV in the exact column order
schemas/schema_fxResearch.q's `centralBanks` table expects, ready for
q/load_fxResearch.q -table centralBanks. `speaker` is each note's own
`author` field verbatim (BOC/BOJ already bake a role into that single
string - "Governor Tiff Macklem", "UEDA Kazuo (Governor)" - not split
further here, to avoid guessing a split this module's 7 central-bank
scrapers don't agree on the shape of).

A note with N currencies mentioned produces N output rows (one per
currency, same denormalized shape fxSentiment itself uses) - a note
with 0 sentiment rows (its scored body mentioned no tracked currency)
is dropped entirely, since centralBanks is one row per note x currency
with no separate note-only table to hold it instead.

Usage:
  python build_centralBanks_stage.py --prefix fed ecb boe boc snb rba boj \
      --data-dir data --out data/centralBanks_stage.csv
"""

from __future__ import annotations

import argparse
import csv
import sys
from pathlib import Path

OUT_HEADER = ["date", "timestamp", "centralBank", "noteId", "category", "title",
              "speaker", "url", "wordCount", "currency", "direction", "momentum",
              "volatility", "confidence", "mentionCount", "snippet"]


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--prefix", nargs="+", required=True, help="e.g. fed ecb boe boc snb rba boj")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--out", default="data/centralBanks_stage.csv")
    args = p.parse_args(argv)

    dataDir = Path(args.data_dir)
    outRows: list[list[str]] = []
    totalNotes = totalJoined = 0

    for prefix in args.prefix:
        notesPath = dataDir / f"{prefix}_notes.csv"
        sentPath = dataDir / f"{prefix}_sentiment.csv"
        if not notesPath.exists() or not sentPath.exists():
            print(f"skip {prefix}: missing {notesPath} or {sentPath}", file=sys.stderr)
            continue

        with open(notesPath, encoding="utf-8") as f:
            notes = {r["noteId"]: r for r in csv.DictReader(f, delimiter="|")}
        with open(sentPath, encoding="utf-8") as f:
            sentRows = list(csv.DictReader(f, delimiter="|"))

        matched = 0
        for s in sentRows:
            n = notes.get(s["noteId"])
            if n is None:
                continue
            outRows.append([
                n["date"], n["timestamp"], n["source"], n["noteId"], n["category"],
                n["title"], n["author"], n["url"], n["wordCount"],
                s["currency"], s["direction"], s["momentum"], s["volatility"],
                s["confidence"], s["mentionCount"], s["snippet"],
            ])
            matched += 1
        print(f"{prefix}: {len(notes)} note(s), {len(sentRows)} sentiment row(s), {matched} joined")
        totalNotes += len(notes)
        totalJoined += matched

    def esc(v: str) -> str:
        return v.replace("|", "/").replace("\n", " ").replace("\r", " ")

    with open(args.out, "w", newline="", encoding="utf-8") as f:
        f.write("|".join(OUT_HEADER) + "\n")
        for row in outRows:
            f.write("|".join(esc(v) for v in row) + "\n")

    print(f"done: {len(outRows)} row(s) -> {args.out} "
          f"({totalNotes} notes scanned, {totalJoined} sentiment rows joined)")


if __name__ == "__main__":
    main()
