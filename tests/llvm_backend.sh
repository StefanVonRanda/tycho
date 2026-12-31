#!/bin/sh
# Differential tests for the prototype LLVM IR backend (compiler/llvm,
# `--emit-llvm` and `--backend=llvm`). Every supported program is built by the
# default C backend and by the LLVM backend and must agree byte-for-byte on
# stdout, stderr and exit status. Fixtures are generated under the temp dir so
# the compiler corpora and their pinned counts do not move.
set -u
# Re-exec under the guard wrapper (memory cap + timeout) unless already guarded
# or explicitly uncapped; fallback to Linux ulimit -v if the wrapper is absent.
if [ "${TYCHO_LLVM_GUARDED:-0}" != 1 ] && [ -z "${TYCHO_LLVM_UNCAPPED:-}" ] && [ -x tools/llvm-guard.sh ]; then
    TYCHO_LLVM_GUARDED=1
    export TYCHO_LLVM_GUARDED
    exec sh tools/llvm-guard.sh --mem-mb "${TYCHO_LLVM_MEM_MB:-4096}" --timeout "${TYCHO_LLVM_TIMEOUT:-900}" -- sh "$0" "$@"
fi
if [ "$(uname -s)" = Linux ] && [ -z "${TYCHO_LLVM_UNCAPPED:-}" ]; then
    ulimit -v "${TYCHO_LLVM_MEM_KB:-4194304}" 2>/dev/null || true
fi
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

mk traps_chr <<'TY'
fn main():
    println(str(chr(0 - 1)))
TY

mk traps_f2i <<'TY'
fn main():
    println(str(to_int(1e30)))
TY

mk enums_match <<'TY'
enum Shape:
    Dot
    Circle(int)
    Rect(int, int)
    Label(string)
    Pair((int, int))

enum Expr:
    Lit(int)
    Add(Expr, Expr)
    Neg(Expr)

enum Mixed:
    A(u8, i64)
    B(bool, u16)
    C

fn eval(e: Expr) -> int:
    match e:
        Lit(v): return v
        Add(a, b): return eval(a) + eval(b)
        Neg(x): return 0 - eval(x)

fn area(s: Shape) -> int:
    match s:
        Dot: return 0
        Circle(r): return 3 * r * r
        Rect(w, h): return w * h
        Label(_): return -1
        Pair(p): return p.0 + p.1

fn show_mixed(m: Mixed) -> string:
    match m:
        A(x, y): return "A " + str(to_int(x)) + " " + str(y)
        B(f, u): return "B " + str(f) + " " + str(u)
        C: return "C"

fn main():
    ss := [Dot, Circle(2), Rect(3, 4), Label("x"), Pair((5, 6))]
    total := 0
    for s in ss:
        total += area(s)
    println(str(total))
    e := Add(Lit(2), Neg(Add(Lit(5), Lit(1))))
    println(str(eval(e)))
    a := Circle(3)
    b := Circle(3)
    c := Rect(3, 3)
    println(str(a == b) + " " + str(a == c) + " " + str(a != c))
    v: Expr = Add(Lit(1), Lit(2))
    println(str(v is Add) + " " + str(v is Lit) + " " + str(Lit(9) is Lit))
    match v:
        Add(x, _):
            println(str(eval(x)))
        _:
            println("other")
    for m in [A(7, 123456789), B(true, 65000), C]:
        println(show_mixed(m))
TY

mk scalar_match <<'TY'
fn label(x: int) -> string:
    match x:
        0: return "zero"
        1 | 2: return "small"
        10..20: return "teens"
        -1: return "neg"
        _: return "other"

fn b2s(b: bool) -> string:
    match b:
        true: return "yes"
        false: return "no"

fn main():
    for i := -1; i < 21; i += 1:
        print(label(i) + " ")
    println("")
    println(b2s(true) + " " + b2s(false))
    match 'a':
        'a': println("aye")
        'b'..'d': println("bcd")
        _: println("other")
    match 'c':
        'a': println("aye")
        'b'..'d': println("bcd")
        _: println("other")
    match 'z':
        'a': println("aye")
        'b'..'d': println("bcd")
        _: println("other")
TY

mk tuples <<'TY'
struct Holder($T):
    p: (int, T)

fn second(p: (int, $T)) -> $T:
    return p.1

fn mk(x: $T) -> (int, T):
    return (1, x)

fn swap(p: ($A, $B)) -> (B, A):
    return (p.1, p.0)

fn main():
    t := (10, "hi", 2.5, true)
    println(str(t.0) + " " + t.1 + " " + str(t.2) + " " + str(t.3))
    a, b := (3, 4)
    println(str(a + b))
    n := (1, (2, (3, "deep")))
    m := n.1
    q := m.1
    println(str(n.0) + " " + str(m.0) + " " + str(q.0) + " " + q.1)
    t1 := (1, (2, 3), "q")
    t2 := (1, (2, 3), "q")
    t3 := (1, (2, 4), "q")
    println(str(t1 == t2) + " " + str(t1 != t3))
    r2 := second((0, (2, 3)))
    println(str(second((1, 7))) + " " + str(r2.0 + r2.1))
    w := swap((9, "nine"))
    println(w.0 + " " + str(w.1))
    u := mk("s3")
    println(str(u.0) + " " + u.1)
    h := Holder((4, "s4"))
    println(str(h.p.0) + h.p.1)
    ts := [(1, "a"), (2, "b")]
    for pair in ts:
        println(str(pair.0) + pair.1)
TY

mk option_result <<'TY'
struct S:
    a: int
    b: string

fn classify(n: int) -> Option(int):
    if n < 0:
        return None
    return Some(n % 5)

fn parse(s: string) -> Result(int, string):
    if s == "":
        return Err("empty")
    return Ok(len(s))

fn total(a: string, b: string) -> Result(int, string):
    x := parse(a) or_return
    y := parse(b) or_return
    return Ok(x + y)

fn main():
    for i := -1; i < 7; i += 1:
        match classify(i):
            Some(v): println("some " + str(v))
            None: println("none")
    o: Option((int, string)) = Some((3, "x"))
    match o:
        Some(t): println(str(t.0) + t.1)
        None: println("none")
    os: Option(S) = Some(S(4, "hi"))
    match os:
        Some(s): println(str(s.a) + s.b)
        None: println("none")
    n: Option(Option(int)) = Some(None)
    match n:
        Some(inner):
            match inner:
                Some(v): println("inner " + str(v))
                None: println("inner none")
        None: println("outer none")
    match parse("abc"):
        Ok(v): println("ok " + str(v))
        Err(e): println("err " + e)
    match parse(""):
        Ok(v): println("ok " + str(v))
        Err(e): println("err " + e)
    match total("ab", "cde"):
        Ok(t): println("total " + str(t))
        Err(e): println("total err " + e)
    match total("ab", ""):
        Ok(t): println("total " + str(t))
        Err(e): println("total err " + e)
TY

mk generic_enum <<'TY'
enum Box($T):
    Has($T)
    Empty

enum Tree($T):
    Leaf
    Node(Tree($T), $T, Tree($T))

fn unwrap(b: Box(int), d: int) -> int:
    match b:
        Has(v): return v
        Empty: return d

fn sum(t: Tree(int)) -> int:
    match t:
        Leaf: return 0
        Node(l, v, r): return sum(l) + v + sum(r)

fn main():
    a := Has(42)
    match a:
        Has(v): println(str(v))
        Empty: println("empty")
    s := Has("hi")
    match s:
        Has(v): println(v)
        Empty: println("empty")
    println(str(unwrap(Empty$(int), -1)))
    println(str(unwrap(Has(7), 0)))
    t := Node(Node(Leaf$(int), 1, Leaf$(int)), 5, Node(Leaf$(int), 3, Leaf$(int)))
    println(str(sum(t)))
    x := Has(5)
    y := Has(5)
    z := Has(6)
    println(str(x == y) + " " + str(x == z))
    e := Empty$(int)
    println(str(a) + " " + str(s) + " " + str(e))
TY

mk result_main <<'TY'
fn parse(s: string) -> Result(int, string):
    if s == "":
        return Err("empty")
    return Ok(len(s))

fn main() -> Result(void, string):
    match parse("hello"):
        Ok(n): println("len " + str(n))
        Err(e): println("unexpected " + e)
    x := parse("") or_return
    println("never " + str(x))
    return Ok()
TY

mk result_main_ok <<'TY'
fn parse(s: string) -> Result(int, string):
    if s == "":
        return Err("empty")
    return Ok(len(s))

fn handler(r: Result(int, string)) -> Result(int, string):
    v := r or_return
    return Ok(v * 2)

fn main() -> Result(void, string):
    match handler(parse("abc")):
        Ok(n): println("ok " + str(n))
        Err(e): println("err " + e)
    match handler(parse("")):
        Ok(n): println("ok " + str(n))
        Err(e): println("err " + e)
    return Ok()
TY

mk closures_named <<'TY'
fn add_one(x: int) -> int:
    return x + 1

fn dbl(x: int) -> int:
    return x * 2

fn add(a: int, b: int) -> int:
    return a + b

fn shout(s: string):
    println(s + "!")

fn wrap(s: string) -> string:
    return "[" + s + "]"

fn apply(f: fn(int) -> int, x: int) -> int:
    return f(x)

fn twice(f: fn(int) -> int, x: int) -> int:
    return f(f(x))

fn apply_str(g: fn(string) -> string, s: string) -> string:
    return g(s)

fn map_int(xs: [int], f: fn(int) -> int) -> [int]:
    out := []int
    for v in xs:
        push(out, f(v))
    return out

fn main():
    f := add_one
    println("f5=" + str(f(5)))
    println("apply=" + str(apply(dbl, 10)) + " " + str(apply(add_one, 41)))
    h := add
    println("h=" + str(h(3, 4)))
    v := shout
    v("hello")
    w := wrap
    println("w=" + w("hi") + " " + apply_str(wrap, "yo"))
    println("twice=" + str(twice(dbl, 5)))
    ms := map_int([1, 2, 3, 4], dbl)
    println("map=" + str(ms))
    cond := true
    chosen: fn(int) -> int = if cond:
        add_one
    else:
        dbl
    println("chosen=" + str(chosen(41)))
TY

mk closures_capture <<'TY'
struct Pt:
    x: int
    y: int

struct Op:
    label: string
    cb: fn(int) -> int

fn make_adder(n: int) -> fn(int) -> int:
    return fn(x: int) -> int: x + n

fn make_prefixer(p: string) -> fn(string) -> string:
    return fn(s: string) -> string: p + s

fn compose(f: fn(int) -> int, g: fn(int) -> int) -> fn(int) -> int:
    return fn(x: int) -> int: g(f(x))

fn main():
    sq := fn(x: int) -> int: x * x
    g := sq
    g = fn(x: int) -> int: 0 - x
    println(str(g(9)))
    n := 10
    addn := fn(x: int) -> int: x + n
    n = 1000
    println(str(addn(5)))
    a := 3
    b := 4
    poly := fn(x: int) -> int: x * a + b
    println(str(poly(10)))
    h := fn(x: int) -> int: x
    if true:
        bonus := 100
        h = fn(x: int) -> int: x + bonus
    println(str(h(8)))
    s := "ada"
    greet := fn() -> string: "hi " + s
    println(greet())
    arr := [10, 20]
    alen := fn() -> int: len(arr)
    push(arr, 30)
    println(str(alen()) + " " + str(len(arr)))
    vals := [1, 2, 3]
    vsum := fn() -> int: vals[0] + vals[1] + vals[2]
    vals[0] = 100
    println(str(vsum()))
    fixs: [3]int = [4, 5, 6]
    bnd: bounded[4]int = [7, 8]
    fcap := fn() -> int: fixs[0] + fixs[2] + len(bnd)
    fixs[0] = 100
    push(bnd, 9)
    println(str(fcap()))
    p := Pt(7, 8)
    pc := fn() -> int: p.x + p.y
    println(str(pc()))
    add5 := make_adder(5)
    add9 := make_adder(9)
    println("escaped " + str(add5(100)) + " " + str(add9(100)) + " " + str(add5(1)))
    pre := make_prefixer(">> ")
    println(pre("done"))
    println("down=" + str(make_adder(20)(2)))
    op := Op("square", sq)
    println(op.label + str(op.cb(6)))
    ops := [sq, fn(x: int) -> int: x + 1]
    println(str(ops[0](5)) + " " + str(ops[1](5)))
    inc := fn(x: int) -> int: x + 1
    dbl := fn(x: int) -> int: x * 2
    both := compose(inc, dbl)
    println(str(both(5)) + " " + str(compose(inc, inc)(5)))
TY

mk generic_fnval <<'TY'
fn mymin(a: $T, b: $T) -> $T where comparable(T):
    if a < b:
        return a
    return b

fn addi(a: int, b: int) -> int:
    return a + b

fn apply2(f: fn(int, int) -> int, x: int, y: int) -> int:
    return f(x, y)

fn apply_s(f: fn(string, string) -> string, x: string, y: string) -> string:
    return f(x, y)

fn main():
    println("plain=" + str(apply2(addi, 2, 3)))
    println("wrapped=" + str(apply2(fn(a: int, b: int) -> int: mymin(a, b), 2, 3)))
    println("direct=" + str(mymin(2, 3)))
    println("strwrap=" + apply_s(fn(a: string, b: string) -> string: mymin(a, b), "pear", "fig"))
TY

mk bounded_arrays <<'TY'
struct Pool:
    slots: bounded[4]int
    name: string

fn fill(p: inout bounded[4]int, add: int):
    push(p, add)

fn sum(p: bounded[4]int) -> int:
    t := 0
    for x in p:
        t += x
    return t

fn main():
    p := Pool([], "pool")
    push(p.slots, 10)
    push(p.slots, 20)
    fill(&p.slots, 30)
    p.slots[1] = 99
    println(str(p.slots))
    println(str(len(p.slots)) + " " + str(sum(p.slots)) + " " + p.name)
    b: bounded[4]int = [10, 99, 30]
    c: bounded[4]int = [10, 99, 31]
    println(str(p.slots == b) + " " + str(p.slots == c) + " " + str(b != c))
    ws: bounded[4]string = ["a", "bc"]
    vs: bounded[4]string = ["a", "bc"]
    println(str(ws) + " " + str(ws == vs))
    fs: bounded[3]float = [1.5, 2.5]
    println(str(fs) + " " + str(fs[1]))
    es: bounded[5]int = []
    println(str(es) + " " + str(len(es)))
    for x in ws:
        print(x + ";")
    println("")
    x := 0
    for i := 0; i < len(b); i += 1:
        x += b[i] * (i + 1)
    println(str(x))
TY

mk traps_bnd_push <<'TY'
fn main():
    xs: bounded[2]int = [1, 2]
    push(xs, 3)
    println(str(xs[0]))
TY

mk vectors <<'TY'
struct P:
    pos: vector[4]f32
    tag: int

fn add(a: vector[4]f32, b: vector[4]f32) -> vector[4]f32:
    return a + b

fn scale(p: inout P, k: f32):
    p.pos = p.pos * k
    p.tag += 1

fn bump(x: inout f32):
    x += 0.5

fn main():
    a: vector[4]f32 = [1.0, 2.0, 3.0, 4.0]
    b := add(a, a * 2.0)
    println(str(b))
    c := 2.0 - a
    println(str(c) + " " + str(-c))
    println(str(a / 2.0) + " " + str(a + 1.0) + " " + str(3.0 * a))
    sw := b.zyxw
    rg := b.rg
    println(str(sw) + " " + str(rg) + " " + str(b.x) + str(b.y) + str(b.z) + str(b.w))
    println(str(a == a) + " " + str(a == b) + " " + str(a != b))
    p := P(a, 7)
    scale(&p, 2.0)
    p.pos.y += 1.0
    p.pos[2] = p.pos[0] + 5.0
    bump(&p.pos[3])
    bump(&p.pos.y)
    lv: vector[4]f32 = [1.0, 2.0, 3.0, 4.0]
    bump(&lv[1])
    bump(&lv.z)
    println(str(p.pos) + " " + str(p.tag) + " " + str(lv))
    q := p.pos
    q[0] = 0.0
    println(str(p.pos) + " | " + str(q))
    for lane in b.xy:
        print(str(lane) + ",")
    println(str(len(a)) + " " + str(len(sw)))
    d: vector[4]float = [1.5, 2.5, 3.5, 4.5]
    println(str(d + 0.5) + " " + str(d[2]))
TY

mk vectors_agg <<'TY'
enum Box:
    Empty
    Full(vector[2]int)

fn sum_vec(v: vector[2]int) -> int:
    t := 0
    for lane in v:
        t += lane
    return t

fn main():
    v: vector[2]int = [7, 2]
    w: vector[2]int = [2, 3]
    println(str(v + w) + " " + str(v - w) + " " + str(v * w))
    println(str(v / w) + " " + str(v % w))
    n: vector[2]int = [0 - 7, 7]
    d: vector[2]int = [2, 0 - 2]
    println(str(n / d) + " " + str(n % d))
    s := to_f32(2.5)
    b: vector[2]f32 = s
    println(str(b) + " " + str(b * b) + " " + str(b / 2.0))
    t := (b, 3, "x")
    println(str(t.0) + " " + str(t.1) + t.2)
    println(str(t == (b, 3, "x")) + " " + str(t != (b, 3, "y")))
    bx: Box = Full(v)
    match bx:
        Full(p): println(str(p) + " " + str(p == v))
        Empty: println("empty")
    q: vector[4]f32 = [1.0, 2.0, 3.0, 4.0]
    println(str(len(q)) + " " + str(q.w) + " " + str(q.a) + " " + str(sum_vec(v)))
TY

mk aggregate_edges <<'TY'
fn main():
    a: vector[2]int = [1, 2]
    xs := [a, a + a]
    println(str(xs) + " " + str(xs == [a, a + a]))
    ys := [1, 2, 3]
    zs := [1, 2, 3]
    println(str(ys == zs) + " " + str(ys != [1, 2, 4]))
    f: [3]int = [4, 5, 6]
    g: [3]int = [4, 5, 6]
    println(str(f == g) + " " + str(f))
    e: [int] = []
    d: [int] = []
    println(str(e) + " " + str(e == d) + " " + str(len(e)))
TY

mk str_aggregates <<'TY'
struct Point:
    x: int
    y: int

struct Line:
    a: Point
    b: Point
    label: string

enum Shape:
    Circle(float)
    Rect(int, int)
    Dot

enum Tree:
    Leaf
    Node(Tree, int, Tree)

fn mk(d: int) -> Tree:
    if d <= 0:
        return Leaf
    return Node(mk(d - 1), d, Leaf)

fn none_int() -> Option(int):
    return None

fn ok_val() -> Result(int, string):
    return Ok(42)

fn err_val() -> Result(int, string):
    return Err("bad")

fn main():
    println(str(Point(1, 2)))
    println(str(Line(Point(0, 0), Point(3, 4), "diag")))
    println(str([1, 2, 3]) + " " + str([1.5, 2.5]) + " " + str(["a", "b"]))
    println(str([Point(1, 1), Point(2, 2)]))
    empty := []int
    println(str(empty))
    println(str((1, "hi", true)) + " " + str((Point(1, 2), [3, 4])))
    println(str(Some(7)) + " " + str(none_int()) + " " + str(Some(Point(5, 6))))
    println(str(ok_val()) + " " + str(err_val()))
    println(str(Circle(2.0)) + " " + str(Rect(3, 4)) + " " + str(Dot))
    println(str(mk(2)))
    println(str([Circle(1.5), Dot]))
TY

mk array_slices <<'TY'
fn show(xs: [int], tag: string):
    println(tag + "=" + str(xs) + " len=" + str(len(xs)))

fn at(tag: string, v: int) -> int:
    print(tag)
    return v

fn main():
    xs := [1, 2, 3, 4, 5]
    show(xs[:], "all")
    show(xs[1:4], "mid")
    show(xs[2:], "tail")
    show(xs[:3], "head")
    show(xs[0:0], "empty0")
    show(xs[5:5], "emptyend")
    ys := xs[1:3]
    ys[0] = 9
    show(xs, "orig")
    show(ys, "copy")
    ss := ["a", "b", "c", "d"]
    println(str(ss[1:3]))
    e := []int
    println(str(e[:]) + " " + str(e[0:0]))
    z := xs[at("a", 1):at("b", 4)]
    println(":" + str(z))
    println(str(xs[1]))
    for k in [0, 1]:
        println(str(xs[1 + k:3]))
TY

mk traps_slice_lo <<'TY'
fn main():
    xs := [1, 2, 3]
    println(str(xs[0 - 1:2]))
TY

mk traps_slice_order <<'TY'
fn main():
    xs := [1, 2, 3]
    println(str(xs[3:2]))
TY

mk traps_slice_hi <<'TY'
fn main():
    xs := [1, 2, 3]
    println(str(xs[2:9]))
TY

mk ffi_edges <<'TY'
struct Big:
    a: bool
    b: int
    c: float

struct Small:
    a: int
    b: int

struct Mix:
    a: int
    b: float

struct Pair:
    a: bool
    b: bool

struct B1:
    a: bool

struct Hfa2:
    x: float
    y: float

extern fn ffi_len(s: string) -> int
extern fn ffi_join(s: string, n: int) -> string
extern fn ffi_get(key: int, err=null) -> Option(string)
extern fn ffi_neg(x: int, err=neg) -> Result(int, int)
extern fn ffi_out(v: int, out=int, err=neg) -> Result(int, int)
extern fn ffi_stat(key: int, out=Big, err=neg) -> Result(Big, int)
extern fn ffi_big(b: Big) -> Big
extern fn ffi_small(s: Small) -> Small
extern fn ffi_mix(m: Mix) -> Mix
extern fn ffi_pair(p: Pair) -> Pair
extern fn ffi_b1(b: B1) -> B1
extern fn ffi_hfa2(h: Hfa2) -> Hfa2
extern fn ffi_flag(b: bool) -> bool
extern fn ffi_half(x: float) -> float
extern fn ffi_void(n: int)
extern fn ffi_nullstr() -> string

fn main():
    println(str(ffi_len("hello")) + " " + ffi_join("ab", 3))
    zs := ffi_nullstr()
    println("[" + zs + "] " + str(len(zs)) + " " + str(zs == "") + " " + str(len(zs[:])))
    match ffi_get(1):
        Some(v): println("some " + v)
        None: println("none")
    match ffi_get(0):
        Some(v): println("some " + v)
        None: println("none")
    match ffi_get(2):
        Some(v): println("empty[" + v + "]")
        None: println("none")
    match ffi_neg(5):
        Ok(v): println("ok " + str(v))
        Err(e): println("err " + str(e))
    match ffi_neg(0 - 3):
        Ok(v): println("ok " + str(v))
        Err(e): println("err " + str(e))
    match ffi_out(7):
        Ok(v): println("out " + str(v))
        Err(e): println("err " + str(e))
    match ffi_stat(2):
        Ok(b2): println(str(b2))
        Err(e): println("err " + str(e))
    match ffi_stat(0):
        Ok(b2): println(str(b2))
        Err(e): println("err " + str(e))
    println(str(ffi_big(Big(true, 9, 2.5))))
    println(str(ffi_small(Small(4, 5))))
    println(str(ffi_mix(Mix(6, 1.25))))
    println(str(ffi_pair(Pair(true, false))))
    println(str(ffi_b1(B1(true))))
    println(str(ffi_hfa2(Hfa2(1.5, 2.5))))
    println(str(ffi_flag(false)) + " " + str(ffi_flag(true)))
    println(str(ffi_half(5.0)))
    ffi_void(3)
    println("done")
TY

mk traps_vec_oob <<'TY'
fn main():
    a: vector[2]f32 = [1.0, 2.0]
    i := 5
    println(str(a[i]))
TY

mk traps_vec_store_oob <<'TY'
fn main():
    a: vector[2]int = [1, 2]
    i := 3
    a[i] = 9
    println(str(a[0]))
TY

mk match_payload_mut <<'TY'
enum Wrap:
    W([int])
    Empty

