#!/bin/sh
# `tychoc --prove`: deterministic proof-obligation view (tycho-prove/v1).
# Covers bounds/index/field-path/safe-load/slice and div/mod/shift/nonzero
# proved-vs-kept counts, JSON schema/determinism, text summary, parity with
# --bounds-report, refusal of bad flags, and no codegen/runtime change.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tycho-prove-report.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

mkdir -p "$tmp/fx" "$tmp/bad"
cat >"$tmp/fx/main.ty" <<'TY'
package main

struct Box:
    items: [int]

fn loop_bounds(xs: [int]) -> int:
    s := 0
    for i := 0; i < len(xs); i += 1:
        s += xs[i]
    return s

fn kept_bounds(xs: [int], k: int) -> int:
    return xs[k]

fn field_bounds(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i]
    return s

fn safe_load(data: [u8], pos: int) -> int:
    if pos >= 0 and pos + 16 <= len(data):
        return to_int(data[pos]) + to_int(data[pos + 15])
    return 0

fn slice_it(xs: [int], a: int, b: int) -> [int]:
    return xs[a:b]

fn div_pos(x: int, d: int) -> int:
    if d > 0:
        return x / d
    return 0

fn mod_pos(x: int, d: int) -> int:
    if d >= 1:
        return x % d
    return 0

fn div_only_nz(x: int, d: int) -> int:
    if d != 0:
        return x / d
    return 0

fn raw_div(x: int, d: int) -> int:
    return x / d

fn raw_mod(x: int, d: int) -> int:
    return x % d

fn shift_guard(x: int, k: int) -> int:
    if k >= 0 and k < 64:
        return x << k
    return 0

fn shift_const(x: int) -> int:
    return x << 4

fn shift_raw(x: int, k: int) -> int:
    return x << k

fn main():
    xs := [3, 1, 4]
    b := Box([1, 2])
    data := from_bytes$([u8])(to_bytes("0123456789abcdef"))
    part := slice_it(xs, 0, 2)
    println(str(loop_bounds(xs)) + " " + str(kept_bounds(xs, 1)) +
            " " + str(field_bounds(b)) + " " + str(safe_load(data, 0)) +
            " " + str(len(part)) + " " + str(div_pos(10, 2)) +
            " " + str(mod_pos(10, 3)) + " " + str(div_only_nz(8, 2)) +
            " " + str(raw_div(9, 3)) + " " + str(raw_mod(9, 4)) +
            " " + str(shift_guard(1, 3)) + " " + str(shift_const(1)) +
            " " + str(shift_raw(1, 2)))
TY

cat >"$tmp/bad/main.ty" <<'TY'
package main
fn main():
    missing_function()
TY

./tychoc --prove --json "$tmp/fx/main.ty" >"$tmp/p1.json"
./tychoc --prove --json "$tmp/fx/main.ty" >"$tmp/p2.json"
cmp -s "$tmp/p1.json" "$tmp/p2.json" || { echo "prove: JSON not deterministic"; exit 1; }
./tychoc --json --prove "$tmp/fx/main.ty" >"$tmp/p3.json"
cmp -s "$tmp/p1.json" "$tmp/p3.json" || { echo "prove: --json order changed output"; exit 1; }
./tychoc --prove "$tmp/fx/main.ty" >"$tmp/t1.txt"
./tychoc --prove "$tmp/fx/main.ty" >"$tmp/t2.txt"
cmp -s "$tmp/t1.txt" "$tmp/t2.txt" || { echo "prove: text not deterministic"; exit 1; }
./tychoc --bounds-report --json "$tmp/fx/main.ty" >"$tmp/bounds.json"

