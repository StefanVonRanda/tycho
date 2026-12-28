#!/bin/sh
# Explicit overflow(wrap) policy and function invocation budgets:
# budget(max_steps=N, max_heap_allocs=M, max_buffer_copies=K).
# Both compilers; emitted C compiled with GCC and Clang under -Wall -Wextra -Werror.
set -eu
cd "$(dirname "$0")/.." || exit 2
T="${TMPDIR:-/tmp}/tycho-budget.$$"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/ok" "$T/bad" "$T/ids" "$T/par" "$T/parse" "$T/type" "$T/cache"
export TYCHO_CORELIB="$PWD/corelib"
fail() { echo "budget: FAILED -- $*" >&2; exit 1; }
WFLAGS='-Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function -Wno-misleading-indentation -Wno-unused-but-set-variable'

cat > "$T/ok/main.ty" <<'TY'
package main

overflow(wrap) fn wrap_add(a: int, b: int) -> int:
    return a + b

budget(max_steps=6) fn steps_ok(n: int) -> int:
    s := 0
    for i := 0; i < n; i += 1:
        s += i
    return s

budget(max_steps=4) fn rec_ok(n: int) -> int:
    if n <= 0:
        return 0
    return 1 + rec_ok(n - 1)

budget(max_buffer_copies=5, max_steps=6) fn reversed_order(n: int) -> int:
    s := 0
    for i := 0; i < n; i += 1:
        s += i
    return s

budget(max_steps=3, max_heap_allocs=100, max_buffer_copies=10) fn inner(n: int) -> int:
    s := 0
    for i := 0; i < n; i += 1:
        s += i
    return s

budget(max_steps=4, max_heap_allocs=100, max_buffer_copies=10) fn outer() -> int:
    return inner(1)

budget(max_steps=3) fn gloop(xs: [$T]) -> int:
    n := 0
    for i := 0; i < len(xs); i += 1:
        n += 1
    return n

budget(max_steps=2) fn gid(x: $T) -> $T:
    return x

budget(max_heap_allocs=100) fn rebuild(xs: [int], v: int) -> [int]:
    ys := [v, v + 1]
    return ys

budget(max_heap_allocs=2) fn early(c: bool) -> int:
    if c:
        return 1
    return 2

budget(max_steps=4) fn early_nested() -> int:
    for i := 0; i < 3; i += 1:
        if i == 1:
            return i
    return 0

fn churn(n: int) -> int:
    a := [1, 2, 3]
    b := [4, 5, 6]
    c := [7, 8, 9]
    return len(a) + len(b) + len(c) + n - 1

budget(max_heap_allocs=1) fn one_alloc(n: int) -> int:
    s := "a"
    for i := 0; i < n; i += 1:
        s = s + "x"
    return len(s)

fn main():
    t := [1, 2]
    t = rebuild(t, 5)
    println(str(wrap_add(2, 3)) + " " + str(steps_ok(5)) + " " + str(rec_ok(3)) + " " +
            str(reversed_order(5)) + " " + str(outer()) + " " + str(gloop([1, 2])) + " " +
            gid("ok") + " " + str(gid(7)) + " " + str(early(true)) + " " + str(early_nested()) +
            " " + str(churn(1)) + " " + str(one_alloc(3)) + " " + str(one_alloc(3)) +
            " " + str(len(t)) + " " + str(t[0]))
TY

cat > "$T/bad/main.ty" <<'TY'
package main

budget(max_steps=5) fn steps_fail(n: int) -> int:
    s := 0
    for i := 0; i < n; i += 1:
        s += i
    return s

budget(max_heap_allocs=2) fn alloc_fail() -> int:
    a := [1, 2, 3]
    b := [4, 5, 6]
    c := [7, 8, 9]
    return len(a) + len(b) + len(c)

budget(max_buffer_copies=1) fn copy_fail() -> int:
    a := [1, 2, 3]
    b := a
    push(b, 9)
    d := [4, 5]
    e := d
    push(e, 8)
    return len(a) + len(b) + len(d) + len(e)

budget(max_steps=3) fn rec_fail(n: int) -> int:
    if n <= 0:
        return 0
    return 1 + rec_fail(n - 1)

budget(max_steps=2) fn outer_fail() -> int:
    return inner_ok(1)

budget(max_steps=3) fn inner_ok(n: int) -> int:
    s := 0
    for i := 0; i < n; i += 1:
        s += i
    return s

fn churn(n: int) -> int:
    a := [1, 2, 3]
    b := [4, 5, 6]
    c := [7, 8, 9]
    return len(a) + len(b) + len(c) + n - 1

budget(max_heap_allocs=2) fn callee_alloc_fail() -> int:
    return churn(1)

