#!/usr/bin/env python3
"""Per-lane ci timing diff (FRICTION 91).

ci.sh already writes per-step seconds to build/ci-timing/*.t but deletes
that directory every run, so two totals could never be compared back to
back. On a fingerprint-valid run it also appends those rows, prefixed
with run/date/sha, to build/ci-timing-history.tsv. This tool compares
the last two recorded snapshots, or two given .t/history files, summing
duplicate step rows per lane.
"""

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HISTORY = os.path.join(ROOT, "build", "ci-timing-history.tsv")


def _int(text):
    try:
        return int(text)
    except ValueError:
        return None


def parse(text, label="history"):
    """Snapshots as [(meta, {lane: seconds})] from history or .t text."""
    groups = {}
    order = []
    per_lane = {}
    for line in text.splitlines():
        f = line.split("\t")
        if len(f) >= 6 and _int(f[4]) is not None:
            run = f[0]
            if run not in groups:
                groups[run] = ("%s %s" % (f[1], f[2]), {})
                order.append(run)
            lane = f[3]
            groups[run][1][lane] = groups[run][1].get(lane, 0) + int(f[4])
        elif len(f) >= 3 and _int(f[0]) is not None:
            per_lane[f[1]] = per_lane.get(f[1], 0) + int(f[0])
    if order:
        return [groups[r] for r in order]
    return [(label, per_lane)] if per_lane else []


def diff_rows(old, new):
    """[(lane, old, new, delta, pct, note)] with None where a lane is absent."""
    rows = []
    for lane in sorted(set(old) | set(new),
                       key=lambda l: (-max(old.get(l, 0), new.get(l, 0)), l)):
        o, n = old.get(lane), new.get(lane)
        if o is None:
            rows.append((lane, None, n, n, None, "only in new"))
        elif n is None:
            rows.append((lane, o, None, -o, None, "only in old"))
        else:
            d = n - o
            rows.append((lane, o, n, d, 100.0 * d / o if o else None, ""))
    return rows


def format_diff(old_meta, old, new_meta, new):
    lines = ["ci timing diff: %s -> %s" % (old_meta, new_meta),
             "   %-12s %8s %8s %8s %8s" % ("lane", "old", "new", "delta", "%")]
    for lane, o, n, d, pct, note in diff_rows(old, new):
        lines.append("   %-12s %8s %8s %+8d %8s%s" % (
            lane,
            "-" if o is None else o,
            "-" if n is None else n,
            d,
            "-" if pct is None else "%+.1f%%" % pct,
            ("  " + note) if note else ""))
    return "\n".join(lines)


def load_one(path):
    snaps = parse(open(path).read(), path)
    return snaps[-1] if snaps else None


def selfcheck():
    ok = True

    def leg(name, got, want):
        nonlocal ok
        if got != want:
            ok = False
        print("  %-46s %s (got %r)" % (name, "ok" if got == want else "FAILED", got))

    def hist(run, date, sha, lane, secs, step):
        return "\t".join(map(str, (run, date, sha, lane, secs, step)))

    text = "\n".join([
        hist(1000, "2026-12-09T10:00:00", "aaa", "main", 60, "build"),
        hist(1000, "2026-12-09T10:00:00", "aaa", "main", 40, "test"),
        hist(1000, "2026-12-09T10:00:00", "aaa", "corelib", 200, "corelib"),
        hist(1000, "2026-12-09T10:00:00", "aaa", "onlyold", 30, "x"),
        hist(2000, "2026-12-10T10:00:00", "bbb", "main", 70, "build"),
        hist(2000, "2026-12-10T10:00:00", "bbb", "main", 50, "test"),
        hist(2000, "2026-12-10T10:00:00", "bbb", "corelib", 180, "corelib"),
        hist(2000, "2026-12-10T10:00:00", "bbb", "onlynew", 50, "y"),
        hist(3000, "2026-12-10T11:00:00", "ccc", "main", 120, "all"),
    ]) + "\n"
    snaps = parse(text)
    leg("[1] duplicate step rows summed per lane", snaps[1][1]["main"], 120)
    leg("[2] snapshots grouped in order", [s[0].split()[1] for s in snaps],
        ["aaa", "bbb", "ccc"])
    rows = {r[0]: r for r in diff_rows(snaps[0][1], snaps[1][1])}
    leg("[3] changed lane delta", rows["main"][3], 20)
    leg("[4] changed lane pct", rows["main"][4], 20.0)
    leg("[5] slower/faster lane", (rows["corelib"][3], rows["corelib"][4]),
        (-20, -10.0))
    leg("[6] lane only in new reported", rows["onlynew"][5], "only in new")
    leg("[7] lane only in old reported", rows["onlyold"][5], "only in old")
    leg("[8] identical runs have zero delta",
        [r[3] for r in diff_rows(snaps[1][1], snaps[1][1])], [0, 0, 0])
    t = parse("10\tmain\ta\n15\tmain\tb\n5\trest\tc\n", "x.t")
    leg("[9] .t rows summed per lane", t[0][1], {"main": 25, "rest": 5})
    out = format_diff(snaps[0][0], snaps[0][1], snaps[1][0], snaps[1][1])
    leg("[10] one-sided lanes named in output",
        ("only in new" in out, "only in old" in out), (True, True))
    print("ci-timing-diff selfcheck: %s" % ("ok" if ok else "FAILED"))
    return 0 if ok else 1


def main(argv):
    if argv == ["--selfcheck"]:
        return selfcheck()
    if not argv:
        if not os.path.exists(HISTORY):
            print("ci timing diff: no history at build/ci-timing-history.tsv yet")
            return 0
        snaps = parse(open(HISTORY).read(), HISTORY)
        if len(snaps) < 2:
            print("ci timing diff: only one recorded snapshot; no previous run to diff")
            return 0
        (om, old), (nm, new) = snaps[-2], snaps[-1]
    elif len(argv) == 2:
        got = [load_one(p) for p in argv]
        if got[0] is None or got[1] is None:
            print("ci_timing_diff: no timing rows in %s" %
                  argv[0 if got[0] is None else 1], file=sys.stderr)
            return 2
        (om, old), (nm, new) = got
    else:
        print("usage: ci_timing_diff.py [--selfcheck | OLD NEW]", file=sys.stderr)
        return 2
    print(format_diff(om, old, nm, new))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
