#!/bin/sh
# `vector[N]T` (V3) -- the only lane whose subject is a machine INSTRUCTION.
#
# tests/vector_type.out cannot see this feature at all: every line of it prints
# the same answer through a plain [N]T, because a vector IS a fixed array in
# every rule the language already had. What moved is the lowering -- one
# `addpd` where there was a loop -- and no golden in this tree can observe an
# instruction. So this lane reads the emitted C, measures the aggregate's
# alignment against the one the arena actually guarantees, and counts packed
# instructions in the assembly at an optimisation level where gcc's own
# auto-vectoriser is OFF.
#
# That last point is the whole design of leg [3]. At -O2 gcc vectorises the
# 4-iteration [4]float loop by itself, so "the assembly contains addpd" is TRUE
# FOR BOTH SPELLINGS and proves nothing (measured 2026-09-04: vector 8, array
# 4). Under gcc at -O0 and -O1 the array version emits 0 and the vector version
# still emits 4 -- which is the actual claim, that an explicit vector does not
# depend on the optimiser noticing anything. "The control emits 0" is a gcc
# property, though, not a C one: clang vectorises a plain [4]float at -O0 too,
# so leg [3] picks its form from the measured control rather than assuming the
# compiler. See the comment at the leg itself.
#
# EVERY leg runs BOTH compilers. Until 2026-09-05 the vector legs read ./tychoc
# alone -- and that is exactly why nothing here could see that the SHIPPED
# compiler lowered `vector[N]T` to the arena-backed dynamic array: zero
# vector_size, zero packed instructions, one arena allocation per operation, and
# a raytracer 3.6x SLOWER for being converted. The two compilers name the
# aggregate differently (TychoArrC<n> vs TychoVecV<n>) and number their temps
# differently, so the patterns below are written to span both rather than
# pinning one compiler's spelling.
set -e
cd "$(dirname "$0")/.."
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
FIX=tests/vector_type.ty
fail() { echo "vector-check: FAILED -- $1"; exit 1; }

[ -x ./tychoc ]  || fail "./tychoc is not built"
[ -x ./tychoc1 ] || fail "./tychoc1 is not built"

# What the summary is allowed to claim about leg [3]; see the leg for why this
# has two forms. Set here, above the per-compiler loop, so it can only weaken.
L3="at -O0/-O1 the vector program emits packed instructions and the [4]float control emits none"

for CC in ./tychoc ./tychoc1; do
"$CC" "$FIX" --emit-c -o "$D/e" > /dev/null || fail "$CC cannot compile $FIX"

# [1] the emitted C carries a GCC vector member, and the float arithmetic is a
#     WHOLE-VECTOR assignment rather than a per-lane loop.
grep -q 'v __attribute__((vector_size(' "$D/e.c" \
    || fail "$CC: the emitted C carries no vector_size member"
grep -q '__attribute__((packed, aligned(8)))' "$D/e.c" \
    || fail "$CC: the emitted vector aggregate is not pinned to the arena's 8-byte alignment"
grep -qE '_ewr[0-9]*\.v = _ewa[0-9]*\.v \+ _ewb[0-9]*\.v;' "$D/e.c" \
    || fail "$CC: vector + did not emit a whole-vector assignment"
grep -qE '_ewr[0-9]*\.v = _ewa[0-9]*\.v \* _ewb[0-9]*;' "$D/e.c" \
    || fail "$CC: a broadcast did not emit a whole-vector assignment"
grep -qE '_ewr[0-9]*\.v = _ewa[0-9]*\.v / _ewb[0-9]*\.v;' "$D/e.c" \
    || fail "$CC: float vector / did not emit a whole-vector assignment"
# int `/` and `%` must NOT be whole-vector: they route through tycho_idiv /
# tycho_imod for the divide-by-zero and LONG_MIN/-1 traps, and a guard call
# cannot be applied to a whole vector. Losing that would be a silent SIGFPE.
grep -qE 'tycho_idiv\(_ewa[0-9]*\.v\[_ewi[0-9]*\], _ewb[0-9]*\.v\[_ewi[0-9]*\]\)' "$D/e.c" \
    || fail "$CC: int vector / no longer goes through the runtime guard"
grep -qE 'tycho_imod\(_ewa[0-9]*\.v\[_ewi[0-9]*\], _ewb[0-9]*\.v\[_ewi[0-9]*\]\)' "$D/e.c" \
    || fail "$CC: int vector % no longer goes through the runtime guard"

