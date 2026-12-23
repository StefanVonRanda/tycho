#!/bin/sh
# Safe-load bounds pattern: a guarded fixed-width load (`pos + N <= len(data)`)
# elides its per-byte checks in --bounds-report for if-guards, for-loops and
# conditional loops, while missing lower bounds, out-of-margin loads and loop
# mutations stay checked and still trap.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tycho-bounds-safe-load.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

mkdir -p "$tmp/ok" "$tmp/trap"
cat >"$tmp/ok/main.ty" <<'TY'
package main

fn guard_ok(data: [u8], pos: int) -> int:
    if pos >= 0 and pos + 16 <= len(data):
        a := to_int(data[pos])
        b := to_int(data[pos + 8])
        c := to_int(data[pos + 15])
        return a + b + c
    return 0

fn guard_safe_sub(data: [u8], pos: int) -> int:
    if pos >= 0 and pos <= len(data) - 16:
        return to_int(data[pos]) + to_int(data[pos + 15])
    return 0

fn guard_no_lower(data: [u8], pos: int) -> int:
    if pos + 16 <= len(data):
        return to_int(data[pos])
    return 0

fn loop_for_le(data: [u8]) -> int:
    s := 0
    for pos := 0; pos + 16 <= len(data); pos += 16:
        s += to_int(data[pos])
        s += to_int(data[pos + 8])
        s += to_int(data[pos + 15])
    return s

fn loop_for_lt(data: [u8]) -> int:
    s := 0
    for pos := 0; pos + 16 < len(data); pos += 16:
        s += to_int(data[pos])
        s += to_int(data[pos + 16])
    return s

fn loop_cond_le(data: [u8]) -> int:
    s := 0
    pos := 0
    for pos + 16 <= len(data):
        s += to_int(data[pos])
        s += to_int(data[pos + 15])
        pos += 16
    return s

fn loop_for_oob(data: [u8]) -> int:
    s := 0
    for pos := 0; pos + 16 <= len(data); pos += 16:
        s += to_int(data[pos + 16])
    return s

fn loop_reassign(data: [u8]) -> int:
    s := 0
    for pos := 0; pos + 16 <= len(data); pos += 16:
        s += to_int(data[pos])
        data = from_bytes$([u8])(to_bytes(""))
    return s

fn main():
    s := "0123456789abcdef0123456789abcdef"
    b := from_bytes$([u8])(to_bytes(s))
    println(str(guard_ok(b, 0)) + " " + str(guard_ok(b, 3)) + " " + str(guard_ok(b, 17)) +
            " " + str(guard_safe_sub(b, 0)) + " " + str(guard_safe_sub(b, 16)) +
            " " + str(guard_no_lower(b, 0)) + " " + str(loop_for_le(b)) +
            " " + str(loop_for_lt(b)) + " " + str(loop_cond_le(b)))
    if len(s) < 0:
        println(str(loop_for_oob(b)) + str(loop_reassign(b)))
TY

cat >"$tmp/trap/main.ty" <<'TY'
package main

fn guard_no_lower(data: [u8], pos: int) -> int:
    if pos + 16 <= len(data):
        return to_int(data[pos])
    return 0

fn loop_for_oob(data: [u8]) -> int:
    s := 0
    for pos := 0; pos + 16 <= len(data); pos += 16:
        s += to_int(data[pos + 16])
    return s

fn main():
    a := args()
    b := from_bytes$([u8])(to_bytes("0123456789abcdef0123456789abcdef"))
    if a[1] == "neg":
        println(str(guard_no_lower(b, -1)))
    else:
        println(str(loop_for_oob(b)))
TY

./tychoc "$tmp/ok/main.ty" -o "$tmp/elided" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/ok/main.ty" -o "$tmp/checked" >/dev/null
got1=$("$tmp/elided")
got2=$("$tmp/checked")
[ "$got1" = "$got2" ] || { echo "bounds-safe-load: elided '$got1' != checked '$got2'"; exit 1; }

./tychoc --bounds-report --json "$tmp/ok/main.ty" >"$tmp/bounds.json"
python3 - "$tmp/bounds.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
assert b["report"] == "bounds", b
by = {f["name"]: (f["kept"], f["elided"]) for f in b["functions"]}
want = {
    "guard_ok": (0, 3),
    "guard_safe_sub": (0, 1),
    "guard_no_lower": (1, 0),
    "loop_for_le": (0, 3),
    "loop_for_lt": (0, 2),
    "loop_cond_le": (0, 2),
    "loop_for_oob": (1, 0),
    "loop_reassign": (1, 0),
}
for nm, w in want.items():
    assert nm in by, f"missing fn {nm}: {sorted(by)}"
    assert by[nm] == w, f"{nm}: got {by[nm]} want {w}"
PY

./tychoc "$tmp/trap/main.ty" -o "$tmp/trap_bin" >/dev/null
if "$tmp/trap_bin" neg >"$tmp/neg.out" 2>"$tmp/neg.err"; then
    echo "bounds-safe-load: guard without lower bound did not trap"; exit 1
fi
grep -q "out of bounds" "$tmp/neg.err" || {
    echo "bounds-safe-load: missing negative-index trap:"; cat "$tmp/neg.err"; exit 1;
}
if "$tmp/trap_bin" oob >"$tmp/oob.out" 2>"$tmp/oob.err"; then
    echo "bounds-safe-load: out-of-margin access did not trap"; exit 1
fi
grep -q "out of bounds" "$tmp/oob.err" || {
    echo "bounds-safe-load: missing out-of-margin trap:"; cat "$tmp/oob.err"; exit 1;
}
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/trap/main.ty" -o "$tmp/trap_checked" >/dev/null
for mode in neg oob; do
    if "$tmp/trap_checked" "$mode" >"$tmp/c.out" 2>"$tmp/c.err"; then
        echo "bounds-safe-load: checked trap fixture '$mode' did not trap"; exit 1
    fi
    grep -q "out of bounds" "$tmp/c.err" || {
        echo "bounds-safe-load: checked trap '$mode' missing message:"; cat "$tmp/c.err"; exit 1;
    }
done

echo "bounds-safe-load: ok (if/for/conditional safe loads elided; missing lower bound, out-of-margin and mutation kept; traps verified)"
