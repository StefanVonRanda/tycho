#!/bin/sh
# Work-stealing core:thread lane: parity fixture against its golden under the
# native build, ASan+UBSan+LSan and TSan (checking each sanitizer runtime is
# actually linked), then a repeatable skewed-workload benchmark comparing
# par_map_ws with static par_map. Medians over 7 reps; timing lines are
# informational and expected to vary with host load.
set -u
cd "$(dirname "$0")/.." || exit 2
CC="${CC:-cc}"
TYCHOC="${TYCHOC:-./tychoc1}"
export TYCHO_CORELIB="$PWD/corelib"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
case "$(uname -s)" in Darwin) TYCHO_LSAN=0 ;; *) TYCHO_LSAN=1 ;; esac
export ASAN_OPTIONS="detect_leaks=$TYCHO_LSAN:halt_on_error=1"
export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
export TSAN_OPTIONS="halt_on_error=1"
case "$(uname -s)" in
    *MSYS*|*MINGW*|*CYGWIN*) IS_WINDOWS=1; EXE=".exe" ;;
    *) IS_WINDOWS=0; EXE="" ;;
esac

fixture=corelib/test/thread_ws/main.ty
gold=corelib/test/thread_ws.out
[ -x "$TYCHOC" ] || { echo "work-stealing: no $TYCHOC -- run 'make' first" >&2; exit 2; }
[ -f "$gold" ] || { echo "work-stealing: missing golden $gold" >&2; exit 2; }

pass=0
fail=0
note() { echo "FAIL work-stealing: $*" >&2; fail=$((fail + 1)); }

runtime_linked() { # bin tag
    bin=$1; tag=$2
    if [ "$tag" = asan ]; then
        lpat='libasan|libclang_rt\.asan'; spat='__asan_'
    else
        lpat='libtsan|libclang_rt\.tsan'; spat='__tsan_'
    fi
    if command -v ldd >/dev/null 2>&1 && ldd "$bin" 2>/dev/null | grep -Eq "$lpat"; then
        return 0
    fi
    if command -v nm >/dev/null 2>&1 && nm "$bin" 2>/dev/null | grep -q "$spat"; then
        return 0
    fi
    return 1
}

run_variant() { # tag cflags
    tag=$1; flags=$2
    bin="$TMP/ws.$tag$EXE"
    if ! TYCHO_CFLAGS="$flags" "$TYCHOC" --cc "$CC" "$fixture" -o "$bin" >"$TMP/$tag.build" 2>&1; then
        note "$tag build"; sed 's/^/      /' "$TMP/$tag.build"; return
    fi
    if [ "$tag" != nat ] && ! runtime_linked "$bin" "$tag"; then
        note "$tag sanitizer runtime not linked into $bin"; return
    fi
    "$bin" >"$TMP/$tag.out" 2>"$TMP/$tag.err"; rc=$?
    if [ "$rc" -ne 0 ]; then
        note "$tag run (exit $rc)"; sed 's/^/      /' "$TMP/$tag.err"; return
    fi
    if [ -s "$TMP/$tag.err" ]; then
        note "$tag stderr"; sed 's/^/      /' "$TMP/$tag.err"; return
    fi
    if ! cmp -s "$TMP/$tag.out" "$gold"; then
        note "$tag output != $gold"; diff "$gold" "$TMP/$tag.out" | sed 's/^/      /'; return
    fi
    echo "ok   work-stealing fixture ($tag$([ "$tag" = nat ] || echo ', runtime linked'))"
    pass=$((pass + 1))
}

run_variant nat "-O3"
if [ "$IS_WINDOWS" = 1 ]; then
    echo "SKIP work-stealing asan/tsan (mingw sanitizer runtimes unavailable)"
else
    run_variant asan "-fsanitize=address,undefined -fno-sanitize-recover=all -g -O1"
    run_variant tsan "-fsanitize=thread -g -O1"
fi

cat > "$TMP/bench.ty" <<'TY'
package main

import "core:thread"
import "core:time"