# [1c] clang REFUSES the address of a vector ELEMENT -- "address of vector
#      element requested" -- in EVERY version, while gcc permits it, so
#      `&xs->v[i]` compiled fine here and broke every clang user. A lane READ
#      needs no address; only the _ptr helper did, and it must take the vector
#      MEMBER's address and index that instead. Two halves, and both are needed:
#      the grep pins the form on a host with no clang, and the compile is the
#      only thing that proves the form is actually accepted.
grep -qE 'return &\(\([a-z_ ]+\*\)&xs->v\)\[i\];' "$D/e.c" \
    || fail "$CC: the vector _ptr helper no longer casts the member's address -- clang refuses &v[i]"
if command -v clang > /dev/null 2>&1; then
    clang -fsyntax-only "$D/e.c" 2> "$D/clang.err" \
        || { sed 's/^/       /' "$D/clang.err"; fail "$CC: the emitted C does not compile under $(clang --version | head -1)"; }
else
    echo "vector-check: SKIPPED the clang half of leg [1c] -- clang not on PATH"
fi

# [2] ALIGNMENT, the question V0 put ahead of this whole phase.
#     runtime/tycho_rt.c@arena_alloc_slow rounds every arena allocation to 8
#     bytes. A bare vector_size(32) aggregate would demand 32 and be
#     UNDER-ALIGNED there. Measure what the emitted aggregate actually asks for,
#     and strip the attribute as the control -- without the strip, an 8 could
#     just as well mean the vector member never landed.
aligns() {   # $1 = "strip" to remove the pinning attribute (the control)
    awk '/^struct Tycho(ArrC|VecV)[0-9]+_ \{.*vector_size/' "$D/e.c" > "$D/defs.c"
    [ -s "$D/defs.c" ] || fail "$CC: no vector aggregate found in the emitted C"
    if [ "$1" = strip ]; then
        sed 's/ __attribute__((packed, aligned(8)))//' "$D/defs.c" > "$D/defs.tmp" && mv "$D/defs.tmp" "$D/defs.c"
        ! grep -q 'packed, aligned(8)' "$D/defs.c" || fail "$CC control: the attribute survived the strip"
    fi
    {   echo '#include <stdio.h>'
        echo 'typedef long long tycho_int;'
        cat "$D/defs.c"
        cat <<'MAIN'
int main(void){
    size_t mx = 0;
MAIN
        sed -n 's/^struct \(Tycho[A-Za-z]*[0-9]*_\) .*/    if (_Alignof(struct \1) > mx) mx = _Alignof(struct \1);/p' "$D/defs.c"
        cat <<'MAIN'
    printf("%zu\n", mx); return 0; }
MAIN
    } > "$D/m.c"
    cc -O2 -std=c11 -o "$D/m" "$D/m.c" || fail "$CC: the extracted vector aggregates do not compile"
    "$D/m"
}
got=$(aligns)
[ "$got" = 8 ] || fail "$CC: the widest vector aggregate wants $got-byte alignment; the arena gives 8"
ctl=$(aligns strip)
[ "$ctl" != 8 ] || fail "$CC control: stripping the attribute left the alignment at 8 -- leg [2] cannot fail"

# [3] the INSTRUCTION, at an -O level where gcc's auto-vectoriser is off.
rm -rf "$D/pv" "$D/ps"
mkdir -p "$D/pv" "$D/ps"   # each probe gets its OWN directory: tychoc compiles
                           # every .ty beside the entry file (tycho-syntax 9)
cat > "$D/pv/v.ty" <<'TY'
package main

fn vadd(a: vector[4]float, b: vector[4]float) -> vector[4]float:
    return a + b

fn vmul(a: vector[4]float, s: float) -> vector[4]float:
    return a * s

fn main():
    # Runtime-valued (from args()): all-literal inputs are constant-folded
    # away at -O1, leaving no packed op to count (0 at -O1 vs 4 at -O0).
    x := to_float(len(args())) + 1.0
    a: vector[4]float = [x, x + 1.0, x + 2.0, x + 3.0]
    b: vector[4]float = [x + 4.0, x + 5.0, x + 6.0, x + 7.0]
    c := vmul(vadd(a, b), 0.5)
    println(str(c[0]) + " " + str(c[3]))
