#!/bin/sh
# Slice bounds proof/elision and `requires(cond)` preconditions:
#   * slice proof elides the array/soa runtime guard when 0<=lo, lo<=hi,
#     hi<=len(base) follow from guards, monotone loops, fixed/minlen facts or
#     preconditions; unproved slices keep the guard and still trap
#   * requires(cond) parses (multiple allowed), typechecks bool in parameter
#     scope, emits a deterministic entry check naming location + condition,
#     and lets the prover use the facts when they survive invalidation
#   * generic/monomorph clones, recursion, aliasing/mutation/escape
#     invalidation, invalid declarations, emitted C assertions, strict
#     GCC+Clang builds, TYCHOC_NO_BOUNDS_ELISION parity, prove determinism.
set -eu
cd "$(dirname "$0")/.."
T="${TMPDIR:-/tmp}/tycho-requires.$$"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/ok" "$T/trap" "$T/ids"
export TYCHO_CORELIB="$PWD/corelib"
TYCHOC="${TYCHOC:-./tychoc}"
fail() { echo "requires: FAILED -- $*" >&2; exit 1; }
WFLAGS='-Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function -Wno-misleading-indentation -Wno-unused-but-set-variable -Wno-unused-variable'
[ -x "$TYCHOC" ] || fail "no $TYCHOC -- run 'make tychoc' first"

cat >"$T/ok/main.ty" <<'TY'
package main

requires(n >= 0 and n < 64) fn shl(x: int, n: int) -> int:
    return x << n

requires(d > 0) fn div_pos(x: int, d: int) -> int:
    return x / d

requires(d != 0) fn div_nz(x: int, d: int) -> int:
    return x / d

requires(i < len(xs)) requires(i >= 0) fn at(xs: [int], i: int) -> int:
    return xs[i]

requires(lo >= 0 and lo <= hi and hi <= len(xs)) fn sl(xs: [int], lo: int, hi: int) -> int:
    p := xs[lo:hi]
    s := 0
    for i := 0; i < len(p); i += 1:
        s += p[i]
    return s

requires(i >= 0 and i < len(xs)) fn gat(xs: [$T], i: int) -> $T:
    return xs[i]

requires(n >= 0) fn rsum(n: int) -> int:
    if n <= 0:
        return 0
    return n + rsum(n - 1)

fn guard_sl(xs: [int], lo: int, hi: int) -> int:
    if lo >= 0 and lo <= hi and hi <= len(xs):
        p := xs[lo:hi]
        return len(p)
    return -1

fn loop_sl(xs: [int]) -> int:
    s := 0
    for i := 0; i < len(xs); i += 1:
        p := xs[i:]
        s += len(p)
    return s

fn min_sl(xs: [int]) -> int:
    if len(xs) >= 4:
        p := xs[1:4]
        return len(p)
    return 0

struct Box:
    items: [int]

fn field_sl(b: Box, lo: int, hi: int) -> int:
    if lo >= 0 and lo <= hi and hi <= len(b.items):
        p := b.items[lo:hi]
        return len(p)
    return 0

struct P:
    x: int
    y: int

requires(lo >= 0 and lo <= hi and hi <= len(ps)) fn soa_sl(ps: soa [P], lo: int, hi: int) -> int:
    q := ps[lo:hi]
    return len(q)

fn whole_sl(xs: [int]) -> int:
    p := xs[:]
    return len(p)

requires(a >= 0 and a <= b and b <= len(s)) fn ssl(s: string, a: int, b: int) -> string:
    return s[a:b]

fn main():
    xs := [10, 20, 30, 40]
    b := Box([1, 2, 3, 4, 5])
    ps := soa []P
    push(ps, P(1, 2))
    push(ps, P(3, 4))
    push(ps, P(5, 6))
    a := at(xs, 2)
    q := gat(xs, 1)
    w := gat(["aa", "bb"], 1)
    parts := ssl("abcdef", 1, 4)
    println(str(shl(2, 3)) + " " + str(div_pos(20, 4)) + " " + str(div_nz(9, 3)) +
            " " + str(a) + " " + str(q) + " " + str(w) + " " + str(rsum(3)) +
            " " + str(sl(xs, 1, 3)) + " " + str(guard_sl(xs, 1, 2)) +
            " " + str(loop_sl(xs)) + " " + str(min_sl(xs)) +
            " " + str(field_sl(b, 0, 3)) + " " + str(soa_sl(ps, 1, 3)) +
            " " + str(whole_sl(xs)) + " " + parts)
TY

cat >"$T/trap/main.ty" <<'TY'
package main

fn set_neg(p: inout int):
    p = -1

fn sum(xs: [int]) -> int:
    s := 0
    for i := 0; i < len(xs); i += 1:
        s += xs[i]
    return s

requires(n >= 0) fn need_nonneg(n: int) -> int:
    return n + 1

requires(n >= 0) fn rsum(n: int) -> int:
    if n <= 0:
        return 0
    return n + rsum(n - 1)

requires(lo >= 0 and lo <= hi and hi <= len(xs)) fn sl(xs: [int], lo: int, hi: int) -> int:
    p := xs[lo:hi]
    return len(p)

requires(d > 0) fn div_pos(x: int, d: int) -> int:
    return x / d

requires(i >= 0 and i < len(xs)) fn gat(xs: [$T], i: int) -> $T:
    return xs[i]

fn guard_upper_only(xs: [int], hi: int) -> int:
    if hi <= len(xs):
        p := xs[0:hi]
        return len(p)
    return -1

