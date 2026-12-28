#!/bin/sh
# Preliminary apples-to-apples benchmark: default C backend (clang) vs the
# prototype LLVM IR backend (clang), over programs in both subsets. Fixtures
# are generated under the temp dir so the compiler corpora stay fixed. Parity
# (stdout, stderr, exit status) is required before any timing. Not part of
# `make test`: compile + 8 ABBA reps takes ~25-35 s.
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
[ -x "$TY" ] || { echo "llvm-perf: no $TY -- run make tychoc" >&2; exit 1; }
CC="${LLVM_PERF_CC:-clang}"
if ! command -v "$CC" >/dev/null 2>&1; then
    echo "llvm-perf: SKIP ($CC not found; LLVM backend benchmarks not run)" >&2
    exit 0
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "llvm-perf: python3 not found" >&2; exit 1
fi
REPS="${LLVM_PERF_REPS:-8}"
T="${TMPDIR:-/tmp}/tycho-llvm-perf.$$"
rm -rf "$T"
mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM

mk() { cat > "$T/$1.ty"; }

mk arith <<'TY'
fn main():
    acc := 12345
    for i := 1; i <= 40000000; i += 1:
        acc = (acc * 1103515245 + i) & 2147483647
        if acc % 97 == 0:
            acc = acc ^ (i << 2)
        elif acc % 13 == 0:
            acc = acc - (i >> 1)
    println(str(acc))
TY

mk recursion <<'TY'
fn fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

fn ack(m: int, n: int) -> int:
    if m == 0:
        return n + 1
    if n == 0:
        return ack(m - 1, 1)
    return ack(m - 1, ack(m, n - 1))

fn main():
    println(str(fib(38)) + " " + str(ack(3, 7)))
TY

mk arrays_vectors <<'TY'
fn main():
    xs := []int
    for i := 0; i < 1000000; i += 1:
        push(xs, (i * 7) % 100003)
    s := 0
    for i := 0; i < len(xs); i += 1:
        s = (s + xs[i]) % 1000000007
    a: [8]int = [1, 2, 3, 4, 5, 6, 7, 8]
    v: vector[4]f32 = [0.5, 1.0, 1.5, 2.0]
    acc := 0
    for i := 1; i <= 50000000; i += 1:
        j := i & 7
        a[j] = a[j] + i * 3 - (a[(j + 1) & 7] >> 1)
        v = v * 0.5 + 0.25
        acc += a[j] + to_int(v[0]) + to_int(v[3])
    println(str(len(xs)) + " " + str(s) + " " + str(acc) + " " + str(v))
TY

mk enums_match <<'TY'
struct Vec2:
    x: int
    y: int

enum Op:
    Add(int)
    Sub(int)
    Mul(int)
    Neg

fn apply(op: Op, v: Vec2) -> Vec2:
    match op:
        Add(k): return Vec2(v.x + k, v.y + k * 2)
        Sub(k): return Vec2(v.x - k, v.y - k)
        Mul(k): return Vec2(v.x * k, v.y * k)
        Neg: return Vec2(0 - v.x, 0 - v.y)

fn main():
    v := Vec2(3, 5)
    ops := [Add(7), Sub(2), Mul(3), Neg]
    acc := 0
    for i := 0; i < 120000000; i += 1:
        op := ops[i & 3]
        v = apply(op, v)
        t := (v.x, v.y, i)
        acc += t.0 + t.1 + t.2
    println(str(v.x) + " " + str(v.y) + " " + str(acc))
TY

mk map_int <<'TY'
fn main():
    m := []int: int
    for i := 0; i < 64; i += 1:
        m[i] = i * 3 + 1
    acc := 0
    for i := 0; i < 12000000; i += 1:
        k := i & 63
        m[k] = m.get(k, 0) + (i & 7)
        if i & 15 == 0:
            acc = (acc + m.get((k + 1) & 63, -1)) % 1000000007
        else:
            if k in m:
                acc += 1
    println(str(len(m)) + " " + str(m.get(3, 0)) + " " + str(acc))
TY

mk map_string <<'TY'
fn main():
    keys := ["alpha", "beta", "gamma", "delta", "eps", "zeta", "eta", "theta"]
    m := []string: int
    for i := 0; i < 8; i += 1:
        m[keys[i]] = i * 5 + 2
    acc := 0
    for i := 0; i < 5000000; i += 1:
        k := keys[i & 7]
        m[k] = m.get(k, 0) + (i & 3)
        acc = (acc + m.get(keys[(i + 3) & 7], 0)) % 1000000007
    println(str(len(m)) + " " + str(m.get("gamma", 0)) + " " + str(acc))
TY

mk closures <<'TY'
struct Acc:
    bias: int
    f: fn(int) -> int

fn inc(x: int) -> int:
    return x + 1

fn apply(f: fn(int) -> int, x: int) -> int:
    return f(x)

fn main():
    k := 7
    poly := fn(x: int) -> int: x * 3 + k
    h := Acc(11, poly)
    funcs := [inc, fn(x: int) -> int: x * 2 - 1, poly]
    acc := 0
    for i := 0; i < 16000000; i += 1:
        f := funcs[i % 3]
        acc = (acc + f(i & 1023) + apply(inc, i & 255)) % 1000000007
        acc += h.f(i & 511) + h.bias
    println(str(acc))