TY
sed 's/vector\[4\]float/[4]float/g' "$D/pv/v.ty" > "$D/ps/s.ty"
grep -q 'vector\[' "$D/ps/s.ty" && fail "the scalar-array substitution did not apply" || true
grep -q '\[4\]float' "$D/ps/s.ty" || fail "the scalar-array substitution produced no [4]float"
"$CC" "$D/pv/v.ty" --emit-c -o "$D/v" > /dev/null || fail "$CC: the vector probe does not compile"
"$CC" "$D/ps/s.ty" --emit-c -o "$D/s" > /dev/null || fail "$CC: the array control does not compile"
# The SIMD mnemonics differ per host ISA: x86 packed-scalar (addps), arm64 NEON
# in either Apple syntax (fadd.4s v0, ...) or GNU syntax (fadd v0.4s, ...).
case "$(uname -m)" in
    arm64|aarch64) PACKED_RE='\bf(add|sub|mul|div)(\.[0-9]+[sdh]\b|[[:space:]]+v[0-9]+\.[0-9]+[sdh]\b)' ;;
    *)             PACKED_RE='\b(addp[sd]|mulp[sd]|divp[sd]|subp[sd])\b' ;;
esac
packed_ops() { cc "$1" -fwrapv -std=c11 -S "$2" -o - 2>/dev/null | grep -cE "$PACKED_RE" || true; }
# The control is a property of the HOST cc, not of Tycho. gcc emits no packed
# arithmetic for a plain [4]float at -O0/-O1, so `control == 0` discriminates
# perfectly; clang emits it even at -O0 (measured 2026-09-11, FRICTION 89 --
# clang 22.1.8: control 8 at -O0, 14 at -O1). So the absolute form is the
# STRONGEST form of this assertion and not a portable one, and a leg that fails
# closed on clang was reporting the HOST's auto-vectoriser as a defect in the
# feature. Run the strong form where the control earns it and fall back to
# `vector > control` only where the control is provably non-zero -- rather than
# skipping the leg (which certifies nothing on clang) or weakening it everywhere
# (which gives up a claim gcc supports today). The relative form still
# discriminates: clang's vector spelling emits 12 against 8 and 18 against 14.
# Which form ran is PRINTED rather than folded into one "ok", because the two
# are different-sized claims and the summary must not overstate the weaker one.
# $L3 is initialised ONCE, above the per-compiler loop, and this branch only
# ever downgrades it: each compiler emits its own control, so one could take the
# absolute branch and the other the relative one, and a per-compiler reset would
# let the second pass restore a sentence the first pass had not earned.
for O in -O0 -O1; do
    v=$(packed_ops "$O" "$D/v.c")
    s=$(packed_ops "$O" "$D/s.c")
    [ "$v" -gt 0 ] || fail "$CC: at $O the vector program emits no packed instruction"
    # An `if`, not `[ ... ] && continue`: the left side of an `&&` is exempt
    # from `set -e` but the list's status is not, and that rule differs enough
    # between shells to be worth not relying on in a #!/bin/sh gate.
    if [ "$s" -ne 0 ]; then
        # The control auto-vectorises on this host, so the absolute form would
        # fail closed on a working feature. Assert the weaker claim that still
        # separates the two spellings: whatever the optimiser does to the plain
        # array, the vector type must buy strictly more than it.
        [ "$v" -gt "$s" ] || fail "$CC: at $O the vector program emits $v packed instructions and its [4]float control emits $s -- the vector form does not exceed its control, so nothing measured here is attributable to the TYPE"
        echo "vector-check: leg [3] ran the RELATIVE form at $O -- this host's cc vectorises the [4]float control ($s packed), so the absolute form does not apply; asserted vector ($v) > control ($s) instead"
        L3="at -O0/-O1 the vector program emits packed instructions and STRICTLY MORE of them than its [4]float control (this host's cc vectorises the control, so leg [3] ran the RELATIVE form -- see FRICTION 89)"
    fi
done
# and the two programs must still agree on the answer
"$CC" "$D/pv/v.ty" -o "$D/vb" > /dev/null || fail "$CC: the vector probe does not link"
"$CC" "$D/ps/s.ty" -o "$D/sb" > /dev/null || fail "$CC: the array control does not link"
[ "$("$D/vb")" = "$("$D/sb")" ] || fail "$CC: the vector program and its scalar control disagree"