fn raw_sl(xs: [int], lo: int, hi: int) -> int:
    p := xs[lo:hi]
    return len(p)

requires(d != 0) fn mutated(x: int, d: int) -> int:
    d = d - 2
    return x / d

requires(d > 0) fn aliased(x: int, d: int) -> int:
    set_neg(&d)
    return x / d

requires(i >= 0 and i < len(xs)) fn escaped(xs: [int], i: int) -> int:
    return sum(xs) + xs[i]

requires(i >= 0 and i < len(xs)) fn at(xs: [int], i: int) -> int:
    return xs[i]

fn shrink(xs: inout [int]):
    pop(xs)

fn call_after_shrink(xs: inout [int], i: int) -> int:
    if i >= 0 and i < len(xs):
        shrink(&xs)
        return at(xs, i)
    return -1

requires(d > 0) fn pos_only(d: int) -> int:
    return d

fn caller_mutates(d: int) -> int:
    if d > 0:
        d = 0 - 1
        return pos_only(d)
    return 0

fn main():
    arg := args()
    xs := [1, 2, 3, 4]
    if len(arg) > 1 and arg[1] == "req":
        println(str(need_nonneg(-1)))
    elif len(arg) > 1 and arg[1] == "rec":
        println(str(rsum(-1)))
    elif len(arg) > 1 and arg[1] == "slicepre":
        println(str(sl(xs, 2, 1)))
    elif len(arg) > 1 and arg[1] == "slicepre2":
        println(str(sl(xs, -1, 2)))
    elif len(arg) > 1 and arg[1] == "generic":
        println(str(gat(xs, 9)))
    elif len(arg) > 1 and arg[1] == "upper":
        println(str(guard_upper_only(xs, -1)))
    elif len(arg) > 1 and arg[1] == "raw":
        println(str(raw_sl(xs, 3, 1)))
    elif len(arg) > 1 and arg[1] == "divzero":
        println(str(mutated(8, 2)))
    elif len(arg) > 1 and arg[1] == "alias":
        println(str(aliased(8, 2)))
    elif len(arg) > 1 and arg[1] == "escape":
        println(str(escaped(xs, 2)))
    elif len(arg) > 1 and arg[1] == "divpos":
        println(str(div_pos(20, 4)))
    elif len(arg) > 1 and arg[1] == "mutcall":
        println(str(caller_mutates(5)))
    elif len(arg) > 1 and arg[1] == "shrinkcall":
        xs2 := [1, 2, 3]
        println(str(call_after_shrink(&xs2, 2)))
    else:
        println(str(guard_upper_only(xs, 2)) + " " + str(raw_sl(xs, 1, 3)) + " " +
                str(div_pos(20, 4)))
TY

cat >"$T/ids/main.ty" <<'TY'
package main

fn requires(x: int) -> int:
    return x + 1

fn use_local() -> int:
    requires := 3
    return requires

fn main():
    println(str(requires(4)) + " " + str(use_local()))
TY

# --- positive fixture: runtime, prove report, emitted C ---------------------
want="16 5 3 30 20 bb 6 50 1 10 3 3 2 4 bcd"
"$TYCHOC" "$T/ok/main.ty" -o "$T/ok/bin" >/dev/null
got=$("$T/ok/bin")
[ "$got" = "$want" ] || fail "ok runtime got '$got' want '$want'"
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" "$T/ok/main.ty" -o "$T/ok/bin_noelide" >/dev/null
got2=$("$T/ok/bin_noelide")
[ "$got2" = "$want" ] || fail "ok TYCHOC_NO_BOUNDS_ELISION runtime got '$got2' want '$want'"
# the TYCHO_ spelling is accepted as an alias too
TYCHO_NO_BOUNDS_ELISION=1 "$TYCHOC" "$T/ok/main.ty" -o "$T/ok/bin_noelide2" >/dev/null
[ "$("$T/ok/bin_noelide2")" = "$want" ] || fail "TYCHO_NO_BOUNDS_ELISION parity broke runtime"

"$TYCHOC" --prove --json "$T/ok/main.ty" >"$T/ok/p1.json"
"$TYCHOC" --prove --json "$T/ok/main.ty" >"$T/ok/p2.json"
cmp -s "$T/ok/p1.json" "$T/ok/p2.json" || fail "prove JSON not deterministic"
"$TYCHOC" --json --prove "$T/ok/main.ty" >"$T/ok/p3.json"
cmp -s "$T/ok/p1.json" "$T/ok/p3.json" || fail "--json order changed prove output"
"$TYCHOC" --prove "$T/ok/main.ty" >"$T/ok/t1.txt"
"$TYCHOC" --prove "$T/ok/main.ty" >"$T/ok/t2.txt"
cmp -s "$T/ok/t1.txt" "$T/ok/t2.txt" || fail "prove text not deterministic"
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --prove --json "$T/ok/main.ty" >"$T/ok/pno.json"
"$TYCHOC" --bounds-report --json "$T/ok/main.ty" >"$T/ok/bounds.json"

"$TYCHOC" --emit-c "$T/ok/main.ty" -o "$T/ok/on" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --emit-c "$T/ok/main.ty" -o "$T/ok/off" >/dev/null

