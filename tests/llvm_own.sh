#!/bin/sh
# Focused ownership/region coverage for the LLVM backend: non-escaping loop
# temporaries (reclaimed), and every escape shape that must keep the old
# allocation lifetime (escaping pushes/slices/returns/map values/closures/
# struct fields, nested loops, spawn and channel loops). Differential: C vs
# LLVM IR stdout, stderr and exit status must be byte-identical.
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
TY="${TYCHOC:-./tychoc}"
[ -x "$TY" ] || { echo "llvm-own: no $TY -- run make tychoc" >&2; exit 1; }
CC="${LLVM_OWN_CC:-clang}"
if ! command -v "$CC" >/dev/null 2>&1; then
    echo "llvm-own: SKIP ($CC not found; LLVM backend ownership tests not run)" >&2
    exit 0
fi
T="${TMPDIR:-/tmp}/tycho-llvm-own.$$"
CS="$PWD/build/tycho-llvm-own-cs.$$"
rm -rf "$T" "$CS"
mkdir -p "$T" "$CS"
trap 'rm -rf "$T" "$CS"' EXIT HUP INT TERM
mk() { mkdir -p "$(dirname "$T/$1.ty")"; cat > "$T/$1.ty"; }

mk own_temps <<'TY'
fn main():
    acc := 0
    for i := 0; i < 5000; i += 1:
        s := "p-" + str(i % 97) + "-q"
        t := s[2:len(s) - 1]
        xs := [i, i + 1, i + 2]
        push(xs, i * 3)
        sl := xs[1:len(xs)]
        m := ["a": i, "b": i + 1]
        acc = (acc * 131 + len(t) + len(sl) + m.get("a", 0) + sl[0]) % 1000000007
        if i % 7 == 0:
            u := t + "!"
            acc += len(u)
        elif i % 5 == 0:
            continue
        else:
            acc -= 1
    println(str(acc))
TY

mk own_break_continue <<'TY'
fn main():
    out := 0
    for i := 0; i < 200; i += 1:
        s := "x" + str(i)
        if i % 13 == 0:
            continue
        if i > 150:
            break
        out += len(s)
    println(str(out))
TY

mk own_escape_string <<'TY'
fn main():
    xs := []string
    for i := 0; i < 100; i += 1:
        s := "v" + str(i)
        push(xs, s)
    xs[5] = "changed"
    println(str(len(xs)) + " " + xs[0] + " " + xs[5] + " " + xs[99])
TY

mk own_outer_assign <<'TY'
fn main():
    xs := []string
    acc := ""
    for i := 0; i < 100; i += 1:
        s := "v" + str(i)
        push(xs, s)
        if i % 10 == 0:
            acc = s + "!"
    println(str(len(xs)) + " " + xs[0] + " " + xs[99] + " " + acc)
TY

mk own_slice_escape <<'TY'
fn main():
    keep := [][int]
    nested := [][[int]]
    for i := 0; i < 60; i += 1:
        xs := []int
        for j := 0; j < 4; j += 1:
            push(xs, i * 10 + j)
        sl := xs[1:len(xs)]
        push(keep, sl)
        if i % 3 == 0:
            push(nested, [sl, [i]])
    keep[0][0] = 999
    println(str(keep[0]) + " " + str(keep[59]) + " " + str(len(nested)) + " " + str(nested[0][0]))
TY

mk own_map_escape <<'TY'
fn main():
    m := []string: [string]
    for i := 0; i < 50; i += 1:
        a := ["k" + str(i), "x" + str(i)]
        m["k" + str(i)] = a
    m["k10"][0] = "mut"
    println(str(len(m)) + " " + str(m.get("k0", []string)) + " " + str(m.get("k10", []string)))
TY

mk own_struct_escape <<'TY'
struct Holder:
    s: string
    xs: [string]

fn main():
    h := Holder("", []string)
    for i := 0; i < 40; i += 1:
        t := "h" + str(i)
        h.s = t
        push(h.xs, t)
    h.xs[3] = "changed"
    println(h.s + " " + str(len(h.xs)) + " " + h.xs[3])
TY

mk own_closure_capture <<'TY'
fn main():
    fs: [fn() -> string] = []
    for i := 0; i < 20; i += 1:
        s := "cap-" + str(i)
        f := fn() -> string: s + "!"
        push(fs, f)
    println(fs[0]() + " " + fs[19]())
    last := fn() -> int: 0
    for i := 0; i < 30; i += 1:
        t := "t-" + str(i)
        g := fn() -> int: len(t) + i
        last = g
    println(str(last()))
TY

mk own_return_loop <<'TY'
fn build(n: int) -> string:
    s := ""
    for i := 0; i < n; i += 1:
        piece := "p" + str(i)
        s = s + piece
        if i == n / 2:
            return s + "-mid"
    return s

fn finder(xs: [string], want: string) -> [int]:
    for i := 0; i < len(xs); i += 1:
        if xs[i] == want:
            got := [i, i * 2]
            return got
    return [-1]

fn main():
    println(build(12))
    ys := ["aa", "bb", "cc"]
    println(str(finder(ys, "bb")) + " " + str(finder(ys, "zz")))
TY

mk own_nested <<'TY'
fn main():
    acc := 0
    for i := 0; i < 300; i += 1:
        a := "a" + str(i)
        for j := 0; j < 20; j += 1:
            b := a + ":" + str(j)
            c := b[1:len(b) - 1]
            acc = (acc * 17 + len(c)) % 1000000007
        acc = (acc + len(a)) % 1000000007
    outer := ""
    total := 0
    for i := 0; i < 40; i += 1:
        built := ""
        for j := 0; j < 5; j += 1:
            built = built + "x" + str(j)
        total += len(built)
        if i == 39:
            outer = built
    println(str(acc) + " " + str(total) + " " + outer)
TY

mk own_containers <<'TY'
fn main():
    total := 0
    for i := 0; i < 2000; i += 1:
        xs := []int
        for j := 0; j < 12; j += 1:
            push(xs, i + j)
        m := []int: string
        for j := 0; j < 8; j += 1:
            m[j] = "v" + str(i + j)
        total = (total + len(xs) + len(m) + xs[11] + len(m.get(7, ""))) % 1000000007
    println(str(total))
TY

mk own_spawn <<'TY'
fn worker(n: int) -> string:
    acc := 0
    for i := 0; i < n; i += 1:
        s := "w" + str(n) + "-" + str(i)
        t := s[1:len(s)]
        acc = (acc * 31 + len(t)) % 1000003
    return "w" + str(n) + ":" + str(acc)

fn main():
    h1 := spawn worker(2000)
    h2 := spawn worker(1500)
    h3 := spawn worker(2500)
    a := wait(h1)
    b := wait(h2)
    c := wait(h3)
    tot := 0
    for i := 0; i < 20; i += 1:
        t := spawn worker(3)
        r := wait(t)
        acc := len(r)
        s := "m" + str(i)
        tot += acc + len(s)
    ch := channel(string, 4)
    send(ch, a)
    send(ch, b)
    send(ch, c)
    close(ch)
    got := ""
    for true:
        match recv(ch):
            Some(v): got = got + v + "|"
            None: break
    println(a + " " + b + " " + c + " " + str(tot) + " " + got)
TY

mk own_return_after_loop <<'TY'
fn collect(n: int) -> [string]:
    out := []string
    for i := 0; i < n; i += 1:
        s := "c" + str(i)
        push(out, s + "!")
    return out

fn main():
    xs := collect(30)
    xs[4] = "mut"
    println(str(len(xs)) + " " + xs[0] + " " + xs[4] + " " + xs[29])
TY

mk own_large_temps <<'TY'
fn main():
    acc := 0
    for i := 0; i < 2800000; i += 1:
        s := "prefix-" + str(i % 1000) + "-suffix"
        t := s[3:len(s) - 2]
        u := t + "!"
        b := 0
        if u[0] == 102:
            b = 1
        acc = (acc * 131 + len(u) + b) % 1000000007
    println(str(acc))
TY

mk own_borrowed_param <<'TY'
struct P:
    xs: [int]
    s: string
fn sum(xs: [int]) -> int:
    t := 0
    for i := 0; i < len(xs); i += 1:
        t += xs[i]
    return t
fn keep(p: P) -> P:
    return p
fn addall(p: P) -> [int]:
    out := []int
    push(out, sum(p.xs))
    return out
fn main():
    a := [1, 2, 3]
    p := P(a, "hi")
    q := keep(p)
    r := addall(p)
    a[0] = 50
    p.xs[1] = 60
    println(str(sum(a)) + " " + str(sum(q.xs)) + " " + str(r[0]) + " " + str(sum(p.xs)))
TY

mk own_worker_scratch_send <<'TY'
fn main():
    ch := channel([string], 16)
    parallel(4) for i in 0..<12:
        out := []string
        for j := 0; j < 50; j += 1:
            t := "tmp-" + str(i) + "-" + str(j)
            if len(t) < 0:
                push(out, t)
        push(out, "keep-" + str(i))
        send(ch, out)
    close(ch)
    total := 0
    for true:
        match recv(ch):
            Some(xs):
                total += len(xs)
                if len(xs) > 0 and xs[len(xs) - 1][0] == 107:
                    total += 1
            None: break
    println(str(total))
TY

mk own_worker_escape_struct <<'TY'
struct P:
    name: string
    data: bytes
    xs: [int]
    tag: [2]string
fn main():
    ch := channel(P, 8)
    parallel(4) for i in 0..<8:
        s := "n-" + str(i)
        xs := [i, i + 1]
        push(xs, i + 2)
        b := to_bytes("AB" + str(i))
        tag: [2]string = ["a" + str(i), "b" + str(i)]
        p := P(s, b, xs, tag)
        send(ch, p)
    close(ch)
    total := 0
    for true:
        match recv(ch):
            Some(p):
                total += len(p.name) + len(p.data) + len(p.xs) + len(p.tag[0]) + len(p.tag[1])
            None: break
    println(str(total))
TY

mk own_parfor_scratch <<'TY'
fn main():
    total := 0
    parallel(4) for i in 0..<200:
        s := "w" + str(i)
        total += len(s)
        for j := 0; j < 10; j += 1:
            if j == 3:
                break
            total += j
    println(str(total))
TY

mk own_return_move <<'TY'
fn build(n: int) -> [[int]]:
    out := [][int]
    for i := 0; i < n; i += 1:
        row := []int
        push(row, i)
        push(row, i + 1)
        push(out, row)
    return out
fn main():
    a := build(5)
    b := build(5)
    a[0][0] = 99
    println(str(len(a)) + " " + str(a[0][0]) + " " + str(b[0][0]) + " " + str(len(a[4])))
TY

mk own_fresh_move <<'TY'
struct Box:
    xs: [int]
enum E:
    A([int])
    B
fn mk() -> [int]:
    return [1, 2]
fn main():
    a := mk()
    b := mk()
    a[0] = 9
    xs := [1, 2]
    p := Box(xs)
    xs[0] = 7
    e := A(mk())
    q := p
    q.xs[1] = 8
    match e:
        A(ys): println(str(len(a)) + " " + str(a[0]) + " " + str(b[0]) + " " + str(p.xs[0]) + " " + str(q.xs[1]) + " " + str(len(ys)))
        B: println("b")
TY

mk own_borrow_let <<'TY'
struct P:
    v: int
fn main():
    xs := [P(1), P(2)]
    for p in xs:
        p.v = 9
    s := 0
    ys := [1, 2, 3]
    for y in ys:
        ys[0] = 7
        s += y
    println(str(xs[0].v) + " " + str(xs[1].v) + " " + str(s) + " " + str(ys[0]))
TY

mk own_payload_borrow <<'TY'
enum E:
    A([int])
    B
fn total(e: E) -> int:
    match e:
        A(xs): return len(xs)
        B: return 0
fn main():
    e := A([1, 2, 3])
    println(str(total(e)))
    match e:
        A(xs):
            xs[0] = 9
            println(str(xs[0]))
        B: pass
    match e:
        A(xs): println(str(xs[0]))
        B: pass
TY

mk own_call_scratch <<'TY'
fn f(x: int) -> int:
    return x * 2
fn main():
    s := 0
    for i := 0; i < 100; i += 1:
        t := "x" + str(f(i))
        s += len(t)
    println(str(s))
TY

mk own_scratch_return <<'TY'
fn has(xs: [int], t: int) -> bool:
    for x in xs:
        s := "v" + str(x)
        if len(s) > t:
            return true
    return false
fn main():
    println(str(has([1, 2, 3], 1)))
TY

mk own_call_region <<'TY'
fn f(x: int) -> int:
    t := "x" + str(x)
    return len(t)
fn g(x: int) -> int:
    a := [1, 2, 3]
    push(a, x)
    return len(a)
fn main():
    s := 0
    for i := 0; i < 50; i += 1:
        s += f(i) + g(i)
    println(str(s))
TY

mk own_string_accum <<'TY'
fn build(n: int) -> string:
    out := "pre:"
    for i := 0; i < n; i += 1:
        out = out + "x" + str(i) + ","
    return out
fn letters() -> string:
    s := ""
    for i := 0; i < 4; i += 1:
        s = s + chr(65 + i)
    return s
fn alias():
    a := "x"
    b := a
    a = a + "y"
    a = a + "z"
    println(a + " " + b)
fn main():
    println(build(5))
    println(letters())
    alias()
TY

mk own_acc_alias <<'TY'
fn pair(n: int) -> (string, string):
    a := ""
    for i := 0; i < n; i += 1:
        a = a + str(i)
    b := ""
    b = b + a
    b = b + "!"
    return (a, b)
fn main():
    p := pair(4)
    println(p.0 + "," + p.1)
    out := ""
    xs := []string
    for i := 0; i < 3; i += 1:
        out = out + str(i)
        t := out
        push(xs, out)
        println(t + "|" + xs[i])
    println(out)
TY

mk own_large_growth <<'TY'
fn main():
    xs := []int
    for i := 0; i < 200000; i += 1:
        push(xs, (i * 3) % 1000)
    m: [int: int] = []
    for i := 0; i < 100000; i += 1:
        m[i] = i * i
    s := ""
    for i := 0; i < 3000; i += 1:
        s = s + "ab"
    println(str(len(xs)) + " " + str(xs[199999]) + " " + str(m[99999]) + " " + str(len(s)))
TY

mk own_ro_inout_borrow <<'TY'
struct Box:
    xs: [int]
fn peek(g: inout Box) -> int:
    return len(g.xs)
fn take(g: inout Box) -> [int]:
    xs := g.xs
    peek(&g)
    return xs
fn bump(g: inout Box):
    push(g.xs, 9)
fn main():
    b := Box([1, 2])
    a := take(&b)
    println(str(len(a)) + " " + str(peek(&b)))
    bump(&b)
    println(str(len(b.xs)) + " " + str(len(a)))
TY

mk own_match_borrow_ret <<'TY'
enum E:
    Leaf(int)
    Node(E, [E])
fn depth(e: E) -> int:
    match e:
        Node(_, kids):
            return 1 + depth(kids[0])
        Leaf(_):
            return 0
fn getkids(e: E) -> [E]:
    match e:
        Node(_, kids):
            return kids
        Leaf(_):
            return []E
fn main():
    e := Node(Leaf(1), [Node(Leaf(2), [Leaf(3)])])
    println(str(depth(e)))
    ks := getkids(e)
    ks[0] = Leaf(99)
    println(str(depth(e)) + " " + str(len(ks)))
    match e:
        Node(_, kids):
            println(str(len(kids)))
        Leaf(_):
            println("leaf")
TY

mk own_set_move <<'TY'
struct S:
    a: int
    xs: [S]
fn f(out: inout S, n: int):
    for i := 0; i < n; i += 1:
        out = S(out.a + 1, [out])
