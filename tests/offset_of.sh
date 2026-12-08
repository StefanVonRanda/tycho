#!/bin/sh
# offset_of$ must agree with the layout the C backend emits. The companion
# includes that generated C, so its numbers come from offsetof on the real
# struct rather than from a hand-written expectation.
#
# The TIR's struct metadata (compiler/types/zlayout.ty) is the same layout read
# WITHOUT a C compiler, and it must reach the same answer: --layout prints what
# C sees, and that is diffed against the dump for the same structs.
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
# `$t/oracle` was compiled from the C tychoc1 emitted in the last pass.
"$t/oracle" --layout >"$t/lay.out"
./tychoc1 tests/offset_of.ty --emit-tir >"$t/tir" 2>"$t/tir.err" || {
    echo "offset_of: --emit-tir refused the fixture:" >&2
    cat "$t/tir.err" >&2
    exit 1
}
python3 - "$t/tir" "$t/lay.out" <<'PY'
import sys

want = {}
for ln in open(sys.argv[2]):
    p = ln.split()
    if p[0] == "lay":
        want[("lay", p[1])] = (int(p[2]), int(p[3]))
    elif p[0] == "off":
        want[("off", p[1], p[2])] = int(p[3])
if not want:
    print("offset-of: FAILED — the C oracle printed no layout (--layout broken?)")
    sys.exit(1)

got = {}
for ln in open(sys.argv[1]):
    if not ln.startswith("struct "):
        continue
    p = ln.split()
    name = p[1]
    align = size = None
    for tok in p[2:]:
        if tok.startswith("align="):
            align = int(tok[6:])
        elif tok.startswith("size="):
            size = int(tok[5:])
        elif ":" in tok:
            field, rest = tok.split(":", 1)
            got[("off", name, field)] = int(rest.rsplit("@", 1)[1])
    got[("lay", name)] = (size, align)

bad = 0
for k, v in sorted(want.items()):
    if got.get(k) != v:
        print("  TIR %s is %r, C says %r" % ("/".join(k), got.get(k), v))
        bad = 1
if bad:
    print("offset-of: FAILED — the TIR's struct layout disagreed with C's")
    sys.exit(1)
print("offset-of: TIR struct metadata agrees with the C compiler's layout")
PY
echo "offset-of: every field offset equals offsetof() on the emitted struct"
