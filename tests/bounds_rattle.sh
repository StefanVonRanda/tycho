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


# --- guarded arithmetic facts: bounded positive/non-zero divisor, shift count
# range, negation wrap. Direct lowering only when proven; mutated/partial
# guards keep the runtime checks and still trap. ---
mkdir -p "$tmp/ops" "$tmp/ops_trap"
cat >"$tmp/ops/main.ty" <<'TY'
package main

fn set_neg(p: inout int):
    p = -1

fn div_pos(x: int, d: int) -> int:
    if d > 0:
        return x / d
    return 0

fn mod_pos(x: int, d: int) -> int:
    if d >= 1:
        return x % d
    return 0

fn div_nz_nm1(x: int, d: int) -> int:
    if d != 0 and d != -1:
        return x / d
    return 0

fn div_only_nz(x: int, d: int) -> int:
    if d != 0:
        return x / d
    return 0

fn div_mut(x: int, d: int) -> int:
    if d > 0:
        d = -1
        return x / d
    return 0

fn div_addr(x: int, d: int) -> int:
    if d > 0:
        set_neg(&d)
        return x / d
    return 0

fn shift_guard(x: int, k: int) -> int:
    if k >= 0 and k < 64:
        return x << k
    return 0

fn shift_loop(x: int) -> int:
    s := 0
    for k := 0; k < 64; k += 1:
        s += x << k
    return s

fn shift_wide(x: int, k: int) -> int:
    if k >= 0:
        return x << k
    return 0

fn raw_div(x: int, d: int) -> int:
    return x / d

fn neg_wrap(x: int) -> int:
    return -x

fn main():
    a := args()
    im := -9223372036854775807 - 1
    if a[1] == "dpos":
        println(str(div_pos(100, 4)) + " " + str(mod_pos(100, 7)) + " " + str(div_pos(-100, 3)))
    elif a[1] == "dnz":
        println(str(div_nz_nm1(100, 4)) + " " + str(div_nz_nm1(-100, -3)))
    elif a[1] == "onlynz":
        println(str(div_only_nz(im, -1)))
    elif a[1] == "mut":
        println(str(div_mut(im, 2)))
    elif a[1] == "addr":
        println(str(div_addr(im, 2)))
    elif a[1] == "raw0":
        println(str(raw_div(1, 0)))
    elif a[1] == "sh":
        println(str(shift_guard(3, 4)) + " " + str(shift_loop(1)) + " " + str(shift_guard(1, 64)))
    elif a[1] == "swide":
        println(str(shift_wide(1, 64)))
    elif a[1] == "sneg":
        println(str(shift_wide(1, -1)))
    else:
        println(str(neg_wrap(im)))
TY

cat >"$tmp/ops_trap/main.ty" <<'TY'
package main

fn div_ovf(x: int, d: int) -> int:
    return x / d

fn shift_neg(x: int, k: int) -> int:
    return x << k

fn main():
    a := args()
    im := -9223372036854775807 - 1
    if a[1] == "div":
        println(str(div_ovf(im, -1)))
    else:
        println(str(shift_neg(1, -1)))
TY

./tychoc "$tmp/ops/main.ty" -o "$tmp/ops/elided" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/ops/main.ty" -o "$tmp/ops/checked" >/dev/null
check_ops() {
    exe="$1"; tag="$2"
    for spec in "dpos:25 2 -33" "dnz:25 33" "sh:48 -1 0" "swide:0" "neg:-9223372036854775808"; do
        mode=${spec%%:*}; want=${spec#*:}
        got=$("$exe" "$mode")
        [ "$got" = "$want" ] || { echo "bounds-rattle: $tag $mode got '$got' want '$want'"; exit 1; }
    done
}
check_ops "$tmp/ops/elided" elided
check_ops "$tmp/ops/checked" checked
for spec in "onlynz:division overflow" "mut:division overflow" "addr:division overflow" "raw0:division by zero"; do
    mode=${spec%%:*}; msg=${spec#*:}
    for exe in "$tmp/ops/elided" "$tmp/ops/checked"; do
        if "$exe" "$mode" >"$tmp/ops_$mode.out" 2>"$tmp/ops_$mode.err"; then
            echo "bounds-rattle: $mode did not trap ($exe)"; exit 1
        fi
        grep -q "$msg" "$tmp/ops_$mode.err" || {
            echo "bounds-rattle: $mode wrong trap ($exe): $(cat "$tmp/ops_$mode.err")"; exit 1;
        }
    done
done

./tychoc --emit-c "$tmp/ops/main.ty" -o "$tmp/ops_c" >/dev/null
python3 - "$tmp/ops_c.c" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"static inline TYCHO_UNUSED [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing emitted body for {name}"
    return m.group(1)
for nm in ("h_div_pos", "h_mod_pos", "h_div_nz_nm1"):
    b = body(nm)
    assert "tycho_idiv" not in b and "tycho_imod" not in b, (nm, b)
assert " / " in body("h_div_pos") and " % " in body("h_mod_pos")
for nm in ("h_div_only_nz", "h_div_mut", "h_div_addr"):
    b = body(nm)
    assert "tycho_idiv" in b, (nm, b)
for nm in ("h_shift_guard", "h_shift_loop"):
    b = body(nm)
    assert "tycho_shl_i" not in b and "tycho_shift_count" not in b, (nm, b)
    assert "<<" in b, (nm, b)
for nm in ("h_shift_wide", "h_raw_div"):
    b = body(nm)
    assert "tycho_shl_i" in b or "tycho_idiv" in b, (nm, b)
assert "tycho_idiv" in body("h_raw_div")
PY

./tychoc --bounds-report --json "$tmp/ops/main.ty" >"$tmp/ops_bounds.json"
python3 - "$tmp/ops_bounds.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
assert b["report"] == "bounds", b
assert isinstance(b["functions"], list) and b["functions"], b
for f in b["functions"]:
    assert isinstance(f["kept"], int) and isinstance(f["elided"], int), f
PY

./tychoc "$tmp/ops_trap/main.ty" -o "$tmp/ops_trap/bin" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/ops_trap/main.ty" -o "$tmp/ops_trap/bin2" >/dev/null
for exe in "$tmp/ops_trap/bin" "$tmp/ops_trap/bin2"; do
    if "$exe" div >"$tmp/opt1.out" 2>"$tmp/opt1.err"; then
        echo "bounds-rattle: division overflow trap missing ($exe)"; exit 1
    fi
    grep -q "division overflow" "$tmp/opt1.err" || { cat "$tmp/opt1.err"; exit 1; }
    if "$exe" shift >"$tmp/opt2.out" 2>"$tmp/opt2.err"; then
        echo "bounds-rattle: negative shift trap missing ($exe)"; exit 1
    fi
    grep -q "negative shift count" "$tmp/opt2.err" || { cat "$tmp/opt2.err"; exit 1; }
done

echo "bounds-rattle: ok (guarded, early-exit, debug.assert+strided, strided-loop elided; guarded div/mod/shift direct, unproved/mutated traps verified; --json valid)"
