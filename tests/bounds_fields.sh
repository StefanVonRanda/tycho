#!/bin/sh
# Field-array monotone bounds elision: positive/refusal report checks and
# runtime agreement + trap verification.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/tycho-bounds-fields.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

mkdir -p "$tmp/ok" "$tmp/trap"
cat >"$tmp/ok/main.ty" <<'TY'
package main

struct Item:
    alive: bool
    v: int

struct Inner:
    list: [Item]
    tags: [int]

struct Box:
    items: [Item]
    inner: Inner
    streams: [int]

fn field_loop(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
    return s

fn nested_field(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.inner.list); i += 1:
        s += b.inner.list[i].v
    return s

fn margin_off(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.inner.list) - 1; i += 1:
        s += b.inner.list[i].v
        s += b.inner.list[i + 1].v
    return s

fn start_lo_step(b: Box) -> int:
    s := 0
    for i := 1; i < len(b.items); i += 2:
        s += b.items[i - 1].v
        s += b.items[i].v
    return s

fn elem_write(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        b.items[i].alive = true
        x := b.items[i].v
        b.items[i].v = x + 1
        s += b.items[i].v
    return s

fn elem_replace(b: inout Box, it: Item) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        b.items[i] = it
        s += b.items[i].v
    return s

fn read_item(x: Item) -> int:
    return x.v

fn unrelated_ok(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        b.streams[i] = b.streams[i] + 1
        s += read_item(b.items[i])
        s += b.items[i].v
    return s

fn unrelated_assign_ok(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
        b.streams = []int
    return s

fn push_refuse(b: inout Box, it: Item) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
        push(b.items, it)
    return s

fn assign_refuse(b: inout Box, other: [Item]) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
        b.items = other
    return s

fn grow_items(xs: inout [Item]):
    push(xs, Item(false, 0))

fn pass_field_refuse(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
        grow_items(&b.items)
    return s

fn touch_box(b: inout Box):
    push(b.items, Item(false, 0))

fn pass_root_refuse(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        s += b.items[i].v
        touch_box(&b)
    return s

fn shadow_refuse(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        b := b
        s += b.items[i].v
    return s

fn alias_refuse(b: Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        xs := b.items
        s += b.items[i].v + len(xs)
    return s

fn nested_assign_refuse(b: inout Box, other: Inner) -> int:
    s := 0
    for i := 0; i < len(b.inner.list); i += 1:
        s += b.inner.list[i].v
        b.inner = other
    return s

fn main():
    it := Item(true, 5)
    b := Box([Item(true, 1), Item(false, 2), Item(true, 3)],
             Inner([Item(true, 4), Item(false, 6), Item(true, 7)], [9]),
             [1, 2, 3])
    a := field_loop(b)
    c := nested_field(b)
    d := margin_off(b)
    e := start_lo_step(b)
    f := elem_write(&b)
    g := elem_replace(&b, it)
    h := unrelated_ok(&b)
    j := unrelated_assign_ok(&b)
    println(f"a={a} c={c} d={d} e={e} f={f} g={g} h={h} j={j}")
    if len(b.items) < 0:
        println(str(push_refuse(&b, it)) + str(assign_refuse(&b, [it])) +
                str(pass_field_refuse(&b)) + str(pass_root_refuse(&b)) +
                str(shadow_refuse(b)) + str(alias_refuse(b)) +
                str(nested_assign_refuse(&b, Inner([], []))))
TY

cat >"$tmp/trap/main.ty" <<'TY'
package main

struct Box:
    items: [int]

fn shrink_mid(b: inout Box) -> int:
    s := 0
    for i := 0; i < len(b.items); i += 1:
        b.items = []int
        s += b.items[i]
    return s

fn main():
    b := Box([1, 2, 3])
    println(str(shrink_mid(&b)))
TY

./tychoc "$tmp/ok/main.ty" -o "$tmp/elided" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/ok/main.ty" -o "$tmp/checked" >/dev/null
got1=$("$tmp/elided")
got2=$("$tmp/checked")
want="a=6 c=17 d=23 e=3 f=9 g=15 h=30 j=15"
[ "$got1" = "$want" ] || { echo "bounds-fields: elided got '$got1' want '$want'"; exit 1; }
[ "$got2" = "$want" ] || { echo "bounds-fields: checked got '$got2' want '$want'"; exit 1; }

./tychoc --bounds-report --json "$tmp/ok/main.ty" >"$tmp/bounds.json" 2>/dev/null
./tychoc --bounds-report --json "$tmp/trap/main.ty" >"$tmp/trap_bounds.json" 2>/dev/null
python3 - "$tmp/bounds.json" "$tmp/trap_bounds.json" <<'PY'
import json, sys

b = json.load(open(sys.argv[1]))
assert b["report"] == "bounds", b
by = {f["name"]: f for f in b["functions"]}
want = {
    "field_loop": (0, 1),
    "nested_field": (0, 1),
    "margin_off": (0, 2),
    "start_lo_step": (0, 2),
    "elem_write": (0, 4),
    "elem_replace": (0, 2),
    "unrelated_ok": (1, 2),
    "unrelated_assign_ok": (0, 1),
    "push_refuse": (1, 0),
    "assign_refuse": (1, 0),
    "pass_field_refuse": (1, 0),
    "pass_root_refuse": (1, 0),
    "shadow_refuse": (1, 0),
    "alias_refuse": (1, 0),
    "nested_assign_refuse": (1, 0),
}
for nm, (k, e) in want.items():
    assert nm in by, f"missing fn {nm}"
    f = by[nm]
    assert (f["kept"], f["elided"]) == (k, e), f"{nm}: got kept={f['kept']} elided={f['elided']} want {(k, e)} sites={f['sites']}"

tb = json.load(open(sys.argv[2]))
assert tb["report"] == "bounds", tb
tby = {f["name"]: f for f in tb["functions"]}
assert "shrink_mid" in tby, tby.keys()
tf = tby["shrink_mid"]
assert (tf["kept"], tf["elided"]) == (1, 0), f"shrink_mid: {tf}"
PY

./tychoc "$tmp/trap/main.ty" -o "$tmp/trap_bin" >/dev/null
if "$tmp/trap_bin" >"$tmp/trap.out" 2>"$tmp/trap.err"; then
    echo "bounds-fields: refused field store still lost its runtime check"; exit 1
fi
grep -q "index 0 out of bounds (len 0)" "$tmp/trap.err" || {
    echo "bounds-fields: missing/wrong trap message:"; cat "$tmp/trap.err"; exit 1;
}
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/trap/main.ty" -o "$tmp/trap_checked" >/dev/null
if "$tmp/trap_checked" >"$tmp/trap2.out" 2>"$tmp/trap2.err"; then
    echo "bounds-fields: checked trap fixture did not trap"; exit 1
fi
grep -q "index 0 out of bounds (len 0)" "$tmp/trap2.err" || {
    echo "bounds-fields: checked trap message mismatch:"; cat "$tmp/trap2.err"; exit 1;
}


# --- generalized element-field paths: a.b[i].c[j], nested fixed/dynamic
# fields through struct elements, strided/symbolic field arrays, and refusal
# on mutation/alias/escape/rebinding. ---
mkdir -p "$tmp/deep" "$tmp/deep_trap"
cat >"$tmp/deep/main.ty" <<'TY'
package main

struct Cell:
    vals: [int]
    fixed: [4]int
    tag: string

struct Row:
    cells: [Cell]
    tags: [int]

struct Grid:
    rows: [Row]
    name: string

fn deep_sum(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
    return s

fn deep_guard(g: Grid, ri: int, ci: int, k: int) -> int:
    if k >= 0 and k < len(g.rows[ri].cells[ci].vals):
        return g.rows[ri].cells[ci].vals[k]
    return -1

fn deep_strided(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k * 4 + 3 < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k * 4]
        s += g.rows[ri].cells[ci].vals[k * 4 + 3]
    return s

fn deep_symbolic(g: Grid, ri: int, ci: int, n: int) -> int:
    s := 0
    if n >= 0 and n <= len(g.rows[ri].cells[ci].vals) / 4:
        for k := 0; k < n; k += 1:
            s += g.rows[ri].cells[ci].vals[k * 4 + 3]
    return s

fn early_field(g: Grid, ri: int, ci: int, k: int) -> int:
    if k < 0 or k + 3 >= len(g.rows[ri].cells[ci].vals):
        return -1
    return g.rows[ri].cells[ci].vals[k] + g.rows[ri].cells[ci].vals[k + 3]

fn affine_field(g: Grid, ri: int, ci: int, i: int) -> int:
    if i >= 0 and i < 100000 and i * 4 + 3 < len(g.rows[ri].cells[ci].vals):
        return g.rows[ri].cells[ci].vals[i * 4] + g.rows[ri].cells[ci].vals[i * 4 + 3]
    return -1

fn deep_fixed(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < 4; k += 1:
        s += g.rows[ri].cells[ci].fixed[k]
    return s

fn deep_string(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].tag); k += 1:
        s += g.rows[ri].cells[ci].tag[k]
    return s

fn deep_refuse_mut(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        g.rows[ri].cells[ci].vals = []int
    return s

fn deep_refuse_alias(g: inout Grid, ri: int, ci: int, x: [int]) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        g.rows[ri].cells[ci].vals = x
    return s

fn push_cell(xs: inout [int]):
    push(xs, 7)

fn deep_refuse_push(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        push(g.rows[ri].cells[ci].vals, 9)
    return s

fn deep_refuse_pass(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        push_cell(&g.rows[ri].cells[ci].vals)
    return s

fn deep_refuse_ancestor(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        g.rows[ri].cells = []Cell
    return s

fn deep_refuse_idxvar(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        s += g.rows[ri].cells[ci].vals[k]
        ci = 0
    return s

fn deep_refuse_alias_local(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        xs := g.rows[ri].cells[ci].vals
        s += g.rows[ri].cells[ci].vals[k] + len(xs)
    return s

fn grid_nested(g: [[int]]) -> int:
    s := 0
    for i := 0; i < len(g); i += 1:
        for j := 0; j < len(g[i]); j += 1:
            s += g[i][j]
    return s

fn grid_refuse(g: inout [[int]], i: int) -> int:
    s := 0
    for j := 0; j < len(g[i]); j += 1:
        s += g[i][j]
        g[i] = []int
    return s

fn main():
    g := Grid([Row([Cell([1, 2, 3, 4, 5, 6, 7, 8], [10, 20, 30, 40], "ab"),
                         Cell([9, 8], [1, 2, 3, 4], "z")], [1, 2])], "N")
    println(str(deep_sum(g, 0, 0)) + " " + str(deep_guard(g, 0, 0, 3)) +
            " " + str(deep_strided(g, 0, 0)) + " " + str(deep_symbolic(g, 0, 0, 2)))
    println(str(deep_fixed(g, 0, 0)) + " " + str(deep_string(g, 0, 0)) +
            " " + str(early_field(g, 0, 0, 1)) + " " + str(early_field(g, 0, 0, 5)) +
            " " + str(affine_field(g, 0, 0, 1)) + " " + str(grid_nested([[1, 2], [3, 4, 5]])))
    gg := [[1, 2]]
    if len(g.name) < 0:
        println(str(deep_refuse_mut(&g, 0, 0)) + str(deep_refuse_alias(&g, 0, 0, []int)) +
                str(deep_refuse_push(&g, 0, 0)) + str(deep_refuse_pass(&g, 0, 0)) +
                str(deep_refuse_ancestor(&g, 0, 0)) + str(deep_refuse_idxvar(&g, 0, 0)) +
                str(deep_refuse_alias_local(g, 0, 0)) + str(grid_refuse(&gg, 0)))
TY

cat >"$tmp/deep_trap/main.ty" <<'TY'
package main

struct Cell:
    vals: [int]
    fixed: [4]int

struct Row:
    cells: [Cell]

struct Grid:
    rows: [Row]

fn shrink_vals(g: inout Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < len(g.rows[ri].cells[ci].vals); k += 1:
        g.rows[ri].cells[ci].vals = []int
        s += g.rows[ri].cells[ci].vals[k]
    return s

fn fixed_oob(g: Grid, ri: int, ci: int) -> int:
    s := 0
    for k := 0; k < 5; k += 1:
        s += g.rows[ri].cells[ci].fixed[k]
    return s

fn main():
    a := args()
    g := Grid([Row([Cell([1, 2, 3], [4, 5, 6, 7])])])
    if a[1] == "fixed":
        println(str(fixed_oob(g, 0, 0)))
    else:
        println(str(shrink_vals(&g, 0, 0)))
TY

DEEPWANT="36 4 18 12
100 195 7 -1 13 15"
./tychoc "$tmp/deep/main.ty" -o "$tmp/deep/elided" >/dev/null
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/deep/main.ty" -o "$tmp/deep/checked" >/dev/null
got1=$("$tmp/deep/elided")
got2=$("$tmp/deep/checked")
[ "$got1" = "$DEEPWANT" ] || { echo "bounds-fields: deep elided got '$got1'"; exit 1; }
[ "$got2" = "$DEEPWANT" ] || { echo "bounds-fields: deep checked got '$got2'"; exit 1; }

./tychoc --bounds-report --json "$tmp/deep/main.ty" >"$tmp/deep_bounds.json"
./tychoc --bounds-report --json "$tmp/deep_trap/main.ty" >"$tmp/deep_trap_bounds.json"
python3 - "$tmp/deep_bounds.json" "$tmp/deep_trap_bounds.json" <<'PY'
import json, sys

b = json.load(open(sys.argv[1]))
assert b["report"] == "bounds", b
by = {f["name"]: f for f in b["functions"]}
want = {
    "deep_sum": (2, 1),
    "deep_guard": (2, 1),
    "deep_strided": (3, 2),
    "deep_symbolic": (2, 1),
    "early_field": (2, 1),
    "affine_field": (2, 1),
    "deep_fixed": (1, 1),
    "deep_string": (2, 0),
    "deep_refuse_mut": (3, 0),
    "deep_refuse_alias": (3, 0),
    "deep_refuse_push": (4, 0),
    "deep_refuse_pass": (3, 0),
    "deep_refuse_ancestor": (3, 0),
    "deep_refuse_idxvar": (2, 0),
    "deep_refuse_alias_local": (3, 0),
    "grid_nested": (0, 2),
    "grid_refuse": (3, 0),
}
for nm, (k, e) in want.items():
    assert nm in by, f"missing fn {nm}"
    f = by[nm]
    assert (f["kept"], f["elided"]) == (k, e), f"{nm}: got {(f['kept'], f['elided'])} want {(k, e)} sites={f['sites']}"

tb = json.load(open(sys.argv[2]))
assert tb["report"] == "bounds", tb
tby = {f["name"]: f for f in tb["functions"]}
for nm in ("shrink_vals", "fixed_oob"):
    assert nm in tby, tby.keys()
    assert tby[nm]["elided"] == 0, f"{nm}: {tby[nm]}"
PY

./tychoc "$tmp/deep_trap/main.ty" -o "$tmp/deep_trap_bin" >/dev/null
if "$tmp/deep_trap_bin" shrink >"$tmp/dt1.out" 2>"$tmp/dt1.err"; then
    echo "bounds-fields: deep shrink loop lost its check"; exit 1
fi
grep -q "index 0 out of bounds (len 0)" "$tmp/dt1.err" || {
    echo "bounds-fields: deep shrink wrong trap:"; cat "$tmp/dt1.err"; exit 1;
}
if "$tmp/deep_trap_bin" fixed >"$tmp/dt2.out" 2>"$tmp/dt2.err"; then
    echo "bounds-fields: fixed field out-of-range lost its check"; exit 1
fi
grep -q "index 4 out of bounds (len 4)" "$tmp/dt2.err" || {
    echo "bounds-fields: fixed oob wrong trap:"; cat "$tmp/dt2.err"; exit 1;
}
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$tmp/deep_trap/main.ty" -o "$tmp/deep_trap_checked" >/dev/null
for m in shrink fixed; do
    if "$tmp/deep_trap_checked" "$m" >"$tmp/dt3.out" 2>"$tmp/dt3.err"; then
        echo "bounds-fields: checked deep trap fixture did not trap ($m)"; exit 1
    fi
done

echo "bounds-fields: ok (field/nested/margin/lo-step/element/unrelated elided; push/assign/pass/shadow/alias/nested-assign kept; deep element-field/strided/symbolic/fixed/grid elided; deep mutation/alias/escape/rebind kept+trap verified)"
