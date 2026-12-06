#!/bin/sh
# FRICTION 274, compiler side: replacing a string field, a [string] field and
# a field with a reslice of itself every iteration reclaims the displaced
# buffers -- 4x the iterations take no more OS blocks. Includes the FRICTION
# 277 shapes: inline `"line " + str(k)` and f-string pushes.
set -eu
cd "$(dirname "$0")/.."
t="$(mktemp -d)"
trap 'rm -rf "$t"' EXIT HUP INT TERM
blocks() {
    N=$2 TYCHO_ARENA_STATS=1 "$1" 2>&1 >/dev/null | awk '/OS reserved:/ { print $(NF-1) }'
}
for cc in tychoc tychoc1; do
    ./$cc tests/pkg/field_string_recycle/main.ty -o "$t/$cc" >/dev/null
    a=$(blocks "$t/$cc" 20000)
    b=$(blocks "$t/$cc" 80000)
    [ -n "$a" ] && [ "$a" = "$b" ] || {
        echo "field-string-recycle-scale: $cc took $a OS blocks for 20000 steps, $b for 80000" >&2
        exit 1
    }
done
echo "field-string-recycle-scale: replaced string-bearing fields are reclaimed under both compilers"