python3 - "$tmp/p1.json" "$tmp/t1.txt" "$tmp/bounds.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["schema"] == "tycho-prove/v1", d
assert d["totals"] == {"proved": 10, "kept": 8, "obligations": 18}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items()}
want_cats = {
    "bounds": (1, 1),
    "field-path": (1, 0),
    "safe-load": (1, 0),
    "slice": (0, 1),
    "div": (1, 2),
    "mod": (1, 1),
    "shift": (2, 1),
    "nonzero": (3, 2),
    "requires": (0, 0),
}
assert cats == want_cats, cats
names = [f["name"] for f in d["functions"]]
assert names == sorted(names), names
by = {f["name"]: f for f in d["functions"]}
want_fn = {
    "loop_bounds": {"bounds": (1, 0)},
    "kept_bounds": {"bounds": (0, 1)},
    "field_bounds": {"field-path": (1, 0)},
    "safe_load": {"safe-load": (1, 0)},
    "slice_it": {"slice": (0, 1)},
    "div_pos": {"div": (1, 0), "nonzero": (1, 0)},
    "mod_pos": {"mod": (1, 0), "nonzero": (1, 0)},
    "div_only_nz": {"div": (0, 1), "nonzero": (1, 0)},
    "raw_div": {"div": (0, 1), "nonzero": (0, 1)},
    "raw_mod": {"mod": (0, 1), "nonzero": (0, 1)},
    "shift_guard": {"shift": (1, 0)},
    "shift_const": {"shift": (1, 0)},
    "shift_raw": {"shift": (0, 1)},
}
for nm, w in want_fn.items():
    assert nm in by, f"missing fn {nm}: {names}"
    f = by[nm]
    got = {k: (v["proved"], v["kept"]) for k, v in f["categories"].items()}
    assert got == w, f"{nm}: got {got} want {w}"
    for s in f["sites"]:
        assert set(s) == {"file", "line", "category", "verdict", "source", "detail"}, s
        assert s["verdict"] in ("proved", "kept"), s
        assert isinstance(s["line"], int) and s["line"] > 0, s
        assert s["file"].endswith("main.ty"), s
# source breakdown specific to guarded lowering
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
assert src[("div", "guard-range")] == (1, 0), src
assert src[("nonzero", "guard-nonzero")] == (1, 0), src
assert src[("div", "runtime-helper")] == (0, 2), src
assert src[("shift", "range-guard")] == (1, 0), src
assert src[("shift", "const-count")] == (1, 0), src
assert src[("shift", "runtime-helper")] == (0, 1), src
assert src[("safe-load", "safe-load")] == (1, 0), src

# Bounds obligations agree with --bounds-report per function.
b = json.load(open(sys.argv[3]))
assert b["report"] == "bounds", b
bb = {f["name"]: (f["elided"], f["kept"]) for f in b["functions"]}
for nm, f in by.items():
    bc = f["categories"]
    pr = sum(c[0] for k, c in ((k, (v["proved"], v["kept"])) for k, v in bc.items())
             if k in ("bounds", "field-path", "safe-load"))
    kp = sum(c[1] for k, c in ((k, (v["proved"], v["kept"])) for k, v in bc.items())
             if k in ("bounds", "field-path", "safe-load"))
    if pr + kp:
        assert bb.get(nm) == (pr, kp), (nm, bb.get(nm), (pr, kp))
pt = sum(v["proved"] for v in d["categories"].values())
# overall bounds categories vs bounds report totals
bp = sum(v["proved"] for k, v in d["categories"].items() if k in ("bounds", "field-path", "safe-load"))
bk = sum(v["kept"] for k, v in d["categories"].items() if k in ("bounds", "field-path", "safe-load"))
assert bp + bk == sum(a + b for a, b in bb.values()), (bp, bk, bb)
assert (bp, bk) == (sum(x[0] for x in bb.values()), sum(x[1] for x in bb.values())), (bp, bk, bb)

txt = open(sys.argv[2]).read()
assert txt.startswith("prove: 18 obligations (10 proved, 8 kept) [tycho-prove/v1]\n"), txt[:120]
for line in [
    "category bounds: 1 proved, 1 kept",
    "category field-path: 1 proved, 0 kept",
    "category safe-load: 1 proved, 0 kept",
    "category slice: 0 proved, 1 kept",
    "category div: 1 proved, 2 kept",
    "category mod: 1 proved, 1 kept",
    "category shift: 2 proved, 1 kept",
    "category nonzero: 3 proved, 2 kept",
    "source div/guard-range: 1 proved, 0 kept",
    "source nonzero/guard-nonzero: 1 proved, 0 kept",
    "source safe-load/safe-load: 1 proved, 0 kept",
    "shift_guard: 1 proved, 0 kept",
    "raw_div: 0 proved, 2 kept",
]:
    assert line in txt, line
assert txt.index("fn div_only_nz:") < txt.index("fn slice_it:"), "text functions not sorted"
PY

# --prove alone is a reporting mode: it checks/emits but writes no artifact.
rm -f "$tmp/out.bin" "$tmp/out.c"
./tychoc --prove "$tmp/fx/main.ty" -o "$tmp/out" >"$tmp/o.txt"
[ ! -e "$tmp/out" ] && [ ! -e "$tmp/out.c" ] || { echo "prove: reporting mode wrote an artifact"; exit 1; }

# No codegen/runtime change: default build output and emitted C are stable.
./tychoc "$tmp/fx/main.ty" -o "$tmp/bin" >/dev/null
got=$("$tmp/bin")
[ "$got" = "8 1 3 150 2 5 1 4 3 1 8 16 4" ] || { echo "prove: default runtime output changed: '$got'"; exit 1; }
./tychoc --emit-c "$tmp/fx/main.ty" -o "$tmp/c1" >/dev/null
./tychoc --emit-c "$tmp/fx/main.ty" -o "$tmp/c2" >/dev/null
cmp -s "$tmp/c1.c" "$tmp/c2.c" || { echo "prove: emitted C not deterministic"; exit 1; }