budget(max_steps=3) fn gloop_fail(xs: [$T]) -> int:
    n := 0
    for i := 0; i < len(xs); i += 1:
        n += 1
    return n

fn main():
    arg := args()
    if len(arg) > 1 and arg[1] == "steps":
        println(str(steps_fail(5)))
    elif len(arg) > 1 and arg[1] == "alloc":
        println(str(alloc_fail()))
    elif len(arg) > 1 and arg[1] == "copy":
        println(str(copy_fail()))
    elif len(arg) > 1 and arg[1] == "rec":
        println(str(rec_fail(3)))
    elif len(arg) > 1 and arg[1] == "nest":
        println(str(outer_fail()))
    elif len(arg) > 1 and arg[1] == "callee":
        println(str(callee_alloc_fail()))
    elif len(arg) > 1 and arg[1] == "generic":
        println(str(gloop_fail([1, 2, 3])))
    else:
        println("ok")
TY

cat > "$T/ids/main.ty" <<'TY'
package main

struct S:
    overflow: int
    budget: int

fn overflow(x: int) -> int:
    return x + 1

fn budget(x: int) -> int:
    return x + 2

fn use_locals() -> int:
    overflow := 10
    budget := 20
    s := S(overflow: overflow, budget: budget)
    return s.overflow + s.budget

fn use_calls() -> int:
    return overflow(3) + budget(4)

fn main():
    println(str(use_locals() + use_calls()))
TY

cat > "$T/par/main.ty" <<'TY'
package main

fn plain(x: int) -> int:
    s := 0
    for i := 0; i < x; i += 1:
        s += i
    return s

fn main():
    println(str(plain(4)))
TY

want_ok='5 10 3 10 0 2 ok 7 1 1 9 4 4 2 5'
want_par='6'

for comp in tychoc tychoc1; do
    [ -x "./$comp" ] || fail "no ./$comp -- run 'make tychoc tychoc1' first"

    ./$comp "$T/ok/main.ty" --emit-c -o "$T/ok/$comp" >/dev/null
    c="$T/ok/$comp.c"

    grep -qF '__attribute__((cleanup(tycho_budget_leave)))' "$c" \
        || fail "$comp: missing cleanup budget frame"
    grep -qF 'tycho_budget_enter(&_tycho_budget, "steps_ok",' "$c" \
        || fail "$comp: missing steps_ok budget enter"
    python3 - "$c" <<'PY' || exit 1
import re, sys
src = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"static [^{]*\b" + re.escape(name) + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, "missing body " + name
    return m.group(1)
b = body("h_steps_ok")
assert "tycho_budget_step();" in b, b
assert b.count("tycho_budget_step();") == 2, b
bo = body("h_wrap_add")
assert "tycho_budget" not in bo and "_tycho_budget" not in bo, bo
assert "tycho_budget_enter" not in body("h_churn"), body("h_churn")
for nm in ("h_gloop__int", "h_gid__int__int", "h_gid__string__string",
           "h_rebuild__own0", "h_outer", "h_inner"):
    bd = body(nm)
    assert "tycho_budget_enter(&_tycho_budget," in bd, (nm, bd)
assert re.search(r'tycho_budget_enter\(&_tycho_budget, "reversed_order", [^;]*, 6, 0, 5\);', body("h_reversed_order"))
assert re.search(r'tycho_budget_enter\(&_tycho_budget, "gloop__int", [^;]*, 3, 0, 0\);', body("h_gloop__int"))
assert re.search(r'tycho_budget_enter\(&_tycho_budget, "gid__int__int", [^;]*, 2, 0, 0\);', body("h_gid__int__int"))
assert re.search(r'tycho_budget_enter\(&_tycho_budget, "reversed_order"', src)
PY
    [ $? -eq 0 ] || fail "$comp: emitted C budget shape check failed"

    for cc9 in "${CC:-cc}" clang; do
        command -v "$cc9" >/dev/null 2>&1 || continue
        $cc9 -O2 -fwrapv -std=c11 $WFLAGS -o "$T/ok/direct-$comp-$cc9" "$c" -lm \
            || fail "$comp: emitted C failed $cc9 $WFLAGS"
        got=$("$T/ok/direct-$comp-$cc9")
        [ "$got" = "$want_ok" ] || fail "$comp/$cc9 direct got '$got' want '$want_ok'"
        TYCHO_CFLAGS="$WFLAGS" ./$comp "$T/ok/main.ty" --backend=c --cc "$cc9" --fast -o "$T/ok/run-$comp-$cc9" >/dev/null \
            || fail "$comp: driver build failed under $cc9 $WFLAGS"
        got=$("$T/ok/run-$comp-$cc9")
        [ "$got" = "$want_ok" ] || fail "$comp/$cc9 driver got '$got' want '$want_ok'"
    done

    # Contextual identifiers stay ordinary names outside the attribute position.
    ./$comp "$T/ids/main.ty" --backend=c --fast -o "$T/ids/$comp" >/dev/null \
        || fail "$comp: ordinary overflow/budget names did not compile"
    [ "$("$T/ids/$comp")" = "40" ] || fail "$comp: contextual overflow/budget names changed behaviour"

    # Unannotated function C is unchanged by a budget-annotated sibling.
    ./$comp "$T/par/main.ty" --emit-c -o "$T/par/a-$comp" >/dev/null
    cat > "$T/par/main.ty" <<'TY'
