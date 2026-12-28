"""Pick a small set of members whose rows cover every coded value, for TransformData previews.

Usage: uv run src/sample_mock.py [--mock-dir data/mock] [--out-dir data/sample]

TransformData takes 500 KB of CSV per call, less than half of the full tables. The sample keeps all
rows of each chosen member, so every reference resolves. The choice is the same on every run.
"""
import argparse
import csv
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TABLES = ["member", "coverage", "prior_authorization", "decision", "eligibility_request", "eligibility_response"]
MAX_CODES = 20        # a column with at most this many values is treated as coded
LIMIT = 500_000       # bytes per TransformData call


def read(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mock-dir", type=Path, default=ROOT / "data" / "mock")
    ap.add_argument("--out-dir", type=Path, default=ROOT / "data" / "sample")
    a = ap.parse_args()
    rows = {t: read(a.mock_dir / f"{t}.csv") for t in TABLES}

    # What each member's rows show: coded values, and which columns are empty or filled.
    shows = {}
    for t, table in rows.items():
        coded = {c for c in table[0] if len({r[c] for r in table}) <= MAX_CODES}
        for r in table:
            seen = shows.setdefault(r["member_id"], set())
            seen.update((t, c, r[c] if c in coded else bool(r[c])) for c in r)

    # Greedy cover: take the member that adds the most, lowest id on a tie.
    missing = set().union(*shows.values())
    chosen = set()
    while missing:
        best = min(shows, key=lambda m: (-len(shows[m] & missing), m))
        chosen.add(best)
        missing -= shows[best]

    a.out_dir.mkdir(parents=True, exist_ok=True)
    total = 0
    for t, table in rows.items():
        kept = [r for r in table if r["member_id"] in chosen]
        path = a.out_dir / f"{t}.csv"
        with open(path, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(table[0]), lineterminator="\n")
            w.writeheader()
            w.writerows(kept)
        total += path.stat().st_size
        print(f"{t:22s} {len(kept)}")
    print(f"{len(chosen)} members, {total:,} bytes")
    if total > LIMIT:
        raise SystemExit(f"The sample is over the {LIMIT:,} byte limit")


if __name__ == "__main__":
    main()