# Bad flags / combinations are refused; compile errors emit no report.
if ./tychoc --prove=1 "$tmp/fx/main.ty" >"$tmp/e1.out" 2>"$tmp/e1.err"; then
    echo "prove: accepted --prove=1"; exit 1
fi
grep -q "unknown option" "$tmp/e1.err" || { echo "prove: wrong error for --prove=1"; cat "$tmp/e1.err"; exit 1; }
if ./tychoc --prove >"$tmp/e2.out" 2>"$tmp/e2.err"; then
    echo "prove: accepted missing source"; exit 1
fi
for flags in "--prove --bounds-report" "--bounds-report --prove"; do
    # shellcheck disable=SC2086
    if ./tychoc $flags "$tmp/fx/main.ty" >"$tmp/e3.out" 2>"$tmp/e3.err"; then
        echo "prove: accepted conflicting modes: $flags"; exit 1
    fi
    grep -q "cannot be combined" "$tmp/e3.err" || { echo "prove: wrong conflict error for $flags"; cat "$tmp/e3.err"; exit 1; }
done
if ./tychoc --prove "$tmp/bad/main.ty" >"$tmp/e4.out" 2>"$tmp/e4.err"; then
    echo "prove: accepted a type error"; exit 1
fi
[ ! -s "$tmp/e4.out" ] || { echo "prove: printed a report for a failed compile"; exit 1; }
[ -s "$tmp/e4.err" ] || { echo "prove: failed compile without diagnostic"; exit 1; }
if ./tychoc --prove "$tmp/missing.ty" >"$tmp/e5.out" 2>"$tmp/e5.err"; then
    echo "prove: accepted a missing source"; exit 1
fi

# TYCHOC_NO_BOUNDS_ELISION=1 turns every proved bounds site kept; counts still
# agree with --bounds-report.
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc --prove --json "$tmp/fx/main.ty" >"$tmp/off.json"
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc --bounds-report --json "$tmp/fx/main.ty" >"$tmp/off_bounds.json"
python3 - "$tmp/off.json" "$tmp/off_bounds.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
b = json.load(open(sys.argv[2]))
assert d["categories"]["bounds"]["proved"] == 0, d["categories"]
assert d["categories"]["field-path"]["proved"] == 0, d["categories"]
assert d["categories"]["safe-load"]["proved"] == 0, d["categories"]
pt = sum(v["proved"] for k, v in d["categories"].items() if k in ("bounds", "field-path", "safe-load"))
kp = sum(v["kept"] for k, v in d["categories"].items() if k in ("bounds", "field-path", "safe-load"))
bb = {f["name"]: (f["elided"], f["kept"]) for f in b["functions"]}
assert (pt, kp) == (sum(x[0] for x in bb.values()), sum(x[1] for x in bb.values())), (pt, kp, bb)
PY

# Slice bounds proof and precondition fact attribution: guarded/monotone/
# precondition slices are proved; an unproved slice stays kept; requires facts
# attribute proven bounds/div/nonzero sites to `precondition`.
mkdir -p "$tmp/fx2"
cat >"$tmp/fx2/main.ty" <<'TY'
package main

requires(i >= 0 and i < len(xs)) fn pre_at(xs: [int], i: int) -> int:
    return xs[i]

requires(lo >= 0 and lo <= hi and hi <= len(xs)) fn pre_sl(xs: [int], lo: int, hi: int) -> int:
    return len(xs[lo:hi])

fn guard_sl(xs: [int], lo: int, hi: int) -> int:
    if lo >= 0 and lo <= hi and hi <= len(xs):
        return len(xs[lo:hi])
    return 0

fn raw_sl(xs: [int], lo: int, hi: int) -> int:
    return len(xs[lo:hi])

fn loop_sl(xs: [int]) -> int:
    s := 0
    for i := 0; i < len(xs); i += 1:
        s += len(xs[i:])
    return s

requires(d != 0) fn pre_div(x: int, d: int) -> int:
    return x / d

fn main():
    xs := [1, 2, 3, 4]
    println(str(pre_at(xs, 1)) + " " + str(pre_sl(xs, 0, 2)) +
            " " + str(guard_sl(xs, 1, 3)) + " " + str(raw_sl(xs, 0, 4)) +
            " " + str(loop_sl(xs)) + " " + str(pre_div(8, 2)))
