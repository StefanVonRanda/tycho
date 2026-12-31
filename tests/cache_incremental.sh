#!/bin/sh
# Semantic early cutoff in `tychoc --cache`: normalized token/location manifest
# (v3), --cache-explain diagnostics, soundness around source positions,
# warnings/errors, flags/PGO/deps/shims/runtime/file-set changes, malformed and
# pruned caches, and a deterministic stale-result mutation loop.
set -eu
cd "$(dirname "$0")/.." || exit 2
TC=${TYCHOC:-./tychoc}
[ -x "$TC" ] || { echo "cache-incremental: no $TC -- run 'make tychoc' first" >&2; exit 2; }
T="$(mktemp -d "${TMPDIR:-/tmp}/tycho-cache-incremental.XXXXXX")"
trap 'rm -rf "$T"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"
fail() { echo "cache-incremental: FAILED -- $*" >&2; exit 1; }
has() { grep -q -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "missing [$1] in $3"; }; }
hasx() { grep -qx -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "missing line [$1] in $3"; }; }
nohas() { ! grep -q -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "unexpected [$1] in $3"; }; }

# `run LABEL ARGS...`: stdout in $T/last.out (explain + built line), stderr in
# $T/last.err; any nonzero exit is fatal for the expected-success cases.
run() {
    _l=$1; shift
    : >"$T/last.out"; : >"$T/last.err"
    if ! "$TC" "$@" >"$T/last.out" 2>"$T/last.err"; then
        cat "$T/last.out" "$T/last.err" >&2
        fail "$_l: build failed"
    fi
}
failrun() {
    _l=$1; shift
    : >"$T/last.out"; : >"$T/last.err"
    if "$TC" "$@" >"$T/last.out" 2>"$T/last.err"; then
        fail "$_l: build succeeded unexpectedly"
    fi
}
out_of() { "$1" || fail "binary $1 failed"; }
same_as_clean() { # cached-bin
    want=$(clean_ref)
    got=$("$1") || fail "cached binary $1 failed"
    [ "$got" = "$want" ] || fail "cached binary [$got] != clean single-TU [$want]"
}
clean_ref() {
    "$TC" --fast "$fx/main.ty" -o "$T/clean" >/dev/null 2>&1 || fail "clean single-TU build failed"
    "$T/clean"
}

fx="$T/fx"
mkdir -p "$fx/geom" "$fx/util" "$T/base"
cat >"$fx/geom/a.ty" <<'TY'
package geom

fn sq(x: int) -> int:
    return x * x
TY
cat >"$fx/geom/b.ty" <<'TY'
package geom

fn mix(x: int) -> int:
    return sq(x) + 2
TY
printf '# local package deps comment 1\n' >"$fx/geom/deps"
cat >"$fx/util/u.ty" <<'TY'
package util

import "core:strings"

fn add2(a: int, b: int) -> int:
    return a + b

fn tag(s: string) -> string:
    return strings.to_upper(s)
TY
cat >"$fx/main.ty" <<'TY'
package main

import "geom"
import "util"
import "core:strings"

fn main():
    x := geom.mix(3)
    y := util.add2(x, 4)
    println(util.tag("v=" + str(y)) + " " + strings.to_lower("OK"))
TY
for f in geom/a.ty geom/b.ty geom/deps util/u.ty main.ty; do
    cp "$fx/$f" "$T/base/$(echo "$f" | tr / _)"
done
restore_main() { cp "$T/base/main.ty" "$fx/main.ty"; }
restore_all() {
    restore_main
    cp "$T/base/geom_a.ty" "$fx/geom/a.ty"
    cp "$T/base/geom_b.ty" "$fx/geom/b.ty"
    cp "$T/base/geom_deps" "$fx/geom/deps"
    cp "$T/base/util_u.ty" "$fx/util/u.ty"
    rm -f "$fx/geom/c.ty"
}

# A CC wrapper logs every invocation so semantic/exact hits can assert no C
# compile or link was spawned.
REAL_CC=$(command -v clang)
cat >"$T/ccwrap" <<'WRAP'
#!/bin/sh
printf '%s\n' "$*" >> "${CCLOG:-/dev/null}"
exec "$REAL_CC" "$@"
WRAP
chmod +x "$T/ccwrap"
export REAL_CC CCLOG="$T/cc.log"
CCW="$T/ccwrap"
c="$T/main-cache"
out="$T/main-bin"

