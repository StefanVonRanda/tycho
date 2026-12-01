#!/bin/sh
# FRICTION 275: TYCHO_ARENA_STATS adds up and says who holds memory now --
# arenas created == torn down + already empty with early returns firing, and
# the report carries `live now` and the blocks held by arena.
set -eu
cd "$(dirname "$0")/.."
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT HUP INT TERM
for cc in tychoc tychoc1; do
    ./$cc tests/arena_stats_report.ty -o "$t/$cc" >/dev/null
    TYCHO_ARENA_STATS=1 "$t/$cc" >"$t/out" 2>"$t/err"
    [ "$(cat "$t/out")" = 1000 ] || { echo "arena-stats-report: $cc printed $(cat "$t/out")" >&2; exit 1; }
    awk '/arenas:/ { c = $2; d = $4; e = $7 } END { if (c == "" || c != d + e) exit 1 }' "$t/err" || {
        grep "arenas:" "$t/err" >&2; echo "arena-stats-report: $cc arena counts do not add up" >&2; exit 1; }
    grep -q "^  live now: " "$t/err" && grep -q "blocks held now, by arena" "$t/err" || {
        echo "arena-stats-report: $cc report lacks live now / blocks held" >&2; exit 1; }
done
echo "arena-stats-report: arena counts add up through early returns; live now and holders reported"