TY
./tychoc --prove --json "$tmp/fx2/main.ty" >"$tmp/s1.json"
./tychoc --prove --json "$tmp/fx2/main.ty" >"$tmp/s2.json"
cmp -s "$tmp/s1.json" "$tmp/s2.json" || { echo "prove: slice/requires JSON not deterministic"; exit 1; }
./tychoc --prove "$tmp/fx2/main.ty" >"$tmp/s1.txt"
./tychoc --prove "$tmp/fx2/main.ty" >"$tmp/s2.txt"
cmp -s "$tmp/s1.txt" "$tmp/s2.txt" || { echo "prove: slice/requires text not deterministic"; exit 1; }
./tychoc "$tmp/fx2/main.ty" -o "$tmp/fx2/bin" >/dev/null
[ "$("$tmp/fx2/bin")" = "2 2 2 4 10 4" ] || { echo "prove: fx2 runtime output changed: $("$tmp/fx2/bin")"; exit 1; }
python3 - "$tmp/s1.json" "$tmp/s1.txt" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["totals"] == {"proved": 8, "kept": 2, "obligations": 10}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {"bounds": (1, 0), "slice": (3, 1), "div": (0, 1), "nonzero": (1, 0), "requires": (3, 0)}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
assert src[("slice", "precondition")] == (1, 0), src
assert src[("slice", "slice-guard")] == (1, 0), src
assert src[("slice", "monotone-loop")] == (1, 0), src
assert src[("slice", "runtime-check")] == (0, 1), src
assert src[("bounds", "precondition")] == (1, 0), src
assert src[("nonzero", "precondition")] == (1, 0), src
assert src[("div", "runtime-helper")] == (0, 1), src
assert src[("requires", "call-site")] == (3, 0), src
by = {f["name"]: f for f in d["functions"]}
def fc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items() if v["proved"] + v["kept"] > 0}
assert fc("pre_at") == {"bounds": (1, 0), "requires": (1, 0)}, fc("pre_at")
assert fc("pre_sl") == {"slice": (1, 0), "requires": (1, 0)}, fc("pre_sl")
assert fc("guard_sl") == {"slice": (1, 0)}, fc("guard_sl")
assert fc("raw_sl") == {"slice": (0, 1)}, fc("raw_sl")
assert fc("loop_sl") == {"slice": (1, 0)}, fc("loop_sl")
assert fc("pre_div") == {"div": (0, 1), "nonzero": (1, 0), "requires": (1, 0)}, fc("pre_div")
txt = open(sys.argv[2]).read()
lines = [
    "prove: 10 obligations (8 proved, 2 kept) [tycho-prove/v1]",
    "category slice: 3 proved, 1 kept",
    "category requires: 3 proved, 0 kept",
    "source requires/call-site: 3 proved, 0 kept",
    "source slice/precondition: 1 proved, 0 kept",
    "source slice/slice-guard: 1 proved, 0 kept",
    "source slice/monotone-loop: 1 proved, 0 kept",
    "source slice/runtime-check: 0 proved, 1 kept",
    "source bounds/precondition: 1 proved, 0 kept",
    "source nonzero/precondition: 1 proved, 0 kept",
]
for ln in lines:
    assert ln in txt, ln
PY

# Deterministic fact families: minlen facts survive later `len(x)` reads,
# local array-literal lengths, len() aliases, package constant folding in
# strided loops/divisors, field-path scalar ranges for div/mod/index, additive
# range terms on monotone loops and condition facts in `for cond:` loops. The
# negative fixture proves invalidation still keeps the runtime check and traps.
mkdir -p "$tmp/fx3/lib" "$tmp/fx3/app" "$tmp/fx3/neg"
cat >"$tmp/fx3/lib/lib.ty" <<'TY'
package lib
const STEP = 4
TY
cat >"$tmp/fx3/app/main.ty" <<'TY'
package main
import "../lib"

struct Box:
    n: int

fn len_guard_reuse(xs: [int]) -> int:
    if len(xs) < 4 or len(xs) > 8:
        return 0
    s := xs[1]
    if len(xs) >= 6:
        s += xs[5]
    return s

fn arr_lit_ok() -> int:
    a := [10, 20, 30, 40]
    return a[0] + a[3]

fn arr_lit_neg(k: int) -> int:
    a := [10, 20, 30, 40]
    return a[k]

fn len_alias_ok(xs: [int]) -> int:
    n := len(xs)
    s := 0
    for i := 0; i < n; i += 1:
        s += xs[i]
    if n > 0:
        s += len(xs[0:n])
    return s

fn const_strided(a: [int]) -> int:
    s := 0
    for c := 0; c + lib.STEP - 1 < len(a); c += lib.STEP:
        s += a[c]
        s += a[c + lib.STEP - 1]
    return s