fn main():
    w := W([1, 2, 3])
    got := 0
    match w:
        W(xs):
            xs[0] = 50
            push(xs, 4)
            got = xs[0] + len(xs)
        Empty:
            got = 0 - 1
    chk := 0
    match w:
        W(ys):
            chk = ys[0] * 100 + len(ys)
        Empty:
            chk = 0 - 1
    println("enum got=" + str(got) + " w-intact=" + str(chk))
    o := Some([7, 8])
    og := 0
    match o:
        Some(zs):
            zs[0] = 99
            og = zs[0]
        None:
            og = 0 - 1
    oc := 0
    match o:
        Some(ws):
            oc = ws[0]
        None:
            oc = 0 - 1
    println("opt og=" + str(og) + " o-intact=" + str(oc))
    r: Result([int], string) = Ok([5, 6])
    rg := 0
    match r:
        Ok(xs):
            xs[0] = 44
            rg = xs[0]
        Err(_):
            rg = 0 - 1
    rc := 0
    match r:
        Ok(ys):
            rc = ys[0]
        Err(_):
            rc = 0 - 1
    println("res rg=" + str(rg) + " r-intact=" + str(rc))
TY

mk copy_semantics <<'TY'
struct Bag:
    xs: [int]
    tag: int

enum Wrap:
    W([int])
    N(([int], int))
    Empty

fn pack(xs: [int]) -> Bag:
    return Bag(xs, 0)

fn idbag(b: Bag) -> Bag:
    return b

fn copy_arg(xs: [int]) -> [int]:
    y := xs
    y[0] = 99
    push(y, 5)
    return y

fn make() -> [int]:
    xs := [1, 2]
    return xs

fn bump(v: inout [int]):
    v[0] += 100

fn swap(a: inout [int], b: inout [int]):
    t := a
    a = b
    b = t

fn main():
    a := [1, 2, 3]
    b := a
    b[0] = 9
    push(b, 4)
    println("arr " + str(a) + " " + str(b))
    z := copy_arg(a)
    println("arg " + str(a) + " " + str(z))
    pk := pack(a)
    pk.xs[0] = 55
    println("pack " + str(a) + " " + str(pk))
    ib := idbag(Bag(a, 1))
    ib.xs[0] = 66
    println("idbag " + str(a) + " " + str(ib))
    bd: bounded[4]int = [1, 2]
    bd2 := bd
    push(bd2, 3)
    bd2[0] = 8
    println("bnd " + str(bd) + " " + str(bd2))
    fx: [3]int = [4, 5, 6]
    fx2 := fx
    fx2[1] = 0
    println("fix " + str(fx) + " " + str(fx2))
    na := [[1, 2], [3]]
    nb := na
    nb[0][0] = 9
    push(nb[1], 4)
    println("nested " + str(na) + " " + str(nb))
    bag := Bag([1, 2], 7)
    bag2 := bag
    bag2.xs[0] = 5
    println("bag " + str(bag) + " " + str(bag2))
    ta := [1, 2]
    t1 := (ta, 3)
    ta[0] = 77
    println("tup " + str(t1) + " " + str(ta))
    w := W([10, 20])
    w2 := w
    got := 0
    match w:
        W(xs):
            xs[0] = 50
            push(xs, 30)
            got = xs[0] + len(xs)
        N(_): got = 0
        Empty: got = 0
    chk := 0
    match w2:
        W(ys): chk = ys[0] * 100 + len(ys)
        N(_): chk = 0
        Empty: chk = 0
    println("wrap got=" + str(got) + " intact=" + str(chk))
    n := N(([4, 5], 6))
    nn := n
    got2 := 0
    match n:
        W(xs):
            xs[0] = 7
            got2 = xs[0]
        N(p):
            q := p.0
            q[0] = 12
            got2 = q[0] * 10 + p.1
        Empty: got2 = 0
    chk2 := 0
    match nn:
        W(_): chk2 = 0
        N(r): chk2 = r.0[0] * 10 + r.1
        Empty: chk2 = 0
    println("nest got=" + str(got2) + " intact=" + str(chk2))
    o := Some([7, 8])
    og := 0
    match o:
        Some(zs):
            zs[0] = 99
            og = zs[0]
        None: og = -1
    oc := 0
    match o:
        Some(ws): oc = ws[0]
        None: oc = -1
    println("opt og=" + str(og) + " o-intact=" + str(oc))
    r := make()
    r2 := r
    r2[0] = 8
    println("ret " + str(r) + " " + str(r2))
    bump(&a)
    println("inout " + str(a))
    c := a
    bump(&c)
    println("inoutcopy " + str(a) + " " + str(c))
    x := [1, 2]
    y := [3, 4]
    swap(&x, &y)
    println("swap " + str(x) + " " + str(y))
    sl := na[0:2]
    sl[0][0] = 123
    println("slice " + str(na) + " " + str(sl))
TY

mk closure_capture_copy <<'TY'
struct Bag:
    xs: [int]
    tag: int

fn main():
    cap := [1, 2]
    cl := fn() -> int: cap[0] + len(cap)
    cap[0] = 9
    push(cap, 3)
    println("cap " + str(cl()))
    cbag := Bag([4, 5], 1)
    cb := fn() -> int: cbag.xs[0] + cbag.tag
    cbag.xs[0] = 8
    println("capbag " + str(cb()))
    cn := [[1], [2, 3]]
    cnl := fn() -> int: cn[0][0] + len(cn[1])
    cn[0][0] = 7
    push(cn[1], 9)
    println("capnest " + str(cnl()))
    cfix: [2]int = [1, 2]
    cfixf := fn() -> int: cfix[0] + cfix[1]
    cfix[0] = 8
    println("capfix " + str(cfixf()))
    cbd: bounded[3]int = [5, 6]
    cbdf := fn() -> int: cbd[0] + len(cbd)
    cbd[0] = 8
    push(cbd, 7)
    println("capbnd " + str(cbdf()))
    ca := [1, 2]
    ct := (ca, 3)
    ctf := fn() -> int: ct.0[0] + len(ct.0)
    ca[0] = 9
    push(ca, 5)
    println("captup " + str(ctf()))
TY

mk soa_basic <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    println("len0=" + str(len(ps)))
    i := 0
    for i < 4:
        push(ps, P(i, i * 10))
        i += 1
    println("len=" + str(len(ps)))
    ps[2].x = 99
    ps[2].y = ps[2].y + 1
    g := ps[3]
    ps[1] = g
    ps[0] = ps[2]
    println("a=" + str(ps[0].x) + "," + str(ps[0].y))
    println("b=" + str(ps[1].x) + "," + str(ps[1].y))
    println("c=" + str(ps[2].x) + "," + str(ps[2].y))
    p := pop(ps)
    println("pop=" + str(p.x) + "," + str(p.y) + " len=" + str(len(ps)))
    q := soa []P
    push(q, P(99, 41))
    push(q, P(3, 30))
    println("eq=" + str(ps == q) + " ne=" + str(ps != q))
    for e in ps:
        println(str(e.x) + ":" + str(e.y))
TY

mk soa_heap <<'TY'
struct E:
    xs: [int]
    tag: string

fn main():
    ps := soa []E
    push(ps, E([1, 2], "a"))
    push(ps, E([3, 4], "b"))
    ps[1] = E([5, 6], "c")
    g := ps[0]
    ps[2] = g
    push(ps, g)
    g.xs[0] = 70
    ps[1].xs[0] = 80
    println(str(ps[0].xs[0]) + " " + str(ps[2].xs[0]) + " " + str(ps[3].xs[0]))
    println(ps[1].tag + " " + ps[2].tag + " " + ps[3].tag)
    src := E([9], "s")
    push(ps, src)
    src.xs[0] = 91
    src.tag = "t"
    println(str(ps[4].xs[0]) + " " + ps[4].tag)
    r := ps
    r[0].tag = "r"
    println(ps[0].tag + " " + r[0].tag)
    sl := ps[0:2]
    sl[0].xs[1] = 500
    println(str(ps[0].xs[1]) + " " + str(sl[0].xs[1]) + " " + str(sl == ps[0:2]))
TY

mk soa_nested <<'TY'
struct Box($T):
    v: T

struct P:
    x: int
    y: int

struct Bag:
    items: soa [P]
    label: int

fn count(s: soa [Box($T)]) -> int:
    return len(s)

fn first(s: soa [Box($T)]) -> T:
    return s[0].v

fn fill() -> soa [Box(string)]:
    out: soa [Box(string)] = soa []Box(string)
    push(out, Box("s" + str(1)))
    push(out, Box("s" + str(2)))
    return out

fn make_soa(n: int) -> soa [P]:
    r := soa []P
    i := 0
    for i < n:
        push(r, P(i, i * 2))
        i += 1
    return r

fn bump(ps: inout soa [P]):
    push(ps, P(7, 8))

fn main():
    ints: soa [Box(int)] = soa []Box(int)
    push(ints, Box(7))
    push(ints, Box(8))
    println(str(count(ints)) + " " + str(first(ints)))
    strs := fill()
    println(str(count(strs)) + " " + first(strs))
    bag := Bag(make_soa(3), 5)
    b2 := bag
    b2.items[1].x = 42
    println(str(bag.items[1].x) + " " + str(b2.items[1].x) + " " + str(bag.label))
    l := make_soa(2)
    bump(&l)
    println(str(len(l)) + " " + str(l[2].x))
    cap := make_soa(2)
    f := fn() -> int: len(cap) + cap[1].x
    cap[0].x = 9
    println(str(f()))
TY

mk soa_slice <<'TY'
struct P:
    x: int
    y: string

fn main():
    ps := soa []P
    i := 0
    for i < 5:
        push(ps, P(i, "v" + str(i)))
        i += 1
    a := ps[1:4]
    b := ps[:2]
    c := ps[3:]
    d := ps[2:2]
    e := ps[0:5]
    println(str(len(a)) + " " + a[0].y + " " + a[2].y)
    println(str(len(b)) + " " + str(b[1].x) + " " + str(len(c)) + " " + str(c[1].x) + " " + str(len(d)))
    d2 := ps[2:2]
    println(str(a == ps[1:4]) + " " + str(e == ps) + " " + str(d == d2))
    a[0].x = 77
    a[0].y = "z"
    println(str(ps[1].x) + " " + ps[1].y + " " + str(a[0].x) + " " + a[0].y)
TY

mk soa_traps_index <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    push(ps, P(1, 2))
    println(str(len(ps)))
    println(str(ps[3].x))
TY

mk soa_traps_gather <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    push(ps, P(1, 2))
    q := ps[2]
    println(str(q.x))
TY

mk soa_traps_slice <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    push(ps, P(1, 2))
    print(str(len(ps[0:5])))
TY

mk soa_traps_set <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    ps[0] = P(1, 2)
    println(str(len(ps)))
TY

mk soa_traps_pop <<'TY'
struct P:
    x: int
    y: int

fn main():
    ps := soa []P
    p := pop(ps)
    println(str(p.x))
TY

mk map_basic <<'TY'
fn sumvals(m: [string: int]) -> int:
    ks := keys(m)
    t := 0
    for i := 0; i < len(ks); i += 1:
        t += m.get(ks[i], 0)
    return t

fn bump(m: inout [string: int], k: string):
    m[k] = m.get(k, 0) + 1

fn drop(m: inout [string: int], k: string):
    delete m[k]

fn yn(b: bool) -> string:
    if b:
        return "T"
    return "F"

struct P:
    x: int
    y: int

fn main():
    m := ["a": 1, "b": 2]
    println("get=" + str(m.get("a", 0)) + " miss=" + str(m.get("z", -1)) + " idx=" + str(m["b"]) + " imiss=" + str(m["z"]))
    println("len=" + str(len(m)) + " has=" + yn("a" in m) + str("z" in m))
    m["c"] = 3
    m["a"] = 9
    println(str(m))
    for k in keys(m):
        print(k + ":" + str(m[k]) + " ")
    println("")
    delete m["b"]
    m["b"] = 20
    for k in keys(m):
        print(k + ",")
    println("")
    snapshot := m
    m["a"] = 100
    delete snapshot["c"]
    println(str(snapshot.get("a", -1)) + " " + str(m.get("a", -1)) + " " + str(len(snapshot)) + " " + str(len(m)))
    e := []string: int
    println("empty=" + str(len(e)) + " " + str(len(keys(e))) + " " + str(e) + " " + yn(e == []string: int))
    bump(&m, "z")
    bump(&m, "z")
    delete m["c"]
    drop(&m, "a")
    println(str(sumvals(m)) + " len=" + str(len(m)) + " hasA=" + yn("a" in m))
    a := ["x": 1, "y": 2]
    b := ["y": 2, "x": 1]
    c := ["x": 1, "y": 3]
    println("eq=" + yn(a == b) + yn(a != b) + yn(a == c))
    p := ["p": P(1, 2), "q": P(3, 4)]
    println(str(p) + " " + str(p.get("p", P(0, 0)).x) + " " + str(p["missing"].x))
TY

mk map_int <<'TY'
fn mk() -> [int: int]:
    m := [7: 70, 3: 30]
    return m

fn main():
    m := [10: 1, 3: 2]
    m[0] = 9
    m[3] = 5
    println(str(len(m)) + " " + str(m) + " " + str(0 in m) + str(9 in m))
    delete m[10]
    m[10] = 8
    for k in keys(m):
        print(str(k) + ",")
    println("")
    n := m
    n[3] = 50
    println(str(m.get(3, -1)) + " " + str(n.get(3, -1)))
    im := [1: "one", 2: "two"]
    println(im.get(1, "?") + " " + im.get(2, "?") + " " + im.get(9, "none"))
    fm := [1: 1.5, 2: 2.5]
    println(str(fm.get(1, 0.0)) + " " + str(fm.get(9, -1.0)))
    nested := []int: [int: int]
    nested[1][5] = 50
    nested[1][6] = 60
    nested[2][9] = 90
    delete nested[1][5]
    println(str(len(nested)) + " " + str(len(nested[1])) + " " + str(nested[1][6]) + " " + str(5 in nested[1]))
    arr := [][int: int]
    push(arr, []int: int)
    push(arr, []int: int)
    arr[0][1] = 10
    arr[0][2] = 20
    arr[1][3] = 30
    delete arr[0][1]
    arr[0][5] = 50
    println(str(arr[0][2]) + " " + str(arr[0][5]) + " " + str(len(arr[1])) + " " + str(arr))
    valarr := []int: [int]
    push(valarr[1], 7)
    push(valarr[1], 8)
    valarr[1][0] = 9
    println(str(valarr.get(1, []int)) + " " + str(len(valarr.get(2, []int))))
    sv := []string: string
    sv["g"] = "greet"
    println(sv.get("g", "?") + " " + str(sv))
    ks := mk()
    println(str(ks) + " " + str(len(keys(ks))))
TY

mk map_closure_edges <<'TY'
fn echo(m: [string: int]) -> [string: int]:
    d := m
    d["x"] = 5
    return d

fn make() -> fn(int) -> int:
    m := []int: int
    m[10] = 1
    m[20] = 2
    return fn(k: int) -> int: m.get(k, 0)

fn main():
    base := ["a": 1]
    got := echo(base)
    println(str(base) + " " + str(got))
    f := make()
    println(str(f(10)) + " " + str(f(20)) + " " + str(f(30)))
    m := []string: int
    m["a"] = 1
    cl := fn(k: string) -> int: m.get(k, 0)
    m["a"] = 9
    m["b"] = 2
    println(str(cl("a")) + " " + str(cl("b")))
    n := []int: int
    n[1] = 10
    xs := [n]
    ys := xs
    xs[0][1] = 99
    println(str(ys[0][1]) + " " + str(xs[0][1]))
    b := []string: fn(float) -> float
    b["double"] = fn(x: float) -> float: x * 2.0
    basef := 100.0
    b["add"] = fn(x: float) -> float: x + basef
    println(str(b["double"](3.0)) + " " + str(b["add"](1.0)))
TY

mk map_value_enum <<'TY'
enum Box:
    Empty
    Has([string: int])

fn main():
    b: Box = Has(["a": 1, "b": 2])
    e: Box = Empty
    println(str(b))
    println(str(e))
    println(str(b == Has(["b": 2, "a": 1])))
TY

mk map_soa_field <<'TY'
struct Row:
    m: [string: int]
    tag: string

fn main():
    xs := soa []Row
    r := Row([]string: int, "a")
    push(xs, r)
    xs[0].m["k"] = 7
    xs[0].m["j"] = 8
    println(xs[0].tag + ":" + str(xs[0].m.get("k", -1)) + "," + str(len(xs[0].m)) + "," + str(xs[0].m))
    q := xs[0]
    println(str(q.m.get("j", -1)))
TY

mk map_null_fn <<'TY'
fn main():
    m := []string: fn(int) -> int
    f := m["missing"]
    println(str(f(1)))
TY

mk map_int_hash <<'TY'
fn main():
    m := []int: int
    for i := 0; i < 200; i += 1:
        m[i * 64] = i
    m[64 * 10] = 999
    delete m[0]
    delete m[64 * 199]
    m[0] = -5
    delete m[64 * 100]
    delete m[64 * 100]
    println(str(len(m)) + " " + str(m.get(64 * 10, -1)) + " " + str(m.get(0, -99)) + " " + str(m.get(64 * 101, -7)))
    s := 0
    for k in keys(m):
        s = (s * 31 + k + m[k]) % 1000000007
    println(str(s) + " " + str(len(keys(m))))
    n := []int: int
    n[0 - 1] = 5
    n[0 - 9223372036854775807] = 6
    n[9223372036854775806] = 7
    n[0] = 8
    n[1] = 9
    delete n[0]
    println(str(n.get(-1, 0)) + " " + str(n.get(0 - 9223372036854775807, 0)) + " " + str(n.get(1, 0)) + " " + str(0 in n) + " " + str(n))
    a := [1: 10, 2: 20]
    b := a
    b[3] = 30
    b[1] = 11
    delete a[2]
    println(str(a) + " | " + str(b) + " " + str(a == b) + " " + str(len(a)) + " " + str(len(b)))
    v := []int: [int]
    push(v[5], 1)
    push(v[5], 2)
    w := v
    push(w[5], 3)
    w[5][0] = 9
    println(str(v.get(5, []int)) + " " + str(w.get(5, []int)))
    lit := [1: 1, 2: 2, 3: 3, 4: 4, 5: 5]
    for i := 6; i < 40; i += 1:
        lit[i] = i * 2
    delete lit[20]
    lit[20] = -20
    println(str(len(lit)) + " " + str(lit.get(20, 0)) + " " + str(lit.get(4, 0)))
TY

mk enum_payload_place <<'TY'
enum Tok:
    Num(int)
    Pair(int, int)
    Nil

struct Box:
    t: Tok
    tags: [Tok]

fn describe(t: Tok) -> int:
    match t:
        Num(k):
            k = k + 1
            return k
        Pair(a, b): return a * 100 + b
        Nil: return -1

fn main():
    b := Box(Num(4), [Pair(1, 2), Num(7), Nil])
    match b.t:
        Num(k): println("fnum " + str(k))
        Pair(a, b2): println("fpair " + str(a) + " " + str(b2))
        Nil: println("fnone")
    match b.tags[0]:
        Pair(a, c): println("in " + str(a + c))
        _: println("other")
    match b.tags[1]:
        Num(k): println("in2 " + str(k))
        _: println("other")
    match b.tags[2]:
        Nil: println("in3 none")
        _: println("other")
    println(str(describe(Num(9))) + " " + str(describe(Pair(3, 4))) + " " + str(describe(Nil)))
    t := Num(5)
    u := t
    match u:
        Num(k):
            k = k * 2
            println(str(k))
        _: pass
    match t:
        Num(k): println("orig " + str(k))
        _: pass
    tt := (Num(11), 2)
    match tt.0:
        Num(k): println("tup " + str(k))
        _: pass
TY

mk string_bytes_nul <<'TY'
fn main():
    s := "a" + "b" + "c"
    t := s
    u := t[1:2]
    println(s + "|" + t + "|" + u + "|" + str(len(s)) + str(len(u)))
    e := ""
    println("[" + e + "]" + str(len(e)) + " " + str(e == ""))
    n := "x" + chr(0) + "y"
    println(str(len(n)) + " " + str(n[1] == 0) + " " + n[0:1] + n[2:3] + str(n == "x"))
    z := "héllo→"
    println(str(len(z)) + " " + z[1:3] + " " + str(z[0] == 104))
    b := to_bytes("a" + chr(0) + "z")
    println(str(len(b)) + " " + str(b[1]) + " " + str(to_str(b) == n))
    cat := ""
    for i := 0; i < 5; i += 1:
        cat = cat + str(i) + ":" + z[i:i + 1]
    println(cat)
    p := "prefix" + str(123)
    q := p
    r := p[0:6]
    println(p + "/" + q + "/" + r)
    println(str("a" < "ab") + str("ab" == "a" + "b") + str("b" > "aa") + str("" < "a"))
TY

mk conc_chan <<'TY'
fn main():
    ch := channel(int, 2)
    send(ch, 10)
    send(ch, 20)
    close(ch)
    for true:
        match recv(ch):
            Some(v): println("v=" + str(v))
            None: break
    match recv(ch):
        Some(v): println("unexpected")
        None: println("drained")
    s := channel(string, 1)
    send(s, "alpha")
    match recv(s):
        Some(t): println(t + "!")
        None: println("none")
    close(s)
    match recv(s):
        Some(t): println("bad")
        None: println("none2")
    a := channel([int], 2)
    xs := [1, 2]
    send(a, xs)
    push(xs, 3)
    match recv(a):
        Some(ys):
            println(str(len(ys)) + ":" + str(ys[0]) + str(ys[1]))
            push(ys, 99)
        None: println("bad")
    close(a)
    match recv(a):
        Some(z): println("bad2")
        None: println("empty")
TY

mk conc_stream <<'TY'
fn producer(ch: Channel(string), n: int) -> int:
    for i := 0; i < n; i += 1:
        send(ch, "item-" + str(i))
    close(ch)
    return n

fn drain(ch: Channel(string)) -> int:
    count := 0
    total := 0
    for true:
        match recv(ch):
            Some(s):
                count += 1
                total += len(s)
            None:
                return count * 1000 + total
    return 0

fn main():
    ch := channel(string, 3)
    p := spawn producer(ch, 40)
    c := spawn drain(ch)
    np := wait(p)
    res := wait(c)
    println(str(np) + " " + str(res))

    one := channel(int, 1)
    t := spawn pump(one)
    s := 0
    for true:
        match recv(one):
            Some(v): s += v
            None: break
    println(str(s) + " " + str(wait(t)))

fn pump(ch: Channel(int)) -> int:
    for i := 0; i < 50; i += 1:
        send(ch, i * i)
    close(ch)
    return 50
TY

mk conc_spawn <<'TY'
struct Box:
    n: int
    s: string
    xs: [int]

fn fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

fn shout(s: string, n: int) -> string:
    acc := ""
    for i := 0; i < n; i += 1:
        acc = acc + s
    return acc

fn sum(xs: [int]) -> int:
    t := 0
    for i := 0; i < len(xs); i += 1:
        t = t + xs[i]
    return t

fn label(n: int) -> string:
    return "L" + str(n)

fn make_box(n: int) -> Box:
    xs := []int
    for i := 0; i < n; i += 1:
        push(xs, i * 2)
    return Box(n, "box-" + str(n), xs)

fn hold(ch: Channel(int)) -> int:
    send(ch, 41 + 1)
    return 1

fn main():
    t1 := spawn fib(20)
    t2 := spawn shout("ab", 3)
    xs := [1, 2, 3, 4]
    t3 := spawn sum(xs)
    push(xs, 100)
    a := wait(t1)
    s := wait(t2)
    b := wait(t3)
    println(str(a) + " " + s + " " + str(b) + " " + str(sum(xs)))
    println(str(wait(spawn fib(10))))
    t4 := spawn make_box(5)
    bx := wait(t4)
    push(bx.xs, 99)
    println(str(bx.n) + " " + bx.s + " " + str(len(bx.xs)) + " " + str(bx.xs[5]))
    println(wait(spawn label(7)))
    u1 := spawn fib(8)
    u2 := spawn fib(9)
    println(str(wait(u2)) + " " + str(wait(u1)))
    ch := channel(int, 1)
    if true:
        _t := spawn hold(ch)
    match recv(ch):
        Some(v): println("implicit=" + str(v))
        None: println("implicit=none")
TY

mk conc_select <<'TY'
fn feed(ch: Channel(int), n: int) -> int:
    for i := 0; i < n; i += 1:
        send(ch, i + 1)
    close(ch)
    return n