# --cache-explain without --cache must fail closed, and the documented env form works.
if "$TC" --cache-explain --fast "$fx/main.ty" -o "$T/no-cache-bin" >"$T/no-cache.out" 2>"$T/no-cache.err"; then
    fail "--cache-explain without --cache was accepted"
fi
grep -q -- '--cache-explain requires --cache' "$T/no-cache.err" || fail "missing --cache-explain usage error"

# ---- [1] cold build + manifest v3 + exact warm hit determinism ----
restore_all
: >"$CCLOG"
run "cold" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
has "schema=tycho-cache-explain/v1" "$T/last.out" "cold explain"
hasx "cache-explain: result=miss" "$T/last.out" "cold explain"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "cold explain"
hasx "cache-explain: match=none" "$T/last.out" "cold explain"
grep -q '^cache-explain: built-objects=' "$T/last.out" || fail "cold explain missing built-objects"
[ -s "$CCLOG" ] || fail "cold build never invoked cc"
head -1 "$c/build.manifest" | grep -qx 'tycho-cache-manifest/v3' \
    || fail "manifest is not v3: $(head -1 "$c/build.manifest")"
grep -q '^S|' "$c/build.manifest" || fail "manifest has no semantic source records"
grep -q '^D|' "$c/build.manifest" || fail "manifest has no directory records"
grep -q '^X|' "$c/build.manifest" || fail "manifest has no exact-input records"
grep -q '^O|' "$c/build.manifest" || fail "manifest has no artifact records"
grep -q '^Q|' "$c/build.manifest" || fail "manifest has no declaration records"
grep -q '^G|' "$c/build.manifest" || fail "manifest has no package interface records"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "cold output wrong"
same_as_clean "$out"

: >"$CCLOG"
cp "$c/build.manifest" "$T/man.before"
run "warm" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=hit" "$T/last.out" "warm explain"
hasx "cache-explain: match=exact" "$T/last.out" "warm explain"
hasx "cache-explain: reason=all-inputs-match" "$T/last.out" "warm explain"
hasx "cache-explain: built-objects=0" "$T/last.out" "warm explain"
hasx "cache-explain: reused-objects=7" "$T/last.out" "warm explain"
nohas "cache-explain: changed=" "$T/last.out" "warm explain"
[ ! -s "$CCLOG" ] || fail "exact hit invoked cc: $(cat "$CCLOG")"
cmp -s "$c/build.manifest" "$T/man.before" || fail "exact hit rewrote manifest"
cp "$T/last.out" "$T/warm1.out"
run "warm2" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
cmp -s "$T/warm1.out" "$T/last.out" || fail "repeated exact explain not deterministic"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "warm output wrong"
TYCHO_CACHE_EXPLAIN=1 "$TC" --cc "$CCW" --cache "$c" --fast "$fx/main.ty" -o "$out" >"$T/env.out" 2>"$T/env.err" \
    || fail "TYCHO_CACHE_EXPLAIN env build failed"
grep -q '^cache-explain: schema=tycho-cache-explain/v1$' "$T/env.out" || fail "env explain missing"

# ---- [2] comment/whitespace-only edits: semantic hit skips frontend + cc ----
printf '# tail comment\n' >>"$fx/main.ty"
: >"$CCLOG"
run "tail-comment" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=hit" "$T/last.out" "tail comment"
hasx "cache-explain: match=semantic" "$T/last.out" "tail comment"
hasx "cache-explain: reason=token-and-location-equal" "$T/last.out" "tail comment"
grep -qx "cache-explain: changed=$fx/main.ty" "$T/last.out" || fail "changed not reported"
hasx "cache-explain: built-objects=0" "$T/last.out" "tail comment"
[ ! -s "$CCLOG" ] || fail "semantic hit invoked cc"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "semantic output wrong"
same_as_clean "$out"
# The semantic hit refreshes exact hashes, so the next identical build is exact.
run "after-semantic" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=exact" "$T/last.out" "post-semantic exact"

printf '   \n' >>"$fx/main.ty"
run "blank-tail" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=semantic" "$T/last.out" "blank tail"

