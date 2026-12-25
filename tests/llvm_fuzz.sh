#!/bin/sh
# Fuzz differential lane: generate deterministic programs with fuzz/gen.py and
# compare the C backend (oracle) against the LLVM IR backend byte-for-byte on
# stdout, stderr and exit status. LLVM subset refusals are fallbacks; any other
# build/run failure or output mismatch fails the lane.
set -u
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
[ -x "$TY" ] || { echo "llvm-fuzz: no $TY -- run make tychoc" >&2; exit 1; }
CC="${LLVM_FUZZ_CC:-clang}"
if ! command -v "$CC" >/dev/null 2>&1; then
    echo "llvm-fuzz: SKIP ($CC not found; LLVM backend fuzz differential not run)" >&2
    exit 0
fi
GEN="${LLVM_FUZZ_GEN:-fuzz/gen.py}"
SHIM="${LLVM_FUZZ_SHIM:-fuzz/ffi_shim.c}"
[ -f "$GEN" ] || { echo "llvm-fuzz: missing $GEN" >&2; exit 1; }
[ -f "$SHIM" ] || { echo "llvm-fuzz: missing $SHIM" >&2; exit 1; }
N="${LLVM_FUZZ_N:-20}"
RT="${LLVM_FUZZ_RUN_TIMEOUT:-10}"
T="${TMPDIR:-/tmp}/tycho-llvm-fuzz.$$"
rm -rf "$T"
mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM
RUN=""
if command -v timeout >/dev/null 2>&1; then
    RUN="timeout $RT"
elif command -v gtimeout >/dev/null 2>&1; then
    RUN="gtimeout $RT"
fi
pass=0; fallback=0; skipped=0; failed=0
t0=$(date +%s)
s=1
while [ "$s" -le "$N" ]; do
    if ! python3 "$GEN" "$s" > "$T/s$s.ty" 2>"$T/s$s.gen"; then
        echo "FAIL llvm-fuzz seed $s: generator failed" >&2
        cat "$T/s$s.gen" >&2
        failed=$((failed + 1))
        s=$((s + 1))
        continue
    fi
    if ! "$TY" "$T/s$s.ty" --emit-c -o "$T/s$s" > "$T/s$s.cemit" 2>&1 || [ ! -f "$T/s$s.c" ]; then
        echo "FAIL llvm-fuzz seed $s: C emit failed" >&2
        cat "$T/s$s.cemit" >&2
        failed=$((failed + 1))
        s=$((s + 1))
        continue
    fi
    if ! "$CC" -O2 -fwrapv -std=c11 -pthread "$T/s$s.c" "$SHIM" -o "$T/s${s}_c" -lm > "$T/s$s.cbuild" 2>&1; then
        echo "FAIL llvm-fuzz seed $s: C compile failed" >&2
        cat "$T/s$s.cbuild" >&2
        failed=$((failed + 1))
        s=$((s + 1))
        continue
    fi
    if ! "$TY" --backend=llvm --shim "$SHIM" "$T/s$s.ty" -o "$T/s${s}_l" > "$T/s$s.lbuild" 2>&1; then
        if grep -qE 'LLVM backend subset|not supported|refus' "$T/s$s.lbuild"; then
            fallback=$((fallback + 1))
        else
            echo "FAIL llvm-fuzz seed $s: LLVM build failed" >&2
            cat "$T/s$s.lbuild" >&2
            failed=$((failed + 1))
        fi
        s=$((s + 1))
        continue
    fi
    $RUN "$T/s${s}_c" > "$T/s${s}_c.out" 2> "$T/s${s}_c.err"; rc_c=$?
    $RUN "$T/s${s}_l" > "$T/s${s}_l.out" 2> "$T/s${s}_l.err"; rc_l=$?
    if [ "$rc_c" = 124 ]; then
        skipped=$((skipped + 1))
    elif [ "$rc_c" != "$rc_l" ] || ! cmp -s "$T/s${s}_c.out" "$T/s${s}_l.out" ||
            ! cmp -s "$T/s${s}_c.err" "$T/s${s}_l.err"; then
        echo "FAIL llvm-fuzz seed $s (C rc=$rc_c LLVM rc=$rc_l)" >&2
        diff -u "$T/s${s}_c.out" "$T/s${s}_l.out" | head -20 >&2
        diff -u "$T/s${s}_c.err" "$T/s${s}_l.err" | head -20 >&2
        failed=$((failed + 1))
    else
        pass=$((pass + 1))
    fi
    s=$((s + 1))
done
t1=$(date +%s)
wall=$((t1 - t0))
echo "llvm-fuzz: $pass pass, $fallback fallback (LLVM subset refusal), $skipped skip, $failed fail ($N seeds, wall ${wall}s)"
[ "$failed" -eq 0 ]
