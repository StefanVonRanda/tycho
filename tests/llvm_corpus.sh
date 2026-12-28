#!/bin/sh
# Tycho corpus differential lane: default C backend (clang) vs the LLVM IR
# prototype backend (`--backend=llvm`, clang) over the curated flat-test manifest
# tests/llvm_corpus.list. Each selected program is built by both backends with
# the same clang flags, run with a bounded timeout and compared byte-for-byte on
# stdout, stderr and exit status.
#
# Status per program:
#   pass      both build, run and agree byte-for-byte
#   fallback  LLVM refuses the program with a subset diagnostic; the C build is
#             the reference and must still build/run (not a failure)
#   skip      not selected for this bounded lane (see reason) or C run timeout
#   fail      C build/run failed, LLVM failed for a non-subset reason (e.g. a
#             codegen/clang error), timed out, or produced different output
#
# Selection (documented in tests/llvm_corpus.list): deterministic, standalone,
# single-threaded flat tests/*.ty with no stdin fixture, no host file/env/time
# dependence, no locale/C-runtime test hooks, and no scale/performance tests.
# The lane covers a bounded curated slice, not all 355 flat corpus files; every
# unselected file is printed with its skip category.
#
# Usage: tests/llvm_corpus.sh [--all]
#   default  curated manifest tests/llvm_corpus.list (bounded lane)
#   --all    every flat tests/*.ty, classifying each program as pass,
#            refused (LLVM subset diagnostic, C stays the reference),
#            special-input (has a tests/*.in fixture), hooks (C-runtime
#            tycho_test_* hook fixture; built, run and compared too), skip
#            (C run timeout) or fail. Still bounded per program by the run
#            timeout; the default lane stays the curated bounded slice.
#
# Env: TYCHOC (default ./tychoc), LLVM_CORPUS_CC (default clang),
#      LLVM_CORPUS_RUN_TIMEOUT (default 10 seconds).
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
MODE=curated
case "${1:-}" in
    '') ;;
    --all) MODE=all ;;
    *) echo "usage: tests/llvm_corpus.sh [--all]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
TY="${TYCHOC:-./tychoc}"
[ -x "$TY" ] || { echo "llvm-corpus: no $TY -- run make tychoc" >&2; exit 1; }
CC="${LLVM_CORPUS_CC:-clang}"
if ! command -v "$CC" >/dev/null 2>&1; then
    echo "llvm-corpus: SKIP ($CC not found; LLVM backend corpus not run)" >&2
    exit 0
fi
LIST="tests/llvm_corpus.list"
[ -f "$LIST" ] || { echo "llvm-corpus: missing $LIST" >&2; exit 1; }
RT="${LLVM_CORPUS_RUN_TIMEOUT:-10}"
T="${TMPDIR:-/tmp}/tycho-llvm-corpus.$$"
rm -rf "$T"
mkdir -p "$T"
trap 'rm -rf "$T"' EXIT HUP INT TERM
RUN=""
if command -v timeout >/dev/null 2>&1; then
    RUN="timeout $RT"
elif command -v gtimeout >/dev/null 2>&1; then
    RUN="gtimeout $RT"
fi

selected=" "
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    n="$(printf '%s' "$line" | tr -d ' \t\r')"
    [ -n "$n" ] || continue
    selected="$selected$n "
done < "$LIST"

pass=0; fallback=0; refused=0; special=0; hooks=0; skipped=0; failed=0
fails=""
t0=$(date +%s)

