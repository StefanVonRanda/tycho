#!/bin/sh
# Compile-time function evaluation and derive hooks (blood roadmap item 5).
#
# Covers: contextual `comptime` attribute on fn; bounded, deterministic pure
# evaluator over scalars/arrays/if/for/while/local bindings and comptime calls;
# top-level const initialisers (scalar and fixed-array) folded from comptime
# calls; derive(Table) on enum/struct generating ordinary functions; hard
# error/limit diagnostics; --emit-c inspection; parity (normalised C and run
# output) against hand-written equivalents; determinism.
set -eu
cd "$(dirname "$0")/.." || exit 2
T="${TMPDIR:-/tmp}/tycho-comptime.$$"
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "comptime: FAILED -- $*" >&2; exit 1; }
WFLAGS='-Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function -Wno-unused-const-variable -Wno-misleading-indentation -Wno-unused-but-set-variable'

normc() { grep -v '^#line ' "$1" > "$2"; }

mk() { d="$T/$1"; mkdir -p "$d"; cat > "$d/main.ty"; echo "$d"; }

for comp in tychoc tychoc1; do
    [ -x "./$comp" ] || fail "no ./$comp -- run 'make tychoc tychoc1' first"

    # [1] Evaluator: values, loops, recursion, arrays, strings, logic, consts.
    d=$(mk eval-$comp <<'TY'
package main

comptime fn fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

comptime fn sum_loop(n: int) -> int:
    s := 0
    for i in 0..<n:
        s += i
    return s

comptime fn while_sum(n: int) -> int:
    i := 0
    s := 0
    for i < n:
        s += i
        i += 1
    return s

comptime fn str_build() -> string:
    s := ""
    for i := 0; i < 4; i += 1:
        s = s + str(i)
    return s

comptime fn arr_use() -> int:
    xs := [3, 4, 5]
    s := 0
    for v in xs:
        s += v
    return s + len(xs) * 10 + xs[1]

comptime fn boom() -> int:
    x := 0
    return 1 / x

comptime fn logic() -> int:
    if false and (boom() == 0):
        return 1
    if true or (boom() == 0):
        return 2
    return 0

comptime fn odd(n: int) -> bool:
    if n <= 0:
        return false
    return even(n - 1)

comptime fn even(n: int) -> bool:
    if n <= 0:
        return true
    return odd(n - 1)

comptime fn count_loop() -> int:
    s := 0
    for i := 0; i < 10; i += 1:
        if i % 2 == 0:
            continue
        if i > 7:
            break
        s += i
    return s

comptime fn chk() -> bool:
    return 'a' == 'a' and not (1 > 2)

comptime fn fcalc() -> float:
    return (1.5 + 2.0) * 2.0

const A = fib(10)
const B = sum_loop(6)
const W = while_sum(5)
const C = str_build()
const D = arr_use()
const E = logic()
const F = even(10)
const G = count_loop()
const H = chk()
const FL = fcalc() == 7.0
const RUN = len("hello")
const TBL: [4]int = [sum_loop(1), sum_loop(2), sum_loop(3), sum_loop(4)]
comptime fn uses_consts() -> int:
    return A + B + W
const TOTAL = uses_consts()

fn main():
    println(str(A) + " " + str(B) + " " + str(W) + " " + C + " " + str(D) + " " + str(E) + " " + str(F) + " " + str(G) + " " + str(H) + " " + str(FL) + " " + str(RUN) + " " + str(TOTAL))
    println(str(TBL[0]) + "," + str(TBL[1]) + "," + str(TBL[2]) + "," + str(TBL[3]))
TY
)
    ./$comp "$d/main.ty" -o "$d/bin" --fast >/dev/null || fail "$comp: eval fixture did not build"
    got=$("$d/bin")
    want='55 15 10 0123 46 2 true 16 true true 5 80