const HEAVY = 16
const HEAVY_MS = 2
const TAIL_N = 32
const TAIL_SLOW = 9
const TAIL_SLOW_MS = 8
const TAIL_MS = 1
const REPS = 7

fn result_i(i: int) -> int:
    return i * 7 + 3

fn cluster_cost(i: int) -> int:
    if i < HEAVY:
        time.sleep_ms(HEAVY_MS)
    return result_i(i)

fn tail_cost(i: int) -> int:
    if i == TAIL_SLOW:
        time.sleep_ms(TAIL_SLOW_MS)
    else:
        time.sleep_ms(TAIL_MS)
    return result_i(i)

fn same_int(a: [int], b: [int]) -> bool:
    if len(a) != len(b):
        return false
    for i := 0; i < len(a); i += 1:
        if a[i] != b[i]:
            return false
    return true

fn median(xs: [int]) -> int:
    s := []int
    for x in xs:
        push(s, x)
    for i := 1; i < len(s); i += 1:
        v := s[i]
        j := i - 1
        for j >= 0:
            if s[j] <= v:
                break
            s[j + 1] = s[j]
            j -= 1
        s[j + 1] = v
    return s[len(s) / 2]

fn bench_static(xs: [int], workers: int, f: fn(int) -> int) -> int:
    ts := []int
    for r := 0; r < REPS; r += 1:
        sw := time.start()
        out := thread.par_map(xs, workers, f)
        dt := time.elapsed_ns(sw)
        if len(out) != len(xs):
            die("work-stealing benchmark: short static result")
        push(ts, dt)
    return median(ts)

fn bench_ws(xs: [int], workers: int, f: fn(int) -> int) -> int:
    ts := []int
    for r := 0; r < REPS; r += 1:
        sw := time.start()
        out := thread.par_map_ws(xs, workers, f)
        dt := time.elapsed_ns(sw)
        if len(out) != len(xs):
            die("work-stealing benchmark: short ws result")
        push(ts, dt)
    return median(ts)

fn main():
    cxs := []int
    for i := 0; i < 256; i += 1:
        push(cxs, i)
    txs := []int
    for i := 0; i < TAIL_N; i += 1:
        push(txs, i)
    ok := same_int(thread.par_map(cxs, 4, cluster_cost), thread.par_map_ws(cxs, 4, cluster_cost))
    if not same_int(thread.par_map(txs, 4, tail_cost), thread.par_map_ws(txs, 4, tail_cost)):
        ok = false
    println("parity=" + str(ok))
    if not ok:
        die("work-stealing benchmark: parity mismatch")
    sc := bench_static(cxs, 4, cluster_cost)
    wc := bench_ws(cxs, 4, cluster_cost)
    st := bench_static(txs, 4, tail_cost)
    wt := bench_ws(txs, 4, tail_cost)
    println("cluster static_us=" + str(sc / 1000) + " ws_us=" + str(wc / 1000) + " speedup_x100=" + str(sc * 100 / wc))
    println("tail static_us=" + str(st / 1000) + " ws_us=" + str(wt / 1000) + " speedup_x100=" + str(st * 100 / wt))
TY

if ! TYCHO_CFLAGS="-O3" "$TYCHOC" --cc "$CC" "$TMP/bench.ty" -o "$TMP/bench$EXE" >"$TMP/bench.build" 2>&1; then
    note "benchmark build"; sed 's/^/      /' "$TMP/bench.build"
else
    "$TMP/bench$EXE" >"$TMP/bench.out" 2>"$TMP/bench.err"; rc=$?
    if [ "$rc" -ne 0 ] || ! grep -q '^parity=true$' "$TMP/bench.out"; then
        note "benchmark parity/run (exit $rc)"; sed 's/^/      /' "$TMP/bench.err"; sed 's/^/      /' "$TMP/bench.out"
    else
        echo "bench work-stealing (parity first; medians over 7 reps; timing noise expected):"
        sed 's/^/      /' "$TMP/bench.out"
    fi
fi

echo "work-stealing: passed $pass variant(s), failed $fail"
[ "$fail" -eq 0 ] || exit 1
