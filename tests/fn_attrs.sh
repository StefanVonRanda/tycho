#!/bin/sh
# Function declaration attributes: inline(always), inline(never), cold.
# Both compilers; emitted C is compiled with -Wall -Wextra -Werror and run.
set -eu
cd "$(dirname "$0")/.." || exit 2
T="${TMPDIR:-/tmp}/tycho-fn-attrs.$$"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/attr" "$T/ids" "$T/rec" "$T/rnever" "$T/maininline" "$T/maincold" "$T/parse"
fail() { echo "fn-attrs: FAILED -- $*" >&2; exit 1; }
WFLAGS='-Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function -Wno-misleading-indentation -Wno-unused-but-set-variable'

cat > "$T/attr/main.ty" <<'TY'
package main

inline(always) fn tiny(x: int) -> int:
    return x + 1

inline(never) fn never_inline(x: int) -> int:
    return x * 2

cold fn cold_path(x: int) -> int:
    if x < 0:
        return -x
    return x

cold inline(never) fn both(x: int) -> int:
    return x + 7

inline(never) cold fn rev(x: int) -> int:
    return x + 8

inline(always) fn gid(x: $T) -> $T:
    return x

inline(never) fn keep(x: $T) -> $T:
    return x

cold fn rare(x: $T) -> $T:
    return x

fn plain(x: int) -> int:
    return x - 1

cold fn csum(n: int) -> int:
    if n <= 0:
        return 0
    return n + csum(n - 1)

fn main():
    println(str(tiny(1) + never_inline(2) + cold_path(-3) + both(4) + rev(5) + plain(6) + gid(7) + keep(8) + rare(9) + csum(3)))
    println(gid("ok"))
TY

cat > "$T/ids/main.ty" <<'TY'
package main

struct S:
    inline: int
    cold: int

fn inline(x: int) -> int:
    return x + 1

fn cold(x: int) -> int:
    return x + 2

fn use(x: int) -> int:
    inline := x
    cold := x + 1
    s := S(inline: inline, cold: cold)
    return s.inline + s.cold

fn main():
    println(str(use(1) + inline(2) + cold(3)))
TY

cat > "$T/rec/main.ty" <<'TY'
package main
inline(always) fn rec(x: int) -> int:
    if x <= 0:
        return 0
    return rec(x - 1)
fn main():
    println(str(rec(3)))
TY

cat > "$T/rnever/main.ty" <<'TY'
package main
inline(never) fn rnever(x: int) -> int:
    if x <= 0:
        return 0
    return x + rnever(x - 1)
fn main():
    println(str(rnever(3)))
TY

cat > "$T/maininline/main.ty" <<'TY'
package main
inline(always) fn main():
    pass
TY

cat > "$T/maincold/main.ty" <<'TY'
package main
cold fn main():
    pass
TY