package main

fn plain(x: int) -> int:
    s := 0
    for i := 0; i < x; i += 1:
        s += i
    return s

fn main():
    println(str(plain(4)) + " " + str(limited()))
TY
    cat >> "$T/par/main.ty" <<'TY'
budget(max_steps=2) fn limited() -> int:
    return 3
TY
    ./$comp "$T/par/main.ty" --emit-c -o "$T/par/b-$comp" >/dev/null
    ./$comp "$T/par/main.ty" --backend=c --fast -o "$T/par/bin-$comp" >/dev/null
    [ "$("$T/par/bin-$comp")" = "6 3" ] || fail "$comp: parity fixture output changed"
    python3 - "$T/par/a-$comp.c" "$T/par/b-$comp.c" <<'PY' || exit 1
import re, sys
def body(path, name):
    src = open(path).read()
    m = re.search(r"static [^{]*\b" + re.escape(name) + r"\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
    assert m, (path, name)
    return m.group(1)
a = body(sys.argv[1], "h_plain")
b = body(sys.argv[2], "h_plain")
assert a == b, "unannotated h_plain emitted C changed:\n" + a + "\n---\n" + b
assert "tycho_budget" not in b
assert "tycho_budget_enter" in body(sys.argv[2], "h_limited")
PY
    [ $? -eq 0 ] || fail "$comp: unannotated emission parity failed"
    # restore parity source for the next compiler
    cat > "$T/par/main.ty" <<'TY'
package main

fn plain(x: int) -> int:
    s := 0
    for i := 0; i < x; i += 1:
        s += i
    return s

fn main():
    println(str(plain(4)))
TY

    # Runtime abort modes, deterministic messages and exit status.
    ./$comp "$T/bad/main.ty" --backend=c --fast -o "$T/bad/bin-$comp" >/dev/null
    [ "$("$T/bad/bin-$comp")" = "ok" ] || fail "$comp: bad fixture baseline output changed"
    check_abort() {
        mode="$1"; pat="$2"
        rc=0
        "$T/bad/bin-$comp" "$mode" >"$T/bad/o1" 2>"$T/bad/e1" || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: $mode did not abort"
        grep -qF "tycho: budget exceeded at " "$T/bad/e1" \
            || { cat "$T/bad/e1"; fail "$comp: $mode missing budget header"; }
        grep -qF "main.ty:" "$T/bad/e1" \
            || { cat "$T/bad/e1"; fail "$comp: $mode missing source location"; }
        grep -qF "$pat" "$T/bad/e1" \
            || { cat "$T/bad/e1"; fail "$comp: $mode missing '$pat'"; }
        rc2=0
        "$T/bad/bin-$comp" "$mode" >/dev/null 2>"$T/bad/e2" || rc2=$?
        [ "$rc2" -ne 0 ] || fail "$comp: $mode second run succeeded"
        cmp -s "$T/bad/e1" "$T/bad/e2" || fail "$comp: $mode abort message not deterministic"
    }
    check_abort steps "function 'steps_fail' exceeded max_steps limit 5"
    check_abort alloc "function 'alloc_fail' exceeded max_heap_allocs limit 2"
    check_abort copy "function 'copy_fail' exceeded max_buffer_copies limit 1"
    check_abort rec "function 'rec_fail' exceeded max_steps limit 3"
    check_abort nest "function 'outer_fail' exceeded max_steps limit 2"
    check_abort callee "function 'callee_alloc_fail' exceeded max_heap_allocs limit 2"
    check_abort generic "function 'gloop_fail__int' exceeded max_steps limit 3"

    # Parser refusals.
    n=0
    check_parse() {
        want="$1"; shift
        printf '%s' "$*" > "$T/parse/main.ty"
        rc=0
        out=$(./$comp "$T/parse/main.ty" --parse 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: accepted malformed input: $want"
        echo "$out" | grep -qF -- "$want" || fail "$comp: expected '$want', got: $out"
        n=$((n + 1))
    }
    check_parse '`overflow` needs a policy: overflow(wrap)' 'overflow fn f():
    pass
'
    check_parse "overflow(...) takes 'wrap'" 'overflow(grow) fn f():
    pass
'
    check_parse '`overflow` may be written only once' 'overflow(wrap) overflow(wrap) fn f():
    pass
'
    check_parse '`budget` needs limits: budget(max_steps=N, max_heap_allocs=N, max_buffer_copies=N)' 'budget fn f():
    pass
'
    check_parse '`budget(...)` needs at least one limit' 'budget() fn f():
    pass
'
    check_parse "unknown budget option 'max_other' (expected max_steps, max_heap_allocs, max_buffer_copies)" 'budget(max_other=1) fn f():
    pass
'
    check_parse "duplicate budget option 'max_steps'" 'budget(max_steps=1, max_steps=2) fn f():
    pass
'
    check_parse "budget option 'max_steps' needs a positive integer literal" 'budget(max_steps=0) fn f():
    pass
'
    check_parse "budget option 'max_steps' needs a positive integer literal" 'budget(max_steps=-1) fn f():
    pass
'
    check_parse "budget option 'max_steps' needs a positive integer literal" 'budget(max_steps=n) fn f():
    pass
'
    check_parse '`budget` may be written only once' 'budget(max_steps=1) budget(max_steps=2) fn f():
    pass
'
    check_parse '`budget` cannot be applied to a `comptime fn`' 'budget(max_steps=2) comptime fn f():
    pass
'
    check_parse 'a function attribute cannot be applied to an `extern fn`' 'overflow(wrap) extern fn c_f()
'
    check_parse 'a function attribute cannot be applied to an `extern fn`' 'budget(max_steps=1) extern fn c_f()
'
    check_parse 'function attributes apply only to a `fn` declaration' 'overflow(wrap) struct S:
    x: int
'
    check_parse 'function attributes apply only to a `fn` declaration' 'budget(max_steps=1) struct S:
    x: int
'

    check_type() {
        want="$1"; shift
        printf '%s' "$*" > "$T/type/main.ty"
        rc=0
        out=$(./$comp "$T/type/main.ty" --typecheck 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: accepted invalid main attribute: $want"
        echo "$out" | grep -qF -- "$want" || fail "$comp: expected '$want', got: $out"
    }
    check_type "'overflow' cannot be applied to 'main'" 'package main
overflow(wrap) fn main():
    pass
'
    check_type "'budget' cannot be applied to 'main'" 'package main
budget(max_steps=2) fn main():
    pass
'
done

# TYCHOC_NO_BOUNDS_ELISION independence (both spellings accepted).
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$T/ok/main.ty" --emit-c -o "$T/ok/noelide" >/dev/null
grep -qF 'tycho_budget_enter(&_tycho_budget, "steps_ok",' "$T/ok/noelide.c" \
    || fail "TYCHOC_NO_BOUNDS_ELISION=1 dropped budget instrumentation"
TYCHOC_NO_BOUNDS_ELISION=1 ./tychoc "$T/ok/main.ty" --backend=c --fast -o "$T/ok/noelide-bin" >/dev/null
[ "$("$T/ok/noelide-bin")" = "$want_ok" ] || fail "TYCHOC_NO_BOUNDS_ELISION=1 runtime changed"
TYCHO_NO_BOUNDS_ELISION=1 ./tychoc "$T/ok/main.ty" --backend=c --fast -o "$T/ok/noelide-bin2" >/dev/null
[ "$("$T/ok/noelide-bin2")" = "$want_ok" ] || fail "TYCHO_NO_BOUNDS_ELISION=1 runtime changed"

# Compile/cache parity, including an aborting budget through the split build.
./tychoc --backend=c --cache "$T/cache/c" "$T/ok/main.ty" --fast -o "$T/cache/ok1" >/dev/null \
    || fail "--cache build failed"
./tychoc --backend=c --cache "$T/cache/c" "$T/ok/main.ty" --fast -o "$T/cache/ok2" >/dev/null \
    || fail "second --cache build failed"
[ "$("$T/cache/ok1")" = "$want_ok" ] || fail "--cache first output changed"
[ "$("$T/cache/ok2")" = "$want_ok" ] || fail "--cache second output changed"
./tychoc --backend=c --cache "$T/cache/ab" "$T/bad/main.ty" --fast -o "$T/cache/bad" >/dev/null \
    || fail "--cache bad fixture build failed"
rc=0
out=$("$T/cache/bad" steps 2>&1 >/dev/null) || rc=$?
[ "$rc" -ne 0 ] || fail "--cache bad fixture did not abort"
echo "$out" | grep -qF "function 'steps_fail' exceeded max_steps limit 5" \
    || fail "--cache abort message changed: $out"

echo "budget: ok (overflow(wrap), max_steps/max_heap_allocs/max_buffer_copies, nesting/recursion/early-return cleanup, monomorphs/owned variants, GCC+Clang strict, unannotated parity, cache, refusals)"