fn const_divmod(x: int) -> int:
    return x / lib.STEP + x % lib.STEP

fn nested_j(a: [int]) -> int:
    s := 0
    for c := 0; c + 3 < len(a); c += 4:
        for j in 0..<4:
            s += a[c + j]
    return s

fn field_divmod(b: Box) -> int:
    if b.n <= 0:
        return 0
    return 100 / b.n + 100 % b.n

fn field_index_ok(b: Box) -> int:
    a := [10, 20, 30]
    if b.n < 0 or b.n > 2:
        return 0
    return a[b.n]

fn while_len(xs: [int]) -> int:
    s := 0
    for len(xs) > 0:
        s += xs[0]
        break
    return s

fn while_counter(xs: [int]) -> int:
    i := 0
    s := 0
    for i < len(xs):
        s += xs[i]
        i += 1
    return s

fn main():
    xs := [1, 2, 3, 4, 5, 6]
    println(str(len_guard_reuse(xs)) + " " + str(arr_lit_ok()) +
            " " + str(arr_lit_neg(2)) + " " + str(len_alias_ok(xs)) +
            " " + str(const_strided([1,2,3,4,5,6,7,8])) +
            " " + str(const_divmod(10)) +
            " " + str(nested_j([1,2,3,4])) +
            " " + str(field_divmod(Box(4))) +
            " " + str(field_index_ok(Box(2))) +
            " " + str(while_len(xs)) + " " + str(while_counter(xs)))
TY
cat >"$tmp/fx3/neg/main.ty" <<'TY'
package main
import "../lib"

struct Box:
    n: int

fn zero_box(p: inout Box):
    p.n = 0

fn len_guard_rebind(xs: [int]) -> int:
    if len(xs) < 4:
        return 0
    xs = []
    return xs[1]

fn arr_lit_neg(k: int) -> int:
    a := [10, 20, 30, 40]
    return a[k]

fn arr_lit_grow(k: int) -> int:
    a := [10, 20, 30]
    push(a, 40)
    return a[k]

fn len_alias_rebound(xs: [int]) -> int:
    n := len(xs)
    xs = []
    return len(xs[0:n])

fn const_strided_oob(a: [int]) -> int:
    s := 0
    for c := 0; c + lib.STEP - 1 < len(a); c += lib.STEP:
        s += a[c + lib.STEP]
    return s

fn nested_j_oob(a: [int]) -> int:
    s := 0
    for c := 0; c + 3 < len(a); c += 4:
        for j in 0..<4:
            s += a[c + 4 + j]
    return s

fn field_index_neg(b: Box, a: [int]) -> int:
    return a[b.n]

fn field_mutated(b: Box) -> int:
    if b.n <= 0:
        return 0
    b.n = 0
    return 100 / b.n

fn field_escaped(b: Box) -> int:
    if b.n <= 0:
        return 0
    zero_box(&b)
    return 100 / b.n

fn while_counter_mutated(xs: [int]) -> int:
    i := 0
    s := 0
    for i < len(xs):
        s += xs[i]
        if i == 0:
            xs = []
        i += 1
    return s

fn while_len_mut(xs: [int]) -> int:
    s := 0
    for len(xs) > 0:
        xs = []
        s += xs[0]
        break
    return s

fn main():
    arg := args()
    mode := ""
    if len(arg) > 1:
        mode = arg[1]
    xs := [1, 2, 3, 4]
    if mode == "rebind":
        println(str(len_guard_rebind(xs)))
    elif mode == "arrlit":
        println(str(arr_lit_neg(4)))
    elif mode == "grow":
        println(str(arr_lit_grow(4)))
    elif mode == "slice":
        println(str(len_alias_rebound(xs)))
    elif mode == "strided":
        println(str(const_strided_oob([1,2,3,4,5,6,7,8])))
    elif mode == "nested":
        println(str(nested_j_oob(xs)))
    elif mode == "field":
        println(str(field_index_neg(Box(7), [10, 20, 30])))
    elif mode == "fieldmut":
        println(str(field_mutated(Box(2))))
    elif mode == "fieldesc":
        println(str(field_escaped(Box(2))))
    elif mode == "whilemut":
        println(str(while_len_mut([9])))
    else:
        println(str(while_counter_mutated([1, 2])))
TY