fn main():
    a := channel(int, 4)
    b := channel(int, 4)
    send(a, 1)
    send(a, 2)
    send(b, 10)
    close(a)
    close(b)
    sa := 0
    sb := 0
    got := 0
    for true:
        select:
            recv(a, x):
                sa += x
                got += 1
            recv(b, y):
                sb += y
                got += 1
            closed:
                break
    println(str(sa) + " " + str(sb) + " " + str(got))

    empty := channel(int, 1)
    hits := 0
    select:
        recv(empty, z):
            hits = 0 - 1
        default:
            hits = 7
    println(str(hits))
    close(empty)

    cd := channel(int, 1)
    close(cd)
    arm := 0
    select:
        recv(cd, q):
            arm = 1
        default:
            arm = 2
        closed:
            arm = 3
    println(str(arm))

    cd2 := channel(int, 1)
    close(cd2)
    println("before")
    select:
        recv(cd2, z):
            println("no")
    println("after")

    jobs := channel(int, 8)
    t := spawn feed(jobs, 20)
    total := 0
    for true:
        select:
            recv(jobs, v):
                total = total + v
            closed:
                break
    println(str(total) + " " + str(wait(t)))

    sc := channel(string, 1)
    send(sc, "hi" + "!")
    close(sc)
    select:
        recv(sc, s):
            println(s)
        closed:
            println("closed")
TY

mk conc_parfor <<'TY'
fn score(n: int) -> int:
    return n * n

fn main():
    total := 0
    parallel for i in 0..<1000:
        total += score(i)
    println(str(total))
    s := 0
    p := 1
    parallel for i in 0..<10:
        s = s + (i + 1)
        if i + 1 < 6:
            p = p * (i + 1)
    println(str(s) + " " + str(p))
    xs := [3, 1, 4, 1, 5, 9, 2, 6]
    sum := 0
    parallel for x in xs:
        sum += x * 10
    println(str(sum))
    word := "abcde"
    bsum := 0
    parallel for b in word:
        bsum += b
    println(str(bsum))
    w := 0
    parallel(3) for i in 0..<12:
        w += i
    println(str(w))
    n := 8
    wn := 0
    parallel(n) for i in 0..<(n * 2):
        wn += i
    println(str(wn))
    outer := 0
    parallel for i in 0..<4:
        inner := 0
        parallel for j in 0..<4:
            inner += 1
        outer += inner
    println(str(outer))
    cxs := []int
    for k := 0; k < 64; k += 1:
        push(cxs, k)
    hits := 0
    parallel for i in 0..<64:
        cys := cxs
        cys[i] = 99
        hits += cys[i] - cxs[i]
    same := 0
    for k := 0; k < 64; k += 1:
        if cxs[k] == k:
            same += 1
    println(str(hits) + " " + str(same))
    f := fn(x: int) -> int: x * 2
    tot := 0
    parallel for i in 0..<100:
        tot += f(i)
    println(str(tot))
TY

mk conc_parfor_live <<'TY'
fn main():
    ch := channel(int, 1)
    got := 0
    parallel(2) for i in 0..<2:
        if i == 0:
            match recv(ch):
                Some(v): got += v
                None: pass
        else:
            send(ch, 44)
    println(str(got))
    f := 0.0
    parallel(2) for i in 0..<4:
        f = f + 1.5
    println(str(to_int(f)))
TY

mk conc_parfor_chan <<'TY'
fn produce(ch: Channel(int), n: int) -> int:
    for i := 0; i < n; i += 1:
        send(ch, i)
    close(ch)
    return n

fn main():
    jobs := channel(int, 8)
    pr := spawn produce(jobs, 100)
    sum := 0
    parallel for x in jobs:
        sum = sum + x
    np := wait(pr)
    println(str(sum) + " " + str(np))

    ch := channel(int, 8)
    send(ch, 1)
    send(ch, 2)
    send(ch, 3)
    send(ch, 4)
    send(ch, 5)
    close(ch)
    s := 0
    p := 1
    parallel for x in ch:
        s = s + x
        if x < 4:
            p = p * x
    print(str(s))
    print(str(p))
TY

mk conc_parfor_chan_multi <<'TY'
fn main():
    ch := channel(int, 8)
    send(ch, 1)
    send(ch, 2)
    send(ch, 3)
    send(ch, 4)
    send(ch, 5)
    close(ch)
    s := 0
    p := 1
    parallel for x in ch:
        s = s + x
        if x < 4:
            p = p * x
    print(str(s))
    print(str(p))
TY

mk conc_parfor_chan_bad_width <<'TY'
fn width() -> int:
    return 0
fn main():
    ch := channel(int, 4)
    send(ch, 1)
    close(ch)
    s := 0
    w := width()
    parallel(w) for x in ch:
        s = s + x
    println(str(s))
TY

mk conc_parfor_chan_out <<'TY'
fn main():
    ch := channel(int, 32)
    for i := 0; i < 20; i += 1:
        send(ch, i)
    close(ch)
    out := channel(int, 32)
    parallel for x in ch:
        if x % 2 == 0:
            send(out, x * 2)
        else:
            send(out, x + 100)
    close(out)
    total := 0
    for true:
        match recv(out):
            Some(v): total += v
            None: break
    println(str(total))
TY

mk conc_chan_zero <<'TY'
fn main():
    ch := channel(int, 0)
    send(ch, 1)
TY

mk conc_chan_send_closed <<'TY'
fn main():
    ch := channel(int, 2)
    close(ch)
    send(ch, 1)
    println("unreachable")
TY

mk conc_chan_close_twice <<'TY'
fn main():
    ch := channel(int, 2)
    close(ch)
    close(ch)
TY

mk conc_double_wait <<'TY'
fn f(n: int) -> int:
    return n
fn main():
    t := spawn f(7)
    print(str(wait(t)))
    print(str(wait(t)))
TY

mk conc_parfor_bad_width <<'TY'
fn width() -> int:
    return 0
fn main():
    w := width()
    parallel(w) for i in 0..<8:
        println(str(i))
TY

mk conc_parfor_bad_width65 <<'TY'
fn width() -> int:
    return 65
fn main():
    w := width()
    parallel(w) for i in 0..<8:
        println(str(i))
TY

mk str_escapes <<'TY'
fn main():
    print("a\nb\tc\r\\ \" \u{e9}\n")
    r := `raw\nline`
    println(r + " " + str(len(r)))
    println(f"{{{str(2)}}} " + "\u{41}")
    println(str(to_int('a' + 300)) + " " + str(to_int('a' - 100)))
TY

mk array_ops <<'TY'
fn main():
    a := [1, 2, 3]
    b := [4, 5, 6]
    println(str(a + b) + " " + str(a * b) + " " + str(10 - a) + " " + str(a / 2) + " " + str(7 % a))
    u := []u8
    push(u, to_u8(200))
    push(u, to_u8(100))
    println(str(u + to_u8(100)) + " " + str(to_u8(100) - u) + " " + str(u * 3))
    s := []i8
    push(s, to_i8(100))
    push(s, to_i8(-9))
    println(str(s + to_i8(100)) + " " + str(s % to_i8(7)))
    cs := ['a', 'b']
    println(str(cs + '\t') + " " + str('z' - ['\t', '\n']))
    f := [1.5, 2.5]
    g := [2.0, 4.0]
    println(str(f * g) + " " + str(2 - f) + " " + str(f / 2))
    p: [3]int = [10, 20, 30]
    q := p * 2
    p[0] = 77
    println(str(q[0]) + " " + str(q[1]) + " " + str(p[0]))
    c := a * b
    a[0] = 99
    println(str(c) + " " + str(a))
    println(str(len([]int * 5)) + " " + str([]int + []int))
TY

mk traps_aw_len <<'TY'
fn main():
    a := [1, 2]
    b := [1, 2, 3]
    println(str(a + b))
TY

mk place_order <<'TY'
fn grow(a: inout [int], i: inout int) -> int:
    push(a, 0)
    i = 1
    return 9

fn growm(m: inout [string: int], v: int) -> int:
    for i := 0; i < 20; i += 1:
        m["k" + str(i)] = i
    return v

fn main():
    xs := [1, 2, 3]
    i := 0
    xs[i] = grow(&xs, &i)
    println(str(xs[0]) + "," + str(xs[1]) + " i=" + str(i) + " len=" + str(len(xs)))
    m: [string: int] = ["x": 1]
    m["x"] = growm(&m, 7)
    println(str(m["x"]) + " " + str(len(m)))
    n: [string: int] = ["x": 1]
    n["x"] += growm(&n, 4)
    println(str(n["x"]) + " " + str(len(n)))
TY

mk builtins_ext <<'TY'
struct Box__int:
    other: int

struct Box($T):
    value: T

fn main():
    println(str(pow(2.0, 10.0)) + " " + str(floor(-2.1)) + " " + str(fabs(0.0 - 3.5)) + " " + str(sqrt(16.0)))
    s := "alpha,beta,,gamma"
    parts := split(s, ",")
    println(str(len(parts)) + " " + parts[0] + " " + parts[3])
    println(str(find(s, "beta")) + " " + substr(s, 6, 10) + " " + str(find(s, "zz")))
    println(str("a,b".split(",").len()))
    m := []int: int
    reserve(m, 100)
    m[1] = 5
    reserve(m, 200)
    m[2] = 6
    println(str(len(m)) + " " + str(m.get(2, -1)))
    b := Box(7)
    n := Box__int(2)
    println(str(b) + " / " + str(n))
    println(str(args().len()))
    println(str(getenv("NO_SUCH_TYCHO_ENV_XYZ")))
    println(str(clock() > 0))
    if false:
        die("never")
        exit(3)
TY

mk map_composite_keys <<'TY'
enum Col:
    Red
    Blue

struct Pt:
    x: int
    y: int

struct Named:
    name: string
    p: Pt

fn main():
    m := []Pt: int
    m[Pt(1, 2)] = 10
    m[Pt(1, 2)] += 5
    m[Pt(3, 4)] = 20
    println(str(len(m)) + " " + str(m.get(Pt(1, 2), -1)) + " " + str(Pt(3, 4) in m))
    ks := keys(m)
    println(str(ks[0]) + " " + str(ks[1]) + " " + str(m))
    delete m[Pt(1, 2)]
    println(str(len(m)) + " " + str(not (Pt(1, 2) in m)) + " " + str(m[Pt(3, 4)]))

    em := []Col: string
    em[Red] = "r"
    em[Blue] = "b"
    em[Red] = "r2"
    println(str(len(em)) + " " + em.get(Blue, "?") + " " + str(keys(em)[0]) + " " + str(em))

    tm := [](int, string): int
    tm[(1, "a")] = 7
    tm[(1, "b")] = 8
    tm[(1, "a")] += 1
    println(str(tm.get((1, "a"), 0)) + " " + str(tm.get((1, "b"), 0)) + " " + str((1, "b") in tm))

    am := [][int]: int
    am[[1, 2]] = 1
    am[[2, 1]] = 2
    am[[1, 2]] = am[[1, 2]] + 10
    println(str(len(am)) + " " + str(am[[1, 2]]) + " " + str(am[[2, 1]]))

    fm := [][2]int: string
    k: [2]int = [3, 4]
    fm[k] = "x"
    println(str(len(fm)) + " " + str(fm[k]))

    v1: vector[4]float = [1.0, 2.0, 3.0, 4.0]
    v2: vector[4]float = [4.0, 3.0, 2.0, 1.0]
    vm := []vector[4]float: int
    vm[v1] = 1
    vm[v2] = 2
    println(str(len(vm)) + " " + str(vm[v1]) + " " + str(vm[v2]))

    nm := []Named: int
    n := Named("alice", Pt(1, 2))
    nm[n] = 3
    n.name = "bob"
    n.p.x = 9
    println(str(nm.get(Named("alice", Pt(1, 2)), -1)) + " " + str(keys(nm)[0].name))

    a := []Pt: int
    a[Pt(1, 2)] = 4
    b := []Pt: int
    b[Pt(1, 2)] = 4
    print(str(a == b))
    c := a
    c[Pt(3, 4)] = 5
    println(" " + str(len(a)) + " " + str(len(c)))

    rm := []Pt: int
    reserve(rm, 8)
    rm[Pt(7, 8)] = 9
    println(str(len(rm)) + " " + str(rm[Pt(7, 8)]))
TY

mk hash_builtin <<'TY'
enum Col:
    Red
    Green

struct Pt:
    x: int
    y: int

struct Mix:
    f: float
    b: bool
    s: string
    a: [int]

packed struct PK:
    x: i32
    y: f32

fn main():
    println(str(hash(0)) + " " + str(hash(1)) + " " + str(hash(-7)) + " " + str(hash(4000000000)))
    println(str(hash("abc")) + " " + str(hash("")))
    println(str(hash(Red)) + " " + str(hash(Green)))
    println(str(hash(Pt(1, 2))) + " " + str(hash(Pt(1, 3))))
    println(str(hash((1, "x"))) + " " + str(hash((2, 2))))
    println(str(hash([1, 2, 3])) + " " + str(hash([3, 2, 1])))
    println(str(hash(["a", "b"])) + " " + str(hash([1.5, 2.5])))
    println(str(hash([Pt(1, 2), Pt(3, 4)])))
    println(str(hash(Mix(0.0, true, "k", [1, 2]))) + " " + str(hash(Mix(-0.0, true, "k", [1, 2]))))
    v: vector[4]float = [1.0, 2.0, 3.0, 4.0]
    println(str(hash(v)))
    k: [2]int = [7, 8]
    println(str(hash(k)))
    q := []int
    println(str(hash(q)))
TY

mk packed_bytes <<'TY'
packed struct Head:
    tag: u8
    n: u32
    on: bool

packed struct Rec:
    id: u8
    c: vector[4]f32
    d: vector[2]float
    xs: [3]i16

packed struct Frame:
    magic: u32
    h: Head
    r: Rec

fn main():
    h := Head(to_u8(200), to_u32(83886080), true)
    b := to_bytes(h)
    println(str(len(b)) + " " + str(size_of$(Head)) + " " + str(b[0]) + " " + str(b[1]) + " " + str(b[4]))
    h2 := from_bytes$(Head)(b)
    println(str(h2.tag) + " " + str(h2.n) + " " + str(h2.on) + " " + str(h == h2))

    xs := []Head
    push(xs, h)
    push(xs, Head(to_u8(1), to_u32(0), false))
    ab := to_bytes(xs)
    ys := from_bytes$([Head])(ab)
    println(str(len(ys)) + " " + str(ys == xs) + " " + str(ys[1].tag))
    e := to_bytes([]Head)
    zs := from_bytes$([Head])(to_bytes(""))
    println(str(len(e)) + " " + str(len(zs)))

    ids: [u32] = [to_u32(16909060), to_u32(4294967295)]
    ib := to_bytes(ids)
    println(str(len(ib)) + " " + str(ib[0]) + " " + str(ib[3]) + " " + str(from_bytes$([u32])(ib)))
    bits: [f32] = [to_f32(1.5), to_f32(-2.25)]
    bb := to_bytes(bits)
    println(str(len(bb)) + " " + str(from_bytes$([f32])(bb)))
    fs: [float] = [0.5, -0.25]
    fb := to_bytes(fs)
    println(str(len(fb)) + " " + str(from_bytes$([float])(fb)))

    r := Rec(to_u8(7), [1.0, 2.0, 3.0, 4.0], [5.0, 6.0], [to_i16(-1), to_i16(2), to_i16(-3)])
    rb := to_bytes(r)
    r2 := from_bytes$(Rec)(rb)
    println(str(size_of$(Rec)) + " " + str(len(rb)) + " " + str(r == r2))
    f := Frame(to_u32(1234), h, r)
    f2 := from_bytes$(Frame)(to_bytes(f))
    println(str(size_of$(Frame)) + " " + str(f == f2) + " " + str(f2.r.xs[0]) + " " + str(f2.r.c))

    a := [7]
    push(a, to_bytes([65, 255]))
    println(str(a))
    pi := []int
    for i := 0; i < 20; i += 1:
        push(pi, to_bytes("xyz"))
    println(str(len(pi)) + " " + str(pi[59]))
    u := []u8
    push(u, to_bytes("AB"))
    push(u, to_u8(0))
    push(u, to_bytes("CD"))
    println(str(len(u)) + " " + str(u[0]) + " " + str(u[4]) + " " + str(len(to_bytes(u))))
    push(u, to_bytes([]u8))
    println(str(len(u)))
TY

mk traps_from_bytes_len <<'TY'
packed struct P:
    a: i32
    b: i32
fn main():
    b := to_bytes("abc")
    p := from_bytes$(P)(b)
    println(str(p.a))
TY

mk traps_from_bytes_arr_len <<'TY'
packed struct P:
    a: i32
    b: i32
fn main():
    b := to_bytes("abcdefg")
    xs := from_bytes$([P])(b)
    println(str(len(xs)))
TY

mk float_hooks <<'TY'
extern fn tycho_test_make_locale_hostile() -> int
extern fn tycho_test_float_roundtrip(x: float) -> int
extern fn tycho_test_float_roundtrip_prec(x: float, prec: int) -> int

fn show(x: float):
    println(str(x) + " " + str(tycho_test_float_roundtrip(x)) + " " +
        str(tycho_test_float_roundtrip_prec(x, 15)))

fn main():
    xs := [0.1, 1.5, 0.0, -0.0, 1e300, 1e-300, 9007199254740992.0, 5e-324]
    for x in xs:
        show(x)
    println(str(tycho_test_make_locale_hostile()))
    for x in xs:
        show(x)
TY

mk closure_capture_recursive <<'TY'
struct Node:
    v: int
    kids: [Node]

enum Tree:
    Leaf
    Branch(Tree, int, Tree)

enum List:
    Nil
    Cons(int, List)

fn sum(t: Tree) -> int:
    match t:
        Leaf: return 0
        Branch(l, v, r): return sum(l) + v + sum(r)

fn main():
    n := Node(1, [])
    push(n.kids, Node(2, []))
    f := fn() -> int: n.v + len(n.kids) + n.kids[0].v
    n.v = 99
    push(n.kids, Node(3, []))
    n.kids[0].v = 88
    println("struct " + str(f()))
    t := Branch(Branch(Leaf, 1, Leaf), 2, Branch(Leaf, 3, Leaf))
    tf := fn() -> string: str(t)
    ms := fn() -> int: sum(t)
    bag := ["t": t]
    mt := fn() -> int: sum(bag["t"])
    t = Leaf
    bag["t"] = Branch(Leaf, 7, Leaf)
    println("enum " + tf() + " " + str(ms()) + " " + str(mt()))
    ls := Cons(1, Cons(2, Nil))
    lf := fn() -> string: str(ls)
    ls = Nil
    println("list " + lf())
    nt := (n, [n])
    ntf := fn() -> string: str(nt)
    n.v = 100
    n.kids[0].v = 200
    println("tuple " + ntf())
    g := fn() -> int: len(n.kids)
    outer := fn() -> int: g() + n.v
    n.v = 55
    push(n.kids, Node(9, []))
    println("nested " + str(outer()) + " " + str(g()))
TY

mk str_aggregate_ptr <<'TY'
struct WithPtr:
    p: ptr
    n: int

enum Box:
    Empty
    Has(ptr)

enum Tree:
    Leaf
    Branch(Tree, int, Tree)

fn main():
    p := WithPtr(to_ptr(0), 3)
    println(str(p))
    println(str((to_ptr(0), 7)))
    t := Branch(Leaf, 1, Branch(Leaf, 2, Leaf))
    mt := ["t": t]
    mp := ["p": to_ptr(0)]
    println(str(mt))
    println(str(mp))
    println(str([mp, mp]))
    b: Box = Has(to_ptr(0))
    println(str(b))
    println(str([to_ptr(0)]))
    vs := [to_ptr(0), to_ptr(1)]
    println(str(vs))
TY

mk vectors_divmod <<'TY'
fn main():
    a: vector[2]int = [10, 20]
    b: vector[2]int = [3, 4]
    q := a / b
    r := a % b
    ar := [10, 20]
    br := [3, 4]
    qr := ar / br
    rr := ar % br
    m: vector[4]int = [7, -9, 11, -13]
    n: vector[4]int = [-2, 4, -3, 5]
    q2 := m / n
    r2 := m % n
    bq := a / 2
    br2 := a % 3
    println(str(q) + " " + str(r) + " " + str(qr) + " " + str(rr) + " " +
        str(q2) + " " + str(r2) + " " + str(bq) + " " + str(br2))
TY

mk traps_vec_div <<'TY'
fn main():
    a: vector[2]int = [10, 20]
    b: vector[2]int = [4, 0]
    println(str((a / b) + a))
TY

mk traps_vec_mod <<'TY'
fn main():
    a: vector[2]int = [10, 20]
    b: vector[2]int = [4, 0]
    x := (a % b) + a
    println(str(x))
TY

mk traps_vec_div_overflow <<'TY'
fn main():
    imin := (0 - 9223372036854775807) - 1
    a: vector[2]int = [10, imin]
    b: vector[2]int = [4, -1]
    x := a / b
    println(str(x))
TY

mk traps_aw_div <<'TY'
fn main():
    a := [10, 20]
    b := [4, 0]
    x := (a / b) + a
    println(str(x))
TY

mk generic_builtin_breadth <<'TY'
struct Pair($T, $U):
    first: T
    second: U

fn mymin(a: $T, b: $T) -> $T where comparable(T):
    if a < b:
        return a
    return b

fn mymax(a: $T, b: $T) -> $T where comparable(T):
    if a > b:
        return a
    return b

fn myabs(x: int) -> int:
    if x < 0:
        return 0 - x
    return x

fn firstn(xs: [$T], n: int) -> [$T]:
    out := []
    i := 0
    for i < n and i < len(xs):
        push(out, xs[i])
        i = i + 1
    return out

fn msize(m: [$K: $V]) -> int:
    return len(m)

fn lookup(m: [$K: $V], k: $K, d: $V) -> $V:
    return m.get(k, d)

fn pair_first(p: Pair($T, $U)) -> $T:
    return p.first

fn opt_or(o: Option(int), d: int) -> int:
    match o:
        Some(v): return v
        None: return d

fn res_val(r: Result(int, string), d: int) -> int:
    match r:
        Ok(v): return v
        Err(e): return d + len(e)

fn main():
    println(str(mymin(3, 7)) + " " + str(mymax(3, 7)) + " " +
        str(myabs(-9)) + " " + str(mymin(2.5, 1.5)) + " " + mymax("pear", "fig"))
    println(str(pow(2.0, 10.0)) + " " + str(floor(0.0 - 2.1)) + " " +
        str(fabs(0.0 - 3.5)) + " " + str(sqrt(16.0)))
    xs := [1, 2, 3, 4]
    ys := firstn(xs, 2)
    ss := firstn(["ab", "cd", "ef"], 3)
    m := ["a": 4, "b": 5]
    mi := [10: "x", 20: "y"]
    p := Pair(7, "x")
    q := Pair([1, 2], true)
    println(str(len(ys)) + ":" + str(ys[0]) + str(ys[1]) + " " + ss[0] + ss[2])
    println(str(msize(m)) + " " + str(lookup(m, "a", -1)) + " " +
        str(lookup(m, "z", -1)) + " " + str(msize(mi)) + " " + lookup(mi, 20, "?"))
    println(str(pair_first(p)) + " " + str(pair_first(q)[1]) + " " + str(p) + " " + str(q))
    println(str(opt_or(Some(4), -1)) + " " + str(opt_or(None, -2)))
    println(str(res_val(Ok(8), 0)) + " " + str(res_val(Err("bb"), 3)))
    b := to_bytes("hello")
    println(str(len(b)) + " " + to_str(b[1:4]) + " " + str(b[0] == 104) + " " +
        str(to_bytes("abc") == to_bytes("abd")))
    sp := "alpha,beta,,gamma"
    parts := split(sp, ",")
    println(str(len(parts)) + " " + parts[0] + " " + parts[3] + " " +
        str(find(sp, "beta")) + " " + substr(sp, 6, 10) + " " +
        chr(65) + str(to_char(66)) + str(char_at("xyz", 1)))
TY

# Concurrency cases complete quickly and deterministically; bound each run
mk unroll_attrs <<'TY'
fn main():
    s := 0
    unroll(7) for i := 0; i < 8; i += 1:
        s += i
    unroll(never) for j := 0; j < 4; j += 1:
        s += j * 10
    unroll(2) for k in 0..<3:
        s += k * 100
    xs := [1, 2, 3]
    unroll(3) for v in xs:
        s += v
    println(str(s))
TY

