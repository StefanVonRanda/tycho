#!/bin/sh
# Differential tests for the prototype LLVM IR backend (compiler/llvm,
# `--emit-llvm` and `--backend=llvm`). Every supported program is built by the
# default C backend and by the LLVM backend and must agree byte-for-byte on
# stdout, stderr and exit status. Fixtures are generated under the temp dir so
# the compiler corpora and their pinned counts do not move.
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
T="${TMPDIR:-/tmp}/tycho-llvm-test.$$"
rm -rf "$T"
mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM
TY="${TYCHOC:-./tychoc}"
[ -x "$TY" ] || { echo "llvm-backend: no $TY -- run make tychoc" >&2; exit 1; }
if ! command -v clang >/dev/null 2>&1; then
    echo "llvm-backend: SKIP (clang not found; LLVM backend tests not run)" >&2
    exit 0
fi
bad=0
pass=0
diff_pass=0

mk() {
    cat > "$T/$1.ty"
}

mk basics <<'TY'
const LIMIT = 10

struct P:
    x: float
    y: float

fn scale(p: P, k: float) -> P:
    return P(p.x * k, p.y * k)

fn bump(n: inout int):
    n += 1

fn sum(xs: [int]) -> int:
    t := 0
    for x in xs:
        if x > LIMIT:
            continue
        t += x
    return t

fn main():
    p := scale(P(1.0, 2.0), 2)
    c := 0
    for i := 0; i < 3; i += 1:
        bump(&c)
    xs := [1, 2, 30]
    push(xs, 4)
    println(str(sum(xs)) + " " + str(p.y) + " " + str(c))
TY

mk control <<'TY'
fn classify(n: int) -> string:
    if n < 0:
        return "neg"
    elif n == 0:
        return "zero"
    elif n < 10:
        return "small"
    else:
        return "big"

fn main():
    i := 0
    s := 0
    for i < 10:
        i += 1
        if i % 2 == 0:
            continue
        if i > 7:
            break
        s += i
    println(str(s) + " " + str(i))
    for k := 0; k < 6; k += 1:
        println(classify(k * 3 - 3))
    total := 0
    for x in [1, 2, 3]:
        for y in [10, 20]:
            if x == 2 and y == 10:
                continue
            total += x * y
    println(str(total))
TY

mk recursion <<'TY'
fn fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

fn fact(n: int) -> int:
    if n <= 1:
        return 1
    return n * fact(n - 1)

fn gcd(a: int, b: int) -> int:
    if b == 0:
        return a
    return gcd(b, a % b)

fn main():
    for i := 0; i <= 10; i += 1:
        println(str(i) + ":" + str(fact(i)) + " " + str(fib(i)))
    println(str(gcd(1071, 462)))
TY

mk formats <<'TY'
fn main():
    xs := [0.0, -0.0, 1.5, 3.14159, 1.0 / 3.0, 100.0, 1e20]
    for x in xs:
        println(str(x))
    println(str(true) + " " + str(false) + " " + str("ab" == "ab") + " " + str("abc" < "abd"))
    println(str(-42) + " " + str(0) + " " + str(9223372036854775807))
    println("ab" + "cd" + str(12) + chr(65) + "!")
    s := "hello world"
    println(str(len(s)) + " " + str(s[0]) + " " + s[6:11] + " " + s[:5])
    b := to_bytes("AB")
    b = b + to_bytes("CD")
    println(str(len(b)) + " " + str(b[2]) + " " + to_str(b[1:4]))
    println(str((1.5 + 2.25) * 2.0) + " " + str(7.5 - 2.0) + " " + str(2.0 * 3.0))
TY

mk logic <<'TY'
fn side(x: int) -> bool:
    println("side " + str(x))
    return x != 0

fn main():
    a := side(0) and side(1)
    b := side(1) or side(0)
    println(str(a) + " " + str(b) + " " + str(not a))
    println(str(3 / 2) + " " + str(-7 % 3) + " " + str(7 / -2) + " " + str(7 % -2))
    println(str(1 << 4) + " " + str(256 >> 2) + " " + str(5 & 3) + " " + str(5 | 2) + " " + str(5 ^ 1))
    println(str(300 > 20) + " " + str(20 <= 20) + " " + str(20 >= 21) + " " + str(1 == 1))
    unsigned := 4000000000
    println(str(to_u32(unsigned)) + " " + str(to_i32(-5)) + " " + str(to_u8(255)))
    println(str(to_int(3.9)) + " " + str(to_int(-3.9)) + " " + str(to_u8(300.5)) + " " + str(to_i32(1e12)))
