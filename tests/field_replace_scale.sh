#!/bin/sh
# FRICTION 274: a field replaced through an inout, every iteration, recycles
# the displaced value in the owner's arena -- 4x the iterations take no more
# OS blocks. Before the fix the probe grew ~1 KB an iteration.
set -eu
cd "$(dirname "$0")/.."
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT HUP INT TERM
blocks() {
    N=$2 TYCHO_ARENA_STATS=1 "$1" 2>&1 >/dev/null | awk '/OS reserved:/ { print $(NF-1) }'
}
for cc in tychoc tychoc1; do
    ./$cc tests/field_replace_scale.ty -o "$t/$cc" >/dev/null
    a=$(blocks "$t/$cc" 20000)
    b=$(blocks "$t/$cc" 80000)
    [ -n "$a" ] && [ "$a" = "$b" ] || {
        echo "field-replace-scale: $cc took $a OS blocks for 20000 replacements, $b for 80000" >&2
        exit 1
    }
done
echo "field-replace-scale: replaced fields, struct copies and re-made arrays stay bounded under both compilers"