fn twice():
    x := S(1, []S)
    y := S(x.a, [x, x])
    x = S(9, [x, x])
    println(str(y.a) + " " + str(len(y.xs)) + " " + str(x.a) + " " + str(len(x.xs)) + " " + str(x.xs[1].a))
fn main():
    s := S(0, []S)
    f(&s, 3)
    println(str(s.a) + " " + str(len(s.xs)) + " " + str(s.xs[0].a))
    twice()
TY

mk own_outer_promo <<'TY'
struct Box:
    name: string
    tags: [string]
fn main():
    xs := []string
    for i := 0; i < 5; i += 1:
        s := "v" + str(i)
        push(xs, s)
    println(xs[0] + " " + xs[4])
    m: [string: int] = []
    out := ""
    for i := 0; i < 4; i += 1:
        k := "k" + str(i)
        m[k] = i * 2
        out = out + k + ","
    println(out + " " + str(m["k3"]))
    b := Box("init", []string)
    for i := 0; i < 4; i += 1:
        b.name = "n" + str(i)
        push(b.tags, b.name)
        if i == 2:
            continue
    println(b.name + " " + b.tags[0] + " " + b.tags[3])
    rows: [[int]] = []
    for i := 0; i < 3; i += 1:
        for j := 0; j < 2; j += 1:
            row := [i, j, i * 10 + j]
            push(rows, row)
    println(str(rows[1][2]) + " " + str(rows[2][1]) + " " + str(len(rows)))
    cm: [[int]: string] = []
    for i := 0; i < 3; i += 1:
        key := [i, i + 1]
        cm[key] = "v" + str(i)
    println(cm[[2, 3]] + " " + cm[[0, 1]])
TY

mk own_slice_view <<'TY'
fn first(xs: [int]) -> int:
    return xs[0]
fn main():
    a := [1, 2, 3, 4]
    b := a[1:3]
    a[1] = 9
    c := [5, 6, 7, 8]
    println(str(first(c[1:3])) + " " + str(b[0]) + " " + str(len(b)) + " " + str(c[1]))
    c[1] = 0
    println(str(first(c[1:3])))
TY

mk own_fixed_array_call <<'TY'
struct Col:
    v: [3]f32
struct Mat:
    c: [4]f32
    on: bool
fn mk_mat() -> Mat:
    return Mat([to_f32(0.2), to_f32(0.3), to_f32(0.4), to_f32(1.0)], false)
fn mk_pt(x: f32) -> [3]f32:
    return [x, x + 1.0, x + 2.0]
fn main():
    ms := []Mat
    for i := 0; i < 4; i += 1:
        push(ms, mk_mat())
    ps := []Col
    for i := 0; i < 4; i += 1:
        p := mk_pt(to_f32(i))
        push(ps, Col(p))
    junk := []string
    for i := 0; i < 64; i += 1:
        push(junk, "clobber-" + str(i))
    println(str(ms[0].c[0]) + " " + str(ms[0].on) + " " + str(ps[2].v[1]))
TY

mk own_pure_call <<'TY'
fn fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)
fn main():
    println(str(fib(12)))
TY

mk own_outer_scalar_field <<'TY'
struct Box:
    n: int
    tag: string
    xs: [int]
fn main():
    b := Box(0, "tag", [1, 2])
    total := 0
    for i := 0; i < 200; i += 1:
        s := "tmp-" + str(i)
        b.n += len(s)
        total += len(s)
        if i % 17 == 0:
            b.xs[0] = i
    println(str(b.n) + " " + b.tag + " " + str(b.xs[0]) + " " + str(total))
TY

mk own_chan_cell <<'TY'
struct M:
    s: string
    xs: [int]

fn main():
    ch := channel(M, 4)
    for i in 0..<2:
        xs := []int
        push(xs, i + 1)
        m := M("v" + str(i), xs)
        send(ch, m)
    for i in 0..<2:
        match recv(ch):
            Some(x): println(x.s + " " + str(x.xs[0]))
            None: println("none")
    ch2 := channel(string, 2)
    msg := "a" + "b"
    send(ch2, msg)
    select:
        recv(ch2, v):
            println("got " + v)
        default:
            println("none")
TY

mk own_chan_cell_reuse <<'TY'
struct M:
    s: string
    xs: [int]
    fv: [4]f32

fn main():
    ch := channel(M, 1)
    a := []int
    push(a, 11)
    f0: [4]f32 = [to_f32(1.0), to_f32(2.0), to_f32(3.0), to_f32(4.0)]
    m0 := M("a", a, f0)
    send(ch, m0)
    out := "none"
    select:
        recv(ch, x):
            b := []int
            push(b, 22)
            f1: [4]f32 = [to_f32(5.0), to_f32(6.0), to_f32(7.0), to_f32(8.0)]
            m1 := M("b", b, f1)
            send(ch, m1)
            match recv(ch):
                Some(_): pass
                None: pass
            c := []int
            push(c, 33)
            f2: [4]f32 = [to_f32(9.0), to_f32(10.0), to_f32(11.0), to_f32(12.0)]
            m2 := M("c", c, f2)
            send(ch, m2)
            out = str(x.xs[0]) + " " + x.s + " " + str(to_int(x.fv[0]))
        default:
            out = "empty"
    println(out)
TY

mk own_map_push <<'TY'
fn main():
    m := []int: [int]
    for i := 0; i < 5; i += 1:
        push(m[0], i)
    println(str(len(m[0])) + " " + str(m[0][2]))
TY

mk own_str_scope <<'TY'
struct Big:
    s: string
    xs: [int]

fn mkbig(n: int) -> string:
    s := "z"
    for i := 0; i < n; i += 1:
        t := s + s
        s = t
    return s

fn pack(n: int) -> Big:
    big := mkbig(n)
    xs := []int
    reserve(xs, 140000)
    for i := 0; i < 150000; i += 1:
        push(xs, i)
    xs[149999] = 9
    return Big(big, xs)

fn main():
    b := pack(20)
    println(str(len(b.s)) + " " + str(len(b.xs)) + " " + str(b.xs[0]) + " " +
            str(b.xs[149999]) + " " + b.s[0:2])
TY

mk own_scope_view <<'TY'
fn tail(xs: [int]) -> [int]:
    return xs[10:len(xs)]

fn make(n: int) -> [int]:
    xs := []int
    reserve(xs, n)
    for i := 0; i < n; i += 1:
        push(xs, i)
    return tail(xs)

fn main():
    ys := make(140000)
    println(str(len(ys)) + " " + str(ys[0]) + " " + str(ys[len(ys) - 1]))
TY

mk own_scope_escape <<'TY'
fn mk(n: int) -> [int]:
    xs := []int
    reserve(xs, n)
    for i := 0; i < n; i += 1:
        push(xs, i)
    return xs

fn main():
    ys := mk(140000)
    push(ys, 140000)
    push(ys, 140001)
    println(str(len(ys)) + " " + str(ys[0]) + " " + str(ys[140001]))
TY

mk own_scope_nested <<'TY'
fn pair(n: int) -> [[int]]:
    xs := []int
    reserve(xs, n)
    for i := 0; i < n; i += 1:
        push(xs, i + 1)
    return [xs, xs]

fn main():
    ps := pair(140000)
    println(str(len(ps)) + " " + str(len(ps[0])) + " " + str(ps[0][139999]) + " " + str(ps[1][0]))
TY

mk own_scope_chan <<'TY'
fn with_chan() -> int:
    ch := channel(int, 1)
    send(ch, 7)
    close(ch)
    match recv(ch):
        Some(v): return v
        None: return 0

fn main():
    println(str(with_chan()))
TY

mk own_task_reclaim <<'TY'
fn add1(v: inout int) -> int:
    v += 1
    return v

fn work(k: int) -> int:
    xs := []int
    z := 0
    for i := 0; i < 2000; i += 1:
        z = add1(&z)
        push(xs, i + k + z)
    return len(xs) + xs[1999] % 7

fn main():
    a := spawn work(1)
    b := spawn work(2)
    println(str(wait(a) + wait(b)))
TY

mk own_fn_region <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v

fn work(n: int) -> int:
    xs := []int
    z := 0
    z = bump(&z)
    push(xs, n + z)
    push(xs, n + z + 1)
    return xs[0] * 10 + xs[1]

fn main():
    println(str(work(3)))
TY

mk own_void_loop_return <<'TY'
fn stop(n: int):
    for i in 0..<n:
        xs := []int
        push(xs, i)
        if i == 1:
            return

fn main():
    stop(5)
    stop(3)
    total := 0
    for i in 0..<1000:
        total = (total + i * 3) % 1000003
    println(str(total))
TY

mk own_map_lookup <<'TY'
fn work(k: int) -> int:
    edges := []string: int
    for i in 0..<8:
        edges["e" + str(i)] = i + k
    total := 0
    for r in 0..<50:
        for ek in keys(edges):
            total += edges[ek]
        big := []int
        for j in 0..<5000:
            push(big, j + r)
        total += len(big)
    return total % 1000003
fn main():
    println(str(work(3)))
TY

mk own_closure_fnreg <<'TY'
fn work(n: int) -> int:
    f := fn(x: int) -> int: x + n
    g := f
    s := "cap-" + str(n)
    h := fn(x: int) -> int: (x * 2) + len(s)
    return f(3) + g(4) + h(5)

fn make_adder(n: int) -> fn(int) -> int:
    return fn(x: int) -> int: x + n

fn main():
    println(str(work(7)))
    add := make_adder(10)
    println(str(add(5)))
TY

mk own_block_scratch <<'TY'
fn work(n: int) -> string:
    if n > 0:
        tmp := "x" + str(n)
        ys := []int
        push(ys, n)
        println(tmp + ":" + str(len(ys)))
    return "ok"

fn work2(n: int) -> string:
    s := ""
    if n > 0:
        tmp := "x" + str(n)
        s = s + tmp
    return s

fn main():
    println(work(3))
    println(work2(4))
TY

mk own_closure_loop <<'TY'
fn main():
    total := 0
    for i in 0..<200:
        f := fn(x: int) -> int: x + i
        g := f
        total += f(1) + g(2)
    println(str(total))
TY

mk own_heap_fnreg <<'TY'
struct S:
    s: string
    xs: [int]

fn build(n: int) -> S:
    a := "v" + str(n)
    xs := [n, n + 1, n + 2]
    return S(a, xs)

fn big(n: int) -> string:
    s := ""
    for i in 0..<n:
        s = s + "abcdefghij"
    return s

fn main():
    total := 0
    for i in 0..<200:
        s := build(i)
        total += len(s.s) + s.xs[2]
    b := big(20)
    println(str(total) + " " + str(len(b)) + " " + b[0:10])
TY

mk own_heap_closure_fnreg <<'TY'
fn make(n: int) -> string:
    f := fn(x: int) -> int: x + n
    s := "c" + str(n) + ":" + str(f(1))
    return s

fn make_map(n: int) -> [int: int]:
    f := fn(x: int) -> int: x + n
    m := [f(0): f(1), f(2): f(3)]
    return m

fn make_smap(n: int) -> [string: int]:
    f := fn(x: int) -> int: x + n
    m := ["k" + str(n): f(2)]
    return m

fn main():
    total := 0
    for i in 0..<200:
        s := make(i)
        m := make_map(i)
        sm := make_smap(i)
        total += len(s) + m.get(i + 3, 0) + sm.get("k" + str(i), 0)
    println(str(total))
TY

mk own_sink_move <<'TY'
fn consume(xs: sink [int]) -> int:
    push(xs, 9)
    return len(xs) * 100 + xs[0] * 10 + xs[len(xs) - 1]

fn main():
    println(str(consume([1, 2, 3])))
    println(str(consume([4, 5])))
TY

mk own_sink_lastuse <<'TY'
fn consume(xs: sink [int]) -> int:
    push(xs, 9)
    return len(xs) * 100 + xs[0] * 10 + xs[len(xs) - 1]

fn run() -> int:
    local := [1, 2, 3]
    return consume(local)

fn main():
    println(str(run()))
TY

mk own_inout_noalias <<'TY'
fn fill(a: inout [int], n: inout int) -> int:
    push(a, n)
    n += 1
    return len(a)

fn take(p: ptr, x: inout int) -> int:
    x += 1
    return x

fn main():
    xs := []int
    k := 0
    r := fill(&xs, &k)
    p: ptr = null
    println(str(r) + " " + str(k) + " " + str(take(p, &k)))
TY

mk own_lastuse_move <<'TY'
struct Box:
    xs: [int]

fn work() -> int:
    xs := [1, 2, 3]
    ys := [][int]
    push(ys, xs)
    vals := [4, 5]
    b := Box([]int)
    b.xs = vals
    return len(ys[0]) + ys[0][2] + len(b.xs) + b.xs[1]

fn main():
    println(str(work()))
TY

mk own_loop_move <<'TY'
struct Box:
    xs: [int]

fn work(n: int) -> int:
    total := 0
    for i in 0..<n:
        xs := [i, i + 1, i + 2]
        ys := [][int]
        push(ys, xs)
        vals := [i + 4, i + 5]
        b := Box([]int)
        b.xs = vals
        total += len(ys[0]) + ys[0][2] + len(b.xs) + b.xs[1]
    return total

fn main():
    println(str(work(4)))
TY

mk own_ctor_move <<'TY'
struct S:
    x: [int]
    y: [int]

enum E:
    V([int])
    Z

fn work() -> int:
    a := [1, 2]
    b := [3, 4]
    arr := [a, b]
    c := [5, 6]
    d := [7, 8]
    s := S(c, d)
    e := [9, 10]
    f := [11, 12]
    t := (e, f)
    g := [13, 14]
    ev := V(g)
    extra := match ev:
        V(xs): len(xs) + xs[1]
        Z: 0
    return len(arr[0]) + len(arr[1]) + len(s.x) + len(s.y) + len(t.0) + len(t.1) + extra

fn main():
    println(str(work()))
TY

mk own_map_destroy <<'TY'
fn work() -> int:
    m := []int: int
    m[1] = 2
    m = []int: int
    m[2] = 3
    return len(m) + m.get(2, 0)

fn main():
    println(str(work()))
TY

mk own_map_loop_destroy <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work() -> int:
    z := 0
    total := 0
    for r in 0..<3:
        z = bump(&z)
        m := []int: int
        m[r + 1] = r
        total += len(m) + m.get(r + 1, 0)
    return total + z

fn main():
    println(str(work()))
TY

mk own_nested_map_destroy <<'TY'
fn work() -> int:
    m := []int: [int: int]
    for r in 0..<2:
        inner := []int: int
        inner[r] = r
        m[r] = inner
    m = []int: [int: int]
    inner2 := []int: int
    inner2[5] = 6
    m[5] = inner2
    return len(m) + len(m[5])

fn main():
    println(str(work()))
TY

mk own_fn_map_exit <<'TY'
fn pick(n: int, z: inout int) -> int:
    m := []int: int
    m[1] = n
    if n > 0:
        m[2] = n + 1
        return len(m)
    m[3] = n
    return len(m) + m.get(3, 0)

fn mk() -> [int: int]:
    r := []int: int
    r[1] = 7
    return r

fn main():
    z := 0
    println(str(pick(1, &z)) + " " + str(pick(0, &z)) + " " + str(mk().get(1, 0)))
TY

mk own_struct_map_destroy <<'TY'
struct Box:
    m: [int: int]
    tag: int
fn work() -> int:
    m := []int: Box
    b := Box([]int: int, 1)
    b.m[2] = 3
    m[1] = b
    m = []int: Box
    b2 := Box([]int: int, 2)
    b2.m[4] = 5
    m[2] = b2
    return len(m)

fn main():
    println(str(work()))
TY

mk own_enum_map_destroy <<'TY'
fn work() -> int:
    m := []int: Option([int: int])
    a := []int: int
    a[1] = 2
    m[1] = Some(a)
    m = []int: Option([int: int])
    b := []int: int
    b[3] = 4
    m[2] = Some(b)
    return len(m)