mk repeat_arrays <<'TY'
fn main():
    a: [64]int = [-1; 64]
    b: [40]u16 = [to_u16(3); 40]
    c: [50]float = [0.5; 50]
    s := 0
    for i := 0; i < 64; i += 1:
        s += a[i]
    for i := 0; i < 40; i += 1:
        s += to_int(b[i])
    f := 0.0
    for i := 0; i < 50; i += 1:
        f += c[i]
    println(str(s) + " " + str(f))
TY

# with a wall-clock timeout where the host has one so a scheduler bug cannot
# hang the suite (conc_stream's cap-1 channel and select retry would block).
RUN=""
if command -v timeout >/dev/null 2>&1; then
    RUN="timeout 30"
elif command -v gtimeout >/dev/null 2>&1; then
    RUN="gtimeout 30"
fi

mk packed_fixed_arrays <<'TY'
packed struct Tri:
    v0: [3]f32
    v1: [3]f32
    v2: [3]f32
packed struct Rec:
    id: u8
    xs: [3]i16
    w: u16
fn main():
    a := Tri([to_f32(1.0), to_f32(2.0), to_f32(3.0)], [to_f32(4.0), to_f32(5.0), to_f32(6.0)], [to_f32(7.0), to_f32(8.0), to_f32(9.0)])
    xs := []Tri
    push(xs, a)
    push(xs, a)
    ys := from_bytes$([Tri])(to_bytes(xs))
    println(str(size_of$(Tri)) + " " + str(len(to_bytes(xs))) + " " + str(len(ys)) + " " + str(ys == xs) + " " + str(ys[1].v2[2]))
    r := Rec(to_u8(9), [to_i16(-1), to_i16(2), to_i16(-3)], to_u16(65535))
    rs := []Rec
    push(rs, r)
    push(rs, r)
    zs := from_bytes$([Rec])(to_bytes(rs))
    println(str(size_of$(Rec)) + " " + str(len(to_bytes(rs))) + " " + str(zs == rs) + " " + str(zs[0].xs[2]) + " " + str(zs[1].w))
TY

mk param_lines <<'TY'
fn add(
    a: int,
    b: int
) -> int:
    return a + b
fn main():
    println(str(add(1, 2)))
TY

mk block_scopes <<'TY'
fn f(n: int) -> int:
    total := 0
    if n > 0:
        a := n + 1
        total = a
    return total
fn main():
    println(str(f(3)))
TY

mk branch_weights <<'TY'
fn f(n: int) -> int:
    if likely(n > 0):
        return n + 1
    if unlikely(n == -5):
        return 0
    return n - 1
fn main():
    t := 0
    i := 0
    for likely(i < 20):
        t += f(i - 5)
        i += 1
    println(str(t))
TY

mk fn_attrs_ll <<'TY'
inline(always) fn tiny(x: int) -> int:
    return x + 1

inline(never) fn keep(x: int) -> int:
    return x * 2

cold fn rare(x: int) -> int:
    return x - 3

cold inline(never) fn both(x: int) -> int:
    return x + 7

inline(always) fn gid(x: $T) -> $T:
    return x

fn main():
    println(str(tiny(2) + keep(3) + rare(4) + both(5) + gid(6)))
TY

mk pgo_ident <<'TY'
fn fact(n: int) -> int:
    if n <= 1:
        return 1
    return n * fact(n - 1)
fn main():
    n := ncpu() % 8 + 3
    println(str(fact(n)))
TY

mk tbaa_struct <<'TY'
struct S:
    a: int
    b: int
    c: float
fn main():
    s := S(1, 2, 3.0)
    s.a = 3
    s.b = 4
    s.c = 5.0
    println(str(s.a) + " " + str(s.b) + " " + str(s.c))
TY

mk tbaa_tuple <<'TY'
fn main():
    t := (1, 2, 3.0)
    t.0 = 3
    t.1 = 4
    t.2 = 5.0
    println(str(t.0) + " " + str(t.1) + " " + str(t.2))
TY

mk tbaa_soa <<'TY'
struct S:
    a: int
    b: int
    c: float
fn main():
    s := soa []S
    push(s, S(1, 2, 3.0))
    sl := s[:]
    x := s[0]
    y := pop(s)
    println(str(x.a) + " " + str(x.b) + " " + str(x.c) + " " + str(y.a) + " " + str(len(sl)))
TY

mk tbaa_struct_load <<'TY'
struct S:
    a: int
    b: int
    c: float
fn read(s: S) -> int:
    return s.a + s.b
fn readf(s: S) -> float:
    return s.c
fn main():
    s := S(1, 2, 3.0)
    println(str(read(s)) + " " + str(readf(s)))
TY

mk tbaa_struct_nested_load <<'TY'
struct Inner:
    a: int
    c: float
struct Outer:
    p: Inner
    b: int
fn read(o: Outer) -> int:
    return o.p.a + o.b
fn readf(o: Outer) -> float:
    return o.p.c
fn main():
    o := Outer(Inner(1, 3.0), 2)
    println(str(read(o)) + " " + str(readf(o)))
TY

mk tbaa_array_struct_load <<'TY'
struct S:
    a: int
    c: float
fn read(xs: [S]) -> int:
    return xs[0].a + xs[1].a
fn readf(xs: [S]) -> float:
    return xs[0].c
fn main():
    xs: [S] = [S(1, 3.0), S(2, 4.0)]
    println(str(read(xs)) + " " + str(readf(xs)))
TY

mk tbaa_helper_scalar <<'TY'
struct S:
    a: int
    c: float

enum E:
    A(int)
    B(string)
    C(S)

fn id(e: E) -> E:
    return e

fn main():
    a := [1, 2, 3]
    b := [1, 2, 3]
    c := a
    println(str(a == b) + " " + str(a) + " " + str(hash(a)) + " " + str(c))
    e: E = A(5)
    f := id(e)
    g: E = B("x")
    h := id(g)
    k: E = C(S(1, 2.0))
    m := id(k)
    println(str(e) + " " + str(f) + " " + str(g) + " " + str(h) + " " + str(k) + " " + str(m))
    xs: [S] = [S(1, 2.0), S(3, 4.0)]
    ys := xs
    println(str(xs == ys) + " " + str(xs) + " " + str(hash(xs)) + " " + str(ys))
TY

mk tbaa_helper_extra <<'TY'
struct SS:
    a: int
    b: float
enum EE:
    EA(int)
    EB(string)
    EC(SS)
packed struct PK:
    xs: [2]int
fn capture(n: int) -> int:
    k := n + 1
    f := fn(x: int) -> int: x + k
    return f(2)
fn worker(n: int) -> int:
    return n + 1
fn main():
    xs := [1, 2, 3]
    ys := [4, 5, 6]
    zs := xs + ys
    fs: [4]int = [7; 4]
    tup := (7, 8)
    e1: EE = EA(5)
    e2: EE = EA(6)
    s1: EE = EC(SS(1, 2.0))
    pk := PK([9, 10])
    pkb := to_bytes(pk)
    pk2 := from_bytes$(PK)(pkb)
    t := spawn worker(4)
    r := wait(t)
    acc := 0
    parallel for i in 0..<4:
        acc += i
    ch := channel(int, 1)
    send(ch, 9)
    close(ch)
    total := len(zs) + fs[0] + pk2.xs[1]
    if e1 == e2:
        total += 100
    else:
        total += 1
    match recv(ch):
        Some(v): total += v
        None: total += 0
    println(str(total) + " " + str(capture(4)) + " " + str(tup) + " " + str(e1) + " " + str(s1) + " " + str(r) + " " + str(acc))
TY

mk parfor_hold <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        h := Holder(mk(i), i)
        acc := 0
        parallel for j in 0..<4:
            acc += h.f(j) + h.tag
        total += acc
    println(str(total))
TY

mk parfor_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn apply(g: fn(int) -> int, x: int) -> int:
    return g(x)
fn main():
    total := 0
    for i in 0..<3:
        f := mk(i)
        acc := 0
        parallel for j in 0..<4:
            if j % 2 == 0:
                acc += f(j) + f(f(1)) + apply(f, j)
            else:
                acc += f(j + 1) + apply(f, j + 1)
        total += acc
        m := [0: mk(i)]
        acc2 := 0
        parallel for j in 0..<4:
            acc2 += m[0](j)
        total += acc2
    println(str(total))
TY

mk keys_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        m := [0: mk(i), 1: mk(i)]
        for k in keys(m):
            total += m[k](1) + k
    println(str(total))
TY

mk optarr_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkopt(n: int) -> Option([fn(int) -> int]):
    return Some([mk(n)])
fn mkopts(n: int) -> Option([int]):
    return Some([n, n + 1])
fn main():
    total := 0
    for i in 0..<3:
        match mkopt(i):
            Some(a): total += a[0](1)
            None: total += 0
        match mkopts(i):
            Some(b): total += b[1]
            None: total += 0
    println(str(total))
TY

mk matchval_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkarr(n: int) -> [fn(int) -> int]:
    return [mk(n)]
fn mkopt(n: int) -> Option(fn(int) -> int):
    return Some(mk(n))
fn main():
    total := 0
    for i in 0..<3:
        f := match mkopt(i):
            Some(g): g
            None: mk(0)
        total += f(1)
        a := match Some(mkarr(i)):
            Some(x): x
            None: mkarr(0)
        total += a[0](1)
    println(str(total))
TY

mk map_struct_field <<'TY'
struct S:
    a: int
    b: float
    c: int
fn main():
    m := [0: S(1, 2.0, 3), 1: S(4, 5.0, 6)]
    total := m[0].a + m[0].c + m[1].c
    total += m[9].a + m[9].c
    println(str(total) + " " + str(m[1].b))
TY

mk map_tuple_field <<'TY'
fn main():
    m := [0: (1, 2.5, 3), 1: (4, 6.5, 7)]
    total := m[0].0 + m[1].2 + m[9].0
    println(str(total) + " " + str(m[1].1))
TY

mk parchan_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn produce(ch: Channel(fn(int) -> int), n: int) -> int:
    for i in 0..<n:
        send(ch, mk(i))
    close(ch)
    return n
fn main():
    ch := channel(fn(int) -> int, 4)
    t := spawn produce(ch, 3)
    total := 0
    parallel for f in ch:
        total += f(1)
    println(str(total + wait(t)))
TY

mk sliceview_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn usea(a: [fn(int) -> int]) -> int:
    return a[0](1)
fn usei(a: [int]) -> int:
    return a[0]
fn usem(m: [int: int]) -> int:
    return m[0]
fn main():
    total := 0
    for i in 0..<3:
        total += usea([mk(i), mk(i + 1)][0:1])
        total += usei([i, i + 1])
        total += usem([0: i])
    println(str(total))
TY

mk temparg_own <<'TY'
struct Box:
    m: [int: fn(int) -> int]
    a: [fn(int) -> int]
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkbox(n: int) -> Box:
    return Box([0: mk(n)], [mk(n)], n)
fn usem(m: [int: fn(int) -> int]) -> int:
    return m[0](1)
fn usea(a: [fn(int) -> int]) -> int:
    return a[0](1)
fn useb(b: Box) -> int:
    return b.m[0](1) + b.a[0](1)
fn main():
    total := 0
    for i in 0..<3:
        total += usem(mkbox(i).m)
        total += usea(mkbox(i).a)
        total += useb(mkbox(i))
    println(str(total))
TY

mk freshslice_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        f := [mk(i), mk(i + 1)][0:1][0]
        total += f(1)
        s := [i, i + 1][0:1][0]
        total += s
    println(str(total))
TY

mk freshtup_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkpair(n: int) -> ([int: fn(int) -> int], [fn(int) -> int], int):
    return ([0: mk(n)], [mk(n)], n)
fn main():
    total := 0
    for i in 0..<3:
        m := mkpair(i).0
        total += m[0](1)
        a := mkpair(i).1
        total += a[0](1)
        total += mkpair(i).2
        total += mkpair(i).0[0](1) + mkpair(i).1[0](1)
    println(str(total))
TY

mk freshfield_own <<'TY'
struct Box:
    m: [int: fn(int) -> int]
    a: [fn(int) -> int]
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkbox(n: int) -> Box:
    return Box([0: mk(n)], [mk(n)], n)
fn main():
    total := 0
    for i in 0..<3:
        m := mkbox(i).m
        total += m[0](1)
        a := mkbox(i).a
        total += a[0](1)
        total += mkbox(i).tag
        total += mkbox(i).m[0](1) + mkbox(i).a[0](1)
    println(str(total))
TY

mk arrbind_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        f := [mk(i)][0]
        total += f(1)
        m := [[0: mk(i)]][0]
        total += m[0](1)
        xs := [[i, i + 1]][0]
        total += xs[1]
    println(str(total))
TY

mk mapbind_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        m := [0: [1: mk(i)]]
        f := m[0][1]
        total += f(1)
    println(str(total))
TY

mk maparr_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        m := [0: [mk(i)]]
        total += m[0][0](1)
        ms := [0: [i, i + 1]]
        total += ms[0][1]
    println(str(total))
TY

mk mapmap_own <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkmap(n: int) -> [int: fn(int) -> int]:
    return [0: mk(n)]
fn main():
    total := 0
    for i in 0..<3:
        m := [0: [1: mk(i)]]
        total += m[0][1](1)
        ms := [0: [1: i]]
        total += ms[0][1]
        total += mkmap(i)[0](1)
    println(str(total))
TY

mk chan_abandon <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    total := 0
    for i in 0..<3:
        ch := channel(fn(int) -> int, 1)
        send(ch, mk(i))
        close(ch)
        chh := channel(Holder, 1)
        send(chh, Holder(mk(i), i))
        close(chh)
        m := [0: mk(i)]
        chm := channel([int: fn(int) -> int], 1)
        send(chm, m)
        close(chm)
        total += 1
    println(str(total))
TY

mk select_own <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    ch := channel(fn(int) -> int, 1)
    chh := channel(Holder, 1)
    total := 0
    for i in 0..<3:
        send(ch, mk(i))
        select:
            recv(ch, f):
                total += f(1)
            default:
                total += 0
        h := Holder(mk(i), i)
        send(chh, h)
        select:
            recv(chh, x):
                total += x.f(1) + x.tag
            default:
                total += h.tag
        send(ch, mk(i))
        for true:
            select:
                recv(ch, g):
                    total += g(1)
                    break
                default:
                    break
    println(str(total))
TY

mk chan_own <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn main():
    ch := channel(fn(int) -> int, 2)
    chh := channel(Holder, 2)
    total := 0
    for i in 0..<3:
        f := mk(i)
        send(ch, f)
        match recv(ch):
            Some(g): total += g(1) + f(2)
            None: total += f(1)
        send(ch, mk(i))
        match recv(ch):
            Some(g): total += g(1)
            None: total += 0
        h := Holder(mk(i), i)
        send(chh, h)
        match recv(chh):
            Some(x): total += x.f(1) + x.tag
            None: total += h.tag
    println(str(total))
TY

mk spawn_own <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn runf(f: fn(int) -> int, x: int) -> int:
    return f(x)
fn usem(m: [int: fn(int) -> int]) -> int:
    return m[0](1)
fn useh(h: Holder) -> int:
    return h.f(1)
fn sinkf(f: sink fn(int) -> int) -> int:
    return f(1)
fn mkm(n: int) -> [int: fn(int) -> int]:
    return [0: mk(n)]
fn mkh(n: int) -> Holder:
    return Holder(mk(n), n)
fn main():
    total := 0
    for i in 0..<3:
        f := mk(i)
        t := spawn runf(f, 1)
        total += wait(t)
        m := [0: mk(i)]
        t2 := spawn usem(m)
        total += wait(t2)
        h := Holder(mk(i), i)
        t3 := spawn useh(h)
        total += wait(t3)
        t4 := spawn sinkf(mk(i))
        total += wait(t4)
        t5 := spawn mkm(i)
        mm := wait(t5)
        total += mm[0](1)
        t6 := spawn mkh(i)
        hh := wait(t6)
        total += hh.f(1)
    println(str(total))
TY

mk tbaa_helper_more <<'TY'
fn main():
    m := [0: 11, 1: 22]
    m[2] = 33
    v0 := m.get(0, -1)
    delete m[1]
    a := [1, 2, 3]
    p := pop(a)
    push(a, p)
    ci := "abc"[1]
    ss := ["ab", "cd"]
    sl := ss[0:1]
    ch := channel(int, 1)
    send(ch, 42)
    close(ch)
    r := 0
    match recv(ch):
        Some(x): r = x
        None: r = -1
    println(str(v0) + " " + str(p) + " " + str(sl) + " " + str(r) + " " + str(len(m)) + " " + str(ci))
TY

mk helper_dbg <<'TY'
struct P:
    a: [3]int
    s: string
fn inc(x: int) -> int:
    return x + 1
fn apply(f: fn(int) -> int, x: int) -> int:
    return f(x)
fn work(n: int) -> int:
    return n + 1
fn main():
    ps := []P
    push(ps, P([1, 2, 3], "hi"))
    q := ps[0]
    q.a[0] = 9
    m := []int: P
    m[1] = q
    g := inc
    total := 0
    parallel for i in 0..<8:
        total += work(i)
    t := spawn work(4)
    r := wait(t)
    println(str(q) + " " + str(m[1]) + " " + str(apply(g, 2)) + " " + str(total) + " " + str(r))
TY

mk tuple_destructure_own <<'TY'
fn make(n: int) -> ([int], [string], string, int):
    xs := []int
    for i := 0; i < n; i += 1:
        push(xs, i + 10)
    ss := []string
    push(ss, "a" + str(n))
    push(ss, "b" + str(n))
    return (xs, ss, "tail" + str(n), n)

fn scope_escape(seed: int) -> string:
    xs := []int
    push(xs, seed)
    ss := []string
    push(ss, "s" + str(seed))
    t := (xs, ss)
    a, b := t
    p := [seed + 1, seed + 2]
    a = p
    b = ["over" + str(seed)]
    return str(len(a)) + ":" + str(a[0]) + ":" + b[0]

fn main():
    total := 0
    for k := 0; k < 3; k += 1:
        pats, tags, name, n := make(k + 2)
        q := [k, k + 1]
        pats = q
        tags = ["replaced" + str(k), name]
        println(str(len(pats)) + ":" + str(pats[0]) + ":" + str(len(tags)) + ":" +
            tags[0] + ":" + tags[1] + ":" + name + ":" + str(n))
        total += pats[0] + n
    println(str(total) + " " + scope_escape(7))
TY

mk requires_ok <<'TY'
requires(n >= 0) fn need_nonneg(n: int) -> int:
    return n + 1

requires(lo >= 0 and lo <= hi and hi <= len(xs)) fn sl(xs: [int], lo: int, hi: int) -> int:
    return len(xs[lo:hi])

requires(i >= 0 and i < len(xs)) fn gat(xs: [$T], i: int) -> $T:
    return xs[i]

requires(n >= 0) fn rsum(n: int) -> int:
    if n <= 0:
        return 0
    return n + rsum(n - 1)

fn main():
    xs := [1, 2, 3, 4]
    println(str(need_nonneg(4)) + " " + str(sl(xs, 1, 3)) + " " + str(gat(xs, 2)) +
        " " + str(gat(["aa", "bb"], 1)) + " " + str(rsum(4)))
TY

run_backend_case() {
    f="$1"
    if ! "$TY" --backend=c "$T/$f.ty" -o "$T/${f}_c" >"$T/${f}_c.build" 2>&1; then
        echo "FAIL llvm-backend $f: C build failed" >&2
        cat "$T/${f}_c.build" >&2
        return 1
    fi
    if ! "$TY" --backend=llvm "$T/$f.ty" -o "$T/${f}_ll" >"$T/${f}_ll.build" 2>&1; then
        echo "FAIL llvm-backend $f: LLVM build failed" >&2
        cat "$T/${f}_ll.build" >&2
        return 1
    fi
    $RUN "$T/${f}_c" >"$T/${f}_c.out" 2>"$T/${f}_c.err"; rc_c=$?
    $RUN "$T/${f}_ll" >"$T/${f}_ll.out" 2>"$T/${f}_ll.err"; rc_ll=$?
    ok=1
    if [ "$rc_c" = 124 ] || [ "$rc_ll" = 124 ]; then
        echo "FAIL llvm-backend $f: timed out (C=$rc_c LLVM=$rc_ll)" >&2
        return 1
    fi
    if [ "$rc_c" != "$rc_ll" ]; then
        echo "FAIL llvm-backend $f: exit C=$rc_c LLVM=$rc_ll" >&2
        return 1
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
        return 0
    fi
    return 1
}
nrun=0
for f in basics control recursion formats logic aggregates traps_oob traps_str traps_div traps_mod traps_pop traps_shift traps_chr traps_f2i stderr_case scalar_match enums_match tuples option_result generic_enum result_main result_main_ok closures_named closures_capture generic_fnval bounded_arrays traps_bnd_push vectors vectors_agg aggregate_edges str_aggregates array_slices traps_slice_lo traps_slice_order traps_slice_hi traps_vec_oob traps_vec_store_oob match_payload_mut copy_semantics closure_capture_copy soa_basic soa_heap soa_nested soa_slice soa_traps_index soa_traps_gather soa_traps_slice soa_traps_set soa_traps_pop map_basic map_int map_closure_edges map_value_enum map_soa_field map_null_fn map_int_hash enum_payload_place string_bytes_nul conc_chan conc_stream conc_spawn conc_select conc_parfor conc_parfor_live conc_parfor_chan conc_parfor_chan_multi conc_parfor_chan_bad_width conc_parfor_chan_out conc_chan_zero conc_chan_send_closed conc_chan_close_twice conc_double_wait conc_parfor_bad_width conc_parfor_bad_width65 str_escapes array_ops traps_aw_len place_order builtins_ext map_composite_keys hash_builtin packed_bytes traps_from_bytes_len traps_from_bytes_arr_len float_hooks closure_capture_recursive str_aggregate_ptr vectors_divmod traps_vec_div traps_vec_mod traps_vec_div_overflow traps_aw_div generic_builtin_breadth unroll_attrs repeat_arrays packed_fixed_arrays param_lines block_scopes parfor_hold parfor_own keys_own chan_own select_own chan_abandon optarr_own matchval_own map_struct_field map_tuple_field parchan_own sliceview_own temparg_own freshslice_own freshtup_own freshfield_own tuple_destructure_own requires_ok arrbind_own mapbind_own maparr_own mapmap_own spawn_own helper_dbg branch_weights fn_attrs_ll pgo_ident tbaa_struct tbaa_tuple tbaa_soa tbaa_struct_load tbaa_struct_nested_load tbaa_array_struct_load tbaa_helper_scalar tbaa_helper_extra tbaa_helper_more; do
    ( if run_backend_case "$f"; then echo PASS; else echo FAIL; fi ) >"$T/$f.res" 2>&1 &
    nrun=$((nrun + 1))
    if [ "$nrun" -ge 4 ]; then wait; nrun=0; fi
done
wait
for f in basics control recursion formats logic aggregates traps_oob traps_str traps_div traps_mod traps_pop traps_shift traps_chr traps_f2i stderr_case scalar_match enums_match tuples option_result generic_enum result_main result_main_ok closures_named closures_capture generic_fnval bounded_arrays traps_bnd_push vectors vectors_agg aggregate_edges str_aggregates array_slices traps_slice_lo traps_slice_order traps_slice_hi traps_vec_oob traps_vec_store_oob match_payload_mut copy_semantics closure_capture_copy soa_basic soa_heap soa_nested soa_slice soa_traps_index soa_traps_gather soa_traps_slice soa_traps_set soa_traps_pop map_basic map_int map_closure_edges map_value_enum map_soa_field map_null_fn map_int_hash enum_payload_place string_bytes_nul conc_chan conc_stream conc_spawn conc_select conc_parfor conc_parfor_live conc_parfor_chan conc_parfor_chan_multi conc_parfor_chan_bad_width conc_parfor_chan_out conc_chan_zero conc_chan_send_closed conc_chan_close_twice conc_double_wait conc_parfor_bad_width conc_parfor_bad_width65 str_escapes array_ops traps_aw_len place_order builtins_ext map_composite_keys hash_builtin packed_bytes traps_from_bytes_len traps_from_bytes_arr_len float_hooks closure_capture_recursive str_aggregate_ptr vectors_divmod traps_vec_div traps_vec_mod traps_vec_div_overflow traps_aw_div generic_builtin_breadth unroll_attrs repeat_arrays packed_fixed_arrays param_lines block_scopes parfor_hold parfor_own keys_own chan_own select_own chan_abandon optarr_own matchval_own map_struct_field map_tuple_field parchan_own sliceview_own temparg_own freshslice_own freshtup_own freshfield_own tuple_destructure_own requires_ok arrbind_own mapbind_own maparr_own mapmap_own spawn_own helper_dbg branch_weights fn_attrs_ll pgo_ident tbaa_struct tbaa_tuple tbaa_soa tbaa_struct_load tbaa_struct_nested_load tbaa_array_struct_load tbaa_helper_scalar tbaa_helper_extra tbaa_helper_more; do
    if grep -qx 'PASS' "$T/$f.res" 2>/dev/null; then
        pass=$((pass + 1))
    else
        bad=1
        grep -vx 'PASS' "$T/$f.res" 2>/dev/null | grep -vx 'FAIL' >&2 || true
    fi