TY

mk aggregates <<'TY'
type Id = int
type Meters = float

struct Pt:
    x: int
    y: int

packed struct Head:
    tag: u8
    n: u32
    on: bool

align(8) struct Row:
    ok: bool
    count: int
    p: Pt
    hs: [Head]
    label: string

struct Box:
    id: Id
    d: Meters
    pt: Pt

fn sumpts(ps: [Pt]) -> int:
    t := 0
    for p in ps:
        t += p.x * 10 + p.y
    return t

fn fill(n: inout int, add: int):
    n += add

fn main():
    ps := [Pt(1, 2), Pt(3, 4)]
    push(ps, Pt(5, 6))
    ps[1].y = 9
    println(str(len(ps)) + " " + str(sumpts(ps)) + " " + str(ps[1].y))
    z := Pt(7, 8)
    z.x += 1
    fill(&z.y, 3)
    println(str(z.x) + " " + str(z.y))
    v: [3]int = [10, 20, 30]
    v = [1, 2, 3]
    t := 0
    for x in v:
        t += x
    println(str(t) + " " + str(v[2]) + " " + str(len(v)))
    hs := [Head(1, 300, true), Head(2, 70000, false)]
    println(str(len(hs)) + " " + str(to_int(hs[1].n)) + " " + str(hs[0].on))
    box := Box(Id(2), Meters(1.5), Pt(4, 5))
    println(str(to_int(box.id)) + " " + str(to_float(box.d)) + " " + str(box.pt.y))
    println(str(size_of$(Row)) + " " + str(offset_of$(Row, label)) + " " + str(offset_of$(Row, p)))
    println(str(size_of$(Head)) + " " + str(offset_of$(Head, n)))
    xs := [7]
    push(xs, 8)
    last := pop(xs)
    println(str(last) + " " + str(len(xs)))
TY

mk traps_oob <<'TY'
fn main():
    xs := [1, 2]
    println(str(xs[5]))
TY

mk traps_str <<'TY'
fn main():
    s := "abc"
    println(str(s[3]))
TY

mk traps_div <<'TY'
fn main():
    x := 0
    println(str(1 / x))
TY

mk traps_mod <<'TY'
fn main():
    x := 0
    println(str(1 % x))
TY

mk traps_pop <<'TY'
fn main():
    xs := [1]
    a := pop(xs)
    b := pop(xs)
    println(str(a) + " " + str(b))
TY

mk traps_shift <<'TY'
fn main():
    n := 0 - 1
    println(str(1 << n))
TY

mk stderr_case <<'TY'
fn main():
    eprintln("to stderr")
    println("to stdout")
TY

for f in basics control recursion formats logic aggregates traps_oob traps_str traps_div traps_mod traps_pop traps_shift stderr_case; do
    if ! "$TY" "$T/$f.ty" -o "$T/${f}_c" >"$T/${f}_c.build" 2>&1; then
        echo "FAIL llvm-backend $f: C build failed" >&2
        cat "$T/${f}_c.build" >&2
        bad=1
        continue
    fi
    if ! "$TY" --backend=llvm "$T/$f.ty" -o "$T/${f}_ll" >"$T/${f}_ll.build" 2>&1; then
        echo "FAIL llvm-backend $f: LLVM build failed" >&2
        cat "$T/${f}_ll.build" >&2
        bad=1
        continue
    fi
    "$T/${f}_c" >"$T/${f}_c.out" 2>"$T/${f}_c.err"; rc_c=$?
    "$T/${f}_ll" >"$T/${f}_ll.out" 2>"$T/${f}_ll.err"; rc_ll=$?
    ok=1
    if [ "$rc_c" != "$rc_ll" ]; then
        echo "FAIL llvm-backend $f: exit C=$rc_c LLVM=$rc_ll" >&2
        ok=0
    fi
    if ! cmp -s "$T/${f}_c.out" "$T/${f}_ll.out"; then
        echo "FAIL llvm-backend $f: stdout differs" >&2
        diff -u "$T/${f}_c.out" "$T/${f}_ll.out" | head -20 >&2
        ok=0
    fi
    if ! cmp -s "$T/${f}_c.err" "$T/${f}_ll.err"; then
        echo "FAIL llvm-backend $f: stderr differs" >&2
        diff -u "$T/${f}_c.err" "$T/${f}_ll.err" | head -20 >&2
        ok=0
    fi
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    else
        bad=1
    fi
