#!/bin/sh
# Emitter hints: branch hints likely/unlikely and loop attributes unroll(N|never).
# Both compilers; emitted C is compiled with GCC and Clang under -Wall -Wextra -Werror.
set -eu
cd "$(dirname "$0")/.." || exit 2
T="${TMPDIR:-/tmp}/tycho-emitter-hints.$$"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/pos" "$T/plain" "$T/ids" "$T/probe"
fail() { echo "emitter-hints: FAILED -- $*" >&2; exit 1; }
WFLAGS='-Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function -Wno-misleading-indentation -Wno-unused-but-set-variable'

cat > "$T/pos/main.ty" <<'TY'
package main

fn bump(c: inout int, v: bool) -> bool:
    c += 1
    return v

fn compute_attr(xs: [int]) -> int:
    s := 0
    unroll(4) for i := 0; i < 8; i += 1:
        s += i
    unroll(never) for j := 0; j < 4; j += 1:
        s += j
    unroll(2) for k in 0..<3:
        s += k
    unroll(3) for v in xs:
        s += v
    unroll(5) for b in "hi":
        s += b
    unroll(8) for p in split("a,b,c", ","):
        s += len(p)
    n := 0
    unroll(6) for n < 4:
        n += 1
    s += n
    q := 0
    unroll(7) for:
        q += 1
        if q == 3:
            break
    s += q
    return s

fn compute_plain(xs: [int]) -> int:
    s := 0
    for i := 0; i < 8; i += 1:
        s += i
    for j := 0; j < 4; j += 1:
        s += j
    for k in 0..<3:
        s += k
    for v in xs:
        s += v
    for b in "hi":
        s += b
    for p in split("a,b,c", ","):
        s += len(p)
    n := 0
    for n < 4:
        n += 1
    s += n
    q := 0
    for:
        q += 1
        if q == 3:
            break
    s += q
    return s

fn main():
    c := 0
    a := likely(bump(&c, true))
    b := unlikely(bump(&c, false))
    println(str(c) + " " + str(a) + " " + str(b))
    d := 0
    if likely(d == 0) or bump(&d, true):
        println("short")
    println(str(d))
    e := 0
    if unlikely(e != 0) and bump(&e, true):
        println("no")
    println(str(e))
    println(str(compute_attr([1, 2, 3])) + " " + str(compute_plain([1, 2, 3])))
TY

cat > "$T/plain/main.ty" <<'TY'
package main
fn main():
    s := 0
    for i := 0; i < 4; i += 1:
        s += i
    xs := [1, 2]
    for x in xs:
        s += x
    println(str(s))
TY

cat > "$T/ids/main.ty" <<'TY'
package main
struct S:
    unroll: int
    likely: int
    unlikely: int
fn unroll(x: int):
    println(str(x))
fn main():
    unroll(3)
    u := 7
    unroll := u + 1
    likely := 2
    unlikely := 3
    s := S(unroll: unroll, likely: likely, unlikely: unlikely)
    println(str(s.unroll + s.likely + s.unlikely))
TY