for comp in tychoc tychoc1; do
    [ -x "./$comp" ] || fail "no ./$comp -- run 'make tychoc tychoc1' first"

    ./$comp "$T/attr/main.ty" --emit-c -o "$T/attr/$comp" >/dev/null
    c="$T/attr/$comp.c"

    grep -q '^static inline __attribute__((always_inline)) TYCHO_UNUSED tycho_int h_tiny(Arena \*_parent, tycho_int h_x);' "$c" \
        || fail "$comp: missing always_inline prototype on tiny"
    grep -q '^static inline __attribute__((always_inline)) TYCHO_UNUSED tycho_int h_tiny(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: missing always_inline definition on tiny"
    grep -q '^static __attribute__((noinline)) TYCHO_UNUSED tycho_int h_never_inline(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: missing noinline definition on never_inline"
    grep -q '^static __attribute__((cold)) TYCHO_UNUSED tycho_int h_cold_path(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: missing cold definition on cold_path"
    grep -q '^static __attribute__((cold, noinline)) TYCHO_UNUSED tycho_int h_both(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: missing cold+noinline definition on both"
    grep -q '^static __attribute__((cold, noinline)) TYCHO_UNUSED tycho_int h_rev(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: attribute order changed the emitted definition on rev"
    grep -q '^static inline TYCHO_UNUSED tycho_int h_plain(Arena \*_parent, tycho_int h_x) {' "$c" \
        || fail "$comp: unannotated plain changed its emitted prefix"
    grep -q '^static inline __attribute__((always_inline)) TYCHO_UNUSED tycho_int h_gid__int' "$c" \
        || fail "$comp: generic inline(always) instance lost the attribute"
    grep -q '^static inline __attribute__((always_inline)) TYCHO_UNUSED char \*h_gid__string' "$c" \
        || fail "$comp: generic inline(always) string instance lost the attribute"
    grep -q '^static __attribute__((noinline)) TYCHO_UNUSED tycho_int h_keep__int' "$c" \
        || fail "$comp: generic inline(never) instance lost noinline"
    grep -q '^static __attribute__((cold)) TYCHO_UNUSED tycho_int h_rare__int' "$c" \
        || fail "$comp: generic cold instance lost cold"
    grep -q '^static __attribute__((cold)) TYCHO_UNUSED tycho_int h_csum(Arena \*_parent' "$c" \
        || fail "$comp: cold recursive function lost cold"

    for cc9 in "${CC:-cc}" clang; do
        command -v "$cc9" >/dev/null 2>&1 || continue
        $cc9 -O2 -fwrapv -std=c11 $WFLAGS -o "$T/direct-$comp-$cc9" "$c" -lm \
            || fail "$comp: emitted C failed $cc9 $WFLAGS"
        got=$("$T/direct-$comp-$cc9")
        [ "$got" = '68
ok' ] || fail "$comp/$cc9 direct output was '$got'"
        TYCHO_CFLAGS="$WFLAGS" ./$comp "$T/attr/main.ty" --backend=c --cc "$cc9" --fast -o "$T/run-$comp-$cc9" >/dev/null \
            || fail "$comp: driver build failed under $cc9 $WFLAGS"
        got=$("$T/run-$comp-$cc9")
        [ "$got" = '68
ok' ] || fail "$comp/$cc9 driver output was '$got'"
    done

    rm -rf "$T/cache-$comp"
    TYCHO_CFLAGS="$WFLAGS" ./$comp --backend=c --cache "$T/cache-$comp" --fast "$T/attr/main.ty" -o "$T/cached-$comp" >/dev/null \
        || fail "$comp: --cache build failed under $WFLAGS"
    got=$("$T/cached-$comp")
    [ "$got" = '68
ok' ] || fail "$comp: --cache output was '$got'"

    ./$comp "$T/ids/main.ty" -o "$T/ids-$comp" >/dev/null || fail "$comp: ordinary inline/cold names did not compile"
    [ "$("$T/ids-$comp")" = "11" ] || fail "$comp: ordinary inline/cold names changed behaviour"
    ./$comp "$T/rnever/main.ty" -o "$T/rnever-$comp" >/dev/null || fail "$comp: inline(never) recursion was refused"
    [ "$("$T/rnever-$comp")" = "6" ] || fail "$comp: inline(never) recursion output changed"

    rc=0
    out=$(./$comp "$T/rec/main.ty" --typecheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$comp: recursive inline(always) was accepted"
    echo "$out" | grep -qF "'inline(always)' cannot be applied to recursive function 'rec'" \
        || fail "$comp: recursive inline(always) refused by a different rule: $out"
    rc=0
    out=$(./$comp "$T/maininline/main.ty" --typecheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$comp: inline(always) on main was accepted"
    echo "$out" | grep -qF "'inline' cannot be applied to 'main'" \
        || fail "$comp: inline on main refused by a different rule: $out"
    rc=0
    out=$(./$comp "$T/maincold/main.ty" --typecheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$comp: cold on main was accepted"
    echo "$out" | grep -qF "'cold' cannot be applied to 'main'" \
        || fail "$comp: cold on main refused by a different rule: $out"

    n=0
    check_parse() {
        want="$1"; shift
        printf '%s' "$*" > "$T/parse/main.ty"
        rc=0
        out=$(./$comp "$T/parse/main.ty" --parse 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$comp: accepted malformed attributes: $want"
        echo "$out" | grep -qF -- "$want" || fail "$comp: expected '$want', got: $out"
        n=$((n + 1))
    }
    check_parse '`inline` may be written only once' 'inline(always) inline(always) fn f():
    pass
'
    check_parse "a function cannot be both 'inline(always)' and 'inline(never)'" 'inline(always) inline(never) fn f():
    pass
'
    check_parse "inline(...) takes 'always' or 'never'" 'inline(fast) fn f():
    pass
'
    check_parse '`inline` needs a policy: inline(always) or inline(never)' 'inline fn f():
    pass
'
    check_parse '`cold` may be written only once' 'cold cold fn f():
    pass
'
    check_parse "a function cannot be both 'cold' and 'inline(always)'" 'cold inline(always) fn f():
    pass
'
    check_parse 'function attributes apply only to a `fn` declaration' 'inline(never) struct S:
    x: int
'
    check_parse 'a function attribute cannot be applied to an `extern fn`' 'inline(never) extern fn c_f()
'
done

echo "fn-attrs: ok (inline(always/never), cold: emitted C, GCC+Clang -Wall -Wextra -Werror, --cache, monomorphs, refusals)"
