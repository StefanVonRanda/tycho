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
assert d["totals"] == {"proved": 16, "kept": 1, "obligations": 17}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {
    "bounds": (4, 0), "slice": (8, 0), "div": (1, 1), "shift": (1, 0),
    "nonzero": (2, 0),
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
by = {f["name"]: f for f in d["functions"]}
want_fn = {
    "at": {"bounds": (1, 0)},
    "sl": {"slice": (1, 0), "bounds": (1, 0)},
    "gat__int__int": {"bounds": (1, 0)},
    "gat__string__string": {"bounds": (1, 0)},
    "guard_sl": {"slice": (1, 0)},
    "loop_sl": {"slice": (1, 0)},
    "min_sl": {"slice": (1, 0)},
    "field_sl": {"slice": (1, 0)},
    "soa_sl": {"slice": (1, 0)},
    "whole_sl": {"slice": (1, 0)},
    "ssl": {"slice": (1, 0)},
    "div_pos": {"div": (1, 0), "nonzero": (1, 0)},
    "div_nz": {"div": (0, 1), "nonzero": (1, 0)},
    "shl": {"shift": (1, 0)},
}
for nm, w in want_fn.items():
    assert nm in by, (nm, list(by))
    got = {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()}
    assert got == w, (nm, got, w)

txt = open(sys.argv[2]).read()
assert txt.startswith("prove: 17 obligations (16 proved, 1 kept) [tycho-prove/v1]\n"), txt[:100]
assert "category slice: 8 proved, 0 kept" in txt, txt
assert "source slice/precondition: 3 proved, 0 kept" in txt, txt
assert "source div/precondition: 1 proved, 0 kept" in txt, txt
assert "source nonzero/precondition: 2 proved, 0 kept" in txt, txt
assert "source shift/precondition: 1 proved, 0 kept" in txt, txt

dn = json.load(open(sys.argv[3]))
assert dn["totals"] == {"proved": 0, "kept": 17, "obligations": 17}, dn["totals"]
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
assert "precondition failed at" in body(on, "h_at")
assert "precondition failed at" in body(off, "h_at")
assert "precondition failed at" in body(on, "h_gat__int__int")
assert "precondition failed at" in body(on, "h_gat__string__string")
assert "requires(" in body(on, "h_sl")
assert "tycho_idiv" not in body(on, "h_div_pos") and " / " in body(on, "h_div_pos")
assert "tycho_idiv" in body(on, "h_div_nz")
assert "tycho_shift_count" not in body(on, "h_shl") and "tycho_shl_i" not in body(on, "h_shl")
assert "tycho_shl_i" in body(off, "h_shl")
assert "tycho_idiv" in body(off, "h_div_pos")
# precondition check is never disabled by the elision toggle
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
[ "$("$T/trap/bin" alias)" = "-8" ] || fail "aliased branch changed"
[ "$("$T/trap/bin" escape)" = "13" ] || fail "escaped branch changed"
[ "$("$T/trap/bin" divpos)" = "5" ] || fail "divpos branch changed"

python3 - "$T/trap/p.json" "$T/trap/c.c" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
by = {f["name"]: f for f in d["functions"]}
def cats(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()}
assert cats("mutated") == {"div": (0, 1), "nonzero": (0, 1)}, cats("mutated")
assert cats("aliased") == {"div": (0, 1), "nonzero": (0, 1)}, cats("aliased")
assert cats("escaped") == {"bounds": (0, 1)}, cats("escaped")
assert cats("guard_upper_only").get("slice") == (0, 1), cats("guard_upper_only")
assert cats("raw_sl") == {"slice": (0, 1)}, cats("raw_sl")
assert cats("sl").get("slice") == (1, 0), cats("sl")
src = open(sys.argv[2]).read()
def body(name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing body {name}"
    return m.group(1)
assert "out of bounds" in body("h_raw_sl")
assert "out of bounds" in body("h_guard_upper_only")
assert "out of bounds" not in body("h_sl")
assert "precondition failed at" in body("h_mutated")
assert "precondition failed at" in body("h_aliased")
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

echo "requires: ok (slice bounds proof/elision, requires preconditions, runtime traps, invalidation, generics, strict GCC+Clang, prove parity/determinism)"
