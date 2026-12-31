#!/bin/sh
# The self-hosted compiler reaches a FIXPOINT on the LLVM backend.
# `make fixpoint-check`.
#
# tychoc1 is built in two stages. The property that makes it trustworthy is
# that one more generation changes nothing: a compiler that compiles ITSELF to
# the same LLVM IR has no generation-dependent behaviour left in it.
#
# WHAT IT COMPARES: the emitted LLVM IR text, free of link-time noise.
# gen2.ll comes from the shipped tychoc1; gen2.ll is compiled once with clang
# (plain flags: it only has to RUN) and asked to emit the compiler again.
# gen2.ll == gen3.ll is f(f(x)) == f(x).
set -u
cd "$(dirname "$0")/.." || exit 2
TYCHOC1="${TYCHOC1:-./tychoc1}"
CLANG="${CLANG:-clang}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT INT TERM
SRC=compiler/main.ty

# The corelib is resolved relative to the RUNNING BINARY, so gen2 -- which lives
# in a temp dir -- cannot find core:strings on its own. TYCHO_CORELIB is the
# documented override.
TYCHO_CORELIB="$PWD/corelib"; export TYCHO_CORELIB

emit_from() {   # emit_from <compiler> <out-base>  -- run from the repo root so paths in the IR match
    "$1" "$SRC" --emit-llvm -o "$2" >"$T/emit.log" 2>&1
}

build_gen2() {
    emit_from "$TYCHOC1" "$T/gen2" || { echo "fixpoint: $TYCHOC1 could not emit LLVM IR"; sed 's/^/    /' "$T/emit.log"; return 1; }
    shims="$("$TYCHOC1" "$SRC" --print-shims 2>/dev/null)"
    # unquoted on purpose: --print-shims prints one path per line and they are
    # separate arguments. No path in this tree contains a space.
    # shellcheck disable=SC2086
    command -v "$CLANG" >/dev/null 2>&1 || { echo "fixpoint: $CLANG not found"; return 1; }
    # shellcheck disable=SC2086
    "$CLANG" -O2 -fwrapv -ffp-contract=off -Wno-override-module -pthread -Icorelib \
        -x ir "$T/gen2.ll" -x c "$PWD/runtime/tycho_llvm_rt.c" $shims -lm -o "$T/gen2bin" 2>"$T/cc.log" \
        || { echo "fixpoint: gen2 did not build"; sed 's/^/    /' "$T/cc.log" | head -5; return 1; }
    return 0
}

if [ "${1:-}" = "--selfcheck" ]; then
    sc=0
    # [1] the comparison must actually run cmp: two KNOWN-different emissions
    #     must be reported as a difference.
    if [ -x "$TYCHOC1" ]; then
        printf 'fn main():\n    println("a")\n' > "$T/a.ty"
        printf 'fn main():\n    println("b")\n' > "$T/b.ty"
        "$TYCHOC1" "$T/a.ty" --emit-llvm -o "$T/a" >/dev/null 2>&1
        "$TYCHOC1" "$T/b.ty" --emit-llvm -o "$T/b" >/dev/null 2>&1
        if [ -f "$T/a.ll" ] && [ -f "$T/b.ll" ] && ! cmp -s "$T/a.ll" "$T/b.ll"; then
            echo "  [1] different programs emit different LLVM IR     ok (cmp can report a difference)"
        else
            echo "  [1] different programs emit different LLVM IR     FAIL -- cmp reports no difference, so it cannot detect one"; sc=1
        fi
    else
        echo "  [1] needs $TYCHOC1                                  FAIL"; sc=1
    fi
    # [2] a missing generation must fail rather than pass vacuously.
    if cmp -s "$T/nope-a.ll" "$T/nope-b.ll" 2>/dev/null; then
        echo "  [2] absent files do not compare equal              FAIL"; sc=1
    else
        echo "  [2] absent files do not compare equal              ok"
    fi
    [ "$sc" -eq 0 ] && echo "fixpoint selfcheck: ok" || echo "fixpoint selfcheck: FAILED"
    exit "$sc"
fi

[ -x "$TYCHOC1" ] || { echo "fixpoint: no $TYCHOC1 -- run 'make tychoc1' first"; exit 2; }
build_gen2 || exit 1
emit_from "$T/gen2bin" "$T/gen3" || { echo "fixpoint: gen2 could not emit LLVM IR"; sed 's/^/    /' "$T/emit.log"; exit 1; }

if cmp -s "$T/gen2.ll" "$T/gen3.ll"; then
    echo "fixpoint: ok -- gen2.ll == gen3.ll ($(wc -c < "$T/gen2.ll") bytes); one more generation changes nothing"
else
    echo "fixpoint: FAILED -- the self-hosted compiler does not reproduce its own LLVM IR"
    cmp "$T/gen2.ll" "$T/gen3.ll" | head -3 | sed 's/^/    /'
    echo "    a compiler whose output depends on which generation compiled it has"
    echo "    generation-dependent behaviour; diff the two to find it."
    exit 1
fi