# inline comment and horizontal whitespace preserve token lines.
cp "$T/base/main.ty" "$fx/main.ty"
sed -i 's|    x := geom.mix(3)|    x := geom.mix(3)  # inline note|' "$fx/main.ty"
run "inline-comment" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=semantic" "$T/last.out" "inline comment"
sed -i 's|    y := util.add2(x, 4)|    y  :=  util.add2(x,  4)   |' "$fx/main.ty"
run "horizontal-ws" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=semantic" "$T/last.out" "horizontal whitespace"

# ---- [3] line shift invalidates (locations are embedded in emitted C) ----
cp "$T/base/main.ty" "$fx/main.ty"
sed -i '3i # shifted line' "$fx/main.ty"
: >"$CCLOG"
run "line-shift" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "line shift"
hasx "cache-explain: reason=source-location-changed" "$T/last.out" "line shift"
hasx "cache-explain: match=none" "$T/last.out" "line shift"
grep -q '^cache-explain: built-object=.*main_[0-9]*\.o$' "$T/last.out" || fail "line shift did not rebuild main.o"
[ -s "$CCLOG" ] || fail "line shift did not invoke cc"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "line shift output wrong"
same_as_clean "$out"

# ---- [4] token/value/interface/import/file-set changes rebuild ----
cp "$T/base/main.ty" "$fx/main.ty"
sed -i 's|util.add2(x, 4)|util.add2(x, 5)|' "$fx/main.ty"
run "token-value" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "token value"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "token value"
grep -qx "cache-explain: changed=$fx/main.ty" "$T/last.out" || fail "token value changed file"
[ "$(out_of "$out")" = "V=16 ok" ] || fail "token value stale binary: $(out_of "$out")"
same_as_clean "$out"

cp "$T/base/main.ty" "$fx/main.ty"
run "geom-baseline" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
for f in "$c"/pkg_*_geom_*.o; do printf '%s %s\n' "$f" "$(cat "$f.hash")"; done | LC_ALL=C sort >"$T/geom-objs.before"
: >"$CCLOG"
sed -i 's|return sq(x) + 2|return sq(x) + 3|' "$fx/geom/b.ty"
run "token-geom" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "geom token"
grep -qx "cache-explain: changed=$fx/geom/b.ty" "$T/last.out" || fail "geom changed file"
# Per-source-file split: only geom/b.ty's unit rebuilds; geom/a.ty's object is reused.
hasx "cache-explain: built-objects=1" "$T/last.out" "geom body one object"
[ "$(grep -c '^cache-explain: built-object=.*pkg_.*geom_[0-9]*\.o$' "$T/last.out" || true)" -eq 1 ] \
    || fail "geom body did not build exactly one geom unit"
[ "$(grep -c '^cache-explain: reused-object=.*pkg_.*geom_[0-9]*\.o$' "$T/last.out" || true)" -eq 1 ] \
    || fail "geom sibling unit was not reused"
[ "$(grep -c ' -c ' "$CCLOG" || true)" -eq 1 ] || { cat "$CCLOG"; fail "geom body rebuilt more than one object"; }
grep -q 'pkg_.*geom_[0-9]*\.ll' "$CCLOG" || { cat "$CCLOG"; fail "geom body did not compile a geom unit"; }
for f in "$c"/pkg_*_geom_*.o; do printf '%s %s\n' "$f" "$(cat "$f.hash")"; done | LC_ALL=C sort >"$T/geom-objs.after"
[ "$(comm -12 "$T/geom-objs.before" "$T/geom-objs.after" | wc -l)" -eq 1 ] \
    || fail "unchanged sibling geom object key changed"
[ "$(out_of "$out")" = "V=16 ok" ] || fail "geom stale binary: $(out_of "$out")"

# Interface change: util.add2 becomes one-arg and main is updated to match.
cp "$T/base/geom_b.ty" "$fx/geom/b.ty"
cat >"$fx/util/u.ty" <<'TY'
package util

import "core:strings"

fn add2(a: int) -> int:
    return a * 2

fn tag(s: string) -> string:
    return strings.to_upper(s)
TY
sed -i 's|util.add2(x, 4)|util.add2(x)|' "$fx/main.ty"
run "iface" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "interface change"
grep -qx "cache-explain: changed=$fx/util/u.ty" "$T/last.out" || fail "interface changed util"
grep -qx "cache-explain: changed=$fx/main.ty" "$T/last.out" || fail "interface changed main"
[ "$(out_of "$out")" = "V=22 ok" ] || fail "iface stale binary: $(out_of "$out")"
same_as_clean "$out"

