#!/bin/sh
# Bounded-memory check for the LLVM backend's loop scratch regions: a
# long-running loop of string/slice temporaries must keep peak RSS close to
# the C backend instead of growing linearly with iteration count.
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
[ -x "$TY" ] || { echo "llvm-mem: no $TY -- run make tychoc" >&2; exit 1; }
CC="${LLVM_MEM_CC:-clang}"
if ! command -v "$CC" >/dev/null 2>&1; then
    echo "llvm-mem: SKIP ($CC not found; LLVM backend memory check not run)" >&2
    exit 0
fi
TIME_BIN=/usr/bin/time
[ -x "$TIME_BIN" ] || { echo "llvm-mem: SKIP (no /usr/bin/time)" >&2; exit 0; }
T="${TMPDIR:-/tmp}/tycho-llvm-mem.$$"
rm -rf "$T"
mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM
REAL_TY="$TY"
TY_CACHE="$T/cache"
TY="$T/tycho-test-wrapper"
export REAL_TY TY_CACHE
cat > "$TY" <<'TYWRAP'
#!/bin/sh
skip=0
src=""
for a in "$@"; do
    case "$a" in
        --emit-llvm|--emit-c|--emit-tir|--print-shims|--version|--help|--dump-*|--resolve*|--pgo*) skip=1 ;;
        *.ty) src="$a" ;;
    esac
done
if [ "$skip" = 0 ] && [ -n "$src" ] && [ -f "$src" ] && ! grep -q '^[[:space:]]*import' "$src"; then
    exec "$REAL_TY" --cache "$TY_CACHE" "$@"
fi
exec "$REAL_TY" "$@"
TYWRAP
chmod +x "$TY"
cat > "$T/temps.ty" <<'TY'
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
if ! "$TY" --backend=c --cc "$CC" "$T/temps.ty" -o "$T/c" >"$T/c.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/temps.ty" -o "$T/ll" >"$T/ll.build" 2>&1; then
    echo "FAIL llvm-mem: build failed" >&2
    cat "$T/c.build" "$T/ll.build" >&2
    exit 1
fi
rss_kb() {
    if [ "$(uname -s)" = "Darwin" ]; then
        "$TIME_BIN" -l "$1" >"$T/$2.out" 2>"$T/$2.time"
        awk '/maximum resident set size/ { printf "%d\n", $1 / 1024 }' "$T/$2.time"
    else
        "$TIME_BIN" -v "$1" >"$T/$2.out" 2>"$T/$2.time"
        awk '/Maximum resident set size/ { print $6 }' "$T/$2.time"
    fi
}
C_KB=$(rss_kb "$T/c" c)
LL_KB=$(rss_kb "$T/ll" ll)
if ! cmp -s "$T/c.out" "$T/ll.out"; then
    echo "FAIL llvm-mem: output parity mismatch" >&2
    exit 1