# [3b] core:math's min/max/clamp at a vector are LANE-WISE, and whole-vector:
#      a mask from one vector compare and a blend (C has no vector `?:`), never
#      a per-lane loop. The C text is the claim both compilers must make; the
#      packed compare in the assembly is what the text has to buy, at -O1.
rm -rf "$D/pm"; mkdir -p "$D/pm"
cat > "$D/pm/m.ty" <<'TY'
package main
import "core:math"

fn main():
    # Runtime-valued, as in leg [3]: all-literal inputs fold to constants at
    # -O1 and emit no packed compare. With no arguments s is 2.0, so the
    # lanes below are the original [1, 300, 7, 0.5] / [0,0,0,1] / [255 x4].
    s := to_f32(to_float(len(args())) + 1.0)
    a: vector[4]f32 = [s - 1.0, s + 298.0, s + 5.0, s - 1.5]
    lo: vector[4]f32 = [s - 2.0, s - 2.0, s - 2.0, s - 1.0]
    hi: vector[4]f32 = [s + 253.0, s + 253.0, s + 253.0, s + 253.0]
    println(str(math.clamp(a, lo, hi)) + " " + str(math.min(a, hi)) + " " + str(math.max(a, lo)))
TY
"$CC" "$D/pm/m.ty" --emit-c -o "$D/m" > /dev/null || fail "$CC: the lane-wise math probe does not compile"
grep -qF '_r.v = (__typeof__(h_a.v))(((__typeof__(_m))h_a.v & _m) | ((__typeof__(_m))h_b.v & ~_m));' "$D/m.c" \
    || fail "$CC: math.min/max at a vector is not the whole-vector mask blend"
grep -qF '_r.v = (__typeof__(h_x.v))(((__typeof__(_ml))h_lo.v & _ml) | (_t & ~_ml));' "$D/m.c" \
    || fail "$CC: math.clamp at a vector is not the whole-vector mask blend"
case "$(uname -m)" in
    arm64|aarch64) CMP_RE='\bfcm(gt|ge|eq|lt|le)(\.4s\b|[[:space:]]+v[0-9]+\.4s\b)' ;;
    *)             CMP_RE='\b(v?cmp[a-z]*ps|v?(min|max)ps)\b' ;;
esac
nc=$(cc -O1 -fwrapv -std=c11 -S "$D/m.c" -o - 2>/dev/null | grep -cE "$CMP_RE" || true)
[ "$nc" -gt 0 ] || fail "$CC: at -O1 the lane-wise math probe emits no packed compare"
"$CC" "$D/pm/m.ty" -o "$D/mb" > /dev/null || fail "$CC: the lane-wise math probe does not link"
[ "$("$D/mb")" = "[1.0, 255.0, 7.0, 1.0] [1.0, 255.0, 7.0, 0.5] [1.0, 300.0, 7.0, 1.0]" ] \
    || fail "$CC: the lane-wise math probe printed '$("$D/mb")'"

# [4] behaviour, against the fixture's own golden
"$CC" "$FIX" -o "$D/b" > /dev/null || fail "$CC cannot build $FIX"
"$D/b" > "$D/b.out" || fail "$CC: $FIX died"
cmp -s "$D/b.out" tests/vector_type.out || fail "$CC: $FIX does not match tests/vector_type.out"
done

# [6] a lane named by a LITERAL in 0..N-1 costs no bounds check; a lane named by
#     a runtime value still pays one. The two halves are the whole leg: [6a]
#     alone passes a compiler that deleted the check outright, and [6b] alone
#     passes one that never elides. gcc folds the constant test at -O3 anyway --
#     measured 2026-09-05, 8.06 ms vs 8.05 ms on the converted raytracer -- so
#     this leg's subject is the EMITTED C, which is where the elision is visible
#     and where an over-eager one would be a silent wrong lane.
mkdir -p "$D/pl"
cat > "$D/pl/l.ty" <<'TYEOF'
package main

fn main():
    a: vector[4]float = [1.0, 2.0, 3.0, 4.0]
    a[0] = 9.0
    println(str(a[0]) + " " + str(a[3]))
    i := 2
    a[i] = 7.0
    println(str(a[i]) + " " + str(a[2]))
    j := 9
    println(str(a[j]))
