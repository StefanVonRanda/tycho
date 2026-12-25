#!/bin/sh
# Compiler-memory regression: large repeated constant arrays must lower to a
# compact fill loop and emit IR under a tight memory/time guard. Catches both
# quadratic IR-text accumulation and accidental full unrolling of repeat arrays.
set -u
cd "$(dirname "$0")/.." || exit 2
if [ "${TYCHO_LLVM_GUARDED:-0}" != 1 ] && [ -z "${TYCHO_LLVM_UNCAPPED:-}" ] && [ -x tools/llvm-guard.sh ]; then
    TYCHO_LLVM_GUARDED=1
    export TYCHO_LLVM_GUARDED
    exec sh tools/llvm-guard.sh --mem-mb "${TYCHO_LLVM_MEM_MB:-1024}" --timeout "${TYCHO_LLVM_TIMEOUT:-30}" -- sh "$0" "$@"
fi
TY="${TYCHOC:-./tychoc}"
[ -x "$TY" ] || { echo "llvm-compiler-mem: no $TY -- run make tychoc" >&2; exit 1; }
T="${TMPDIR:-/tmp}/tycho-llvm-cmem.$$"
rm -rf "$T"; mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM
cat > "$T/main.ty" <<'TY'
fn main():
    a: [32768]int = [7; 32768]
    b: [32768]u16 = [to_u16(3); 32768]
    s := 0
    s += a[0] + a[32767] + to_int(b[0]) + to_int(b[32767])
    println(str(s))
TY
if ! "$TY" --emit-llvm -o "$T/out" "$T/main.ty" >"$T/build.log" 2>&1; then
    echo "FAIL llvm-compiler-mem: --emit-llvm failed under guard" >&2
    cat "$T/build.log" >&2
    exit 1
fi
[ -f "$T/out.ll" ] || { echo "FAIL llvm-compiler-mem: no IR written" >&2; exit 1; }
if ! grep -q 'llvm.loop.unroll.disable' "$T/out.ll"; then
    echo "FAIL llvm-compiler-mem: repeat-array fill loop metadata missing" >&2
    exit 1
fi
lines=$(wc -l < "$T/out.ll")
if [ "$lines" -gt 5000 ]; then
    echo "FAIL llvm-compiler-mem: IR too large ($lines lines; repeat arrays unrolled?)" >&2
    exit 1
fi
echo "llvm-compiler-mem: ok ($lines IR lines, guard cap 1024 MiB)"