want3="8 50 30 27 18 4 10 25 30 1 21"
./tychoc "$tmp/fx3/app/main.ty" -o "$tmp/fx3/app/bin" >/dev/null 2>/dev/null
[ "$("$tmp/fx3/app/bin")" = "$want3" ] || { echo "prove: fx3 runtime got '$("$tmp/fx3/app/bin")'"; exit 1; }
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/fx3/app/main.ty" -o "$tmp/fx3/app/bin_no" >/dev/null 2>/dev/null
[ "$("$tmp/fx3/app/bin_no")" = "$want3" ] || { echo "prove: fx3 no-elide runtime changed"; exit 1; }
./tychoc --prove --json "$tmp/fx3/app/main.ty" >"$tmp/fx3/p1.json"
./tychoc --prove --json "$tmp/fx3/app/main.ty" >"$tmp/fx3/p2.json"
cmp -s "$tmp/fx3/p1.json" "$tmp/fx3/p2.json" || { echo "prove: fx3 JSON not deterministic"; exit 1; }
./tychoc --prove "$tmp/fx3/app/main.ty" >"$tmp/fx3/t1.txt"
./tychoc --prove "$tmp/fx3/app/main.ty" >"$tmp/fx3/t2.txt"
cmp -s "$tmp/fx3/t1.txt" "$tmp/fx3/t2.txt" || { echo "prove: fx3 text not deterministic"; exit 1; }
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc --prove --json "$tmp/fx3/app/main.ty" >"$tmp/fx3/pno.json"
./tychoc --emit-c "$tmp/fx3/app/main.ty" -o "$tmp/fx3/c_on" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc --emit-c "$tmp/fx3/app/main.ty" -o "$tmp/fx3/c_no" >/dev/null
./tychoc --prove --json "$tmp/fx3/neg/main.ty" >"$tmp/fx3/n.json"
./tychoc "$tmp/fx3/neg/main.ty" -o "$tmp/fx3/neg/bin" >/dev/null 2>/dev/null
python3 - "$tmp/fx3/p1.json" "$tmp/fx3/t1.txt" "$tmp/fx3/pno.json" "$tmp/fx3/n.json" "$tmp/fx3/c_on.c" "$tmp/fx3/c_no.c" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
assert d["totals"] == {"proved": 17, "kept": 1, "obligations": 18}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {"bounds": (10, 1), "slice": (1, 0), "div": (2, 0),
                "mod": (2, 0), "nonzero": (2, 0)}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"])
       for s in d["sources"]}
for k, want in [
    (("bounds", "dominated-len"), (5, 0)),
    (("bounds", "monotone-loop"), (5, 0)),
    (("bounds", "runtime-check"), (0, 1)),
    (("slice", "slice-guard"), (1, 0)),
    (("div", "const-divisor"), (1, 0)),
    (("div", "guard-range"), (1, 0)),
    (("mod", "const-divisor"), (1, 0)),
    (("mod", "guard-range"), (1, 0)),
    (("nonzero", "const-divisor"), (1, 0)),
    (("nonzero", "guard-range"), (1, 0)),
]:
    assert src[k] == want, (k, src[k], want)
by = {f["name"]: f for f in d["functions"]}
def fc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items()
            if v["proved"] + v["kept"] > 0}
want_fn = {
    "len_guard_reuse": {"bounds": (2, 0)},
    "arr_lit_ok": {"bounds": (1, 0)},
    "arr_lit_neg": {"bounds": (0, 1)},
    "len_alias_ok": {"bounds": (1, 0), "slice": (1, 0)},
    "const_strided": {"bounds": (2, 0)},
    "const_divmod": {"div": (1, 0), "mod": (1, 0), "nonzero": (1, 0)},
    "nested_j": {"bounds": (1, 0)},
    "field_divmod": {"div": (1, 0), "mod": (1, 0), "nonzero": (1, 0)},
    "field_index_ok": {"bounds": (1, 0)},
    "while_len": {"bounds": (1, 0)},
    "while_counter": {"bounds": (1, 0)},
}
for nm, w in want_fn.items():
    assert fc(nm) == w, (nm, fc(nm), w)

txt = open(sys.argv[2]).read()
assert txt.startswith("prove: 18 obligations (17 proved, 1 kept) [tycho-prove/v1]\n"), txt[:100]
for ln in [
    "category bounds: 10 proved, 1 kept",
    "category slice: 1 proved, 0 kept",
    "category div: 2 proved, 0 kept",
    "category mod: 2 proved, 0 kept",
    "category nonzero: 2 proved, 0 kept",
    "source bounds/dominated-len: 5 proved, 0 kept",
    "source bounds/monotone-loop: 5 proved, 0 kept",
    "source slice/slice-guard: 1 proved, 0 kept",
    "source div/const-divisor: 1 proved, 0 kept",
    "source div/guard-range: 1 proved, 0 kept",
    "source nonzero/const-divisor: 1 proved, 0 kept",
    "source nonzero/guard-range: 1 proved, 0 kept",
]:
    assert ln in txt, ln