0,1,3,6'
    [ "$got" = "$want" ] || fail "$comp: eval output was '$got', want '$want'"

    # [2] Determinism: two --emit-c runs are byte-identical.
    ./$comp "$d/main.ty" --emit-c -o "$d/e1" >/dev/null
    ./$comp "$d/main.ty" --emit-c -o "$d/e2" >/dev/null
    cmp -s "$d/e1.c" "$d/e2.c" || fail "$comp: --emit-c is not deterministic for comptime"

    # [3] Const evaluation parity: comptime-folded consts emit the same C as
    # hand-written literals (normalised only for source #line metadata).
    a=$(mk cpar-a-$comp <<'TY'
package main

comptime fn fact(n: int) -> int:
    r := 1
    for i := 1; i <= n; i += 1:
        r *= i
    return r

const ANSWER = fact(5)
const TBL: [3]int = [fact(1), fact(2), fact(3)]

fn main():
    println(str(ANSWER) + " " + str(TBL[0] + TBL[1] + TBL[2]))
TY
)
    b=$(mk cpar-b-$comp <<'TY'
package main

const ANSWER = 120
const TBL: [3]int = [1, 2, 6]

fn main():
    println(str(ANSWER) + " " + str(TBL[0] + TBL[1] + TBL[2]))
TY
)
    ./$comp "$a/main.ty" --emit-c -o "$a/main" >/dev/null
    ./$comp "$b/main.ty" --emit-c -o "$b/main" >/dev/null
    normc "$a/main.c" "$a/n.c"; normc "$b/main.c" "$b/n.c"
    cmp -s "$a/n.c" "$b/n.c" || fail "$comp: folded const C differs from hand-written literal C"
    grep -q '120LL' "$a/main.c" || fail "$comp: folded const 120 not visible in --emit-c"
    ./$comp "$a/main.ty" -o "$a/bin" --fast >/dev/null && ./$comp "$b/main.ty" -o "$b/bin" --fast >/dev/null
    [ "$("$a/bin")" = "$("$b/bin")" ] || fail "$comp: folded const runtime differs from literal"
    [ "$("$a/bin")" = "120 9" ] || fail "$comp: folded const runtime output wrong: $("$a/bin")"

    # [4] derive(Table) on enum: generated code and behaviour match the
    # hand-written elif table byte-for-byte after #line normalisation.
    da=$(mk der-enum-a-$comp <<'TY'
package main

derive(Table) enum Command:
    Open
    Save
    Quit

fn main():
    println(Command_table_name(1) + " " + str(Command_table_len()) + " " + Command_table_name(9))
TY
)
    db=$(mk der-enum-b-$comp <<'TY'
package main

enum Command:
    Open
    Save
    Quit

fn Command_table_len() -> int:
    return 3

fn Command_table_name(i: int) -> string:
    if i == 0:
        return "Open"
    elif i == 1:
        return "Save"
    elif i == 2:
        return "Quit"
    return ""

fn main():
    println(Command_table_name(1) + " " + str(Command_table_len()) + " " + Command_table_name(9))
TY
)
    ./$comp "$da/main.ty" --emit-c -o "$da/main" >/dev/null
    ./$comp "$db/main.ty" --emit-c -o "$db/main" >/dev/null
    normc "$da/main.c" "$da/n.c"; normc "$db/main.c" "$db/n.c"
    cmp -s "$da/n.c" "$db/n.c" || fail "$comp: derive(Table) enum C differs from hand-written table"
    grep -q 'h_Command_table_len' "$da/main.c" || fail "$comp: generated table_len missing from --emit-c"
    grep -q 'h_Command_table_name' "$da/main.c" || fail "$comp: generated table_name missing from --emit-c"
    grep -q 'h_Command_table_name' "$da/main.c" || fail "$comp: generated table not inspectable"
    ./$comp "$da/main.ty" -o "$da/bin" --fast >/dev/null
    [ "$("$da/bin")" = "Save 3 " ] || fail "$comp: derive enum runtime was '$("$da/bin")'"

    # [5] derive(Table) on a struct: field-name table parity.
    sa=$(mk der-struct-a-$comp <<'TY'
package main

derive(Table) struct Point:
    x: int
    y: int

fn main():
    println(str(Point_table_len()) + ":" + Point_table_name(0) + "," + Point_table_name(1))
TY
)
    sb=$(mk der-struct-b-$comp <<'TY'
package main

struct Point:
    x: int
    y: int

fn Point_table_len() -> int:
    return 2

fn Point_table_name(i: int) -> string:
    if i == 0:
        return "x"
    elif i == 1:
        return "y"
    return ""

fn main():
    println(str(Point_table_len()) + ":" + Point_table_name(0) + "," + Point_table_name(1))
TY
)
    ./$comp "$sa/main.ty" --emit-c -o "$sa/main" >/dev/null
    ./$comp "$sb/main.ty" --emit-c -o "$sb/main" >/dev/null
    normc "$sa/main.c" "$sa/n.c"; normc "$sb/main.c" "$sb/n.c"
    cmp -s "$sa/n.c" "$sb/n.c" || fail "$comp: derive(Table) struct C differs from hand-written table"
    ./$comp "$sa/main.ty" -o "$sa/bin" --fast >/dev/null
    [ "$("$sa/bin")" = "2:x,y" ] || fail "$comp: derive struct runtime was '$("$sa/bin")'"

    # [5b] derive(SoA) on a struct: companion NameSoa layout and push/len/get/
    # set helpers match the hand-written SoA struct/functions.
    soa_a=$(mk der-soa-a-$comp <<'TY'
package main

derive(SoA) struct Point:
    x: int
    y: int

fn main():
    s := PointSoa([]int, []int)
    PointSoa_push(&s, Point(1, 2))
    PointSoa_push(&s, Point(3, 4))
    PointSoa_set(&s, 0, Point(9, 8))
    println(str(PointSoa_len(s)) + ":" + str(PointSoa_get(s, 1).x) + "," + str(s.y[0]))
TY
)
    soa_b=$(mk der-soa-b-$comp <<'TY'
package main

struct Point:
    x: int
    y: int

struct PointSoa:
    x: [int]
    y: [int]

fn PointSoa_push(s: inout PointSoa, v: Point):
    push(s.x, v.x)
    push(s.y, v.y)

fn PointSoa_len(s: PointSoa) -> int:
    return len(s.x)

fn PointSoa_get(s: PointSoa, i: int) -> Point:
    return Point(s.x[i], s.y[i])

fn PointSoa_set(s: inout PointSoa, i: int, v: Point):
    s.x[i] = v.x
    s.y[i] = v.y

fn main():
    s := PointSoa([]int, []int)
    PointSoa_push(&s, Point(1, 2))
    PointSoa_push(&s, Point(3, 4))
    PointSoa_set(&s, 0, Point(9, 8))
    println(str(PointSoa_len(s)) + ":" + str(PointSoa_get(s, 1).x) + "," + str(s.y[0]))
TY
)
    ./$comp "$soa_a/main.ty" --emit-c -o "$soa_a/main" >/dev/null
    ./$comp "$soa_b/main.ty" --emit-c -o "$soa_b/main" >/dev/null
    normc "$soa_a/main.c" "$soa_a/n.c"; normc "$soa_b/main.c" "$soa_b/n.c"
    cmp -s "$soa_a/n.c" "$soa_b/n.c" || fail "$comp: derive(SoA) C differs from hand-written SoA layout"
    grep -q 'h_PointSoa_push' "$soa_a/main.c" || fail "$comp: generated SoA push missing from --emit-c"
    ./$comp "$soa_a/main.ty" -o "$soa_a/bin" --fast >/dev/null
    [ "$("$soa_a/bin")" = "2:3,8" ] || fail "$comp: derive(SoA) runtime was '$("$soa_a/bin")'"
    ./$comp --backend=llvm "$soa_a/main.ty" -o "$soa_a/ll" >/dev/null
    [ "$("$soa_a/ll")" = "2:3,8" ] || fail "$comp: derive(SoA) LLVM runtime was '$("$soa_a/ll")'"

    # Emitted C must compile clean under -Wall -Wextra -Werror.
    ${CC:-cc} -O2 -fwrapv -std=c11 $WFLAGS -o "$da/direct" "$da/main.c" -lm \
        || fail "$comp: emitted derive C failed strict C compile"

    # [6] Diagnostics and hard limits fail closed.
    chk_fail() {
        what="$1"; needle="$2"; mode="$3"
        pd="$T/bad-$comp-$(echo "$what" | tr ' /' '__')"
        mkdir -p "$pd"
        cat > "$pd/main.ty"
        rc=0
        out=$(./$comp "$pd/main.ty" "$mode" 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: accepted $what"
        echo "$out" | grep -qF -- "$needle" || fail "$comp: $what expected '$needle', got: $out"
    }
    chk_fail "duplicate comptime attr" '`comptime` may be written only once' --parse <<'TY'
package main
comptime comptime fn f() -> int:
    return 1
fn main():
    println(str(f()))
TY
    chk_fail "comptime on struct" 'function attributes apply only to a `fn` declaration' --parse <<'TY'
package main
comptime struct S:
    x: int
fn main():
    pass
TY
    chk_fail "comptime on extern" 'a function attribute cannot be applied to an `extern fn`' --parse <<'TY'
package main
comptime extern fn c_f()
fn main():
    pass
TY
    chk_fail "qualified call rejected" "qualified call 'io.write' is not allowed in comptime code" --parse <<'TY'
package main
comptime fn bad() -> int:
    io.write("x")
    return 1
const X = bad()
fn main():
    println(str(X))
TY
    chk_fail "non-comptime callee rejected" 'which is not a `comptime fn`' --parse <<'TY'
package main
fn helper(x: int) -> int:
    return x + 1
comptime fn bad(x: int) -> int:
    return helper(x)
const X = bad(1)
fn main():
    println(str(X))
TY
    chk_fail "unknown callee rejected" "call to unknown function 'nope' in comptime code" --parse <<'TY'
package main
comptime fn bad() -> int:
    return nope()
const X = bad()
fn main():
    println(str(X))
TY
    chk_fail "unsupported field access" "field access is not supported in comptime code" --parse <<'TY'
package main
struct S:
    x: int
comptime fn bad(s: S) -> int:
    return s.x
const X = bad(S(1))
fn main():
    println(str(X))
TY
    chk_fail "unsupported address-of" "address-of is not supported in comptime code" --parse <<'TY'
package main
comptime fn bad(x: int) -> int:
    p := &x
    return 1
const X = bad(1)
fn main():
    println(str(X))
TY
    chk_fail "unsupported map literal" "map literal is not supported in comptime code" --parse <<'TY'
package main
comptime fn bad() -> int:
    m := ["a": 1]
    return 1
const X = bad()
fn main():
    println(str(X))
TY
    chk_fail "unsupported lambda" "lambda is not supported in comptime code" --parse <<'TY'
package main
comptime fn bad() -> int:
    f := fn(x: int) -> int: x + 1
    return f(1)
const X = bad()
fn main():
    println(str(X))
TY
    chk_fail "inout comptime param" "must be a plain by-value parameter" --parse <<'TY'
package main
comptime fn bad(x: inout int) -> int:
    return x
fn main():
    v := 1
    println(str(bad(&v)))
TY
    chk_fail "non-comptime const call unchanged" 'a `const` must be a single scalar literal' --parse <<'TY'
package main
fn seed() -> int:
    return 7
const X = seed()
fn main():
    println(str(X))
TY
    chk_fail "const eval division by zero" "division by zero in comptime expression" --parse <<'TY'
package main
comptime fn dz(x: int) -> int:
    return 10 / x
const X = dz(0)
fn main():
    println(str(X))
TY
    chk_fail "const eval index out of bounds" "out of bounds (len 2) in comptime expression" --parse <<'TY'
package main
comptime fn ix() -> int:
    xs := [1, 2]
    return xs[2]
const X = ix()
fn main():
    println(str(X))
TY
    chk_fail "const eval unknown name" "unknown name 'nope' in comptime evaluation" --parse <<'TY'
package main
comptime fn bad() -> int:
    return nope
const X = bad()
fn main():
    println(str(X))
TY
    chk_fail "const eval arity" "'fib' takes 1 argument(s), got 0" --parse <<'TY'
package main
comptime fn fib(n: int) -> int:
    return n
const X = fib()
fn main():
    println(str(X))
TY
    chk_fail "step limit" "step limit exceeded (200000 steps)" --parse <<'TY'
package main
comptime fn spin() -> int:
    x := 0
    for:
        x += 1
    return x
const X = spin()
fn main():
    println(str(X))
TY
    chk_fail "recursion depth limit" "recursion depth limit exceeded (32 calls)" --parse <<'TY'
package main
comptime fn rec(n: int) -> int:
    if n <= 0:
        return 0
    return rec(n - 1)
const X = rec(100)
fn main():
    println(str(X))
TY
    chk_fail "allocation limit" "allocation limit exceeded (8192 allocations)" --parse <<'TY'
package main
comptime fn many() -> int:
    s := 0
    for i := 0; i < 9000; i += 1:
        xs := [i, i + 1]
        s += xs[0]
    return s
const X = many()
fn main():
    println(str(X))
TY
    chk_fail "string memory limit" "string memory limit exceeded (65536 bytes)" --parse <<'TY'
package main
comptime fn grow() -> string:
    s := ""
    for i := 0; i < 2000; i += 1:
        s = s + "abcdef"
    return s
const X = grow()
fn main():
    println(X)
TY
    chk_fail "unknown derive hook" "unknown derive hook 'Codec' -- the supported hooks are derive(Table) and derive(SoA)" --parse <<'TY'
package main
derive(Codec) enum E:
    A
fn main():
    pass
TY
    chk_fail "derive on non-declaration" 'derive(Table) applies to an `enum` or `struct` declaration' --parse <<'TY'
package main
derive(Table) fn f():
    pass
fn main():
    pass
TY
    chk_fail "derive on generic enum" "derive(Table) is not supported on a generic enum" --parse <<'TY'
package main
derive(Table) enum E($T):
    A
fn main():
    pass
TY
    chk_fail "derive(SoA) on enum" "derive(SoA) applies to a \`struct\` declaration" --parse <<'TY'
package main
derive(SoA) enum E:
    A
fn main():
    pass
TY
done

echo "comptime: ok (evaluator subset+limits, deterministic --emit-c, const/derive parity vs hand-written, strict C compile, refusals)"
