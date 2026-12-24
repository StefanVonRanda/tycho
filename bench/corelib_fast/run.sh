#!/bin/sh
# Build the corelib fast-path fixture against a baseline git revision and the
# current tree, verify parity, then report median per-kernel times.
# Usage: sh bench/corelib_fast/run.sh [baseline-rev] [bench-source]   (default: HEAD~1, bench/corelib_fast/main.ty)
set -eu
cd "$(dirname "$0")/../.." || exit 2
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "no $TYCHOC -- run 'make' first" >&2; exit 2; }
BASE_REF="${1:-HEAD~1}"
SRC="${2:-bench/corelib_fast/main.ty}"
REPS="${REPS:-5}"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/base"
git archive "$BASE_REF" corelib | tar -x -C "$T/base" || {
    echo "corelib_fast: cannot archive corelib from $BASE_REF" >&2; exit 2;
}

if ! TYCHO_CORELIB="$T/base/corelib" "$TYCHOC" "$SRC" -o "$T/before" >"$T/before.build" 2>&1; then
    echo "corelib_fast: baseline build failed" >&2
    cat "$T/before.build" >&2
    exit 2
fi
if ! TYCHO_CORELIB="$PWD/corelib" "$TYCHOC" "$SRC" -o "$T/after" >"$T/after.build" 2>&1; then
    echo "corelib_fast: current build failed" >&2
    cat "$T/after.build" >&2
    exit 2
fi

"$T/before" > "$T/parity_before"
"$T/after" > "$T/parity_after"
grep '^digest ' "$T/parity_before" > "$T/d_before"
grep '^digest ' "$T/parity_after" > "$T/d_after"
if ! diff -u "$T/d_before" "$T/d_after" >"$T/parity.diff" 2>&1; then
    echo "corelib_fast: PARITY FAILED (digest lines differ)" >&2
    cat "$T/parity.diff" >&2
    exit 1
fi
awk '/^time / {print $2, $4}' "$T/parity_before" > "$T/c_before"
awk '/^time / {print $2, $4}' "$T/parity_after" > "$T/c_after"
if ! diff -u "$T/c_before" "$T/c_after" >"$T/parity.diff" 2>&1; then
    echo "corelib_fast: PARITY FAILED (workload checksum differs)" >&2
    cat "$T/parity.diff" >&2
    exit 1
fi

"$T/before" >/dev/null
"$T/after" >/dev/null
r=1
while [ "$r" -le "$REPS" ]; do
    if [ $((r % 2)) -eq 1 ]; then
        "$T/before" > "$T/b.$r"
        "$T/after" > "$T/a.$r"
    else
        "$T/after" > "$T/a.$r"
        "$T/before" > "$T/b.$r"
    fi
    r=$((r + 1))
done

python3 - "$T" "$BASE_REF" "$REPS" <<'PY'
import glob, statistics, sys
from pathlib import Path
root = Path(sys.argv[1]); base = sys.argv[2]; reps = int(sys.argv[3])
def read(pattern):
    out = {}
    for p in glob.glob(str(root / pattern)):
        for line in Path(p).read_text().splitlines():
            parts = line.split()
            if len(parts) == 4 and parts[0] == "time":
                out.setdefault(parts[1], []).append(int(parts[2]))
    return out
b = read("b.*"); a = read("a.*")
print(f"corelib_fast: baseline={base} reps={reps} (median ns, interleaved; parity digest+checksums ok)")
print("| workload | before ms | after ms | speedup |")
print("|---|---:|---:|---:|")
for name in b:
    mb = statistics.median(b[name]); ma = statistics.median(a[name])
    print(f"| {name} | {mb/1e6:.3f} | {ma/1e6:.3f} | {mb/ma:.2f}x |")
PY