# Import change: new package used from main.
cp "$T/base/util_u.ty" "$fx/util/u.ty"
cp "$T/base/main.ty" "$fx/main.ty"
mkdir -p "$fx/extra"
printf 'package extra\n\nfn val() -> int:\n    return 7\n' >"$fx/extra/e.ty"
python3 - "$fx/main.ty" <<'PY'
import sys
p=sys.argv[1]
s=open(p).read()
s=s.replace('import "core:strings"','import "core:strings"\nimport "extra"')
s=s.replace('println(util.tag("v=" + str(y)) + " " + strings.to_lower("OK"))',
            'println(util.tag("v=" + str(y + extra.val())) + " " + strings.to_lower("OK"))')
open(p,'w').write(s)
PY
run "import-change" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "import change"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "import change"
[ "$(out_of "$out")" = "V=22 ok" ] || fail "import stale binary: $(out_of "$out")"
same_as_clean "$out"
rm -rf "$fx/extra"
cp "$T/base/main.ty" "$fx/main.ty"
run "import-restore" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "import restore output"

# Package file-set add/remove: directory listing digest invalidates.
printf 'package geom\n\nfn extra_val() -> int:\n    return 99\n' >"$fx/geom/c.ty"
run "file-add" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=dir-changed" "$T/last.out" "file add"
grep -qx "cache-explain: changed=$fx/geom" "$T/last.out" || fail "file add dir changed"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "file add output"
rm -f "$fx/geom/c.ty"
run "file-remove" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "file remove"
grep -Eq 'cache-explain: reason=(source-missing|dir-changed)' "$T/last.out" \
    || { cat "$T/last.out"; fail "file remove reason"; }
grep -qx "cache-explain: changed=$fx/geom/c.ty" "$T/last.out" || { cat "$T/last.out"; fail "file remove changed"; }
[ "$(out_of "$out")" = "V=15 ok" ] || fail "file remove output"

# ---- [5] flags / target / PGO / deps / shim / runtime inputs ----
run "flag-fast" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=exact" "$T/last.out" "flag baseline"
run "flag-release" --cc "$CCW" --cache "$c" --cache-explain "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=flags-changed" "$T/last.out" "flag change"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "release output"
run "flag-fast-again" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=flags-changed" "$T/last.out" "flag change back"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "fast output"

if "$REAL_CC" -march=x86-64-v2 -E -x c /dev/null -o /dev/null 2>/dev/null; then
    run "target" --cc "$CCW" --cache "$c" --cache-explain --fast --target x86-64-v2 "$fx/main.ty" -o "$out"
    hasx "cache-explain: reason=flags-changed" "$T/last.out" "target change"
    [ "$(out_of "$out")" = "V=15 ok" ] || fail "target output"
    run "target-back" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
    hasx "cache-explain: reason=flags-changed" "$T/last.out" "target change back"
fi

mkdir -p "$T/pgo"
if "$REAL_CC" -fprofile-generate="$T/pgo" -E -x c /dev/null -o /dev/null 2>/dev/null; then
    run "pgo-on" --cc "$CCW" --cache "$c" --cache-explain --fast --pgo-generate "$T/pgo" "$fx/main.ty" -o "$out"
    hasx "cache-explain: reason=flags-changed" "$T/last.out" "pgo change"
    [ "$(out_of "$out")" = "V=15 ok" ] || fail "pgo output"
    run "pgo-off" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
    hasx "cache-explain: reason=flags-changed" "$T/last.out" "pgo off"
fi

run "deps-base" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
printf '# local package deps comment 2\n' >"$fx/geom/deps"
run "deps-change" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=input-changed" "$T/last.out" "deps change"
grep -qx "cache-explain: changed=$fx/geom/deps" "$T/last.out" || fail "deps changed file"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "deps output"
cp "$T/base/geom_deps" "$fx/geom/deps"
run "deps-restore" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=input-changed" "$T/last.out" "deps restore"

# --shim content change rebuilds the cached shim object and updates the binary.
shd="$T/shimfx"
mkdir -p "$shd"
cat >"$shd/main.ty" <<'TY'
package main

extern fn cache_shim_val() -> int

fn main():
    println("shim=" + str(cache_shim_val()))