python3 - "$T/ok/p1.json" "$T/ok/t1.txt" "$T/ok/pno.json" "$T/ok/on.c" "$T/ok/off.c" "$T/ok/bounds.json" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
assert d["schema"] == "tycho-prove/v1"
assert d["totals"] == {"proved": 23, "kept": 4, "obligations": 27}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {
    "bounds": (4, 0), "slice": (8, 0), "div": (1, 1), "shift": (1, 0),
    "nonzero": (2, 0), "requires": (7, 3),
}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
assert src[("slice", "precondition")] == (3, 0), src
assert src[("slice", "slice-guard")] == (2, 0), src
assert src[("slice", "monotone-loop")] == (1, 0), src
assert src[("slice", "dominated-len")] == (1, 0), src
assert src[("slice", "whole-slice")] == (1, 0), src
assert src[("bounds", "precondition")] == (3, 0), src
assert src[("div", "precondition")] == (1, 0), src
assert src[("nonzero", "precondition")] == (2, 0), src
assert src[("shift", "precondition")] == (1, 0), src
assert src[("requires", "call-site")] == (7, 0), src
assert src[("requires", "entry-check")] == (0, 3), src
by = {f["name"]: f for f in d["functions"]}
want_fn = {
    "at": {"bounds": (1, 0), "requires": (1, 0)},
    "sl": {"slice": (1, 0), "bounds": (1, 0), "requires": (1, 0)},
    "gat__int__int": {"bounds": (1, 0), "requires": (1, 0)},
    "gat__string__string": {"bounds": (1, 0), "requires": (1, 0)},
    "guard_sl": {"slice": (1, 0)},
    "loop_sl": {"slice": (1, 0)},
    "min_sl": {"slice": (1, 0)},
    "field_sl": {"slice": (1, 0)},
    "soa_sl": {"slice": (1, 0), "requires": (0, 1)},
    "whole_sl": {"slice": (1, 0)},
    "ssl": {"slice": (1, 0), "requires": (0, 1)},
    "div_pos": {"div": (1, 0), "nonzero": (1, 0), "requires": (1, 0)},
    "div_nz": {"div": (0, 1), "nonzero": (1, 0), "requires": (1, 0)},
    "shl": {"shift": (1, 0), "requires": (1, 0)},
    "rsum": {"requires": (0, 1)},
}
for nm, w in want_fn.items():
    assert nm in by, (nm, list(by))
    got = {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()}
    assert got == w, (nm, got, w)

txt = open(sys.argv[2]).read()
assert txt.startswith("prove: 27 obligations (23 proved, 4 kept) [tycho-prove/v1]\n"), txt[:100]
assert "category slice: 8 proved, 0 kept" in txt, txt
assert "source slice/precondition: 3 proved, 0 kept" in txt, txt
assert "source div/precondition: 1 proved, 0 kept" in txt, txt
assert "source nonzero/precondition: 2 proved, 0 kept" in txt, txt
assert "source shift/precondition: 1 proved, 0 kept" in txt, txt
assert "source requires/call-site: 7 proved, 0 kept" in txt, txt
assert "source requires/entry-check: 0 proved, 3 kept" in txt, txt

dn = json.load(open(sys.argv[3]))
assert dn["totals"] == {"proved": 0, "kept": 27, "obligations": 27}, dn["totals"]
for f in dn["functions"]:
    for s in f["sites"]:
        assert s["verdict"] == "kept", s