fn main():
    println(str(work()))
TY

mk own_array_map_destroy <<'TY'
fn work() -> int:
    m := []int: [[int: int]]
    a := []int: int
    a[1] = 2
    m[1] = [a]
    m = []int: [[int: int]]
    b := []int: int
    b[3] = 4
    m[2] = [b]
    return len(m)

fn main():
    println(str(work()))
TY

mk own_array_composite_map_destroy <<'TY'
struct Box:
    m: [int: int]
    tag: int
fn work() -> int:
    m := []int: [Box]
    a := []int: int
    a[1] = 2
    m[1] = [Box(a, 1)]
    m = []int: [Box]
    b := []int: int
    b[3] = 4
    m[2] = [Box(b, 2)]
    return len(m)

fn main():
    println(str(work()))
TY

mk own_recursive_array_map_destroy <<'TY'
struct Node:
    m: [int: int]
    kids: [Node]
    tag: int
fn work() -> int:
    m := []int: Node
    a := []int: int
    a[1] = 2
    child := Node([]int: int, [], 1)
    m[1] = Node(a, [child], 2)
    m = []int: Node
    b := []int: int
    b[3] = 4
    child2 := Node([]int: int, [], 3)
    m[2] = Node(b, [child2], 4)
    return len(m)

fn main():
    println(str(work()))
TY

mk own_map_len_read <<'TY'
fn work() -> int:
    m := []int: [int: int]
    inner := []int: int
    inner[1] = 2
    inner[2] = 3
    return len(m.get(1, inner)) + len(m[1])

fn main():
    println(str(work()))
TY

mk own_array_exit_destroy <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    a: [int] = []
    for i in 0..<3:
        z = bump(&z)
        push(a, i)
    f := fn() -> int: 1
    return len(a) + f() - 1

fn main():
    z := 0
    println(str(work(&z)))
TY

mk own_map_cow_snapshot <<'TY'
fn work() -> int:
    m := []int: int
    m[1] = 2
    n := m
    n[2] = 3
    return len(m) + len(n) + m.get(1, 0) + n.get(2, 0)

fn main():
    println(str(work()))
TY

mk own_param_readonly <<'TY'
fn slen(s: string) -> int:
    return len(s)

fn first(s: string, i: int) -> int:
    return s[i]

fn cat(s: string, t: string) -> string:
    return s + t

fn pass(s: string) -> int:
    return slen(s)

fn main():
    println(str(slen("hello")) + " " + str(first("abc", 1)) + " " + cat("a", "b") + " " + str(pass("xy")))
TY

mk own_closure_env <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    total := 0
    for i in 0..<3:
        z = bump(&z)
        a := i + 1
        f := fn(x: int) -> int: x + a
        total += f(1)
    return total

fn main():
    z := 0
    println(str(work(&z)))
TY

mk own_closure_comp_capture <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    total := 0
    for i in 0..<3:
        z = bump(&z)
        a: [int] = [i, i + 1]
        f := fn(x: int) -> int: x + a[0]
        total += f(1)
    return total

fn main():
    z := 0
    println(str(work(&z)))
TY

mk own_runtime_attrs <<'TY'
fn main():
    s := "abc"
    m := []string: int
    m["a"] = 1
    println(str(len(s)) + " " + str(m.get("a", 0)) + " " + str(s == "abc"))
TY

mk own_closure_copy_env <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    total := 0
    for i in 0..<3:
        z = bump(&z)
        a := i + 1
        f := fn(x: int) -> int: x + i + a
        g := f
        total += f(1) + g(2)
    return total

fn main():
    z := 0
    println(str(work(&z)))
TY

mk own_closure_map_env <<'TY'
fn work() -> int:
    m := []int: fn(int) -> int
    a := 1
    f := fn(x: int) -> int: x + a
    m[0] = f
    return len(m)

fn main():
    println(str(work()))
TY

mk own_closure_env_finalizer <<'TY'
fn work() -> int:
    m := []int: fn(int) -> int
    a: [int] = [1, 2]
    f := fn(x: int) -> int: x + a[0]
    m[0] = f
    return len(m)

fn main():
    println(str(work()))
TY

mk own_closure_return_env <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    return fn(x: int) -> int: x + n + a

fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        total += f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_array_closure_env <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    total := 0
    for i in 0..<3:
        z = bump(&z)
        a := i + 1
        arr: [fn(int) -> int] = []
        push(arr, fn(x: int) -> int: x + a)
        total += len(arr)
    return total

fn main():
    z := 0
    println(str(work(&z)))
TY

