#!/bin/sh
# Verifies guard/debug.assert/strided bounds-check elision and --json reports.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

mkdir -p "$tmp/ok" "$tmp/trap"
cat >"$tmp/ok/main.ty" <<'TY'
package main
import "core:debug"
import "core:io"

fn guarded_get(xs: [int], i: int) -> int:
    if i >= 0 and i < len(xs):
        return xs[i]
    return -1

fn early_exit_sum3(xs: [int], i: int) -> int:
    if i < 0 or i + 2 >= len(xs):
        return 0
    s := xs[i]
    s += xs[i + 1]
    s += xs[i + 2]
    return s

fn assert_strided_nested(pos: inout [int], n: int) -> int:
    debug.assert(n >= 0 and n <= len(pos) / 3, "pos too small")
    acc := 0
    for i := 0; i < n; i += 1:
        for r := 0; r < 2; r += 1:
            acc += pos[i * 3]
            acc += pos[i * 3 + 1]
            acc += pos[i * 3 + 2]
        v := pos[i * 3]
        pos[i * 3] = v + 1
    return acc

fn strided_loop(rgba: [int]) -> int:
    s := 0
    for i := 0; i * 4 + 3 < len(rgba); i += 1:
        s += rgba[i * 4]
        s += rgba[i * 4 + 1]
        s += rgba[i * 4 + 2]
        s += rgba[i * 4 + 3]
    return s

fn main():
    xs := [10, 20, 30, 40]
    pos := [1, 2, 3, 4, 5, 6]
    rgba := [1, 2, 3, 4, 5, 6, 7, 8]
    a := guarded_get(xs, 2) + guarded_get(xs, 9)
    b := early_exit_sum3(xs, 1) + early_exit_sum3(xs, 3)
    c := assert_strided_nested(&pos, 2)
    d := strided_loop(rgba)
    e := 0
    if io.exists("/nonexistent_tycho_rattle_probe"):
        e = 1
    println(f"a={a} b={b} c={c} d={d} p0={pos[0]} p3={pos[3]} e={e}")
TY

cat >"$tmp/trap/main.ty" <<'TY'
package main
import "core:debug"

fn bad(xs: [int], n: int) -> int:
    debug.assert(n >= 0 and n <= len(xs) / 3, "bad_len")
    return xs[0]

fn main():
    println(str(bad([1, 2], 1)))
TY

./tychoc "$tmp/ok/main.ty" -o "$tmp/elided" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/ok/main.ty" -o "$tmp/checked" >/dev/null
got1=$("$tmp/elided")
got2=$("$tmp/checked")
want="a=29 b=90 c=42 d=36 p0=2 p3=5 e=0"
[ "$got1" = "$want" ] || { echo "bounds-rattle: elided got '$got1' want '$want'"; exit 1; }
[ "$got2" = "$want" ] || { echo "bounds-rattle: checked got '$got2' want '$want'"; exit 1; }

./tychoc "$tmp/trap/main.ty" -o "$tmp/trap_bin" >/dev/null
if "$tmp/trap_bin" >"$tmp/trap.out" 2>"$tmp/trap.err"; then
    echo "bounds-rattle: false debug.assert did not trap"; exit 1
fi
grep -q "debug: bad_len" "$tmp/trap.err" || { echo "bounds-rattle: missing assert message"; exit 1; }

./tychoc --bounds-report --json "$tmp/ok/main.ty" >"$tmp/bounds.json"
./tychoc --copy-report --json "$tmp/ok/main.ty" >"$tmp/copy.json"
./tychoc --effect-census --json "$tmp/ok/main.ty" >"$tmp/effects.json"

python3 - "$tmp/bounds.json" "$tmp/copy.json" "$tmp/effects.json" <<'PY'
import json, sys

b = json.load(open(sys.argv[1]))
assert b["report"] == "bounds", b
by_fn = {f["name"]: f for f in b["functions"]}
for nm, want_e in [
    ("guarded_get", 1),
    ("early_exit_sum3", 3),
    ("assert_strided_nested", 5),
    ("strided_loop", 4),
]:
    assert nm in by_fn, f"missing fn {nm}: {by_fn.keys()}"
    assert by_fn[nm]["kept"] == 0, f"{nm} kept={by_fn[nm]['kept']} sites={by_fn[nm]['sites']}"
    assert by_fn[nm]["elided"] == want_e, f"{nm} elided={by_fn[nm]['elided']} want={want_e}"

c = json.load(open(sys.argv[2]))
assert c["report"] == "copy", c
assert isinstance(c["functions"], list), c

e = json.load(open(sys.argv[3]))
assert e["report"] == "effects", e
assert e["counts"].get("fs", 0) >= 1, e
assert any(s["name"] == "io.exists" for s in e["sites"]), e
PY

echo "bounds-rattle: ok (guarded, early-exit, debug.assert+strided, strided-loop elided; trap verified; --json valid)"