fi
# Generous slack: the old never-freed path grew to ~300 MiB here, while the
# reclaimed loop stays within a few MiB of C. 64 MiB above C rejects the leak
# without depending on allocator or page-size noise.
LIMIT_KB=$((C_KB + 65536))
echo "llvm-mem: peak RSS C ${C_KB} KiB vs LLVM ${LL_KB} KiB (limit ${LIMIT_KB} KiB)"
if [ "$LL_KB" -gt "$LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM peak RSS ${LL_KB} KiB exceeds limit ${LIMIT_KB} KiB" >&2
    exit 1
fi
# Worker arena teardown: each parallel statement spawns workers that allocate
# bump-backed arrays (no loop-scratch region because of the inout call);
# leaked owner blocks show up as hundreds of MiB RSS across the outer loop,
# while teardown keeps RSS near C.
mkdir -p "$T/wdir"
cat > "$T/wdir/workers.ty" <<'TY'
fn add1(v: inout int) -> int:
    v += 1
    return v
fn mk(n: int, k: int) -> [int]:
    xs := []int
    z := 0
    for i := 0; i < n; i += 1:
        z = add1(&z)
        push(xs, i + k + z)
    return xs
fn main():
    total := 0
    for k in 0..<24:
        acc := 0
        parallel(8) for i in 0..<32:
            xs := mk(60000, i)
            v := 0
            v = add1(&v)
            acc += len(xs) + v + xs[59999] % 3
        total += acc
    println(str(total))

TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/workers.ty" -o "$T/wc" >"$T/wc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/workers.ty" -o "$T/wll" >"$T/wll.build" 2>&1; then
    echo "FAIL llvm-mem: worker fixture build failed" >&2
    cat "$T/wc.build" "$T/wll.build" >&2
    exit 1
fi
CW_KB=$(rss_kb "$T/wc" wc)
LW_KB=$(rss_kb "$T/wll" wll)
if ! cmp -s "$T/wc.out" "$T/wll.out"; then
    echo "FAIL llvm-mem: worker output parity mismatch" >&2
    exit 1
fi
WLIMIT_KB=$((CW_KB + 65536))
echo "llvm-mem: worker peak RSS C ${CW_KB} KiB vs LLVM ${LW_KB} KiB (limit ${WLIMIT_KB} KiB)"
if [ "$LW_KB" -gt "$WLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM worker peak RSS ${LW_KB} KiB exceeds limit ${WLIMIT_KB} KiB" >&2
    exit 1
fi
# Spawn task teardown: tame scalar-returning spawns track owned blocks and
# hand them to the task handle so wait frees them after reading the result;
# leaking them would hold hundreds of MiB across the outer loop.
cat > "$T/wdir/tasks.ty" <<'TY'
fn add1(v: inout int) -> int:
    v += 1
    return v
fn make(n: int, k: int) -> [int]:
    xs := []int
    z := 0
    for i := 0; i < n; i += 1:
        z = add1(&z)
        push(xs, i + k + z)
    return xs
fn work(k: int) -> int:
    xs := make(60000, k)
    v := 0
    v = add1(&v)
    return len(xs) + v + xs[59999] % 3
fn main():
    total := 0
    for r in 0..<24:
        t0 := spawn work(0)
        t1 := spawn work(1)
        t2 := spawn work(2)
        t3 := spawn work(3)
        t4 := spawn work(4)
        t5 := spawn work(5)
        t6 := spawn work(6)
        t7 := spawn work(7)
        total += wait(t0) + wait(t1) + wait(t2) + wait(t3) + wait(t4) + wait(t5) + wait(t6) + wait(t7)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tasks.ty" -o "$T/tc" >"$T/tc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tasks.ty" -o "$T/tll" >"$T/tll.build" 2>&1; then
    echo "FAIL llvm-mem: task fixture build failed" >&2
    cat "$T/tc.build" "$T/tll.build" >&2
    exit 1
fi
CT_KB=$(rss_kb "$T/tc" tc)
LT_KB=$(rss_kb "$T/tll" tll)
if ! cmp -s "$T/tc.out" "$T/tll.out"; then
    echo "FAIL llvm-mem: task output parity mismatch" >&2
    exit 1
fi
TLIMIT_KB=$((CT_KB + 65536))
echo "llvm-mem: task peak RSS C ${CT_KB} KiB vs LLVM ${LT_KB} KiB (limit ${TLIMIT_KB} KiB)"
if [ "$LT_KB" -gt "$TLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM task peak RSS ${LT_KB} KiB exceeds limit ${TLIMIT_KB} KiB" >&2
    exit 1
fi
# Function-level scratch region: a scalar-returning allocating function resets
# its bump region on return, so repeated calls that build small (<1 MiB) arrays
# do not accumulate bump blocks across the outer loop.
cat > "$T/wdir/funcs.ty" <<'TY'
fn add1(v: inout int) -> int:
    v += 1
    return v
fn make(n: int, k: int) -> [int]:
    xs := []int
    z := 0
    for i := 0; i < n; i += 1:
        z = add1(&z)
        push(xs, i + k + z)
    return xs
fn work(k: int) -> int:
    xs := make(60000, k)
    v := 0
    v = add1(&v)
    return len(xs) + v + xs[59999] % 3
fn main():
    total := 0
    for r in 0..<240:
        total += work(r)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/funcs.ty" -o "$T/fc" >"$T/fc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/funcs.ty" -o "$T/fll" >"$T/fll.build" 2>&1; then
    echo "FAIL llvm-mem: fn-region fixture build failed" >&2
    cat "$T/fc.build" "$T/fll.build" >&2
    exit 1
fi
CF_KB=$(rss_kb "$T/fc" fc)
LF_KB=$(rss_kb "$T/fll" fll)
if ! cmp -s "$T/fc.out" "$T/fll.out"; then
    echo "FAIL llvm-mem: fn-region output parity mismatch" >&2
    exit 1
fi
FLIMIT_KB=$((CF_KB + 65536))
echo "llvm-mem: fn-region peak RSS C ${CF_KB} KiB vs LLVM ${LF_KB} KiB (limit ${FLIMIT_KB} KiB)"
if [ "$LF_KB" -gt "$FLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fn-region peak RSS ${LF_KB} KiB exceeds limit ${FLIMIT_KB} KiB" >&2
    exit 1
fi
# Map side-index regions: small int/string map side-index tables live in the
# bump allocator, so map literals built inside a loop reclaim their tables with
# the loop/call region instead of leaking per-map calloc tables (old path RSS
# ~126 MiB for this fixture).
cat > "$T/wdir/maps.ty" <<'TY'
fn main():
    total := 0
    for r in 0..<80000:
        m := [0: r + 0, 1: r + 1, 2: r + 2, 3: r + 3, 4: r + 4, 5: r + 5, 6: r + 6, 7: r + 7, 8: r + 8, 9: r + 9, 10: r + 10, 11: r + 11, 12: r + 12, 13: r + 13, 14: r + 14, 15: r + 15, 16: r + 16, 17: r + 17, 18: r + 18, 19: r + 19, 20: r + 20, 21: r + 21, 22: r + 22, 23: r + 23, 24: r + 24, 25: r + 25, 26: r + 26, 27: r + 27, 28: r + 28, 29: r + 29, 30: r + 30, 31: r + 31, 32: r + 32, 33: r + 33, 34: r + 34, 35: r + 35, 36: r + 36, 37: r + 37, 38: r + 38, 39: r + 39, 40: r + 40, 41: r + 41, 42: r + 42, 43: r + 43, 44: r + 44, 45: r + 45, 46: r + 46, 47: r + 47]
        sm := ["k0": r + 0, "k1": r + 1, "k2": r + 2, "k3": r + 3, "k4": r + 4, "k5": r + 5, "k6": r + 6, "k7": r + 7, "k8": r + 8, "k9": r + 9, "k10": r + 10, "k11": r + 11, "k12": r + 12, "k13": r + 13, "k14": r + 14, "k15": r + 15, "k16": r + 16, "k17": r + 17, "k18": r + 18, "k19": r + 19, "k20": r + 20, "k21": r + 21, "k22": r + 22, "k23": r + 23]
        total += m.get(0, 0) + m.get(47, 0) + sm.get("k0", 0) + sm.get("k23", 0)
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maps.ty" -o "$T/mc" >"$T/mc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maps.ty" -o "$T/mll" >"$T/mll.build" 2>&1; then
    echo "FAIL llvm-mem: map fixture build failed" >&2
    cat "$T/mc.build" "$T/mll.build" >&2
    exit 1
fi
CM_KB=$(rss_kb "$T/mc" mc)
LM_KB=$(rss_kb "$T/mll" mll)
if ! cmp -s "$T/mc.out" "$T/mll.out"; then
    echo "FAIL llvm-mem: map output parity mismatch" >&2
    exit 1
fi
MLIMIT_KB=$((CM_KB + 65536))
echo "llvm-mem: map peak RSS C ${CM_KB} KiB vs LLVM ${LM_KB} KiB (limit ${MLIMIT_KB} KiB)"
if [ "$LM_KB" -gt "$MLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM map peak RSS ${LM_KB} KiB exceeds limit ${MLIMIT_KB} KiB" >&2
    exit 1
fi
# Function-region escape reclamation: promoted outer map writes inside a
# scalar-returning function allocate in escape blocks; fnreg pop returns those
# blocks to the pool so repeated calls stay bounded (old path leaked ~139 MiB).
cat > "$T/wdir/esc_maps.ty" <<'TY'
fn work(k: int) -> int:
    m := []int: int
    for i in 0..<1500:
        m[i] = i * 3 + k
    acc := 0
    for i in 0..<1500:
        acc += m.get(i, 0)
    sm := []string: int
    for i in 0..<300:
        sm["k" + str(i)] = i + k
    sacc := 0
    for i in 0..<300:
        sacc += sm.get("k" + str(i), 0)
    return (acc + sacc) % 1000003
fn main():
    total := 0
    for r in 0..<3000:
        total += work(r)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/esc_maps.ty" -o "$T/ec" >"$T/ec.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/esc_maps.ty" -o "$T/ell" >"$T/ell.build" 2>&1; then
    echo "FAIL llvm-mem: esc-map fixture build failed" >&2
    cat "$T/ec.build" "$T/ell.build" >&2
    exit 1
fi
CE_KB=$(rss_kb "$T/ec" ec)
LE_KB=$(rss_kb "$T/ell" ell)
if ! cmp -s "$T/ec.out" "$T/ell.out"; then
    echo "FAIL llvm-mem: esc-map output parity mismatch" >&2
    exit 1
fi
ELIMIT_KB=$((CE_KB + 65536))
echo "llvm-mem: esc-map peak RSS C ${CE_KB} KiB vs LLVM ${LE_KB} KiB (limit ${ELIMIT_KB} KiB)"
if [ "$LE_KB" -gt "$ELIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM esc-map peak RSS ${LE_KB} KiB exceeds limit ${ELIMIT_KB} KiB" >&2
    exit 1
fi
# Closure environments in function regions: local non-escaping closures in a
# scalar-returning function are reclaimed at function exit (old path leaked
# ~98 MiB across the loop).
cat > "$T/wdir/closures.ty" <<'TY'
fn work(n: int) -> int:
    f := fn(x: int) -> int: x + n
    g := f
    s := "cap-" + str(n)
    h := fn(x: int) -> int: (x * 2) + len(s)
    return f(3) + g(4) + h(5)
fn main():
    total := 0
    for r in 0..<1200000:
        total += work(r)
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closures.ty" -o "$T/cc" >"$T/cc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closures.ty" -o "$T/cll" >"$T/cll.build" 2>&1; then
    echo "FAIL llvm-mem: closure fixture build failed" >&2
    cat "$T/cc.build" "$T/cll.build" >&2
    exit 1
fi
CCL_KB=$(rss_kb "$T/cc" cc)
LC_KB=$(rss_kb "$T/cll" cll)
if ! cmp -s "$T/cc.out" "$T/cll.out"; then
    echo "FAIL llvm-mem: closure output parity mismatch" >&2
    exit 1
fi
CLIMIT_KB=$((CCL_KB + 65536))
echo "llvm-mem: closure peak RSS C ${CCL_KB} KiB vs LLVM ${LC_KB} KiB (limit ${CLIMIT_KB} KiB)"
if [ "$LC_KB" -gt "$CLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closure peak RSS ${LC_KB} KiB exceeds limit ${CLIMIT_KB} KiB" >&2
    exit 1
fi
# Block-level scratch region: a block-local string/array in a heap-returning
# function is reclaimed at block exit (old path leaked ~115 MiB here).
cat > "$T/wdir/block.ty" <<'TY'
fn work(n: int, sink: inout int) -> string:
    if n > 0:
        tmp := "abcde" + str(n) + str(n * 2)
        ys := [n, n + 1, n + 2, n + 3, n + 4, n + 5, n + 6, n + 7, n + 8, n + 9]
        sink += len(tmp) + ys[0] + ys[9]
    return "ok"
fn main():
    sink := 0
    total := 0
    for r in 0..<800000:
        s := work(r, &sink)
        total += len(s)
    println(str(sink % 1000003) + " " + str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/block.ty" -o "$T/bc" >"$T/bc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/block.ty" -o "$T/bll" >"$T/bll.build" 2>&1; then
    echo "FAIL llvm-mem: block fixture build failed" >&2
    cat "$T/bc.build" "$T/bll.build" >&2
    exit 1
fi
CB_KB=$(rss_kb "$T/bc" bc)
LB_KB=$(rss_kb "$T/bll" bll)
if ! cmp -s "$T/bc.out" "$T/bll.out"; then
    echo "FAIL llvm-mem: block output parity mismatch" >&2
    exit 1
fi
BLIMIT_KB=$((CB_KB + 65536))
echo "llvm-mem: block peak RSS C ${CB_KB} KiB vs LLVM ${LB_KB} KiB (limit ${BLIMIT_KB} KiB)"
if [ "$LB_KB" -gt "$BLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM block peak RSS ${LB_KB} KiB exceeds limit ${BLIMIT_KB} KiB" >&2
    exit 1
fi
# Closures in loop scratch: local closures called inside a loop let the loop
# reset reclaim their environments, captures and temporaries (old path leaked
# ~165 MiB across the loop).
cat > "$T/wdir/closure_loop.ty" <<'TY'
fn main():
    total := 0
    for i in 0..<800000:
        s := "c" + str(i)
        xs := [i, i + 1, i + 2, i + 3, i + 4, i + 5, i + 6, i + 7]
        f := fn(x: int) -> int: x + i + len(s) + xs[0] + xs[7]
        g := f
        total += f(1) + g(2)
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closure_loop.ty" -o "$T/clc" >"$T/clc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closure_loop.ty" -o "$T/clll" >"$T/clll.build" 2>&1; then
    echo "FAIL llvm-mem: closure-loop fixture build failed" >&2
    cat "$T/clc.build" "$T/clll.build" >&2
    exit 1
fi
CCL2_KB=$(rss_kb "$T/clc" clc)
LCL_KB=$(rss_kb "$T/clll" clll)
if ! cmp -s "$T/clc.out" "$T/clll.out"; then
    echo "FAIL llvm-mem: closure-loop output parity mismatch" >&2
    exit 1
fi
CLLIMIT_KB=$((CCL2_KB + 65536))
echo "llvm-mem: closure-loop peak RSS C ${CCL2_KB} KiB vs LLVM ${LCL_KB} KiB (limit ${CLLIMIT_KB} KiB)"
if [ "$LCL_KB" -gt "$CLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closure-loop peak RSS ${LCL_KB} KiB exceeds limit ${CLLIMIT_KB} KiB" >&2
    exit 1
fi
# Heap-returning small-allocation function region: make() builds temporary
# string/array storage and returns a short string; copy-out to the escape arena
# plus fnreg pop reclaims the temporaries (old path leaked ~88 MiB).
cat > "$T/wdir/heap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn make(n: int) -> string:
    tmp := "x" + str(n)
    xs := [n, n + 1, n + 2, n + 3, n + 4, n + 5, n + 6, n + 7]
    return tmp + ":" + str(xs[0] + xs[7])
fn main():
    sink := 0
    total := 0
    for r in 0..<600000:
        s := make(r)
        k := 0
        k = bump(&k)
        sink += k
        total += len(s)
    println(str(total % 1000003) + " " + str(sink))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/heap.ty" -o "$T/hc" >"$T/hc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/heap.ty" -o "$T/hll" >"$T/hll.build" 2>&1; then
    echo "FAIL llvm-mem: heap fixture build failed" >&2
    cat "$T/hc.build" "$T/hll.build" >&2
    exit 1
fi
CH_KB=$(rss_kb "$T/hc" hc)
LH_KB=$(rss_kb "$T/hll" hll)
if ! cmp -s "$T/hc.out" "$T/hll.out"; then
    echo "FAIL llvm-mem: heap output parity mismatch" >&2
    exit 1
fi
HLIMIT_KB=$((CH_KB + 65536))
echo "llvm-mem: heap peak RSS C ${CH_KB} KiB vs LLVM ${LH_KB} KiB (limit ${HLIMIT_KB} KiB)"
if [ "$LH_KB" -gt "$HLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM heap peak RSS ${LH_KB} KiB exceeds limit ${HLIMIT_KB} KiB" >&2
    exit 1
fi
# Closure-bearing heap-returning function region: local closure + array/string
# temps + returned string are reclaimed by fnreg plus escape copy-out (old path
# leaked ~88 MiB here).
cat > "$T/wdir/heap_closure.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn make(n: int) -> string:
    f := fn(x: int) -> int: x + n
    xs := [n, n + 1, n + 2, n + 3, n + 4, n + 5, n + 6, n + 7]
    return "c" + str(f(1)) + ":" + str(xs[0] + xs[7])
fn main():
    sink := 0
    total := 0
    for r in 0..<600000:
        s := make(r)
        k := 0
        k = bump(&k)
        sink += k
        total += len(s)
    println(str(total % 1000003) + " " + str(sink))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/heap_closure.ty" -o "$T/hcc" >"$T/hcc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/heap_closure.ty" -o "$T/hcll" >"$T/hcll.build" 2>&1; then
    echo "FAIL llvm-mem: heap-closure fixture build failed" >&2
    cat "$T/hcc.build" "$T/hcll.build" >&2
    exit 1
fi
CHC_KB=$(rss_kb "$T/hcc" hcc)
LHC_KB=$(rss_kb "$T/hcll" hcll)
if ! cmp -s "$T/hcc.out" "$T/hcll.out"; then
    echo "FAIL llvm-mem: heap-closure output parity mismatch" >&2
    exit 1
fi
HCLIMIT_KB=$((CHC_KB + 65536))
echo "llvm-mem: heap-closure peak RSS C ${CHC_KB} KiB vs LLVM ${LHC_KB} KiB (limit ${HCLIMIT_KB} KiB)"
if [ "$LHC_KB" -gt "$HCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM heap-closure peak RSS ${LHC_KB} KiB exceeds limit ${HCLIMIT_KB} KiB" >&2
    exit 1
fi
# Large map side-index (>1 MiB) in a function region: a 70k-entry map built
# without loop scratch (inout call disqualifies it) allocates its 2 MiB table
# on the bump path inside the fnreg and frees it with the call (old calloc path
# leaked ~96 MiB across the outer loop).
cat > "$T/wdir/bigmap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(k: int) -> int:
    m := []int: int
    z := 0
    for i in 0..<70000:
        z = bump(&z)
        m[i + k] = z
    acc := 0
    for i in 0..<70000:
        acc += m.get(i + k, 0)
    return acc % 1000003
fn main():
    total := 0
    for r in 0..<40:
        total += work(r)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/bigmap.ty" -o "$T/bmc" >"$T/bmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/bigmap.ty" -o "$T/bmll" >"$T/bmll.build" 2>&1; then
    echo "FAIL llvm-mem: bigmap fixture build failed" >&2
    cat "$T/bmc.build" "$T/bmll.build" >&2
    exit 1
fi
CBM_KB=$(rss_kb "$T/bmc" bmc)
LBM_KB=$(rss_kb "$T/bmll" bmll)
if ! cmp -s "$T/bmc.out" "$T/bmll.out"; then
    echo "FAIL llvm-mem: bigmap output parity mismatch" >&2
    exit 1
fi
BMLIMIT_KB=$((CBM_KB + 65536))
echo "llvm-mem: bigmap peak RSS C ${CBM_KB} KiB vs LLVM ${LBM_KB} KiB (limit ${BMLIMIT_KB} KiB)"
if [ "$LBM_KB" -gt "$BMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM bigmap peak RSS ${LBM_KB} KiB exceeds limit ${BMLIMIT_KB} KiB" >&2
    exit 1
fi
# In-place bump buffer growth: repeated pushes through an inout helper extend
# the top bump allocation in place instead of copying and abandoning every
# growth generation (old path ~84 MiB vs ~57 MiB here; C 6 MiB, limit 73.3 MiB).
cat > "$T/wdir/grow.ty" <<'TY'
fn put(xs: inout [int], v: int):
    push(xs, v)
fn main():
    total := 0
    for r in 0..<80:
        xs := []int
        for i in 0..<60000:
            put(&xs, i + r)
        total += len(xs) + xs[59999]
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/grow.ty" -o "$T/grc" >"$T/grc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/grow.ty" -o "$T/grll" >"$T/grll.build" 2>&1; then
    echo "FAIL llvm-mem: grow fixture build failed" >&2
    cat "$T/grc.build" "$T/grll.build" >&2
    exit 1
fi
CGR_KB=$(rss_kb "$T/grc" grc)
LGR_KB=$(rss_kb "$T/grll" grll)
if ! cmp -s "$T/grc.out" "$T/grll.out"; then
    echo "FAIL llvm-mem: grow output parity mismatch" >&2
    exit 1
fi
GLIMIT_KB=$((CGR_KB + 65536))
echo "llvm-mem: grow peak RSS C ${CGR_KB} KiB vs LLVM ${LGR_KB} KiB (limit ${GLIMIT_KB} KiB)"
if [ "$LGR_KB" -gt "$GLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM grow peak RSS ${LGR_KB} KiB exceeds limit ${GLIMIT_KB} KiB" >&2
    exit 1
fi
# Root-context map growth recycling: root map key/value buffers and arrays are
# malloc-backed with TyBufHdr so ty_buf_grow reallocs instead of abandoning
# bump generations; root side-index tables use calloc/free on rehash. 26 maps
# of 60k entries (no loop scratch due to inout bump) fit under the C+64 MiB
# bound (7.4 MiB now with loop-local destruction; ~61 MiB before it, ~174 MiB
# on the old path).
cat > "$T/wdir/mapgrow.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<26:
        z = bump(&z)
        m := []int: int
        for i in 0..<60000:
            z = bump(&z)
            m[i + r] = i
        total += len(m) + m.get(r, 0)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapgrow.ty" -o "$T/mgc" >"$T/mgc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapgrow.ty" -o "$T/mgll" >"$T/mgll.build" 2>&1; then
    echo "FAIL llvm-mem: mapgrow fixture build failed" >&2
    cat "$T/mgc.build" "$T/mgll.build" >&2
    exit 1
fi
CMG_KB=$(rss_kb "$T/mgc" mgc)
LMG_KB=$(rss_kb "$T/mgll" mgll)
if ! cmp -s "$T/mgc.out" "$T/mgll.out"; then
    echo "FAIL llvm-mem: mapgrow output parity mismatch" >&2
    exit 1
fi
MGLIMIT_KB=$((CMG_KB + 65536))
echo "llvm-mem: mapgrow peak RSS C ${CMG_KB} KiB vs LLVM ${LMG_KB} KiB (limit ${MGLIMIT_KB} KiB)"
if [ "$LMG_KB" -gt "$MGLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapgrow peak RSS ${LMG_KB} KiB exceeds limit ${MGLIMIT_KB} KiB" >&2
    exit 1
fi
# SoA root growth recycling: root SoA field buffers use malloc-backed headers
# so growth reallocs fields instead of abandoning bump prefixes (old ~123 MiB
# vs ~51 MiB; loop scratch disabled by inout bump).
cat > "$T/wdir/soagrow.ty" <<'TY'
struct Row:
    a: int
    b: int
    c: int
    d: int
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<25:
        z = bump(&z)
        ps := soa []Row
        for i in 0..<60000:
            z = bump(&z)
            push(ps, Row(i, i + 1, i + 2, i + 3))
        total += len(ps) + ps[59999].a
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/soagrow.ty" -o "$T/sgc" >"$T/sgc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/soagrow.ty" -o "$T/sgll" >"$T/sgll.build" 2>&1; then
    echo "FAIL llvm-mem: soagrow fixture build failed" >&2
    cat "$T/sgc.build" "$T/sgll.build" >&2
    exit 1
fi
CSG_KB=$(rss_kb "$T/sgc" sgc)
LSG_KB=$(rss_kb "$T/sgll" sgll)
if ! cmp -s "$T/sgc.out" "$T/sgll.out"; then
    echo "FAIL llvm-mem: soagrow output parity mismatch" >&2
    exit 1
fi
SGLIMIT_KB=$((CSG_KB + 65536))
echo "llvm-mem: soagrow peak RSS C ${CSG_KB} KiB vs LLVM ${LSG_KB} KiB (limit ${SGLIMIT_KB} KiB)"
if [ "$LSG_KB" -gt "$SGLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM soagrow peak RSS ${LSG_KB} KiB exceeds limit ${SGLIMIT_KB} KiB" >&2
    exit 1
fi
# Root-context map destructor on local overwrite: reassigning a root map
# frees its malloc-backed key/value buffers and calloc side index (old path
# leaked every overwritten map; absolute bound 64 MiB targets the destructor;
# C also leaks overwritten root maps so C+64 is not a useful bound here).
cat > "$T/wdir/mapdestroy.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    m := []int: int
    for r in 0..<40:
        z = bump(&z)
        m = []int: int
        for i in 0..<60000:
            z = bump(&z)
            m[i + r] = i
        total += len(m) + m.get(r, 0)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapdestroy.ty" -o "$T/mdc" >"$T/mdc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapdestroy.ty" -o "$T/mdll" >"$T/mdll.build" 2>&1; then
    echo "FAIL llvm-mem: mapdestroy fixture build failed" >&2
    cat "$T/mdc.build" "$T/mdll.build" >&2
    exit 1
fi
CMD_KB=$(rss_kb "$T/mdc" mdc)
LMD_KB=$(rss_kb "$T/mdll" mdll)
if ! cmp -s "$T/mdc.out" "$T/mdll.out"; then
    echo "FAIL llvm-mem: mapdestroy output parity mismatch" >&2
    exit 1
fi
MDLIMIT_KB=65536
echo "llvm-mem: mapdestroy peak RSS C ${CMD_KB} KiB vs LLVM ${LMD_KB} KiB (absolute limit ${MDLIMIT_KB} KiB)"
if [ "$LMD_KB" -gt "$MDLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapdestroy peak RSS ${LMD_KB} KiB exceeds limit ${MDLIMIT_KB} KiB" >&2
    exit 1
fi
# Root-context loop-local map destruction: a map declared with LET inside a
# loop body (no loop scratch because of an inout call) destroys the previous
# iteration's root map buffers before storing the fresh map, provided the
# slot is only touched through map index/len/get (no moves/captures/calls).
cat > "$T/wdir/maploop.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: int
        for i in 0..<60000:
            z = bump(&z)
            m[i + r] = i
        total += len(m) + m.get(r, 0)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maploop.ty" -o "$T/mlc" >"$T/mlc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maploop.ty" -o "$T/mlll" >"$T/mlll.build" 2>&1; then
    echo "FAIL llvm-mem: maploop fixture build failed" >&2
    cat "$T/mlc.build" "$T/mlll.build" >&2
    exit 1
fi
CML_KB=$(rss_kb "$T/mlc" mlc)
LML_KB=$(rss_kb "$T/mlll" mlll)
if ! cmp -s "$T/mlc.out" "$T/mlll.out"; then
    echo "FAIL llvm-mem: maploop output parity mismatch" >&2
    exit 1
fi
MLLIMIT_KB=$((CML_KB + 65536))
echo "llvm-mem: maploop peak RSS C ${CML_KB} KiB vs LLVM ${LML_KB} KiB (limit ${MLLIMIT_KB} KiB)"
if [ "$LML_KB" -gt "$MLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maploop peak RSS ${LML_KB} KiB exceeds limit ${MLLIMIT_KB} KiB" >&2
    exit 1
fi
# Nested/recursive map destruction: overwriting/loop-redeclaring an outer root
# map recursively destroys map-valued entries before freeing the outer key/val
# buffers; LET-destroy eligibility also accepts SET/constructor/push operands
# that clone (not last-use move) a map local. 40 outer maps x 10 inner 8k-entry
# maps: 17 MiB vs ~221 MiB before (C 6.1 MiB, limit 71.6 MiB).
cat > "$T/wdir/nestedmap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: [int: int]
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            m[j] = inner
        total += len(m) + len(m[0])
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/nestedmap.ty" -o "$T/nmc" >"$T/nmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/nestedmap.ty" -o "$T/nmll" >"$T/nmll.build" 2>&1; then
    echo "FAIL llvm-mem: nestedmap fixture build failed" >&2
    cat "$T/nmc.build" "$T/nmll.build" >&2
    exit 1
fi
CNM_KB=$(rss_kb "$T/nmc" nmc)
LNM_KB=$(rss_kb "$T/nmll" nmll)
if ! cmp -s "$T/nmc.out" "$T/nmll.out"; then
    echo "FAIL llvm-mem: nestedmap output parity mismatch" >&2
    exit 1
fi
NMLIMIT_KB=$((CNM_KB + 65536))
echo "llvm-mem: nestedmap peak RSS C ${CNM_KB} KiB vs LLVM ${LNM_KB} KiB (limit ${NMLIMIT_KB} KiB)"
if [ "$LNM_KB" -gt "$NMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM nestedmap peak RSS ${LNM_KB} KiB exceeds limit ${NMLIMIT_KB} KiB" >&2
    exit 1
fi
# Loop-exit map cleanup: eligible loop-body map locals (not scratch) are
# destroyed/zeroed at the loop post and done blocks, so the last iteration's
# map is released when leaving the loop (normal exit, continue or break).
# work(z: inout int) builds 10 loop-local 60k-entry maps and main calls it 40
# times; inout param disables function scratch so root maps would otherwise
# leak one per call: ~7.1 MiB vs ~83.3 MiB before (C 5.2 MiB, limit 69.2 MiB).
cat > "$T/wdir/loopexit.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    total := 0
    for r in 0..<10:
        z = bump(&z)
        m := []int: int
        for i in 0..<60000:
            m[i + r] = i
        total += len(m)
    return total
fn main():
    z := 0
    total := 0
    for c in 0..<40:
        total += work(&z)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/loopexit.ty" -o "$T/lec" >"$T/lec.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/loopexit.ty" -o "$T/lell" >"$T/lell.build" 2>&1; then
    echo "FAIL llvm-mem: loopexit fixture build failed" >&2
    cat "$T/lec.build" "$T/lell.build" >&2
    exit 1
fi
CLE_KB=$(rss_kb "$T/lec" lec)
LLE_KB=$(rss_kb "$T/lell" lell)
if ! cmp -s "$T/lec.out" "$T/lell.out"; then
    echo "FAIL llvm-mem: loopexit output parity mismatch" >&2
    exit 1
fi
LELIMIT_KB=$((CLE_KB + 65536))
echo "llvm-mem: loopexit peak RSS C ${CLE_KB} KiB vs LLVM ${LLE_KB} KiB (limit ${LELIMIT_KB} KiB)"
if [ "$LLE_KB" -gt "$LELIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM loopexit peak RSS ${LLE_KB} KiB exceeds limit ${LELIMIT_KB} KiB" >&2
    exit 1
fi
# Function-exit map cleanup: top-level map locals with read-only/return-safe
# uses are destroyed on the final fall-through and on early returns before
# scope/arena pop. work(z: inout int) fills a top-level 60k-entry map in a loop
# and returns len(m); inout disables function scratch so each call would leak
# the root map: ~7.0 MiB vs ~83.1 MiB before (C 5.3 MiB, limit 69.3 MiB).
cat > "$T/wdir/fnexit.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    m := []int: int
    for i in 0..<60000:
        z = bump(&z)
        m[i] = i
    return len(m)
fn main():
    z := 0
    total := 0
    for c in 0..<40:
        total += work(&z)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fnexit.ty" -o "$T/fec" >"$T/fec.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fnexit.ty" -o "$T/fell" >"$T/fell.build" 2>&1; then
    echo "FAIL llvm-mem: fnexit fixture build failed" >&2
    cat "$T/fec.build" "$T/fell.build" >&2
    exit 1
fi
CFE_KB=$(rss_kb "$T/fec" fec)
LFE_KB=$(rss_kb "$T/fell" fell)
if ! cmp -s "$T/fec.out" "$T/fell.out"; then
    echo "FAIL llvm-mem: fnexit output parity mismatch" >&2
    exit 1
fi
FELIMIT_KB=$((CFE_KB + 65536))
echo "llvm-mem: fnexit peak RSS C ${CFE_KB} KiB vs LLVM ${LFE_KB} KiB (limit ${FELIMIT_KB} KiB)"
if [ "$LFE_KB" -gt "$FELIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fnexit peak RSS ${LFE_KB} KiB exceeds limit ${FELIMIT_KB} KiB" >&2
    exit 1
fi
# Deeper composite map value destruction: map-valued struct fields are
# recursively destroyed before the outer key/value buffers are freed.
# 40 outer map<int, Box(Box{m:[int:int], tag})> loops x 10 inner 8k-entry
# maps: ~6.9 MiB vs ~104 MiB before (C 5.7 MiB, limit 70.7 MiB).
cat > "$T/wdir/structmap.ty" <<'TY'
struct Box:
    m: [int: int]
    tag: int
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: Box
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            total += len(inner)
            m[j] = Box(inner, j)
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/structmap.ty" -o "$T/smc" >"$T/smc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/structmap.ty" -o "$T/smll" >"$T/smll.build" 2>&1; then
    echo "FAIL llvm-mem: structmap fixture build failed" >&2
    cat "$T/smc.build" "$T/smll.build" >&2
    exit 1
fi
CSM_KB=$(rss_kb "$T/smc" smc)
LSM_KB=$(rss_kb "$T/smll" smll)
if ! cmp -s "$T/smc.out" "$T/smll.out"; then
    echo "FAIL llvm-mem: structmap output parity mismatch" >&2
    exit 1
fi
SMLIMIT_KB=$((CSM_KB + 65536))
echo "llvm-mem: structmap peak RSS C ${CSM_KB} KiB vs LLVM ${LSM_KB} KiB (limit ${SMLIMIT_KB} KiB)"
if [ "$LSM_KB" -gt "$SMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM structmap peak RSS ${LSM_KB} KiB exceeds limit ${SMLIMIT_KB} KiB" >&2
    exit 1
fi
# Enum payload map-value destruction: non-inline Option/Result/enum cells are
# tag-checked and map-containing payloads recursively destroyed. 40 outer
# map<int, Option([int:int])> loops x 10 inner 8k-entry maps: ~6.7 MiB vs
# ~103.7 MiB before (C 6.0 MiB, limit 69.6 MiB).
cat > "$T/wdir/enummap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: Option([int: int])
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            total += len(inner)
            m[j] = Some(inner)
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/enummap.ty" -o "$T/emc" >"$T/emc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/enummap.ty" -o "$T/emll" >"$T/emll.build" 2>&1; then
    echo "FAIL llvm-mem: enummap fixture build failed" >&2
    cat "$T/emc.build" "$T/emll.build" >&2
    exit 1
fi
CEM_KB=$(rss_kb "$T/emc" emc)
LEM_KB=$(rss_kb "$T/emll" emll)
if ! cmp -s "$T/emc.out" "$T/emll.out"; then
    echo "FAIL llvm-mem: enummap output parity mismatch" >&2
    exit 1
fi
EMLIMIT_KB=$((CEM_KB + 65536))
echo "llvm-mem: enummap peak RSS C ${CEM_KB} KiB vs LLVM ${LEM_KB} KiB (limit ${EMLIMIT_KB} KiB)"
if [ "$LEM_KB" -gt "$EMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM enummap peak RSS ${LEM_KB} KiB exceeds limit ${EMLIMIT_KB} KiB" >&2
    exit 1
fi
# Array map-value destruction: array values are walked recursively (element
# maps destroyed) and their malloc-header data buffer released via
# ty_ll_buf_release. 40 outer map<int, [[int:int]]> loops with 10 inner
# 8k-entry map elements each: ~6.6 MiB vs ~104 MiB before (C 6.0 MiB, limit
# 69.6 MiB).
cat > "$T/wdir/arraymap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: [[int: int]]
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            total += len(inner)
            m[j] = [inner]
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arraymap.ty" -o "$T/amc" >"$T/amc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arraymap.ty" -o "$T/amll" >"$T/amll.build" 2>&1; then
    echo "FAIL llvm-mem: arraymap fixture build failed" >&2
    cat "$T/amc.build" "$T/amll.build" >&2
    exit 1
fi
CAM_KB=$(rss_kb "$T/amc" amc)
LAM_KB=$(rss_kb "$T/amll" amll)
if ! cmp -s "$T/amc.out" "$T/amll.out"; then
    echo "FAIL llvm-mem: arraymap output parity mismatch" >&2
    exit 1
fi
AMLIMIT_KB=$((CAM_KB + 65536))
echo "llvm-mem: arraymap peak RSS C ${CAM_KB} KiB vs LLVM ${LAM_KB} KiB (limit ${AMLIMIT_KB} KiB)"
if [ "$LAM_KB" -gt "$AMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arraymap peak RSS ${LAM_KB} KiB exceeds limit ${AMLIMIT_KB} KiB" >&2
    exit 1
fi
# Deeper array-element composite destruction: arrays of structs with map
# fields destroy each element's map before releasing the array buffer;
# self-recursive element types are skipped by the recursion guard to avoid
# code explosion. 40 outer map<int, [Box]> loops x 10 inner 8k-entry maps
# inside Box.m: ~6.7 MiB vs ~103.8 MiB before (C 5.7 MiB, limit 69.7 MiB).
cat > "$T/wdir/arrmapcomp.ty" <<'TY'
struct Box:
    m: [int: int]
    tag: int
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: [Box]
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            total += len(inner)
            m[j] = [Box(inner, j)]
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrmapcomp.ty" -o "$T/acc" >"$T/acc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrmapcomp.ty" -o "$T/acll" >"$T/acll.build" 2>&1; then
    echo "FAIL llvm-mem: arrmapcomp fixture build failed" >&2
    cat "$T/acc.build" "$T/acll.build" >&2
    exit 1
fi
CAC_KB=$(rss_kb "$T/acc" acc)
LAC_KB=$(rss_kb "$T/acll" acll)
if ! cmp -s "$T/acc.out" "$T/acll.out"; then
    echo "FAIL llvm-mem: arrmapcomp output parity mismatch" >&2
    exit 1
fi
ACLIMIT_KB=$((CAC_KB + 65536))
echo "llvm-mem: arrmapcomp peak RSS C ${CAC_KB} KiB vs LLVM ${LAC_KB} KiB (limit ${ACLIMIT_KB} KiB)"
if [ "$LAC_KB" -gt "$ACLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrmapcomp peak RSS ${LAC_KB} KiB exceeds limit ${ACLIMIT_KB} KiB" >&2
    exit 1
fi
# Recursive array-element destruction: composite destructors are emitted as
# per-type helper functions (@destroy_<n>) so recursive element types call
# back into their helper instead of inlining infinitely. 40 outer
# map<int, Node{m, kids:[Node]}> loops with parent/child 8k-entry maps:
# ~9.4 MiB vs ~106.8 MiB before (C 9.7 MiB, limit 74.4 MiB).
cat > "$T/wdir/recarraymap.ty" <<'TY'
struct Node:
    m: [int: int]
    kids: [Node]
    tag: int
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: Node
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            child_inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                child_inner[i] = i + r
            child := Node(child_inner, [], j)
            total += len(inner)
            m[j] = Node(inner, [child], r)
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/recarraymap.ty" -o "$T/rmc" >"$T/rmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/recarraymap.ty" -o "$T/rmll" >"$T/rmll.build" 2>&1; then
    echo "FAIL llvm-mem: recarraymap fixture build failed" >&2
    cat "$T/rmc.build" "$T/rmll.build" >&2
    exit 1
fi
CRM_KB=$(rss_kb "$T/rmc" rmc)
LRM_KB=$(rss_kb "$T/rmll" rmll)
if ! cmp -s "$T/rmc.out" "$T/rmll.out"; then
    echo "FAIL llvm-mem: recarraymap output parity mismatch" >&2
    exit 1
fi
RMLIMIT_KB=$((CRM_KB + 65536))
echo "llvm-mem: recarraymap peak RSS C ${CRM_KB} KiB vs LLVM ${LRM_KB} KiB (limit ${RMLIMIT_KB} KiB)"
if [ "$LRM_KB" -gt "$RMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM recarraymap peak RSS ${LRM_KB} KiB exceeds limit ${RMLIMIT_KB} KiB" >&2
    exit 1
fi
# len() of map-valued mapget/index reads: _map_len_read evaluates the raw
# map value and reads its length without the deep clone used by value
# contexts, so temporary map clones are not leaked. 40 outer loops x 10
# inner 8k-entry maps read via len(m[j]) and len(m.get(...)): ~6.9 MiB vs
# ~206 MiB before (C 5.9 MiB, limit 71.4 MiB).
cat > "$T/wdir/maplen.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<40:
        z = bump(&z)
        m := []int: [int: int]
        for j in 0..<10:
            z = bump(&z)
            inner := []int: int
            for i in 0..<8000:
                z = bump(&z)
                inner[i] = i
            total += len(inner)
            m[j] = inner
        for j in 0..<10:
            z = bump(&z)
            total += len(m[j]) + len(m.get(j, []int: int))
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maplen.ty" -o "$T/mlc" >"$T/mlc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maplen.ty" -o "$T/mlll" >"$T/mlll.build" 2>&1; then
    echo "FAIL llvm-mem: maplen fixture build failed" >&2
    cat "$T/mlc.build" "$T/mlll.build" >&2
    exit 1
fi
CMLN_KB=$(rss_kb "$T/mlc" mlc)
LMLN_KB=$(rss_kb "$T/mlll" mlll)
if ! cmp -s "$T/mlc.out" "$T/mlll.out"; then
    echo "FAIL llvm-mem: maplen output parity mismatch" >&2
    exit 1
fi
MLNLIMIT_KB=$((CMLN_KB + 65536))
echo "llvm-mem: maplen peak RSS C ${CMLN_KB} KiB vs LLVM ${LMLN_KB} KiB (limit ${MLNLIMIT_KB} KiB)"
if [ "$LMLN_KB" -gt "$MLNLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maplen peak RSS ${LMLN_KB} KiB exceeds limit ${MLNLIMIT_KB} KiB" >&2
    exit 1
fi
# Local array cleanup: eligible array locals (push/len/index uses, no
# overwrites/slices/moves) are zero-initialized and destroyed via
# _owned_destroy_slot/_arr_destroy_slot_addr (release data buffer, destroy
# map elements) at loop post/done and function exit/early returns.
# Loop-local arrays: 20 outer x 10 inner 60k-int arrays: ~4.0 MiB vs ~96.4
# MiB before (C 2.5 MiB, limit 66.0 MiB).
cat > "$T/wdir/arrloop.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<20:
        z = bump(&z)
        for j in 0..<10:
            z = bump(&z)
            a: [int] = []
            for i in 0..<60000:
                z = bump(&z)
                push(a, i + r)
            total += len(a)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrloop.ty" -o "$T/alpc" >"$T/alpc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrloop.ty" -o "$T/alpll" >"$T/alpll.build" 2>&1; then
    echo "FAIL llvm-mem: arrloop fixture build failed" >&2
    cat "$T/alpc.build" "$T/alpll.build" >&2
    exit 1
fi
CALP_KB=$(rss_kb "$T/alpc" alpc)
LALP_KB=$(rss_kb "$T/alpll" alpll)
if ! cmp -s "$T/alpc.out" "$T/alpll.out"; then
    echo "FAIL llvm-mem: arrloop output parity mismatch" >&2
    exit 1
fi
ALPLIMIT_KB=$((CALP_KB + 65536))
echo "llvm-mem: arrloop peak RSS C ${CALP_KB} KiB vs LLVM ${LALP_KB} KiB (limit ${ALPLIMIT_KB} KiB)"
if [ "$LALP_KB" -gt "$ALPLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrloop peak RSS ${LALP_KB} KiB exceeds limit ${ALPLIMIT_KB} KiB" >&2
    exit 1
fi
# Function-exit array cleanup: work(z: inout int) builds a top-level
# 300k-int array in a loop and main calls it 40 times (inout disables function
# scratch): ~5.9 MiB vs ~95.4 MiB before (C 4.6 MiB, limit 68.6 MiB).
cat > "$T/wdir/arrfnexit.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(z: inout int) -> int:
    a: [int] = []
    for i in 0..<300000:
        z = bump(&z)
        push(a, i)
    return len(a)
fn main():
    z := 0
    total := 0
    for c in 0..<40:
        total += work(&z)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrfnexit.ty" -o "$T/afc" >"$T/afc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrfnexit.ty" -o "$T/afll" >"$T/afll.build" 2>&1; then
    echo "FAIL llvm-mem: arrfnexit fixture build failed" >&2
    cat "$T/afc.build" "$T/afll.build" >&2
    exit 1
fi
CAF_KB=$(rss_kb "$T/afc" afc)
LAF_KB=$(rss_kb "$T/afll" afll)
if ! cmp -s "$T/afc.out" "$T/afll.out"; then
    echo "FAIL llvm-mem: arrfnexit output parity mismatch" >&2
    exit 1
fi
AFLIMIT_KB=$((CAF_KB + 65536))
echo "llvm-mem: arrfnexit peak RSS C ${CAF_KB} KiB vs LLVM ${LAF_KB} KiB (limit ${AFLIMIT_KB} KiB)"
if [ "$LAF_KB" -gt "$AFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrfnexit peak RSS ${LAF_KB} KiB exceeds limit ${AFLIMIT_KB} KiB" >&2
    exit 1
fi
# Map copy-on-write snapshots: map value copies retain the descriptor; a
# mutation checks the refcount and detaches through @map_<n>_detach only when
# shared. 40 id(m) snapshots of a 60k-entry map plus one mutation: ~8.9 MiB
# vs ~83.8 MiB deep-copy snapshots before (absolute limit 64 MiB; C deep-copies
# too at ~64.5 MiB).
{
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn id(x: [int: int]) -> [int: int]:\n    return x\n'
    printf 'fn main():\n    z := 0\n    m := []int: int\n'
    printf '    for i in 0..<60000:\n        z = bump(&z)\n        m[i] = i\n'
    printf '    m[7] = 7\n'
    i=0
    while [ "$i" -lt 40 ]; do
        printf '    s%s := id(m)\n' "$i"
        i=$((i + 1))
    done
    printf '    total := 0'
    i=0
    while [ "$i" -lt 40 ]; do
        printf ' + len(s%s)' "$i"
        i=$((i + 1))
    done
    printf '\n    s0[7] = 999\n'
    printf '    total += s0.get(7, 0) + m.get(7, 0)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/cowmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/cowmap.ty" -o "$T/cwc" >"$T/cwc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/cowmap.ty" -o "$T/cwll" >"$T/cwll.build" 2>&1; then
    echo "FAIL llvm-mem: cowmap fixture build failed" >&2
    cat "$T/cwc.build" "$T/cwll.build" >&2
    exit 1
fi
CCW_KB=$(rss_kb "$T/cwc" cwc)
LCW_KB=$(rss_kb "$T/cwll" cwll)
if ! cmp -s "$T/cwc.out" "$T/cwll.out"; then
    echo "FAIL llvm-mem: cowmap output parity mismatch" >&2
    exit 1
fi
CWLIMIT_KB=65536
echo "llvm-mem: cowmap peak RSS C ${CCW_KB} KiB vs LLVM ${LCW_KB} KiB (absolute limit ${CWLIMIT_KB} KiB)"
if [ "$LCW_KB" -gt "$CWLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM cowmap peak RSS ${LCW_KB} KiB exceeds limit ${CWLIMIT_KB} KiB" >&2
    exit 1
fi
# Closure environment reclamation: eligible closure locals (CALLVAL callee
# only, scalar/string/ptr captures) are zero-initialized and release their
# untracked malloc-header env block via _clos_destroy_slot_addr at loop
# post/done and function exit/early returns. 3M loop iterations creating a
# 4-capture closure with loop scratch disabled by inout bump: ~4.0 MiB vs
# ~94.1 MiB before (C 1.9 MiB, limit 66.0 MiB).
cat > "$T/wdir/closenv.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for i in 0..<3000000:
        z = bump(&z)
        a := i + 1
        b := i + 2
        c := i + 3
        f := fn(x: int) -> int: x + i + a + b + c
        total += f(1) + f(2)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closenv.ty" -o "$T/cec" >"$T/cec.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closenv.ty" -o "$T/cell" >"$T/cell.build" 2>&1; then
    echo "FAIL llvm-mem: closenv fixture build failed" >&2
    cat "$T/cec.build" "$T/cell.build" >&2
    exit 1
fi
CCE_KB=$(rss_kb "$T/cec" cec)
LCE_KB=$(rss_kb "$T/cell" cell)
if ! cmp -s "$T/cec.out" "$T/cell.out"; then
    echo "FAIL llvm-mem: closenv output parity mismatch" >&2
    exit 1
fi
CELIMIT_KB=$((CCE_KB + 65536))
echo "llvm-mem: closenv peak RSS C ${CCE_KB} KiB vs LLVM ${LCE_KB} KiB (limit ${CELIMIT_KB} KiB)"
if [ "$LCE_KB" -gt "$CELIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closenv peak RSS ${LCE_KB} KiB exceeds limit ${CELIMIT_KB} KiB" >&2
    exit 1
fi
# Composite closure captures: eligible closure cleanup destroys captured
# heap resources from the env struct field(s) before releasing the env, and
# array locals captured directly by a closure clone into the env so the
# original array stays eligible for loop cleanup. 100 loops capturing a
# 60k-int array: ~3.8 MiB vs ~95.2 MiB before (C 3.5 MiB, limit 65.9 MiB).
cat > "$T/wdir/closcomp.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<100:
        z = bump(&z)
        a: [int] = []
        for i in 0..<60000:
            z = bump(&z)
            push(a, i)
        f := fn(x: int) -> int: x + len(a) + a[0] + a[59999]
        total += f(1) + f(2)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closcomp.ty" -o "$T/ccc" >"$T/ccc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closcomp.ty" -o "$T/ccill" >"$T/ccill.build" 2>&1; then
    echo "FAIL llvm-mem: closcomp fixture build failed" >&2
    cat "$T/ccc.build" "$T/ccill.build" >&2
    exit 1
fi
CCC_KB=$(rss_kb "$T/ccc" ccc)
LCC_KB=$(rss_kb "$T/ccill" ccill)
if ! cmp -s "$T/ccc.out" "$T/ccill.out"; then
    echo "FAIL llvm-mem: closcomp output parity mismatch" >&2
    exit 1
fi
CCCLIMIT_KB=$((CCC_KB + 65536))
echo "llvm-mem: closcomp peak RSS C ${CCC_KB} KiB vs LLVM ${LCC_KB} KiB (limit ${CCCLIMIT_KB} KiB)"
if [ "$LCC_KB" -gt "$CCCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closcomp peak RSS ${LCC_KB} KiB exceeds limit ${CCCLIMIT_KB} KiB" >&2
    exit 1
fi
# Copied closure environments: _clos_let_uses_ok allows a closure local
# copied via LET to another slot, provided the copy's uses are also only
# CALLVAL callee; only the creator slot owns/releases the env. A complex
# 16-capture lambda prevents LLVM from scalarizing the env allocation away.
# 600k loop iterations with f := closure; g := f; calls: ~3.7 MiB vs ~104.7
# MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    j=0
    while [ "$j" -lt 16 ]; do
        printf '        c%s := i + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '        f := fn(x: int) -> int: x'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 16 ]; do
            d=$(( (j + k) % 16 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n        g := f\n'
    printf '        total += f(1) + g(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/closcopy.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closcopy.ty" -o "$T/clsc" >"$T/clsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closcopy.ty" -o "$T/clsll" >"$T/clsll.build" 2>&1; then
    echo "FAIL llvm-mem: closcopy fixture build failed" >&2
    cat "$T/clsc.build" "$T/clsll.build" >&2
    exit 1
fi
CCSC_KB=$(rss_kb "$T/clsc" clsc)
LCSC_KB=$(rss_kb "$T/clsll" clsll)
if ! cmp -s "$T/clsc.out" "$T/clsll.out"; then
    echo "FAIL llvm-mem: closcopy output parity mismatch" >&2
    exit 1
fi
CLSCLIMIT_KB=$((CCSC_KB + 65536))
echo "llvm-mem: closcopy peak RSS C ${CCSC_KB} KiB vs LLVM ${LCSC_KB} KiB (limit ${CLSCLIMIT_KB} KiB)"
if [ "$LCSC_KB" -gt "$CLSCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closcopy peak RSS ${LCSC_KB} KiB exceeds limit ${CLSCLIMIT_KB} KiB" >&2
    exit 1
fi
# Escaping closure envs in map values: closure values carry refcounted env
# blocks; map destroy recursively releases fun values via @ty_ll_env_release.
# 20k loops x 100 closures stored in a map then map destroyed each loop:
# ~5.8 MiB vs ~131.0 MiB before (C 1.9 MiB, limit 65.9 MiB).
cat > "$T/wdir/envmap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<20000:
        z = bump(&z)
        m := []int: fn(int) -> int
        for j in 0..<100:
            z = bump(&z)
            a := r + j
            f := fn(x: int) -> int: x + r + a
            m[j] = f
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/envmap.ty" -o "$T/emc2" >"$T/emc2.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/envmap.ty" -o "$T/emll2" >"$T/emll2.build" 2>&1; then
    echo "FAIL llvm-mem: envmap fixture build failed" >&2
    cat "$T/emc2.build" "$T/emll2.build" >&2
    exit 1
fi
CEM2_KB=$(rss_kb "$T/emc2" emc2)
LEM2_KB=$(rss_kb "$T/emll2" emll2)
if ! cmp -s "$T/emc2.out" "$T/emll2.out"; then
    echo "FAIL llvm-mem: envmap output parity mismatch" >&2
    exit 1
fi
EM2LIMIT_KB=$((CEM2_KB + 65536))
echo "llvm-mem: envmap peak RSS C ${CEM2_KB} KiB vs LLVM ${LEM2_KB} KiB (limit ${EM2LIMIT_KB} KiB)"
if [ "$LEM2_KB" -gt "$EM2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM envmap peak RSS ${LEM2_KB} KiB exceeds limit ${EM2LIMIT_KB} KiB" >&2
    exit 1
fi
# Closure env finalizers: env_destroy_<lambda> destroys captured heap
# values when the last env reference is released (including container
# releases); 30 outer maps x 10 closures each capturing a 60k-int array:
# ~7.1 MiB vs ~141.6 MiB before (C 9.5 MiB, limit 74.6 MiB).
cat > "$T/wdir/envmapcomp.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<30:
        z = bump(&z)
        m := []int: fn(int) -> int
        for j in 0..<10:
            z = bump(&z)
            a: [int] = []
            for i in 0..<60000:
                z = bump(&z)
                push(a, i)
            f := fn(x: int) -> int: x + len(a) + a[0]
            m[j] = f
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/envmapcomp.ty" -o "$T/emcc" >"$T/emcc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/envmapcomp.ty" -o "$T/emccll" >"$T/emccll.build" 2>&1; then
    echo "FAIL llvm-mem: envmapcomp fixture build failed" >&2
    cat "$T/emcc.build" "$T/emccll.build" >&2
    exit 1
fi
CEMC_KB=$(rss_kb "$T/emcc" emcc)
LEMC_KB=$(rss_kb "$T/emccll" emccll)
if ! cmp -s "$T/emcc.out" "$T/emccll.out"; then
    echo "FAIL llvm-mem: envmapcomp output parity mismatch" >&2
    exit 1
fi
EMCLIMIT_KB=$((CEMC_KB + 65536))
echo "llvm-mem: envmapcomp peak RSS C ${CEMC_KB} KiB vs LLVM ${LEMC_KB} KiB (limit ${EMCLIMIT_KB} KiB)"
if [ "$LEMC_KB" -gt "$EMCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM envmapcomp peak RSS ${LEMC_KB} KiB exceeds limit ${EMCLIMIT_KB} KiB" >&2
    exit 1
fi
# Escaping closure environments from function returns: caller-local closure
# f := mk(i) now owns the returned env ref and cleanup releases it at loop
# exit; the finalizer (if any) runs on last release. Complex 16-capture
# lambda called twice prevents inlining/scalarization. 600k iterations:
# ~4.1 MiB vs ~104.4 MiB before (C 2.0 MiB, limit 66.1 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        f := mk(i)\n        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/closret.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/closret.ty" -o "$T/clrc" >"$T/clrc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/closret.ty" -o "$T/clrll" >"$T/clrll.build" 2>&1; then
    echo "FAIL llvm-mem: closret fixture build failed" >&2
    cat "$T/clrc.build" "$T/clrll.build" >&2
    exit 1
fi
CCR_KB=$(rss_kb "$T/clrc" clrc)
LCR_KB=$(rss_kb "$T/clrll" clrll)
if ! cmp -s "$T/clrc.out" "$T/clrll.out"; then
    echo "FAIL llvm-mem: closret output parity mismatch" >&2
    exit 1
fi
CRLIMIT_KB=$((CCR_KB + 65536))
echo "llvm-mem: closret peak RSS C ${CCR_KB} KiB vs LLVM ${LCR_KB} KiB (limit ${CRLIMIT_KB} KiB)"
if [ "$LCR_KB" -gt "$CRLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM closret peak RSS ${LCR_KB} KiB exceeds limit ${CRLIMIT_KB} KiB" >&2
    exit 1
fi
# Array locals of closure values: _owned_let_eligible allows arr locals
# whose element type is fun (closures retain refcounted envs; array destroy
# releases each element env then the data buffer). 20k loops x 100 closure
# elements: ~3.7 MiB vs ~189.1 MiB before (C 1.9 MiB, limit 65.9 MiB).
cat > "$T/wdir/arrenv.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for r in 0..<20000:
        z = bump(&z)
        arr: [fn(int) -> int] = []
        for j in 0..<100:
            z = bump(&z)
            v := r + j
            w := v + 1
            push(arr, fn(x: int) -> int: x + v + w)
        total += len(arr)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrenv.ty" -o "$T/aec" >"$T/aec.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrenv.ty" -o "$T/aell" >"$T/aell.build" 2>&1; then
    echo "FAIL llvm-mem: arrenv fixture build failed" >&2
    cat "$T/aec.build" "$T/aell.build" >&2
    exit 1
fi
CAE_KB=$(rss_kb "$T/aec" aec)
LAE_KB=$(rss_kb "$T/aell" aell)
if ! cmp -s "$T/aec.out" "$T/aell.out"; then
    echo "FAIL llvm-mem: arrenv output parity mismatch" >&2
    exit 1
fi
AELIMIT_KB=$((CAE_KB + 65536))
echo "llvm-mem: arrenv peak RSS C ${CAE_KB} KiB vs LLVM ${LAE_KB} KiB (limit ${AELIMIT_KB} KiB)"
if [ "$LAE_KB" -gt "$AELIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrenv peak RSS ${LAE_KB} KiB exceeds limit ${AELIMIT_KB} KiB" >&2
    exit 1
fi
# Struct locals holding closure fields: struct/tuple locals whose nested
# fields are only fun/scalar/string/ptr and whose LET RHS is NEW/TUPLE/CALL
# are zeroed and destroyed via _destroy_val, releasing closure envs.
# Factory returns Holder(f: fn, tag) with complex 16-capture lambda called
# twice per iteration, 600k iterations: ~3.7 MiB vs ~104.8 MiB before (C 2.2
# MiB, limit 66.2 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := mk(i)\n        total += h.f(1) + h.f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/holder.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/holder.ty" -o "$T/hdc" >"$T/hdc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/holder.ty" -o "$T/hdll" >"$T/hdll.build" 2>&1; then
    echo "FAIL llvm-mem: holder fixture build failed" >&2
    cat "$T/hdc.build" "$T/hdll.build" >&2
    exit 1
fi
CHD_KB=$(rss_kb "$T/hdc" hdc)
LHD_KB=$(rss_kb "$T/hdll" hdll)
if ! cmp -s "$T/hdc.out" "$T/hdll.out"; then
    echo "FAIL llvm-mem: holder output parity mismatch" >&2
    exit 1
fi
HDLIMIT_KB=$((CHD_KB + 65536))
echo "llvm-mem: holder peak RSS C ${CHD_KB} KiB vs LLVM ${LHD_KB} KiB (limit ${HDLIMIT_KB} KiB)"
if [ "$LHD_KB" -gt "$HDLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM holder peak RSS ${LHD_KB} KiB exceeds limit ${HDLIMIT_KB} KiB" >&2
    exit 1
fi
# Local Option/Result/enum closure payloads: enum/opt/res locals whose LET
# RHS is VARIANT/CALL and whose payloads are only fun/scalar/string/ptr (at
# least one fun) are cleanup-eligible; uses are restricted to tag/payload
# reads, and match-lowered copies are followed. Destroying the enum releases
# the payload closure env. Factory returns Option(fn) with a complex
# 16-capture lambda matched and called twice, 600k iterations: ~3.7 MiB cell-
# freed (~21.8 MiB with bump enum cells, ~121.9 MiB before payload cleanup;
# C 1.9 MiB, limit C+8 MiB).
{
    printf 'fn mk(n: int) -> Option(fn(int) -> int):\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Some(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ')\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        o := mk(i)\n        match o:\n'
    printf '            Some(f): total += f(1) + f(2)\n'
    printf '            None: total += 0\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/enumenv.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/enumenv.ty" -o "$T/enc" >"$T/enc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/enumenv.ty" -o "$T/enll" >"$T/enll.build" 2>&1; then
    echo "FAIL llvm-mem: enumenv fixture build failed" >&2
    cat "$T/enc.build" "$T/enll.build" >&2
    exit 1
fi
CEN_KB=$(rss_kb "$T/enc" enc)
LEN_KB=$(rss_kb "$T/enll" enll)
if ! cmp -s "$T/enc.out" "$T/enll.out"; then
    echo "FAIL llvm-mem: enumenv output parity mismatch" >&2
    exit 1
fi
ENLIMIT_KB=$((CEN_KB + 8192))
echo "llvm-mem: enumenv peak RSS C ${CEN_KB} KiB vs LLVM ${LEN_KB} KiB (limit ${ENLIMIT_KB} KiB)"
if [ "$LEN_KB" -gt "$ENLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM enumenv peak RSS ${LEN_KB} KiB exceeds limit ${ENLIMIT_KB} KiB" >&2
    exit 1
fi
# Nested-block locals: _collect_fn_map_exits now recurses through function
# body blocks (skipping loops, which collect their own locals), so an
# eligible closure/holder LET declared inside an if/match/nested block is
# destroyed at return/function exits too. Fixture declares f := mk(n) inside
# an if block in work(n) and returns f(1)+f(2), called 600k times: ~3.6 MiB
# vs ~104.4 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn work(n: int) -> int:\n    if n >= 0:\n'
    printf '        f := mk(n)\n        return f(1) + f(2)\n    return 0\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += work(i)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/blkenv.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/blkenv.ty" -o "$T/blkc" >"$T/blkc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/blkenv.ty" -o "$T/blkll" >"$T/blkll.build" 2>&1; then
    echo "FAIL llvm-mem: blkenv fixture build failed" >&2
    cat "$T/blkc.build" "$T/blkll.build" >&2
    exit 1
fi
CBK_KB=$(rss_kb "$T/blkc" blkc)
LBK_KB=$(rss_kb "$T/blkll" blkll)
if ! cmp -s "$T/blkc.out" "$T/blkll.out"; then
    echo "FAIL llvm-mem: blkenv output parity mismatch" >&2
    exit 1
fi
BKLIMIT_KB=$((CBK_KB + 65536))
echo "llvm-mem: blkenv peak RSS C ${CBK_KB} KiB vs LLVM ${LBK_KB} KiB (limit ${BKLIMIT_KB} KiB)"
if [ "$LBK_KB" -gt "$BKLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM blkenv peak RSS ${LBK_KB} KiB exceeds limit ${BKLIMIT_KB} KiB" >&2
    exit 1
fi
# Array-of-closure copies: arr LETs accept LOCAL alias copies and
# _arr_let_uses_ok follows copied-local uses; _borrow_safe is false for
# arrays with fun elements, so copies go through clone_<n>, whose element
# loop retains each closure env; both copies are cleanup-eligible and balance
# refs. Loop with a := [] + push(mk(i)), b := a, call both elements through
# both arrays, 600k iterations: ~3.7 MiB vs ~223.5 MiB before (C 2.0 MiB,
# limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a: [fn(int) -> int] = []\n        push(a, mk(i))\n'
    printf '        b := a\n'
    printf '        total += b[0](1) + b[0](2) + a[0](1) + a[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/arrcopy.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrcopy.ty" -o "$T/acc" >"$T/acc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrcopy.ty" -o "$T/acll" >"$T/acll.build" 2>&1; then
    echo "FAIL llvm-mem: arrcopy fixture build failed" >&2
    cat "$T/acc.build" "$T/acll.build" >&2
    exit 1
fi
CAC_KB=$(rss_kb "$T/acc" acc)
LAC_KB=$(rss_kb "$T/acll" acll)
if ! cmp -s "$T/acc.out" "$T/acll.out"; then
    echo "FAIL llvm-mem: arrcopy output parity mismatch" >&2
    exit 1
fi
ACLIMIT_KB=$((CAC_KB + 65536))
echo "llvm-mem: arrcopy peak RSS C ${CAC_KB} KiB vs LLVM ${LAC_KB} KiB (limit ${ACLIMIT_KB} KiB)"
if [ "$LAC_KB" -gt "$ACLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrcopy peak RSS ${LAC_KB} KiB exceeds limit ${ACLIMIT_KB} KiB" >&2
    exit 1
fi
# Arrays of closure-holder elements: arr LETs with element types accepted by
# _holder_ok/_holder_has_fun (struct/tuple/enum holders containing fun) are
# cleanup-eligible; array destroy runs _destroy_val over elements (releasing
# closure envs via destroy_<n>) before ty_ll_buf_release. Loop building
# arr := [Holder] + push(mk(i)) with complex 16-capture lambda, reading
# arr[0].f twice, 600k iterations: ~3.7 MiB vs ~205.0 MiB before (C 1.9 MiB,
# limit 65.9 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        arr: [Holder] = []\n        push(arr, mk(i))\n'
    printf '        total += arr[0].f(1) + arr[0].f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/arrholder.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrholder.ty" -o "$T/ahc" >"$T/ahc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrholder.ty" -o "$T/ahll" >"$T/ahll.build" 2>&1; then
    echo "FAIL llvm-mem: arrholder fixture build failed" >&2
    cat "$T/ahc.build" "$T/ahll.build" >&2
    exit 1
fi
CAH_KB=$(rss_kb "$T/ahc" ahc)
LAH_KB=$(rss_kb "$T/ahll" ahll)
if ! cmp -s "$T/ahc.out" "$T/ahll.out"; then
    echo "FAIL llvm-mem: arrholder output parity mismatch" >&2
    exit 1
fi
AHLIMIT_KB=$((CAH_KB + 65536))
echo "llvm-mem: arrholder peak RSS C ${CAH_KB} KiB vs LLVM ${LAH_KB} KiB (limit ${AHLIMIT_KB} KiB)"
if [ "$LAH_KB" -gt "$AHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrholder peak RSS ${LAH_KB} KiB exceeds limit ${AHLIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary closures from fresh callval callees: when a callval callee is a
# fresh expression (CALL/CLOSURE/MAPGET, _fresh_expr), the evaluated fn value
# owns an env ref; ty_ll_env_release runs after the indirect call, running
# the env finalizer/freeing the temp. Fixture calls mk(i)(1)+mk(i)(2)
# directly on factory results, 600k iterations: ~3.7 MiB vs ~205.0 MiB before
# (C 2.0 MiB, limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += mk(i)(1) + mk(i)(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/calltmp.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/calltmp.ty" -o "$T/ctc" >"$T/ctc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/calltmp.ty" -o "$T/ctll" >"$T/ctll.build" 2>&1; then
    echo "FAIL llvm-mem: calltmp fixture build failed" >&2
    cat "$T/ctc.build" "$T/ctll.build" >&2
    exit 1
fi
CCT_KB=$(rss_kb "$T/ctc" ctc)
LCT_KB=$(rss_kb "$T/ctll" ctll)
if ! cmp -s "$T/ctc.out" "$T/ctll.out"; then
    echo "FAIL llvm-mem: calltmp output parity mismatch" >&2
    exit 1
fi
CTLIMIT_KB=$((CCT_KB + 65536))
echo "llvm-mem: calltmp peak RSS C ${CCT_KB} KiB vs LLVM ${LCT_KB} KiB (limit ${CTLIMIT_KB} KiB)"
if [ "$LCT_KB" -gt "$CTLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM calltmp peak RSS ${LCT_KB} KiB exceeds limit ${CTLIMIT_KB} KiB" >&2
    exit 1
fi
# Root-context map descriptor lifecycle: ty_ll_map_new allocates TyMapData in
# a malloc header (TY_BUF_MAGIC_M) in the root context and
# ty_ll_map_destroy frees it after buffers/side indexes; scratch/region
# descriptors stay bump-owned. Loop recreating a local map m := []int: int
# and writing m[0] 600k times: ~3.7 MiB vs ~93.8 MiB before (C 2.0 MiB,
# limit 66.0 MiB).
cat > "$T/wdir/mapdesc.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn main():
    z := 0
    total := 0
    for i in 0..<600000:
        z = bump(&z)
        m := []int: int
        m[0] = i
        total += len(m)
    println(str(total % 1000003) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapdesc.ty" -o "$T/mdc" >"$T/mdc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapdesc.ty" -o "$T/mdll" >"$T/mdll.build" 2>&1; then
    echo "FAIL llvm-mem: mapdesc fixture build failed" >&2
    cat "$T/mdc.build" "$T/mdll.build" >&2
    exit 1
fi
CMD3_KB=$(rss_kb "$T/mdc" mdc)
LMD3_KB=$(rss_kb "$T/mdll" mdll)
if ! cmp -s "$T/mdc.out" "$T/mdll.out"; then
    echo "FAIL llvm-mem: mapdesc output parity mismatch" >&2
    exit 1
fi
MD3LIMIT_KB=$((CMD3_KB + 65536))
echo "llvm-mem: mapdesc peak RSS C ${CMD3_KB} KiB vs LLVM ${LMD3_KB} KiB (limit ${MD3LIMIT_KB} KiB)"
if [ "$LMD3_KB" -gt "$MD3LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapdesc peak RSS ${LMD3_KB} KiB exceeds limit ${MD3LIMIT_KB} KiB" >&2
    exit 1
fi
# Map closure-holder value overwrite: when assigning a fresh RHS into a map
# index slot (INDEX with map subject) and the value type needs destruction,
# the existing slot value is loaded and destroyed via _destroy_val before
# the store (destroy_<n> releases the holder's closure env). Map outside the
# loop overwritten 600k times with fresh mk(i): ~4.0 MiB vs ~104.4 MiB
# before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: Holder\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n'
    printf '        total += m[0].f(1) + m[0].f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapover.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapover.ty" -o "$T/moc" >"$T/moc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapover.ty" -o "$T/moll" >"$T/moll.build" 2>&1; then
    echo "FAIL llvm-mem: mapover fixture build failed" >&2
    cat "$T/moc.build" "$T/moll.build" >&2
    exit 1
fi
CMO_KB=$(rss_kb "$T/moc" moc)
LMO_KB=$(rss_kb "$T/moll" moll)
if ! cmp -s "$T/moc.out" "$T/moll.out"; then
    echo "FAIL llvm-mem: mapover output parity mismatch" >&2
    exit 1
fi
MOLIMIT_KB=$((CMO_KB + 65536))
echo "llvm-mem: mapover peak RSS C ${CMO_KB} KiB vs LLVM ${LMO_KB} KiB (limit ${MOLIMIT_KB} KiB)"
if [ "$LMO_KB" -gt "$MOLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapover peak RSS ${LMO_KB} KiB exceeds limit ${MOLIMIT_KB} KiB" >&2
    exit 1
fi
# Map fun-value reads: a map index read of a fun value returns the loaded
# function value without the extra _clone_val env retain (consuming contexts
# like LET/return clone once; direct callval borrows the map's env while the
# map is alive). Together with mapover old-slot destruction this balances
# map-owned closure envs. Loop overwriting m[0] := mk(i) and calling
# m[0](1)+m[0](2), complex 16-capture lambda, 600k iterations: ~3.7 MiB vs
# ~104.8 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n        total += m[0](1) + m[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapfun.ty" -o "$T/mfc" >"$T/mfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapfun.ty" -o "$T/mfll" >"$T/mfll.build" 2>&1; then
    echo "FAIL llvm-mem: mapfun fixture build failed" >&2
    cat "$T/mfc.build" "$T/mfll.build" >&2
    exit 1
fi
CMF_KB=$(rss_kb "$T/mfc" mfc)
LMF_KB=$(rss_kb "$T/mfll" mfll)
if ! cmp -s "$T/mfc.out" "$T/mfll.out"; then
    echo "FAIL llvm-mem: mapfun output parity mismatch" >&2
    exit 1
fi
MFLIMIT_KB=$((CMF_KB + 65536))
echo "llvm-mem: mapfun peak RSS C ${CMF_KB} KiB vs LLVM ${LMF_KB} KiB (limit ${MFLIMIT_KB} KiB)"
if [ "$LMF_KB" -gt "$MFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapfun peak RSS ${LMF_KB} KiB exceeds limit ${MFLIMIT_KB} KiB" >&2
    exit 1
fi
# Fun locals bound from indexed containers: fun LETs whose RHS is INDEX are
# cleanup-eligible (LET clones once via _clone_val so the local owns its env
# ref, and _clos_let_uses_ok permits direct callval uses). Loop overwriting
# m[0] := mk(i), binding f := m[0], then calling f(1)+f(2), complex
# 16-capture lambda, 600k iterations: ~3.7 MiB vs ~104.1 MiB before (C 2.0
# MiB, limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n        f := m[0]\n'
    printf '        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/indexfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/indexfun.ty" -o "$T/ifc" >"$T/ifc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/indexfun.ty" -o "$T/ifll" >"$T/ifll.build" 2>&1; then
    echo "FAIL llvm-mem: indexfun fixture build failed" >&2
    cat "$T/ifc.build" "$T/ifll.build" >&2
    exit 1
fi
CIF_KB=$(rss_kb "$T/ifc" ifc)
LIF_KB=$(rss_kb "$T/ifll" ifll)
if ! cmp -s "$T/ifc.out" "$T/ifll.out"; then
    echo "FAIL llvm-mem: indexfun output parity mismatch" >&2
    exit 1
fi
IFLIMIT_KB=$((CIF_KB + 65536))
echo "llvm-mem: indexfun peak RSS C ${CIF_KB} KiB vs LLVM ${LIF_KB} KiB (limit ${IFLIMIT_KB} KiB)"
if [ "$LIF_KB" -gt "$IFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM indexfun peak RSS ${LIF_KB} KiB exceeds limit ${IFLIMIT_KB} KiB" >&2
    exit 1
fi
# Map closure-holder updates with non-fresh local RHS: when the RHS is a
# last-use LOCAL whose LET initializer is fresh (_slot_fresh_let; e.g.
# h := mk(i) then m[0] = h), ownership of h's env moves into the map slot
# and the old slot value is destroyed via _destroy_val before the store.
# Loop overwriting m[0] with fresh local Holder h, 600k iterations: ~3.7 MiB
# vs ~104.5 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: Holder\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := mk(i)\n        m[0] = h\n'
    printf '        total += m[0].f(1) + m[0].f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/maprhs.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maprhs.ty" -o "$T/mrc" >"$T/mrc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maprhs.ty" -o "$T/mrll" >"$T/mrll.build" 2>&1; then
    echo "FAIL llvm-mem: maprhs fixture build failed" >&2
    cat "$T/mrc.build" "$T/mrll.build" >&2
    exit 1
fi
CMR_KB=$(rss_kb "$T/mrc" mrc)
LMR_KB=$(rss_kb "$T/mrll" mrll)
if ! cmp -s "$T/mrc.out" "$T/mrll.out"; then
    echo "FAIL llvm-mem: maprhs output parity mismatch" >&2
    exit 1
fi
MRLIMIT_KB=$((CMR_KB + 65536))
echo "llvm-mem: maprhs peak RSS C ${CMR_KB} KiB vs LLVM ${LMR_KB} KiB (limit ${MRLIMIT_KB} KiB)"
if [ "$LMR_KB" -gt "$MRLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maprhs peak RSS ${LMR_KB} KiB exceeds limit ${MRLIMIT_KB} KiB" >&2
    exit 1
fi
# Struct holders with array-of-closure fields: _holder_ok/_holder_has_fun
# recurse through arr/fix/bnd element types, so a local Holder containing an
# array of fun is cleanup-eligible; _destroy_val walks the struct via
# destroy_<n>, destroys array elements (envs/finalizers) and releases the
# buffer. Factory returns Holder([complex 16-capture closure], n) read via
# h.a[0], 600k iterations: ~3.6 MiB vs ~104.8 MiB before (C 1.9 MiB, limit
# 65.9 MiB).
{
    printf 'struct Holder:\n    a: [fn(int) -> int]\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    f := fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n    return Holder([f], n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := mk(i)\n'
    printf '        total += h.a[0](1) + h.a[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/fieldarr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fieldarr.ty" -o "$T/fac" >"$T/fac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fieldarr.ty" -o "$T/fall" >"$T/fall.build" 2>&1; then
    echo "FAIL llvm-mem: fieldarr fixture build failed" >&2
    cat "$T/fac.build" "$T/fall.build" >&2
    exit 1
fi
CFA_KB=$(rss_kb "$T/fac" fac)
LFA_KB=$(rss_kb "$T/fall" fall)
if ! cmp -s "$T/fac.out" "$T/fall.out"; then
    echo "FAIL llvm-mem: fieldarr output parity mismatch" >&2
    exit 1
fi
FALIMIT_KB=$((CFA_KB + 65536))
echo "llvm-mem: fieldarr peak RSS C ${CFA_KB} KiB vs LLVM ${LFA_KB} KiB (limit ${FALIMIT_KB} KiB)"
if [ "$LFA_KB" -gt "$FALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fieldarr peak RSS ${LFA_KB} KiB exceeds limit ${FALIMIT_KB} KiB" >&2
    exit 1
fi
# Struct holders with map-of-closure fields: _holder_ok/_holder_has_fun
# recurse through map arg types, so a local Holder containing a map of fun is
# cleanup-eligible; _destroy_val walks the struct via destroy_<n>, destroys
# the map field (map destroy releases fun value envs/finalizers and frees
# descriptor/buffers). Factory returns Holder([0: complex 16-capture
# closure], n) read via h.m[0], 600k iterations: ~3.6 MiB vs ~369.5 MiB
# before (C 2.2 MiB, limit 66.2 MiB).
{
    printf 'struct Holder:\n    m: [int: fn(int) -> int]\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    f := fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n    return Holder([0: f], n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := mk(i)\n'
    printf '        total += h.m[0](1) + h.m[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/fieldmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fieldmap.ty" -o "$T/fmc" >"$T/fmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fieldmap.ty" -o "$T/fmll" >"$T/fmll.build" 2>&1; then
    echo "FAIL llvm-mem: fieldmap fixture build failed" >&2
    cat "$T/fmc.build" "$T/fmll.build" >&2
    exit 1
fi
CFM2_KB=$(rss_kb "$T/fmc" fmc)
LFM2_KB=$(rss_kb "$T/fmll" fmll)
if ! cmp -s "$T/fmc.out" "$T/fmll.out"; then
    echo "FAIL llvm-mem: fieldmap output parity mismatch" >&2
    exit 1
fi
FM2LIMIT_KB=$((CFM2_KB + 65536))
echo "llvm-mem: fieldmap peak RSS C ${CFM2_KB} KiB vs LLVM ${LFM2_KB} KiB (limit ${FM2LIMIT_KB} KiB)"
if [ "$LFM2_KB" -gt "$FM2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fieldmap peak RSS ${LFM2_KB} KiB exceeds limit ${FM2LIMIT_KB} KiB" >&2
    exit 1
fi
# Fun locals bound from struct/tuple fields: fun LETs whose RHS is FIELD or
# TUPIDX are cleanup-eligible (the LET clones once via _clone_val so the
# local owns its env ref; _clos_let_uses_ok permits direct callval uses).
# Loop with h := mk(i), f := h.f, calling f(1)+f(2), complex 16-capture
# lambda, 600k iterations: ~3.7 MiB vs ~102.1 MiB before (C 1.9 MiB, limit
# 65.9 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := mk(i)\n        f := h.f\n'
    printf '        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/fieldfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fieldfun.ty" -o "$T/ffc" >"$T/ffc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fieldfun.ty" -o "$T/ffll" >"$T/ffll.build" 2>&1; then
    echo "FAIL llvm-mem: fieldfun fixture build failed" >&2
    cat "$T/ffc.build" "$T/ffll.build" >&2
    exit 1
fi
CFF_KB=$(rss_kb "$T/ffc" ffc)
LFF_KB=$(rss_kb "$T/ffll" ffll)
if ! cmp -s "$T/ffc.out" "$T/ffll.out"; then
    echo "FAIL llvm-mem: fieldfun output parity mismatch" >&2
    exit 1
fi
FFLIMIT_KB=$((CFF_KB + 65536))
echo "llvm-mem: fieldfun peak RSS C ${CFF_KB} KiB vs LLVM ${LFF_KB} KiB (limit ${FFLIMIT_KB} KiB)"
if [ "$LFF_KB" -gt "$FFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fieldfun peak RSS ${LFF_KB} KiB exceeds limit ${FFLIMIT_KB} KiB" >&2
    exit 1
fi
# Fun locals bound from map.get: fun LETs whose RHS is MAPGET are
# cleanup-eligible; MAPGET is fresh (_fresh_expr) and _expr already returns a
# cloned fun value owning its env ref, so loop/function cleanup releases it.
# Loop overwriting m[0] := mk(i), binding f := m.get(0, d), calling
# f(1)+f(2), complex 16-capture lambda, 600k iterations: ~3.7 MiB vs ~103.9
# MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    d := mk(0)\n'
    printf '    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n        f := m.get(0, d)\n'
    printf '        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapgetfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapgetfun.ty" -o "$T/mgc" >"$T/mgc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapgetfun.ty" -o "$T/mgll" >"$T/mgll.build" 2>&1; then
    echo "FAIL llvm-mem: mapgetfun fixture build failed" >&2
    cat "$T/mgc.build" "$T/mgll.build" >&2
    exit 1
fi
CMG_KB=$(rss_kb "$T/mgc" mgc)
LMG_KB=$(rss_kb "$T/mgll" mgll)
if ! cmp -s "$T/mgc.out" "$T/mgll.out"; then
    echo "FAIL llvm-mem: mapgetfun output parity mismatch" >&2
    exit 1
fi
MGLIMIT_KB=$((CMG_KB + 65536))
echo "llvm-mem: mapgetfun peak RSS C ${CMG_KB} KiB vs LLVM ${LMG_KB} KiB (limit ${MGLIMIT_KB} KiB)"
if [ "$LMG_KB" -gt "$MGLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapgetfun peak RSS ${LMG_KB} KiB exceeds limit ${MGLIMIT_KB} KiB" >&2
    exit 1
fi
# Array closure-holder element overwrite: array index assignment whose value
# type needs destruction and RHS is fresh (or last-use fresh LOCAL) loads the
# old element and destroys it via _destroy_val before the store. Loop with
# a := [Holder] seeded once then overwritten a[0] := mk(i), 600k iterations:
# ~4.1 MiB vs ~104.3 MiB before (C 2.2 MiB, limit 66.2 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    a: [Holder] = []\n'
    printf '    push(a, mk(0))\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a[0] = mk(i)\n'
    printf '        total += a[0].f(1) + a[0].f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/arrover.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrover.ty" -o "$T/aoc" >"$T/aoc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrover.ty" -o "$T/aoll" >"$T/aoll.build" 2>&1; then
    echo "FAIL llvm-mem: arrover fixture build failed" >&2
    cat "$T/aoc.build" "$T/aoll.build" >&2
    exit 1
fi
CAO_KB=$(rss_kb "$T/aoc" aoc)
LAO_KB=$(rss_kb "$T/aoll" aoll)
if ! cmp -s "$T/aoc.out" "$T/aoll.out"; then
    echo "FAIL llvm-mem: arrover output parity mismatch" >&2
    exit 1
fi
AOLIMIT_KB=$((CAO_KB + 65536))
echo "llvm-mem: arrover peak RSS C ${CAO_KB} KiB vs LLVM ${LAO_KB} KiB (limit ${AOLIMIT_KB} KiB)"
if [ "$LAO_KB" -gt "$AOLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrover peak RSS ${LAO_KB} KiB exceeds limit ${AOLIMIT_KB} KiB" >&2
    exit 1
fi
# Local variable closure overwrite: assigning a fresh fun/holder RHS into a
# LOCAL slot destroys the previous local value via _destroy_val before the
# store (non-aliasing; self-mention and borrowed RHS keep prior path). Loop
# assigning f = mk(i) 600k times: ~3.7 MiB vs ~104.4 MiB before. C also
# leaks overwritten local closures (86 MiB), so use an absolute 64 MiB limit.
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    f := mk(0)\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        f = mk(i)\n        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/localset.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/localset.ty" -o "$T/lsc" >"$T/lsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/localset.ty" -o "$T/lsll" >"$T/lsll.build" 2>&1; then
    echo "FAIL llvm-mem: localset fixture build failed" >&2
    cat "$T/lsc.build" "$T/lsll.build" >&2
    exit 1
fi
CLS_KB=$(rss_kb "$T/lsc" lsc)
LLS_KB=$(rss_kb "$T/lsll" lsll)
if ! cmp -s "$T/lsc.out" "$T/lsll.out"; then
    echo "FAIL llvm-mem: localset output parity mismatch" >&2
    exit 1
fi
LSLIMIT_KB=65536
echo "llvm-mem: localset peak RSS C ${CLS_KB} KiB vs LLVM ${LLS_KB} KiB (absolute limit ${LSLIMIT_KB} KiB)"
if [ "$LLS_KB" -gt "$LSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM localset peak RSS ${LLS_KB} KiB exceeds limit ${LSLIMIT_KB} KiB" >&2
    exit 1
fi
# Struct/tuple field closure overwrite: FIELD/TUPIDX assignment with a fresh
# (or last-use fresh-local) RHS whose value type needs destruction destroys
# the previous field/fun value via _destroy_val before the store. Loop
# h.f = mkf(i) 600k times: ~3.7 MiB vs ~104.2 MiB before. C also leaks
# overwritten field closures (84 MiB), so use an absolute 64 MiB limit.
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mkf(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    h := Holder(mkf(0), 0)\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h.f = mkf(i)\n'
    printf '        total += h.f(1) + h.f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/fieldset.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fieldset.ty" -o "$T/fsc" >"$T/fsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fieldset.ty" -o "$T/fsll" >"$T/fsll.build" 2>&1; then
    echo "FAIL llvm-mem: fieldset fixture build failed" >&2
    cat "$T/fsc.build" "$T/fsll.build" >&2
    exit 1
fi
CFS_KB=$(rss_kb "$T/fsc" fsc)
LFS_KB=$(rss_kb "$T/fsll" fsll)
if ! cmp -s "$T/fsc.out" "$T/fsll.out"; then
    echo "FAIL llvm-mem: fieldset output parity mismatch" >&2
    exit 1
fi
FSLIMIT_KB=65536
echo "llvm-mem: fieldset peak RSS C ${CFS_KB} KiB vs LLVM ${LFS_KB} KiB (absolute limit ${FSLIMIT_KB} KiB)"
if [ "$LFS_KB" -gt "$FSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fieldset peak RSS ${LFS_KB} KiB exceeds limit ${FSLIMIT_KB} KiB" >&2
    exit 1
fi
# Fixed/bounded array locals of closures: _destroy_needed/_destroy_val treat
# fix/bnd like arr (%tycho_arr layout), _owned_let_eligible accepts fix/bnd
# LET arrays, and _owned_destroy_slot dispatches fix/bnd to
# _arr_destroy_slot_addr (element destroy releases closure envs/finalizers,
# then buffer release). Loop with a: [1]fn = [mk(i)] read via a[0], complex
# 16-capture lambda, 600k iterations: ~4.0 MiB vs ~104.2 MiB before (C 1.9
# MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a: [1]fn(int) -> int = [mk(i)]\n'
    printf '        total += a[0](1) + a[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/fixfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/fixfun.ty" -o "$T/fxc" >"$T/fxc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/fixfun.ty" -o "$T/fxll" >"$T/fxll.build" 2>&1; then
    echo "FAIL llvm-mem: fixfun fixture build failed" >&2
    cat "$T/fxc.build" "$T/fxll.build" >&2
    exit 1
fi
CFX_KB=$(rss_kb "$T/fxc" fxc)
LFX_KB=$(rss_kb "$T/fxll" fxll)
if ! cmp -s "$T/fxc.out" "$T/fxll.out"; then
    echo "FAIL llvm-mem: fixfun output parity mismatch" >&2
    exit 1
fi
FXLIMIT_KB=$((CFX_KB + 65536))
echo "llvm-mem: fixfun peak RSS C ${CFX_KB} KiB vs LLVM ${LFX_KB} KiB (limit ${FXLIMIT_KB} KiB)"
if [ "$LFX_KB" -gt "$FXLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM fixfun peak RSS ${LFX_KB} KiB exceeds limit ${FXLIMIT_KB} KiB" >&2
    exit 1
fi
# Early return from inside a loop: function-exit collection now recurses
# into loop bodies too (not just non-loop blocks), so eligible locals
# declared inside a loop are destroyed when the function returns from inside
# the loop; loop post/done cleanup plus function-exit cleanup is idempotent
# because slot destruction zeroes the slot. work() allocates f := mk(n+i) in
# a loop and returns inside it, called 600k times: ~3.7 MiB vs ~103.8 MiB
# before (C 2.0 MiB, limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn work(n: int) -> int:\n    for i in 0..<2:\n'
    printf '        f := mk(n + i)\n        return f(1) + f(2)\n    return 0\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<600000:\n        total += work(i)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/retloop.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/retloop.ty" -o "$T/rlc" >"$T/rlc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/retloop.ty" -o "$T/rlll" >"$T/rlll.build" 2>&1; then
    echo "FAIL llvm-mem: retloop fixture build failed" >&2
    cat "$T/rlc.build" "$T/rlll.build" >&2
    exit 1
fi
CRL_KB=$(rss_kb "$T/rlc" rlc)
LRL_KB=$(rss_kb "$T/rlll" rlll)
if ! cmp -s "$T/rlc.out" "$T/rlll.out"; then
    echo "FAIL llvm-mem: retloop output parity mismatch" >&2
    exit 1
fi
RLLIMIT_KB=$((CRL_KB + 65536))
echo "llvm-mem: retloop peak RSS C ${CRL_KB} KiB vs LLVM ${LRL_KB} KiB (limit ${RLLIMIT_KB} KiB)"
if [ "$LRL_KB" -gt "$RLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM retloop peak RSS ${LRL_KB} KiB exceeds limit ${RLLIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary closure-holder field calls: _callval evaluates a fresh FIELD base
# (CALL/NEW/TUPLE/...) once, extracts the field fun, invokes it, then destroys
# the temporary base via _destroy_val (releasing the holder's closure env)
# after the call, instead of leaking the temporary holder. Loop
# mk(i).f(1)+mk(i).f(2) 600k times: ~3.7 MiB vs ~205.1 MiB before (C 2.0
# MiB, limit 66.0 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += mk(i).f(1) + mk(i).f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/tmpfield.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tmpfield.ty" -o "$T/tfc" >"$T/tfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tmpfield.ty" -o "$T/tfll" >"$T/tfll.build" 2>&1; then
    echo "FAIL llvm-mem: tmpfield fixture build failed" >&2
    cat "$T/tfc.build" "$T/tfll.build" >&2
    exit 1
fi
CTF_KB=$(rss_kb "$T/tfc" tfc)
LTF_KB=$(rss_kb "$T/tfll" tfll)
if ! cmp -s "$T/tfc.out" "$T/tfll.out"; then
    echo "FAIL llvm-mem: tmpfield output parity mismatch" >&2
    exit 1
fi
TFLIMIT_KB=$((CTF_KB + 65536))
echo "llvm-mem: tmpfield peak RSS C ${CTF_KB} KiB vs LLVM ${LTF_KB} KiB (limit ${TFLIMIT_KB} KiB)"
if [ "$LTF_KB" -gt "$TFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM tmpfield peak RSS ${LTF_KB} KiB exceeds limit ${TFLIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary closure-array indexed calls: _callval evaluates a fresh
# arr/fix/bnd base expression once, bounds-checks/loads the element fun,
# invokes it, then destroys the temporary array via _destroy_val (releasing
# element closure envs and the buffer) after the call. Loop
# [mk(i)][0](1)+[mk(i)][0](2), 600k iterations: ~3.7 MiB vs ~204.9 MiB
# before (C 2.0 MiB, limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += [mk(i)][0](1) + [mk(i)][0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/tmparr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tmparr.ty" -o "$T/tac" >"$T/tac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tmparr.ty" -o "$T/tall" >"$T/tall.build" 2>&1; then
    echo "FAIL llvm-mem: tmparr fixture build failed" >&2
    cat "$T/tac.build" "$T/tall.build" >&2
    exit 1
fi
CTA_KB=$(rss_kb "$T/tac" tac)
LTA_KB=$(rss_kb "$T/tall" tall)
if ! cmp -s "$T/tac.out" "$T/tall.out"; then
    echo "FAIL llvm-mem: tmparr output parity mismatch" >&2
    exit 1
fi
TALIMIT_KB=$((CTA_KB + 65536))
echo "llvm-mem: tmparr peak RSS C ${CTA_KB} KiB vs LLVM ${LTA_KB} KiB (limit ${TALIMIT_KB} KiB)"
if [ "$LTA_KB" -gt "$TALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM tmparr peak RSS ${LTA_KB} KiB exceeds limit ${TALIMIT_KB} KiB" >&2
    exit 1
fi
# Map delete destroys removed value: the generated map_<n>_del helper loads
# and destroys the removed value via _destroy_val before deleting the slot
# when the value type needs destruction (destroy_<n> releases holder closure
# envs). Loop m[0] := mk(i), use m[0].f, delete m[0], 600k iterations: ~3.7
# MiB vs ~104.4 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: Holder\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n        total += m[0].f(1) + m[0].f(2)\n'
    printf '        delete m[0]\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapdel.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapdel.ty" -o "$T/mdc2" >"$T/mdc2.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapdel.ty" -o "$T/mdll2" >"$T/mdll2.build" 2>&1; then
    echo "FAIL llvm-mem: mapdel fixture build failed" >&2
    cat "$T/mdc2.build" "$T/mdll2.build" >&2
    exit 1
fi
CMD4_KB=$(rss_kb "$T/mdc2" mdc2)
LMD4_KB=$(rss_kb "$T/mdll2" mdll2)
if ! cmp -s "$T/mdc2.out" "$T/mdll2.out"; then
    echo "FAIL llvm-mem: mapdel output parity mismatch" >&2
    exit 1
fi
MD4LIMIT_KB=$((CMD4_KB + 65536))
echo "llvm-mem: mapdel peak RSS C ${CMD4_KB} KiB vs LLVM ${LMD4_KB} KiB (limit ${MD4LIMIT_KB} KiB)"
if [ "$LMD4_KB" -gt "$MD4LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapdel peak RSS ${LMD4_KB} KiB exceeds limit ${MD4LIMIT_KB} KiB" >&2
    exit 1
fi
# Pop transfers element ownership: builtin pop is fresh (_fresh_expr), so a
# LET binding f := pop(a) skips clone and owns the removed closure env; fun
# LETs with BUILTIN pop RHS are cleanup-eligible and release it at loop/
# function cleanup. Loop with a := [fn]; push(a, mk(i)); f := pop(a), 600k
# iterations: ~3.7 MiB vs ~104.2 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a: [fn(int) -> int] = []\n        push(a, mk(i))\n'
    printf '        f := pop(a)\n'
    printf '        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/popfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/popfun.ty" -o "$T/pfc" >"$T/pfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/popfun.ty" -o "$T/pfll" >"$T/pfll.build" 2>&1; then
    echo "FAIL llvm-mem: popfun fixture build failed" >&2
    cat "$T/pfc.build" "$T/pfll.build" >&2
    exit 1
fi
CPF_KB=$(rss_kb "$T/pfc" pfc)
LPF_KB=$(rss_kb "$T/pfll" pfll)
if ! cmp -s "$T/pfc.out" "$T/pfll.out"; then
    echo "FAIL llvm-mem: popfun output parity mismatch" >&2
    exit 1
fi
PFLIMIT_KB=$((CPF_KB + 65536))
echo "llvm-mem: popfun peak RSS C ${CPF_KB} KiB vs LLVM ${LPF_KB} KiB (limit ${PFLIMIT_KB} KiB)"
if [ "$LPF_KB" -gt "$PFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM popfun peak RSS ${LPF_KB} KiB exceeds limit ${PFLIMIT_KB} KiB" >&2
    exit 1
fi
# Pop closure-holder local: builtin pop is fresh, and struct/tuple holder and
# enum/opt/res LETs with BUILTIN pop RHS are cleanup-eligible, so
# h := pop(a) owns the removed Holder's closure env and releases it via
# destroy_<n> at loop/function cleanup. Loop a := [Holder]; push(a, mk(i));
# h := pop(a), 600k iterations: ~1.6 MiB vs ~104.2 MiB before (C 2.0 MiB,
# limit 66.0 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a: [Holder] = []\n        push(a, mk(i))\n'
    printf '        h := pop(a)\n'
    printf '        total += h.f(1) + h.f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/poph.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/poph.ty" -o "$T/phc" >"$T/phc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/poph.ty" -o "$T/phll" >"$T/phll.build" 2>&1; then
    echo "FAIL llvm-mem: poph fixture build failed" >&2
    cat "$T/phc.build" "$T/phll.build" >&2
    exit 1
fi
CPH_KB=$(rss_kb "$T/phc" phc)
LPH_KB=$(rss_kb "$T/phll" phll)
if ! cmp -s "$T/phc.out" "$T/phll.out"; then
    echo "FAIL llvm-mem: poph output parity mismatch" >&2
    exit 1
fi
PHLIMIT_KB=$((CPH_KB + 65536))
echo "llvm-mem: poph peak RSS C ${CPH_KB} KiB vs LLVM ${LPH_KB} KiB (limit ${PHLIMIT_KB} KiB)"
if [ "$LPH_KB" -gt "$PHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM poph peak RSS ${LPH_KB} KiB exceeds limit ${PHLIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary closure-map indexed calls: _callval evaluates a fresh map base
# expression once, fetches the fun value via map_<n>_get, invokes it, then
# destroys the temporary map via _destroy_val (map destroy releases value
# closure envs/finalizers and frees descriptor/buffers) after the call. Loop
# [0: mk(i)][0](1)+[0: mk(i)][0](2), 600k iterations: ~3.7 MiB vs ~732.7 MiB
# before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += [0: mk(i)][0](1) + [0: mk(i)][0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/tmpmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tmpmap.ty" -o "$T/tmc" >"$T/tmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tmpmap.ty" -o "$T/tmll" >"$T/tmll.build" 2>&1; then
    echo "FAIL llvm-mem: tmpmap fixture build failed" >&2
    cat "$T/tmc.build" "$T/tmll.build" >&2
    exit 1
fi
CTM_KB=$(rss_kb "$T/tmc" tmc)
LTM_KB=$(rss_kb "$T/tmll" tmll)
if ! cmp -s "$T/tmc.out" "$T/tmll.out"; then
    echo "FAIL llvm-mem: tmpmap output parity mismatch" >&2
    exit 1
fi
TMLIMIT_KB=$((CTM_KB + 65536))
echo "llvm-mem: tmpmap peak RSS C ${CTM_KB} KiB vs LLVM ${LTM_KB} KiB (limit ${TMLIMIT_KB} KiB)"
if [ "$LTM_KB" -gt "$TMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM tmpmap peak RSS ${LTM_KB} KiB exceeds limit ${TMLIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary fresh closure-holder arguments to borrowed call parameters: _call
# destroys a fresh destroy-needed argument after the call when the parameter is
# non-sink, the return type is not destroy-needed, and the callee only reads
# fields of the parameter (_param_holder_read_ok). Loop use(mk(i)) with a
# 16-capture closure, 600k iterations: ~3.7 MiB vs ~104.4 MiB before (C 2.0
# MiB, limit 66.0 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn use(h: Holder) -> int:\n    return h.f(1) + h.f(2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += use(mk(i))\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/tmpcall2.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tmpcall2.ty" -o "$T/tc2c" >"$T/tc2c.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tmpcall2.ty" -o "$T/tc2ll" >"$T/tc2ll.build" 2>&1; then
    echo "FAIL llvm-mem: tmpcall2 fixture build failed" >&2
    cat "$T/tc2c.build" "$T/tc2ll.build" >&2
    exit 1
fi
CTC2_KB=$(rss_kb "$T/tc2c" tc2c)
LTC2_KB=$(rss_kb "$T/tc2ll" tc2ll)
if ! cmp -s "$T/tc2c.out" "$T/tc2ll.out"; then
    echo "FAIL llvm-mem: tmpcall2 output parity mismatch" >&2
    exit 1
fi
TC2LIMIT_KB=$((CTC2_KB + 65536))
echo "llvm-mem: tmpcall2 peak RSS C ${CTC2_KB} KiB vs LLVM ${LTC2_KB} KiB (limit ${TC2LIMIT_KB} KiB)"
if [ "$LTC2_KB" -gt "$TC2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM tmpcall2 peak RSS ${LTC2_KB} KiB exceeds limit ${TC2LIMIT_KB} KiB" >&2
    exit 1
fi
# Temporary fresh closure arguments to borrowed fn params: _param_holder_read_ok
# now also permits a direct callval on the LOCAL parameter, so use2(mk(i))
# destroys the temporary closure env after the call. Loop use2(mk(i)) with a
# 16-capture closure, 600k iterations: ~3.7 MiB vs ~102.1 MiB before (C 2.0
# MiB, limit 66.0 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn use2(f: fn(int) -> int) -> int:\n    return f(1) + f(2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += use2(mk(i))\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/tmpcall3.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/tmpcall3.ty" -o "$T/tc3c" >"$T/tc3c.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/tmpcall3.ty" -o "$T/tc3ll" >"$T/tc3ll.build" 2>&1; then
    echo "FAIL llvm-mem: tmpcall3 fixture build failed" >&2
    cat "$T/tc3c.build" "$T/tc3ll.build" >&2
    exit 1
fi
CTC3_KB=$(rss_kb "$T/tc3c" tc3c)
LTC3_KB=$(rss_kb "$T/tc3ll" tc3ll)
if ! cmp -s "$T/tc3c.out" "$T/tc3ll.out"; then
    echo "FAIL llvm-mem: tmpcall3 output parity mismatch" >&2
    exit 1
fi
TC3LIMIT_KB=$((CTC3_KB + 65536))
echo "llvm-mem: tmpcall3 peak RSS C ${CTC3_KB} KiB vs LLVM ${LTC3_KB} KiB (limit ${TC3LIMIT_KB} KiB)"
if [ "$LTC3_KB" -gt "$TC3LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM tmpcall3 peak RSS ${LTC3_KB} KiB exceeds limit ${TC3LIMIT_KB} KiB" >&2
    exit 1
fi
# Local/field/container overwrite where assignment cloned a non-fresh RHS:
# when _stmt SET clones (not fresh, not last-use local) for fun or
# _needs_clone types, the new value owns a distinct ref, so the previous
# value can be destroyed before the store even when the RHS is borrowed.
# Loop m[0] := mk(i); f = m[0] with a 16-capture closure, 600k iterations:
# ~4.1 MiB vs ~104.1 MiB before. C also leaks overwritten locals (165 MiB),
# so use an absolute 64 MiB limit.
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    f := mk(0)\n'
    printf '    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        m[0] = mk(i)\n        f = m[0]\n'
    printf '        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/localset2.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/localset2.ty" -o "$T/ls2c" >"$T/ls2c.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/localset2.ty" -o "$T/ls2ll" >"$T/ls2ll.build" 2>&1; then
    echo "FAIL llvm-mem: localset2 fixture build failed" >&2
    cat "$T/ls2c.build" "$T/ls2ll.build" >&2
    exit 1
fi
CLS2_KB=$(rss_kb "$T/ls2c" ls2c)
LLS2_KB=$(rss_kb "$T/ls2ll" ls2ll)
if ! cmp -s "$T/ls2c.out" "$T/ls2ll.out"; then
    echo "FAIL llvm-mem: localset2 output parity mismatch" >&2
    exit 1
fi
LS2LIMIT_KB=65536
echo "llvm-mem: localset2 peak RSS C ${CLS2_KB} KiB vs LLVM ${LLS2_KB} KiB (absolute limit ${LS2LIMIT_KB} KiB)"
if [ "$LLS2_KB" -gt "$LS2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM localset2 peak RSS ${LLS2_KB} KiB exceeds limit ${LS2LIMIT_KB} KiB" >&2
    exit 1
fi
# Fresh default expression in map.get: _expr MAPGET clones the result and,
# when the default expression is fresh and v is fun or needs_clone, destroys
# the default value after cloning (so the returned value owns its own ref).
# Loop on empty map m.get(0, mk(i))(1)+(2), 600k iterations: ~4.1 MiB vs
# ~201.9 MiB before (C 1.9 MiB, limit 65.9 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        total += m.get(0, mk(i))(1) + m.get(0, mk(i))(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapgetdef.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapgetdef.ty" -o "$T/mgdc" >"$T/mgdc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapgetdef.ty" -o "$T/mgdll" >"$T/mgdll.build" 2>&1; then
    echo "FAIL llvm-mem: mapgetdef fixture build failed" >&2
    cat "$T/mgdc.build" "$T/mgdll.build" >&2
    exit 1
fi
CMGD_KB=$(rss_kb "$T/mgdc" mgdc)
LMGD_KB=$(rss_kb "$T/mgdll" mgdll)
if ! cmp -s "$T/mgdc.out" "$T/mgdll.out"; then
    echo "FAIL llvm-mem: mapgetdef output parity mismatch" >&2
    exit 1
fi
MGDLIMIT_KB=$((CMGD_KB + 65536))
echo "llvm-mem: mapgetdef peak RSS C ${CMGD_KB} KiB vs LLVM ${LMGD_KB} KiB (limit ${MGDLIMIT_KB} KiB)"
if [ "$LMGD_KB" -gt "$MGDLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapgetdef peak RSS ${LMGD_KB} KiB exceeds limit ${MGDLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure-holder clone retains env refs and map.get default destroys the
# fresh Holder default after cloning; holder LET from MAPGET is cleanup-eligible.
# Loop h := m.get(0, mk(i)); h.f(1)+(2), 600k iterations: ~3.7 MiB vs ~107.2 MiB
# before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: Holder\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        h := m.get(0, mk(i))\n        total += h.f(1) + h.f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/holddef.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/holddef.ty" -o "$T/hdc" >"$T/hdc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/holddef.ty" -o "$T/hdll" >"$T/hdll.build" 2>&1; then
    echo "FAIL llvm-mem: holddef fixture build failed" >&2
    cat "$T/hdc.build" "$T/hdll.build" >&2
    exit 1
fi
CHD_KB=$(rss_kb "$T/hdc" hdc)
LHD_KB=$(rss_kb "$T/hdll" hdll)
if ! cmp -s "$T/hdc.out" "$T/hdll.out"; then
    echo "FAIL llvm-mem: holddef output parity mismatch" >&2
    exit 1
fi
HDLIMIT_KB=$((CHD_KB + 65536))
echo "llvm-mem: holddef peak RSS C ${CHD_KB} KiB vs LLVM ${LHD_KB} KiB (limit ${HDLIMIT_KB} KiB)"
if [ "$LHD_KB" -gt "$HDLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM holddef peak RSS ${LHD_KB} KiB exceeds limit ${HDLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Array-of-holder copies deep-clone/retain closure envs and both arrays are
# destroyed at loop exit. Loop arr: [Holder] = []; push(arr, mk(i)); cp := arr;
# cp[0].f(1)+arr[0].f(1), 600k iterations: ~3.8 MiB vs ~255.8 MiB before (C
# 1.9 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn main():\n    total := 0\n    for i in 0..<600000:\n'
    printf '        arr: [Holder] = []\n        push(arr, mk(i))\n        cp := arr\n'
    printf '        total += cp[0].f(1) + arr[0].f(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/holdarrcopy.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/holdarrcopy.ty" -o "$T/hacc" >"$T/hacc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/holdarrcopy.ty" -o "$T/hacll" >"$T/hacll.build" 2>&1; then
    echo "FAIL llvm-mem: holdarrcopy fixture build failed" >&2
    cat "$T/hacc.build" "$T/hacll.build" >&2
    exit 1
fi
CHAC_KB=$(rss_kb "$T/hacc" hacc)
LHAC_KB=$(rss_kb "$T/hacll" hacll)
if ! cmp -s "$T/hacc.out" "$T/hacll.out"; then
    echo "FAIL llvm-mem: holdarrcopy output parity mismatch" >&2
    exit 1
fi
HACLIMIT_KB=$((CHAC_KB + 65536))
echo "llvm-mem: holdarrcopy peak RSS C ${CHAC_KB} KiB vs LLVM ${LHAC_KB} KiB (limit ${HACLIMIT_KB} KiB)"
if [ "$LHAC_KB" -gt "$HACLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM holdarrcopy peak RSS ${LHAC_KB} KiB exceeds limit ${HACLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Enum payload holder locals: holder LETs whose RHS is PAYLOAD are
# cleanup-eligible (match-lowered payload binding clones once via _clone_val
# and owns its env ref), and closure-bearing enum cells are allocated with
# ty_ll_alloc_env and released in destroy helpers. Loop holds ~3.7 MiB vs
# ~30.1 MiB with bump enum cells and ~132.7 MiB before payload cleanup; limit
# C+8 MiB.
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'enum Box:\n    H(Holder)\n    N\n'
    printf 'fn mk(n: int) -> Box:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return H(Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n))\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        b := mk(i)\n'
    printf '        match b:\n            H(h): total += h.f(1) + h.f(2)\n            N: total += 0\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/enumhold.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/enumhold.ty" -o "$T/ehc" >"$T/ehc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/enumhold.ty" -o "$T/ehll" >"$T/ehll.build" 2>&1; then
    echo "FAIL llvm-mem: enumhold fixture build failed" >&2
    cat "$T/ehc.build" "$T/ehll.build" >&2
    exit 1
fi
CEH_KB=$(rss_kb "$T/ehc" ehc)
LEH_KB=$(rss_kb "$T/ehll" ehll)
if ! cmp -s "$T/ehc.out" "$T/ehll.out"; then
    echo "FAIL llvm-mem: enumhold output parity mismatch" >&2
    exit 1
fi
EHLIMIT_KB=$((CEH_KB + 8192))
echo "llvm-mem: enumhold peak RSS C ${CEH_KB} KiB vs LLVM ${LEH_KB} KiB (limit ${EHLIMIT_KB} KiB)"
if [ "$LEH_KB" -gt "$EHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM enumhold peak RSS ${LEH_KB} KiB exceeds limit ${EHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure local passed to a read-only fun parameter: _clos_let_uses_ok allows
# a direct CALL mention when the closure is passed by value to a non-sink fun
# param whose body only calls it (_param_holder_read_ok), so the caller's
# local owns/releases its env ref. Loop f := mk(i); use(f), 600k iterations:
# ~3.7 MiB vs ~103.8 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn use(f: fn(int) -> int) -> int:\n    return f(1) + f(2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(i)\n'
    printf '        total += use(f)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/passfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/passfun.ty" -o "$T/pfc" >"$T/pfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/passfun.ty" -o "$T/pfll" >"$T/pfll.build" 2>&1; then
    echo "FAIL llvm-mem: passfun fixture build failed" >&2
    cat "$T/pfc.build" "$T/pfll.build" >&2
    exit 1
fi
CPF_KB=$(rss_kb "$T/pfc" pfc)
LPF_KB=$(rss_kb "$T/pfll" pfll)
if ! cmp -s "$T/pfc.out" "$T/pfll.out"; then
    echo "FAIL llvm-mem: passfun output parity mismatch" >&2
    exit 1
fi
PFLIMIT_KB=$((CPF_KB + 65536))
echo "llvm-mem: passfun peak RSS C ${CPF_KB} KiB vs LLVM ${LPF_KB} KiB (limit ${PFLIMIT_KB} KiB)"
if [ "$LPF_KB" -gt "$PFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM passfun peak RSS ${LPF_KB} KiB exceeds limit ${PFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure local captured by an inner closure: _clos_let_uses_ok now allows
# CLOSURE captures (the inner env clones/retains captured values), so the
# outer local releases its ref and the inner env finalizer releases its
# retained capture. Loop f := mk(i); g := fn ... f(1)+f(2), 600k iterations:
# ~3.7 MiB vs ~103.5 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(i)\n'
    printf '        g := fn(x: int) -> int: x + f(1) + f(2)\n        total += g(1)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/capfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/capfun.ty" -o "$T/cfc" >"$T/cfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/capfun.ty" -o "$T/cfll" >"$T/cfll.build" 2>&1; then
    echo "FAIL llvm-mem: capfun fixture build failed" >&2
    cat "$T/cfc.build" "$T/cfll.build" >&2
    exit 1
fi
CCF_KB=$(rss_kb "$T/cfc" cfc)
LCF_KB=$(rss_kb "$T/cfll" cfll)
if ! cmp -s "$T/cfc.out" "$T/cfll.out"; then
    echo "FAIL llvm-mem: capfun output parity mismatch" >&2
    exit 1
fi
CFLIMIT_KB=$((CCF_KB + 65536))
echo "llvm-mem: capfun peak RSS C ${CCF_KB} KiB vs LLVM ${LCF_KB} KiB (limit ${CFLIMIT_KB} KiB)"
if [ "$LCF_KB" -gt "$CFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM capfun peak RSS ${LCF_KB} KiB exceeds limit ${CFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure local stored into map/array while still used later: _clos_let_uses_ok
# accepts direct SET RHS, push value and constructor arguments when they are
# not last-use copies (so the store clones/retains and the local owns its own
# ref). Loop f := mk(i); m[0] = f; call f/m[0], 600k iterations: ~3.7 MiB
# vs ~104.4 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(i)\n'
    printf '        m[0] = f\n        total += f(1) + m[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapfunset.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapfunset.ty" -o "$T/mfsc" >"$T/mfsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapfunset.ty" -o "$T/mfsll" >"$T/mfsll.build" 2>&1; then
    echo "FAIL llvm-mem: mapfunset fixture build failed" >&2
    cat "$T/mfsc.build" "$T/mfsll.build" >&2
    exit 1
fi
CMFS_KB=$(rss_kb "$T/mfsc" mfsc)
LMFS_KB=$(rss_kb "$T/mfsll" mfsll)
if ! cmp -s "$T/mfsc.out" "$T/mfsll.out"; then
    echo "FAIL llvm-mem: mapfunset output parity mismatch" >&2
    exit 1
fi
MFSLIMIT_KB=$((CMFS_KB + 65536))
echo "llvm-mem: mapfunset peak RSS C ${CMFS_KB} KiB vs LLVM ${LMFS_KB} KiB (limit ${MFSLIMIT_KB} KiB)"
if [ "$LMFS_KB" -gt "$MFSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapfunset peak RSS ${LMFS_KB} KiB exceeds limit ${MFSLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Array literal constructor closure copy: xs := [f] with f still used later
# clones/retains the closure env; f local is cleanup-eligible. Loop
# f := mk(i); xs := [f]; call f/xs, 600k iterations: ~3.7 MiB vs ~104.1 MiB
# before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(i)\n'
    printf '        xs := [f]\n        total += f(1) + xs[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/arrlitfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrlitfun.ty" -o "$T/alfc" >"$T/alfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrlitfun.ty" -o "$T/alfll" >"$T/alfll.build" 2>&1; then
    echo "FAIL llvm-mem: arrlitfun fixture build failed" >&2
    cat "$T/alfc.build" "$T/alfll.build" >&2
    exit 1
fi
CALF_KB=$(rss_kb "$T/alfc" alfc)
LALF_KB=$(rss_kb "$T/alfll" alfll)
if ! cmp -s "$T/alfc.out" "$T/alfll.out"; then
    echo "FAIL llvm-mem: arrlitfun output parity mismatch" >&2
    exit 1
fi
ALFLIMIT_KB=$((CALF_KB + 65536))
echo "llvm-mem: arrlitfun peak RSS C ${CALF_KB} KiB vs LLVM ${LALF_KB} KiB (limit ${ALFLIMIT_KB} KiB)"
if [ "$LALF_KB" -gt "$ALFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrlitfun peak RSS ${LALF_KB} KiB exceeds limit ${ALFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure local assigned with SET inside a loop: f LET's cleanup is allowed
# when every SET to the slot stores a fresh or cloned-and-retained closure
# (so old slot destruction and final slot cleanup own distinct refs). Loop
# f := mk(0); f = mk(i); call f, 600k iterations: ~3.7 MiB vs ~104.1 MiB
# before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(0)\n'
    printf '        f = mk(i)\n        total += f(1) + f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/setfunloop.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/setfunloop.ty" -o "$T/sflc" >"$T/sflc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/setfunloop.ty" -o "$T/sflll" >"$T/sflll.build" 2>&1; then
    echo "FAIL llvm-mem: setfunloop fixture build failed" >&2
    cat "$T/sflc.build" "$T/sflll.build" >&2
    exit 1
fi
CSFL_KB=$(rss_kb "$T/sflc" sflc)
LSFL_KB=$(rss_kb "$T/sflll" sflll)
if ! cmp -s "$T/sflc.out" "$T/sflll.out"; then
    echo "FAIL llvm-mem: setfunloop output parity mismatch" >&2
    exit 1
fi
SFLLIMIT_KB=$((CSFL_KB + 65536))
echo "llvm-mem: setfunloop peak RSS C ${CSFL_KB} KiB vs LLVM ${LSFL_KB} KiB (limit ${SFLLIMIT_KB} KiB)"
if [ "$LSFL_KB" -gt "$SFLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM setfunloop peak RSS ${LSFL_KB} KiB exceeds limit ${SFLLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Array-of-closure locals from map.get/field/index containers: array LETs
# whose RHS is MAPGET/FIELD/TUPIDX/INDEX with fun/holder elements are
# eligible; LET clones the array (retaining element envs) and frees it.
# Loop a := m.get(0, [mk(i)]) with 16-capture lambda, 600k iterations:
# ~3.7 MiB vs ~104.0 MiB before (C 2.2 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: [fn(int) -> int]\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n'
    printf '        a := m.get(0, [mk(i)])\n        total += a[0](1) + a[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/maparrfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maparrfun.ty" -o "$T/mafc" >"$T/mafc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maparrfun.ty" -o "$T/mafll" >"$T/mafll.build" 2>&1; then
    echo "FAIL llvm-mem: maparrfun fixture build failed" >&2
    cat "$T/mafc.build" "$T/mafll.build" >&2
    exit 1
fi
CMAF_KB=$(rss_kb "$T/mafc" mafc)
LMAF_KB=$(rss_kb "$T/mafll" mafll)
if ! cmp -s "$T/mafc.out" "$T/mafll.out"; then
    echo "FAIL llvm-mem: maparrfun output parity mismatch" >&2
    exit 1
fi
MAFLIMIT_KB=$((CMAF_KB + 65536))
echo "llvm-mem: maparrfun peak RSS C ${CMAF_KB} KiB vs LLVM ${LMAF_KB} KiB (limit ${MAFLIMIT_KB} KiB)"
if [ "$LMAF_KB" -gt "$MAFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maparrfun peak RSS ${LMAF_KB} KiB exceeds limit ${MAFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Array-of-closure local assigned via SET: fun-element array locals are
# cleanup-eligible when each SET stores a fresh or non-last-use cloned copy
# (old array destroyed per SET and final array destroyed at loop exit). Loop
# arr := [mk(0)]; arr = [mk(i)]; call arr[0], 600k iterations: ~3.7 MiB vs
# ~104.4 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        arr := [mk(0)]\n'
    printf '        arr = [mk(i)]\n        total += arr[0](1) + arr[0](2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/setarrloop.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/setarrloop.ty" -o "$T/salc" >"$T/salc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/setarrloop.ty" -o "$T/salll" >"$T/salll.build" 2>&1; then
    echo "FAIL llvm-mem: setarrloop fixture build failed" >&2
    cat "$T/salc.build" "$T/salll.build" >&2
    exit 1
fi
CSAL_KB=$(rss_kb "$T/salc" salc)
LSAL_KB=$(rss_kb "$T/salll" salll)
if ! cmp -s "$T/salc.out" "$T/salll.out"; then
    echo "FAIL llvm-mem: setarrloop output parity mismatch" >&2
    exit 1
fi
SALLIMIT_KB=$((CSAL_KB + 65536))
echo "llvm-mem: setarrloop peak RSS C ${CSAL_KB} KiB vs LLVM ${LSAL_KB} KiB (limit ${SALLIMIT_KB} KiB)"
if [ "$LSAL_KB" -gt "$SALLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM setarrloop peak RSS ${LSAL_KB} KiB exceeds limit ${SALLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Closure-holder local assigned via SET: holder LETs whose slot type satisfies
# _holder_ok/_holder_has_fun are cleanup-eligible when each SET stores a fresh
# or non-last-use cloned holder (old holder destroyed per SET, final holder
# destroyed at loop exit). Loop h := mk(0); h = mk(i), 600k iterations:
# ~3.7 MiB vs ~103.7 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        h := mk(0)\n'
    printf '        h = mk(i)\n        total += h.f(1) + h.f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/setholder.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/setholder.ty" -o "$T/shc" >"$T/shc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/setholder.ty" -o "$T/shll" >"$T/shll.build" 2>&1; then
    echo "FAIL llvm-mem: setholder fixture build failed" >&2
    cat "$T/shc.build" "$T/shll.build" >&2
    exit 1
fi
CSH_KB=$(rss_kb "$T/shc" shc)
LSH_KB=$(rss_kb "$T/shll" shll)
if ! cmp -s "$T/shc.out" "$T/shll.out"; then
    echo "FAIL llvm-mem: setholder output parity mismatch" >&2
    exit 1
fi
SHLIMIT_KB=$((CSH_KB + 65536))
echo "llvm-mem: setholder peak RSS C ${CSH_KB} KiB vs LLVM ${LSH_KB} KiB (limit ${SHLIMIT_KB} KiB)"
if [ "$LSH_KB" -gt "$SHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM setholder peak RSS ${LSH_KB} KiB exceeds limit ${SHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Sink parameters own their argument (moved or cloned at entry), so function
# exit/return cleanup now destroys sink params of owning types alongside
# eligible locals. Loop consume(mk(i)) with a sink fun parameter and complex
# 16-capture lambda, 600k iterations: ~3.7 MiB vs ~103.6 MiB before (C 1.9
# MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn consume(f: sink fn(int) -> int) -> int:\n    return f(1) + f(2)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<600000:\n        total += consume(mk(i))\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/sinkfun.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/sinkfun.ty" -o "$T/snfc" >"$T/snfc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/sinkfun.ty" -o "$T/snfll" >"$T/snfll.build" 2>&1; then
    echo "FAIL llvm-mem: sinkfun fixture build failed" >&2
    cat "$T/snfc.build" "$T/snfll.build" >&2
    exit 1
fi
CSNF_KB=$(rss_kb "$T/snfc" snfc)
LSNF_KB=$(rss_kb "$T/snfll" snfll)
if ! cmp -s "$T/snfc.out" "$T/snfll.out"; then
    echo "FAIL llvm-mem: sinkfun output parity mismatch" >&2
    exit 1
fi
SNFLIMIT_KB=$((CSNF_KB + 65536))
echo "llvm-mem: sinkfun peak RSS C ${CSNF_KB} KiB vs LLVM ${LSNF_KB} KiB (limit ${SNFLIMIT_KB} KiB)"
if [ "$LSNF_KB" -gt "$SNFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM sinkfun peak RSS ${LSNF_KB} KiB exceeds limit ${SNFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Holder local passed by value to a read-only callee: _holder_let_uses_ok
# allows a direct LOCAL call argument when the callee param is non-by_ref,
# non-sink and only reads fields/calls it (_param_holder_read_ok), so the
# caller's holder local releases its env ref after the use. Loop
# h := mk(i); use(h), 600k iterations: ~4.1 MiB vs ~104.3 MiB before (C 2.2
# MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn use(h: Holder) -> int:\n    return h.f(1) + h.f(2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        h := mk(i)\n'
    printf '        total += use(h)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/passholder.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/passholder.ty" -o "$T/phc" >"$T/phc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/passholder.ty" -o "$T/phll" >"$T/phll.build" 2>&1; then
    echo "FAIL llvm-mem: passholder fixture build failed" >&2
    cat "$T/phc.build" "$T/phll.build" >&2
    exit 1
fi
CPH_KB=$(rss_kb "$T/phc" phc)
LPH_KB=$(rss_kb "$T/phll" phll)
if ! cmp -s "$T/phc.out" "$T/phll.out"; then
    echo "FAIL llvm-mem: passholder output parity mismatch" >&2
    exit 1
fi
PHLIMIT_KB=$((CPH_KB + 65536))
echo "llvm-mem: passholder peak RSS C ${CPH_KB} KiB vs LLVM ${LPH_KB} KiB (limit ${PHLIMIT_KB} KiB)"
if [ "$LPH_KB" -gt "$PHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM passholder peak RSS ${LPH_KB} KiB exceeds limit ${PHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Holder local captured by an inner closure: _holder_let_uses_ok now mirrors
# closure local CLOSURE-capture handling (direct LOCAL slot captures allowed
# since _closure clones/retains captures), so the outer holder local releases
# its env ref and the inner env finalizer releases its retained copy. Loop
# h := mk(i); g := fn ... h.f(1)+h.f(2), complex 16-capture holder, 600k
# iterations: ~3.7 MiB vs ~104.3 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        h := mk(i)\n'
    printf '        g := fn(x: int) -> int: x + h.f(1) + h.f(2)\n'
    printf '        total += g(1)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/capholder.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/capholder.ty" -o "$T/chc" >"$T/chc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/capholder.ty" -o "$T/chll" >"$T/chll.build" 2>&1; then
    echo "FAIL llvm-mem: capholder fixture build failed" >&2
    cat "$T/chc.build" "$T/chll.build" >&2
    exit 1
fi
CCH_KB=$(rss_kb "$T/chc" chc)
LCH_KB=$(rss_kb "$T/chll" chll)
if ! cmp -s "$T/chc.out" "$T/chll.out"; then
    echo "FAIL llvm-mem: capholder output parity mismatch" >&2
    exit 1
fi
CHLIMIT_KB=$((CCH_KB + 65536))
echo "llvm-mem: capholder peak RSS C ${CCH_KB} KiB vs LLVM ${LCH_KB} KiB (limit ${CHLIMIT_KB} KiB)"
if [ "$LCH_KB" -gt "$CHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM capholder peak RSS ${LCH_KB} KiB exceeds limit ${CHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Holder local stored into a map while still used later: _holder_let_uses_ok
# accepts a non-last-use direct SET RHS (the SET clones/retains the holder),
# matching the closure-local container store rules. Loop h := mk(i);
# m[0] = h; call h.f/m[0].f, complex 16-capture holder, 600k iterations:
# ~3.7 MiB vs ~104.3 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: Holder\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        h := mk(i)\n'
    printf '        m[0] = h\n        total += h.f(1) + m[0].f(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/maphstore.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maphstore.ty" -o "$T/mhsc" >"$T/mhsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maphstore.ty" -o "$T/mhsll" >"$T/mhsll.build" 2>&1; then
    echo "FAIL llvm-mem: maphstore fixture build failed" >&2
    cat "$T/mhsc.build" "$T/mhsll.build" >&2
    exit 1
fi
CMHS_KB=$(rss_kb "$T/mhsc" mhsc)
LMHS_KB=$(rss_kb "$T/mhsll" mhsll)
if ! cmp -s "$T/mhsc.out" "$T/mhsll.out"; then
    echo "FAIL llvm-mem: maphstore output parity mismatch" >&2
    exit 1
fi
MHSLIMIT_KB=$((CMHS_KB + 65536))
echo "llvm-mem: maphstore peak RSS C ${CMHS_KB} KiB vs LLVM ${LMHS_KB} KiB (limit ${MHSLIMIT_KB} KiB)"
if [ "$LMHS_KB" -gt "$MHSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maphstore peak RSS ${LMHS_KB} KiB exceeds limit ${MHSLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Locals used as map.get default arguments: _expr MAPGET clones the result and
# only destroys the default when it is fresh, so a direct LOCAL default keeps
# its own ref; closure/holder/array/map use scanners now accept a direct LOCAL
# default and clean the source local. Loop f := mk(i);
# m.get(0, f)(1)+(2), 600k iterations: ~3.7 MiB vs ~104.4 MiB before (C 1.9
# MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n    m := []int: fn(int) -> int\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        f := mk(i)\n'
    printf '        total += m.get(0, f)(1) + m.get(0, f)(2)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/mapgetlocal.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapgetlocal.ty" -o "$T/mglc" >"$T/mglc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapgetlocal.ty" -o "$T/mglll" >"$T/mglll.build" 2>&1; then
    echo "FAIL llvm-mem: mapgetlocal fixture build failed" >&2
    cat "$T/mglc.build" "$T/mglll.build" >&2
    exit 1
fi
CMGL_KB=$(rss_kb "$T/mglc" mglc)
LMGL_KB=$(rss_kb "$T/mglll" mglll)
if ! cmp -s "$T/mglc.out" "$T/mglll.out"; then
    echo "FAIL llvm-mem: mapgetlocal output parity mismatch" >&2
    exit 1
fi
MGLLIMIT_KB=$((CMGL_KB + 65536))
echo "llvm-mem: mapgetlocal peak RSS C ${CMGL_KB} KiB vs LLVM ${LMGL_KB} KiB (limit ${MGLLIMIT_KB} KiB)"
if [ "$LMGL_KB" -gt "$MGLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapgetlocal peak RSS ${LMGL_KB} KiB exceeds limit ${MGLLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Holder arrays passed by value to a read-only callee: _arr_let_uses_ok allows
# a direct LOCAL arg to a non-by_ref, non-sink array parameter when the callee
# only indexes/reads fields/calls element values (_param_arr_read_ok), so
# arr := [mk(i)]; use(arr) can release the local array/env after the call.
# Loop 600k iterations: ~3.7 MiB vs ~104.1 MiB before (C 2.0 MiB, limit
# C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> Holder:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return Holder(fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf ', n)\n'
    printf 'fn use(a: [Holder]) -> int:\n    return a[0].f(1) + a[0].f(2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        arr := [mk(i)]\n'
    printf '        total += use(arr)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/passarr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/passarr.ty" -o "$T/pac" >"$T/pac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/passarr.ty" -o "$T/pall" >"$T/pall.build" 2>&1; then
    echo "FAIL llvm-mem: passarr fixture build failed" >&2
    cat "$T/pac.build" "$T/pall.build" >&2
    exit 1
fi
CPA_KB=$(rss_kb "$T/pac" pac)
LPA_KB=$(rss_kb "$T/pall" pall)
if ! cmp -s "$T/pac.out" "$T/pall.out"; then
    echo "FAIL llvm-mem: passarr output parity mismatch" >&2
    exit 1
fi
PALIMIT_KB=$((CPA_KB + 65536))
echo "llvm-mem: passarr peak RSS C ${CPA_KB} KiB vs LLVM ${LPA_KB} KiB (limit ${PALIMIT_KB} KiB)"
if [ "$LPA_KB" -gt "$PALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM passarr peak RSS ${LPA_KB} KiB exceeds limit ${PALIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Maps passed by value to a read-only callee: _map_let_uses_ok allows a
# direct LOCAL arg to a non-by_ref, non-sink map parameter when
# _param_map_read_ok proves the callee only indexes/reads keys/values/calls
# element values; m := [0: mk(i)]; use(m) then destroys the local map and
# its closure value envs after the call. Loop 600k iterations: ~3.7 MiB vs
# ~369.8 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn use(m: [int: fn(int) -> int]) -> int:\n    return m[0](1) + m[0](2)\n'
    printf 'fn bump(v: inout int) -> int:\n    v += 1\n    return v\n'
    printf 'fn main():\n    z := 0\n    total := 0\n'
    printf '    for i in 0..<600000:\n        z = bump(&z)\n        m := [0: mk(i)]\n'
    printf '        total += use(m)\n'
    printf '    println(str(total %% 1000003) + " " + str(z))\n'
} > "$T/wdir/passmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/passmap.ty" -o "$T/pmc" >"$T/pmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/passmap.ty" -o "$T/pmll" >"$T/pmll.build" 2>&1; then
    echo "FAIL llvm-mem: passmap fixture build failed" >&2
    cat "$T/pmc.build" "$T/pmll.build" >&2
    exit 1
fi
CPM_KB=$(rss_kb "$T/pmc" pmc)
LPM_KB=$(rss_kb "$T/pmll" pmll)
if ! cmp -s "$T/pmc.out" "$T/pmll.out"; then
    echo "FAIL llvm-mem: passmap output parity mismatch" >&2
    exit 1
fi
PMLIMIT_KB=$((CPM_KB + 65536))
echo "llvm-mem: passmap peak RSS C ${CPM_KB} KiB vs LLVM ${LPM_KB} KiB (limit ${PMLIMIT_KB} KiB)"
if [ "$LPM_KB" -gt "$PMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM passmap peak RSS ${LPM_KB} KiB exceeds limit ${PMLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Maps/arrays captured by a returned closure are cloned into the env (clone_<n>
# deep-copies entries and retains closure values), so the enclosing local keeps
# its own copy and must still be destroyed at function exit. _map_ret_bad no
# longer treats a CLOSURE capture as an escaping move and _map_let_uses_ok
# accepts direct LOCAL captures; outer(n) returning fn(x): x + m[0](1) now
# releases the map/array and its closure envs. 600k loop calls: ~4.2 MiB map /
# ~3.8 MiB array vs ~369.7 MiB / ~141.0 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn outer(n: int) -> fn(int) -> int:\n'
    printf '    m := [0: mk(n)]\n'
    printf '    return fn(x: int) -> int: x + m[0](1)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<600000:\n        g := outer(i)\n        total += g(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/capmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/capmap.ty" -o "$T/cmc" >"$T/cmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/capmap.ty" -o "$T/cmll" >"$T/cmll.build" 2>&1; then
    echo "FAIL llvm-mem: capmap fixture build failed" >&2
    cat "$T/cmc.build" "$T/cmll.build" >&2
    exit 1
fi
CCM_KB=$(rss_kb "$T/cmc" cmc)
LCM_KB=$(rss_kb "$T/cmll" cmll)
if ! cmp -s "$T/cmc.out" "$T/cmll.out"; then
    echo "FAIL llvm-mem: capmap output parity mismatch" >&2
    exit 1
fi
CMLIMIT_KB=$((CCM_KB + 65536))
echo "llvm-mem: capmap peak RSS C ${CCM_KB} KiB vs LLVM ${LCM_KB} KiB (limit ${CMLIMIT_KB} KiB)"
if [ "$LCM_KB" -gt "$CMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM capmap peak RSS ${LCM_KB} KiB exceeds limit ${CMLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn outer(n: int) -> fn(int) -> int:\n'
    printf '    a := [mk(n)]\n'
    printf '    return fn(x: int) -> int: x + a[0](1)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<600000:\n        g := outer(i)\n        total += g(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/caparr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/caparr.ty" -o "$T/cac" >"$T/cac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/caparr.ty" -o "$T/call" >"$T/call.build" 2>&1; then
    echo "FAIL llvm-mem: caparr fixture build failed" >&2
    cat "$T/cac.build" "$T/call.build" >&2
    exit 1
fi
CCA_KB=$(rss_kb "$T/cac" cac)
LCA_KB=$(rss_kb "$T/call" call)
if ! cmp -s "$T/cac.out" "$T/call.out"; then
    echo "FAIL llvm-mem: caparr output parity mismatch" >&2
    exit 1
fi
CALIMIT_KB=$((CCA_KB + 65536))
echo "llvm-mem: caparr peak RSS C ${CCA_KB} KiB vs LLVM ${LCA_KB} KiB (limit ${CALIMIT_KB} KiB)"
if [ "$LCA_KB" -gt "$CALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM caparr peak RSS ${LCA_KB} KiB exceeds limit ${CALIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Spawn argument ownership: _spawn_expr moves fresh expressions into the task
# arg buffer (no clone) and clones non-fresh locals; the generated
# ty_spawn_<n> thunk destroys every owned argument value after the callee
# returns, except sink params whose callee takes ownership (_sink_can_move),
# and caller local scanners allow direct LOCAL spawn args. Loop over closure
# and map locals passed to spawn 200k times: ~4.2 MiB vs ~155.5 MiB before
# (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn run(f: fn(int) -> int, x: int) -> int:\n    return f(x)\n'
    printf 'fn usem(m: [int: fn(int) -> int]) -> int:\n    return m[0](1)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        f := mk(i)\n        t := spawn run(f, 1)\n        total += wait(t)\n'
    printf '        m := [0: mk(i)]\n        t2 := spawn usem(m)\n        total += wait(t2)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/spawnown.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/spawnown.ty" -o "$T/spc" >"$T/spc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/spawnown.ty" -o "$T/spall" >"$T/spall.build" 2>&1; then
    echo "FAIL llvm-mem: spawnown fixture build failed" >&2
    cat "$T/spc.build" "$T/spall.build" >&2
    exit 1
fi
CSP_KB=$(rss_kb "$T/spc" spc)
LSP_KB=$(rss_kb "$T/spall" spall)
if ! cmp -s "$T/spc.out" "$T/spall.out"; then
    echo "FAIL llvm-mem: spawnown output parity mismatch" >&2
    exit 1
fi
SPLIMIT_KB=$((CSP_KB + 65536))
echo "llvm-mem: spawnown peak RSS C ${CSP_KB} KiB vs LLVM ${LSP_KB} KiB (limit ${SPLIMIT_KB} KiB)"
if [ "$LSP_KB" -gt "$SPLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM spawnown peak RSS ${LSP_KB} KiB exceeds limit ${SPLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Spawn result ownership: wait adopts the task result buffer's value (no
# clone) while task_release frees only the buffer; wait is a fresh expression
# and a closure local bound from wait is cleanup-eligible. Loop spawning mk(i)
# and calling the waited closure 500k times: ~4.0 MiB vs ~84.5 MiB before
# (C 2.2 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<500000:\n        t := spawn mk(i)\n        g := wait(t)\n        total += g(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/spawnret.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/spawnret.ty" -o "$T/src" >"$T/src.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/spawnret.ty" -o "$T/srll" >"$T/srll.build" 2>&1; then
    echo "FAIL llvm-mem: spawnret fixture build failed" >&2
    cat "$T/src.build" "$T/srll.build" >&2
    exit 1
fi
CSR_KB=$(rss_kb "$T/src" src)
LSR_KB=$(rss_kb "$T/srll" srll)
if ! cmp -s "$T/src.out" "$T/srll.out"; then
    echo "FAIL llvm-mem: spawnret output parity mismatch" >&2
    exit 1
fi
SRLIMIT_KB=$((CSR_KB + 65536))
echo "llvm-mem: spawnret peak RSS C ${CSR_KB} KiB vs LLVM ${LSR_KB} KiB (limit ${SRLIMIT_KB} KiB)"
if [ "$LSR_KB" -gt "$SRLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM spawnret peak RSS ${LSR_KB} KiB exceeds limit ${SRLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# PARFOR capture closure ownership: a closure local captured read-only by a
# parallel-for worker (called via CALLVAL or passed to a read-only function
# parameter; bounds and other header expressions must not mention it, and the
# body may not assign it or otherwise pass it as a bare value) is safe to clean
# up after the synchronous join. Loop over a 16-capture closure local called
# directly and through apply() in parallel for 600k times: ~4.0 MiB vs ~105
# MiB before (C 2.2 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn apply(g: fn(int) -> int, x: int) -> int:\n    return g(x)\n'
    printf 'fn main():\n    total := 0\n    acc2 := 0\n'
    printf '    for i in 0..<600000:\n        f := mk(i)\n        acc := 0\n'
    printf '        parallel for j in 0..<4:\n            acc += f(j)\n            acc2 += apply(f, j)\n'
    printf '        total += acc + acc2\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/parcap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/parcap.ty" -o "$T/pcc" >"$T/pcc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/parcap.ty" -o "$T/pcll" >"$T/pcll.build" 2>&1; then
    echo "FAIL llvm-mem: parcap fixture build failed" >&2
    cat "$T/pcc.build" "$T/pcll.build" >&2
    exit 1
fi
CPC_KB=$(rss_kb "$T/pcc" pcc)
LPC_KB=$(rss_kb "$T/pcll" pcll)
if ! cmp -s "$T/pcc.out" "$T/pcll.out"; then
    echo "FAIL llvm-mem: parcap output parity mismatch" >&2
    exit 1
fi
PCLIMIT_KB=$((CPC_KB + 65536))
echo "llvm-mem: parcap peak RSS C ${CPC_KB} KiB vs LLVM ${LPC_KB} KiB (limit ${PCLIMIT_KB} KiB)"
if [ "$LPC_KB" -gt "$PCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM parcap peak RSS ${LPC_KB} KiB exceeds limit ${PCLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# PARFOR capture holder ownership: a holder containing a closure, captured by
# a parallel-for worker and only read through fields/calls, is cleanup-eligible
# after the synchronous join (_parfor_holder_uses_ok checks the header is free
# of the slot and reuses the holder read-only scanner on the body). Loop over
# a 16-capture holder read in parallel for 400k iterations: ~4.0 MiB vs ~72
# MiB before (C 2.2 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<400000:\n        h := Holder(mk(i), i)\n        acc := 0\n'
    printf '        parallel for j in 0..<4:\n            acc += h.f(j) + h.tag\n'
    printf '        total += acc\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/parhold.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/parhold.ty" -o "$T/phc" >"$T/phc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/parhold.ty" -o "$T/phll" >"$T/phll.build" 2>&1; then
    echo "FAIL llvm-mem: parhold fixture build failed" >&2
    cat "$T/phc.build" "$T/phll.build" >&2
    exit 1
fi
CPH_KB=$(rss_kb "$T/phc" phc)
LPH_KB=$(rss_kb "$T/phll" phll)
if ! cmp -s "$T/phc.out" "$T/phll.out"; then
    echo "FAIL llvm-mem: parhold output parity mismatch" >&2
    exit 1
fi
PHLIMIT_KB=$((CPH_KB + 65536))
echo "llvm-mem: parhold peak RSS C ${CPH_KB} KiB vs LLVM ${LPH_KB} KiB (limit ${PHLIMIT_KB} KiB)"
if [ "$LPH_KB" -gt "$PHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM parhold peak RSS ${LPH_KB} KiB exceeds limit ${PHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Map keys() iteration ownership: keys(m) returns a fresh key array that is
# moved into the loop local (no double clone) and the key-array local is
# cleanup-eligible, so both the key buffer and the map/closure values are
# released each iteration. Loop over a 2-entry map of 16-capture closures
# iterated with keys(m) 200k times: ~4.1 MiB vs ~191 MiB before (C 2.0 MiB,
# limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n        m := [0: mk(i), 1: mk(i)]\n'
    printf '        for k in keys(m):\n            total += m[k](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/keysloop.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/keysloop.ty" -o "$T/klc" >"$T/klc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/keysloop.ty" -o "$T/klll" >"$T/klll.build" 2>&1; then
    echo "FAIL llvm-mem: keysloop fixture build failed" >&2
    cat "$T/klc.build" "$T/klll.build" >&2
    exit 1
fi
CKL_KB=$(rss_kb "$T/klc" klc)
LKL_KB=$(rss_kb "$T/klll" klll)
if ! cmp -s "$T/klc.out" "$T/klll.out"; then
    echo "FAIL llvm-mem: keysloop output parity mismatch" >&2
    exit 1
fi
KLLIMIT_KB=$((CKL_KB + 65536))
echo "llvm-mem: keysloop peak RSS C ${CKL_KB} KiB vs LLVM ${LKL_KB} KiB (limit ${KLLIMIT_KB} KiB)"
if [ "$LKL_KB" -gt "$KLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM keysloop peak RSS ${LKL_KB} KiB exceeds limit ${KLLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Channel element ownership: send transfers or clones an owned value into the
# channel cell (fresh expressions move, local values clone), and recv/select/
# chan_copy_out adopt the channel-held value instead of cloning it again;
# Option temps bound from recv are fresh and cleanup-eligible, and send args
# to a local closure/holder are allowed by the local cleanup scanners. Loop
# over fresh closure, local closure and local holder send/recv 200k times:
# ~4.2 MiB vs >84 MiB before (local closure/holder leaks alone measured
# ~84 MiB at 200k; C 2.0 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    ch := channel(fn(int) -> int, 2)\n'
    printf '    chh := channel(Holder, 2)\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        f := mk(i)\n        send(ch, f)\n'
    printf '        match recv(ch):\n            Some(g): total += g(1) + f(2)\n            None: total += f(1)\n'
    printf '        send(ch, mk(i))\n'
    printf '        match recv(ch):\n            Some(g): total += g(1)\n            None: total += 0\n'
    printf '        h := Holder(mk(i), i)\n        send(chh, h)\n'
    printf '        match recv(chh):\n            Some(x): total += x.f(1)\n            None: total += h.tag\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/chanclo.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/chanclo.ty" -o "$T/cc_c" >"$T/cc_c.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/chanclo.ty" -o "$T/cc_l" >"$T/cc_l.build" 2>&1; then
    echo "FAIL llvm-mem: chanclo fixture build failed" >&2
    cat "$T/cc_c.build" "$T/cc_l.build" >&2
    exit 1
fi
CCC_KB=$(rss_kb "$T/cc_c" cc_c)
CLC_KB=$(rss_kb "$T/cc_l" cc_l)
if ! cmp -s "$T/cc_c.out" "$T/cc_l.out"; then
    echo "FAIL llvm-mem: chanclo output parity mismatch" >&2
    exit 1
fi
CCLIMIT_KB=$((CCC_KB + 65536))
echo "llvm-mem: chanclo peak RSS C ${CCC_KB} KiB vs LLVM ${CLC_KB} KiB (limit ${CCLIMIT_KB} KiB)"
if [ "$CLC_KB" -gt "$CCLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM chanclo peak RSS ${CLC_KB} KiB exceeds limit ${CCLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Select-bound channel element ownership: select recv adopts the claimed cell
# value and bound locals are cleaned up through loop/function exit collection
# (_select_slot_destroy_ok with SELECT-aware scanners), including closure and
# holder payloads. Loop over closure and holder select recvs 400k times:
# ~76 MiB closure select alone before (plus holder select), C 2.0 MiB, limit
# C+64 MiB.
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    ch := channel(fn(int) -> int, 1)\n'
    printf '    chh := channel(Holder, 1)\n    total := 0\n'
    printf '    for i in 0..<400000:\n'
    printf '        send(ch, mk(i))\n'
    printf '        select:\n            recv(ch, f):\n                total += f(1)\n            default:\n                total += 0\n'
    printf '        h := Holder(mk(i), i)\n        send(chh, h)\n'
    printf '        select:\n            recv(chh, x):\n                total += x.f(1) + x.tag\n            default:\n                total += h.tag\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/selclo.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/selclo.ty" -o "$T/slc" >"$T/slc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/selclo.ty" -o "$T/sll" >"$T/sll.build" 2>&1; then
    echo "FAIL llvm-mem: selclo fixture build failed" >&2
    cat "$T/slc.build" "$T/sll.build" >&2
    exit 1
fi
CSL_KB=$(rss_kb "$T/slc" slc)
LSL_KB=$(rss_kb "$T/sll" sll)
if ! cmp -s "$T/slc.out" "$T/sll.out"; then
    echo "FAIL llvm-mem: selclo output parity mismatch" >&2
    exit 1
fi
SLLIMIT_KB=$((CSL_KB + 65536))
echo "llvm-mem: selclo peak RSS C ${CSL_KB} KiB vs LLVM ${LSL_KB} KiB (limit ${SLLIMIT_KB} KiB)"
if [ "$LSL_KB" -gt "$SLLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM selclo peak RSS ${LSL_KB} KiB exceeds limit ${SLLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Abandoned channel ownership: a channel freed while owned values remain in
# its cells drains them with try_recv and destroys each payload before
# ty_ll_chan_free (only when the element type needs destruction). Loop over
# closure and holder channels that are sent, closed and left unconsumed 200k
# times: ~4.1 MiB vs ~76 MiB combined before (closure-only abandon measured
# ~38 MiB at 200k; C 2.0 MiB, limit C+64 MiB).
{
    printf 'struct Holder:\n    f: fn(int) -> int\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        ch := channel(fn(int) -> int, 1)\n        send(ch, mk(i))\n        close(ch)\n'
    printf '        chh := channel(Holder, 1)\n        send(chh, Holder(mk(i), i))\n        close(chh)\n'
    printf '        total += 1\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/chanaband.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/chanaband.ty" -o "$T/cac" >"$T/cac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/chanaband.ty" -o "$T/call" >"$T/call.build" 2>&1; then
    echo "FAIL llvm-mem: chanaband fixture build failed" >&2
    cat "$T/cac.build" "$T/call.build" >&2
    exit 1
fi
CAB_KB=$(rss_kb "$T/cac" cac)
LAB_KB=$(rss_kb "$T/call" call)
if ! cmp -s "$T/cac.out" "$T/call.out"; then
    echo "FAIL llvm-mem: chanaband output parity mismatch" >&2
    exit 1
fi
ABLIMIT_KB=$((CAB_KB + 65536))
echo "llvm-mem: chanaband peak RSS C ${CAB_KB} KiB vs LLVM ${LAB_KB} KiB (limit ${ABLIMIT_KB} KiB)"
if [ "$LAB_KB" -gt "$ABLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM chanaband peak RSS ${LAB_KB} KiB exceeds limit ${ABLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Nested map indexing ownership: a map-typed INDEX result is a fresh clone
# (_fresh_expr includes map-typed INDEX), and _expr_index destroys a fresh
# base map after cloning the lookup result (cloning closure results before
# destroying the base, and _callval's existing fresh-base path destroys the
# intermediate map after the call). Loop over a nested closure map read
# 200k times: ~3.6 MiB vs ~125 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n        m := [0: [1: mk(i)]]\n        total += m[0][1](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/mapmap.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapmap.ty" -o "$T/mmc" >"$T/mmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapmap.ty" -o "$T/mmll" >"$T/mmll.build" 2>&1; then
    echo "FAIL llvm-mem: mapmap fixture build failed" >&2
    cat "$T/mmc.build" "$T/mmll.build" >&2
    exit 1
fi
CMM_KB=$(rss_kb "$T/mmc" mmc)
LMM_KB=$(rss_kb "$T/mmll" mmll)
if ! cmp -s "$T/mmc.out" "$T/mmll.out"; then
    echo "FAIL llvm-mem: mapmap output parity mismatch" >&2
    exit 1
fi
MMLIMIT_KB=$((CMM_KB + 65536))
echo "llvm-mem: mapmap peak RSS C ${CMM_KB} KiB vs LLVM ${LMM_KB} KiB (limit ${MMLIMIT_KB} KiB)"
if [ "$LMM_KB" -gt "$MMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapmap peak RSS ${LMM_KB} KiB exceeds limit ${MMLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Map-of-array indexing ownership: map-typed INDEX results of any non-fun
# value type (arrays, maps, scalars) are fresh clones, so the callval
# fresh-base array path destroys the intermediate array clone after calling an
# element closure. Loop over a map of array-of-closure read/call 400k times:
# ~4.0 MiB vs ~96 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<400000:\n        m := [0: [mk(i)]]\n        total += m[0][0](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/maparr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maparr.ty" -o "$T/mac" >"$T/mac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maparr.ty" -o "$T/mall" >"$T/mall.build" 2>&1; then
    echo "FAIL llvm-mem: maparr fixture build failed" >&2
    cat "$T/mac.build" "$T/mall.build" >&2
    exit 1
fi
CMA_KB=$(rss_kb "$T/mac" mac)
LMA_KB=$(rss_kb "$T/mall" mall)
if ! cmp -s "$T/mac.out" "$T/mall.out"; then
    echo "FAIL llvm-mem: maparr output parity mismatch" >&2
    exit 1
fi
MALIMIT_KB=$((CMA_KB + 65536))
echo "llvm-mem: maparr peak RSS C ${CMA_KB} KiB vs LLVM ${LMA_KB} KiB (limit ${MALIMIT_KB} KiB)"
if [ "$LMA_KB" -gt "$MALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maparr peak RSS ${LMA_KB} KiB exceeds limit ${MALIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh-base map index closure binding: when m[0][1] yields a closure from a
# freshly cloned inner map, _expr_index clones the closure and destroys the
# base map, and _fresh_expr marks that fresh-base map INDEX result fresh so
# the LET moves it instead of cloning a second time. Loop binding a nested
# map closure 400k times: ~3.8 MiB vs ~76 MiB before (C 2.0 MiB, limit
# C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<400000:\n        m := [0: [1: mk(i)]]\n        f := m[0][1]\n        total += f(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/mapbind.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/mapbind.ty" -o "$T/mbc" >"$T/mbc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/mapbind.ty" -o "$T/mbll" >"$T/mbll.build" 2>&1; then
    echo "FAIL llvm-mem: mapbind fixture build failed" >&2
    cat "$T/mbc.build" "$T/mbll.build" >&2
    exit 1
fi
CMB_KB=$(rss_kb "$T/mbc" mbc)
LMB_KB=$(rss_kb "$T/mbll" mbll)
if ! cmp -s "$T/mbc.out" "$T/mbll.out"; then
    echo "FAIL llvm-mem: mapbind output parity mismatch" >&2
    exit 1
fi
MBLIMIT_KB=$((CMB_KB + 65536))
echo "llvm-mem: mapbind peak RSS C ${CMB_KB} KiB vs LLVM ${LMB_KB} KiB (limit ${MBLIMIT_KB} KiB)"
if [ "$LMB_KB" -gt "$MBLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM mapbind peak RSS ${LMB_KB} KiB exceeds limit ${MBLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh-array index cleanup: _fresh_expr treats an array-index result from a
# fresh base array as fresh, and _expr_index clones heap-bearing elements
# before destroying the fresh base array (buffer release + element destroy).
# Loop binding a closure and a map from fresh array literals 200k times:
# ~4.0 MiB vs ~175 MiB combined before (arrmapbind alone ~138 MiB, arrbind
# ~36 MiB; C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        f := [mk(i)][0]\n        total += f(1)\n'
    printf '        m := [[0: mk(i)]][0]\n        total += m[0](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/arrbind.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrbind.ty" -o "$T/abc" >"$T/abc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrbind.ty" -o "$T/abll" >"$T/abll.build" 2>&1; then
    echo "FAIL llvm-mem: arrbind fixture build failed" >&2
    cat "$T/abc.build" "$T/abll.build" >&2
    exit 1
fi
CAB2_KB=$(rss_kb "$T/abc" abc)
LAB2_KB=$(rss_kb "$T/abll" abll)
if ! cmp -s "$T/abc.out" "$T/abll.out"; then
    echo "FAIL llvm-mem: arrbind output parity mismatch" >&2
    exit 1
fi
AB2LIMIT_KB=$((CAB2_KB + 65536))
echo "llvm-mem: arrbind peak RSS C ${CAB2_KB} KiB vs LLVM ${LAB2_KB} KiB (limit ${AB2LIMIT_KB} KiB)"
if [ "$LAB2_KB" -gt "$AB2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrbind peak RSS ${LAB2_KB} KiB exceeds limit ${AB2LIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh struct field extraction ownership: a FIELD read whose base struct
# value is a fresh expression clones the selected field and destroys the
# temporary struct, so map/array/closure fields and the base's other fields
# are released. Loop over a fresh Box map/array field bindings and direct
# field chained calls 200k times: ~3.7 MiB vs ~339 MiB before (C 2.0 MiB,
# limit C+64 MiB).
{
    printf 'struct Box:\n    m: [int: fn(int) -> int]\n    a: [fn(int) -> int]\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn mkbox(n: int) -> Box:\n    return Box([0: mk(n)], [mk(n)], n)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        m := mkbox(i).m\n        total += m[0](1)\n'
    printf '        a := mkbox(i).a\n        total += a[0](1)\n'
    printf '        total += mkbox(i).tag\n'
    printf '        total += mkbox(i).m[0](1) + mkbox(i).a[0](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/freshfield.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/freshfield.ty" -o "$T/ffc" >"$T/ffc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/freshfield.ty" -o "$T/ffll" >"$T/ffll.build" 2>&1; then
    echo "FAIL llvm-mem: freshfield fixture build failed" >&2
    cat "$T/ffc.build" "$T/ffll.build" >&2
    exit 1
fi
CFF_KB=$(rss_kb "$T/ffc" ffc)
LFF_KB=$(rss_kb "$T/ffll" ffll)
if ! cmp -s "$T/ffc.out" "$T/ffll.out"; then
    echo "FAIL llvm-mem: freshfield output parity mismatch" >&2
    exit 1
fi
FFLIMIT_KB=$((CFF_KB + 65536))
echo "llvm-mem: freshfield peak RSS C ${CFF_KB} KiB vs LLVM ${LFF_KB} KiB (limit ${FFLIMIT_KB} KiB)"
if [ "$LFF_KB" -gt "$FFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM freshfield peak RSS ${LFF_KB} KiB exceeds limit ${FFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh tuple field extraction ownership: a TUPIDX read whose base tuple value
# is a fresh expression clones the selected field and destroys the temporary
# tuple, releasing its map/array/closure fields and sibling fields. Loop over
# fresh tuple map/array bindings and direct tuple field chained calls 200k
# times: ~4.1 MiB vs ~339 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn mkpair(n: int) -> ([int: fn(int) -> int], [fn(int) -> int], int):\n'
    printf '    return ([0: mk(n)], [mk(n)], n)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        m := mkpair(i).0\n        total += m[0](1)\n'
    printf '        a := mkpair(i).1\n        total += a[0](1)\n'
    printf '        total += mkpair(i).2\n'
    printf '        total += mkpair(i).0[0](1) + mkpair(i).1[0](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/freshtup.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/freshtup.ty" -o "$T/ftc" >"$T/ftc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/freshtup.ty" -o "$T/ftll" >"$T/ftll.build" 2>&1; then
    echo "FAIL llvm-mem: freshtup fixture build failed" >&2
    cat "$T/ftc.build" "$T/ftll.build" >&2
    exit 1
fi
CFT_KB=$(rss_kb "$T/ftc" ftc)
LFT_KB=$(rss_kb "$T/ftll" ftll)
if ! cmp -s "$T/ftc.out" "$T/ftll.out"; then
    echo "FAIL llvm-mem: freshtup output parity mismatch" >&2
    exit 1
fi
FTLIMIT_KB=$((CFT_KB + 65536))
echo "llvm-mem: freshtup peak RSS C ${CFT_KB} KiB vs LLVM ${LFT_KB} KiB (limit ${FTLIMIT_KB} KiB)"
if [ "$LFT_KB" -gt "$FTLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM freshtup peak RSS ${LFT_KB} KiB exceeds limit ${FTLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh temporary argument cleanup: _param_holder_read_ok now permits reading
# containers through INDEX/MAPGET and len/keys and recurses through CALLVAL
# callees, so _call destroys fresh map/array/closure-holder temporaries passed
# to read-only borrowed parameters. Loop over usem(mkbox(i).m),
# usea(mkbox(i).a), useb(mkbox(i)) 200k times: ~3.7 MiB vs ~339 MiB before
# (C 30 MiB, limit C+64 MiB).
{
    printf 'struct Box:\n    m: [int: fn(int) -> int]\n    a: [fn(int) -> int]\n    tag: int\n'
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn mkbox(n: int) -> Box:\n    return Box([0: mk(n)], [mk(n)], n)\n'
    printf 'fn usem(m: [int: fn(int) -> int]) -> int:\n    return m[0](1)\n'
    printf 'fn usea(a: [fn(int) -> int]) -> int:\n    return a[0](1)\n'
    printf 'fn useb(b: Box) -> int:\n    return b.m[0](1) + b.a[0](1)\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n'
    printf '        total += usem(mkbox(i).m)\n'
    printf '        total += usea(mkbox(i).a)\n'
    printf '        total += useb(mkbox(i))\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/temparg.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/temparg.ty" -o "$T/tac" >"$T/tac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/temparg.ty" -o "$T/tall" >"$T/tall.build" 2>&1; then
    echo "FAIL llvm-mem: temparg fixture build failed" >&2
    cat "$T/tac.build" "$T/tall.build" >&2
    exit 1
fi
CTA_KB=$(rss_kb "$T/tac" tac)
LTA_KB=$(rss_kb "$T/tall" tall)
if ! cmp -s "$T/tac.out" "$T/tall.out"; then
    echo "FAIL llvm-mem: temparg output parity mismatch" >&2
    exit 1
fi
TALIMIT_KB=$((CTA_KB + 65536))
echo "llvm-mem: temparg peak RSS C ${CTA_KB} KiB vs LLVM ${LTA_KB} KiB (limit ${TALIMIT_KB} KiB)"
if [ "$LTA_KB" -gt "$TALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM temparg peak RSS ${LTA_KB} KiB exceeds limit ${TALIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Fresh slice source cleanup: a non-view slice of a fresh source array owns its
# copied elements and destroys the source array after building the result.
# Loop over a closure slice of a fresh array literal 200k times: ~4.1 MiB vs
# ~89 MiB before (C 1.9 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<200000:\n        f := [mk(i), mk(i + 1)][0:1][0]\n        total += f(1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/freshslice.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/freshslice.ty" -o "$T/fsc" >"$T/fsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/freshslice.ty" -o "$T/fsll" >"$T/fsll.build" 2>&1; then
    echo "FAIL llvm-mem: freshslice fixture build failed" >&2
    cat "$T/fsc.build" "$T/fsll.build" >&2
    exit 1
fi
CFS_KB=$(rss_kb "$T/fsc" fsc)
LFS_KB=$(rss_kb "$T/fsll" fsll)
if ! cmp -s "$T/fsc.out" "$T/fsll.out"; then
    echo "FAIL llvm-mem: freshslice output parity mismatch" >&2
    exit 1
fi
FSLIMIT_KB=$((CFS_KB + 65536))
echo "llvm-mem: freshslice peak RSS C ${CFS_KB} KiB vs LLVM ${LFS_KB} KiB (limit ${FSLIMIT_KB} KiB)"
if [ "$LFS_KB" -gt "$FSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM freshslice peak RSS ${LFS_KB} KiB exceeds limit ${FSLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Slice-argument / fresh temp ownership: a slice argument whose source is
# fresh is materialized as an owned copied slice (source destroyed) instead of
# a view, while a view of a non-fresh source is borrowed and not destroyed;
# call temp cleanup destroys any fresh destroy-needed argument (map/array/
# holder/closure) passed to a read-only borrowed parameter. Loop over
# usea([mk(i), mk(i+1)][0:1]) plus fresh scalar array/map args 400k times:
# ~4.1 MiB vs >64 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn usea(a: [fn(int) -> int]) -> int:\n    return a[0](1)\n'
    printf 'fn usei(a: [int]) -> int:\n    return a[0]\n'
    printf 'fn usem(m: [int: int]) -> int:\n    return m[0]\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<400000:\n'
    printf '        total += usea([mk(i), mk(i + 1)][0:1])\n'
    printf '        total += usei([i, i + 1])\n'
    printf '        total += usem([0: i])\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/sliceview.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/sliceview.ty" -o "$T/svc" >"$T/svc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/sliceview.ty" -o "$T/svll" >"$T/svll.build" 2>&1; then
    echo "FAIL llvm-mem: sliceview fixture build failed" >&2
    cat "$T/svc.build" "$T/svll.build" >&2
    exit 1
fi
CSV_KB=$(rss_kb "$T/svc" svc)
LSV_KB=$(rss_kb "$T/svll" svll)
if ! cmp -s "$T/svc.out" "$T/svll.out"; then
    echo "FAIL llvm-mem: sliceview output parity mismatch" >&2
    exit 1
fi
SVLIMIT_KB=$((CSV_KB + 65536))
echo "llvm-mem: sliceview peak RSS C ${CSV_KB} KiB vs LLVM ${LSV_KB} KiB (limit ${SVLIMIT_KB} KiB)"
if [ "$LSV_KB" -gt "$SVLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM sliceview peak RSS ${LSV_KB} KiB exceeds limit ${SVLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Parallel-for channel loop variable cleanup: each claimed/direct-received
# channel element owns its transferred closure env; the channel loop destroys
# the loop variable on iteration end (and idempotently at break/exit), so
# consumer workers release each received closure. Spawn producer sending 500k
# closure messages through a channel consumed with parallel for: ~4.0 MiB vs
# ~90 MiB before. The C oracle itself keeps channel closure envs in its arena
# across the loop (~70-90 MiB), so this fixture uses an absolute 64 MiB limit
# (matching mapdestroy) to reject the LLVM leak.
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn produce(ch: Channel(fn(int) -> int), n: int) -> int:\n'
    printf '    for i in 0..<n:\n        send(ch, mk(i))\n    close(ch)\n    return n\n'
    printf 'fn main():\n    ch := channel(fn(int) -> int, 4)\n'
    printf '    t := spawn produce(ch, 500000)\n    total := 0\n'
    printf '    parallel for f in ch:\n        total += f(1)\n'
    printf '    println(str(total %% 1000003) + " " + str(wait(t)))\n'
} > "$T/wdir/parchan.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/parchan.ty" -o "$T/pcc" >"$T/pcc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/parchan.ty" -o "$T/pcll" >"$T/pcll.build" 2>&1; then
    echo "FAIL llvm-mem: parchan fixture build failed" >&2
    cat "$T/pcc.build" "$T/pcll.build" >&2
    exit 1
fi
CPC2_KB=$(rss_kb "$T/pcc" pcc)
LPC2_KB=$(rss_kb "$T/pcll" pcll)
if ! cmp -s "$T/pcc.out" "$T/pcll.out"; then
    echo "FAIL llvm-mem: parchan output parity mismatch" >&2
    exit 1
fi
PCLIMIT2_KB=65536
echo "llvm-mem: parchan peak RSS C ${CPC2_KB} KiB vs LLVM ${LPC2_KB} KiB (absolute limit ${PCLIMIT2_KB} KiB)"
if [ "$LPC2_KB" -gt "$PCLIMIT2_KB" ]; then
    echo "FAIL llvm-mem: LLVM parchan peak RSS ${LPC2_KB} KiB exceeds limit ${PCLIMIT2_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Option payload array decomposition cleanup: a fresh array local bound from
# an enum PAYLOAD is now covered by _owned_let_eligible (like ARRAY/CALL), so
# the match payload clone's buffer and element closures are destroyed.
# Loop over mkopt(i) returning Some([mk(i)]) matched into an array local
# 400k times: ~4.1 MiB vs ~76 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn mkopt(n: int) -> Option([fn(int) -> int]):\n    return Some([mk(n)])\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<400000:\n'
    printf '        match mkopt(i):\n'
    printf '            Some(a): total += a[0](1)\n'
    printf '            None: total += 0\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/optarr.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/optarr.ty" -o "$T/oac" >"$T/oac.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/optarr.ty" -o "$T/oall" >"$T/oall.build" 2>&1; then
    echo "FAIL llvm-mem: optarr fixture build failed" >&2
    cat "$T/oac.build" "$T/oall.build" >&2
    exit 1
fi
COA_KB=$(rss_kb "$T/oac" oac)
LOA_KB=$(rss_kb "$T/oall" oall)
if ! cmp -s "$T/oac.out" "$T/oall.out"; then
    echo "FAIL llvm-mem: optarr output parity mismatch" >&2
    exit 1
fi
OALIMIT_KB=$((COA_KB + 65536))
echo "llvm-mem: optarr peak RSS C ${COA_KB} KiB vs LLVM ${LOA_KB} KiB (limit ${OALIMIT_KB} KiB)"
if [ "$LOA_KB" -gt "$OALIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM optarr peak RSS ${LOA_KB} KiB exceeds limit ${OALIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Value-if/match declaration overwrite cleanup: a synthetic slot initialized to
# zero and assigned from a match payload clone must destroy its previous value
# on each overwrite and at loop end. A loop that binds a match-expression
# closure local and a match-expression array local from `Some(mk(...))`
# payloads holds ~4 MiB vs >64 MiB before (C 2.0 MiB, limit C+64 MiB).
{
    printf 'fn mk(n: int) -> fn(int) -> int:\n'
    j=0
    while [ "$j" -lt 15 ]; do
        printf '    c%s := n + %s\n' "$j" "$((j + 1))"
        j=$((j + 1))
    done
    printf '    return fn(x: int) -> int: x + n'
    k=1
    while [ "$k" -le 12 ]; do
        j=0
        while [ "$j" -lt 15 ]; do
            d=$(( (j + k) % 15 ))
            printf ' + c%s * c%s' "$j" "$d"
            j=$((j + 1))
        done
        k=$((k + 1))
    done
    printf '\n'
    printf 'fn mkarr(n: int) -> [fn(int) -> int]:\n    return [mk(n)]\n'
    printf 'fn mkopt(n: int) -> Option(fn(int) -> int):\n    return Some(mk(n))\n'
    printf 'fn main():\n    total := 0\n'
    printf '    for i in 0..<300000:\n'
    printf '        f := match mkopt(i):\n'
    printf '            Some(g): g\n            None: mk(0)\n'
    printf '        total += f(1)\n'
    printf '        a := match Some(mkarr(i)):\n'
    printf '            Some(x): x\n            None: mkarr(0)\n'
    printf '        total += a[0](1)\n'
    printf '    println(str(total %% 1000003))\n'
} > "$T/wdir/matchval.ty"
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/matchval.ty" -o "$T/mvc" >"$T/mvc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/matchval.ty" -o "$T/mvll" >"$T/mvll.build" 2>&1; then
    echo "FAIL llvm-mem: matchval fixture build failed" >&2
    cat "$T/mvc.build" "$T/mvll.build" >&2
    exit 1
fi
CMV_KB=$(rss_kb "$T/mvc" mvc)
LMV_KB=$(rss_kb "$T/mvll" mvll)
if ! cmp -s "$T/mvc.out" "$T/mvll.out"; then
    echo "FAIL llvm-mem: matchval output parity mismatch" >&2
    exit 1
fi
MVLIMIT_KB=$((CMV_KB + 65536))
echo "llvm-mem: matchval peak RSS C ${CMV_KB} KiB vs LLVM ${LMV_KB} KiB (limit ${MVLIMIT_KB} KiB)"
if [ "$LMV_KB" -gt "$MVLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM matchval peak RSS ${LMV_KB} KiB exceeds limit ${MVLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Non-closure struct/tuple/enum holder locals containing maps: holder cleanup is
# eligible whenever the holder is fully coverable and destroy-needed, without
# requiring a captured closure. An ineligible function (inout param) building
# a Box, tuple and enum from a 100-entry map per call 30k times holds ~3.7 MiB
# vs ~130 MiB before (C 2.0 MiB, limit C+64 MiB).
cat > "$T/wdir/holdermap.ty" <<'TY'
struct Box:
    m: [int: int]
    t: int
enum E:
    A([int: int])
    B
fn work(i: int, z: inout int) -> int:
    m := []int: int
    for j in 0..<100:
        m[j] = i + j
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
    for i in 0..<30000:
        total += work(i, &total)
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/holdermap.ty" -o "$T/hmc" >"$T/hmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/holdermap.ty" -o "$T/hmll" >"$T/hmll.build" 2>&1; then
    echo "FAIL llvm-mem: holdermap fixture build failed" >&2
    cat "$T/hmc.build" "$T/hmll.build" >&2
    exit 1
fi
CHM_KB=$(rss_kb "$T/hmc" hmc)
LHM_KB=$(rss_kb "$T/hmll" hmll)
if ! cmp -s "$T/hmc.out" "$T/hmll.out"; then
    echo "FAIL llvm-mem: holdermap output parity mismatch" >&2
    exit 1
fi
HMLIMIT_KB=$((CHM_KB + 65536))
echo "llvm-mem: holdermap peak RSS C ${CHM_KB} KiB vs LLVM ${LHM_KB} KiB (limit ${HMLIMIT_KB} KiB)"
if [ "$LHM_KB" -gt "$HMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM holdermap peak RSS ${LHM_KB} KiB exceeds limit ${HMLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# SoA local buffer cleanup: SoA locals are destroy-needed and their per-field
# buffers are released at scope exit, so an ineligible function (inout param)
# pushing 1000 P elements per call 5000 times stays near 4 MiB instead of
# leaking ~84 MiB of root-context SoA buffers (C 1.9 MiB, limit C+64 MiB).
cat > "$T/wdir/soapush.ty" <<'TY'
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
    total := 0
    for i in 0..<5000:
        total += work(1000, &z)
    println(str(total) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/soapush.ty" -o "$T/spc" >"$T/spc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/soapush.ty" -o "$T/spll" >"$T/spll.build" 2>&1; then
    echo "FAIL llvm-mem: soapush fixture build failed" >&2
    cat "$T/spc.build" "$T/spll.build" >&2
    exit 1
fi
CSP_KB=$(rss_kb "$T/spc" spc)
LSP_KB=$(rss_kb "$T/spll" spll)
if ! cmp -s "$T/spc.out" "$T/spll.out"; then
    echo "FAIL llvm-mem: soapush output parity mismatch" >&2
    exit 1
fi
SPLIMIT_KB=$((CSP_KB + 65536))
echo "llvm-mem: soapush peak RSS C ${CSP_KB} KiB vs LLVM ${LSP_KB} KiB (limit ${SPLIMIT_KB} KiB)"
if [ "$LSP_KB" -gt "$SPLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM soapush peak RSS ${LSP_KB} KiB exceeds limit ${SPLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# SoA field inside a struct holder: _holder_ok treats SoA as a release-safe
# field and push into a holder-rooted SoA place stays holder-local, so the Box
# cleanup destroys its SoA buffers at scope exit. 5000 inout calls pushing
# 1000 P entries through Box.xs hold ~3.7 MiB vs ~84 MiB before (C 2.0 MiB,
# limit C+64 MiB).
cat > "$T/wdir/soaholder.ty" <<'TY'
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
    total := 0
    for i in 0..<5000:
        total += work(1000, &z)
    println(str(total) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/soaholder.ty" -o "$T/shc" >"$T/shc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/soaholder.ty" -o "$T/shll" >"$T/shll.build" 2>&1; then
    echo "FAIL llvm-mem: soaholder fixture build failed" >&2
    cat "$T/shc.build" "$T/shll.build" >&2
    exit 1
fi
CSH_KB=$(rss_kb "$T/shc" shc)
LSH_KB=$(rss_kb "$T/shll" shll)
if ! cmp -s "$T/shc.out" "$T/shll.out"; then
    echo "FAIL llvm-mem: soaholder output parity mismatch" >&2
    exit 1
fi
SHLIMIT_KB=$((CSH_KB + 65536))
echo "llvm-mem: soaholder peak RSS C ${CSH_KB} KiB vs LLVM ${LSH_KB} KiB (limit ${SHLIMIT_KB} KiB)"
if [ "$LSH_KB" -gt "$SHLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM soaholder peak RSS ${LSH_KB} KiB exceeds limit ${SHLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Arrays of non-closure holder elements (maps/arrays/structs): array element
# cleanup no longer requires a captured closure, so an ineligible function
# returning len of a 20-map array literal frees every element map and the
# array buffer. 20000 calls hold ~3.8 MiB vs ~176 MiB before (C 1.7 MiB,
# limit C+64 MiB).
cat > "$T/wdir/arrmap.ty" <<'TY'
fn work(z: inout int) -> int:
    a := [[0: 1], [1: 2], [2: 3], [3: 4], [4: 5], [5: 6], [6: 7], [7: 8], [8: 9], [9: 10],
          [10: 11], [11: 12], [12: 13], [13: 14], [14: 15], [15: 16], [16: 17], [17: 18],
          [18: 19], [19: 20]]
    z += 1
    return len(a)
fn main():
    z := 0
    total := 0
    for i in 0..<20000:
        total += work(&z)
    println(str(total) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrmap.ty" -o "$T/amc" >"$T/amc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrmap.ty" -o "$T/amll" >"$T/amll.build" 2>&1; then
    echo "FAIL llvm-mem: arrmap fixture build failed" >&2
    cat "$T/amc.build" "$T/amll.build" >&2
    exit 1
fi
CAM_KB=$(rss_kb "$T/amc" amc)
LAM_KB=$(rss_kb "$T/amll" amll)
if ! cmp -s "$T/amc.out" "$T/amll.out"; then
    echo "FAIL llvm-mem: arrmap output parity mismatch" >&2
    exit 1
fi
AMLIMIT_KB=$((CAM_KB + 65536))
echo "llvm-mem: arrmap peak RSS C ${CAM_KB} KiB vs LLVM ${LAM_KB} KiB (limit ${AMLIMIT_KB} KiB)"
if [ "$LAM_KB" -gt "$AMLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrmap peak RSS ${LAM_KB} KiB exceeds limit ${AMLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Scalar by-ref function regions: a function with a scalar inout parameter is
# still fnreg-eligible, so promoted-loop escape blocks are released at function
# exit. Pushing 100 maps (100 entries each) into an array inside work(100) and
# calling it 1000 times holds ~6 MiB vs ~755 MiB before (C 2.5 MiB, limit
# C+64 MiB).
cat > "$T/wdir/arrmap_push.ty" <<'TY'
fn work(n: int, z: inout int) -> int:
    a: [[int: int]] = []
    for i in 0..<n:
        m := []int: int
        for j in 0..<100:
            m[j] = i + j
        push(a, m)
    z += 1
    return len(a)
fn main():
    z := 0
    total := 0
    for i in 0..<1000:
        total += work(100, &z)
    println(str(total) + " " + str(z))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/arrmap_push.ty" -o "$T/ampc" >"$T/ampc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/arrmap_push.ty" -o "$T/amppll" >"$T/amppll.build" 2>&1; then
    echo "FAIL llvm-mem: arrmap_push fixture build failed" >&2
    cat "$T/ampc.build" "$T/amppll.build" >&2
    exit 1
fi
CAMP_KB=$(rss_kb "$T/ampc" ampc)
LAMP_KB=$(rss_kb "$T/amppll" amppll)
if ! cmp -s "$T/ampc.out" "$T/amppll.out"; then
    echo "FAIL llvm-mem: arrmap_push output parity mismatch" >&2
    exit 1
fi
AMPLIMIT_KB=$((CAMP_KB + 65536))
echo "llvm-mem: arrmappush peak RSS C ${CAMP_KB} KiB vs LLVM ${LAMP_KB} KiB (limit ${AMPLIMIT_KB} KiB)"
if [ "$LAMP_KB" -gt "$AMPLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM arrmappush peak RSS ${LAMP_KB} KiB exceeds limit ${AMPLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Heap-free struct by-ref params are also fnreg-eligible: an inout scalar-only
# Sink does not let heap escape, so a function building a SoA of map-bearing
# Rows over 1000 calls reclaims all allocations at return. Holds ~3.9 MiB vs
# ~135 MiB before (C 2.2 MiB, limit C+64 MiB).
cat > "$T/wdir/soamaprow.ty" <<'TY'
struct Sink:
    n: int
struct Row:
    m: [int: int]
    tag: int
fn work(n: int, s: inout Sink) -> int:
    xs := soa []Row
    for i in 0..<n:
        m := []int: int
        for j in 0..<20:
            m[j] = i + j
        push(xs, Row(m, i))
    s.n += 1
    return len(xs)
fn main():
    s := Sink(0)
    total := 0
    for i in 0..<1000:
        total += work(100, &s)
    println(str(total) + " " + str(s.n))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/soamaprow.ty" -o "$T/smrc" >"$T/smrc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/soamaprow.ty" -o "$T/smrll" >"$T/smrll.build" 2>&1; then
    echo "FAIL llvm-mem: soamaprow fixture build failed" >&2
    cat "$T/smrc.build" "$T/smrll.build" >&2
    exit 1
fi
CSMR_KB=$(rss_kb "$T/smrc" smrc)
LSMR_KB=$(rss_kb "$T/smrll" smrll)
if ! cmp -s "$T/smrc.out" "$T/smrll.out"; then
    echo "FAIL llvm-mem: soamaprow output parity mismatch" >&2
    exit 1
fi
SMRLIMIT_KB=$((CSMR_KB + 65536))
echo "llvm-mem: soamaprow peak RSS C ${CSMR_KB} KiB vs LLVM ${LSMR_KB} KiB (limit ${SMRLIMIT_KB} KiB)"
if [ "$LSMR_KB" -gt "$SMRLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM soamaprow peak RSS ${LSMR_KB} KiB exceeds limit ${SMRLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Region-context map growth recycling: a map built inside a scalar function
# region allocates malloc-header key/value buffers and side indexes owned by
# the region frame, so geometric growth reallocs and frees dead generations
# instead of abandoning bump prefixes until function return. 3 calls building
# 1M-entry int maps: 55.6 MiB vs 110.4 MiB before (C 51.9 MiB, limit C+32 MiB).
cat > "$T/wdir/regmap.ty" <<'TY'
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(k: int) -> int:
    z := 0
    m := []int: int
    for i in 0..<1000000:
        z = bump(&z)
        m[i + k] = i
    acc := 0
    for i in 0..<1000000:
        acc += m.get(i + k, 0)
    return (acc + z) % 1000003
fn main():
    total := 0
    for r in 0..<3:
        total += work(r)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/regmap.ty" -o "$T/rmc" >"$T/rmc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/regmap.ty" -o "$T/rmll" >"$T/rmll.build" 2>&1; then
    echo "FAIL llvm-mem: regmap fixture build failed" >&2
    cat "$T/rmc.build" "$T/rmll.build" >&2
    exit 1
fi
CR_KB=$(rss_kb "$T/rmc" rmc)
LR_KB=$(rss_kb "$T/rmll" rmll)
if ! cmp -s "$T/rmc.out" "$T/rmll.out"; then
    echo "FAIL llvm-mem: regmap output parity mismatch" >&2
    exit 1
fi
RLIMIT_KB=$((CR_KB + 32768))
echo "llvm-mem: regmap peak RSS C ${CR_KB} KiB vs LLVM ${LR_KB} KiB (limit ${RLIMIT_KB} KiB)"
if [ "$LR_KB" -gt "$RLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM regmap peak RSS ${LR_KB} KiB exceeds limit ${RLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Region-context SoA field growth recycling: SoA field buffers in a function
# region use the same owned malloc-header path so each field grows by realloc
# and the region frees the final header. 3 calls building 8-field 500k-element
# SoA: 41.7 MiB vs 94.0 MiB before (C 66.0 MiB, limit C+16 MiB).
cat > "$T/wdir/regsoa.ty" <<'TY'
struct P:
    a: int
    b: int
    c: int
    d: int
    e: int
    f: int
    g: int
    h: int
fn bump(v: inout int) -> int:
    v += 1
    return v
fn work(k: int) -> int:
    z := 0
    ps := soa []P
    for i in 0..<500000:
        z = bump(&z)
        push(ps, P(i + k, i + 1, i + 2, i + 3, i + 4, i + 5, i + 6, i + 7))
    acc := 0
    for i in 0..<500000:
        acc += ps[i].a + ps[i].h
    return (acc + z) % 1000003
fn main():
    total := 0
    for r in 0..<3:
        total += work(r)
    println(str(total))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/regsoa.ty" -o "$T/rsc" >"$T/rsc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/regsoa.ty" -o "$T/rsll" >"$T/rsll.build" 2>&1; then
    echo "FAIL llvm-mem: regsoa fixture build failed" >&2
    cat "$T/rsc.build" "$T/rsll.build" >&2
    exit 1
fi
CSR_KB=$(rss_kb "$T/rsc" rsc)
LSR_KB=$(rss_kb "$T/rsll" rsll)
if ! cmp -s "$T/rsc.out" "$T/rsll.out"; then
    echo "FAIL llvm-mem: regsoa output parity mismatch" >&2
    exit 1
fi
RSLIMIT_KB=$((CSR_KB + 16384))
echo "llvm-mem: regsoa peak RSS C ${CSR_KB} KiB vs LLVM ${LSR_KB} KiB (limit ${RSLIMIT_KB} KiB)"
if [ "$LSR_KB" -gt "$RSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM regsoa peak RSS ${LSR_KB} KiB exceeds limit ${RSLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Ineligible by-ref heap functions now carry a plain function region with
# by-ref heap writes promoted to escape blocks, and heap-returning callee
# copy-out targets the active caller region instead of accumulating durable
# escape blocks. 20000 calls that clone a 64-child recursive Tree and call a
# heap-returning mk(): 5.9 MiB vs 46.6 MiB before (C 1.97 MiB, limit C+16 MiB).
cat > "$T/wdir/areg_fn.ty" <<'TY'
struct Tree:
    v: int
    kids: [Tree]
struct Box:
    roots: [Tree]
    tick: int
fn mk(n: int) -> Tree:
    return Tree(n, [Tree(n + 1, []Tree), Tree(n + 2, []Tree)])
fn work(g: inout Box, k: int) -> int:
    g.tick += 1
    t := g.roots[0]
    m := mk(k)
    return t.v + len(t.kids) + m.v + len(m.kids) + g.tick
fn main():
    kids := []Tree
    for i in 0..<64:
        push(kids, Tree(i, []Tree))
    box := Box([Tree(7, kids)], 0)
    total := 0
    for i in 0..<20000:
        total += work(&box, i % 9)
    println(str(total % 1000003))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/areg_fn.ty" -o "$T/afc" >"$T/afc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/areg_fn.ty" -o "$T/afll" >"$T/afll.build" 2>&1; then
    echo "FAIL llvm-mem: areg_fn fixture build failed" >&2
    cat "$T/afc.build" "$T/afll.build" >&2
    exit 1
fi
CAF_KB=$(rss_kb "$T/afc" afc)
LAF_KB=$(rss_kb "$T/afll" afll)
if ! cmp -s "$T/afc.out" "$T/afll.out"; then
    echo "FAIL llvm-mem: areg_fn output parity mismatch" >&2
    exit 1
fi
AFLIMIT_KB=$((CAF_KB + 16384))
echo "llvm-mem: areg_fn peak RSS C ${CAF_KB} KiB vs LLVM ${LAF_KB} KiB (limit ${AFLIMIT_KB} KiB)"
if [ "$LAF_KB" -gt "$AFLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM areg_fn peak RSS ${LAF_KB} KiB exceeds limit ${AFLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# Map value replacement in main (ineligible function): overwriting string
# map values, string-array map values, holders and enum payloads must release
# displaced strings/buffers instead of retaining them. 20000 string writes +
# 15000 array/holder/payload writes: ~1.1 MiB vs >96 MiB OOM before (C 1.1 MiB,
# limit C+8 MiB).
cat > "$T/wdir/maprep_scale.ty" <<'TY'
struct Box:
    items: [string]
enum Payload:
    Empty
    Items([string])
fn make_value() -> string:
    value := ""
    for i := 0; i < 1024; i += 1:
        value += "x"
    return value
fn main():
    m := []string: string
    value := make_value()
    for i := 0; i < 20000; i += 1:
        m["same"] = value
    values := [value, value, value, value]
    nested := []string: [string]
    for i := 0; i < 15000; i += 1:
        nested["same"] = values
    boxes := []int: Box
    for i := 0; i < 15000; i += 1:
        boxes[0] = Box(values)
    payloads := []int: Payload
    for i := 0; i < 15000; i += 1:
        payloads[0] = Items(values)
    match payloads[0]:
        Items(items):
            println(str(len(m)) + " " + str(len(m["same"])) + " " +
                str(len(nested["same"])) + " " + str(len(boxes[0].items)) + " " +
                str(len(items)))
        Empty:
            println("empty")
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/maprep_scale.ty" -o "$T/msc" >"$T/msc.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/maprep_scale.ty" -o "$T/msll" >"$T/msll.build" 2>&1; then
    echo "FAIL llvm-mem: maprep_scale fixture build failed" >&2
    cat "$T/msc.build" "$T/msll.build" >&2
    exit 1
fi
CMS_KB=$(rss_kb "$T/msc" msc)
LMS_KB=$(rss_kb "$T/msll" msll)
if ! cmp -s "$T/msc.out" "$T/msll.out"; then
    echo "FAIL llvm-mem: maprep_scale output parity mismatch" >&2
    exit 1
fi
MSLIMIT_KB=$((CMS_KB + 8192))
echo "llvm-mem: maprep_scale peak RSS C ${CMS_KB} KiB vs LLVM ${LMS_KB} KiB (limit ${MSLIMIT_KB} KiB)"
if [ "$LMS_KB" -gt "$MSLIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM maprep_scale peak RSS ${LMS_KB} KiB exceeds limit ${MSLIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
# In-place field/struct replacement in an inout helper: replacing arrays and
# structs-of-arrays every iteration releases displaced buffers. 20000 steps:
# ~1.1 MiB vs 18.4 MiB before (C 1.1 MiB, limit C+8 MiB).
cat > "$T/wdir/repl_scale.ty" <<'TY'
struct List:
    verts: [float]
    idx: [int]
struct Session:
    args: [int]
    cur: List
    other: List
fn make(n: int) -> List:
    l := List([]float, []int)
    for i := 0; i < n; i += 1:
        push(l.verts, to_float(i))
        push(l.idx, i)
    return l
fn step(s: inout Session, k: int):
    s.args = []int
    for i := 0; i < 1 + k % 9; i += 1:
        push(s.args, i)
    s.cur = make(10 + k % 37)
    s.other = s.cur
fn main():
    s := Session([]int, make(1), make(1))
    t := 0
    for k := 0; k < 20000; k += 1:
        step(&s, k)
        t += len(s.args) + len(s.other.idx)
    println(str(t))
TY
if ! "$TY" --backend=c --cc "$CC" "$T/wdir/repl_scale.ty" -o "$T/rsc2" >"$T/rsc2.build" 2>&1 ||
        ! "$TY" --backend=llvm --cc "$CC" "$T/wdir/repl_scale.ty" -o "$T/rsll2" >"$T/rsll2.build" 2>&1; then
    echo "FAIL llvm-mem: repl_scale fixture build failed" >&2
    cat "$T/rsc2.build" "$T/rsll2.build" >&2
    exit 1
fi
CRS2_KB=$(rss_kb "$T/rsc2" rsc2)
LRS2_KB=$(rss_kb "$T/rsll2" rsll2)
if ! cmp -s "$T/rsc2.out" "$T/rsll2.out"; then
    echo "FAIL llvm-mem: repl_scale output parity mismatch" >&2
    exit 1
fi
RS2LIMIT_KB=$((CRS2_KB + 8192))
echo "llvm-mem: repl_scale peak RSS C ${CRS2_KB} KiB vs LLVM ${LRS2_KB} KiB (limit ${RS2LIMIT_KB} KiB)"
if [ "$LRS2_KB" -gt "$RS2LIMIT_KB" ]; then
    echo "FAIL llvm-mem: LLVM repl_scale peak RSS ${LRS2_KB} KiB exceeds limit ${RS2LIMIT_KB} KiB" >&2
    exit 1
fi
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
