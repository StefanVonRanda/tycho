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

echo "bounds-fields: ok (field/nested/margin/lo-step/element/unrelated elided; push/assign/pass/shadow/alias/nested-assign kept; trap verified)"