TY
cat >"$shd/shim.c" <<'C'
long cache_shim_val(void) { return 5; }
C
sc="$T/shim-cache"
run "shim-cold" --cc "$CCW" --cache "$sc" --cache-explain --fast --shim "$shd/shim.c" "$shd/main.ty" -o "$T/shim-bin"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "shim cold"
[ "$(out_of "$T/shim-bin")" = "shim=5" ] || fail "shim cold output"
cat >"$shd/shim.c" <<'C'
long cache_shim_val(void) { return 9; }
C
run "shim-change" --cc "$CCW" --cache "$sc" --cache-explain --fast --shim "$shd/shim.c" "$shd/main.ty" -o "$T/shim-bin"
hasx "cache-explain: reason=input-changed" "$T/last.out" "shim change"
grep -qx "cache-explain: changed=$shd/shim.c" "$T/last.out" || fail "shim changed file"
grep -q '^cache-explain: built-object=.*shim_.*\.o$' "$T/last.out" || fail "shim object not rebuilt"
[ "$(out_of "$T/shim-bin")" = "shim=9" ] || fail "shim stale output: $(out_of "$T/shim-bin")"

# --runtime content change rebuilds the LLVM runtime support object.
rt="$T/rt"
mkdir -p "$rt"
cp runtime/tycho_llvm_rt.c "$rt/tycho_llvm_rt.c"
rc="$T/rt-cache"
run "rt-cold" --cc "$CCW" --cache "$rc" --cache-explain --fast --runtime "$rt/tycho_llvm_rt.c" "$fx/main.ty" -o "$T/rt-bin"
[ "$(out_of "$T/rt-bin")" = "V=15 ok" ] || fail "rt cold output"
printf '\n/* runtime comment edit */\n' >>"$rt/tycho_llvm_rt.c"
run "rt-change" --cc "$CCW" --cache "$rc" --cache-explain --fast --runtime "$rt/tycho_llvm_rt.c" "$fx/main.ty" -o "$T/rt-bin"
hasx "cache-explain: reason=input-changed" "$T/last.out" "runtime change"
grep -qx "cache-explain: changed=$rt/tycho_llvm_rt.c" "$T/last.out" || fail "runtime changed file"
grep -q '^cache-explain: built-object=.*support\.o$' "$T/last.out" || fail "runtime change did not rebuild support.o"
[ "$(out_of "$T/rt-bin")" = "V=15 ok" ] || fail "rt output"

# ---- [6] -g debug builds honor source locations ----
gc="$T/gdbg-cache"
cp "$T/base/main.ty" "$fx/main.ty"
run "g-cold" --cc "$CCW" --cache "$gc" --cache-explain --fast -g "$fx/main.ty" -o "$T/gbin"
[ "$(out_of "$T/gbin")" = "V=15 ok" ] || fail "debug output"
sed -i '3i # debug shift' "$fx/main.ty"
run "g-shift" --cc "$CCW" --cache "$gc" --cache-explain --fast -g "$fx/main.ty" -o "$T/gbin"
hasx "cache-explain: reason=source-location-changed" "$T/last.out" "debug line shift"
[ "$(out_of "$T/gbin")" = "V=15 ok" ] || fail "debug shift output"
cp "$T/base/main.ty" "$fx/main.ty"

# ---- [7] warnings: repeated warnings still print; line shifts update locations ----
w="$T/warnfx"
mkdir -p "$w"
cat >"$w/main.ty" <<'TY'
package main

# deprecated: use fresh() instead
fn old() -> int:
    return 1

fn fresh() -> int:
    return 1

fn main():
    println(str(old()))
TY
wc="$T/warn-cache"
run "warn-cold" --cc "$CCW" --cache "$wc" --cache-explain --fast "$w/main.ty" -o "$T/wbin"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "warn cold"
grep -q 'warning: `old` is deprecated' "$T/last.err" || fail "warn cold missing warning"
grep -q "$w/main.ty:11: warning:" "$T/last.err" || fail "warn cold wrong line: $(cat "$T/last.err")"
run "warn-repeat" --cc "$CCW" --cache "$wc" --cache-explain --fast "$w/main.ty" -o "$T/wbin"
hasx "cache-explain: result=miss" "$T/last.out" "warn repeat"
hasx "cache-explain: reason=warnings-recorded" "$T/last.out" "warn repeat"
grep -q "$w/main.ty:11: warning:" "$T/last.err" || fail "warn repeat lost warning"
[ "$(out_of "$T/wbin")" = "1" ] || fail "warn output"
sed -i '3i # shift warning line' "$w/main.ty"
run "warn-shift" --cc "$CCW" --cache "$wc" --cache-explain --fast "$w/main.ty" -o "$T/wbin"
hasx "cache-explain: reason=source-location-changed" "$T/last.out" "warn shift"
grep -q "$w/main.ty:12: warning:" "$T/last.err" || fail "warn shift wrong line: $(cat "$T/last.err")"

