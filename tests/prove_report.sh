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
assert d["totals"] == {"proved": 5, "kept": 2, "obligations": 7}, d["totals"]
cats = {k: (v["proved"], v["kept"]) for k, v in d["categories"].items() if v["proved"] + v["kept"] > 0}
assert cats == {"bounds": (1, 0), "slice": (3, 1), "div": (0, 1), "nonzero": (1, 0)}, cats
src = {(s["category"], s["source"]): (s["proved"], s["kept"]) for s in d["sources"]}
assert src[("slice", "precondition")] == (1, 0), src
assert src[("slice", "slice-guard")] == (1, 0), src
assert src[("slice", "monotone-loop")] == (1, 0), src
assert src[("slice", "runtime-check")] == (0, 1), src
assert src[("bounds", "precondition")] == (1, 0), src
assert src[("nonzero", "precondition")] == (1, 0), src
assert src[("div", "runtime-helper")] == (0, 1), src
by = {f["name"]: f for f in d["functions"]}
def fc(nm):
    return {k: (v["proved"], v["kept"]) for k, v in by[nm]["categories"].items() if v["proved"] + v["kept"] > 0}
assert fc("pre_at") == {"bounds": (1, 0)}, fc("pre_at")
assert fc("pre_sl") == {"slice": (1, 0)}, fc("pre_sl")
assert fc("guard_sl") == {"slice": (1, 0)}, fc("guard_sl")
assert fc("raw_sl") == {"slice": (0, 1)}, fc("raw_sl")
assert fc("loop_sl") == {"slice": (1, 0)}, fc("loop_sl")
assert fc("pre_div") == {"div": (0, 1), "nonzero": (1, 0)}, fc("pre_div")
txt = open(sys.argv[2]).read()
lines = [
    "prove: 7 obligations (5 proved, 2 kept) [tycho-prove/v1]",
    "category slice: 3 proved, 1 kept",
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

echo "prove-report: ok (10 proved/8 kept across 8 categories; slice/requires proof attribution; JSON schema/determinism, text summary, bounds-report parity, bad-flag refusals, no codegen change)"