TYEOF
for CC in ./tychoc ./tychoc1; do
    "$CC" "$D/pl/l.ty" --emit-c -o "$D/l" > /dev/null || fail "$CC cannot compile the lane probe"
    body=$(awk '/^(int|void) h_main/,/^}/' "$D/l.c")
    # [6ab] EXACTLY three helper calls survive, and the count is the whole leg
    # in both directions: the probe has 4 literal lanes (a[0]=, a[0], a[3], a[2])
    # and 3 runtime ones (a[i]=, a[i], a[j]), so 7 means nothing was elided and
    # anything under 3 means a runtime lane lost its check. The two compilers
    # spell the helper differently (tycho_arr_C<n>_ / tycho_vec_V<n>_), so the
    # pattern spans both rather than pinning one.
    # -o then wc -l, never `grep -c`: -c counts LINES and one emitted statement
    # can carry three lane reads, which under-counts a compiler that elides none.
    n=$(echo "$body" | grep -oE 'tycho_(arr_C|vec_V)[0-9]+_(get|ptr|set)\(' | wc -l)
    [ "$n" -eq 3 ] || fail "$CC: $n bounds-checked lane helper calls in the probe, want 3 (7 = nothing elided, <3 = a runtime lane lost its check)"
    # [6c] the answers, against literals here: an elision that projected the
    # wrong lane reads perfectly plausibly and no golden in this tree sees it.
    "$CC" "$D/pl/l.ty" -o "$D/lb" > /dev/null || fail "$CC: the lane probe does not link"
    rc=0; "$D/lb" > "$D/l.out" 2> "$D/l.err" || rc=$?
    [ "$rc" -ne 0 ] || fail "$CC: the out-of-range RUNTIME lane did not trap -- the check is gone"
    grep -qF "index 9 out of bounds (len 4)" "$D/l.err" \
        || fail "$CC: the runtime lane trapped by a different rule -- $(head -1 "$D/l.err")"
    [ "$(sed -n 1p "$D/l.out")" = "9.0 4.0" ] || fail "$CC: constant lanes read wrong -- $(sed -n 1p "$D/l.out")"
    [ "$(sed -n 2p "$D/l.out")" = "7.0 7.0" ] || fail "$CC: runtime lane write/read wrong -- $(sed -n 2p "$D/l.out")"
done