dn = json.load(open(sys.argv[3]))
assert dn["totals"] == {"proved": 3, "kept": 16, "obligations": 19}, dn["totals"]
for cat in ("bounds", "field-path", "safe-load", "slice"):
    assert dn["categories"][cat]["proved"] == 0, (cat, dn["categories"][cat])
nb = {f["name"]: f for f in dn["functions"]}
def nfc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in nb[nm]["categories"].items()
            if v["proved"] + v["kept"] > 0}
assert nfc("len_alias_ok") == {"bounds": (0, 1), "slice": (0, 1)}, nfc("len_alias_ok")
assert nfc("field_divmod") == {"div": (0, 1), "mod": (0, 1), "nonzero": (0, 2)}, nfc("field_divmod")
assert nfc("const_divmod") == {"div": (1, 0), "mod": (1, 0), "nonzero": (1, 0)}, nfc("const_divmod")

dn_neg = json.load(open(sys.argv[4]))
nby = {f["name"]: f for f in dn_neg["functions"]}
def negc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in nby[nm]["categories"].items()
            if v["proved"] + v["kept"] > 0}
want_neg = {
    "len_guard_rebind": {"bounds": (0, 1)},
    "arr_lit_neg": {"bounds": (0, 1)},
    "arr_lit_grow": {"bounds": (0, 1)},
    "len_alias_rebound": {"slice": (0, 1)},
    "const_strided_oob": {"bounds": (0, 1)},
    "nested_j_oob": {"bounds": (1, 1)},
    "field_index_neg": {"bounds": (0, 1)},
    "field_mutated": {"div": (0, 1), "nonzero": (0, 1)},
    "field_escaped": {"div": (0, 1), "nonzero": (0, 1)},
    "while_counter_mutated": {"bounds": (0, 1)},
    "while_len_mut": {"bounds": (0, 1)},
}
for nm, w in want_neg.items():
    assert negc(nm) == w, (nm, negc(nm), w)

def body(src, name):
    m = re.search(r"static [^{]*\b" + name + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, f"missing body {name}"
    return m.group(1)

on = open(sys.argv[5]).read()
off = open(sys.argv[6]).read()
for nm in ("h_len_guard_reuse", "h_arr_lit_ok", "h_len_alias_ok",
           "h_const_strided", "h_const_divmod", "h_nested_j",
           "h_field_divmod", "h_field_index_ok", "h_while_len",
           "h_while_counter"):
    b = body(on, nm)
    assert "tycho_arr_int_get" not in b, (nm, b)
    assert "tycho_idiv" not in b and "tycho_imod" not in b, (nm, b)
assert "tycho_arr_int_get" in body(on, "h_arr_lit_neg")
for nm in ("h_len_guard_reuse", "h_arr_lit_ok", "h_len_alias_ok",
           "h_const_strided", "h_nested_j", "h_field_index_ok",
           "h_while_len", "h_while_counter"):
    assert "tycho_arr_int_get" in body(off, nm), nm
assert "out of bounds" in body(off, "h_len_alias_ok")
assert "tycho_idiv" in body(off, "h_field_divmod")
assert "tycho_imod" in body(off, "h_field_divmod")
assert "tycho_idiv" not in body(off, "h_const_divmod")
assert "tycho_imod" not in body(off, "h_const_divmod")
PY

neg_expect_trap() {
    if "$tmp/fx3/neg/bin" "$1" >"$tmp/fx3/no" 2>"$tmp/fx3/ne"; then
        echo "prove: fx3 negative mode $1 did not trap"; exit 1
    fi
    grep -qF "$2" "$tmp/fx3/ne" || { cat "$tmp/fx3/ne"; echo "prove: fx3 negative $1 missing '$2'"; exit 1; }
}
neg_expect_trap rebind "out of bounds"
neg_expect_trap arrlit "out of bounds"
neg_expect_trap grow "out of bounds"
neg_expect_trap slice "out of bounds"
neg_expect_trap strided "out of bounds"
neg_expect_trap nested "out of bounds"
neg_expect_trap field "out of bounds"
neg_expect_trap fieldmut "division by zero"
neg_expect_trap fieldesc "division by zero"
neg_expect_trap whilemut "out of bounds"
[ "$("$tmp/fx3/neg/bin" | tr -d '\n')" = "1" ] || { echo "prove: fx3 negative default changed"; exit 1; }

# Linear relational facts: cross-function lengths, symbolic slice endpoints,
# upper-only signed bounds, relational loop guards. Pins resource/source
# attribution and --bounds-report parity for these new rules.
mkdir -p "$tmp/fx4"
cat >"$tmp/fx4/main.ty" <<'TY'
package main
import "core:arrays"

fn mk(n: int) -> [int]:
    return arrays.fill(n, 0)

fn ret_len() -> int:
    a := mk(4)
    return a[3]

struct Bag:
    xs: [int]
    ys: [int]

requires(len(b.xs) == len(b.ys)) fn field_rel(b: Bag) -> int:
    s := 0
    for i := 0; i < len(b.xs); i += 1:
        s += b.ys[i]
    return s

requires(c >= 0 and c <= 1000 and a >= 0 and a <= 1000 and d >= 0 and d <= 1000 and c + a <= d and d <= len(xs)) fn sym_slice(xs: [int], c: int, a: int, d: int) -> int:
    p := xs[c:d - a]
    return len(p)

fn sym_raw(xs: [int], c: int, a: int, d: int) -> int:
    p := xs[c:d - a]
    return len(p)

fn shift_nested(x: int, k: int) -> int:
    if k >= 0:
        if k < 64:
            return x << k
    return 0

fn main():
    xs := [1, 2, 3, 4]
    b := Bag([1, 2], [3, 4])
    println(str(ret_len()) + " " + str(field_rel(b)) + " " + str(sym_slice(xs, 1, 1, 3)) +
            " " + str(sym_raw(xs, 1, 0, 2)) + " " + str(shift_nested(1, 3)))
TY
./tychoc --prove --json "$tmp/fx4/main.ty" >"$tmp/fx4/p1.json"
./tychoc --prove --json "$tmp/fx4/main.ty" >"$tmp/fx4/p2.json"
cmp -s "$tmp/fx4/p1.json" "$tmp/fx4/p2.json" || { echo "prove: fx4 JSON not deterministic"; exit 1; }
./tychoc --prove "$tmp/fx4/main.ty" >"$tmp/fx4/t1.txt"
./tychoc --bounds-report --json "$tmp/fx4/main.ty" >"$tmp/fx4/b.json"
./tychoc "$tmp/fx4/main.ty" -o "$tmp/fx4/bin" >/dev/null
[ "$("$tmp/fx4/bin")" = "0 7 1 1 8" ] || { echo "prove: fx4 runtime changed: $("$tmp/fx4/bin")"; exit 1; }
python3 - "$tmp/fx4/p1.json" "$tmp/fx4/t1.txt" "$tmp/fx4/b.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["totals"] == {"proved": 5, "kept": 2, "obligations": 7}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {"bounds": (1, 0), "field-path": (1, 0), "slice": (1, 1),
                "shift": (1, 0), "requires": (1, 1)}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
