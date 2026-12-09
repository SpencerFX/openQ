#!/usr/bin/env python3
"""
build_external_stage.py - join a *_notes.csv/*_sentiment.csv pair from
one of this module's general-news scrapers (scrape_reuters_wayback.py,
scrape_bloomberg_wayback.py) on noteId, and write the 9-column staging
CSV q/load_fxAnalystExternal.q expects (bank|analystName|
analystPosition|currency|quote|citedOutlet|citedDate|approxAge|url).

Unlike load_fxAnalystExternal.q's other two sourceTypes
(GoogleAIOverview/ExchangeRatesUK), these articles are general wire
reporting, not a quote attributed to one named bank analyst - `bank`
and `analystName`/`analystPosition` are left blank rather than
populated from the article's own byline (Reuters/Bloomberg's `author`
field is the REPORTER who wrote the piece, not a bank analyst being
quoted - e.g. Bloomberg's own data has "Joe Mayes" as a byline on an
article about a UK coin design; putting that in `analystName` would
misrepresent a journalist as a quoted bank analyst). `quote` is
fxSentiment's own per-currency scored snippet (the FX-relevant
sentence(s) from the article), `citedOutlet` is the wire source itself
(Reuters/Bloomberg), and `citedDate` is the article's own real publish
date (recovered from the Wayback Machine capture, not an
approximation) - `approxAge` is therefore always blank here, unlike
GoogleAIOverview's relative-time rows.

Usage:
  python build_external_stage.py --prefix reuters --outlet Reuters \
      --data-dir data --out data/reuters_external.csv
  python build_external_stage.py --prefix bloomberg --outlet Bloomberg \
      --data-dir data --out data/bloomberg_external.csv
"""

from __future__ import annotations

import argparse
import csv
from pathlib import Path

OUT_HEADER = ["bank", "analystName", "analystPosition", "currency", "quote",
              "citedOutlet", "citedDate", "approxAge", "url"]


def main(argv=None) -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--prefix", required=True, help="e.g. reuters, bloomberg")
    p.add_argument("--outlet", required=True, help="citedOutlet value, e.g. Reuters")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--out", required=True)
    args = p.parse_args(argv)

    dataDir = Path(args.data_dir)
    with open(dataDir / f"{args.prefix}_notes.csv", encoding="utf-8") as f:
        notes = {r["noteId"]: r for r in csv.DictReader(f, delimiter="|")}
    with open(dataDir / f"{args.prefix}_sentiment.csv", encoding="utf-8") as f:
        sentRows = list(csv.DictReader(f, delimiter="|"))

    def esc(v: str) -> str:
        return v.replace("|", "/").replace("\n", " ").replace("\r", " ")

    outRows: list[list[str]] = []
    for s in sentRows:
        n = notes.get(s["noteId"])
        if n is None:
            continue
        citedDate = n["date"].replace("-", ".")
        outRows.append(["", "", "", s["currency"], esc(s["snippet"]),
                         args.outlet, citedDate, "", n["url"]])

    with open(args.out, "w", newline="", encoding="utf-8") as f:
        f.write("|".join(OUT_HEADER) + "\n")
        for row in outRows:
            f.write("|".join(row) + "\n")

    print(f"done: {len(notes)} note(s), {len(sentRows)} sentiment row(s), "
          f"{len(outRows)} joined -> {args.out}")


if __name__ == "__main__":
    main()