TY

mk soa <<'TY'
struct Row:
    id: int
    weight: int
    bias: int

fn main():
    xs := soa []Row
    for i := 0; i < 64; i += 1:
        push(xs, Row(i, i * 3 + 1, i * 5 + 2))
    acc := 0
    for r := 0; r < 20000000; r += 1:
        i := r & 63
        xs[i].weight = xs[i].weight + (r & 7)
        q := xs[i]
        acc = (acc + q.id * 3 + q.weight - q.bias) % 1000000007
    println(str(len(xs)) + " " + str(xs[5].weight) + " " + str(acc))
TY

mk strings <<'TY'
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

NAMES="arith recursion arrays_vectors enums_match map_int map_string closures soa strings"

echo "llvm-perf: cc=$CC ($($CC --version 2>&1 | head -1)) target=$($CC -dumpmachine)"
echo "llvm-perf: both sides use Tycho's default optimized build: -O3 -fwrapv -ffp-contract=off -flto -pthread; no --native/--target"
echo "llvm-perf: C backend command: $TY --cc $CC FILE -o OUT"
echo "llvm-perf: LLVM backend command: $TY --backend=llvm --cc $CC FILE -o OUT"
for f in $NAMES; do
    if ! "$TY" --backend=c --cc "$CC" "$T/$f.ty" -o "$T/${f}_c" >"$T/${f}_c.build" 2>&1; then
        echo "llvm-perf: FAIL $f: C build failed" >&2
        cat "$T/${f}_c.build" >&2
        exit 1
    fi
    if ! "$TY" --backend=llvm --cc "$CC" "$T/$f.ty" -o "$T/${f}_ll" >"$T/${f}_ll.build" 2>&1; then
        echo "llvm-perf: FAIL $f: LLVM build failed" >&2
        cat "$T/${f}_ll.build" >&2
        exit 1
    fi
    "$T/${f}_c" >"$T/${f}_c.out" 2>"$T/${f}_c.err"; rc_c=$?
    "$T/${f}_ll" >"$T/${f}_ll.out" 2>"$T/${f}_ll.err"; rc_ll=$?
    if [ "$rc_c" -ne 0 ] || [ "$rc_ll" -ne 0 ] || [ "$rc_c" != "$rc_ll" ] ||
       ! cmp -s "$T/${f}_c.out" "$T/${f}_ll.out" ||
       ! cmp -s "$T/${f}_c.err" "$T/${f}_ll.err"; then
        echo "llvm-perf: FAIL $f: parity mismatch (exit C=$rc_c LLVM=$rc_ll)" >&2
        diff -u "$T/${f}_c.out" "$T/${f}_ll.out" | head -20 >&2
        diff -u "$T/${f}_c.err" "$T/${f}_ll.err" | head -20 >&2
        exit 1
    fi
    digest=$(cksum < "$T/${f}_c.out" | awk '{print $1 ":" $2}')
    bytes=$(wc -c < "$T/${f}_c.out" | tr -d ' ')
    echo "llvm-perf: parity $f: ok (stdout $bytes B digest $digest; stderr empty; exit 0)"
done

python3 - "$T" "$NAMES" "$REPS" <<'PY'
import math
import os
import statistics
import subprocess
import sys
import time

root, names, reps = sys.argv[1], sys.argv[2].split(), int(sys.argv[3])
if reps < 2:
    reps = 2
if reps % 2:
    reps += 1


def run(exe):
    t0 = time.perf_counter_ns()
    r = subprocess.run([exe], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    dt = (time.perf_counter_ns() - t0) / 1e6
    if r.returncode != 0:
        sys.stderr.write("llvm-perf: %s exited %d during timing\n" % (exe, r.returncode))
        sys.exit(1)
    return dt


def stats(xs):
    xs = sorted(xs)
    n = len(xs)
    p95 = xs[min(n - 1, max(0, math.ceil(0.95 * n) - 1))]
    return min(xs), statistics.median(xs), p95, max(xs)


print("llvm-perf: python timing: %d ABBA reps per binary after one warmup each (process wall time, ms)" % reps)
print("workload          C med      LLVM med   LLVM/C   delta     C min/p95/max        LLVM min/p95/max")
for n in names:
    exes = {"c": os.path.join(root, n + "_c"), "ll": os.path.join(root, n + "_ll")}
    for label in ("c", "ll"):
        run(exes[label])
    samples = {"c": [], "ll": []}
    for i in range(reps):
        order = ("c", "ll") if (i // 2) % 2 == 0 else ("ll", "c")
        for label in order:
            samples[label].append(run(exes[label]))
    c = stats(samples["c"])
    ll = stats(samples["ll"])
    ratio = ll[1] / c[1]
    delta = (ratio - 1.0) * 100.0
    print("%-16s %7.2f  %10.2f  %6.2fx  %+6.1f%%  %7.2f/%6.2f/%7.2f  %7.2f/%6.2f/%7.2f"
          % (n, c[1], ll[1], ratio, delta, c[0], c[2], c[3], ll[0], ll[2], ll[3]))
print("llvm-perf: ratios >1.0 mean LLVM slower; wall time includes process startup (~1-2 ms)")
PY