done

# Deferred task join/numbering caps: with TYCHO_MAX_TASKS=1 a second
# concurrently-live unjoined task is refused deterministically (the first
# task's slot stays live until wait/scope-exit even after its thread returns).
cat > "$T/conc_task_cap.ty" <<'TY'
fn f(n: int) -> int:
    return n + 1
fn main():
    a := spawn f(1)
    b := spawn f(2)
    println(str(wait(a) + wait(b)))
TY
if ! "$TY" --backend=c "$T/conc_task_cap.ty" -o "$T/conc_task_cap_c" >"$T/conc_task_cap_c.build" 2>&1 ||
        ! "$TY" --backend=llvm "$T/conc_task_cap.ty" -o "$T/conc_task_cap_ll" >"$T/conc_task_cap_ll.build" 2>&1; then
    echo "FAIL llvm-backend conc_task_cap: build failed" >&2
    cat "$T/conc_task_cap_c.build" "$T/conc_task_cap_ll.build" >&2
    bad=1
else
    TYCHO_MAX_TASKS=1 $RUN "$T/conc_task_cap_c" >"$T/conc_task_cap_c.out" 2>"$T/conc_task_cap_c.err"; rc_c=$?
    TYCHO_MAX_TASKS=1 $RUN "$T/conc_task_cap_ll" >"$T/conc_task_cap_ll.out" 2>"$T/conc_task_cap_ll.err"; rc_ll=$?
    if [ "$rc_c" = 124 ] || [ "$rc_ll" = 124 ] || [ "$rc_c" != "$rc_ll" ] ||
            ! cmp -s "$T/conc_task_cap_c.out" "$T/conc_task_cap_ll.out" ||
            ! cmp -s "$T/conc_task_cap_c.err" "$T/conc_task_cap_ll.err" ||
            ! grep -q "too many concurrent tasks (max 1)" "$T/conc_task_cap_ll.err"; then
        echo "FAIL llvm-backend conc_task_cap: C vs LLVM mismatch" >&2
        diff -u "$T/conc_task_cap_c.err" "$T/conc_task_cap_ll.err" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
# Concurrency IR contracts: the runtime ABI calls, per-site spawn thunks, and
# the select/parallel helpers must appear in the emitted IR.
if ! "$TY" --emit-llvm "$T/conc_chan.ty" >"$T/conc_chan.ll" 2>"$T/conc_chan.ll.err" ||
        ! "$TY" --emit-llvm "$T/conc_spawn.ty" >"$T/conc_spawn.ll" 2>"$T/conc_spawn.ll.err" ||
        ! "$TY" --emit-llvm "$T/conc_select.ty" >"$T/conc_select.ll" 2>"$T/conc_select.ll.err" ||
        ! "$TY" --emit-llvm "$T/conc_parfor.ty" >"$T/conc_parfor.ll" 2>"$T/conc_parfor.ll.err"; then
    echo "FAIL llvm-backend: concurrency --emit-llvm failed" >&2
    cat "$T/conc_chan.ll.err" "$T/conc_spawn.ll.err" "$T/conc_select.ll.err" "$T/conc_parfor.ll.err" >&2
    bad=1
else
    ok=1
    for pat in 'declare ptr @ty_ll_chan_new(i64, i64)' 'call ptr @ty_ll_chan_new' \
            'call ptr @ty_ll_chan_send_begin' 'call void @ty_ll_chan_send_commit' \
            'call ptr @ty_ll_chan_recv_claim' 'call void @ty_ll_chan_cell_done' \
            'call void @ty_ll_chan_close' 'call void @ty_ll_chan_free'; do
        if ! grep -qF "$pat" "$T/conc_chan.ll"; then
            echo "FAIL llvm-backend: channel IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    for pat in 'declare ptr @ty_ll_task_new()' 'call ptr @ty_ll_task_new' \
            'call ptr @ty_ll_task_arg' 'call void @ty_ll_task_start' \
            'call void @ty_ll_task_join' 'call void @ty_ll_task_finish' \
            'call void @ty_ll_task_release' 'define internal ptr @ty_spawn_'; do
        if ! grep -qF "$pat" "$T/conc_spawn.ll"; then
            echo "FAIL llvm-backend: spawn/wait IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    for pat in 'call i32 @ty_ll_chan_try_claim' 'call void @ty_ll_select_pause'; do
        if ! grep -qF "$pat" "$T/conc_select.ll"; then
            echo "FAIL llvm-backend: select IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    for pat in 'call void @ty_ll_par_width_check' 'call i64 @ty_ll_ncpu()'; do
        if ! grep -qF "$pat" "$T/conc_parfor.ll"; then
            echo "FAIL llvm-backend: parallel-for IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    fi
fi

# FFI: extern calls link the same shim through both backends; the LLVM IR
# declaration/coercion must match the C ABI (scalars, bool, string, flat POD
# structs small and large, out=, err=neg, err=null).
cat > "$T/ffi_shim.c" <<'C'
#include <stddef.h>
#include <string.h>
struct Big { int a; long long b; double c; };
struct Small { long long a; long long b; };
struct Mix { long long a; double b; };
struct Pair { int a; int b; };
struct B1 { int a; };
struct Hfa2 { double x; double y; };
long long ffi_len(const char *s) { return (long long)strlen(s); }
const char *ffi_join(const char *s, long long n) {
  static char buf[64];
  int i = 0;
  for (i = 0; s[i]; i++) buf[i] = s[i];
  for (long long k = 0; k < n; k++) buf[i++] = '!';
  buf[i] = 0;
  return buf;
}
const char *ffi_get(long long key) { return key == 2 ? "" : (key ? "yes" : NULL); }
const char *ffi_nullstr(void) { return NULL; }
long long ffi_neg(long long x) { return x; }
long long ffi_out(long long v, long long *out) { *out = v * 3; return 0; }
long long ffi_stat(long long key, struct Big *out) {
  if (key == 0) return 5;
  out->a = 1; out->b = 42; out->c = 1.5;
  return 0;
}
struct Big ffi_big(struct Big b) { b.a = !b.a; b.b += 1; b.c *= 2.0; return b; }
struct Small ffi_small(struct Small s) { s.a += s.b; s.b *= 2; return s; }
struct Mix ffi_mix(struct Mix m) { m.a -= 1; m.b += 0.5; return m; }
struct Pair ffi_pair(struct Pair p) { int t = p.a; p.a = p.b; p.b = t; return p; }
struct B1 ffi_b1(struct B1 b) { b.a = !b.a; return b; }
struct Hfa2 ffi_hfa2(struct Hfa2 h) { h.x += 1.0; h.y -= 0.5; return h; }
int ffi_flag(int b) { return !b; }
double ffi_half(double x) { return x / 2.0; }
void ffi_void(long long n) { (void)n; }
C
if ! "$TY" --backend=c "$T/ffi_edges.ty" --shim "$T/ffi_shim.c" -o "$T/ffi_edges_c" >"$T/ffi_edges_c.build" 2>&1; then
    echo "FAIL llvm-backend ffi_edges: C build failed" >&2
    cat "$T/ffi_edges_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/ffi_edges.ty" --shim "$T/ffi_shim.c" -o "$T/ffi_edges_ll" >"$T/ffi_edges_ll.build" 2>&1; then
    echo "FAIL llvm-backend ffi_edges: LLVM build failed" >&2
    cat "$T/ffi_edges_ll.build" >&2
    bad=1
else
    "$T/ffi_edges_c" >"$T/ffi_edges_c.out" 2>"$T/ffi_edges_c.err"; rc_c=$?
    "$T/ffi_edges_ll" >"$T/ffi_edges_ll.out" 2>"$T/ffi_edges_ll.err"; rc_ll=$?
    ok=1
    if [ "$rc_c" != "$rc_ll" ]; then
        echo "FAIL llvm-backend ffi_edges: exit C=$rc_c LLVM=$rc_ll" >&2
        ok=0
    fi
    if ! cmp -s "$T/ffi_edges_c.out" "$T/ffi_edges_ll.out"; then
        echo "FAIL llvm-backend ffi_edges: stdout differs" >&2
        diff -u "$T/ffi_edges_c.out" "$T/ffi_edges_ll.out" | head -20 >&2
        ok=0
    fi
    if ! cmp -s "$T/ffi_edges_c.err" "$T/ffi_edges_ll.err"; then
        echo "FAIL llvm-backend ffi_edges: stderr differs" >&2
        diff -u "$T/ffi_edges_c.err" "$T/ffi_edges_ll.err" | head -20 >&2
        ok=0
    fi
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    else
        bad=1
    fi
fi

# FFI ABI breadth: TIR-lowered externs beyond scalars/strings/plain int-float-bool
# PODs. Sized ints and f32, bytes (ptr,len) params and returns, array params and
# [int]/[float] returns, inout scalars/arrays/bytes, sized-field POD structs on
# both ABIs, err= adapter raws and ptr/Option(ptr). Both backends link the same
# shim and must agree byte-for-byte on stdout, stderr and exit status.
mk ffi_abi <<'TY'
struct FVec:
    x: i32
    y: i32

struct F2:
    x: f32
    y: f32

extern fn fabi_u8(x: u8) -> u8
extern fn fabi_u16(x: u16) -> u16
extern fn fabi_u32(x: u32) -> u32
extern fn fabi_u64(x: u64) -> u64
extern fn fabi_i8(x: i8) -> i8
extern fn fabi_i16(x: i16) -> i16
extern fn fabi_i32(x: i32) -> i32
extern fn fabi_i64(x: i64) -> i64
extern fn fabi_f32(x: f32) -> f32
extern fn fabi_f64(x: float) -> float
extern fn fabi_bool(b: bool) -> bool
extern fn fabi_bsum(b: bytes) -> int
extern fn fabi_brev(b: bytes) -> bytes
extern fn fabi_isum(xs: [int]) -> int
extern fn fabi_favg(xs: [float]) -> float
extern fn fabi_sfold(v: [string]) -> int
extern fn fabi_u8sum(xs: [u8]) -> int
extern fn fabi_u32last(xs: [u32]) -> int
extern fn fabi_f32sum(xs: [f32]) -> float
extern fn fabi_iota(n: int) -> [int]
extern fn fabi_dscale(xs: [float], k: float) -> [float]
extern fn fabi_f2_add(a: F2, b: F2) -> F2
extern fn fabi_f2_sum(xs: [F2]) -> f32
extern fn fabi_vec_add(a: FVec, b: FVec) -> FVec
extern fn fabi_vec_sum(v: FVec) -> int
extern fn fabi_vec_arr_sum(vs: [FVec]) -> int
extern fn fabi_rect_bump(r: inout FVec, dx: int, dy: int)
extern fn fabi_mut_i32(x: inout i32) -> i32
extern fn fabi_mut_f32(x: inout f32)
extern fn fabi_inc_u32_arr(xs: inout [u32])
extern fn fabi_bump_vec_arr(vs: inout [FVec])
extern fn fabi_mut_bytes(b: inout bytes)
extern fn fabi_shift_bytes(b: inout bytes)
extern fn fabi_empty_bytes(b: inout bytes)
extern fn fabi_mut_literal(b: inout bytes)
extern fn fabi_neg_i32(x: i32, err=neg) -> Result(i32, int)
extern fn fabi_neg_read(fd: int, b: inout bytes, err=neg) -> Result(int, int)
extern fn fabi_out_i32(v: int, out=i32, err=neg) -> Result(i32, int)
extern fn fabi_out_f32(v: int, out=f32, err=neg) -> Result(f32, int)
extern fn fabi_out_vec(v: int, out=FVec, err=neg) -> Result(FVec, int)
extern fn fabi_null_ptr(key: int, err=null) -> Option(ptr)
extern fn fabi_ptr_ok(p: ptr) -> int
extern fn fabi_get_ptr(x: int) -> ptr
extern fn fabi_ident_ptr(p: ptr) -> ptr
extern fn fabi_null_str(key: int, err=null) -> Option(string)
extern fn fabi_direct_str(key: int) -> Option(string)
extern fn fabi_inout_ptr(p: inout ptr) -> int

fn optstr(o: Option(string)) -> string:
    match o:
        Some(v): return v
        None: return "<none>"

fn main():
    println(f"u8={fabi_u8(to_u8(250))} u16={fabi_u16(to_u16(60000))} u32={fabi_u32(to_u32(4000000000))} u64={fabi_u64(to_u64(5000000000))}")
    println(f"i8={fabi_i8(to_i8(-5))} i16={fabi_i16(to_i16(-300))} i32={fabi_i32(to_i32(-40000))} i64={fabi_i64(to_i64(-7))}")
    println(f"f32={fabi_f32(to_f32(2.5))} f64={fabi_f64(1.5)} bool={fabi_bool(false)}")
    b := to_bytes("a" + chr(0) + "b")
    rev := fabi_brev(b)
    println(f"bsum={fabi_bsum(b)} brev={to_str(rev)} blen={len(rev)}")
    println(f"isum={fabi_isum([10, 20, 30])} favg={fabi_favg([2.0, 4.0, 6.0])} sfold={fabi_sfold(["alpha", "be", "c"])}")
    us := []u32
    push(us, to_u32(7))
    push(us, to_u32(4000000000))
    bs := []u8
    push(bs, to_u8(200))
    push(bs, to_u8(100))
    fs := []f32
    push(fs, to_f32(1.5))
    push(fs, to_f32(0.25))
    println(f"u8sum={fabi_u8sum(bs)} u32last={fabi_u32last(us)} f32sum={fabi_f32sum(fs)}")
    io := fabi_iota(4)
    println(f"iota={io[0]},{io[1]},{io[2]},{io[3]}/{len(io)} empty={len(fabi_iota(0))}")
    ds := fabi_dscale([1.0, 2.0, 3.0], 10.0)
    println(f"dscale={ds[0]},{ds[1]},{ds[2]}/{len(ds)}")
    fa := F2(to_f32(1.5), to_f32(2.25))
    fb := F2(to_f32(0.5), to_f32(-0.25))
    fc := fabi_f2_add(fa, fb)
    f2s := [fa]
    println(f"f2={fc.x}/{fc.y} arr={fabi_f2_sum(f2s)}")
    va := FVec(to_i32(1), to_i32(2))
    vb := FVec(to_i32(10), to_i32(20))
    vc := fabi_vec_add(va, vb)
    vs := []FVec
    push(vs, va)
    push(vs, vb)
    println(f"vec={vc.x},{vc.y} sum={fabi_vec_sum(vc)} arr={fabi_vec_arr_sum(vs)}")
    rr := FVec(to_i32(1), to_i32(2))
    fabi_rect_bump(&rr, 10, 20)
    x := to_i32(-3)
    xr := fabi_mut_i32(&x)
    y := to_f32(1.5)
    fabi_mut_f32(&y)
    fabi_inc_u32_arr(&us)
    fabi_bump_vec_arr(&vs)
    println(f"rect={rr.x},{rr.y} i32={xr}/{x} f32={y} u32={us[0]},{us[1]} vec={vs[1].x},{vs[1].y}")
    bm := to_bytes("abcd")
    fabi_mut_bytes(&bm)
    bs2 := to_bytes("abcd")
    fabi_shift_bytes(&bs2)
    be := to_bytes("")
    fabi_empty_bytes(&be)
    bl := to_bytes("abcd")
    fabi_mut_literal(&bl)
    println(f"bytes={to_str(bm)}/{len(bm)} shift={to_str(bs2)}/{len(bs2)} empty={len(be)} lit={to_str(bl)}/{len(bl)}")
    match fabi_neg_i32(to_i32(-5)):
        Ok(v): println(f"negi32=ok/{v}")
        Err(e): println(f"negi32=err/{e}")
    match fabi_neg_i32(to_i32(7)):
        Ok(v): println(f"negi32_bad=ok/{v}")
        Err(e): println(f"negi32_bad=err/{e}")
    nb := to_bytes("cd")
    match fabi_neg_read(7, &nb):
        Ok(n): println(f"negread=ok/{n}/{to_str(nb)}")
        Err(e): println(f"negread=err/{e}")
    match fabi_out_i32(6):
        Ok(v): println(f"outi32={v}")
        Err(e): println(f"outi32=err/{e}")
    match fabi_out_f32(3):
        Ok(v): println(f"outf32={v}")
        Err(e): println(f"outf32=err/{e}")
    match fabi_out_vec(4):
        Ok(v): println(f"outvec={v.x},{v.y}")
        Err(e): println(f"outvec=err/{e}")
    match fabi_null_ptr(1):
        Some(p): println(f"nullptr={fabi_ptr_ok(p)}")
        None: println("nullptr=none")
    match fabi_null_ptr(0):
        Some(_): println("nullptr_bad=some")
        None: println("nullptr_bad=none")
    gp := fabi_get_ptr(1)
    qp := null
    ipr := fabi_inout_ptr(&qp)
    println(f"ptr={is_null(gp)}/{is_null(qp)}/{ipr} ident={fabi_ident_ptr(gp) == gp} null={is_null(null)}")
    println(f"nullstr={optstr(fabi_null_str(1))} nullstr0={optstr(fabi_null_str(0))}")
    println(f"directstr={optstr(fabi_direct_str(1))} directempty={optstr(fabi_direct_str(2))} directnull={optstr(fabi_direct_str(0))}")
TY

mk ffi_abi_trap <<'TY'
extern fn fabi_trap_bytes(b: inout bytes)
fn main():
    b := to_bytes("abcd")
    fabi_trap_bytes(&b)
    println(to_str(b))
TY

cat > "$T/ffi_abi_shim.c" <<'C'
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
unsigned char fabi_u8(unsigned char x) { return (unsigned char)(x + 3); }
unsigned short fabi_u16(unsigned short x) { return (unsigned short)(x + 300); }
unsigned int fabi_u32(unsigned int x) { return x + 7u; }
unsigned long long fabi_u64(unsigned long long x) { return x * 3ull; }
signed char fabi_i8(signed char x) { return (signed char)(x - 1); }
short fabi_i16(short x) { return (short)(x - 2); }
int fabi_i32(int x) { return x - 3; }
long long fabi_i64(long long x) { return x * 2; }
float fabi_f32(float x) { return x * 1.5f; }
double fabi_f64(double x) { return x + 0.25; }
int fabi_bool(int b) { return !b; }
int64_t fabi_bsum(const unsigned char *p, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += p[i];
    return s;
}
void fabi_brev(const unsigned char *p, int64_t n, unsigned char **out, int64_t *outlen) {
    unsigned char *r = (unsigned char *)malloc(n > 0 ? (size_t)n : 1);
    for (int64_t i = 0; i < n; i++) r[i] = p[n - 1 - i];
    *out = r; *outlen = n;
}
int64_t fabi_isum(const long long *xs, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += xs[i];
    return s;
}
double fabi_favg(const double *xs, int64_t n) {
    double s = 0;
    for (int64_t i = 0; i < n; i++) s += xs[i];
    return n ? s / (double)n : 0.0;
}
int64_t fabi_sfold(const char *const *v, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++)
        s += (int64_t)strlen(v[i]) * 10 + (unsigned char)v[i][0];
    return s;
}
int64_t fabi_u8sum(const unsigned char *p, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += p[i];
    return s;
}
int64_t fabi_u32last(const unsigned int *p, int64_t n) {
    return n ? (int64_t)p[n - 1] : -1;
}
double fabi_f32sum(const float *p, int64_t n) {
    double s = 0;
    for (int64_t i = 0; i < n; i++) s += p[i];
    return s;
}
void fabi_iota(int64_t n, long long **out, int64_t *outlen) {
    if (n < 0) n = 0;
    long long *p = (long long *)malloc(n ? (size_t)n * sizeof(long long) : 1);
    for (int64_t i = 0; i < n; i++) p[i] = i * 2;
    *out = p; *outlen = n;
}
void fabi_dscale(const double *xs, int64_t n, double k, double **out, int64_t *outlen) {
    if (n < 0) n = 0;
    double *p = (double *)malloc(n ? (size_t)n * sizeof(double) : 1);
    for (int64_t i = 0; i < n; i++) p[i] = xs[i] * k;
    *out = p; *outlen = n;
}
struct F2 { float x, y; };
struct FVec { int x, y; };
struct F2 fabi_f2_add(struct F2 a, struct F2 b) {
    struct F2 r = { a.x + b.x, a.y + b.y };
    return r;
}
float fabi_f2_sum(const struct F2 *v, int64_t n) {
    float s = 0;
    for (int64_t i = 0; i < n; i++) s += v[i].x + v[i].y;
    return s;
}
struct FVec fabi_vec_add(struct FVec a, struct FVec b) {
    struct FVec r = { a.x + b.x, a.y + b.y };
    return r;
}
int64_t fabi_vec_sum(struct FVec v) { return (int64_t)v.x + v.y; }
int64_t fabi_vec_arr_sum(const struct FVec *v, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += (int64_t)v[i].x + v[i].y;
    return s;
}
void fabi_rect_bump(struct FVec *r, int64_t dx, int64_t dy) {
    r->x += (int)dx; r->y += (int)dy;
}
int fabi_mut_i32(int *x) { *x *= 10; return *x; }
void fabi_mut_f32(float *x) { *x += 2.0f; }
void fabi_inc_u32_arr(unsigned int *xs, int64_t n) {
    for (int64_t i = 0; i < n; i++) xs[i] += 10u;
}
void fabi_bump_vec_arr(struct FVec *vs, int64_t n) {
    for (int64_t i = 0; i < n; i++) { vs[i].x += 1; vs[i].y += 2; }
}
void fabi_mut_bytes(unsigned char **p, int64_t *n) {
    if (*p && *n >= 4) { (*p)[0] = 'X'; (*p)[1] = 'Y'; *n = 2; }
}
void fabi_shift_bytes(unsigned char **p, int64_t *n) {
    if (*p && *n >= 2) { *p += 2; *n -= 2; }
}
void fabi_empty_bytes(unsigned char **p, int64_t *n) {
    if (*p && *n >= 2) { *p += 1; *n -= 1; }
}
void fabi_mut_literal(unsigned char **p, int64_t *n) {
    if (*p && *n >= 2) { (*p)[0] = 'Z'; (*p)[1] = 'Z'; }
}
void fabi_trap_bytes(unsigned char **p, int64_t *n) {
    (void)n;
    if (*p) *p -= 1;
}
int fabi_neg_i32(int x) { return x; }
int64_t fabi_neg_read(int64_t fd, unsigned char **p, int64_t *n) {
    if (fd < 0) return -9;
    if (*p && *n >= 2) { (*p)[0] = 'O'; (*p)[1] = 'K'; }
    return *n;
}
int64_t fabi_out_i32(int64_t v, int *out) {
    if (v < 0) return -3;
    *out = (int)v * 5;
    return 0;
}
int64_t fabi_out_f32(int64_t v, float *out) {
    if (v < 0) return -4;
    *out = (float)v + 0.5f;
    return 0;
}
int64_t fabi_out_vec(int64_t v, struct FVec *out) {
    if (v < 0) return -5;
    out->x = (int)v;
    out->y = (int)v * 2;
    return 0;
}
static int fabi_slot = 9;
void *fabi_null_ptr(int64_t key) { return key > 0 ? (void *)&fabi_slot : 0; }
int64_t fabi_ptr_ok(void *p) { return p == (void *)&fabi_slot; }
void *fabi_get_ptr(int64_t x) { return x ? (void *)&fabi_slot : 0; }
void *fabi_ident_ptr(void *p) { return p; }
const char *fabi_null_str(int64_t key) { return key > 0 ? "yes" : 0; }
const char *fabi_direct_str(int64_t key) { return key == 2 ? "" : (key ? "yes" : 0); }
int64_t fabi_inout_ptr(void **p) { *p = (void *)0x1234; return 1; }
C
if ! "$TY" --backend=c "$T/ffi_abi.ty" --shim "$T/ffi_abi_shim.c" -o "$T/ffi_abi_c" >"$T/ffi_abi_c.build" 2>&1; then
    echo "FAIL llvm-backend ffi_abi: C build failed" >&2
    cat "$T/ffi_abi_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/ffi_abi.ty" --shim "$T/ffi_abi_shim.c" -o "$T/ffi_abi_ll" >"$T/ffi_abi_ll.build" 2>&1; then
    echo "FAIL llvm-backend ffi_abi: LLVM build failed" >&2
    cat "$T/ffi_abi_ll.build" >&2
    bad=1
