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
if ! "$TY" --cc "$CC" "$T/temps.ty" -o "$T/c" >"$T/c.build" 2>&1 ||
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
if ! "$TY" --cc "$CC" "$T/wdir/workers.ty" -o "$T/wc" >"$T/wc.build" 2>&1 ||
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
if ! "$TY" --cc "$CC" "$T/wdir/tasks.ty" -o "$T/tc" >"$T/tc.build" 2>&1 ||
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
if ! "$TY" --cc "$CC" "$T/wdir/funcs.ty" -o "$T/fc" >"$T/fc.build" 2>&1 ||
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
echo "llvm-mem: PASS (output parity; LLVM peak RSS bounded)"