for f in tests/*.ty; do
    [ -e "$f" ] || continue
    n="$(basename "$f" .ty)"
    if [ "$MODE" = all ]; then
        if [ -f "tests/$n.in" ]; then
            echo "special-input $n"
            special=$((special + 1))
            continue
        fi
        case "$f" in
            *float_lit_locale*|*float_roundtrip*|*float_str_locale*) is_hook=1 ;;
            *)
                if grep -q 'tycho_test_' "$f"; then is_hook=1; else is_hook=0; fi
                ;;
        esac
    else
        case "$selected" in
            *" $n "*) ;;
            *)
                why="curated-subset"
                if [ -f "tests/$n.in" ]; then
                    why="stdin-fixture"
                elif [ "$n" = float_lit_locale ] || [ "$n" = float_roundtrip ] || [ "$n" = float_str_locale ]; then
                    why="c-runtime-test-hooks"
                elif grep -qE '(^|[^A-Za-z0-9_])(spawn[[:space:]]+[A-Za-z_]|parallel|channel|chan|select|recv|send|close|wait|clock|now|getenv|read_file|write_file|list_dir|input|read_all|sleep_ms)[[:space:]]*\(' "$f"; then
                    why="concurrency/time/io/env"
                elif grep -qE 'tests/data|_scale|TYCHO_' "$f"; then
                    why="fixture/scale/env"
                fi
                echo "skip     $n  ($why)"
                skipped=$((skipped + 1))
                continue
                ;;
        esac
        is_hook=0
    fi

    d="$T/$n"
    mkdir -p "$d"
    # Same comparable flags on both sides: --fast is clang -O1 without LTO for
    # the C backend and the LLVM build alike, keeping the lane bounded.
    if ! $TY --backend=c --fast --cc "$CC" "$f" -o "$d/c.bin" >"$d/c.build" 2>&1; then
        echo "fail     $n  (C build failed)"
        sed 's/^/         /' "$d/c.build" | head -6
        failed=$((failed + 1)); fails="$fails $n"; continue
    fi
    $RUN "$d/c.bin" </dev/null >"$d/c.out" 2>"$d/c.err"; crc=$?
    if [ "$crc" = 124 ]; then
        echo "skip     $n  (C run timeout ${RT}s)"
        skipped=$((skipped + 1)); continue
    fi
    if ! $TY --backend=llvm --fast --cc "$CC" "$f" -o "$d/l.bin" >"$d/l.build" 2>&1; then
        if grep -qE 'not in the (LLVM backend|script) subset' "$d/l.build"; then
            rsn="$(grep -oE '(llvm|tir): .*(not in the (LLVM backend|script) subset)[^(]*' "$d/l.build" | head -1)"
            [ -n "$rsn" ] || rsn="$(head -1 "$d/l.build")"
            if [ "$MODE" = all ]; then
                echo "refused  $n  ($rsn)"
                refused=$((refused + 1))
            else
                echo "fallback $n  ($rsn)"
                fallback=$((fallback + 1))
            fi
        else
            echo "fail     $n  (LLVM build failed)"
            sed 's/^/         /' "$d/l.build" | head -6
            failed=$((failed + 1)); fails="$fails $n"
        fi
        continue
    fi
    $RUN "$d/l.bin" </dev/null >"$d/l.out" 2>"$d/l.err"; lrc=$?
    if [ "$lrc" = 124 ]; then
        echo "fail     $n  (LLVM run timeout ${RT}s)"
        failed=$((failed + 1)); fails="$fails $n"; continue
    fi
    ok=1; why=""
    if [ "$crc" != "$lrc" ]; then ok=0; why="exit C=$crc LLVM=$lrc"; fi
    if [ "$ok" = 1 ] && ! cmp -s "$d/c.out" "$d/l.out"; then
        ok=0; why="stdout differs"
    fi
    if [ "$ok" = 1 ] && ! cmp -s "$d/c.err" "$d/l.err"; then
        ok=0; why="stderr differs"
    fi
    if [ "$ok" = 1 ]; then
        if [ "$MODE" = all ] && [ "$is_hook" = 1 ]; then
            echo "hooks    $n  (C-runtime hook parity)"
            hooks=$((hooks + 1))
        else
            echo "pass     $n"
            pass=$((pass + 1))
        fi
    else
        echo "fail     $n  ($why)"
        diff -u "$d/c.out" "$d/l.out" 2>/dev/null | head -10 | sed 's/^/         /'
        diff -u "$d/c.err" "$d/l.err" 2>/dev/null | head -6 | sed 's/^/         /'
        failed=$((failed + 1)); fails="$fails $n"
    fi
done

t1=$(date +%s)
echo "-----------------------------------------"
if [ "$MODE" = all ]; then
    echo "llvm-corpus: $pass pass, $refused refused, $special special-input, $hooks hooks, $skipped skip, $failed fail; wall $((t1 - t0))s"
else
    echo "llvm-corpus: $pass pass, $fallback fallback (C-only subset refusal), $skipped skip, $failed fail; wall $((t1 - t0))s"
fi
if [ "$failed" -ne 0 ]; then
    echo "llvm-corpus: failed:$fails" >&2
    exit 1
fi
echo "llvm-corpus: ok"
