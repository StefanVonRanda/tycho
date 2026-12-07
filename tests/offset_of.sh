#!/bin/sh
# offset_of$ must agree with the layout the C backend emits. The companion
# includes that generated C, so its numbers come from offsetof on the real
# struct rather than from a hand-written expectation.
set -eu
cd "$(dirname "$0")/.."
CC=${CC:-cc}
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM
for tc in tychoc tychoc1; do
    ./$tc tests/offset_of.ty --emit-c -o "$t/gen" >/dev/null
    $CC -O2 -fwrapv -std=c11 -DTYCHO_OFFSET_OF_GENERATED="\"$t/gen.c\"" \
        tests/offset_of.c -lm -pthread -o "$t/oracle"
    ./$tc tests/offset_of.ty -o "$t/prog" >/dev/null
    "$t/prog" >"$t/prog.out"
    "$t/oracle" >"$t/oracle.out"
    if ! cmp -s "$t/oracle.out" "$t/prog.out"; then
        echo "offset_of: $tc disagreed with offsetof() on the emitted struct" >&2
        diff "$t/oracle.out" "$t/prog.out" | sed 's/^/  /' >&2
        exit 1
    fi
done
echo "offset-of: every field offset equals offsetof() on the emitted struct"