# A comment that becomes `# deprecated:` in place (same line count, same tokens)
# must rebuild and warn: dnotes are part of the semantic token hash.
d="$T/depfx"
mkdir -p "$d"
cat >"$d/main.ty" <<'TY'
package main

# placeholder comment
fn old() -> int:
    return 2

fn main():
    println(str(old()))
TY
dc="$T/dep-cache"
run "dep-base" --cc "$CCW" --cache "$dc" --cache-explain --fast "$d/main.ty" -o "$T/dbin"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "dep base"
grep -q 'warning:' "$T/last.err" && fail "dep base emitted warning"
sed -i '3s/.*/# deprecated: use new()/' "$d/main.ty"
run "dep-add" --cc "$CCW" --cache "$dc" --cache-explain --fast "$d/main.ty" -o "$T/dbin"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "dep add"
grep -q 'warning: `old` is deprecated: use new()' "$T/last.err" || fail "dep add lost warning: $(cat "$T/last.err")"
[ "$(out_of "$T/dbin")" = "2" ] || fail "dep output"

# ---- [8] errors: correct shifted locations; failures never poison the cache ----
e="$T/errfx"
mkdir -p "$e"
cat >"$e/main.ty" <<'TY'
package main

fn f(x: int) -> int:
    return x + 1

fn main():
    println(str(f(1)))
TY
ec="$T/err-cache"
run "err-base" --cc "$CCW" --cache "$ec" --cache-explain --fast "$e/main.ty" -o "$T/ebin"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "err base"
cp "$ec/build.manifest" "$T/err-man.before"
"$T/ebin" | grep -qx '2' || fail "err base output"
sed -i 's/f(1)/missing(1)/' "$e/main.ty"
failrun "err-missing" --cc "$CCW" --cache "$ec" --cache-explain --fast "$e/main.ty" -o "$T/ebin"
grep -q "$e/main.ty:7: error:" "$T/last.err" || fail "err missing wrong location: $(cat "$T/last.err")"
cmp -s "$ec/build.manifest" "$T/err-man.before" || fail "failed build polluted the manifest"
sed -i '3i # shift error line' "$e/main.ty"
failrun "err-shift" --cc "$CCW" --cache "$ec" --cache-explain --fast "$e/main.ty" -o "$T/ebin"
grep -q "$e/main.ty:8: error:" "$T/last.err" || fail "err shifted wrong location: $(cat "$T/last.err")"
cmp -s "$ec/build.manifest" "$T/err-man.before" || fail "second failed build polluted manifest"
cat >"$e/main.ty" <<'TY'
package main

fn f(x: int) -> int:
    return x + 1

fn main():
    println(str(f(1)))
TY
run "err-recover" --cc "$CCW" --cache "$ec" --cache-explain --fast "$e/main.ty" -o "$T/ebin"
hasx "cache-explain: match=exact" "$T/last.out" "err recovery exact hit"
[ "$(out_of "$T/ebin")" = "2" ] || fail "err recovery output"

# ---- [9] malformed / old manifests fail safely and rebuild ----
restore_all
run "man-base" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
printf 'deadbeef\n123:456\nabc|%s\n' "$fx/main.ty" >"$c/build.manifest"
run "man-old" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "old manifest"
hasx "cache-explain: reason=manifest-version" "$T/last.out" "old manifest"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "old manifest output"
head -1 "$c/build.manifest" | grep -qx 'tycho-cache-manifest/v3' || fail "old manifest not rewritten"
# A v2 manifest (previous schema) safely misses and is rewritten to v3.
printf 'tycho-cache-manifest/v2\nK|x\nB|y\nW|0\n' >"$c/build.manifest"
run "man-v2" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "v2 manifest"
hasx "cache-explain: reason=manifest-version" "$T/last.out" "v2 manifest"
head -1 "$c/build.manifest" | grep -qx 'tycho-cache-manifest/v3' || fail "v2 manifest not rewritten to v3"
printf 'tycho-cache-manifest/v3\nK|x\n' >"$c/build.manifest"
run "man-mal" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=manifest-malformed" "$T/last.out" "malformed manifest"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "malformed manifest output"
printf 'tycho-cache-manifest/v3\nK|x\nB|y\nW|maybe\n' >"$c/build.manifest"
run "man-badw" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=manifest-malformed" "$T/last.out" "bad W manifest"
printf 'not a manifest at all\n' >"$c/build.manifest"
run "man-garbage" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "garbage manifest"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "garbage manifest output"