for comp in tychoc tychoc1; do
    [ -x "./$comp" ] || fail "no ./$comp -- run 'make tychoc tychoc1' first"

    ./$comp "$T/pos/main.ty" --emit-c -o "$T/pos/$comp" >/dev/null
    c="$T/pos/$comp.c"

    grep -qE '__builtin_expect\(\(\(h_bump\(.*, 1\);' "$c" \
        || fail "$comp: missing __builtin_expect(..., 1) for likely"
    grep -qE '__builtin_expect\(\(\(h_bump\(.*, 0\);' "$c" \
        || fail "$comp: missing __builtin_expect(..., 0) for unlikely"
    for n in 2 3 4 5 6 7 8; do
        grep -qF "#pragma clang loop unroll_count($n)" "$c" \
            || fail "$comp: missing clang unroll_count($n)"
        grep -qF "#pragma GCC unroll $n" "$c" \
            || fail "$comp: missing GCC unroll $n"
    done
    grep -qF '#pragma clang loop unroll(disable)' "$c" \
        || fail "$comp: missing clang unroll(disable) for unroll(never)"
    grep -qF '#pragma GCC unroll 1' "$c" \
        || fail "$comp: missing GCC unroll 1 for unroll(never)"
    grep -qF '#elif defined(__GNUC__) && !defined(__clang__)' "$c" \
        || fail "$comp: loop pragmas are not guarded from the other compiler"

    for cc9 in "${CC:-cc}" clang; do
        command -v "$cc9" >/dev/null 2>&1 || continue
        $cc9 -O2 -fwrapv -std=c11 $WFLAGS -o "$T/direct-$comp-$cc9" "$c" -lm \
            || fail "$comp: emitted C failed $cc9 $WFLAGS"
        got=$("$T/direct-$comp-$cc9")
        [ "$got" = '2 true false
short
0
0
262 262' ] || fail "$comp/$cc9 direct output was '$got'"
        TYCHO_CFLAGS="$WFLAGS" ./$comp "$T/pos/main.ty" --backend=c --cc "$cc9" --fast -o "$T/run-$comp-$cc9" >/dev/null \
            || fail "$comp: driver build failed under $cc9 $WFLAGS"
        got=$("$T/run-$comp-$cc9")
        [ "$got" = '2 true false
short
0
0
262 262' ] || fail "$comp/$cc9 driver output was '$got'"
    done

    # Unannotated: a counted loop keeps the pre-existing automatic count-4 hint;
    # an unannotated foreach loop emits no loop pragma at all.
    ./$comp "$T/plain/main.ty" --emit-c -o "$T/plain/$comp" >/dev/null
    p="$T/plain/$comp.c"
    nclang=$(grep -c '#pragma clang loop' "$p" || true)
    ngcc=$(grep -c '#pragma GCC unroll' "$p" || true)
    [ "$nclang" -eq 1 ] || fail "$comp: unannotated output has $nclang clang loop pragmas (want 1 automatic hint)"
    [ "$ngcc" -eq 1 ] || fail "$comp: unannotated output has $ngcc GCC unroll pragmas (want 1 automatic hint)"
    grep -qF '#pragma clang loop unroll_count(4)' "$p" \
        || fail "$comp: unannotated counted loop lost the automatic count-4 hint"
    grep -qF '#pragma GCC unroll 4' "$p" \
        || fail "$comp: unannotated counted loop lost the automatic GCC hint"

    TYCHO_CFLAGS="$WFLAGS" ./$comp "$T/ids/main.ty" --backend=c --fast -o "$T/ids-$comp" >/dev/null \
        || fail "$comp: ordinary likely/unlikely/unroll names did not compile"
    got=$("$T/ids-$comp")
    [ "$got" = '3
13' ] || fail "$comp: ordinary likely/unlikely/unroll names changed behaviour: $got"

    check_diag() {
        mode="$1"; want="$2"; body="$3"
        printf '%s' "$body" > "$T/probe/main.ty"
        rc=0
        out=$(./$comp "$T/probe/main.ty" "$mode" 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: accepted malformed input: $want"
        echo "$out" | grep -qF -- "$want" || fail "$comp: expected '$want', got: $out"
    }
    check_diag --typecheck "argument type mismatch: argument 1 of 'likely' is int, expected bool" 'package main
fn main():
    x := likely(1)
    println(str(x))
'
    check_diag --typecheck "argument type mismatch: argument 1 of 'unlikely' is string, expected bool" 'package main
fn main():
    x := unlikely("x")
    println(str(x))
'
    check_diag --typecheck "'unlikely' takes 1 argument(s), got 0" 'package main
fn main():
    x := unlikely()
    println(str(x))
'
    check_diag --typecheck "'likely' takes 1 argument(s), got 2" 'package main
fn main():
    x := likely(true, false)
    println(str(x))
'
    check_diag --typecheck "'likely' is already defined" 'package main
fn likely(x: bool) -> bool:
    return x
fn main():
    println(str(likely(true)))
'
    check_diag --parse 'unroll(0) is out of range: the count is 1..64 or `never`' 'package main
fn main():
    unroll(0) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse 'unroll(65) is out of range: the count is 1..64 or `never`' 'package main
fn main():
    unroll(65) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse 'unroll(N) takes a literal count 1..64 or `never`' 'package main
fn main():
    unroll(4 + 1) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse 'unroll(...) takes a literal count 1..64 or `never`' 'package main
fn main():
    unroll(fast) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse 'unroll(...) takes a literal count 1..64 or `never`' 'package main
fn main():
    unroll(-2) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse '`unroll` may be written only once' 'package main
fn main():
    unroll(never) unroll(4) for i := 0; i < 3; i += 1:
        pass
'
    check_diag --parse '`unroll(...)` cannot be applied to a `parallel for` -- the parallel lowering splits the loop across workers' 'package main
fn main():
    unroll(4) parallel for i in 0..<3:
        pass
'
    check_diag --parse 'a loop attribute applies only to a `for` loop' 'package main
fn main():
    unroll(4) x := 1
'
    check_diag --parse 'a loop attribute applies only to a `for` loop' 'package main
fn main():
    unroll(4) pass
'
    # Boundary counts parse and compile: 1 and 64.
    printf '%s' 'package main
fn main():
    s := 0
    unroll(1) for i := 0; i < 3; i += 1:
        s += i
    unroll(64) for j := 0; j < 3; j += 1:
        s += j
    println(str(s))
' > "$T/probe/main.ty"
    ./$comp "$T/probe/main.ty" --parse >/dev/null || fail "$comp: unroll(1)/unroll(64) was rejected"
done

echo "emitter-hints: ok (likely/unlikely, unroll(N|never) pragmas, GCC+Clang -Wall -Wextra -Werror, unannotated parity, refusals)"