mk own_holder_closure_env <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    return Holder(fn(x: int) -> int: x + n + a, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        total += h.f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_option_closure_env <<'TY'
fn mk(n: int) -> Option(fn(int) -> int):
    a := n + 1
    b := n + 2
    return Some(fn(x: int) -> int: x + a + b)

fn work() -> int:
    total := 0
    for i in 0..<3:
        o := mk(i)
        match o:
            Some(f): total += f(1)
            None: total += 0
    return total

fn main():
    println(str(work()))
TY

mk own_block_closure_env <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work(n: int) -> int:
    if n >= 0:
        f := mk(n)
        return f(1)
    return 0

fn main():
    println(str(work(3)))
TY

mk own_array_copy_closure_env <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        arr: [fn(int) -> int] = []
        push(arr, mk(i))
        cp := arr
        total += cp[0](1) + arr[0](1)
    return total

fn main():
    println(str(work()))
TY

mk own_array_holder_closure_env <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        arr: [Holder] = []
        push(arr, mk(i))
        total += arr[0].f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_callval_temp_closure_env <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += mk(i)(1) + mk(i)(2)
    return total

fn main():
    println(str(work()))
TY

mk own_map_recreate_desc <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v

fn work() -> int:
    z := 0
    total := 0
    for i in 0..<3:
        z = bump(&z)
        m := []int: int
        m[0] = i + 1
        total += len(m) + m[0]
    return total + z

fn main():
    println(str(work()))
TY

mk own_map_holder_overwrite <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    m := []int: Holder
    for i in 0..<3:
        m[0] = mk(i)
        total += m[0].f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_map_fun_read_call <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    m := []int: fn(int) -> int
    for i in 0..<3:
        m[0] = mk(i)
        total += m[0](1) + m[0](2)
    return total

fn main():
    println(str(work()))
TY

mk own_fun_index_local <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    m := []int: fn(int) -> int
    for i in 0..<3:
        m[0] = mk(i)
        f := m[0]
        total += f(1) + f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_map_holder_local_assign <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    m := []int: Holder
    for i in 0..<3:
        h := mk(i)
        m[0] = h
        total += m[0].f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_struct_array_field_closure_env <<'TY'
struct Holder:
    a: [fn(int) -> int]
    tag: int
fn mk(n: int) -> Holder:
    f := fn(x: int) -> int: x + n + 1
    return Holder([f], n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        total += h.a[0](1)
    return total

fn main():
    println(str(work()))
TY

mk own_struct_map_field_closure_env <<'TY'
struct Holder:
    m: [int: fn(int) -> int]
    tag: int
fn mk(n: int) -> Holder:
    f := fn(x: int) -> int: x + n + 1
    return Holder([0: f], n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        total += h.m[0](1)
    return total

fn main():
    println(str(work()))
TY

mk own_fun_field_local <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        f := h.f
        h.tag = i
        total += f(1) + f(2) + h.tag
    return total

fn main():
    println(str(work()))
TY

mk own_fun_mapget_local <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    d := mk(0)
    m := []int: fn(int) -> int
    for i in 0..<3:
        m[0] = mk(i)
        f := m.get(0, d)
        total += f(1) + f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_array_holder_overwrite <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    arr: [Holder] = []
    push(arr, mk(0))
    for i in 0..<3:
        arr[0] = mk(i)
        total += arr[0].f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_local_closure_overwrite <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    f := mk(0)
    for i in 0..<3:
        f = mk(i)
        total += f(1) + f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_field_closure_overwrite <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mkf(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    h := Holder(mkf(0), 0)
    for i in 0..<3:
        h.f = mkf(i)
        total += h.f(1) + h.f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_fixed_array_closure_env <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        a: [1]fn(int) -> int = [mk(i)]
        total += a[0](1)
    return total

fn main():
    println(str(work()))
TY

mk own_loop_local_return_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work(n: int) -> int:
    for i in 0..<2:
        f := mk(n + i)
        return f(1) + f(2)
    return 0

fn main():
    println(str(work(3)))
TY

mk own_temp_holder_field_call <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += mk(i).f(1) + mk(i).f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_temp_array_index_call <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += [mk(i)][0](1) + [mk(i)][0](2)
    return total

fn main():
    println(str(work()))
TY

mk own_map_delete_holder_value <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    m := []int: Holder
    for i in 0..<3:
        m[0] = mk(i)
        total += m[0].f(1)
        delete m[0]
    return total

fn main():
    println(str(work()))
TY

mk own_pop_closure_local <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        arr: [fn(int) -> int] = []
        push(arr, mk(i))
        f := pop(arr)
        total += f(1) + f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_pop_holder_local <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        arr: [Holder] = []
        push(arr, mk(i))
        h := pop(arr)
        total += h.f(1) + h.f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_temp_map_index_call <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += [0: mk(i)][0](1) + [0: mk(i)][0](2)
    return total

fn main():
    println(str(work()))
TY

mk own_temp_holder_arg <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn use(h: Holder) -> int:
    return h.f(1) + h.f(2)

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += use(mk(i))
    return total

fn main():
    println(str(work()))
TY

mk own_temp_fun_arg <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn use2(f: fn(int) -> int) -> int:
    return f(1) + f(2)

fn work() -> int:
    total := 0
    for i in 0..<3:
        total += use2(mk(i))
    return total

fn main():
    println(str(work()))
TY

mk own_set_cloned_closure_local <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    f := mk(0)
    m := []int: fn(int) -> int
    for i in 0..<3:
        m[0] = mk(i)
        f = m[0]
        total += f(1) + f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_map_get_default_closure <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b

fn work() -> int:
    total := 0
    m := []int: fn(int) -> int
    for i in 0..<3:
        total += m.get(0, mk(i))(1) + m.get(0, mk(i))(2)
    return total

fn main():
    println(str(work()))
TY

mk own_map_get_default_holder <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    m := []int: Holder
    for i in 0..<3:
        h := m.get(0, mk(i))
        total += h.f(1) + h.f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_array_copy_holder_closure_env <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    for i in 0..<3:
        arr: [Holder] = []
        push(arr, mk(i))
        cp := arr
        total += cp[0].f(1) + arr[0].f(1)
    return total

fn main():
    println(str(work()))
TY

mk own_map_holder_index_local <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)

fn work() -> int:
    total := 0
    m := []int: Holder
    for i in 0..<3:
        m[0] = mk(i)
        h := m[0]
        total += h.f(1) + h.f(2)
    return total

fn main():
    println(str(work()))
TY

mk own_enum_payload_holder_local <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
enum Box:
    H(Holder)
    N
fn mk(n: int) -> Box:
    a := n + 1
    b := n + 2
    return H(Holder(fn(x: int) -> int: x + a + b, n))

fn work() -> int:
    total := 0
    for i in 0..<3:
        b := mk(i)
        match b:
            H(h): total += h.f(1) + h.f(2)
            N: total += 0
    return total

fn main():
    println(str(work()))
TY

mk own_closure_passed_to_readonly_param <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn use(f: fn(int) -> int) -> int:
    return f(1) + f(2)
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        total += use(f)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_captured_by_closure <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        g := fn(x: int) -> int: x + f(1) + f(2)
        total += g(1)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_stored_in_container <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    m := []int: fn(int) -> int
    a := []fn(int) -> int
    for i in 0..<3:
        f := mk(i)
        m[0] = f
        push(a, f)
        xs := [f]
        total += f(1) + m[0](2) + a[0](1) + xs[0](3)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_local_assign_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(0)
        f = mk(i)
        total += f(1) + f(2)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_array_from_container <<'TY'
struct Box:
    xs: [fn(int) -> int]
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    m := []int: [fn(int) -> int]
    for i in 0..<3:
        b := Box([mk(i)])
        a := b.xs
        c := m.get(0, [mk(i)])
        total += a[0](1) + c[0](2)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_array_assign_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        arr := [mk(0)]
        arr = [mk(i)]
        total += arr[0](1) + arr[0](2)
    return total
fn main():
    println(str(work()))
TY

mk own_holder_local_assign_cleanup <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(0)
        h = mk(i)
        total += h.f(1) + h.f(2)
    return total
fn main():
    println(str(work()))
TY

mk own_sink_fun_param_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn consume(f: sink fn(int) -> int) -> int:
    return f(1) + f(2)
fn work() -> int:
    total := 0
    for i in 0..<3:
        total += consume(mk(i))
    return total
fn main():
    println(str(work()))
TY

mk own_holder_passed_to_readonly_param <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn use(h: Holder) -> int:
    return h.f(1) + h.f(2)
fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        total += use(h)
    return total
fn main():
    println(str(work()))
TY

mk own_holder_captured_by_closure <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn work() -> int:
    total := 0
    for i in 0..<3:
        h := mk(i)
        g := fn(x: int) -> int: x + h.f(1) + h.f(2)
        total += g(1)
    return total
fn main():
    println(str(work()))
TY

mk own_holder_stored_in_container <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn work() -> int:
    total := 0
    m := []int: Holder
    a := []Holder
    for i in 0..<3:
        h := mk(i)
        m[0] = h
        push(a, h)
        xs := [h]
        total += h.f(1) + m[0].f(2) + a[0].f(1) + xs[0].f(3)
    return total
fn main():
    println(str(work()))
TY

mk own_map_get_local_default <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkh(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn work() -> int:
    total := 0
    mf := []int: fn(int) -> int
    mh := []int: Holder
    ma := []int: [fn(int) -> int]
    mm := []int: [int: int]
    for i in 0..<3:
        f := mk(i)
        h := mkh(i)
        a := [mk(i)]
        d := [0: i]
        total += mf.get(0, f)(1) + mh.get(0, h).f(1) + ma.get(0, a)[0](1) + mm.get(0, d).get(0, 0)
    return total
fn main():
    println(str(work()))
TY

mk own_holder_array_passed_to_readonly_param <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> Holder:
    a := n + 1
    b := n + 2
    return Holder(fn(x: int) -> int: x + a + b, n)
fn use(a: [Holder]) -> int:
    return a[0].f(1) + a[0].f(2)
fn work() -> int:
    total := 0
    for i in 0..<3:
        arr := [mk(i)]
        total += use(arr)
    return total
fn main():
    println(str(work()))
TY

mk own_map_passed_to_readonly_param <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn use(m: [int: fn(int) -> int]) -> int:
    return m[0](1) + m[0](2)
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := [0: mk(i)]
        total += use(m)
    return total
fn main():
    println(str(work()))
TY

mk own_map_captured_by_returned_closure <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn outer(n: int) -> fn(int) -> int:
    m := [0: mk(n)]
    return fn(x: int) -> int: x + m[0](1)
fn work() -> int:
    total := 0
    for i in 0..<3:
        g := outer(i)
        total += g(1)
    return total
fn main():
    println(str(work()))
TY

mk own_array_captured_by_returned_closure <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn outer(n: int) -> fn(int) -> int:
    a := [mk(n)]
    return fn(x: int) -> int: x + a[0](1)
fn work() -> int:
    total := 0
    for i in 0..<3:
        g := outer(i)
        total += g(1)
    return total
fn main():
    println(str(work()))
TY

mk own_spawn_arg_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn run(f: fn(int) -> int, x: int) -> int:
    return f(x)
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        t := spawn run(f, 1)
        total += wait(t)
    return total
fn main():
    println(str(work()))
TY

mk own_spawn_result_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        t := spawn mk(i)
        g := wait(t)
        total += g(1)
    return total
fn main():
    println(str(work()))
TY

mk own_closure_captured_by_parfor <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        acc := 0
        parallel for j in 0..<4:
            acc += f(j)
        total += acc
    return total
fn main():
    println(str(work()))
TY

mk own_holder_captured_by_parfor <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        h := Holder(mk(i), i)
        acc := 0
        parallel for j in 0..<4:
            acc += h.f(j) + h.tag
        total += acc
    return total
fn main():
    println(str(work()))
TY

mk own_closure_passed_readonly_in_parfor <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn apply(g: fn(int) -> int, x: int) -> int:
    return g(x)
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := mk(i)
        acc := 0
        parallel for j in 0..<4:
            acc += apply(f, j)
        total += acc
    return total
fn main():
    println(str(work()))
TY

mk own_map_keys_loop_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := [0: mk(i), 1: mk(i)]
        for k in keys(m):
            total += m[k](1) + k
    return total
fn main():
    println(str(work()))
TY

mk own_chan_closure_send_recv <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    ch := channel(fn(int) -> int, 2)
    chh := channel(Holder, 2)
    total := 0
    for i in 0..<3:
        f := mk(i)
        send(ch, f)
        match recv(ch):
            Some(g): total += g(1) + f(2)
            None: total += f(1)
        h := Holder(mk(i), i)
        send(chh, h)
        match recv(chh):
            Some(x): total += x.f(1)
            None: total += h.tag
    return total
fn main():
    println(str(work()))
TY

mk own_select_closure_cleanup <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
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
    return total
fn main():
    println(str(work()))
TY

mk own_chan_abandon_cleanup <<'TY'
struct Holder:
    f: fn(int) -> int
    tag: int
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    ch := channel(fn(int) -> int, 1)
    send(ch, mk(0))
    close(ch)
    chh := channel(Holder, 1)
    send(chh, Holder(mk(1), 1))
    close(chh)
    return 7
fn main():
    println(str(work()))
TY

mk own_nested_map_index_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := [0: [1: mk(i)]]
        total += m[0][1](1)
    return total
fn main():
    println(str(work()))
TY

mk own_map_array_index_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := [0: [mk(i)]]
        total += m[0][0](1)
    return total
fn main():
    println(str(work()))
TY

mk own_map_index_fresh_fun_binding <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := [0: [1: mk(i)]]
        f := m[0][1]
        total += f(1)
    return total
fn main():
    println(str(work()))
TY

mk own_fresh_array_index_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := [mk(i)][0]
        total += f(1)
        m := [[0: mk(i)]][0]
        total += m[0](1)
    return total
fn main():
    println(str(work()))
TY

mk own_fresh_struct_field_cleanup <<'TY'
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
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := mkbox(i).m
        total += m[0](1)
        a := mkbox(i).a
        total += a[0](1)
        total += mkbox(i).tag
    return total
fn main():
    println(str(work()))
TY

mk own_fresh_tuple_field_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkpair(n: int) -> ([int: fn(int) -> int], [fn(int) -> int], int):
    return ([0: mk(n)], [mk(n)], n)
fn work() -> int:
    total := 0
    for i in 0..<3:
        m := mkpair(i).0
        total += m[0](1)
        a := mkpair(i).1
        total += a[0](1)
        total += mkpair(i).2
    return total
fn main():
    println(str(work()))
TY

mk own_temp_fresh_arg_cleanup <<'TY'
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
fn work() -> int:
    total := 0
    for i in 0..<3:
        total += usem(mkbox(i).m)
        total += usea(mkbox(i).a)
        total += useb(mkbox(i))
    return total
fn main():
    println(str(work()))
TY

mk own_fresh_slice_source_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn work() -> int:
    total := 0
    for i in 0..<3:
        f := [mk(i), mk(i + 1)][0:1][0]
        total += f(1)
        s := [i, i + 1][0:1][0]
        total += s
    return total
fn main():
    println(str(work()))
TY

mk own_slice_view_arg_cleanup <<'TY'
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
fn work() -> int:
    total := 0
    for i in 0..<3:
        total += usea([mk(i), mk(i + 1)][0:1])
        total += usei([i, i + 1])
        total += usem([0: i])
    return total
fn main():
    println(str(work()))
TY

mk own_parfor_channel_closure_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn produce(ch: Channel(fn(int) -> int), n: int) -> int:
    for i in 0..<n:
        send(ch, mk(i))
    close(ch)
    return n
fn work() -> int:
    ch := channel(fn(int) -> int, 4)
    t := spawn produce(ch, 3)
    total := 0
    parallel for f in ch:
        total += f(1)
    return total + wait(t)
fn main():
    println(str(work()))
TY

mk own_option_payload_array_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkopt(n: int) -> Option([fn(int) -> int]):
    return Some([mk(n)])
fn mkopts(n: int) -> Option([int]):
    return Some([n, n + 1])
fn work() -> int:
    total := 0
    for i in 0..<3:
        match mkopt(i):
            Some(a): total += a[0](1)
            None: total += 0
        match mkopts(i):
            Some(b): total += b[1]
            None: total += 0
    return total
fn main():
    println(str(work()))
TY

mk own_match_expr_value_cleanup <<'TY'
fn mk(n: int) -> fn(int) -> int:
    a := n + 1
    b := n + 2
    return fn(x: int) -> int: x + a + b
fn mkarr(n: int) -> [fn(int) -> int]:
    return [mk(n)]
fn mkopt(n: int) -> Option(fn(int) -> int):
    return Some(mk(n))
fn work() -> int:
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
    return total
fn main():
    println(str(work()))
TY

mk own_holder_nofun_map_cleanup <<'TY'
struct Box:
    m: [int: int]
    t: int
enum E:
    A([int: int])
    B
fn work(i: int, z: inout int) -> int:
    m := []int: int
    m[0] = i
    b := Box(m, i)
    t := (m, i + 1)
    e := A(m)
    z += b.t + t.1
    match e:
        A(x): z += len(x)
        B: pass
    return len(b.m) + len(t.0)
fn main():
    total := 0
    println(str(work(3, &total) + total))
TY

mk own_holder_return_move <<'TY'
struct Box:
    m: [int: int]
    t: int
fn build(n: int) -> Result(Box, string):
    b := Box([]int: int, n)
    b.m[1] = n
    return Ok(b)
fn buildt(n: int) -> Result(([int: int], int), string):
    t := ([0: n], n)
    return Ok(t)
fn main():
    match build(7):
        Ok(b): println(str(b.m[1]) + " " + str(b.t))
        Err(e): println(e)
    match buildt(8):
        Ok(t): println(str(t.0[0]) + " " + str(t.1))
        Err(e): println(e)
TY

mk own_result_scratch_block <<'TY'
fn mkarr(n: int) -> Result([string], string):
    if n < 0:
        return Err("neg")
    return Ok(["a", "b"])
fn main():
    for i in 0..<4:
        match mkarr(i):
            Ok(xs): println(str(len(xs)) + xs[0] + xs[1])
            Err(e): println(e)
    match mkarr(2):
        Ok(xs): println(str(len(xs)))
        Err(e): println(e)
    match mkarr(-1):
        Ok(xs): println(str(len(xs)))
        Err(e): println(e)
TY

mk own_closure_capture_lastuse_move <<'TY'
struct Box:
    a: [int]
    n: int
fn make(n: int) -> fn() -> int:
    xs := [n, n + 1]
    m := [0: n, 1: n + 1]
    t := (n + 2, [n + 3])
    b := Box([n + 4], n)
    return fn() -> int: xs[0] + xs[1] + m[0] + m[1] + t.0 + t.1[0] + b.a[0] + b.n
fn main():
    total := 0
    for i in 0..<3:
        f := make(i)
        total += f()
    println(str(total))
TY

mk own_soa_local_cleanup <<'TY'
struct P:
    x: int
    y: int
fn work(n: int, z: inout int) -> int:
    ps := soa []P
    for i in 0..<n:
        push(ps, P(i, i + 1))
    z += 1
    return len(ps)
fn main():
    z := 0
    println(str(work(3, &z) + z))
TY

mk own_soa_holder_cleanup <<'TY'
struct P:
    x: int
    y: int
struct Box:
    xs: soa [P]
    tag: int
fn work(n: int, z: inout int) -> int:
    b := Box(soa []P, n)
    for i in 0..<n:
        push(b.xs, P(i, i + 1))
    z += 1
    return len(b.xs) + b.tag
fn main():
    z := 0
    println(str(work(3, &z) + z))
TY

mk own_array_holder_map_cleanup <<'TY'
fn work(z: inout int) -> int:
    a := [[0: 1], [1: 2], [2: 3]]
    z += 1
    return len(a)
fn main():
    z := 0
    println(str(work(&z) + z))
TY

mk own_fnreg_scalar_inout <<'TY'
fn work(n: int, z: inout int) -> int:
    total := 0
    for i in 0..<n:
        a := [i, i + 1]
        total += len(a)
    z += 1
    return total
fn main():
    z := 0
    println(str(work(3, &z) + z))
TY

mk own_fnreg_heapfree_struct_inout <<'TY'
struct Sink:
    n: int
    f: f32
fn work(n: int, s: inout Sink) -> int:
    total := 0
    for i in 0..<n:
        a := [i, i + 1]
        total += len(a)
    s.n += 1
    return total
fn main():
    s := Sink(0, to_f32(0.0))
    println(str(work(3, &s)) + " " + str(s.n))
TY

mk own_alias_field_lastuse_move <<'TY'
struct Box:
    xs: [int]
    tag: int
fn consume(xs: sink [int]) -> int:
    push(xs, 9)
    return len(xs) * 100 + xs[0] + xs[len(xs) - 1]
fn work() -> int:
    a := [1, 2]
    b := a
    r1 := consume(b)
    box := Box([3, 4], 5)
    r2 := consume(box.xs)
    t := ([7, 8], 9)
    v := t.0
    out := [][int]
    push(out, v)
    s := Box([10, 11], 12)
    m: [[int]] = []
    push(m, s.xs)
    n := Box([13, 14], 15)
    q := Box(n.xs, 16)
    return r1 + r2 + len(out[0]) + len(m[0]) + len(q.xs) + box.tag + n.tag
fn main():
    println(str(work()))
TY

mk own_areg_inout_heap <<'TY'
struct Tree:
    v: int
    kids: [Tree]
struct Box:
    roots: [Tree]
    tick: int
fn mk(n: int) -> Tree:
    return Tree(n, [Tree(n + 1, []Tree)])
fn work(g: inout Box, k: int) -> int:
    g.tick += 1
    t := g.roots[0]
    m := mk(k)
    return t.v + len(t.kids) + m.v + len(m.kids) + g.tick
fn main():
    box := Box([Tree(7, [Tree(1, []Tree)])], 0)
    total := 0
    for i in 0..<4:
        total += work(&box, i)
    println(str(total))
TY

mk own_selfref_enum <<'TY'
enum E:
    A(int)
    B(string, [E])
fn push_node(x: inout E, n: int):
    x = B("k" + str(n), [x, A(n)])
fn main():
    e := A(0)
    for i := 0; i < 5; i += 1:
        push_node(&e, i)
    println("ok")
TY

mk own_borrowed_param_reassign <<'TY'
fn rot(xs: [int]) -> int:
    xs = xs[1:len(xs)]
    return len(xs) + xs[0]
fn main():
    a := [1, 2, 3, 4]
    b := rot(a)
    println(str(b) + " " + str(a[0]) + " " + str(len(a)))
TY

mk own_param_rebind_write <<'TY'
struct Record:
    payload: [int]
    tick: int
fn bump(r: Record) -> Record:
    r = Record(r.payload, r.tick + 1)
    r.payload[0] = 77
    if r.tick > 0:
        r.payload[1] += 1
    return r
fn swap_in(xs: [int], ys: [int]) -> int:
    xs = ys
    xs[0] = 9
    return xs[0]
fn main():
    input := Record([11, 20], 0)
    output := bump(input)
    println(f"{input.payload[0]} {input.payload[1]} {input.tick}")
    println(f"{output.payload[0]} {output.payload[1]} {output.tick}")
    a := [1, 2]
    b := [3, 4]
    println(str(swap_in(a, b)) + " " + str(a[0]) + " " + str(b[0]))
TY

mk own_map_string_key_ownership <<'TY'
fn add_key(m: inout [string: bool], k: int):
    key := "key-" + str(k)
    m[key] = true
fn has_key(m: inout [string: bool], k: int) -> bool:
    key := "key-" + str(k)
    return m.get(key, false)
fn keys_len(m: [string: bool]) -> int:
    ks := m.keys()
    total := 0
    for k in ks:
        total += len(k)
    return total
fn main():
    m := []string: bool
    for i in 0..<64:
        add_key(&m, i)
    hit := 0
    for i in 0..<64:
        if has_key(&m, i):
            hit += 1
    ksum := keys_len(m)
    hit2 := 0
    for i in 0..<64:
        if has_key(&m, i):
            hit2 += 1
    println(str(len(m)) + " " + str(hit) + " " + str(ksum) + " " + str(hit2))
TY

mk own_callval_push <<'TY'
struct R:
    s: string
    n: int
fn mk(i: int) -> R:
    return R("k" + str(i), i)
fn main():
    f := fn(i: int) -> R: mk(i)
    xs := []R
    for i := 0; i < 8; i += 1:
        push(xs, f(i))
    println(str(len(xs)) + " " + xs[7].s)
TY

mk own_walk_cstr/main <<'TY'
package main
import "core:io"
fn run():
    good := 0
    total := 0
    match io.walk("bench/allocator"):
        Ok(v):
            for p in v:
                if len(p) == 24:
                    total += 1
                    match io.lstat(p):
                        Ok(_): good += 1
                        Err(_): pass
            println("walk total=" + str(total) + " good=" + str(good) + " n=" + str(len(v)))
        Err(e): println("walk err " + str(e))
fn main():
    run()
TY

CASES="own_temps own_break_continue own_escape_string own_outer_assign own_slice_escape own_map_escape own_struct_escape own_closure_capture own_return_loop own_nested own_containers own_spawn own_return_after_loop own_large_temps own_borrowed_param own_worker_scratch_send own_return_move own_fresh_move own_borrow_let own_payload_borrow own_call_scratch own_scratch_return own_call_region own_string_accum own_acc_alias own_large_growth own_ro_inout_borrow own_match_borrow_ret own_set_move own_outer_promo own_slice_view own_fixed_array_call own_outer_scalar_field own_pure_call own_parfor_scratch own_worker_escape_struct own_str_scope own_scope_chan own_chan_cell own_chan_cell_reuse own_map_push own_scope_view own_scope_escape own_scope_nested own_task_reclaim own_fn_region own_void_loop_return own_map_lookup own_closure_fnreg own_block_scratch own_closure_loop own_heap_fnreg own_heap_closure_fnreg own_sink_move own_sink_lastuse own_inout_noalias own_lastuse_move own_loop_move own_ctor_move own_map_destroy own_map_loop_destroy own_nested_map_destroy own_fn_map_exit own_struct_map_destroy own_enum_map_destroy own_array_map_destroy own_array_composite_map_destroy own_recursive_array_map_destroy own_map_len_read own_array_exit_destroy own_map_cow_snapshot own_param_readonly own_closure_env own_closure_comp_capture own_runtime_attrs own_closure_copy_env own_closure_map_env own_closure_env_finalizer own_closure_return_env own_array_closure_env own_holder_closure_env own_option_closure_env own_block_closure_env own_array_copy_closure_env own_array_holder_closure_env own_callval_temp_closure_env own_map_recreate_desc own_map_holder_overwrite own_map_fun_read_call own_fun_index_local own_map_holder_local_assign own_struct_array_field_closure_env own_struct_map_field_closure_env own_fun_field_local own_fun_mapget_local own_array_holder_overwrite own_local_closure_overwrite own_field_closure_overwrite own_fixed_array_closure_env own_loop_local_return_cleanup own_temp_holder_field_call own_temp_array_index_call own_map_delete_holder_value own_pop_closure_local own_pop_holder_local own_temp_map_index_call own_temp_holder_arg own_temp_fun_arg own_set_cloned_closure_local own_map_get_default_closure own_map_get_default_holder own_array_copy_holder_closure_env own_map_holder_index_local own_enum_payload_holder_local own_closure_passed_to_readonly_param own_closure_captured_by_closure own_closure_stored_in_container own_closure_local_assign_cleanup own_closure_array_from_container own_closure_array_assign_cleanup own_holder_local_assign_cleanup own_sink_fun_param_cleanup own_holder_passed_to_readonly_param own_holder_captured_by_closure own_holder_stored_in_container own_map_get_local_default own_holder_array_passed_to_readonly_param own_map_passed_to_readonly_param own_map_captured_by_returned_closure own_array_captured_by_returned_closure own_spawn_arg_cleanup own_spawn_result_cleanup own_closure_captured_by_parfor own_holder_captured_by_parfor own_closure_passed_readonly_in_parfor own_map_keys_loop_cleanup own_chan_closure_send_recv own_select_closure_cleanup own_chan_abandon_cleanup own_nested_map_index_cleanup own_map_array_index_cleanup own_map_index_fresh_fun_binding own_fresh_array_index_cleanup own_fresh_struct_field_cleanup own_fresh_tuple_field_cleanup own_temp_fresh_arg_cleanup own_fresh_slice_source_cleanup own_slice_view_arg_cleanup own_parfor_channel_closure_cleanup own_option_payload_array_cleanup own_match_expr_value_cleanup own_holder_nofun_map_cleanup own_holder_return_move own_result_scratch_block own_closure_capture_lastuse_move own_soa_local_cleanup own_soa_holder_cleanup own_array_holder_map_cleanup own_fnreg_scalar_inout own_fnreg_heapfree_struct_inout own_alias_field_lastuse_move own_areg_inout_heap own_selfref_enum own_borrowed_param_reassign own_param_rebind_write own_map_string_key_ownership own_callval_push own_walk_cstr/main"
bad=0
pass=0
run_own_case() {
    f="$1"
    if ! "$TY" --backend=c --cc "$CC" "$T/$f.ty" -o "$T/${f}_c" >"$T/$f.cbuild" 2>&1; then
        echo "FAIL llvm-own: C build failed for $f"
        cat "$T/$f.cbuild"
        return 1
    fi
    if ! "$TY" --backend=llvm --cc "$CC" "$T/$f.ty" -o "$T/${f}_ll" >"$T/$f.llbuild" 2>&1; then
        echo "FAIL llvm-own: LLVM build failed for $f"
        cat "$T/$f.llbuild"
        return 1
    fi
    "$T/${f}_c" >"$T/$f.cout" 2>"$T/$f.cerr"; rc_c=$?
    "$T/${f}_ll" >"$T/$f.llout" 2>"$T/$f.llerr"; rc_ll=$?
    if [ "$rc_c" != "$rc_ll" ] || ! cmp -s "$T/$f.cout" "$T/$f.llout" ||
            ! cmp -s "$T/$f.cerr" "$T/$f.llerr"; then
        echo "FAIL llvm-own: parity mismatch in $f (exit C=$rc_c LLVM=$rc_ll)"
        diff -u "$T/$f.cout" "$T/$f.llout" | head -20
        diff -u "$T/$f.cerr" "$T/$f.llerr" | head -20
        return 1
    fi
    return 0
}
nrun=0
for f in $CASES; do
    ( if run_own_case "$f"; then echo PASS; else echo FAIL; fi ) >"$T/$f.res" 2>&1 &
    nrun=$((nrun + 1))
    if [ "$nrun" -ge 4 ]; then wait; nrun=0; fi
done
wait
for f in $CASES; do
    if grep -qx 'PASS' "$T/$f.res" 2>/dev/null; then
        pass=$((pass + 1))
    else
        bad=1
        grep -vx 'PASS' "$T/$f.res" 2>/dev/null | grep -vx 'FAIL' >&2 || true
    fi
done

# IR contracts: a non-escaping temp loop emits region push/reset/pop; a loop
# pushing into an outer container stays on the never-freed path.
if "$TY" --emit-llvm "$T/own_temps.ty" >"$T/own_temps.ll" 2>"$T/own_temps.ll.err" &&
        grep -q 'call void @ty_ll_reg_push()' "$T/own_temps.ll" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_temps.ll" &&
        grep -q 'call void @ty_ll_reg_pop()' "$T/own_temps.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: non-escaping loop IR lacks region calls" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_escape_string.ty" >"$T/own_escape_string.ll" 2>"$T/own_escape_string.ll.err" &&
        grep -q 'call ptr @ty_ll_str_concat' "$T/own_escape_string.ll" &&
        grep -q 'call void @ty_ll_reg_push()' "$T/own_escape_string.ll" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_escape_string.ll" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_escape_string.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: escaping outer-push loop lacks promoted scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fixed_array_call.ty" >"$T/own_fixed_array_call.ll" 2>"$T/own_fixed_array_call.ll.err" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_fixed_array_call.ll" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_fixed_array_call.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fixed-array call loop lacks promoted scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_worker_scratch_send.ty" >"$T/own_worker_scratch_send.ll" 2>"$T/own_worker_scratch_send.ll.err" &&
        grep -q 'define .*@ty_parfor_' "$T/own_worker_scratch_send.ll" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_worker_scratch_send.ll" &&
        grep -q 'call void @ty_ll_esc_end()' "$T/own_worker_scratch_send.ll" &&
        grep -qE 'define .*@esc_[0-9]+' "$T/own_worker_scratch_send.ll" &&
        grep -q 'call void @ty_ll_reg_push()' "$T/own_worker_scratch_send.ll" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_worker_scratch_send.ll" &&
        grep -q 'call void @ty_ll_reg_pop()' "$T/own_worker_scratch_send.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: escaping parallel-for worker lacks escape-copy/scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_worker_escape_struct.ty" >"$T/own_worker_escape_struct.ll" 2>"$T/own_worker_escape_struct.ll.err" &&
        grep -q 'call ptr @ty_ll_chan_send_begin(ptr' "$T/own_worker_escape_struct.ll" &&
        grep -qE 'call ptr @ty_ll_str_(clone|clone_or_ref)\(ptr' "$T/own_worker_escape_struct.ll" &&
        grep -qE 'define .*@esc_[0-9]+' "$T/own_worker_escape_struct.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: struct escape-copy helper missing" >&2
    cat "$T/own_worker_escape_struct.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_parfor_scratch.ty" >"$T/own_parfor_scratch.ll" 2>"$T/own_parfor_scratch.ll.err" &&
        grep -q 'define internal ptr @ty_parfor_' "$T/own_parfor_scratch.ll" &&
        grep -q 'call void @ty_ll_task_start_worker(ptr' "$T/own_parfor_scratch.ll" &&
        grep -q 'call void @ty_ll_reg_push()' "$T/own_parfor_scratch.ll" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_parfor_scratch.ll" &&
        grep -q 'call void @ty_ll_reg_pop()' "$T/own_parfor_scratch.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: non-escaping parallel-for worker lacks loop scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fn_region.ty" >"$T/own_fn_region.ll" 2>"$T/own_fn_region.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_fn_region.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_pop()' "$T/own_fn_region.ll")" = "1" ] &&
        ! grep -q 'call void @ty_ll_reg_push()' "$T/own_fn_region.ll" &&
        [ "$(grep -c 'call void @ty_ll_scope_begin()' "$T/own_fn_region.ll")" = "1" ] &&
        ! grep -q 'call void @ty_ll_reg_reset()' "$T/own_fn_region.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: scalar-returning allocating fn lacks single function region" >&2
    cat "$T/own_fn_region.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_sink_move.ty" >"$T/own_sink_move.ll" 2>"$T/own_sink_move.ll.err" &&
        ! grep -q '@clone_' "$T/own_sink_move.ll" &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_sink_move.ll")" = "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh sink argument still cloned" >&2
    cat "$T/own_sink_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_get_default_closure.ty" >"$T/own_map_get_default_closure.ll" 2>"$T/own_map_get_default_closure.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_get_default_closure.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_map_get_default_closure.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_get_default_closure.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map.get default closure cleanup IR mismatch" >&2
    cat "$T/own_map_get_default_closure.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_get_default_holder.ty" >"$T/own_map_get_default_holder.ll" 2>"$T/own_map_get_default_holder.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_get_default_holder.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_map_get_default_holder.ll" &&
        grep -qE 'call void @destroy_[0-9]+\(' "$T/own_map_get_default_holder.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_get_default_holder.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map.get default holder cleanup IR mismatch" >&2
    cat "$T/own_map_get_default_holder.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_copy_holder_closure_env.ty" >"$T/own_array_copy_holder_closure_env.ll" 2>"$T/own_array_copy_holder_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_copy_holder_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_array_copy_holder_closure_env.ll" &&
        grep -qE 'call void @destroy_[0-9]+\(' "$T/own_array_copy_holder_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_array_copy_holder_closure_env.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array-of-holder closure copy cleanup IR mismatch" >&2
    cat "$T/own_array_copy_holder_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_holder_index_local.ty" >"$T/own_map_holder_index_local.ll" 2>"$T/own_map_holder_index_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_holder_index_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_map_holder_index_local.ll" &&
        grep -qE 'call void @destroy_[0-9]+\(' "$T/own_map_holder_index_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_holder_index_local.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map index holder local cleanup IR mismatch" >&2
    cat "$T/own_map_holder_index_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_enum_payload_holder_local.ty" >"$T/own_enum_payload_holder_local.ll" 2>"$T/own_enum_payload_holder_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_enum_payload_holder_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_enum_payload_holder_local.ll" &&
        grep -qE 'call void @destroy_[0-9]+\(' "$T/own_enum_payload_holder_local.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_enum_payload_holder_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_enum_payload_holder_local.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: enum payload holder local cleanup IR mismatch" >&2
    cat "$T/own_enum_payload_holder_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_passed_to_readonly_param.ty" >"$T/own_closure_passed_to_readonly_param.ll" 2>"$T/own_closure_passed_to_readonly_param.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_passed_to_readonly_param.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_passed_to_readonly_param.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure passed to read-only param cleanup IR mismatch" >&2
    cat "$T/own_closure_passed_to_readonly_param.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_captured_by_closure.ty" >"$T/own_closure_captured_by_closure.ll" 2>"$T/own_closure_captured_by_closure.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_captured_by_closure.ll")" -ge "2" ] &&
        ! grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_closure_captured_by_closure.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_captured_by_closure.ll")" -ge "5" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure captured by closure cleanup IR mismatch" >&2
    cat "$T/own_closure_captured_by_closure.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_stored_in_container.ty" >"$T/own_closure_stored_in_container.ll" 2>"$T/own_closure_stored_in_container.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_stored_in_container.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_closure_stored_in_container.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_stored_in_container.ll")" -ge "3" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure stored in container cleanup IR mismatch" >&2
    cat "$T/own_closure_stored_in_container.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_local_assign_cleanup.ty" >"$T/own_closure_local_assign_cleanup.ll" 2>"$T/own_closure_local_assign_cleanup.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_local_assign_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_local_assign_cleanup.ll")" -ge "3" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: assigned closure local cleanup IR mismatch" >&2
    cat "$T/own_closure_local_assign_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_array_from_container.ty" >"$T/own_closure_array_from_container.ll" 2>"$T/own_closure_array_from_container.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_array_from_container.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_closure_array_from_container.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_array_from_container.ll")" -ge "4" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure array from container cleanup IR mismatch" >&2
    cat "$T/own_closure_array_from_container.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_array_assign_cleanup.ty" >"$T/own_closure_array_assign_cleanup.ll" 2>"$T/own_closure_array_assign_cleanup.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_array_assign_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_array_assign_cleanup.ll")" -ge "3" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_closure_array_assign_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: assigned closure-array local cleanup IR mismatch" >&2
    cat "$T/own_closure_array_assign_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_local_assign_cleanup.ty" >"$T/own_holder_local_assign_cleanup.ll" 2>"$T/own_holder_local_assign_cleanup.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_local_assign_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_local_assign_cleanup.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_holder_local_assign_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: assigned holder local cleanup IR mismatch" >&2
    cat "$T/own_holder_local_assign_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_sink_fun_param_cleanup.ty" >"$T/own_sink_fun_param_cleanup.ll" 2>"$T/own_sink_fun_param_cleanup.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_sink_fun_param_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_sink_fun_param_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: sink fun param cleanup IR mismatch" >&2
    cat "$T/own_sink_fun_param_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_passed_to_readonly_param.ty" >"$T/own_holder_passed_to_readonly_param.ll" 2>"$T/own_holder_passed_to_readonly_param.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_passed_to_readonly_param.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_passed_to_readonly_param.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: holder passed to read-only param cleanup IR mismatch" >&2
    cat "$T/own_holder_passed_to_readonly_param.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_captured_by_closure.ty" >"$T/own_holder_captured_by_closure.ll" 2>"$T/own_holder_captured_by_closure.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_captured_by_closure.ll")" -ge "2" ] &&
        ! grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_holder_captured_by_closure.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_holder_captured_by_closure.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @destroy_' "$T/own_holder_captured_by_closure.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: holder captured by closure cleanup IR mismatch" >&2
    cat "$T/own_holder_captured_by_closure.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_stored_in_container.ty" >"$T/own_holder_stored_in_container.ll" 2>"$T/own_holder_stored_in_container.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_stored_in_container.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_holder_stored_in_container.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_stored_in_container.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_holder_stored_in_container.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_holder_stored_in_container.ll")" -ge "2" ] &&
        grep -qF 'call void @map_0_destroy(ptr' "$T/own_holder_stored_in_container.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: holder stored in container cleanup IR mismatch" >&2
    cat "$T/own_holder_stored_in_container.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_get_local_default.ty" >"$T/own_map_get_local_default.ll" 2>"$T/own_map_get_local_default.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_get_local_default.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_retain(ptr' "$T/own_map_get_local_default.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_get_local_default.ll")" -ge "4" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map.get local default container cleanup IR mismatch" >&2
    cat "$T/own_map_get_local_default.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_array_passed_to_readonly_param.ty" >"$T/own_holder_array_passed_to_readonly_param.ll" 2>"$T/own_holder_array_passed_to_readonly_param.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_array_passed_to_readonly_param.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_array_passed_to_readonly_param.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_holder_array_passed_to_readonly_param.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_holder_array_passed_to_readonly_param.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: holder array passed to read-only param cleanup IR mismatch" >&2
    cat "$T/own_holder_array_passed_to_readonly_param.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_passed_to_readonly_param.ty" >"$T/own_map_passed_to_readonly_param.ll" 2>"$T/own_map_passed_to_readonly_param.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_passed_to_readonly_param.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_passed_to_readonly_param.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @map_0_destroy' "$T/own_map_passed_to_readonly_param.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map passed to read-only param cleanup IR mismatch" >&2
    cat "$T/own_map_passed_to_readonly_param.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_captured_by_returned_closure.ty" >"$T/own_map_captured_by_returned_closure.ll" 2>"$T/own_map_captured_by_returned_closure.ll.err" &&
        ! grep -qF 'call %tycho_map @clone_' "$T/own_map_captured_by_returned_closure.ll" &&
        grep -qF 'call void @map_0_destroy(ptr' "$T/own_map_captured_by_returned_closure.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_captured_by_returned_closure.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map captured by returned closure cleanup IR mismatch" >&2
    cat "$T/own_map_captured_by_returned_closure.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_captured_by_returned_closure.ty" >"$T/own_array_captured_by_returned_closure.ll" 2>"$T/own_array_captured_by_returned_closure.ll.err" &&
        ! grep -qF 'call %tycho_arr @clone_' "$T/own_array_captured_by_returned_closure.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_array_captured_by_returned_closure.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_captured_by_returned_closure.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array captured by returned closure cleanup IR mismatch" >&2
    cat "$T/own_array_captured_by_returned_closure.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_spawn_arg_cleanup.ty" >"$T/own_spawn_arg_cleanup.ll" 2>"$T/own_spawn_arg_cleanup.ll.err" &&
        grep -qF 'define internal ptr @ty_spawn_' "$T/own_spawn_arg_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_spawn_arg_cleanup.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @ty_ll_env_retain(ptr' "$T/own_spawn_arg_cleanup.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: spawn argument cleanup IR mismatch" >&2
    cat "$T/own_spawn_arg_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_spawn_result_cleanup.ty" >"$T/own_spawn_result_cleanup.ll" 2>"$T/own_spawn_result_cleanup.ll.err" &&
        grep -qF 'call ptr @ty_ll_task_ret(ptr' "$T/own_spawn_result_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_spawn_result_cleanup.ll")" -ge "3" ] &&
        ! grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_spawn_result_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: spawn result ownership IR mismatch" >&2
    cat "$T/own_spawn_result_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_captured_by_parfor.ty" >"$T/own_closure_captured_by_parfor.ll" 2>"$T/own_closure_captured_by_parfor.ll.err" &&
        grep -qF 'define internal ptr @ty_parfor_' "$T/own_closure_captured_by_parfor.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_captured_by_parfor.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_captured_by_parfor.ll")" -ge "3" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure captured by parfor cleanup IR mismatch" >&2
    cat "$T/own_closure_captured_by_parfor.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_captured_by_parfor.ty" >"$T/own_holder_captured_by_parfor.ll" 2>"$T/own_holder_captured_by_parfor.ll.err" &&
        grep -qF 'define internal ptr @ty_parfor_' "$T/own_holder_captured_by_parfor.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_captured_by_parfor.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_holder_captured_by_parfor.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_captured_by_parfor.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: holder captured by parfor cleanup IR mismatch" >&2
    cat "$T/own_holder_captured_by_parfor.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_passed_readonly_in_parfor.ty" >"$T/own_closure_passed_readonly_in_parfor.ll" 2>"$T/own_closure_passed_readonly_in_parfor.ll.err" &&
        grep -qF 'define internal ptr @ty_parfor_' "$T/own_closure_passed_readonly_in_parfor.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_passed_readonly_in_parfor.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_passed_readonly_in_parfor.ll")" -ge "3" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure passed read-only in parfor cleanup IR mismatch" >&2
    cat "$T/own_closure_passed_readonly_in_parfor.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_keys_loop_cleanup.ty" >"$T/own_map_keys_loop_cleanup.ll" 2>"$T/own_map_keys_loop_cleanup.ll.err" &&
        grep -qF 'call %tycho_arr @map_0_keys' "$T/own_map_keys_loop_cleanup.ll" &&
        grep -qF 'call %tycho_fn @map_0_get' "$T/own_map_keys_loop_cleanup.ll" &&
        grep -qF 'call void @map_0_destroy' "$T/own_map_keys_loop_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_map_keys_loop_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map keys loop cleanup IR mismatch" >&2
    cat "$T/own_map_keys_loop_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_chan_closure_send_recv.ty" >"$T/own_chan_closure_send_recv.ll" 2>"$T/own_chan_closure_send_recv.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_chan_send(ptr' "$T/own_chan_closure_send_recv.ll")" -ge "2" ] &&
        [ "$(grep -c 'call i32 @ty_ll_chan_recv(ptr' "$T/own_chan_closure_send_recv.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_chan_closure_send_recv.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_chan_closure_send_recv.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_chan_closure_send_recv.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @ty_ll_env_retain(ptr' "$T/own_chan_closure_send_recv.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: channel closure send/recv cleanup IR mismatch" >&2
    cat "$T/own_chan_closure_send_recv.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_select_closure_cleanup.ty" >"$T/own_select_closure_cleanup.ll" 2>"$T/own_select_closure_cleanup.ll.err" &&
        [ "$(grep -c 'call i32 @ty_ll_chan_try_recv(ptr' "$T/own_select_closure_cleanup.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_select_closure_cleanup.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_select_closure_cleanup.ll")" -ge "3" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_select_closure_cleanup.ll")" -ge "4" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: select-bound closure cleanup IR mismatch" >&2
    cat "$T/own_select_closure_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_chan_abandon_cleanup.ty" >"$T/own_chan_abandon_cleanup.ll" 2>"$T/own_chan_abandon_cleanup.ll.err" &&
        [ "$(grep -c 'call i32 @ty_ll_chan_try_recv(ptr' "$T/own_chan_abandon_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_chan_free(ptr' "$T/own_chan_abandon_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_chan_abandon_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @destroy_' "$T/own_chan_abandon_cleanup.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: abandoned channel drain cleanup IR mismatch" >&2
    cat "$T/own_chan_abandon_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_nested_map_index_cleanup.ty" >"$T/own_nested_map_index_cleanup.ll" 2>"$T/own_nested_map_index_cleanup.ll.err" &&
        grep -qF 'call %tycho_map @map_0_get' "$T/own_nested_map_index_cleanup.ll" &&
        grep -qF 'call %tycho_fn @map_1_get' "$T/own_nested_map_index_cleanup.ll" &&
        [ "$(grep -c 'call void @map_0_destroy(ptr' "$T/own_nested_map_index_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @map_1_destroy(ptr' "$T/own_nested_map_index_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_nested_map_index_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: nested map index cleanup IR mismatch" >&2
    cat "$T/own_nested_map_index_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_array_index_cleanup.ty" >"$T/own_map_array_index_cleanup.ll" 2>"$T/own_map_array_index_cleanup.ll.err" &&
        grep -qF 'call %tycho_arr @map_0_get' "$T/own_map_array_index_cleanup.ll" &&
        [ "$(grep -c 'call %tycho_arr @clone_0' "$T/own_map_array_index_cleanup.ll")" -ge "1" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_map_array_index_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_array_index_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map array index cleanup IR mismatch" >&2
    cat "$T/own_map_array_index_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_index_fresh_fun_binding.ty" >"$T/own_map_index_fresh_fun_binding.ll" 2>"$T/own_map_index_fresh_fun_binding.ll.err" &&
        grep -qF 'call %tycho_map @map_0_get' "$T/own_map_index_fresh_fun_binding.ll" &&
        grep -qF 'call %tycho_fn @map_1_get' "$T/own_map_index_fresh_fun_binding.ll" &&
        [ "$(grep -c 'call void @map_0_destroy(ptr' "$T/own_map_index_fresh_fun_binding.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @map_1_destroy(ptr' "$T/own_map_index_fresh_fun_binding.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_index_fresh_fun_binding.ll")" -ge "3" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh map index fun binding cleanup IR mismatch" >&2
    cat "$T/own_map_index_fresh_fun_binding.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fresh_array_index_cleanup.ty" >"$T/own_fresh_array_index_cleanup.ll" 2>"$T/own_fresh_array_index_cleanup.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_fresh_array_index_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fresh_array_index_cleanup.ll")" -ge "3" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fresh_array_index_cleanup.ll" &&
        grep -qF 'call void @map_0_destroy' "$T/own_fresh_array_index_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh array index cleanup IR mismatch" >&2
    cat "$T/own_fresh_array_index_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fresh_struct_field_cleanup.ty" >"$T/own_fresh_struct_field_cleanup.ll" 2>"$T/own_fresh_struct_field_cleanup.ll.err" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_fresh_struct_field_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_fresh_struct_field_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fresh_struct_field_cleanup.ll")" -ge "4" ] &&
        grep -qF 'call void @map_0_destroy' "$T/own_fresh_struct_field_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fresh_struct_field_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh struct field cleanup IR mismatch" >&2
    cat "$T/own_fresh_struct_field_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fresh_tuple_field_cleanup.ty" >"$T/own_fresh_tuple_field_cleanup.ll" 2>"$T/own_fresh_tuple_field_cleanup.ll.err" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_fresh_tuple_field_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_fresh_tuple_field_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fresh_tuple_field_cleanup.ll")" -ge "4" ] &&
        grep -qF 'call void @map_0_destroy' "$T/own_fresh_tuple_field_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fresh_tuple_field_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh tuple field cleanup IR mismatch" >&2
    cat "$T/own_fresh_tuple_field_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_fresh_arg_cleanup.ty" >"$T/own_temp_fresh_arg_cleanup.ll" 2>"$T/own_temp_fresh_arg_cleanup.ll.err" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_temp_fresh_arg_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_temp_fresh_arg_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_temp_fresh_arg_cleanup.ll")" -ge "4" ] &&
        grep -qF 'call void @map_0_destroy' "$T/own_temp_fresh_arg_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_fresh_arg_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh temporary argument cleanup IR mismatch" >&2
    cat "$T/own_temp_fresh_arg_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fresh_slice_source_cleanup.ty" >"$T/own_fresh_slice_source_cleanup.ll" 2>"$T/own_fresh_slice_source_cleanup.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_arr_slice' "$T/own_fresh_slice_source_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_fresh_slice_source_cleanup.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fresh_slice_source_cleanup.ll")" -ge "4" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fresh_slice_source_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fresh slice source cleanup IR mismatch" >&2
    cat "$T/own_fresh_slice_source_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_slice_view_arg_cleanup.ty" >"$T/own_slice_view_arg_cleanup.ll" 2>"$T/own_slice_view_arg_cleanup.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_arr_slice' "$T/own_slice_view_arg_cleanup.ll")" -ge "1" ] &&
        ! grep -qF 'call void @ty_ll_arr_view' "$T/own_slice_view_arg_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_slice_view_arg_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_slice_view_arg_cleanup.ll")" -ge "2" ] &&
        grep -qF 'call void @map_0_destroy' "$T/own_slice_view_arg_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_slice_view_arg_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: slice view argument cleanup IR mismatch" >&2
    cat "$T/own_slice_view_arg_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_parfor_channel_closure_cleanup.ty" >"$T/own_parfor_channel_closure_cleanup.ll" 2>"$T/own_parfor_channel_closure_cleanup.ll.err" &&
        grep -qF 'define internal ptr @ty_parfor_' "$T/own_parfor_channel_closure_cleanup.ll" &&
        grep -qF 'call i32 @ty_ll_chan_recv(ptr' "$T/own_parfor_channel_closure_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_parfor_channel_closure_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_parfor_channel_closure_cleanup.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_chan_free(ptr' "$T/own_parfor_channel_closure_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: parfor channel closure cleanup IR mismatch" >&2
    cat "$T/own_parfor_channel_closure_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_option_payload_array_cleanup.ty" >"$T/own_option_payload_array_cleanup.ll" 2>"$T/own_option_payload_array_cleanup.ll.err" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_option_payload_array_cleanup.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_option_payload_array_cleanup.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_option_payload_array_cleanup.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_option_payload_array_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: Option payload array cleanup IR mismatch" >&2
    cat "$T/own_option_payload_array_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_match_expr_value_cleanup.ty" >"$T/own_match_expr_value_cleanup.ll" 2>"$T/own_match_expr_value_cleanup.ll.err" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_match_expr_value_cleanup.ll")" -ge "4" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_match_expr_value_cleanup.ll")" -ge "6" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_match_expr_value_cleanup.ll")" -ge "8" ] &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_match_expr_value_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: value match expression overwrite/cleanup IR mismatch" >&2
    cat "$T/own_match_expr_value_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_nofun_map_cleanup.ty" >"$T/own_holder_nofun_map_cleanup.ll" 2>"$T/own_holder_nofun_map_cleanup.ll.err" &&
        grep -qE 'call void @destroy_[0-9]+\(%S_[0-9]+ %' "$T/own_holder_nofun_map_cleanup.ll" &&
        grep -qE 'call void @destroy_[0-9]+\(%T_[0-9]+ %' "$T/own_holder_nofun_map_cleanup.ll" &&
        [ "$(grep -cE 'call void @destroy_[0-9]+\(' "$T/own_holder_nofun_map_cleanup.ll")" -ge "3" ] &&
        [ "$(grep -cE 'call void @map_[0-9]+_destroy\(ptr' "$T/own_holder_nofun_map_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: non-closure holder map cleanup IR mismatch" >&2
    cat "$T/own_holder_nofun_map_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_capture_lastuse_move.ty" >"$T/own_closure_capture_lastuse_move.ll" 2>"$T/own_closure_capture_lastuse_move.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_capture_lastuse_move.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_closure_capture_lastuse_move.ll" &&
        grep -qE 'store %tycho_arr zeroinitializer' "$T/own_closure_capture_lastuse_move.ll" &&
        ! grep -qE 'call .*@clone_[0-9]+\(' "$T/own_closure_capture_lastuse_move.ll" &&
        ! grep -qE 'call .*@ty_ll_arr_clone\(' "$T/own_closure_capture_lastuse_move.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure capture last-use move IR mismatch" >&2
    cat "$T/own_closure_capture_lastuse_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_soa_local_cleanup.ty" >"$T/own_soa_local_cleanup.ll" 2>"$T/own_soa_local_cleanup.ll.err" &&
        grep -qF 'store %Soa_0 zeroinitializer' "$T/own_soa_local_cleanup.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_soa_local_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: SoA local buffer cleanup IR mismatch" >&2
    cat "$T/own_soa_local_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_soa_holder_cleanup.ty" >"$T/own_soa_holder_cleanup.ll" 2>"$T/own_soa_holder_cleanup.ll.err" &&
        [ "$(grep -cE 'call void @destroy_[0-9]+\(%S_[0-9]+ %' "$T/own_soa_holder_cleanup.ll")" -ge "1" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_soa_holder_cleanup.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: SoA holder cleanup IR mismatch" >&2
    cat "$T/own_soa_holder_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_holder_map_cleanup.ty" >"$T/own_array_holder_map_cleanup.ll" 2>"$T/own_array_holder_map_cleanup.ll.err" &&
        grep -qF 'call void @map_0_destroy(ptr' "$T/own_array_holder_map_cleanup.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_array_holder_map_cleanup.ll" &&
        grep -qF 'store %tycho_arr zeroinitializer, ptr %slot1' "$T/own_array_holder_map_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array holder map cleanup IR mismatch" >&2
    cat "$T/own_array_holder_map_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fnreg_scalar_inout.ty" >"$T/own_fnreg_scalar_inout.ll" 2>"$T/own_fnreg_scalar_inout.ll.err" &&
        grep -qF 'call void @ty_ll_fnreg_push()' "$T/own_fnreg_scalar_inout.ll" &&
        grep -qF 'call void @ty_ll_fnreg_pop()' "$T/own_fnreg_scalar_inout.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: scalar inout fnreg IR mismatch" >&2
    cat "$T/own_fnreg_scalar_inout.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fnreg_heapfree_struct_inout.ty" >"$T/own_fnreg_heapfree_struct_inout.ll" 2>"$T/own_fnreg_heapfree_struct_inout.ll.err" &&
        grep -qF 'call void @ty_ll_fnreg_push()' "$T/own_fnreg_heapfree_struct_inout.ll" &&
        grep -qF 'call void @ty_ll_fnreg_pop()' "$T/own_fnreg_heapfree_struct_inout.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: heap-free struct inout fnreg IR mismatch" >&2
    cat "$T/own_fnreg_heapfree_struct_inout.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_areg_inout_heap.ty" >"$T/own_areg_inout_heap.ll" 2>"$T/own_areg_inout_heap.ll.err" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_areg_inout_heap.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_areg_inout_heap.ll" &&
        grep -qF 'call void @ty_ll_ret_begin()' "$T/own_areg_inout_heap.ll" &&
        grep -qF 'call void @ty_ll_ret_end()' "$T/own_areg_inout_heap.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: by-ref heap function arena / ret copy-out IR mismatch" >&2
    cat "$T/own_areg_inout_heap.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_alias_field_lastuse_move.ty" >"$T/own_alias_field_lastuse_move.ll" 2>"$T/own_alias_field_lastuse_move.ll.err" &&
        ! grep -qE 'call .*@clone_[0-9]+\(' "$T/own_alias_field_lastuse_move.ll" &&
        ! grep -qE 'call .*@ty_ll_arr_clone\(' "$T/own_alias_field_lastuse_move.ll" &&
        [ "$(grep -cE 'store (%S_[0-9]+|%T_[0-9]+|%tycho_arr) zeroinitializer' "$T/own_alias_field_lastuse_move.ll")" -ge "4" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: alias/field last-use move IR mismatch" >&2
    cat "$T/own_alias_field_lastuse_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_set_cloned_closure_local.ty" >"$T/own_set_cloned_closure_local.ll" 2>"$T/own_set_cloned_closure_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_set_cloned_closure_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_set_cloned_closure_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_set_cloned_closure_local.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: cloned-RHS assignment destroy IR mismatch" >&2
    cat "$T/own_set_cloned_closure_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_fun_arg.ty" >"$T/own_temp_fun_arg.ll" 2>"$T/own_temp_fun_arg.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_fun_arg.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_temp_fun_arg.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: temporary fn arg cleanup IR mismatch" >&2
    cat "$T/own_temp_fun_arg.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_holder_arg.ty" >"$T/own_temp_holder_arg.ll" 2>"$T/own_temp_holder_arg.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_holder_arg.ll" &&
        grep -qF 'call void @destroy_0' "$T/own_temp_holder_arg.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_temp_holder_arg.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: temporary holder arg cleanup IR mismatch" >&2
    cat "$T/own_temp_holder_arg.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_map_index_call.ty" >"$T/own_temp_map_index_call.ll" 2>"$T/own_temp_map_index_call.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_map_index_call.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_temp_map_index_call.ll" &&
        [ "$(grep -c 'call void @map_0_destroy(ptr' "$T/own_temp_map_index_call.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: temporary map index call cleanup IR mismatch" >&2
    cat "$T/own_temp_map_index_call.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_pop_holder_local.ty" >"$T/own_pop_holder_local.ll" 2>"$T/own_pop_holder_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_pop_holder_local.ll" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_pop_holder_local.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_pop_holder_local.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: pop holder local cleanup IR mismatch" >&2
    cat "$T/own_pop_holder_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_pop_closure_local.ty" >"$T/own_pop_closure_local.ll" 2>"$T/own_pop_closure_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_pop_closure_local.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_pop_closure_local.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_pop_closure_local.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: pop closure local cleanup IR mismatch" >&2
    cat "$T/own_pop_closure_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_delete_holder_value.ty" >"$T/own_map_delete_holder_value.ll" 2>"$T/own_map_delete_holder_value.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_delete_holder_value.ll" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_map_delete_holder_value.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_map_delete_holder_value.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map delete value destroy IR mismatch" >&2
    cat "$T/own_map_delete_holder_value.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_array_index_call.ty" >"$T/own_temp_array_index_call.ll" 2>"$T/own_temp_array_index_call.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_array_index_call.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_temp_array_index_call.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_temp_array_index_call.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: temporary array index call cleanup IR mismatch" >&2
    cat "$T/own_temp_array_index_call.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_temp_holder_field_call.ty" >"$T/own_temp_holder_field_call.ll" 2>"$T/own_temp_holder_field_call.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_temp_holder_field_call.ll" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_temp_holder_field_call.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_temp_holder_field_call.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: temporary holder field call cleanup IR mismatch" >&2
    cat "$T/own_temp_holder_field_call.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_loop_local_return_cleanup.ty" >"$T/own_loop_local_return_cleanup.ll" 2>"$T/own_loop_local_return_cleanup.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_loop_local_return_cleanup.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_loop_local_return_cleanup.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: loop-local early return cleanup IR mismatch" >&2
    cat "$T/own_loop_local_return_cleanup.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fixed_array_closure_env.ty" >"$T/own_fixed_array_closure_env.ll" 2>"$T/own_fixed_array_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fixed_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_fixed_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_fixed_array_closure_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: fixed array closure cleanup IR mismatch" >&2
    cat "$T/own_fixed_array_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_field_closure_overwrite.ty" >"$T/own_field_closure_overwrite.ll" 2>"$T/own_field_closure_overwrite.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_field_closure_overwrite.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_field_closure_overwrite.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: field closure overwrite destroy IR mismatch" >&2
    cat "$T/own_field_closure_overwrite.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_local_closure_overwrite.ty" >"$T/own_local_closure_overwrite.ll" 2>"$T/own_local_closure_overwrite.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_local_closure_overwrite.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_local_closure_overwrite.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: local closure overwrite destroy IR mismatch" >&2
    cat "$T/own_local_closure_overwrite.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_holder_overwrite.ty" >"$T/own_array_holder_overwrite.ll" 2>"$T/own_array_holder_overwrite.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_holder_overwrite.ll" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_array_holder_overwrite.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_array_holder_overwrite.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array holder overwrite destroy IR mismatch" >&2
    cat "$T/own_array_holder_overwrite.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fun_mapget_local.ty" >"$T/own_fun_mapget_local.ll" 2>"$T/own_fun_mapget_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fun_mapget_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_fun_mapget_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fun_mapget_local.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: mapget fun local cleanup IR mismatch" >&2
    cat "$T/own_fun_mapget_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fun_field_local.ty" >"$T/own_fun_field_local.ll" 2>"$T/own_fun_field_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fun_field_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_fun_field_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fun_field_local.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: field-read fun local cleanup IR mismatch" >&2
    cat "$T/own_fun_field_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_struct_map_field_closure_env.ty" >"$T/own_struct_map_field_closure_env.ll" 2>"$T/own_struct_map_field_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_struct_map_field_closure_env.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_struct_map_field_closure_env.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_map_destroy(ptr' "$T/own_struct_map_field_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_struct_map_field_closure_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: struct map-field closure holder cleanup IR mismatch" >&2
    cat "$T/own_struct_map_field_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_struct_array_field_closure_env.ty" >"$T/own_struct_array_field_closure_env.ll" 2>"$T/own_struct_array_field_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_struct_array_field_closure_env.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_struct_array_field_closure_env.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_struct_array_field_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_struct_array_field_closure_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: struct array-field closure holder cleanup IR mismatch" >&2
    cat "$T/own_struct_array_field_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_holder_local_assign.ty" >"$T/own_map_holder_local_assign.ll" 2>"$T/own_map_holder_local_assign.ll.err" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_map_holder_local_assign.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_map_holder_local_assign.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map local holder assignment destroy IR mismatch" >&2
    cat "$T/own_map_holder_local_assign.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fun_index_local.ty" >"$T/own_fun_index_local.ll" 2>"$T/own_fun_index_local.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_fun_index_local.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_fun_index_local.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_fun_index_local.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: indexed container fun local cleanup IR mismatch" >&2
    cat "$T/own_fun_index_local.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_fun_read_call.ty" >"$T/own_map_fun_read_call.ll" 2>"$T/own_map_fun_read_call.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_map_fun_read_call.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_map_fun_read_call.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map fun read call env balance IR mismatch" >&2
    cat "$T/own_map_fun_read_call.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_holder_overwrite.ty" >"$T/own_map_holder_overwrite.ll" 2>"$T/own_map_holder_overwrite.ll.err" &&
        [ "$(grep -c 'call void @destroy_0' "$T/own_map_holder_overwrite.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_map_holder_overwrite.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map holder overwrite destroy IR mismatch" >&2
    cat "$T/own_map_holder_overwrite.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_recreate_desc.ty" >"$T/own_map_recreate_desc.ll" 2>"$T/own_map_recreate_desc.ll.err" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_map_recreate_desc.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_map_recreate_desc.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_map_recreate_desc.ll" &&
        [ "$(grep -c 'call ptr @map_0_slot(ptr' "$T/own_map_recreate_desc.ll")" -ge "2" ] &&
        grep -qF 'call void @map_0_ensure(ptr' "$T/own_map_recreate_desc.ll" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_map_recreate_desc.ll" &&
        grep -qF 'call void @ty_ll_map_destroy(ptr' "$T/own_map_recreate_desc.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map descriptor recreate destroy IR mismatch" >&2
    cat "$T/own_map_recreate_desc.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_callval_temp_closure_env.ty" >"$T/own_callval_temp_closure_env.ll" 2>"$T/own_callval_temp_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_callval_temp_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_callval_temp_closure_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: callval temporary closure env cleanup IR mismatch" >&2
    cat "$T/own_callval_temp_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_holder_closure_env.ty" >"$T/own_array_holder_closure_env.ll" 2>"$T/own_array_holder_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_holder_closure_env.ll" &&
        [ "$(grep -c 'call void @destroy_' "$T/own_array_holder_closure_env.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_array_holder_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_array_holder_closure_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array holder closure env cleanup IR mismatch" >&2
    cat "$T/own_array_holder_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_copy_closure_env.ty" >"$T/own_array_copy_closure_env.ll" 2>"$T/own_array_copy_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_copy_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_retain(ptr' "$T/own_array_copy_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_array_copy_closure_env.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_array_copy_closure_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array closure copy cleanup IR mismatch" >&2
    cat "$T/own_array_copy_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_block_closure_env.ty" >"$T/own_block_closure_env.ll" 2>"$T/own_block_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_block_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_block_closure_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: nested-block closure env cleanup IR mismatch" >&2
    cat "$T/own_block_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_option_closure_env.ty" >"$T/own_option_closure_env.ll" 2>"$T/own_option_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_option_closure_env.ll" &&
        [ "$(grep -c 'call void @destroy_.(ptr' "$T/own_option_closure_env.ll")" -ge "2" ] &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_option_closure_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: option/enum closure payload cleanup IR mismatch" >&2
    cat "$T/own_option_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_holder_closure_env.ty" >"$T/own_holder_closure_env.ll" 2>"$T/own_holder_closure_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_holder_closure_env.ll" &&
        [ "$(grep -c 'call void @destroy_0(%S_0' "$T/own_holder_closure_env.ll")" -ge "2" ] &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_holder_closure_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: struct holder closure env cleanup IR mismatch" >&2
    cat "$T/own_holder_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_closure_env.ty" >"$T/own_array_closure_env.ll" 2>"$T/own_array_closure_env.ll.err" &&
        grep -qF 'call noalias ptr @ty_ll_alloc_env(i64' "$T/own_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_array_closure_env.ll" &&
        grep -qF 'define void @env_destroy_' "$T/own_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_array_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_array_closure_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_arr_push(ptr' "$T/own_array_closure_env.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array of closure env cleanup IR mismatch" >&2
    cat "$T/own_array_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_return_env.ty" >"$T/own_closure_return_env.ll" 2>"$T/own_closure_return_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_return_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_release(ptr' "$T/own_closure_return_env.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: returned closure env cleanup IR mismatch" >&2
    cat "$T/own_closure_return_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_env_finalizer.ty" >"$T/own_closure_env_finalizer.ll" 2>"$T/own_closure_env_finalizer.ll.err" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_env_finalizer.ll" &&
        grep -qF 'define void @env_destroy_' "$T/own_closure_env_finalizer.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_closure_env_finalizer.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure env finalizer IR mismatch" >&2
    cat "$T/own_closure_env_finalizer.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_map_env.ty" >"$T/own_closure_map_env.ll" 2>"$T/own_closure_map_env.ll.err" &&
        grep -qF 'call void @ty_ll_env_release(ptr' "$T/own_closure_map_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map closure env release IR mismatch" >&2
    cat "$T/own_closure_map_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_copy_env.ty" >"$T/own_closure_copy_env.ll" 2>"$T/own_closure_copy_env.ll.err" &&
        grep -qF 'call noalias ptr @ty_ll_alloc_env(i64' "$T/own_closure_copy_env.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_copy_env.ll" &&
        grep -qF 'define void @env_destroy_' "$T/own_closure_copy_env.ll" &&
        [ "$(grep -c 'call void @ty_ll_env_retain(ptr' "$T/own_closure_copy_env.ll")" -ge "1" ] &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_closure_copy_env.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_closure_copy_env.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_closure_copy_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: copied closure env cleanup IR mismatch" >&2
    cat "$T/own_closure_copy_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_runtime_attrs.ty" >"$T/own_runtime_attrs.ll" 2>"$T/own_runtime_attrs.ll.err" &&
        grep -qF 'declare i64 @ty_ll_str_len(ptr) nounwind readonly' "$T/own_runtime_attrs.ll" &&
        grep -qF 'declare i64 @ty_ll_map_len(ptr) nounwind readonly' "$T/own_runtime_attrs.ll" &&
        grep -qF 'declare i64 @ty_ll_map_find_s(ptr, ptr) nounwind readonly' "$T/own_runtime_attrs.ll" &&
        grep -qF 'declare i32 @ty_ll_str_eq(ptr, ptr) nounwind readonly' "$T/own_runtime_attrs.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: runtime readonly/nounwind declaration attrs mismatch" >&2
    cat "$T/own_runtime_attrs.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_comp_capture.ty" >"$T/own_closure_comp_capture.ll" 2>"$T/own_closure_comp_capture.ll.err" &&
        grep -qF 'getelementptr inbounds %Env_' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'define void @env_destroy_' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'call noalias ptr @ty_ll_alloc_env(i64' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_closure_comp_capture.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_closure_comp_capture.ll" &&
        [ "$(grep -c 'call void @ty_ll_buf_release(ptr' "$T/own_closure_comp_capture.ll")" -ge "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: composite closure capture cleanup IR mismatch" >&2
    cat "$T/own_closure_comp_capture.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_env.ty" >"$T/own_closure_env.ll" 2>"$T/own_closure_env.ll.err" &&
        grep -qF 'call noalias ptr @ty_ll_alloc_env(i64' "$T/own_closure_env.ll" &&
        grep -qF 'call void @ty_ll_env_set_finalizer(ptr' "$T/own_closure_env.ll" &&
        grep -qF 'define void @env_destroy_' "$T/own_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_closure_env.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_closure_env.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure env cleanup IR mismatch" >&2
    cat "$T/own_closure_env.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_param_readonly.ty" >"$T/own_param_readonly.ll" 2>"$T/own_param_readonly.ll.err" &&
        grep -qF 'define internal i64 @h_slen(ptr readonly %arg0)' "$T/own_param_readonly.ll" &&
        grep -qF 'define internal ptr @h_cat(ptr readonly %arg0, ptr readonly %arg1)' "$T/own_param_readonly.ll" &&
        grep -qF 'define internal i64 @h_pass(ptr %arg0)' "$T/own_param_readonly.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: by-value readonly param metadata IR mismatch" >&2
    cat "$T/own_param_readonly.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_cow_snapshot.ty" >"$T/own_map_cow_snapshot.ll" 2>"$T/own_map_cow_snapshot.ll.err" &&
        grep -qF 'call void @ty_ll_map_retain(ptr' "$T/own_map_cow_snapshot.ll" &&
        grep -qF 'call i32 @ty_ll_map_shared(ptr' "$T/own_map_cow_snapshot.ll" &&
        grep -qF 'call %tycho_map @map_0_detach' "$T/own_map_cow_snapshot.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map CoW retain/detach IR mismatch" >&2
    cat "$T/own_map_cow_snapshot.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_exit_destroy.ty" >"$T/own_array_exit_destroy.ll" 2>"$T/own_array_exit_destroy.ll.err" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_array_exit_destroy.ll" &&
        [ "$(grep -c 'store %tycho_arr zeroinitializer, ptr %slot' "$T/own_array_exit_destroy.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array local cleanup IR mismatch" >&2
    cat "$T/own_array_exit_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_len_read.ty" >"$T/own_map_len_read.ll" 2>"$T/own_map_len_read.ll.err" &&
        ! sed -n '/define internal i64 @h_work/,/^}/p' "$T/own_map_len_read.ll" | grep -qF 'call %tycho_map @clone_' &&
        [ "$(grep -c 'call i64 @ty_ll_map_len(ptr' "$T/own_map_len_read.ll")" -ge "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map len read clone-avoidance IR mismatch" >&2
    cat "$T/own_map_len_read.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_recursive_array_map_destroy.ty" >"$T/own_recursive_array_map_destroy.ll" 2>"$T/own_recursive_array_map_destroy.ll.err" &&
        grep -qF 'define void @destroy_0(%S_0 %arg0)' "$T/own_recursive_array_map_destroy.ll" &&
        grep -qF 'call void @destroy_0(%S_0' "$T/own_recursive_array_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_recursive_array_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: recursive array map destruction IR mismatch" >&2
    cat "$T/own_recursive_array_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_composite_map_destroy.ty" >"$T/own_array_composite_map_destroy.ll" 2>"$T/own_array_composite_map_destroy.ll.err" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_array_composite_map_destroy.ll" &&
        grep -qF 'load %S_0' "$T/own_array_composite_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_array_composite_map_destroy.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_array_composite_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array composite map value destruction IR mismatch" >&2
    cat "$T/own_array_composite_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_array_map_destroy.ty" >"$T/own_array_map_destroy.ll" 2>"$T/own_array_map_destroy.ll.err" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_array_map_destroy.ll" &&
        grep -qF 'extractvalue %tycho_arr' "$T/own_array_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_array_map_destroy.ll" &&
        grep -qF 'call void @ty_ll_buf_release(ptr' "$T/own_array_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array map value destruction IR mismatch" >&2
    cat "$T/own_array_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_enum_map_destroy.ty" >"$T/own_enum_map_destroy.ll" 2>"$T/own_enum_map_destroy.ll.err" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_enum_map_destroy.ll" &&
        grep -qF 'icmp eq i32' "$T/own_enum_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_enum_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: enum payload map destruction IR mismatch" >&2
    cat "$T/own_enum_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_struct_map_destroy.ty" >"$T/own_struct_map_destroy.ll" 2>"$T/own_struct_map_destroy.ll.err" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_struct_map_destroy.ll" &&
        grep -qF 'extractvalue %S_0' "$T/own_struct_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_struct_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: struct map field destruction IR mismatch" >&2
    cat "$T/own_struct_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_fn_map_exit.ty" >"$T/own_fn_map_exit.ll" 2>"$T/own_fn_map_exit.ll.err" &&
        [ "$(grep -c 'call void @map_0_destroy(ptr' "$T/own_fn_map_exit.ll")" -ge "4" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: function-exit map cleanup IR mismatch" >&2
    cat "$T/own_fn_map_exit.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_nested_map_destroy.ty" >"$T/own_nested_map_destroy.ll" 2>"$T/own_nested_map_destroy.ll.err" &&
        grep -qF 'call void @map_0_destroy(ptr' "$T/own_nested_map_destroy.ll" &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_nested_map_destroy.ll" &&
        grep -qF 'call void @map_1_destroy(ptr' "$T/own_nested_map_destroy.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: nested map recursive destruction IR mismatch" >&2
    cat "$T/own_nested_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_loop_destroy.ty" >"$T/own_map_loop_destroy.ll" 2>"$T/own_map_loop_destroy.ll.err" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_map_loop_destroy.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_map_loop_destroy.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_map_loop_destroy.ll" &&
        [ "$(grep -c 'call ptr @map_0_slot(ptr' "$T/own_map_loop_destroy.ll")" -ge "2" ] &&
        [ "$(grep -c 'call i64 @map_0_get(%tycho_map' "$T/own_map_loop_destroy.ll")" -ge "1" ] &&
        grep -qF 'define void @map_0_destroy(ptr %d)' "$T/own_map_loop_destroy.ll" &&
        [ "$(grep -c 'call void @ty_ll_map_destroy(ptr' "$T/own_map_loop_destroy.ll")" = "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: loop-local map destruction IR mismatch" >&2
    cat "$T/own_map_loop_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_destroy.ty" >"$T/own_map_destroy.ll" 2>"$T/own_map_destroy.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_map_destroy(ptr' "$T/own_map_destroy.ll")" = "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map overwrite destructor IR mismatch" >&2
    cat "$T/own_map_destroy.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_ctor_move.ty" >"$T/own_ctor_move.ll" 2>"$T/own_ctor_move.ll.err" &&
        ! grep -q '@clone_' "$T/own_ctor_move.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: last-use constructor locals still cloned" >&2
    cat "$T/own_ctor_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_loop_move.ty" >"$T/own_loop_move.ll" 2>"$T/own_loop_move.ll.err" &&
        ! grep -q '@clone_' "$T/own_loop_move.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: loop-local last-use push/set still cloned" >&2
    cat "$T/own_loop_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_lastuse_move.ty" >"$T/own_lastuse_move.ll" 2>"$T/own_lastuse_move.ll.err" &&
        ! grep -q '@clone_' "$T/own_lastuse_move.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: last-use push/set local still cloned" >&2
    cat "$T/own_lastuse_move.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_inout_noalias.ty" >"$T/own_inout_noalias.ll" 2>"$T/own_inout_noalias.ll.err" &&
        grep -q 'ptr noalias nonnull %arg0, ptr noalias nonnull %arg1' "$T/own_inout_noalias.ll" &&
        grep -q 'ptr readonly %arg0, ptr nonnull %arg1' "$T/own_inout_noalias.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: inout noalias metadata mismatch" >&2
    cat "$T/own_inout_noalias.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_sink_lastuse.ty" >"$T/own_sink_lastuse.ll" 2>"$T/own_sink_lastuse.ll.err" &&
        ! grep -q '@clone_' "$T/own_sink_lastuse.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: last-use sink local still cloned" >&2
    cat "$T/own_sink_lastuse.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_heap_closure_fnreg.ty" >"$T/own_heap_closure_fnreg.ll" 2>"$T/own_heap_closure_fnreg.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_heap_closure_fnreg.ll")" = "3" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_pop_keep()' "$T/own_heap_closure_fnreg.ll")" = "3" ] &&
        ! grep -q 'call void @ty_ll_fnreg_pop()' "$T/own_heap_closure_fnreg.ll" &&
        grep -q 'define %tycho_map @esc_0' "$T/own_heap_closure_fnreg.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure heap-return copy-out IR missing" >&2
    cat "$T/own_heap_closure_fnreg.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_heap_fnreg.ty" >"$T/own_heap_fnreg.ll" 2>"$T/own_heap_fnreg.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_heap_fnreg.ll")" = "2" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_pop_keep()' "$T/own_heap_fnreg.ll")" = "2" ] &&
        ! grep -q 'call void @ty_ll_fnreg_pop()' "$T/own_heap_fnreg.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: heap-returning fnreg copy-out IR missing" >&2
    cat "$T/own_heap_fnreg.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_loop.ty" >"$T/own_closure_loop.ll" 2>"$T/own_closure_loop.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_reg_push()' "$T/own_closure_loop.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_reg_reset()' "$T/own_closure_loop.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_reg_pop()' "$T/own_closure_loop.ll")" = "1" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure-calling loop lacks scratch region" >&2
    cat "$T/own_closure_loop.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_block_scratch.ty" >"$T/own_block_scratch.ll" 2>"$T/own_block_scratch.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_reg_push()' "$T/own_block_scratch.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_reg_pop()' "$T/own_block_scratch.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_block_scratch.ll")" = "2" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_pop_keep()' "$T/own_block_scratch.ll")" = "2" ]; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: block scratch IR mismatch (outer heap write blocked?)" >&2
    cat "$T/own_block_scratch.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_closure_fnreg.ty" >"$T/own_closure_fnreg.ll" 2>"$T/own_closure_fnreg.ll.err" &&
        [ "$(grep -c 'call void @ty_ll_fnreg_push()' "$T/own_closure_fnreg.ll")" = "1" ] &&
        [ "$(grep -c 'call void @ty_ll_fnreg_pop()' "$T/own_closure_fnreg.ll")" = "1" ] &&
        grep -q 'define .*@h_make_adder' "$T/own_closure_fnreg.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure local fn missing function region" >&2
    cat "$T/own_closure_fnreg.ll.err" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_task_reclaim.ty" >"$T/own_task_reclaim.ll" 2>"$T/own_task_reclaim.ll.err" &&
        grep -q 'call void @ty_ll_task_start_reclaim(ptr' "$T/own_task_reclaim.ll" &&
        grep -q 'define internal ptr @ty_spawn_' "$T/own_task_reclaim.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: tame scalar spawn missing reclaim start" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_spawn.ty" >"$T/own_spawn.ll" 2>"$T/own_spawn.ll.err" &&
        grep -q 'call void @ty_ll_task_start(ptr' "$T/own_spawn.ll" &&
        ! grep -q 'call void @ty_ll_task_start_reclaim(ptr' "$T/own_spawn.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: string-returning spawn unexpectedly marked reclaim" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_acc_alias.ty" >"$T/own_acc_alias.ll" 2>"$T/own_acc_alias.ll.err" &&
        grep -q 'call void @ty_ll_str_append(ptr' "$T/own_acc_alias.ll" &&
        grep -q 'call ptr @ty_ll_str_clone(ptr' "$T/own_acc_alias.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: accumulator snapshot clone/append IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_outer_promo.ty" >"$T/own_outer_promo.ll" 2>"$T/own_outer_promo.ll.err" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_outer_promo.ll" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_outer_promo.ll" &&
        grep -qE 'call ptr @ty_ll_str_(clone|clone_or_ref)\(ptr' "$T/own_outer_promo.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: outer-write promotion escape/scratch IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_pure_call.ty" >"$T/own_pure_call.ll" 2>"$T/own_pure_call.ll.err" &&
        ! grep -q 'call void @ty_ll_reg_' "$T/own_pure_call.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: pure non-allocating call wrapped in scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_outer_scalar_field.ty" >"$T/own_outer_scalar_field.ll" 2>"$T/own_outer_scalar_field.ll.err" &&
        grep -q 'call void @ty_ll_reg_push()' "$T/own_outer_scalar_field.ll" &&
        grep -q 'call void @ty_ll_reg_reset()' "$T/own_outer_scalar_field.ll" &&
        grep -q 'call void @ty_ll_reg_pop()' "$T/own_outer_scalar_field.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: outer scalar field write did not keep loop scratch region" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_str_scope.ty" >"$T/own_str_scope.ll" 2>"$T/own_str_scope.ll.err" &&
        grep -q 'call void @ty_ll_scope_begin()' "$T/own_str_scope.ll" &&
        grep -q 'call void @ty_ll_scope_end()' "$T/own_str_scope.ll" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_str_scope.ll" &&
        grep -q 'call void @ty_ll_fnreg_pop_keep()' "$T/own_str_scope.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: heap-return scope copy-out IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_scope_chan.ty" >"$T/own_scope_chan.ll" 2>"$T/own_scope_chan.ll.err" &&
        ! grep -q 'call void @ty_ll_scope_begin()' "$T/own_scope_chan.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: channel function unexpectedly got a scope" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_chan_cell.ty" >"$T/own_chan_cell.ll" 2>"$T/own_chan_cell.ll.err" &&
        grep -q 'call ptr @ty_ll_chan_send_begin(ptr' "$T/own_chan_cell.ll" &&
        grep -q 'call void @ty_ll_chan_send_commit(ptr' "$T/own_chan_cell.ll" &&
        grep -q 'call ptr @ty_ll_chan_recv_claim(ptr' "$T/own_chan_cell.ll" &&
        grep -q 'call void @ty_ll_chan_cell_done(ptr' "$T/own_chan_cell.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: channel cell-arena IR missing claim/send/cell-done" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_map_push.ty" >"$T/own_map_push.ll" 2>"$T/own_map_push.ll.err" &&
        grep -qF 'call void @ty_ll_reg_push()' "$T/own_map_push.ll" &&
        grep -qF 'call void @ty_ll_reg_reset()' "$T/own_map_push.ll" &&
        grep -qF 'call void @ty_ll_reg_pop()' "$T/own_map_push.ll" &&
        grep -qF 'call void @ty_ll_esc_begin()' "$T/own_map_push.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: map-value push loop scratch/promotion IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_scope_view.ty" >"$T/own_scope_view.ll" 2>"$T/own_scope_view.ll.err" &&
        grep -q 'call void @ty_ll_fnreg_pop_keep()' "$T/own_scope_view.ll" &&
        grep -q '@ty_ll_arr_view' "$T/own_scope_view.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: array view return copy-out IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_scope_nested.ty" >"$T/own_scope_nested.ll" 2>"$T/own_scope_nested.ll.err" &&
        grep -q 'call void @ty_ll_esc_begin()' "$T/own_scope_nested.ll" &&
        grep -q 'call void @ty_ll_fnreg_pop_keep()' "$T/own_scope_nested.ll" &&
        grep -q 'call void @ty_ll_scope_begin()' "$T/own_scope_nested.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: nested array copy-out IR missing" >&2
    bad=1
fi
if "$TY" --emit-llvm "$T/own_callval_push.ty" >"$T/own_callval_push.ll" 2>"$T/own_callval_push.ll.err" &&
        ! grep -q 'call .*@clone_' "$T/own_callval_push.ll"; then
    pass=$((pass + 1))
else
    echo "FAIL llvm-own: closure-call push cloned its owned result" >&2
    bad=1
fi
if [ -f tests/fixtures/compiler_program_storage.src ] &&
        command -v clang >/dev/null 2>&1; then
    cp tests/fixtures/compiler_program_storage.src "$CS/probe.ty"
    if TYCHO_CORELIB="$PWD/corelib" "$TY" --backend=llvm "$CS/probe.ty" -o "$T/cs_probe_ll" >"$T/cs_ll.build" 2>&1 &&
            TYCHO_CORELIB="$PWD/corelib" "$TY" --backend=c "$CS/probe.ty" -o "$T/cs_probe_c" >"$T/cs_c.build" 2>&1 &&
            TYCHO_CORELIB="$PWD/corelib" "$T/cs_probe_ll" tests/inout_string.ty "$T/cs_ll.1.c" "$T/cs_ll.2.c" >"$T/cs_ll.out" 2>"$T/cs_ll.err" &&
            TYCHO_CORELIB="$PWD/corelib" "$T/cs_probe_c" tests/inout_string.ty "$T/cs_c.1.c" "$T/cs_c.2.c" >"$T/cs_c.out" 2>"$T/cs_c.err" &&
            cmp -s "$T/cs_ll.1.c" "$T/cs_ll.2.c" &&
            cmp -s "$T/cs_ll.1.c" "$T/cs_c.1.c" &&
            grep -qxF 'compiler storage: immutable Program' "$T/cs_ll.out"; then
        pass=$((pass + 1))
    else
        echo "FAIL llvm-own: compiler-storage LLVM probe differs from C reference" >&2
        tail -10 "$T/cs_ll.build" "$T/cs_c.build" "$T/cs_ll.err" "$T/cs_c.err" >&2 2>/dev/null || true
        bad=1
    fi
fi
[ "$bad" -eq 0 ] || exit 1
echo "llvm-own: $pass focused ownership differential/IR checks pass (C vs LLVM IR byte-identical)"