else
    "$T/ffi_abi_c" >"$T/ffi_abi_c.out" 2>"$T/ffi_abi_c.err"; rc_c=$?
    "$T/ffi_abi_ll" >"$T/ffi_abi_ll.out" 2>"$T/ffi_abi_ll.err"; rc_ll=$?
    ok=1
    if [ "$rc_c" != "$rc_ll" ]; then
        echo "FAIL llvm-backend ffi_abi: exit C=$rc_c LLVM=$rc_ll" >&2
        ok=0
    fi
    if ! cmp -s "$T/ffi_abi_c.out" "$T/ffi_abi_ll.out"; then
        echo "FAIL llvm-backend ffi_abi: stdout differs" >&2
        diff -u "$T/ffi_abi_c.out" "$T/ffi_abi_ll.out" | head -30 >&2
        ok=0
    fi
    if ! cmp -s "$T/ffi_abi_c.err" "$T/ffi_abi_ll.err"; then
        echo "FAIL llvm-backend ffi_abi: stderr differs" >&2
        diff -u "$T/ffi_abi_c.err" "$T/ffi_abi_ll.err" | head -30 >&2
        ok=0
    fi
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    else
        bad=1
    fi
fi
if ! "$TY" --backend=c "$T/ffi_abi_trap.ty" --shim "$T/ffi_abi_shim.c" -o "$T/ffi_abi_trap_c" >"$T/ffi_abi_trap_c.build" 2>&1 ||
        ! "$TY" --backend=llvm "$T/ffi_abi_trap.ty" --shim "$T/ffi_abi_shim.c" -o "$T/ffi_abi_trap_ll" >"$T/ffi_abi_trap_ll.build" 2>&1; then
    echo "FAIL llvm-backend ffi_abi_trap: build failed" >&2
    cat "$T/ffi_abi_trap_c.build" "$T/ffi_abi_trap_ll.build" >&2
    bad=1
else
    "$T/ffi_abi_trap_c" >"$T/ffi_abi_trap_c.out" 2>"$T/ffi_abi_trap_c.err"; rc_c=$?
    "$T/ffi_abi_trap_ll" >"$T/ffi_abi_trap_ll.out" 2>"$T/ffi_abi_trap_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/ffi_abi_trap_c.out" "$T/ffi_abi_trap_ll.out" ||
            ! cmp -s "$T/ffi_abi_trap_c.err" "$T/ffi_abi_trap_ll.err"; then
        echo "FAIL llvm-backend ffi_abi_trap: C vs LLVM mismatch" >&2
        diff -u "$T/ffi_abi_trap_c.err" "$T/ffi_abi_trap_ll.err" | head -20 >&2
        bad=1
    elif ! grep -q "callee returned a pointer outside the caller's buffer" "$T/ffi_abi_trap_ll.err"; then
        echo "FAIL llvm-backend ffi_abi_trap: expected inout bytes commit trap missing" >&2
        cat "$T/ffi_abi_trap_ll.err" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# C callbacks: a named Tycho function whose scalar/ptr signature is C-ABI stable
# crosses as a raw function pointer (no closure pair), with int/float/f32/bool/
# ptr params and results plus repeated calls through the host shim.
cat > "$T/ffi_callback.ty" <<'TY'
fn inc(x: int) -> int:
    return x + 1

fn dec(x: int) -> int:
    return x - 2

fn add2(x: int, y: int) -> int:
    return x * 10 + y

fn dbl(x: float) -> float:
    return x * 2.0

fn f32half(x: f32) -> f32:
    return x * 0.5

fn bnot(b: bool) -> bool:
    return not b

fn peq(p: ptr) -> ptr:
    return p

extern fn apply_cb(f: fn(int) -> int, x: int) -> int
extern fn fold_cb(f: fn(int) -> int, n: int) -> int
extern fn apply2(f: fn(int, int) -> int, a: int, b: int) -> int
extern fn apply_f(f: fn(float) -> float, x: float) -> float
extern fn apply_f32(f: fn(f32) -> f32, x: f32) -> f32
extern fn apply_b(f: fn(bool) -> bool, b: bool) -> bool
extern fn same_ptr(f: fn(ptr) -> ptr, p: ptr) -> ptr

fn main():
    println(str(apply_cb(inc, 4)) + " " + str(apply_cb(dec, 10)))
    println(str(fold_cb(inc, 10)))
    println(str(apply2(add2, 3, 4)))
    println(str(apply_f(dbl, 1.5)))
    println(str(apply_f32(f32half, to_f32(3.0))))
    println(str(apply_b(bnot, false)) + " " + str(apply_b(bnot, true)))
    p := to_ptr(12345)
    println(str(is_null(same_ptr(peq, p))) + " " + str(is_null(same_ptr(peq, null))))
TY
cat > "$T/ffi_callback_shim.c" <<'C'
#include <stdint.h>
typedef long long (*cbi)(long long);
typedef long long (*cbi2)(long long, long long);
long long apply_cb(cbi f, long long x) { return f(x); }
long long fold_cb(cbi f, long long n) { long long s = 0; for (long long i = 0; i < n; i++) s += f(i); return s; }
long long apply2(cbi2 f, long long a, long long b) { return f(a, b); }
typedef double (*cbf)(double);
double apply_f(cbf f, double x) { return f(x); }
typedef float (*cbf32)(float);
float apply_f32(cbf32 f, float x) { return f(x); }
typedef int (*cbb)(int);
int apply_b(cbb f, int b) { return f(b); }
typedef void *(*cbp)(void *);
void *same_ptr(cbp f, void *p) { return f(p); }
C
if ! "$TY" --backend=c "$T/ffi_callback.ty" --shim "$T/ffi_callback_shim.c" -o "$T/ffi_callback_c" >"$T/ffi_callback_c.build" 2>&1; then
    echo "FAIL llvm-backend ffi_callback: C build failed" >&2
    cat "$T/ffi_callback_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/ffi_callback.ty" --shim "$T/ffi_callback_shim.c" -o "$T/ffi_callback_ll" >"$T/ffi_callback_ll.build" 2>&1; then
    echo "FAIL llvm-backend ffi_callback: LLVM build failed" >&2
    cat "$T/ffi_callback_ll.build" >&2
    bad=1
else
    "$T/ffi_callback_c" >"$T/ffi_callback_c.out" 2>"$T/ffi_callback_c.err"; rc_c=$?
    "$T/ffi_callback_ll" >"$T/ffi_callback_ll.out" 2>"$T/ffi_callback_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/ffi_callback_c.out" "$T/ffi_callback_ll.out" ||
            ! cmp -s "$T/ffi_callback_c.err" "$T/ffi_callback_ll.err"; then
        echo "FAIL llvm-backend ffi_callback: C vs LLVM mismatch" >&2
        diff -u "$T/ffi_callback_c.out" "$T/ffi_callback_ll.out" | head -20 >&2
        diff -u "$T/ffi_callback_c.err" "$T/ffi_callback_ll.err" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# Typed C handles: opaque pointer resources freed by their declared extern
# destructor exactly once at scope exit or explicit close(h), with null-guarded
# finalizers and is_null/borrow support.
cat > "$T/ffi_handle.ty" <<'TY'
handle Res:
    free: hd_close
extern fn hd_open(id: int) -> Res
extern fn hd_use(h: Res) -> int
extern fn hd_close(h: Res) -> int
extern fn hd_live() -> int

fn use_param(h: Res) -> int:
    return hd_use(h)

fn use_auto():
    r := hd_open(7)
    println("auto=" + str(use_param(r)) + " live=" + str(hd_live()))

fn use_close():
    r := hd_open(9)
    println("close_use=" + str(hd_use(r)))
    close(r)
    println("after=" + str(hd_live()))

fn use_branch(c: bool):
    r := hd_open(11)
    if c:
        close(r)
    println("branch=" + str(is_null(r)) + " live=" + str(hd_live()))

fn main():
    use_auto()
    println("after_auto=" + str(hd_live()))
    use_close()
    use_branch(true)
    use_branch(false)
    println("final=" + str(hd_live()))
TY
cat > "$T/ffi_handle_shim.c" <<'C'
#include <stdlib.h>
typedef struct { long long id; } HdRes;
static long long hd_live_n = 0;
void *hd_open(long long id) { HdRes *r = (HdRes *)malloc(sizeof(HdRes)); r->id = id; hd_live_n++; return r; }
long long hd_use(void *h) { return ((HdRes *)h)->id; }
long long hd_close(void *h) { if (!h) return -1; hd_live_n--; free(h); return 0; }
long long hd_live(void) { return hd_live_n; }
C
if ! "$TY" --backend=c "$T/ffi_handle.ty" --shim "$T/ffi_handle_shim.c" -o "$T/ffi_handle_c" >"$T/ffi_handle_c.build" 2>&1; then
    echo "FAIL llvm-backend ffi_handle: C build failed" >&2
    cat "$T/ffi_handle_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/ffi_handle.ty" --shim "$T/ffi_handle_shim.c" -o "$T/ffi_handle_ll" >"$T/ffi_handle_ll.build" 2>&1; then
    echo "FAIL llvm-backend ffi_handle: LLVM build failed" >&2
    cat "$T/ffi_handle_ll.build" >&2
    bad=1
else
    "$T/ffi_handle_c" >"$T/ffi_handle_c.out" 2>"$T/ffi_handle_c.err"; rc_c=$?
    "$T/ffi_handle_ll" >"$T/ffi_handle_ll.out" 2>"$T/ffi_handle_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/ffi_handle_c.out" "$T/ffi_handle_ll.out" ||
            ! cmp -s "$T/ffi_handle_c.err" "$T/ffi_handle_ll.err"; then
        echo "FAIL llvm-backend ffi_handle: C vs LLVM mismatch" >&2
        diff -u "$T/ffi_handle_c.out" "$T/ffi_handle_ll.out" | head -20 >&2
        diff -u "$T/ffi_handle_c.err" "$T/ffi_handle_ll.err" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# Package-prefixed enum names print with the package prefix, as C does.
mkdir -p "$T/pkglib/lib"
cat > "$T/pkglib/lib/lib.ty" <<'TY'
package lib
enum Color:
    Red
    Blue(int)
fn show(c: Color) -> string:
    return str(c)
TY
cat > "$T/pkglib/main.ty" <<'TY'
package main
import "lib"
fn main():
    println(lib.show(lib.Red))
    println(lib.show(lib.Blue(3)))
TY
if ! "$TY" --backend=c "$T/pkglib/main.ty" -o "$T/pkg_c" >"$T/pkg_c.build" 2>&1 ||
        ! "$TY" --backend=llvm "$T/pkglib/main.ty" -o "$T/pkg_ll" >"$T/pkg_ll.build" 2>&1; then
    echo "FAIL llvm-backend pkg_enum_str: build failed" >&2
    cat "$T/pkg_c.build" "$T/pkg_ll.build" >&2
    bad=1
elif [ "$("$T/pkg_c")" != "$(printf 'lib__Red\nlib__Blue(3)')" ] ||
        [ "$("$T/pkg_c")" != "$("$T/pkg_ll")" ]; then
    echo "FAIL llvm-backend pkg_enum_str: output differs" >&2
    bad=1
else
    pass=$((pass + 1))
fi

# Corelib math/fmath/result/string helpers over scalar and generic
# instances, with a real package declaration and imports.
mkdir -p "$T/corelib_builtin_breadth"
cat > "$T/corelib_builtin_breadth/main.ty" <<'TY'
package main
import "core:math"
import "core:fmath"
import "core:result"
import "core:strings"

fn main():
    println(str(math.min(3, 7)) + " " + str(math.max(3, 7)) + " " +
        str(math.clamp(9, 1, 5)) + " " + str(math.abs(-9)))
    println(str(math.min(2.5, 1.5)) + " " + math.max("pear", "fig") + " " +
        math.clamp("m", "a", "z") + " " + str(math.gcd(1071, 462)) + " " +
        str(math.ipow(2, 8)) + " " + str(math.sign(0.0 - 2.5)))
    println(str(fmath.round(2.6)) + " " + str(fmath.round(0.0 - 2.6)) + " " +
        str(fmath.trunc(2.9)) + " " + str(fmath.lerp(2.0, 4.0, 0.25)) + " " +
        str(fmath.ceil_f32(to_f32(1.25))) + " " + str(fmath.sqrt_f32(to_f32(9.0))))
    r1: Result(int, string) = Ok(5)
    r2: Result(int, string) = Err("bad")
    println(str(result.unwrap_or(r1, -1)) + " " + str(result.unwrap_or(r2, -1)) + " " +
        str(result.is_ok(r1)) + " " + str(result.is_err(r2)) + " " +
        str(result.err_or(r2, "fallback")) + " " + str(result.map_err(r2, 42)))
    o1: Option(int) = Some(7)
    o2: Option(int) = None
    println(str(result.some_or(o1, -1)) + " " + str(result.some_or(o2, -1)) + " " +
        str(result.is_some(o1)) + " " + str(result.is_some(o2)))
    s := "  hello world  "
    println(strings.trim(s) + "|" + str(len(strings.trim(s))))
TY
if ! "$TY" --backend=c "$T/corelib_builtin_breadth/main.ty" -o "$T/cb_c" >"$T/cb_c.build" 2>&1; then
    echo "FAIL llvm-backend corelib_builtin_breadth: C build failed" >&2
    cat "$T/cb_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/corelib_builtin_breadth/main.ty" -o "$T/cb_ll" >"$T/cb_ll.build" 2>&1; then
    echo "FAIL llvm-backend corelib_builtin_breadth: LLVM build failed" >&2
    cat "$T/cb_ll.build" >&2
    bad=1
else
    "$T/cb_c" >"$T/cb_c.out" 2>"$T/cb_c.err"; rc_c=$?
    "$T/cb_ll" >"$T/cb_ll.out" 2>"$T/cb_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/cb_c.out" "$T/cb_ll.out" ||
            ! cmp -s "$T/cb_c.err" "$T/cb_ll.err"; then
        echo "FAIL llvm-backend corelib_builtin_breadth: C vs LLVM mismatch" >&2
        diff -u "$T/cb_c.out" "$T/cb_ll.out" | head -20 >&2
        diff -u "$T/cb_c.err" "$T/cb_ll.err" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# Corelib package with a C shim (`core:os` -> corelib/os/os_shim.c, which also
# references the optional memfs store): the LLVM driver must add the corelib
# include root, package shim sources and link flags exactly as the C path does,
# and the LLVM runtime weak memfs fallback must let the shim link.
mkdir -p "$T/corelib_os_pkg"
cat > "$T/corelib_os_pkg/main.ty" <<'TY'
package main
import "core:os"

fn main():
    match os.env("TYCHO_LLVM_PKG_TEST_MISSING"):
        Some(v): println("set=" + v)
        None: println("unset")
    println(str(os.is_windows()) + " " + str(os.is_macos()))
TY
if ! "$TY" --backend=c "$T/corelib_os_pkg/main.ty" -o "$T/os_pkg_c" >"$T/os_pkg_c.build" 2>&1; then
    echo "FAIL llvm-backend corelib_os_pkg: C build failed" >&2
    cat "$T/os_pkg_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/corelib_os_pkg/main.ty" -o "$T/os_pkg_ll" >"$T/os_pkg_ll.build" 2>&1; then
    echo "FAIL llvm-backend corelib_os_pkg: LLVM build failed" >&2
    cat "$T/os_pkg_ll.build" >&2
    bad=1
else
    env -u TYCHO_LLVM_PKG_TEST_MISSING "$T/os_pkg_c" >"$T/os_pkg_c.out" 2>"$T/os_pkg_c.err"; rc_c=$?
    env -u TYCHO_LLVM_PKG_TEST_MISSING "$T/os_pkg_ll" >"$T/os_pkg_ll.out" 2>"$T/os_pkg_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/os_pkg_c.out" "$T/os_pkg_ll.out" ||
            ! cmp -s "$T/os_pkg_c.err" "$T/os_pkg_ll.err"; then
        echo "FAIL llvm-backend corelib_os_pkg: C vs LLVM mismatch" >&2
        diff -u "$T/os_pkg_c.out" "$T/os_pkg_ll.out" | head -20 >&2
        diff -u "$T/os_pkg_c.err" "$T/os_pkg_ll.err" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# Vector lane-wise core:math min/max/clamp and inout UFCS methods: package
# fixtures live in their own directories so the temp-dir package stays pure.
mkdir -p "$T/vector_math" "$T/ufcs_inout"
cat > "$T/vector_math/main.ty" <<'TY'
package main
import "core:math"

fn main():
    a: vector[4]float = [1.0, 5.0, 0.0, 3.0]
    b: vector[4]float = [2.0, 2.0, 0.0, 4.0]
    hi := math.max(a, b)
    lo := math.min(a, b)
    cl := math.clamp(a, b, hi)
    println(str(lo) + " " + str(hi) + " " + str(cl))
    x: vector[4]int = [3, 0 - 2, 7, 0]
    y: vector[4]int = [1, 5, 7, 0 - 1]
    println(str(math.min(x, y)) + " " + str(math.max(x, y)) + " " + str(math.clamp(x, y, x)))
    u: vector[4]f32 = [1.0, 5.0, 0.0, 3.0]
    v: vector[4]f32 = [2.0, 2.0, 0.0, 4.0]
    println(str(math.min(u, v)) + " " + str(math.max(u, v)))
TY
if ! "$TY" --backend=c "$T/vector_math/main.ty" -o "$T/vm_c" >"$T/vm_c.build" 2>&1; then
    echo "FAIL llvm-backend vector_math: C build failed" >&2
    cat "$T/vm_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/vector_math/main.ty" -o "$T/vm_ll" >"$T/vm_ll.build" 2>&1; then
    echo "FAIL llvm-backend vector_math: LLVM build failed" >&2
    cat "$T/vm_ll.build" >&2
    bad=1
else
    "$T/vm_c" >"$T/vm_c.out" 2>"$T/vm_c.err"; rc_c=$?
    "$T/vm_ll" >"$T/vm_ll.out" 2>"$T/vm_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/vm_c.out" "$T/vm_ll.out" ||
            ! cmp -s "$T/vm_c.err" "$T/vm_ll.err"; then
        echo "FAIL llvm-backend vector_math: C vs LLVM mismatch" >&2
        diff -u "$T/vm_c.out" "$T/vm_ll.out" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
cat > "$T/ufcs_inout/main.ty" <<'TY'
package main
import "core:buffer"

fn main():
    buf := buffer.new()
    buf.write_u32_le(to_u32(1))
    buf.write_u32_le(to_u32(0x31464453))
    buf.write_byte(65)
    println(str(buffer.size(buf)))
TY
if ! "$TY" --backend=c "$T/ufcs_inout/main.ty" -o "$T/ui_c" >"$T/ui_c.build" 2>&1; then
    echo "FAIL llvm-backend ufcs_inout: C build failed" >&2
    cat "$T/ui_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/ufcs_inout/main.ty" -o "$T/ui_ll" >"$T/ui_ll.build" 2>&1; then
    echo "FAIL llvm-backend ufcs_inout: LLVM build failed" >&2
    cat "$T/ui_ll.build" >&2
    bad=1
else
    "$T/ui_c" >"$T/ui_c.out" 2>"$T/ui_c.err"; rc_c=$?
    "$T/ui_ll" >"$T/ui_ll.out" 2>"$T/ui_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/ui_c.out" "$T/ui_ll.out" ||
            ! cmp -s "$T/ui_c.err" "$T/ui_ll.err"; then
        echo "FAIL llvm-backend ufcs_inout: C vs LLVM mismatch" >&2
        diff -u "$T/ui_c.out" "$T/ui_ll.out" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# Package function names that collide with an extern C symbol in another
# package (fmath.sin vs mesh's extern "m" fn sin) must still lower as Tycho
# calls, not extern declarations.
mkdir -p "$T/fmath_collision"
cat > "$T/fmath_collision/main.ty" <<'TY'
package main
import "core:fmath"
extern "m" fn sin(x: float) -> float
fn main():
    println(str(fmath.sin(0.5)) + " " + str(fmath.cos(0.5)))
TY
if ! "$TY" --backend=c "$T/fmath_collision/main.ty" -o "$T/fc_c" >"$T/fc_c.build" 2>&1; then
    echo "FAIL llvm-backend fmath_collision: C build failed" >&2
    cat "$T/fc_c.build" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/fmath_collision/main.ty" -o "$T/fc_ll" >"$T/fc_ll.build" 2>&1; then
    echo "FAIL llvm-backend fmath_collision: LLVM build failed" >&2
    cat "$T/fc_ll.build" >&2
    bad=1
else
    "$T/fc_c" >"$T/fc_c.out" 2>"$T/fc_c.err"; rc_c=$?
    "$T/fc_ll" >"$T/fc_ll.out" 2>"$T/fc_ll.err"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/fc_c.out" "$T/fc_ll.out" ||
            ! cmp -s "$T/fc_c.err" "$T/fc_ll.err"; then
        echo "FAIL llvm-backend fmath_collision: C vs LLVM mismatch" >&2
        diff -u "$T/fc_c.out" "$T/fc_ll.out" | head -20 >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi

# requires(cond) entry checks on the LLVM backend: valid calls pass, a violated
# precondition prints the C backend's first diagnostic line and exits 1.
mkdir -p "$T/req_llvm"
cat > "$T/req_llvm/main.ty" <<'TY'
requires(x >= 3) fn need(x: int) -> int:
    return x * 2

requires(i >= 0 and i < len(xs)) fn pick(xs: [int], i: int) -> int:
    return xs[i]

fn main():
    a := args()
    if len(a) > 1 and a[1] == "bad":
        println(str(need(0)))
    elif len(a) > 1 and a[1] == "bad2":
        xs := [1, 2]
        println(str(pick(xs, 5)))
    else:
        println(str(need(4)) + " " + str(pick([7, 8, 9], 1)))
TY
if ! "$TY" --backend=llvm "$T/req_llvm/main.ty" -o "$T/req_llvm/bin" >"$T/req_llvm/build.log" 2>&1; then
    echo "FAIL llvm-backend requires: LLVM build failed" >&2
    cat "$T/req_llvm/build.log" >&2
    bad=1
elif [ "$("$T/req_llvm/bin")" != "8 8" ]; then
    echo "FAIL llvm-backend requires: valid call output mismatch" >&2
    bad=1
else
    ok=1
    for mode in bad bad2; do
        rc=0
        "$T/req_llvm/bin" "$mode" >"$T/req_llvm/$mode.out" 2>"$T/req_llvm/$mode.err" || rc=$?
        if [ "$rc" != 1 ]; then
            echo "FAIL llvm-backend requires $mode: exit $rc, expected 1" >&2
            bad=1
            ok=0
        elif [ "$mode" = bad ] && ! grep -qF 'tycho: precondition failed at ' "$T/req_llvm/$mode.err"; then
            echo "FAIL llvm-backend requires $mode: missing diagnostic" >&2
            cat "$T/req_llvm/$mode.err" >&2
            bad=1
            ok=0
        elif [ "$mode" = bad ] && ! grep -qF 'requires(x >= 3)' "$T/req_llvm/$mode.err"; then
            echo "FAIL llvm-backend requires $mode: missing condition text" >&2
            cat "$T/req_llvm/$mode.err" >&2
            bad=1
            ok=0
        elif [ "$mode" = bad2 ] && ! grep -qF 'requires(i >= 0 and i < len(xs))' "$T/req_llvm/$mode.err"; then
            echo "FAIL llvm-backend requires $mode: missing condition text" >&2
            cat "$T/req_llvm/$mode.err" >&2
            bad=1
            ok=0
        fi
    done
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    fi
fi