# [5] every refusal, by its whole sentence, in both compilers
for f in vector_count_not_pow2 vector_count_one vector_no_count \
         vector_nonconst_count vector_elem_bool elementwise_vector_array; do
    want=$(sed -n 's/^# expect: //p' "tests/reject/$f.ty")
    [ -n "$want" ] || fail "tests/reject/$f.ty has no '# expect:' line"
    for CC in ./tychoc ./tychoc1; do
        rc=0
        out=$("$CC" "tests/reject/$f.ty" --emit-c -o "$D/r" 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$CC accepts tests/reject/$f.ty"
        echo "$out" | grep -qF "$want" || fail "$CC: $f refused by a different rule -- $(echo "$out" | head -1)"
    done
done
# [7] --target: the SAME source, compiled twice, must emit SPLIT instructions at
# the default and a PACKED one under the flag. A `vector[4]float` is 4 doubles =
# 32 bytes; baseline x86-64 is SSE2 with a 16-byte xmm, so one multiply becomes
# two `mulpd`, while x86-64-v3's 32-byte ymm does it in one `vmulpd`. A flag that
# is accepted and does nothing looks identical to a working one from the exit
# status, which is why this counts instructions rather than trusting rc=0.
# What the summary at the bottom is allowed to claim about leg [7]. A skipped
# leg must not be reported as a finding: the line used to assert the vmulpd
# count unconditionally, so on a host that never ran the leg it said so anyway.
L7="leg [7] (--target x86-64-v3) was NOT run"
if ! command -v objdump > /dev/null 2>&1; then
    echo "vector-check: SKIPPED leg [7] -- objdump not on PATH"
    L7="leg [7] (--target x86-64-v3) SKIPPED: objdump not on PATH"
elif [ "$(uname -m)" != x86_64 ] && [ "$(uname -m)" != amd64 ]; then
    # The leg compares xmm-split against ymm-packed under --target x86-64-v3;
    # the host cc rejects -march=x86-64-v3 on any other ISA.
    echo "vector-check: SKIPPED leg [7] -- x86-64 host only (this is $(uname -m))"
    L7="leg [7] (--target x86-64-v3) SKIPPED: x86-64 host only, this is $(uname -m)"
else
    L7="--target x86-64-v3 turns 2 split mulpd into 1 packed vmulpd from one source while the default and --target baseline stay byte-identical"
mkdir -p "$D/t"
cat > "$D/t/t.ty" <<'TY'
fn v_dot(a: vector[4]float, b: vector[4]float) -> float:
    c := a * b
    return c[0] + c[1] + c[2] + c[3]

fn main():
    # Runtime-valued, as in leg [3]: literal inputs fold away at the default
    # build's optimisation level and no multiply survives to split or pack.
    x := to_float(len(args())) + 1.0
    a: vector[4]float = [x, x + 1.0, x + 2.0, x + 3.0]
    b: vector[4]float = [x + 4.0, x + 5.0, x + 6.0, x + 7.0]
    println(str(v_dot(a, b)))
TY
n_op() { objdump -d "$1" | grep -cE "\\b$2\\b" || true; }
# This leg reads MACHINE INSTRUCTIONS, so it must see the code the compiler
# emitted, not what a link-time optimiser makes of it. With -flto=auto the
# constant probe below is inlined and folded, and the split multiply disappears
# from the binary -- the lane then reports 0 mulpd for a working compiler. LTO
# is a link-time decision and out of scope for a --target codegen leg, so the
# probe builds with it off. The default cc line elsewhere is still LTO.
for CC in ./tychoc ./tychoc1; do
    ABS="$PWD/${CC#./}"
    TYCHO_CFLAGS=-fno-lto "$CC" "$D/t/t.ty" -o "$D/t/base" > /dev/null || fail "$CC: the --target probe does not build at the default"
    TYCHO_CFLAGS=-fno-lto "$CC" "$D/t/t.ty" --target x86-64-v3 -o "$D/t/v3" > /dev/null || fail "$CC: the --target probe does not build under --target x86-64-v3"
    # [7a] the default is SPLIT: two 16-byte SSE multiplies, no AVX form at all
    sp=$(n_op "$D/t/base" mulpd); av=$(n_op "$D/t/base" vmulpd)
    [ "$sp" -ge 2 ] || fail "$CC: at the default the probe emits $sp mulpd -- expected the 32-byte multiply SPLIT into at least 2"
    [ "$av" -eq 0 ] || fail "$CC: at the default the probe emits $av vmulpd -- the DEFAULT cc line has picked up AVX"
    # [7b] under the flag it is PACKED: one 32-byte ymm multiply, no SSE form
    sp3=$(n_op "$D/t/v3" mulpd); av3=$(n_op "$D/t/v3" vmulpd)
    [ "$av3" -ge 1 ] || fail "$CC: under --target x86-64-v3 the probe emits no vmulpd -- the flag was ACCEPTED AND IGNORED"
    [ "$sp3" -eq 0 ] || fail "$CC: under --target x86-64-v3 the probe still emits $sp3 mulpd"
    # [7c] and the two must still agree on the answer
    [ "$("$D/t/base")" = "$("$D/t/v3")" ] || fail "$CC: the default and --target x86-64-v3 builds disagree on the answer"
    # [7d] `baseline` is the DEFAULT spelled out: the binary must be BYTE-IDENTICAL.
    # Both builds run from their own directory under the same relative names, because
    # the -o path is baked into the binary and comparing $D/base against $D/bl would
    # differ for that reason alone and prove nothing.
    rm -rf "$D/t/d0" "$D/t/d1"; mkdir -p "$D/t/d0" "$D/t/d1"
    cp "$D/t/t.ty" "$D/t/d0/t.ty"; cp "$D/t/t.ty" "$D/t/d1/t.ty"
    ( cd "$D/t/d0" && TYCHO_CFLAGS=-fno-lto "$ABS" t.ty -o t ) > /dev/null || fail "$CC: the byte-identity probe does not build at the default"
    ( cd "$D/t/d1" && TYCHO_CFLAGS=-fno-lto "$ABS" t.ty --target baseline -o t ) > /dev/null || fail "$CC: --target baseline does not build"
    cmp -s "$D/t/d0/t" "$D/t/d1/t" || fail "$CC: --target baseline is not byte-identical to no flag -- the DEFAULT cc line moved"
    # [7e] fail closed: an unknown or missing level must be REFUSED by name
    for bad in bogus x86-64-v9 EMPTY; do
        [ "$bad" = EMPTY ] && bad=""
        rc=0
        out=$("$CC" "$D/t/t.ty" --target "$bad" --emit-c -o "$D/t/x" 2>&1) || rc=$?
        [ "$rc" -ne 0 ] || fail "$CC: --target '$bad' was ACCEPTED"
        echo "$out" | grep -qF -- "--target" || fail "$CC: --target '$bad' refused without naming the flag -- $(echo "$out" | head -1)"
    done
    # and --target as the LAST argument, with no level at all
    rc=0
    out=$("$CC" --target 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$CC: a bare --target with no level was ACCEPTED"
    echo "$out" | grep -qF -- "--target" || fail "$CC: a bare --target refused without naming the flag -- $(echo "$out" | head -1)"
done
fi

# [8] the over-wide warning, and its INVERSE. A vector wider than the target's
# register is split in every operation, which is how a vector gets SLOWER than
# the [N]T it replaced (599259ce). The warning is a compile-time stderr line no
# golden in this tree can carry, and the leg that makes it worth having is the
# one that must NOT fire: a lint still firing after the reader has used
# `--target` correctly gets silenced rather than heeded. Both directions, both
# compilers, and a 16-byte vector as the control -- without it a warning wired
# to the WORD `vector` rather than to the width would score full marks here.
mkdir -p "$D/w"
cat > "$D/w/w.ty" <<'TY'
fn dot(a: vector[4]float, b: vector[4]float) -> float:
    c := a * b
    return c[0] + c[1] + c[2] + c[3]

fn main():
    x: vector[4]float = [1.0, 2.0, 3.0, 4.0]
    n: vector[2]int = [1, 2]
    println(str(dot(x, x)) + " " + str(n[0]))
TY
mkdir -p "$D/w2"
cat > "$D/w2/w.ty" <<'TY'
fn main():
    n: vector[2]int = [1, 2]
    w: vector[4]f32 = [1.0, 2.0, 3.0, 4.0]
    println(str(n[0]) + " " + str(w[0]))
TY
SENT='every operation on it splits'
nwarn() { "$1" "$2" $3 --emit-c -o "$D/w/e" 2>&1 >/dev/null | grep -c "$SENT" || true; }
for CC in ./tychoc ./tychoc1; do
    # [8a] it FIRES at the default, ONCE for the six spellings of one type
    w0=$(nwarn "$CC" "$D/w/w.ty" "")
    [ "$w0" -eq 1 ] || fail "$CC: at the default a 32-byte vector[4]float warned $w0 times, want exactly 1"
    "$CC" "$D/w/w.ty" --emit-c -o "$D/w/e" 2>&1 >/dev/null | grep -q 'vector\[4\]float. is 32 bytes' \
        || fail "$CC: the warning does not name the type and its width"
    "$CC" "$D/w/w.ty" --emit-c -o "$D/w/e" 2>&1 >/dev/null | grep -q -- '--target x86-64-v3' \
        || fail "$CC: the warning does not name the --target level that fixes it"
    # [8b] the INVERSE: silent once --target holds it, and silent under --native,
    # whose register width is the host's and not knowable at compile time
    for f in "--target x86-64-v3" "--target x86-64-v4" "--native"; do
        wn=$(nwarn "$CC" "$D/w/w.ty" "$f")
        [ "$wn" -eq 0 ] || fail "$CC: $f still warns about vector[4]float ($wn lines) -- the lint is wired to the TYPE, not to the target"
    done
    # [8c] and it must still fire under a level that does NOT hold it: x86-64-v2
    # is SSE, 16 bytes, so passing a flag is not itself the silencer
    w2=$(nwarn "$CC" "$D/w/w.ty" "--target x86-64-v2")
    [ "$w2" -eq 1 ] || fail "$CC: --target x86-64-v2 is still a 16-byte register but warned $w2 times, want 1"
    # [8d] the control: vectors that FIT say nothing at any level. vector[2]int
    # and vector[4]f32 are both 16 bytes.
    for f in "" "--target x86-64-v3"; do
        wf=$(nwarn "$CC" "$D/w2/w.ty" "$f")
        [ "$wf" -eq 0 ] || fail "$CC: a 16-byte vector warned $wf times under '${f:-the default}' -- the lint fires on the WORD vector, not on the width"
    done
done

echo "vector-check: ok (BOTH compilers emit a GCC vector; the aggregate wants 8-byte alignment and $ctl without the attribute; $L3; both agree on the golden and on all six refusals; math.min/max/clamp at a vector are one mask blend with a packed compare; a literal lane pays no bounds check and a runtime one still traps; $L7; an over-wide vector warns ONCE at the default and under x86-64-v2, is SILENT under x86-64-v3/v4/--native, and a 16-byte one is silent everywhere)"