# ---- [10] cache pruning: missing artifacts/base/cache force rebuild ----
run "prune-base" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
mo=$(ls "$c"/pkg_*_main_*.o | head -1)
rm -f "$mo"
: >"$CCLOG"
run "prune-obj" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: result=miss" "$T/last.out" "pruned object"
hasx "cache-explain: reason=artifact-missing" "$T/last.out" "pruned object"
grep -qx "cache-explain: changed=$mo" "$T/last.out" || fail "pruned object changed path"
grep -q "^cache-explain: built-object=$mo$" "$T/last.out" || fail "pruned object not rebuilt"
[ -s "$CCLOG" ] || fail "pruned object did not invoke cc"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "pruned object output"

mc=$(ls "$c"/pkg_*_main_*.ll | head -1)
rm -f "$mc"
run "prune-csrc" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=artifact-missing" "$T/last.out" "pruned .ll"
grep -q '^cache-explain: built-object=.*main_[0-9]*\.o$' "$T/last.out" || fail "pruned .ll did not rebuild object"
[ -f "$mc" ] || fail "pruned .ll not regenerated"
run "prune-csrc-again" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=exact" "$T/last.out" "pruned .ll converge"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "pruned ll output"

rm -f "$out"
run "prune-basebin" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=base-missing" "$T/last.out" "missing base"
hasx "cache-explain: built-objects=0" "$T/last.out" "missing base relink"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "missing base output"

rm -rf "$c"
run "prune-all" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "missing cache dir"
grep -q '^cache-explain: built-objects=' "$T/last.out" || fail "missing cache explain"
[ "$(out_of "$out")" = "V=15 ok" ] || fail "missing cache output"

# ---- [11] deterministic stale-result mutation loop ----
restore_all
run "fuzz-base" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
run "fuzz-warm" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
hasx "cache-explain: match=exact" "$T/last.out" "fuzz warm"
i=0
while [ "$i" -lt 12 ]; do
    restore_all
    python3 - "$fx/main.ty" "$i" <<'PY'
import sys
p, i = sys.argv[1], int(sys.argv[2])
lines = open(p).read().splitlines()
ops = [
    lambda L: L + ["# seed comment %d" % i],
    lambda L: L[:3] + ["# inline shift %d" % i] + L[3:],
    lambda L: [l.replace("geom.mix(3)", "geom.mix(%d)" % (3 + i)) for l in L],
    lambda L: [l.replace("str(y)", "str(y + %d)" % i) for l in L],
    lambda L: [l.replace("    ", "  ", 1) for l in L],
]
out = ops[i % len(ops)](lines)
open(p, "w").write("\n".join(out) + "\n")
PY
    # A mutation that changes code must match a fresh single-TU compile; a
    # trivia-only one must hit semantically or rebuild without stale output.
    if "$TC" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out" \
            >"$T/last.out" 2>"$T/last.err"; then
        want=$(clean_ref)
        got=$("$out") || fail "fuzz seed $i binary failed"
        [ "$got" = "$want" ] || fail "fuzz seed $i stale: cached [$got] clean [$want]"
        grep -q '^cache-explain: result=' "$T/last.out" || fail "fuzz seed $i missing explain"
    else
        fail "fuzz seed $i build failed: $(cat "$T/last.out" "$T/last.err")"
    fi
    i=$((i + 1))
done
restore_all
run "fuzz-end" --cc "$CCW" --cache "$c" --cache-explain --fast "$fx/main.ty" -o "$out"
grep -q '^cache-explain: result=' "$T/last.out" || fail "fuzz end missing explain"
same_as_clean "$out"

echo "cache-incremental: ok (v3 semantic+declaration manifest, --cache-explain, soundness invalidation, pruning, stale-result loop)"