for k, w in [
    (("bounds", "dominated-len"), (1, 0)),
    (("field-path", "linear-guard"), (1, 0)),
    (("slice", "precondition"), (1, 0)),
    (("slice", "runtime-check"), (0, 1)),
    (("shift", "range-guard"), (1, 0)),
    (("requires", "call-site"), (1, 0)),
    (("requires", "entry-check"), (0, 1)),
]:
    assert src.get(k) == w, (k, src.get(k), w)
txt = open(sys.argv[2]).read()
for ln in [
    "prove: 7 obligations (5 proved, 2 kept) [tycho-prove/v1]",
    "category bounds: 1 proved, 0 kept",
    "category field-path: 1 proved, 0 kept",
    "category slice: 1 proved, 1 kept",
    "category shift: 1 proved, 0 kept",
    "category requires: 1 proved, 1 kept",
    "source field-path/linear-guard: 1 proved, 0 kept",
    "source slice/precondition: 1 proved, 0 kept",
    "source slice/runtime-check: 0 proved, 1 kept",
]:
    assert ln in txt, ln
b = json.load(open(sys.argv[3]))
bb = {f["name"]: (f["elided"], f["kept"]) for f in b["functions"]}
by = {f["name"]: f for f in d["functions"]}
for nm, f in by.items():
    bc = f["categories"]
    pr = sum(c[0] for k, c in ((k, (v["proved"], v["kept"])) for k, v in bc.items())
             if k in ("bounds", "field-path", "safe-load"))
    kp = sum(c[1] for k, c in ((k, (v["proved"], v["kept"])) for k, v in bc.items())
             if k in ("bounds", "field-path", "safe-load"))
    if pr + kp:
        assert bb.get(nm) == (pr, kp), (nm, bb.get(nm), (pr, kp))
PY

echo "prove-report: ok (10 proved/8 kept across 9 categories; slice/requires proof attribution; linear relational/cross-function lengths/symbolic slices/upper-only bounds; JSON schema/determinism, text summary, bounds-report parity, bad-flag refusals, no codegen change)"