# TYCHO_MEMFS=1 on the LLVM runtime: builtin and core:io file entry points run
# against the process-local in-memory store and match the real-fs twin.
mkdir -p "$T/memfs_llvm/stub" "$T/memfs_llvm/twin"
cat > "$T/memfs_llvm/main.ty" <<'TY'
package main
import "core:io"
fn main():
    println(str(write_file("a.txt", "hello")))
    println(read_file("a.txt"))
    println(str(write_file("b.txt", "x")))
    println(str(len(list_dir("."))))
    match io.write_text("c.txt", "core-io"):
        Ok(): println("w-ok")
        Err(_): println("w-err")
    match io.read_text("c.txt"):
        Ok(s): println("r:" + s)
        Err(_): println("r-err")
TY
if ! "$TY" --backend=llvm "$T/memfs_llvm/main.ty" -o "$T/memfs_llvm/bin" >"$T/memfs_llvm/build.log" 2>&1; then
    echo "FAIL llvm-backend memfs: LLVM build failed" >&2
    cat "$T/memfs_llvm/build.log" >&2
    bad=1
elif ! ( cd "$T/memfs_llvm/stub" && TYCHO_MEMFS=1 "$T/memfs_llvm/bin" >"$T/memfs_llvm/stub.out" 2>"$T/memfs_llvm/stub.err" ); then
    echo "FAIL llvm-backend memfs: stub run failed" >&2
    cat "$T/memfs_llvm/stub.err" >&2
    bad=1
elif ! ( cd "$T/memfs_llvm/twin" && env -u TYCHO_MEMFS "$T/memfs_llvm/bin" >"$T/memfs_llvm/twin.out" 2>"$T/memfs_llvm/twin.err" ); then
    echo "FAIL llvm-backend memfs: twin run failed" >&2
    cat "$T/memfs_llvm/twin.err" >&2
    bad=1
elif ! cmp -s "$T/memfs_llvm/stub.out" "$T/memfs_llvm/twin.out"; then
    echo "FAIL llvm-backend memfs: stub vs twin output differs" >&2
    diff -u "$T/memfs_llvm/twin.out" "$T/memfs_llvm/stub.out" >&2
    bad=1
elif [ -n "$(ls -A "$T/memfs_llvm/stub")" ]; then
    echo "FAIL llvm-backend memfs: stub run wrote real files" >&2
    ls -A "$T/memfs_llvm/stub" >&2
    bad=1
else
    pass=$((pass + 1))
fi

diff_pass=$pass

# Explicit loop unroll attributes lower into LLVM loop metadata (count N for
# unroll(N), unroll.disable for unroll(never)), distinct from the automatic
# flat-loop hint metadata.
if ! "$TY" --emit-llvm "$T/unroll_attrs.ty" >"$T/unroll_attrs.ll" 2>"$T/unroll_attrs.ll.err"; then
    echo "FAIL llvm-backend unroll_attrs: --emit-llvm failed" >&2
    cat "$T/unroll_attrs.ll.err" >&2
    bad=1
elif ! grep -qF 'llvm.loop.unroll.count", i32 7' "$T/unroll_attrs.ll" ||
        ! grep -qF 'llvm.loop.unroll.count", i32 2' "$T/unroll_attrs.ll" ||
        ! grep -qF 'llvm.loop.unroll.count", i32 3' "$T/unroll_attrs.ll" ||
        ! grep -qF 'llvm.loop.unroll.disable' "$T/unroll_attrs.ll"; then
    echo "FAIL llvm-backend unroll_attrs: loop metadata missing" >&2
    bad=1
else
    pass=$((pass + 1))
fi

if "$TY" --emit-llvm "$T/soa_nested.ty" >"$T/soa.ll" 2>/dev/null &&
        grep -qF '%Soa_0 = type { ptr, ptr, i64, i64 }' "$T/soa.ll" &&
        grep -qF '@ty_ll_buf_copy' "$T/soa.ll" &&
        grep -qF 'call ptr @ty_ll_buf_grow' "$T/soa.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: SoA IR contract missing" >&2
    bad=1
fi

# IR contract for the added features: enum/aggregate str helpers, array-slice
# runtime calls, and canonical C ABI declarations (sret/byval and scalar
# coercion) for externs.
if "$TY" --emit-llvm "$T/str_aggregates.ty" >"$T/str_h.ll" 2>/dev/null &&
        grep -q "define ptr @strH_" "$T/str_h.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: aggregate str IR lacks strH helper" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/array_slices.ty" >"$T/sl.ll" 2>/dev/null &&
        grep -q "declare void @ty_ll_arr_slice" "$T/sl.ll" &&
        grep -q "call void @ty_ll_arr_slice" "$T/sl.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: slice IR lacks the arr_slice runtime call" >&2
    bad=1
fi
if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then
    if "$TY" --emit-llvm "$T/ffi_edges.ty" >"$T/ffi.ll" 2>/dev/null &&
            grep -qF 'declare void @ffi_big(ptr sret(' "$T/ffi.ll" &&
            grep -qF 'declare void @ffi_big(ptr sret(%C_0) align 8, ptr)' "$T/ffi.ll" &&
            grep -qF 'declare [2 x i64] @ffi_small([2 x i64])' "$T/ffi.ll" &&
            grep -qF 'declare [2 x i64] @ffi_mix([2 x i64])' "$T/ffi.ll" &&
            grep -qF 'declare i32 @ffi_b1(i64)' "$T/ffi.ll" &&
            grep -qF 'declare [2 x double] @ffi_hfa2([2 x double])' "$T/ffi.ll"; then
        pass=$((pass + 1))
    else
        echo "FAIL llvm-backend: extern IR lacks canonical Darwin arm64 struct ABI declarations" >&2
        bad=1
    fi
elif "$TY" --emit-llvm "$T/ffi_edges.ty" >"$T/ffi.ll" 2>/dev/null &&
        grep -qF 'declare void @ffi_big(ptr sret(' "$T/ffi.ll" &&
        grep -qF 'declare { i64, i64 } @ffi_small(i64, i64)' "$T/ffi.ll" &&
        grep -qF 'declare i32 @ffi_b1(i32)' "$T/ffi.ll" &&
        grep -qF 'declare { double, double } @ffi_hfa2(double, double)' "$T/ffi.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: extern IR lacks canonical struct ABI declarations" >&2
    bad=1
fi
# IR ABI contract for the broader FFI surface: sized scalars/f32, bytes and
# array (ptr,len)/trailing out-param declarations, inout pointers, POD sized
# fields, and the runtime helpers that perform the bytes/array copies.
if "$TY" --emit-llvm "$T/ffi_abi.ty" >"$T/ffi_abi.ll" 2>/dev/null &&
        grep -qF 'declare i8 @fabi_u8(i8)' "$T/ffi_abi.ll" &&
        grep -qF 'declare i32 @fabi_i32(i32)' "$T/ffi_abi.ll" &&
        grep -qF 'declare float @fabi_f32(float)' "$T/ffi_abi.ll" &&
        grep -qF 'declare i64 @fabi_bsum(ptr, i64)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_brev(ptr, i64, ptr, ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_iota(i64, ptr, ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_dscale(ptr, i64, double, ptr, ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_mut_bytes(ptr, ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_inc_u32_arr(ptr, i64)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @fabi_mut_f32(ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare ptr @ty_ll_bytes_mutable(ptr)' "$T/ffi_abi.ll" &&
        grep -qF 'declare void @ty_ll_bytes_commit(ptr, ptr, ptr, i64)' "$T/ffi_abi.ll" &&
        grep -qF 'declare ptr @ty_ll_bytes_from_c(ptr, i64)' "$T/ffi_abi.ll" &&
        grep -qF 'declare ptr @ty_ll_arr_take(ptr, ptr, i64)' "$T/ffi_abi.ll" &&
        grep -qF 'call ptr @ty_ll_bytes_mutable' "$T/ffi_abi.ll" &&
        grep -qF 'call void @ty_ll_bytes_commit' "$T/ffi_abi.ll" &&
        grep -qF 'call ptr @ty_ll_arr_take' "$T/ffi_abi.ll"; then
    if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then
        if grep -qF 'declare i64 @fabi_vec_add(i64, i64)' "$T/ffi_abi.ll" &&
                grep -qF 'declare [2 x float] @fabi_f2_add([2 x float], [2 x float])' "$T/ffi_abi.ll"; then
            pass=$((pass + 1))
        else
            echo "FAIL llvm-backend: ffi_abi Darwin arm64 ABI declarations missing" >&2
            bad=1
        fi
    elif grep -qF 'declare i64 @fabi_vec_add(i64, i64)' "$T/ffi_abi.ll" &&
            grep -qF 'declare i64 @fabi_vec_sum(i64)' "$T/ffi_abi.ll" &&
            grep -qF 'declare <2 x float> @fabi_f2_add(<2 x float>, <2 x float>)' "$T/ffi_abi.ll" &&
            grep -qF '%C_0 = type { i32, i32 }' "$T/ffi_abi.ll"; then
        pass=$((pass + 1))
    else
        echo "FAIL llvm-backend: ffi_abi x86_64 SysV ABI declarations missing" >&2
        bad=1
    fi
else
    echo "FAIL llvm-backend: ffi_abi IR contract missing" >&2
    bad=1
fi

if "$TY" --emit-llvm "$T/map_basic.ty" >"$T/map.ll" 2>/dev/null &&
        grep -qF '%tycho_map = type { ptr, i32 }' "$T/map.ll" &&
        grep -qF '@ty_ll_map_new' "$T/map.ll" &&
        grep -qF '@map_0_put' "$T/map.ll" &&
        grep -qF '@map_0_eq' "$T/map.ll" &&
        grep -qF '@map_0_str' "$T/map.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: map IR contract missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/map_composite_keys.ty" >"$T/map_comp.ll" 2>/dev/null &&
        grep -qF 'declare void @ty_ll_map_hadd(ptr, i64, i64)' "$T/map_comp.ll" &&
        grep -qF 'declare i64 @ty_ll_map_hfind(ptr, i64, i64)' "$T/map_comp.ll" &&
        grep -qF '@ty_ll_map_hadd(ptr' "$T/map_comp.ll" &&
        grep -qF '@ty_ll_map_hfind(ptr' "$T/map_comp.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: composite map hash-index IR contract missing" >&2
    bad=1
fi

# Unsupported constructs must fail closed with a diagnostic naming the subset,
# and the default C backend must still build and run the same program.

# A callback value must be a named Tycho function (a function variable or
# closure has no C function pointer); the LLVM path fails closed with that
# diagnostic, while C also refuses it in the emitter.
cat > "$T/unsupported_ffi_cb.ty" <<'TY'
fn inc(x: int) -> int:
    return x + 1
extern fn apply_cb(f: fn(int) -> int, x: int) -> int
fn main():
    g := inc
    print(str(apply_cb(g, 4)) + "\n")
TY
if "$TY" --emit-llvm "$T/unsupported_ffi_cb.ty" >"$T/ucb.out" 2>"$T/ucb.err"; then
    echo "FAIL llvm-backend: --emit-llvm accepted a function-variable callback" >&2
    bad=1
elif ! grep -q "callback argument must be a named Tycho function" "$T/ucb.err"; then
    echo "FAIL llvm-backend: function-variable callback diagnostic missing" >&2
    cat "$T/ucb.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
# Typed handles are supported above; misuse checks (copy/reassign/capture/
# use-after-close/returned handles) are rejected earlier by the checker.

# A direct `Option(string)` extern return without `err=null` is part of the
# lowered FFI surface (nullable char*: NULL is None, empty string is Some(""));
# `ffi_abi` covers it against C, including NULL, empty and non-empty returns.

# CLI and textual IR contract.
mk meta <<'TY'
struct S:
    a: int
    b: u8

fn add(x: int, y: int) -> int:
    z := x + y
    return z

fn main():
    s := S(1, 2)
    t := 0
    for i := 0; i < 4; i += 1:
        t += i + s.a
    b := t > 6
    if b:
        println(str(t))
TY
if ! "$TY" --emit-llvm "$T/meta.ty" >"$T/meta.ll" 2>"$T/meta.err"; then
    echo "FAIL llvm-backend: --emit-llvm to stdout failed" >&2
    cat "$T/meta.err" >&2
    bad=1
else
    triple='target triple = "x86_64-unknown-linux-gnu"'
    if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ]; then
        triple='target triple = "arm64-apple-darwin"'
    fi
    for pat in 'target datalayout = "e-m:' "$triple" \
            'align 8' '%S_0 = type <{' '!llvm.loop !0' 'define i32 @main(i32 %argc, ptr %argv)' \
            '!2 = !{i32 0, i32 2}' '!range !2' '!dbg !' '!llvm.dbg.cu = !{' \
            '!llvm.module.flags = !{' '!DIFile(filename:' '!DISubprogram(' '!DILocation(line:' \
            '!DIBasicType(name: "int", size: 64, encoding: DW_ATE_signed)' \
            '!DIBasicType(name: "u8", size: 8, encoding: DW_ATE_unsigned)' \
            '!DICompositeType(tag: DW_TAG_structure_type, name: "S", size: 128, align: 64' \
            '!DIDerivedType(tag: DW_TAG_member, name: "f_a"' \
            '!DISubroutineType(types: !' \
            '!DILocalVariable(name: "h_x", arg: 1, scope: !' \
            '!DILocalVariable(name: "h_s", scope: !' \
            '!DILocalVariable(name: "h_i", scope: !' \
            'llvm.dbg.declare(metadata ptr %slot' \
            'declare void @llvm.dbg.value(metadata, metadata, metadata)' \
            'llvm.dbg.value(metadata i64' \
            '!tbaa !' '!{!"Tycho TBAA"}' \
            'attributes #0 = {' '"target-cpu"=' \
            'load i64, ptr %slot0, align 8' \
            'noalias nonnull ptr @ty_ll_alloc(i64)' \
            'declare void @llvm.dbg.declare(metadata, metadata, metadata)'; do
        if ! grep -qF "$pat" "$T/meta.ll"; then
            echo "FAIL llvm-backend: emitted IR lacks: $pat" >&2
            bad=1
        fi
    done
    if ! grep -qE '!DILocalVariable\(name: "h_z", scope: ![0-9]+, file: ![0-9]+, line: 6,' "$T/meta.ll"; then
        echo "FAIL llvm-backend: local declaration line metadata missing/wrong" >&2
        bad=1
    fi
    if ! grep -qF "source_filename = \"$T/meta.ty\"" "$T/meta.ll"; then
        echo "FAIL llvm-backend: emitted IR lacks stable source_filename" >&2
        bad=1
    elif grep -q "align 8" "$T/meta.ll"; then
        pass=$((pass + 1))
    fi
fi
if "$TY" --emit-llvm "$T/param_lines.ty" >"$T/param_lines.ll" 2>"$T/param_lines.err" &&
        grep -qE '!DILocalVariable\(name: "h_a", arg: 1, scope: ![0-9]+, file: ![0-9]+, line: 2,' "$T/param_lines.ll" &&
        grep -qE '!DILocalVariable\(name: "h_b", arg: 2, scope: ![0-9]+, file: ![0-9]+, line: 3,' "$T/param_lines.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: parameter declaration lines missing/wrong" >&2
    cat "$T/param_lines.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/block_scopes.ty" >"$T/block_scopes.ll" 2>"$T/block_scopes.err"; then
    bid=$(sed -n 's/^!\([0-9]*\) = !DILexicalBlock(scope: ![0-9]*, file: ![0-9]*, line: 3,.*/\1/p' "$T/block_scopes.ll" | head -1)
    aid=$(sed -n 's/.*!DILocalVariable(name: "h_a", scope: !\([0-9]*\),.*/\1/p' "$T/block_scopes.ll" | head -1)
    if [ -n "$bid" ] && [ "$aid" = "$bid" ] &&
            grep -qE "!DILocation\(line: 4, column: 0, scope: !$bid\)" "$T/block_scopes.ll" &&
            "$TY" --backend=llvm -g "$T/block_scopes.ty" -o "$T/block_scopes_g" >"$T/block_scopes_g.build" 2>&1 &&
            [ "$("$T/block_scopes_g")" = "4" ]; then
        pass=$((pass + 1))
    else
        echo "FAIL llvm-backend: lexical block scopes missing/wrong" >&2
        cat "$T/block_scopes.err" >&2
        bad=1
    fi
