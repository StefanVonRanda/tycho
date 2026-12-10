#!/bin/sh
# Bounds-elision differential over the golden corpus (tests/*.ty with a
# .out golden -- the positive set tests/run.sh scores). Each program is
# compiled twice with ./tychoc1, once with TYCHOC_NO_BOUNDS_ELISION unset
# and once with it set, then both binaries run on the same stdin
# (tests/<name>.in when present, else /dev/null). Stdout and exit status
# must agree with each other AND with the .out golden; any mismatch fails
# the lane naming the program. Compiles run from the repo root, so
# tychoc1 finds runtime/tycho_rt.c by its cwd-relative path.
#
# First the toggle itself is sanity-proved on a loop-body ArrRep probe:
# the emitted C must carry the `_ed` data-pointer hoist with the env var
# unset and none with it set -- a differential whose two arms emit the
# same C proves nothing. ELISION_JOBS overrides the worker count
# (default: online CPUs, capped at 16); ELISION_LIMIT=N scores only the
# first N corpus programs in name order.
set -u
cd "$(dirname "$0")/.." || exit 2          # repo root

TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "elision-diff: no $TYCHOC -- run 'make tychoc1' first"; exit 2; }

TMP="$(mktemp -d)"
# Workers (--one) inherit the parent's TMP via ELISION_TMP and must neither
# re-mint nor remove it: status files land where the parent counts them.
if [ -n "${ELISION_TMP:-}" ]; then TMP="$ELISION_TMP"; else trap 'rm -rf "$TMP"' EXIT INT TERM; fi

if command -v timeout >/dev/null 2>&1; then TO="timeout 60"; else TO=""; fi

# --one <entry.ty>: compile+run both arms, score, record status, exit verdict.
if [ "${1:-}" = "--one" ]; then
    hi="$2"; name="$(basename "$hi" .ty)"
    d="$TMP/$name"; mkdir -p "$d"
    in=/dev/null; [ -f "tests/$name.in" ] && in="tests/$name.in"
    gold="tests/$name.out"
    ok=1; why=""
    if ! env -u TYCHOC_NO_BOUNDS_ELISION "$TYCHOC" "$hi" -o "$d/on" >"$d/on.log" 2>&1; then
        ok=0; why="compile (elision on)"
    elif ! TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" "$hi" -o "$d/off" >"$d/off.log" 2>&1; then
        ok=0; why="compile (elision off)"
    else
        # word-splitting of $TO is intentional (empty or "timeout 60")
        $TO "$d/on" <"$in" >"$d/on.out" 2>"$d/on.err"; rcon=$?
        $TO "$d/off" <"$in" >"$d/off.out" 2>"$d/off.err"; rcoff=$?
        if [ "$rcon" != "$rcoff" ]; then ok=0; why="exit $rcon (on) != $rcoff (off)"
        elif ! cmp -s "$d/on.out" "$d/off.out"; then ok=0; why="stdout differs between arms"
        elif ! cmp -s "$d/on.out" "$gold"; then ok=0; why="stdout != golden"
        fi
    fi
    mkdir -p "$TMP/status"
    if [ "$ok" -eq 1 ]; then
        printf '0\n' > "$TMP/status/$name"; echo "ok    $name"; exit 0
    fi
    printf '1\n' > "$TMP/status/$name"
    echo "FAIL  $name  ($why)"
    [ -f "$d/on.log" ] && head -3 "$d/on.log" | sed 's/^/      /'
    exit 1
fi

# --- sanity: prove the toggle bites -----------------------------------------
mkdir -p "$TMP/probe"
cat > "$TMP/probe/main.ty" <<'EOF'
package main
fn main():
    for i := 0; i < 2; i += 1:
        xs: [int] = [7; 4]
        println(str(xs[0] + xs[1] + xs[2] + xs[3]))
EOF
env -u TYCHOC_NO_BOUNDS_ELISION "$TYCHOC" "$TMP/probe/main.ty" --emit-c -o "$TMP/probe/on" >"$TMP/probe/on.log" 2>&1 \
    || { echo "elision-diff: FAIL (sanity probe does not compile, elision on)"; cat "$TMP/probe/on.log"; exit 1; }
TYCHOC_NO_BOUNDS_ELISION=1 "$TYCHOC" "$TMP/probe/main.ty" --emit-c -o "$TMP/probe/off" >"$TMP/probe/off.log" 2>&1 \
    || { echo "elision-diff: FAIL (sanity probe does not compile, elision off)"; cat "$TMP/probe/off.log"; exit 1; }
grep -q ' \* const _ed[0-9]' "$TMP/probe/on.c" \
    || { echo "elision-diff: FAIL (toggle dead -- no _ed hoist with elision on)"; exit 1; }
if grep -q ' \* const _ed[0-9]' "$TMP/probe/off.c"; then
    echo "elision-diff: FAIL (toggle dead -- _ed hoist survives TYCHOC_NO_BOUNDS_ELISION=1)"
    exit 1
fi
echo "elision-diff: toggle proven (_ed data-pointer hoist present unset, absent with =1)"

# --- corpus: tests/*.ty with a .out golden, name order -----------------------
list="$TMP/corpus"; : > "$list"
for hi in tests/*.ty; do
    [ -f "${hi%.ty}.out" ] && printf '%s\n' "$hi" >> "$list"
done
if [ -n "${ELISION_LIMIT:-}" ]; then
    head -n "$ELISION_LIMIT" "$list" > "$list.limited" && mv "$list.limited" "$list"
fi
n=$(wc -l < "$list" | tr -d ' ')
[ "$n" -gt 0 ] || { echo "elision-diff: FAIL (empty corpus)"; exit 1; }

jobs="${ELISION_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
case "$jobs" in ''|*[!0-9]*|0) jobs=4 ;; esac
[ "$jobs" -gt 16 ] && jobs=16
echo "elision-diff: $n programs, $jobs workers (ELISION_LIMIT=${ELISION_LIMIT:-unset})"

ELISION_TMP="$TMP" xargs -P "$jobs" -I{} sh scripts/elision_diff.sh --one {} < "$list" || true

mkdir -p "$TMP/status"
pass=0; fail=0; fails=""
for hi in $(cat "$list"); do
    name="$(basename "$hi" .ty)"
    if [ "$(cat "$TMP/status/$name" 2>/dev/null)" = "0" ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); fails="$fails $name"
    fi
done
echo "-----------------------------------------"
echo "elision-diff: passed: $pass   failed: $fail   (corpus $n)"
[ "$fail" -eq 0 ] || { echo "elision-diff: FAILED:$fails"; exit 1; }
echo "elision-diff: all green ($n programs, both arms match each other and the golden)"
