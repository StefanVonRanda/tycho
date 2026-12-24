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
    println(str(p.pos) + " " + str(p.tag))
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

for f in basics control recursion formats logic aggregates traps_oob traps_str traps_div traps_mod traps_pop traps_shift traps_chr traps_f2i stderr_case scalar_match enums_match tuples option_result generic_enum result_main result_main_ok bounded_arrays traps_bnd_push vectors vectors_agg aggregate_edges traps_vec_oob traps_vec_store_oob; do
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

# A supported-by-C enum feature still outside the LLVM subset must fail closed.
mk unsupported_enum_str <<'TY'
enum Color:
    Red
    Green
    Blue

fn main():
    println(str(Red))
TY
if "$TY" --emit-llvm "$T/unsupported_enum_str.ty" >"$T/ue.out" 2>"$T/ue.err"; then
    echo "FAIL llvm-backend: --emit-llvm accepted enum str()" >&2
    bad=1
elif ! grep -q "not in the LLVM backend subset" "$T/ue.err"; then
    echo "FAIL llvm-backend: enum refusal diagnostic did not name the subset" >&2
    cat "$T/ue.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if ! "$TY" "$T/unsupported_enum_str.ty" -o "$T/ue_c" >"$T/ue_c.build" 2>&1 ||
        [ "$("$T/ue_c")" != "Red" ]; then
    echo "FAIL llvm-backend: C fallback for enum str() did not run" >&2
    bad=1
else
    pass=$((pass + 1))
fi

# SoA and closures stay outside the LLVM subset: fail closed, C still runs.
mk unsupported_soa <<'TY'
struct P:
    x: int
    y: int
fn main():
    ps := soa []P
    push(ps, P(1, 2))
    println(str(len(ps)) + " " + str(ps[0].x))
TY
if "$TY" --emit-llvm "$T/unsupported_soa.ty" >"$T/us.out" 2>"$T/us.err"; then
    echo "FAIL llvm-backend: --emit-llvm accepted a soa program" >&2
    bad=1
elif ! grep -q "not in the LLVM backend subset" "$T/us.err"; then
    echo "FAIL llvm-backend: soa refusal diagnostic did not name the subset" >&2
    cat "$T/us.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if ! "$TY" "$T/unsupported_soa.ty" -o "$T/us_c" >"$T/us_c.build" 2>&1 ||
        [ "$("$T/us_c")" != "1 1" ]; then
    echo "FAIL llvm-backend: C fallback for soa did not run" >&2
    bad=1
else
    pass=$((pass + 1))
fi

mk unsupported_closure <<'TY'
fn main():
    f := fn(x: int) -> int: x + 1
    println(str(f(2)))
TY
if "$TY" --emit-llvm "$T/unsupported_closure.ty" >"$T/uc.out" 2>"$T/uc.err"; then
    echo "FAIL llvm-backend: --emit-llvm accepted a closure program" >&2
    bad=1
elif ! grep -q "not in the LLVM backend subset" "$T/uc.err"; then
    echo "FAIL llvm-backend: closure refusal diagnostic did not name the subset" >&2
    cat "$T/uc.err" >&2
    bad=1
else
    pass=$((pass + 1))
fi
if ! "$TY" "$T/unsupported_closure.ty" -o "$T/uc_c" >"$T/uc_c.build" 2>&1 ||
        [ "$("$T/uc_c")" != "3" ]; then
    echo "FAIL llvm-backend: C fallback for closure did not run" >&2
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
    b := t > 6
    if b:
        println(str(t))
TY
if ! "$TY" --emit-llvm "$T/meta.ty" >"$T/meta.ll" 2>"$T/meta.err"; then
    echo "FAIL llvm-backend: --emit-llvm to stdout failed" >&2
    cat "$T/meta.err" >&2
    bad=1
else
    for pat in 'target datalayout = "e-m:' 'target triple = "x86_64-unknown-linux-gnu"' \
            'align 8' '%S_0 = type <{' '!llvm.loop !0' 'define i32 @main(i32 %argc, ptr %argv)' \
            '!2 = !{i32 0, i32 2}' '!range !2' '!dbg !' '!llvm.dbg.cu = !{' \
            '!llvm.module.flags = !{' '!DIFile(filename:' '!DISubprogram(' '!DILocation(line:' \
            'noalias ptr @ty_ll_alloc(i64)'; do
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
if ! "$TY" "$T/meta.ty" -o "$T/meta_c" >"$T/meta_c.build" 2>&1 ||
        [ "$("$T/meta_c")" != "10" ]; then
    echo "FAIL llvm-backend: C meta fixture did not build and run" >&2
    bad=1
fi
if ! "$TY" --backend=llvm -g "$T/meta.ty" -o "$T/meta_g" >"$T/meta_g.build" 2>&1 ||
        [ "$("$T/meta_g")" != "10" ]; then
    echo "FAIL llvm-backend: --backend=llvm -g did not build and run" >&2
    cat "$T/meta_g.build" >&2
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