else
    echo "FAIL llvm-backend: block_scopes --emit-llvm failed" >&2
    cat "$T/block_scopes.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/branch_weights.ty" >"$T/branch_weights.ll" 2>"$T/branch_weights.err" &&
        grep -qF '!{!"branch_weights", i32 2000, i32 1}' "$T/branch_weights.ll" &&
        grep -qF '!{!"branch_weights", i32 1, i32 2000}' "$T/branch_weights.ll" &&
        [ "$(grep -c ', !prof !' "$T/branch_weights.ll")" -ge 3 ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: likely/unlikely branch-weight metadata missing" >&2
    cat "$T/branch_weights.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/fn_attrs_ll.ty" >"$T/fn_attrs_ll.ll" 2>"$T/fn_attrs_ll.err" &&
        grep -qE 'define internal i64 @h_[A-Za-z0-9_]+\(i64 %arg0\) alwaysinline' "$T/fn_attrs_ll.ll" &&
        [ "$(grep -cE 'define internal i64 @h_[A-Za-z0-9_]+\(i64 %arg0\) alwaysinline' "$T/fn_attrs_ll.ll")" -ge 2 ] &&
        grep -qE 'define internal i64 @h_[A-Za-z0-9_]+\(i64 %arg0\) noinline' "$T/fn_attrs_ll.ll" &&
        grep -qE 'define internal i64 @h_[A-Za-z0-9_]+\(i64 %arg0\) inlinehint cold' "$T/fn_attrs_ll.ll" &&
        grep -qE 'define internal i64 @h_[A-Za-z0-9_]+\(i64 %arg0\) noinline cold' "$T/fn_attrs_ll.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: function attribute metadata (inline/cold) missing" >&2
    cat "$T/fn_attrs_ll.err" >&2
    bad=1
fi
if mkdir -p "$T/irprof" &&
        "$TY" --emit-llvm "$T/pgo_ident.ty" -o "$T/pgo_ident_ir" >"$T/pgo_ident_emit.log" 2>&1 &&
        grep -qF "source_filename = \"$T/pgo_ident.ty\"" "$T/pgo_ident_ir.ll" &&
        clang -x ir -O0 -fprofile-generate="$T/irprof" -Wno-override-module \
            -S -emit-llvm "$T/pgo_ident_ir.ll" -o "$T/pgo_ident_clang.ll" >"$T/pgo_ident_clang.log" 2>&1 &&
        grep -qE 'profc_.*pgo_ident\.ty_h_[A-Za-z0-9_]+' "$T/pgo_ident_clang.ll" &&
        ! grep -qE 'profc_.*pgo_ident_ir\.ll_h_[A-Za-z0-9_]+' "$T/pgo_ident_clang.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: IR profile identity is not keyed by stable source_filename" >&2
    cat "$T/pgo_ident_emit.log" "$T/pgo_ident_clang.log" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_struct.ty" >"$T/tbaa_struct.ll" 2>"$T/tbaa_struct.err" &&
        grep -qE '!\{!"S:.*", ![0-9]+, i64 0, ![0-9]+, i64 8, ![0-9]+, i64 16\}' "$T/tbaa_struct.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_struct.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_struct.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 16\}' "$T/tbaa_struct.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: hierarchical struct-path TBAA metadata missing" >&2
    cat "$T/tbaa_struct.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_tuple.ty" >"$T/tbaa_tuple.ll" 2>"$T/tbaa_tuple.err" &&
        grep -qE '!\{!"T:tup\(int,int,float\)", ![0-9]+, i64 0, ![0-9]+, i64 8, ![0-9]+, i64 16\}' "$T/tbaa_tuple.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_tuple.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_tuple.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 16\}' "$T/tbaa_tuple.ll" &&
        [ "$(grep -c '!tbaa !' "$T/tbaa_tuple.ll")" -ge 6 ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: hierarchical tuple-path TBAA metadata missing" >&2
    cat "$T/tbaa_tuple.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_soa.ty" >"$T/tbaa_soa.ll" 2>"$T/tbaa_soa.err" &&
        grep -qE '!\{!"S:@S", ![0-9]+, i64 0, ![0-9]+, i64 8, ![0-9]+, i64 16\}' "$T/tbaa_soa.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_soa.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_soa.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 16\}' "$T/tbaa_soa.ll" &&
        [ "$(grep -cE 'load i64, ptr .*align 8, !tbaa !' "$T/tbaa_soa.ll")" -ge "5" ] &&
        [ "$(grep -cE 'store i64 .*align 8, !tbaa !' "$T/tbaa_soa.ll")" -ge "2" ] &&
        [ "$(grep -cE 'load ptr, ptr .*align 8, !tbaa !' "$T/tbaa_soa.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: SoA struct-path TBAA metadata missing" >&2
    cat "$T/tbaa_soa.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_struct_load.ty" >"$T/tbaa_struct_load.ll" 2>"$T/tbaa_struct_load.err" &&
        grep -qE '!\{!"S:@S", ![0-9]+, i64 0, ![0-9]+, i64 8, ![0-9]+, i64 16\}' "$T/tbaa_struct_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_struct_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_struct_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 16\}' "$T/tbaa_struct_load.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: struct field load path TBAA metadata missing" >&2
    cat "$T/tbaa_struct_load.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_struct_nested_load.ty" >"$T/tbaa_struct_nested_load.ll" 2>"$T/tbaa_struct_nested_load.err" &&
        grep -qE '!\{!"S:@Inner", ![0-9]+, i64 0, ![0-9]+, i64 8\}' "$T/tbaa_struct_nested_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_struct_nested_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_struct_nested_load.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: nested struct field load path TBAA metadata missing" >&2
    cat "$T/tbaa_struct_nested_load.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_array_struct_load.ty" >"$T/tbaa_array_struct_load.ll" 2>"$T/tbaa_array_struct_load.err" &&
        grep -qE '!\{!"S:@S", ![0-9]+, i64 0, ![0-9]+, i64 8\}' "$T/tbaa_array_struct_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 0\}' "$T/tbaa_array_struct_load.ll" &&
        grep -qE '!\{![0-9]+, ![0-9]+, i64 8\}' "$T/tbaa_array_struct_load.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: array struct field load path TBAA metadata missing" >&2
    cat "$T/tbaa_array_struct_load.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/map_struct_field.ty" >"$T/map_struct_field.ll" 2>"$T/map_struct_field.err" &&
        grep -qF 'call ptr @ty_ll_map_valptr' "$T/map_struct_field.ll" &&
        ! grep -qF 'call %S_0 @map_0_get' "$T/map_struct_field.ll" &&
        [ "$(grep -cE 'load (i64|double), ptr .*align 1, !tbaa !' "$T/map_struct_field.ll")" -ge "6" ] &&
        ! grep -qE '(load|store) %S_0[ ,].*!tbaa !' "$T/map_struct_field.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: map struct field direct load TBAA metadata missing" >&2
    cat "$T/map_struct_field.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/map_tuple_field.ty" >"$T/map_tuple_field.ll" 2>"$T/map_tuple_field.err" &&
        grep -qF 'call ptr @ty_ll_map_valptr' "$T/map_tuple_field.ll" &&
        ! grep -qF 'call %T_0 @map_0_get' "$T/map_tuple_field.ll" &&
        [ "$(grep -cE 'load (i64|double), ptr .*align 1, !tbaa !' "$T/map_tuple_field.ll")" -ge "4" ] &&
        ! grep -qE '(load|store) %T_0[ ,].*!tbaa !' "$T/map_tuple_field.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: map tuple field direct load TBAA metadata missing" >&2
    cat "$T/map_tuple_field.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_helper_scalar.ty" >"$T/tbaa_helper_scalar.ll" 2>"$T/tbaa_helper_scalar.err" &&
        grep -qE '^define ptr @clone_[0-9]+\(' "$T/tbaa_helper_scalar.ll" &&
        [ "$(grep -cE 'load i64, ptr .*align 1, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 5 ] &&
        [ "$(grep -cE 'store i64 .*align 1, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 2 ] &&
        [ "$(grep -cE 'load ptr, ptr .*align 1, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 1 ] &&
        [ "$(grep -cE 'store ptr .*align 1, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 1 ] &&
        [ "$(grep -cE 'load ptr, ptr .*align 8, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 8 ] &&
        [ "$(grep -cE 'store ptr .*align 8, !tbaa !' "$T/tbaa_helper_scalar.ll")" -ge 8 ] &&
        ! grep -qE '(load|store) %S_[0-9]+[ ,].*!tbaa !' "$T/tbaa_helper_scalar.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: scalar helper TBAA metadata missing or aggregate element tagged" >&2
    cat "$T/tbaa_helper_scalar.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_helper_extra.ty" >"$T/tbaa_helper_extra.ll" 2>"$T/tbaa_helper_extra.err" &&
        grep -qE '^define i1 @eqE_' "$T/tbaa_helper_extra.ll" &&
        grep -qE 'define internal ptr @ty_spawn_' "$T/tbaa_helper_extra.ll" &&
        grep -qE 'define internal ptr @ty_parfor_' "$T/tbaa_helper_extra.ll" &&
        [ "$(grep -cE 'load i64, ptr .*align 1, !tbaa !' "$T/tbaa_helper_extra.ll")" -ge "10" ] &&
        [ "$(grep -cE 'store i64 .*align 1, !tbaa !' "$T/tbaa_helper_extra.ll")" -ge "8" ] &&
        [ "$(grep -cE 'load double, ptr .*align 1, !tbaa !' "$T/tbaa_helper_extra.ll")" -ge "1" ] &&
        ! grep -qE '(load|store) %S_[0-9]+[ ,].*!tbaa !' "$T/tbaa_helper_extra.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: extra helper scalar TBAA metadata missing or aggregate element tagged" >&2
    cat "$T/tbaa_helper_extra.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/tbaa_helper_more.ty" >"$T/tbaa_helper_more.ll" 2>"$T/tbaa_helper_more.err" &&
        grep -qE 'define ptr @map_[0-9]+_slot\(' "$T/tbaa_helper_more.ll" &&
        [ "$(grep -cE 'store i32 .*align 4, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "2" ] &&
        [ "$(grep -cE 'store i64 .*align 8, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "2" ] &&
        [ "$(grep -cE 'load i64, ptr .*align 1, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "1" ] &&
        [ "$(grep -cE 'store ptr .*align 1, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "1" ] &&
        [ "$(grep -cE 'load i8, ptr .*align 1, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "1" ] &&
        [ "$(grep -cE 'load i64, ptr .*align 8, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "1" ] &&
        [ "$(grep -cE 'store i64 .*align 8, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "1" ] &&
        grep -qE 'load ptr, ptr %mvp, align 8, !tbaa !' "$T/tbaa_helper_more.ll" &&
        [ "$(grep -cE 'store ptr .*align 8, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "7" ] &&
        [ "$(grep -cE 'load ptr, ptr .*align 8, !tbaa !' "$T/tbaa_helper_more.ll")" -ge "8" ] &&
        ! grep -qE '(load|store) %tycho_(arr|map)[ ,].*!tbaa !' "$T/tbaa_helper_more.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: extra map/channel/slice scalar TBAA missing or aggregate copy tagged" >&2
    cat "$T/tbaa_helper_more.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/helper_dbg.ty" >"$T/helper_dbg.ll" 2>"$T/helper_dbg.err" &&
        grep -qE '!DISubprogram\(name: "clone_[0-9]+"' "$T/helper_dbg.ll" &&
        grep -qE '!DISubprogram\(name: "strH_[0-9]+"' "$T/helper_dbg.ll" &&
        grep -qE '!DISubprogram\(name: "map_[0-9]+_find"' "$T/helper_dbg.ll" &&
        grep -qE '!DISubprogram\(name: "fnref_[0-9]+"' "$T/helper_dbg.ll" &&
        grep -qE '!DISubprogram\(name: "ty_spawn_[0-9]+"' "$T/helper_dbg.ll" &&
        grep -qE '!DISubprogram\(name: "ty_parfor_[0-9]+"' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@clone_[0-9]+\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@strH_[0-9]+\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@map_[0-9]+_find\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@fnref_[0-9]+\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@ty_spawn_[0-9]+\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll" &&
        grep -qE 'define .*@ty_parfor_[0-9]+\(.*\)( #[0-9]+)? !dbg ![0-9]+' "$T/helper_dbg.ll"; then
    cid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "clone_[0-9]*".*/\1/p' "$T/helper_dbg.ll" | head -1)
    mid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "map_[0-9]*_find".*/\1/p' "$T/helper_dbg.ll" | head -1)
    sid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "strH_[0-9]*".*/\1/p' "$T/helper_dbg.ll" | head -1)
    fid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "fnref_[0-9]*".*/\1/p' "$T/helper_dbg.ll" | head -1)
    tid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "ty_spawn_[0-9]*".*/\1/p' "$T/helper_dbg.ll" | head -1)
    pid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "ty_parfor_[0-9]*".*/\1/p' "$T/helper_dbg.ll" | head -1)
    wid=$(sed -n 's/^!\([0-9]*\) = distinct !DISubprogram(name: "main", linkageName: "main".*/\1/p' "$T/helper_dbg.ll" | head -1)
    if [ -n "$cid" ] && [ -n "$mid" ] && [ -n "$sid" ] && [ -n "$fid" ] &&
            [ -n "$tid" ] && [ -n "$pid" ] && [ -n "$wid" ] &&
            grep -qE 'DISubprogram\(name: "clone_[0-9]+".* line: [1-9][0-9]*, type:' "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$cid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$mid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$sid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$fid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$tid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$pid\)" "$T/helper_dbg.ll" &&
            grep -qE "!DILocation\(line: [1-9][0-9]*, column: 0, scope: !$wid\)" "$T/helper_dbg.ll"; then
        if "$TY" --backend=llvm -g "$T/helper_dbg.ty" -o "$T/helper_dbg_g" >"$T/helper_dbg_g.build" 2>&1 &&
                ! grep -q "invalid debug info" "$T/helper_dbg_g.build" &&
                "$T/helper_dbg_g" >"$T/helper_dbg_g.out" 2>"$T/helper_dbg_g.err" &&
                cmp -s "$T/helper_dbg_c.out" "$T/helper_dbg_g.out" &&
                cmp -s "$T/helper_dbg_c.err" "$T/helper_dbg_g.err"; then
            pass=$((pass + 1))
        else
            echo "FAIL llvm-backend: helper debug -g build/output invalid" >&2
            cat "$T/helper_dbg_g.build" >&2
            bad=1
        fi
    else
        echo "FAIL llvm-backend: helper source-line attribution missing" >&2
        bad=1
    fi
else
    echo "FAIL llvm-backend: synthetic helper debug scopes missing" >&2
    cat "$T/helper_dbg.err" >&2
    bad=1
fi
# Debug type DIE breadth (arrays, fixed arrays, packed structs, newtypes,
# tuples, named enums) and enum tag range metadata.
if ! "$TY" --emit-llvm "$T/aggregates.ty" >"$T/agg_dbg.ll" 2>"$T/agg_dbg.err" ||
        ! "$TY" --emit-llvm "$T/tuples.ty" >"$T/tup_dbg.ll" 2>"$T/tup_dbg.err" ||
        ! "$TY" --emit-llvm "$T/enums_match.ty" >"$T/enum_dbg.ll" 2>"$T/enum_dbg.err"; then
    echo "FAIL llvm-backend: debug type IR emission failed" >&2
    cat "$T/agg_dbg.err" "$T/tup_dbg.err" "$T/enum_dbg.err" >&2
    bad=1
else
    ok=1
    for pat in '!DICompositeType(tag: DW_TAG_structure_type, name: "arr(@Pt)"' \
            '!DICompositeType(tag: DW_TAG_structure_type, name: "fix(3,int)"' \
            '!DICompositeType(tag: DW_TAG_structure_type, name: "Box"' \
            '!DIDerivedType(tag: DW_TAG_typedef, name: "Id"' \
            '!DIDerivedType(tag: DW_TAG_typedef, name: "Meters"' \
            '!DIDerivedType(tag: DW_TAG_member, name: "f_pt"'; do
        if ! grep -qF "$pat" "$T/agg_dbg.ll"; then
            echo "FAIL llvm-backend: aggregate debug IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    for pat in '!DICompositeType(tag: DW_TAG_structure_type, name: "tup(int,string,float,bool)"' \
            '!DIDerivedType(tag: DW_TAG_member, name: "1"'; do
        if ! grep -qF "$pat" "$T/tup_dbg.ll"; then
            echo "FAIL llvm-backend: tuple debug IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    for pat in '!{i32 0, i32 5}' '!{i8 0, i8 3}' '!range !'; do
        if ! grep -qF "$pat" "$T/enum_dbg.ll"; then
            echo "FAIL llvm-backend: enum tag range IR lacks: $pat" >&2
            bad=1
            ok=0
        fi
    done
    if [ "$ok" = 1 ]; then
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
# Closure / function-value IR contracts: fat descriptor type, per-lambda env
# types and allocation, named-function adapters, indirect-call null guard and
# the array-capture deep-clone helper.
mk fnmeta <<'TY'
fn inc(x: int) -> int:
    return x + 1

fn main():
    n := 3
    xs := [1, 2]
    f := fn(x: int) -> int: x + n + len(xs)
    c := true
    g: fn(int) -> int = if c:
        inc
    else:
        inc
    println(str(f(2)) + " " + str(g(4)) + " " + str(len(xs)))
TY
if ! "$TY" --emit-llvm "$T/fnmeta.ty" >"$T/fnmeta.ll" 2>"$T/fnmeta.err"; then
    echo "FAIL llvm-backend: --emit-llvm closure IR failed" >&2
    cat "$T/fnmeta.err" >&2
    bad=1
else
    for pat in '%tycho_fn = type { ptr, i64, i64 }' 'ptr %env' '%Env_' \
            '@fnref_' '@ty_ll_arr_clone' '@clone_' '@ty_ll_fn_null_die' \
            'getelementptr (%Env_'; do
        if ! grep -qF "$pat" "$T/fnmeta.ll"; then
            echo "FAIL llvm-backend: closure IR lacks: $pat" >&2
            bad=1
        fi
    done
    pass=$((pass + 1))
fi
# The null-function runtime trap prints the C runtime's exact message and
# exits non-zero (source programs reach a null fn through a map miss; the
# map_null_fn differential case and the emitted IR guard check it).
if clang -x c -O0 -o "$T/nullfn_rt" -x c - "$ROOT/runtime/tycho_llvm_rt.c" -lm <<'C' 2>"$T/nullfn_rt.build"
extern void ty_ll_fn_null_die(void);
int main(void) { ty_ll_fn_null_die(); return 0; }
C
then
    "$T/nullfn_rt" >"$T/nullfn_rt.out" 2>"$T/nullfn_rt.err"; rc=$?
    if [ "$rc" != 1 ] || [ "$(cat "$T/nullfn_rt.err")" != "tycho: call of a null function value" ]; then
        echo "FAIL llvm-backend: null-function trap helper mismatch" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
else
    echo "FAIL llvm-backend: could not build null-function trap helper" >&2
    cat "$T/nullfn_rt.build" >&2
    bad=1
fi
# Debug flag parity: C, LLVM and LLVM -g (and C -g) builds must all run and
# agree byte-for-byte, and -g must not change the program output.
if ! "$TY" --backend=c "$T/meta.ty" -o "$T/meta_c" >"$T/meta_c.build" 2>&1 ||
        [ "$("$T/meta_c")" != "10" ]; then
    echo "FAIL llvm-backend: C meta fixture did not build and run" >&2
    bad=1
elif ! "$TY" --backend=llvm "$T/meta.ty" -o "$T/meta_ll" >"$T/meta_ll.build" 2>&1; then
    echo "FAIL llvm-backend: LLVM meta fixture did not build" >&2
    cat "$T/meta_ll.build" >&2
    bad=1
elif ! "$TY" --backend=llvm -g "$T/meta.ty" -o "$T/meta_g" >"$T/meta_g.build" 2>&1; then
    echo "FAIL llvm-backend: --backend=llvm -g did not build" >&2
    cat "$T/meta_g.build" >&2
    bad=1
elif ! "$TY" --backend=c -g "$T/meta.ty" -o "$T/meta_cg" >"$T/meta_cg.build" 2>&1; then
    echo "FAIL llvm-backend: C -g did not build" >&2
    cat "$T/meta_cg.build" >&2
    bad=1
else
    "$T/meta_c" >"$T/meta_c.out" 2>"$T/meta_c.err"; rc_c=$?
    "$T/meta_ll" >"$T/meta_ll.out" 2>"$T/meta_ll.err"; rc_ll=$?
    "$T/meta_g" >"$T/meta_g.out" 2>"$T/meta_g.err"; rc_g=$?
    "$T/meta_cg" >"$T/meta_cg.out" 2>"$T/meta_cg.err"; rc_cg=$?
    if [ "$(cat "$T/meta_g.out")" != "10" ] ||
            [ "$rc_c" != "$rc_ll" ] || [ "$rc_c" != "$rc_g" ] || [ "$rc_c" != "$rc_cg" ] ||
            ! cmp -s "$T/meta_c.out" "$T/meta_ll.out" ||
            ! cmp -s "$T/meta_c.out" "$T/meta_g.out" ||
            ! cmp -s "$T/meta_c.out" "$T/meta_cg.out" ||
            ! cmp -s "$T/meta_c.err" "$T/meta_ll.err" ||
            ! cmp -s "$T/meta_c.err" "$T/meta_g.err" ||
            ! cmp -s "$T/meta_c.err" "$T/meta_cg.err"; then
        echo "FAIL llvm-backend: -g/LLVM debug parity mismatch" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
# User pointer facts: by-ref inout parameters are nonnull and noalias
# (disjoint checker roots, scalar-only signature); the module read-only inout
# fixed point marks never-mutated inout params readonly.
cat > "$T/userptr.ty" <<'TY'
fn peek(n: inout int) -> int:
    return n + 1

fn bump(n: inout int) -> int:
    n += 1
    return n

fn main():
    x := 4
    println(str(peek(&x)) + " " + str(bump(&x)))
TY
if "$TY" --emit-llvm "$T/userptr.ty" >"$T/userptr.ll" 2>"$T/userptr.ll.err" &&
        grep -qF 'ptr noalias nonnull readonly %arg0' "$T/userptr.ll" &&
        grep -qF 'ptr noalias nonnull %arg0' "$T/userptr.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-backend: user pointer nonnull/readonly attributes missing" >&2
    cat "$T/userptr.ll.err" >&2
    bad=1
fi
# Target hooks: --native/--target surface cc1 target-cpu/target-features as
# function attributes; the LLVM build still runs the same program.
if ! "$TY" --emit-llvm --native "$T/meta.ty" >"$T/nat.ll" 2>"$T/nat.err"; then
    echo "FAIL llvm-backend: --emit-llvm --native failed" >&2
    cat "$T/nat.err" >&2
    bad=1
else
    ok=1
    if ! grep -qF 'attributes #0 = {' "$T/nat.ll" ||
            ! grep -qF '"target-cpu"=' "$T/nat.ll"; then
        echo "FAIL llvm-backend: --native IR lacks target-cpu attributes" >&2
        bad=1
        ok=0
    fi
    if clang -### -c -x c /dev/null -march=native 2>&1 | grep -q -- '-target-feature' &&
            ! grep -qF '"target-features"="+' "$T/nat.ll"; then
        echo "FAIL llvm-backend: --native IR lacks target-features attributes" >&2
        bad=1
        ok=0
    fi
    if [ "$ok" = 1 ]; then
        pass=$((pass + 1))
    fi
fi
GCCBIN=$(command -v gcc 2>/dev/null || true)
if [ -n "$GCCBIN" ] && "$GCCBIN" --version 2>/dev/null | grep -q GCC; then
    TYABS=$(cd "$(dirname "$TY")" && pwd)/$(basename "$TY")
    if PATH=/nonexistent "$TYABS" --emit-llvm --cc "$GCCBIN" --target x86-64-v3 "$T/meta.ty" >"$T/gcc_tgt.ll" 2>"$T/gcc_tgt.err" &&
            grep -qF '"target-cpu"="x86-64-v3"' "$T/gcc_tgt.ll"; then
        pass=$((pass + 1))
    else
        echo "FAIL llvm-backend: non-clang target query fallback missing" >&2
        cat "$T/gcc_tgt.err" >&2
        bad=1
    fi
fi
if clang -march=native -E -x c /dev/null -o /dev/null 2>/dev/null; then
    if ! "$TY" --backend=llvm --native "$T/meta.ty" -o "$T/meta_nat" >"$T/meta_nat.build" 2>&1 ||
            [ "$("$T/meta_nat")" != "10" ]; then
        echo "FAIL llvm-backend: --backend=llvm --native did not build/run" >&2
        cat "$T/meta_nat.build" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
if clang -march=x86-64-v3 -E -x c /dev/null -o /dev/null 2>/dev/null; then
    if ! "$TY" --emit-llvm --target x86-64-v3 "$T/meta.ty" >"$T/v3.ll" 2>"$T/v3.err"; then
        echo "FAIL llvm-backend: --emit-llvm --target x86-64-v3 failed" >&2
        cat "$T/v3.err" >&2
        bad=1
    elif ! grep -qF '"target-cpu"="x86-64-v3"' "$T/v3.ll"; then
        echo "FAIL llvm-backend: --target IR lacks target-cpu x86-64-v3" >&2
        bad=1
    elif ! "$TY" --emit-llvm --target x86-64-v3 "$T/helper_dbg.ty" >"$T/v3h.ll" 2>"$T/v3h.err" ||
            ! grep -qE 'define .*@clone_[0-9]+\(.*\) #0' "$T/v3h.ll" ||
            ! grep -qE 'define .*@map_[0-9]+_find\(.*\) #0' "$T/v3h.ll" ||
            ! grep -qE 'define .*@strH_[0-9]+\(.*\) #0' "$T/v3h.ll" ||
            ! grep -qE 'define .*@ty_parfor_[0-9]+\(.*\) #0' "$T/v3h.ll"; then
        echo "FAIL llvm-backend: synthetic helpers lack per-function target attributes" >&2
        bad=1
    elif ! "$TY" --backend=llvm --target x86-64-v3 "$T/meta.ty" -o "$T/meta_v3" >"$T/meta_v3.build" 2>&1 ||
            [ "$("$T/meta_v3")" != "10" ]; then
        echo "FAIL llvm-backend: --backend=llvm --target x86-64-v3 did not build/run" >&2
        cat "$T/meta_v3.build" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
if "$TY" --backend=llvm --target bogus "$T/meta.ty" -o "$T/tgt_bogus" >"$T/tgt_bogus.out" 2>"$T/tgt_bogus.err"; then
    echo "FAIL llvm-backend: --backend=llvm accepted --target bogus" >&2
    bad=1
elif ! grep -q "unknown level" "$T/tgt_bogus.err"; then
    echo "FAIL llvm-backend: bad target diagnostic missing" >&2
    cat "$T/tgt_bogus.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
# PGO hooks: validation is shared with the C path and the flags reach clang.
if "$TY" --backend=llvm --pgo-generate "$T/no_such_pgo" "$T/meta.ty" -o "$T/pgo_bad" >"$T/pgo1.out" 2>"$T/pgo1.err"; then
    echo "FAIL llvm-backend: --pgo-generate accepted a missing directory" >&2
    bad=1
elif ! grep -q "does not exist" "$T/pgo1.err"; then
    echo "FAIL llvm-backend: --pgo-generate missing-dir diagnostic missing" >&2
    cat "$T/pgo1.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if "$TY" --backend=llvm --pgo-use "$T/no_such_profile" "$T/meta.ty" -o "$T/pgo_bad" >"$T/pgo2.out" 2>"$T/pgo2.err"; then
    echo "FAIL llvm-backend: --pgo-use accepted a missing path" >&2
    bad=1
elif ! grep -q "does not exist" "$T/pgo2.err"; then
    echo "FAIL llvm-backend: --pgo-use missing-path diagnostic missing" >&2
    cat "$T/pgo2.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
mkdir -p "$T/pgogen" "$T/pgouse_dir"
if "$TY" --backend=llvm --pgo-generate "$T/pgogen" --pgo-use "$T/pgouse_dir" "$T/meta.ty" -o "$T/pgo_bad" >"$T/pgo3.out" 2>"$T/pgo3.err"; then
    echo "FAIL llvm-backend: --pgo-generate and --pgo-use were accepted together" >&2
    bad=1
elif ! grep -q "cannot be combined" "$T/pgo3.err"; then
    echo "FAIL llvm-backend: PGO combine diagnostic missing" >&2
    cat "$T/pgo3.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if clang -fprofile-generate="$T/pgogen" -E -x c /dev/null -o /dev/null 2>/dev/null; then
    if ! "$TY" --backend=llvm --pgo-generate "$T/pgogen" "$T/meta.ty" -o "$T/meta_pgogen" >"$T/meta_pgogen.build" 2>&1 ||
            [ "$("$T/meta_pgogen")" != "10" ]; then
        echo "FAIL llvm-backend: --backend=llvm --pgo-generate did not build/run" >&2
        cat "$T/meta_pgogen.build" >&2
        bad=1
    elif ! ls "$T"/pgogen/*.profraw >/dev/null 2>&1; then
        echo "FAIL llvm-backend: --pgo-generate produced no profile data" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
if ! clang -fprofile-use="$T/pgouse_dir" -E -x c /dev/null -o /dev/null 2>/dev/null; then
    if "$TY" --backend=llvm --pgo-use "$T/pgouse_dir" "$T/meta.ty" -o "$T/pgo_bad" >"$T/pgo4.out" 2>"$T/pgo4.err"; then
        echo "FAIL llvm-backend: --pgo-use accepted a path clang rejected" >&2
        bad=1
    elif ! grep -q "does not accept -fprofile-use" "$T/pgo4.err"; then
        echo "FAIL llvm-backend: --pgo-use cc rejection diagnostic missing" >&2
        cat "$T/pgo4.err" >&2
        bad=1
    else
        pass=$((pass + 1))
    fi
fi
PROFDATA="${TYCHO_LLVM_PROFDATA:-}"
if [ -z "$PROFDATA" ] && command -v llvm-profdata >/dev/null 2>&1; then
    PROFDATA="llvm-profdata"
fi
if [ -n "$PROFDATA" ] && "$PROFDATA" --version >/dev/null 2>&1 &&
        rm -rf "$T/pgofull" && mkdir -p "$T/pgofull" &&
        "$TY" --backend=llvm --pgo-generate "$T/pgofull" "$T/pgo_ident.ty" -o "$T/pgo_full_gen" >"$T/pgo_full_gen.log" 2>&1 &&
        "$T/pgo_full_gen" >"$T/pgo_full_gen.out" 2>"$T/pgo_full_gen.err" &&
        "$PROFDATA" merge -o "$T/pgo_full.profdata" "$T/pgofull"/*.profraw >"$T/pgo_full_merge.log" 2>&1 &&
        "$TY" --backend=llvm --pgo-use "$T/pgo_full.profdata" "$T/pgo_ident.ty" -o "$T/pgo_full_use" >"$T/pgo_full_use.log" 2>&1 &&
        "$T/pgo_full_use" >"$T/pgo_full_use.out" 2>"$T/pgo_full_use.err" &&
        cmp -s "$T/pgo_full_gen.out" "$T/pgo_full_use.out" &&
        cmp -s "$T/pgo_full_gen.err" "$T/pgo_full_use.err" &&
        "$TY" --emit-llvm "$T/pgo_ident.ty" >"$T/pgo_full.ll" 2>"$T/pgo_full_ll.err" &&
        clang -x ir -O2 -fprofile-use="$T/pgo_full.profdata" -Werror=profile-instr-missing \
            -Wno-override-module -S -emit-llvm "$T/pgo_full.ll" -o "$T/pgo_full_opt.ll" >"$T/pgo_full_opt.log" 2>&1 &&
        grep -qF '!{!"function_entry_count", i64' "$T/pgo_full_opt.ll" &&
        grep -qF '!{!"branch_weights"' "$T/pgo_full_opt.ll"; then
    pass=$((pass + 1))
elif [ -n "$PROFDATA" ] && "$PROFDATA" --version >/dev/null 2>&1; then
    echo "FAIL llvm-backend: full PGO generate/merge/use cycle failed" >&2
    cat "$T/pgo_full_gen.log" "$T/pgo_full_merge.log" "$T/pgo_full_use.log" "$T/pgo_full_opt.log" 2>/dev/null >&2
    bad=1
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
[ "$bad" -eq 0 ] || exit 1
echo "llvm-backend: $diff_pass differential cases + CLI/metadata checks pass (C vs LLVM IR byte-identical)"