def body(src, name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing body {name}"
    return m.group(1)

on = open(sys.argv[4]).read()
off = open(sys.argv[5]).read()
assert "tycho_arr_int_get" not in body(on, "h_at")
for nm in ("h_sl", "h_guard_sl", "h_loop_sl", "h_min_sl", "h_field_sl",
           "h_soa_sl", "h_whole_sl"):
    b = body(on, nm)
    assert "out of bounds" not in b, (nm, b)
assert "tycho_arr_int_get" in body(off, "h_at")
for nm in ("h_guard_sl", "h_loop_sl", "h_min_sl", "h_field_sl",
           "h_soa_sl", "h_whole_sl"):
    b = body(off, nm)
    assert "out of bounds" in b, (nm, b)
# proved direct calls elide the entry check; unproved/recursive keep it.
for nm in ("h_at", "h_gat__int__int", "h_gat__string__string", "h_sl", "h_div_pos",
           "h_div_nz", "h_shl"):
    assert "precondition failed at" not in body(on, nm), nm
    assert "precondition failed at" in body(off, nm), nm
for nm in ("h_soa_sl", "h_ssl", "h_rsum"):
    assert "precondition failed at" in body(on, nm), nm
assert "requires(" in body(on, "h_soa_sl")
assert "tycho_idiv" not in body(on, "h_div_pos") and " / " in body(on, "h_div_pos")
assert "tycho_idiv" in body(on, "h_div_nz")
assert "tycho_shift_count" not in body(on, "h_shl") and "tycho_shl_i" not in body(on, "h_shl")
assert "tycho_shl_i" in body(off, "h_shl")
assert "tycho_idiv" in body(off, "h_div_pos")
# TYCHOC_NO_BOUNDS_ELISION disables requires call-site elision too.
assert "precondition failed at" in body(off, "h_shl")

bb = json.load(open(sys.argv[6]))
assert bb["report"] == "bounds"
PY

# strict GCC + Clang builds of the emitted C and the driver path
for cc9 in "${CC:-cc}" clang; do
    command -v "$cc9" >/dev/null 2>&1 || continue
    $cc9 -O2 -fwrapv -std=c11 $WFLAGS -o "$T/ok/direct-$cc9" "$T/ok/on.c" -lm \
        || fail "emitted C failed $cc9 $WFLAGS"
    [ "$("$T/ok/direct-$cc9")" = "$want" ] || fail "direct $cc9 output changed"
    TYCHO_CFLAGS="$WFLAGS" "$TYCHOC" "$T/ok/main.ty" --cc "$cc9" --fast -o "$T/ok/fast-$cc9" >/dev/null \
        || fail "driver --fast failed under $cc9 $WFLAGS"
    [ "$("$T/ok/fast-$cc9")" = "$want" ] || fail "fast $cc9 output changed"
done

"$TYCHOC" "$T/ids/main.ty" -o "$T/ids/bin" >/dev/null
[ "$("$T/ids/bin")" = "5 3" ] || fail "ordinary identifier `requires` changed behaviour"

# --- trap fixture: runtime violations and invalidation ----------------------
"$TYCHOC" "$T/trap/main.ty" -o "$T/trap/bin" >/dev/null
[ "$("$T/trap/bin")" = "2 2 5" ] || fail "trap ok branch output changed"
"$TYCHOC" --prove --json "$T/trap/main.ty" >"$T/trap/p.json"
"$TYCHOC" --emit-c "$T/trap/main.ty" -o "$T/trap/c" >/dev/null

expect_fail() {
    mode="$1"; pat="$2"
    if "$T/trap/bin" "$mode" >"$T/trap/out" 2>"$T/trap/err"; then
        fail "trap mode $mode did not fail"
    fi
    grep -qF "$pat" "$T/trap/err" || { cat "$T/trap/err"; fail "trap $mode missing '$pat'"; }
}
expect_fail req "precondition failed at"
expect_fail req "requires(n >= 0)"
expect_fail rec "precondition failed at"
expect_fail rec "requires(n >= 0)"
expect_fail slicepre "precondition failed at"
expect_fail slicepre "requires(lo >= 0 and lo <= hi and hi <= len(xs))"
expect_fail slicepre2 "precondition failed at"
expect_fail generic "precondition failed at"
expect_fail generic "requires(i >= 0 and i < len(xs))"
expect_fail upper "tycho: slice [0:-1] out of bounds"
expect_fail raw "tycho: slice [3:1] out of bounds"
expect_fail divzero "tycho: division by zero"
expect_fail mutcall "precondition failed at"
expect_fail mutcall "requires(d > 0)"
expect_fail shrinkcall "precondition failed at"
expect_fail shrinkcall "requires(i >= 0 and i < len(xs))"
[ "$("$T/trap/bin" alias)" = "-8" ] || fail "aliased branch changed"
[ "$("$T/trap/bin" escape)" = "13" ] || fail "escaped branch changed"
[ "$("$T/trap/bin" divpos)" = "5" ] || fail "divpos branch changed"

python3 - "$T/trap/p.json" "$T/trap/c.c" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
by = {f["name"]: f for f in d["functions"]}
def cats(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()}
assert cats("mutated") == {"div": (0, 1), "nonzero": (0, 1), "requires": (1, 0)}, cats("mutated")
assert cats("aliased") == {"div": (0, 1), "nonzero": (0, 1), "requires": (1, 0)}, cats("aliased")
assert cats("escaped") == {"bounds": (1, 0), "requires": (1, 0)}, cats("escaped")
assert cats("at").get("requires") == (0, 1), cats("at")
assert cats("pos_only").get("requires") == (0, 1), cats("pos_only")
assert cats("guard_upper_only").get("slice") == (0, 1), cats("guard_upper_only")
assert cats("raw_sl") == {"slice": (0, 1)}, cats("raw_sl")
assert cats("sl").get("requires") == (0, 1), cats("sl")
src = open(sys.argv[2]).read()
def body(name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing body {name}"
    return m.group(1)
assert "out of bounds" in body("h_raw_sl")
assert "out of bounds" in body("h_guard_upper_only")
assert "out of bounds" not in body("h_sl")
assert "precondition failed at" not in body("h_mutated")
assert "precondition failed at" not in body("h_aliased")
assert "precondition failed at" in body("h_at")
assert "precondition failed at" in body("h_pos_only")
PY

# --- call-site proof: generics, fn values, slice-of-slice, vector/SoA --------
mkdir -p "$T/call" "$T/calltrap"
cat >"$T/call/main.ty" <<'TY'
package main

struct P:
    x: int
    y: int

requires(n >= 0) fn gneed(x: $T, n: int) -> $T:
    return x

requires(n >= 0 and n < 64) fn only_nonneg(n: int) -> int:
    return n + 1

requires(i >= 0 and i < len(xs)) fn at(xs: [int], i: int) -> int:
    return xs[i]

requires(n >= 0) fn value_only(n: int) -> int:
    return n + 2

requires(n >= 0) fn rec(n: int) -> int:
    if n <= 0:
        return 1
    return n + rec(n - 1)

fn prove_generic() -> int:
    a := gneed(7, 3)
    b := gneed("ok", 0)
    return a + len(b)

fn proof_slice() -> int:
    xs := [1, 2, 3, 4, 5]
    p := xs[1:4][0:2]
    q := xs[0:4][0:4]
    r := xs[1:][0:2]
    return len(p) + len(q) + len(r)

fn assigned_slice() -> int:
    xs := [1, 2, 3, 4, 5]
    p := xs[1:4]
    q := p[0:2]
    return len(q)

fn direct_at() -> int:
    xs := [1, 2, 3, 4]
    return at(xs, 2)

fn vec_ok(v: vector[2]float) -> int:
    s := 0.0
    for i := 0; i < 2; i += 1:
        s += v[i]
    return to_int(s)

fn vec_guard(v: vector[2]float, i: int) -> int:
    if i >= 0 and i < 2:
        return to_int(v[i])
    return 0

fn soa_ok(ps: soa [P]) -> int:
    s := 0
    for i := 0; i < len(ps); i += 1:
        s += ps[i].x + ps[i].y
    return s

fn soa_guard(ps: soa [P], i: int) -> int:
    if i >= 0 and i < len(ps):
        return ps[i].x
    return 0

fn via_value() -> int:
    f: fn(int) -> int = value_only
    return f(4)

fn main():
    v: vector[2]float = [1.0, 2.0]
    ps := soa []P
    push(ps, P(1, 2))
    push(ps, P(3, 4))
    println(str(prove_generic()) + " " + str(proof_slice()) + " " +
            str(assigned_slice()) + " " + str(direct_at()) + " " +
            str(vec_ok(v)) + " " + str(vec_guard(v, 1)) + " " +
            str(soa_ok(ps)) + " " + str(soa_guard(ps, 1)) + " " +
            str(via_value()) + " " + str(rec(3)) + " " + str(only_nonneg(5)))
TY

cat >"$T/calltrap/main.ty" <<'TY'
package main

requires(n >= 0) fn need(n: int) -> int:
    return n + 1

requires(n >= 0) fn gneg(x: $T, n: int) -> $T:
    return x

requires(i >= 0 and i < len(xs)) fn at(xs: [int], i: int) -> int:
    return xs[i]

fn rectrap(n: int) -> int:
    if n > 0:
        return need(n - 100)
    return 0

fn main():
    a := args()
    if len(a) > 1 and a[1] == "need":
        println(str(need(-1)))
    elif len(a) > 1 and a[1] == "rec":
        println(str(rectrap(1)))
    elif len(a) > 1 and a[1] == "at":
        xs := [1, 2, 3]
        println(str(at(xs, 3)))
    elif len(a) > 1 and a[1] == "gen":
        println(str(gneg("x", 0 - 1)))
    else:
        println(str(1))
TY

"$TYCHOC" "$T/call/main.ty" -o "$T/call/bin" >/dev/null
[ "$("$T/call/bin")" = "9 8 2 3 3 2 10 3 6 7 6" ] || fail "call-site fixture output '$("$T/call/bin")'"
"$TYCHOC" --prove --json "$T/call/main.ty" >"$T/call/p.json"
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --prove --json "$T/call/main.ty" >"$T/call/pno.json"
"$TYCHOC" --emit-c "$T/call/main.ty" -o "$T/call/c" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --emit-c "$T/call/main.ty" -o "$T/call/cno" >/dev/null
"$TYCHOC" --bounds-report --json "$T/call/main.ty" >"$T/call/b.json"

"$TYCHOC" "$T/calltrap/main.ty" -o "$T/calltrap/bin" >/dev/null
[ "$("$T/calltrap/bin")" = "1" ] || fail "calltrap default branch changed"
for m in need rec at gen; do
    if "$T/calltrap/bin" "$m" >"$T/calltrap/out" 2>"$T/calltrap/err"; then
        fail "calltrap mode $m did not fail"
    fi
    grep -qF "precondition failed at" "$T/calltrap/err" || { cat "$T/calltrap/err"; fail "calltrap $m missing precondition trap"; }
done
grep -qF "requires(n >= 0)" "$T/calltrap/err" || fail "calltrap gen missing condition text"

python3 - "$T/call/p.json" "$T/call/pno.json" "$T/call/c.c" "$T/call/cno.c" "$T/call/b.json" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
by = {f["name"]: f for f in d["functions"]}
def cats(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items() if v["proved"] + v["kept"]}
assert cats("gneed__int__int")["requires"] == (1, 0), cats("gneed__int__int")
assert cats("gneed__string__string")["requires"] == (1, 0), cats("gneed__string__string")
assert cats("only_nonneg")["requires"] == (1, 0), cats("only_nonneg")
assert cats("at")["requires"] == (1, 0), cats("at")
assert cats("value_only")["requires"] == (0, 1), cats("value_only")
assert cats("rec")["requires"] == (0, 1), cats("rec")
assert cats("proof_slice")["slice"] == (6, 0), cats("proof_slice")
assert cats("assigned_slice")["slice"] == (2, 0), cats("assigned_slice")
for nm in ("vec_ok", "vec_guard", "soa_ok", "soa_guard"):
    assert cats(nm).get("bounds", (0, 0))[1] == 0 and cats(nm).get("bounds", (0, 0))[0] > 0, (nm, cats(nm))
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
assert src.get(("slice", "slice-of-slice"), (0, 0))[0] >= 1, src
assert src.get(("requires", "call-site"), (0, 0))[0] == 4, src
assert src.get(("requires", "entry-check"), (0, 0))[1] == 2, src
b = json.load(open(sys.argv[5]))
bb = {f["name"]: (f["kept"], f["elided"]) for f in b["functions"]}
for nm in ("vec_ok", "vec_guard", "soa_ok", "soa_guard"):
    assert nm in bb and bb[nm][0] == 0 and bb[nm][1] > 0, (nm, bb.get(nm))
dn = json.load(open(sys.argv[2]))
for f in dn["functions"]:
    for s in f["sites"]:
        if s["category"] in ("requires", "bounds", "slice"):
            assert s["verdict"] == "kept", s
def body(src, name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing body {name}"
    return m.group(1)
on = open(sys.argv[3]).read()
off = open(sys.argv[4]).read()
for nm in ("h_gneed__int__int", "h_gneed__string__string", "h_only_nonneg", "h_at"):
    assert "precondition failed at" not in body(on, nm), nm
    assert "precondition failed at" in body(off, nm), nm
for nm in ("h_value_only", "h_rec"):
    assert "precondition failed at" in body(on, nm), nm
    assert "precondition failed at" in body(off, nm), nm
PY

# --- invalid declarations ---------------------------------------------------
check_bad() {
    mode="$1"; wantpat="$2"; src="$3"
    d="$T/bad-$mode-$$"
    mkdir -p "$d"
    printf '%s' "$src" >"$d/main.ty"
    rc=0
    out=$("$TYCHOC" "$d/main.ty" --"$mode" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "accepted invalid $mode declaration: $src"
    echo "$out" | grep -qF -- "$wantpat" || fail "expected '$wantpat', got: $out"
}
check_bad parse '`requires` needs a condition: requires(cond)' 'package main
requires fn f():
    pass
fn main():
    pass
'
check_bad parse 'requires(...) needs a non-empty boolean condition' 'package main
requires() fn f():
    pass
fn main():
    pass
'
check_bad parse 'duplicate `requires(n > 0)` condition' 'package main
requires(n > 0) requires(n > 0) fn f(n: int) -> int:
    return n
fn main():
    println(str(f(1)))
'
check_bad parse "unclosed '(' or '['" 'package main
requires(n > 0 fn f(n: int) -> int:
    return n
fn main():
    println(str(f(1)))
'
check_bad typecheck 'a function attribute cannot be applied to an `extern fn`' 'package main
requires(true) extern fn c_f()
fn main():
    pass
'
check_bad typecheck 'function attributes apply only to a `fn` declaration' 'package main
requires(true) struct S:
    x: int
fn main():
    pass
'
check_bad typecheck 'requires(...) condition must be bool, got int' 'package main
requires(1 + 2) fn f(n: int) -> int:
    return n
fn main():
    println(str(f(1)))
'
check_bad typecheck "unknown variable 'q'" 'package main
requires(q > 0) fn f(n: int) -> int:
    return n
fn main():
    println(str(f(1)))
'

# --- item 8 continuation: cross-function lengths, relational linear facts,
# symbolic slice endpoints, upper-only bounds, relational div/shift guards --
# Positive, negative, trap, emit-C and NO-toggle lanes for the linear fact
# engine, return-length summaries (`arrays.fill` + wrappers), post-call
# `requires` facts on normal return, and loop-condition conjuncts.
mkdir -p "$T/lin" "$T/lin_neg"
cat >"$T/lin/main.ty" <<'TY'
package main
import "core:arrays"

fn mk(n: int) -> [int]:
    return arrays.fill(n, 0)

fn mk2(n: int) -> [int]:
    return mk(n)

fn ret_len_ok(n: int) -> int:
    xs := mk(n)
    s := 0
    for i := 0; i < n; i += 1:
        s += xs[i]
    return s

fn ret_len_wrap() -> int:
    a := mk2(4)
    return a[3] + a[2]

struct Bag:
    xs: [int]
    ys: [int]

requires(len(b.xs) == len(b.ys)) fn field_rel(b: Bag) -> int:
    s := 0
    for i := 0; i < len(b.xs); i += 1:
        s += b.ys[i]
    return s

requires(len(xs) >= 4) fn touch(xs: [int]) -> int:
    return 0

fn post_ok(xs: [int]) -> int:
    _ := touch(xs)
    return xs[3]

fn rel_loop(a: [int], n: int) -> int:
    if n >= 0 and n <= 1000 and n <= len(a):
        s := 0
        for i := 0; i < n; i += 1:
            for j := 0; j < 10 and i + j < n; j += 1:
                s += a[i + j]
        return s
    return 0

fn rel_shift(x: int, n: int) -> int:
    if n >= 0 and n <= 100:
        s := 0
        for i := 0; i < 16 and i + n <= 63; i += 1:
            s += x << (i + n)
        return s
    return 0

fn rel_div(x: int, n: int) -> int:
    if n >= 0 and n <= 100:
        s := 0
        for i := 0; i < 16 and i < n; i += 1:
            s += x / (n - i)
        return s
    return 0

requires(c >= 0 and c <= 1000 and a >= 0 and a <= 1000 and d >= 0 and d <= 1000 and c + a <= d and d <= len(xs)) fn sym_slice(xs: [int], c: int, a: int, d: int) -> int:
    p := xs[c:d - a]
    return len(p)

fn sym_guard(xs: [int], c: int, a: int, d: int) -> int:
    if c >= 0 and c <= 1000 and a >= 0 and a <= 1000 and d >= 0 and d <= 1000 and c + a <= d and d <= len(xs):
        p := xs[c:d - a]
        return len(p)
    return 0

fn shift_nested(x: int, k: int) -> int:
    if k >= 0:
        if k < 64:
            return x << k
    return 0

fn shift_upper_loop(x: int) -> int:
    s := 0
    for i := 0; i < 10; i += 1:
        if i <= 3:
            s += x << i
    return s

fn main():
    a := arrays.fill(5, 7)
    xs := [1, 2, 3, 4]
    b := Bag([1, 2], [3, 4])
    println(str(ret_len_ok(3)) + " " + str(ret_len_wrap()) + " " + str(field_rel(b)) +
            " " + str(post_ok(xs)) + " " + str(rel_loop(a, 4)) +
            " " + str(rel_shift(1, 3)) + " " + str(rel_div(100, 4)) +
            " " + str(sym_slice(xs, 1, 1, 3)) + " " + str(sym_guard(xs, 1, 1, 3)) +
            " " + str(shift_nested(1, 3)) + " " + str(shift_upper_loop(1)))
TY
cat >"$T/lin_neg/main.ty" <<'TY'
package main
import "core:arrays"

fn mk(n: int) -> [int]:
    return arrays.fill(n, 0)

requires(len(xs) >= 4) fn touch(xs: [int]) -> int:
    return 0

fn shrink(xs: inout [int]):
    xs = []int

struct Bag:
    xs: [int]
    ys: [int]

fn make_oob() -> int:
    a := mk(3)
    return a[3]

fn make_rebound() -> int:
    a := mk(4)
    a = []int
    return a[3]

fn make_popped() -> int:
    a := mk(4)
    pop(a)
    return a[3]

fn post_mut(xs: inout [int]) -> int:
    _ := touch(xs)
    xs = []int
    return xs[3]

fn post_inout(xs: inout [int]) -> int:
    shrink(&xs)
    return xs[3]

requires(len(b.xs) == len(b.ys)) fn field_rel_mut(b: inout Bag) -> int:
    s := 0
    for i := 0; i < len(b.xs); i += 1:
        b.ys = []int
        s += b.ys[i]
    return s

fn rel_oob(a: [int], n: int) -> int:
    if n >= 0 and n <= 1000 and n <= len(a):
        return a[n]
    return -1

fn rel_div_raw(x: int, n: int) -> int:
    if n >= 0 and n <= 100:
        s := 0
        for i := 0; i < 16 and i <= n; i += 1:
            s += x / (n - i)
        return s
    return 0

fn sym_raw(xs: [int], c: int, a: int, d: int) -> int:
    p := xs[c:d - a]
    return len(p)

fn shift_upper_only(x: int, k: int) -> int:
    if k < 64:
        return x << k
    return 0

fn main():
    arg := args()
    mode := ""
    if len(arg) > 1:
        mode = arg[1]
    xs := [1, 2, 3, 4]
    if mode == "oob":
        println(str(make_oob()))
    elif mode == "rebound":
        println(str(make_rebound()))
    elif mode == "popped":
        println(str(make_popped()))
    elif mode == "postmut":
        println(str(post_mut(&xs)))
    elif mode == "postinout":
        println(str(post_inout(&xs)))
    elif mode == "fieldrel":
        b := Bag([1, 2, 3], [4, 5, 6])
        println(str(field_rel_mut(&b)))
    elif mode == "reloob":
        println(str(rel_oob([1, 2, 3], 3)))
    elif mode == "divraw":
        println(str(rel_div_raw(8, 0)))
    elif mode == "symraw":
        println(str(sym_raw(xs, 3, 0, 7)))
    elif mode == "shiftupper":
        println(str(shift_upper_only(1, -1)))
    else:
        println("ok")
TY

TYCHO_CORELIB="$PWD/corelib" "$TYCHOC" "$T/lin/main.ty" -o "$T/lin/bin" >/dev/null
TYCHO_CORELIB="$PWD/corelib" TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" "$T/lin/main.ty" -o "$T/lin/bin_no" >/dev/null
want_lin="0 0 7 4 70 524280 208 1 1 8 15"
[ "$("$T/lin/bin")" = "$want_lin" ] || fail "lin runtime got '$("$T/lin/bin")' want '$want_lin'"
[ "$("$T/lin/bin_no")" = "$want_lin" ] || fail "lin NO_ELISION runtime got '$("$T/lin/bin_no")' want '$want_lin'"
"$TYCHOC" --prove --json "$T/lin/main.ty" >"$T/lin/p.json"
"$TYCHOC" --prove --json "$T/lin/main.ty" >"$T/lin/p2.json"
cmp -s "$T/lin/p.json" "$T/lin/p2.json" || fail "lin prove JSON not deterministic"
"$TYCHOC" --prove "$T/lin/main.ty" >"$T/lin/t1.txt"
"$TYCHOC" --prove "$T/lin/main.ty" >"$T/lin/t2.txt"
cmp -s "$T/lin/t1.txt" "$T/lin/t2.txt" || fail "lin prove text not deterministic"
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --prove --json "$T/lin/main.ty" >"$T/lin/pno.json"
"$TYCHOC" --emit-c "$T/lin/main.ty" -o "$T/lin/on" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" --emit-c "$T/lin/main.ty" -o "$T/lin/off" >/dev/null
"$TYCHOC" --prove --json "$T/lin_neg/main.ty" >"$T/lin_neg/p.json"
"$TYCHOC" "$T/lin_neg/main.ty" -o "$T/lin_neg/bin" >/dev/null
python3 - "$T/lin/p.json" "$T/lin/pno.json" "$T/lin_neg/p.json" "$T/lin/on.c" "$T/lin/off.c" <<'PY'
import json, re, sys

d = json.load(open(sys.argv[1]))
assert d["totals"] == {"proved": 13, "kept": 2, "obligations": 15}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {
    "bounds": (4, 0), "field-path": (1, 0), "slice": (2, 0),
    "div": (1, 0), "shift": (3, 0), "nonzero": (1, 0),
    "requires": (1, 2),
}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
for k, w in [
    (("bounds", "dominated-len"), (2, 0)),
    (("bounds", "linear-guard"), (1, 0)),
    (("bounds", "monotone-loop"), (1, 0)),
    (("field-path", "linear-guard"), (1, 0)),
    (("slice", "precondition"), (1, 0)),
    (("slice", "guard-branch"), (1, 0)),
    (("div", "linear-guard"), (1, 0)),
    (("nonzero", "linear-guard"), (1, 0)),
    (("shift", "range-guard"), (3, 0)),
    (("requires", "call-site"), (1, 0)),
    (("requires", "entry-check"), (0, 2)),
]:
    assert src.get(k) == w, (k, src.get(k), w)
by = {f["name"]: f for f in d["functions"]}
def fc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()
            if v["proved"] + v["kept"] > 0}
assert fc("ret_len_ok") == {"bounds": (1, 0)}
assert fc("ret_len_wrap") == {"bounds": (1, 0)}
assert fc("field_rel") == {"field-path": (1, 0), "requires": (0, 1)}
assert fc("post_ok") == {"bounds": (1, 0)}
assert fc("rel_loop") == {"bounds": (1, 0)}
assert fc("rel_shift") == {"shift": (1, 0)}
assert fc("rel_div") == {"div": (1, 0), "nonzero": (1, 0)}
assert fc("sym_slice") == {"slice": (1, 0), "requires": (1, 0)}
assert fc("sym_guard") == {"slice": (1, 0)}
assert fc("shift_nested") == {"shift": (1, 0)}
assert fc("shift_upper_loop") == {"shift": (1, 0)}

dn = json.load(open(sys.argv[2]))
assert dn["totals"] == {"proved": 0, "kept": 15, "obligations": 15}, dn["totals"]
dc = {k: (v["proved"], v["kept"]) for k, v in dn["categories"].items() if v["proved"] + v["kept"] > 0}
assert dc == {
    "bounds": (0, 4), "field-path": (0, 1), "slice": (0, 2),
    "div": (0, 1), "shift": (0, 3), "nonzero": (0, 1), "requires": (0, 3),
}, dc

neg = json.load(open(sys.argv[3]))
assert neg["totals"] == {"proved": 1, "kept": 13, "obligations": 14}, neg["totals"]
nc = {k: (v["proved"], v["kept"]) for k, v in neg["categories"].items() if v["proved"] + v["kept"] > 0}
assert nc == {
    "bounds": (1, 6), "field-path": (0, 1), "slice": (0, 1),
    "div": (0, 1), "shift": (0, 1), "nonzero": (0, 1), "requires": (0, 2),
}, nc
nby = {f["name"]: f for f in neg["functions"]}
for nm in ("make_oob", "make_rebound", "make_popped", "post_mut", "post_inout",
           "rel_oob"):
    assert (nby[nm]["proved"], nby[nm]["kept"]) == (0, 1), (nm, nby[nm])
assert (nby["rel_div_raw"]["categories"]["div"]["proved"] == 0 and
        nby["rel_div_raw"]["categories"]["div"]["kept"] == 1 and
        nby["rel_div_raw"]["categories"]["nonzero"]["kept"] == 1), nby["rel_div_raw"]
assert (nby["sym_raw"]["categories"]["slice"]["proved"] == 0 and
        nby["sym_raw"]["categories"]["slice"]["kept"] == 1), nby["sym_raw"]
assert (nby["shift_upper_only"]["categories"]["shift"]["proved"] == 0 and
        nby["shift_upper_only"]["categories"]["shift"]["kept"] == 1), nby["shift_upper_only"]

def body(src, name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, name
    return m.group(1)
on = open(sys.argv[4]).read()
off = open(sys.argv[5]).read()
for nm in ("h_ret_len_ok", "h_ret_len_wrap", "h_field_rel", "h_post_ok", "h_rel_loop"):
    assert "tycho_arr_int_get" not in body(on, nm), nm
    assert "tycho_arr_int_get" in body(off, nm), nm
for nm in ("h_rel_div",):
    assert "tycho_idiv" not in body(on, nm), nm
    assert "tycho_idiv" in body(off, nm), nm
for nm in ("h_rel_shift", "h_shift_nested", "h_shift_upper_loop"):
    assert "tycho_shl_i" not in body(on, nm) and "tycho_shift_count" not in body(on, nm), nm
    assert "tycho_shl_i" in body(off, nm) or "tycho_shift_count" in body(off, nm), nm
for nm in ("h_sym_slice", "h_sym_guard"):
    assert "out of bounds" not in body(on, nm), nm
    assert "out of bounds" in body(off, nm), nm
PY
for spec in "oob:out of bounds" "rebound:out of bounds" "popped:out of bounds" \
            "postmut:out of bounds" "postinout:out of bounds" \
            "fieldrel:out of bounds" "reloob:out of bounds" \
            "divraw:division by zero" "symraw:slice [3:7] out of bounds" \
            "shiftupper:negative shift count"; do
    mode=${spec%%:*}
    msg=${spec#*:}
    if "$T/lin_neg/bin" "$mode" >"$T/lin_neg/o" 2>"$T/lin_neg/e"; then
        fail "lin negative mode '$mode' did not trap"
    fi
    grep -qF "$msg" "$T/lin_neg/e" || { cat "$T/lin_neg/e"; fail "lin negative '$mode' missing '$msg'"; }
done
[ "$("$T/lin_neg/bin" | tr -d '\n')" = "ok" ] || fail "lin negative default changed"

echo "requires: ok (slice bounds proof/elision incl. nested/assigned, requires preconditions and call-site elision, vector/SoA obligations, runtime traps, invalidation, generics, fn values, strict GCC+Clang, prove parity/determinism; linear relational facts, cross-function lengths, symbolic slices, upper-only bounds)"