done
diff_pass=$pass

# Unsupported constructs must fail closed with a diagnostic naming the subset,
# and the default C backend must still build and run the same program.
mk unsupported_map <<'TY'
fn main():
    m := ["a": 1]
    println(str(m["a"]))
TY
if "$TY" --emit-llvm "$T/unsupported_map.ty" >"$T/u.out" 2>"$T/u.err"; then
    echo "FAIL llvm-backend: --emit-llvm accepted a map program" >&2
    bad=1
elif ! grep -q "not in the LLVM backend subset" "$T/u.err"; then
    echo "FAIL llvm-backend: unsupported diagnostic did not name the subset" >&2
    cat "$T/u.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if ! "$TY" "$T/unsupported_map.ty" -o "$T/um_c" >"$T/um_c.build" 2>&1 ||
        [ "$("$T/um_c")" != "1" ]; then
    echo "FAIL llvm-backend: C fallback for an unsupported program did not run" >&2
    bad=1
else
    pass=$((pass + 1))
fi

# CLI and textual IR contract.
mk meta <<'TY'
struct S:
    a: int
    b: u8

fn main():
    s := S(1, 2)
    t := 0
    for i := 0; i < 4; i += 1:
        t += i + s.a
    println(str(t))
TY
if ! "$TY" --emit-llvm "$T/meta.ty" >"$T/meta.ll" 2>"$T/meta.err"; then
    echo "FAIL llvm-backend: --emit-llvm to stdout failed" >&2
    cat "$T/meta.err" >&2
    bad=1
else
    for pat in 'target datalayout = "e-m:' 'target triple = "x86_64-unknown-linux-gnu"' \
            'align 8' '%S_0 = type <{' '!llvm.loop !0' 'define i32 @main(i32 %argc, ptr %argv)'; do
        if ! grep -qF "$pat" "$T/meta.ll"; then
            echo "FAIL llvm-backend: emitted IR lacks: $pat" >&2
            bad=1
        fi
    done
    if grep -q "align 8" "$T/meta.ll"; then
        pass=$((pass + 1))
    fi
fi
if ! "$TY" --emit-llvm "$T/meta.ty" -o "$T/metaout" >"$T/metaout.log" 2>&1 ||
        [ ! -f "$T/metaout.ll" ] || ! grep -q "wrote $T/metaout.ll" "$T/metaout.log"; then
    echo "FAIL llvm-backend: --emit-llvm -o did not write name.ll" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if "$TY" --backend=bogus "$T/meta.ty" -o "$T/bogus" >"$T/bogus.out" 2>"$T/bogus.err"; then
    echo "FAIL llvm-backend: --backend=bogus was accepted" >&2
    bad=1
elif ! grep -q "unknown backend 'bogus'" "$T/bogus.err"; then
    echo "FAIL llvm-backend: bad backend diagnostic missing" >&2
    cat "$T/bogus.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if "$TY" --emit-c --emit-llvm "$T/meta.ty" >"$T/ee.out" 2>"$T/ee.err"; then
    echo "FAIL llvm-backend: --emit-c --emit-llvm was accepted together" >&2
    bad=1
elif ! grep -q "cannot be combined" "$T/ee.err"; then
    echo "FAIL llvm-backend: --emit-c/--emit-llvm diagnostic missing" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if "$TY" --emit-llvm "$T/unsupported_map.ty" -o "$T/um" >"$T/um.out" 2>&1; then
    echo "FAIL llvm-backend: unsupported program produced IR" >&2
    bad=1
else
    pass=$((pass + 1))
fi

[ "$bad" -eq 0 ] || exit 1
echo "llvm-backend: $diff_pass differential cases + CLI/metadata checks pass (C vs LLVM IR byte-identical)"
