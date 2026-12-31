#!/bin/sh
# Declaration/interface manifest (v3), early-cutoff object/header reuse,
# deterministic --cache-explain text/JSON, and the native comptime evaluation
# cache (persistent + in-process hits, fail-closed invalidation and parity).
set -eu
cd "$(dirname "$0")/.." || exit 2
TC=${TYCHOC:-./tychoc}
[ -x "$TC" ] || { echo "cache-decls: no $TC -- run 'make tychoc' first" >&2; exit 2; }
T="$(mktemp -d "${TMPDIR:-/tmp}/tycho-cache-decls.XXXXXX")"
trap 'rm -rf "$T"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"
fail() { echo "cache-decls: FAILED -- $*" >&2; exit 1; }
has() { grep -q -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "missing [$1] in $3"; }; }
hasx() { grep -qx -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "missing line [$1] in $3"; }; }
nohas() { ! grep -q -- "$1" "$2" || { echo "--- $2"; cat "$2"; fail "unexpected [$1] in $3"; }; }

REAL_CC=$(command -v clang)
cat >"$T/ccwrap" <<'WRAP'
#!/bin/sh
printf '%s\n' "$*" >> "${CCLOG:-/dev/null}"
exec "$REAL_CC" "$@"
WRAP
chmod +x "$T/ccwrap"
export REAL_CC CCLOG="$T/cc.log"
CCW="$T/ccwrap"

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

fx="$T/fx"
mkdir -p "$fx/geom" "$fx/util" "$T/base"
cat >"$fx/geom/a.ty" <<'TY'
package geom

const SCALE = 2

struct Pair:
    a: int
    b: int

fn sq(x: int) -> int:
    return x * x

fn mix(x: int) -> int:
    return sq(x) + SCALE
TY
cat >"$fx/util/u.ty" <<'TY'
package util

fn add2(a: int, b: int) -> int:
    return a + b

fn twice(x: int) -> int:
    return x * 2
TY
cat >"$fx/main.ty" <<'TY'
package main

import "geom"
import "util"

fn main():
    p := geom.Pair(1, 2)
    x := geom.mix(3) + p.a
    y := util.add2(x, 4) + p.b
    println(str(util.twice(y)))
TY
cp "$fx/geom/a.ty" "$T/base/geom_a.ty"
cp "$fx/util/u.ty" "$T/base/util_u.ty"
cp "$fx/main.ty" "$T/base/main.ty"
restore_all() {
    cp "$T/base/geom_a.ty" "$fx/geom/a.ty"
    cp "$T/base/util_u.ty" "$fx/util/u.ty"
    cp "$T/base/main.ty" "$fx/main.ty"
    rm -f "$fx/geom/extra.ty"
}
clean_ref() {
    "$TC" --fast "$fx/main.ty" -o "$T/clean" >/dev/null 2>&1 || fail "clean build failed"
    "$T/clean"
}
same_as_clean() {
    want=$(clean_ref)
    got=$("$1") || fail "cached binary $1 failed"
    [ "$got" = "$want" ] || fail "cached binary [$got] != clean [$want]"
}
r() { # label, extra args appended before source
    _l=$1; shift
    run "$_l" --cc "$CCW" --cache "$c" --cache-explain --fast "$@" "$fx/main.ty" -o "$out"
}
c="$T/c"
out="$T/bin"

# ---- [1] cold manifest v3 declaration entries + deterministic manifest ----
restore_all
: >"$CCLOG"
r cold
has "schema=tycho-cache-explain/v1" "$T/last.out" "cold schema"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "cold"
hasx "cache-explain: interface=unknown" "$T/last.out" "cold interface"
hasx "cache-explain: built-objects=4" "$T/last.out" "cold objects"
head -1 "$c/build.manifest" | grep -qx 'tycho-cache-manifest/v3' || fail "manifest not v3"
grep -q '^Q|fn|sq|' "$c/build.manifest" || fail "no Q fn sq"
grep -q '^Q|struct|Pair|' "$c/build.manifest" || fail "no Q struct Pair"
grep -q '^Q|const|SCALE|' "$c/build.manifest" || fail "no Q const SCALE"
grep -q "^Q|fn|main|.*|$fx/main.ty\$" "$c/build.manifest" || fail "no Q fn main"
grep -q "^G|.*|geom|$fx/geom\$" "$c/build.manifest" || fail "no G geom"
grep -q "^G|.*|util|$fx/util\$" "$c/build.manifest" || fail "no G util"
grep '^Q|' "$c/build.manifest" | LC_ALL=C sort -c || fail "Q entries not sorted"
grep '^G|' "$c/build.manifest" | LC_ALL=C sort -c || fail "G entries not sorted"
same_as_clean "$out"
cp "$c/build.manifest" "$T/man.cold"
rm -f "$c/build.manifest"
: >"$CCLOG"
r cold2
hasx "cache-explain: reason=no-manifest" "$T/last.out" "manifest removed"
cmp -s "$c/build.manifest" "$T/man.cold" || fail "cold manifest not deterministic"
same_as_clean "$out"

# ---- [2] exact warm hit: no frontend, no cc, deterministic text/JSON ----
: >"$CCLOG"
r warm
hasx "cache-explain: result=hit" "$T/last.out" "warm"
hasx "cache-explain: match=exact" "$T/last.out" "warm"
hasx "cache-explain: interface=unchanged" "$T/last.out" "warm iface"
hasx "cache-explain: early-cutoff=interface-unchanged" "$T/last.out" "warm early"
hasx "cache-explain: built-objects=0" "$T/last.out" "warm objects"
hasx "cache-explain: reused-objects=4" "$T/last.out" "warm objects"
nohas "cache-explain: decl-" "$T/last.out" "warm no decls"
[ ! -s "$CCLOG" ] || fail "exact hit invoked cc"
cp "$T/last.out" "$T/warm1.out"
r warm2
cmp -s "$T/warm1.out" "$T/last.out" || fail "warm text explain not deterministic"
r warmjson --json
# JSON is printed first; the trailing built line stays a plain line.
head -1 "$T/last.out" >"$T/j.json"
python3 - "$T/j.json" <<'PY' || fail "warm JSON explain invalid"
import json,sys
j=json.load(open(sys.argv[1]))
assert j["schema"]=="tycho-cache-explain-json/v1", j
assert j["result"]=="hit" and j["match"]=="exact", j
assert j["interface"]=="unchanged" and j["earlyCutoff"]=="interface-unchanged", j
assert j["declChanges"]==[] and j["changed"]==[] and j["builtObjects"]==[], j
assert set(j["comptimeCache"])=={"hits","persistentHits","misses"}, j
PY
r warmjson2 --json
head -1 "$T/last.out" >"$T/j2.json"
cmp -s "$T/j.json" "$T/j2.json" || fail "warm JSON explain not deterministic"

# ---- [3] body-only change: interface unchanged, only geom object rebuilt ----
main_ll_before=$(cat "$c"/pkg_*_main_*.ll | cksum)
iface_before=$(grep '^Q|fn|sq|' "$c/build.manifest" | cut -d'|' -f1-4)
x_before=$(grep '^X|' "$c/build.manifest" | LC_ALL=C sort)
s_before=$(grep "^S|.*|$fx/geom/a.ty\$" "$c/build.manifest" | cut -d'|' -f2,5)
: >"$CCLOG"
sed -i 's|return x \* x|return x * x + 0|' "$fx/geom/a.ty"
r body
hasx "cache-explain: result=miss" "$T/last.out" "body"
hasx "cache-explain: reason=source-token-changed" "$T/last.out" "body"
hasx "cache-explain: interface=unchanged" "$T/last.out" "body iface"
hasx "cache-explain: early-cutoff=body-only" "$T/last.out" "body early"
grep -qx "cache-explain: changed=$fx/geom/a.ty" "$T/last.out" || fail "body changed file"
grep -qx "cache-explain: decl-body-changed=$fx/geom/a.ty:fn:sq" "$T/last.out" || fail "body decl event"
nohas "cache-explain: decl-interface-changed" "$T/last.out" "body no iface event"
nohas "cache-explain: decl-added" "$T/last.out" "body no added"
nohas "cache-explain: decl-removed" "$T/last.out" "body no removed"
hasx "cache-explain: built-objects=1" "$T/last.out" "body one object"
hasx "cache-explain: reused-objects=3" "$T/last.out" "body reuse"
grep -q "^cache-explain: built-object=.*pkg_.*geom_[0-9]*\.o\$" "$T/last.out" || fail "body did not build geom"
grep -q "^cache-explain: reused-object=.*pkg_.*main_[0-9]*\.o\$" "$T/last.out" || fail "body rebuilt dependant main"
[ "$(grep -c ' -c ' "$CCLOG" || true)" -eq 1 ] || { cat "$CCLOG"; fail "body rebuilt more than one object"; }
grep -q 'pkg_.*geom_[0-9]*\.ll' "$CCLOG" || { cat "$CCLOG"; fail "body did not compile geom.ll"; }
[ "$(cat "$c"/pkg_*_main_*.ll | cksum)" = "$main_ll_before" ] || fail "body-only changed main unit .ll"
iface_after=$(grep '^Q|fn|sq|' "$c/build.manifest" | cut -d'|' -f1-4)
[ "$iface_before" = "$iface_after" ] || fail "sq iface changed"
x_after=$(grep '^X|' "$c/build.manifest" | LC_ALL=C sort)
[ "$x_before" = "$x_after" ] || fail "body-only changed exact-only inputs"
s_after=$(grep "^S|.*|$fx/geom/a.ty\$" "$c/build.manifest" | cut -d'|' -f2,5)
[ "${s_before#*|}" = "${s_after#*|}" ] || fail "body-only changed file iface"
[ "${s_before%%|*}" != "${s_after%%|*}" ] || fail "body-only did not update exact hash"
same_as_clean "$out"

# Comment-only after body: semantic hit keeps interface/declaration state.
printf '# tail note\n' >>"$fx/geom/a.ty"
: >"$CCLOG"
r comment
hasx "cache-explain: result=hit" "$T/last.out" "comment"
hasx "cache-explain: match=semantic" "$T/last.out" "comment"
hasx "cache-explain: interface=unchanged" "$T/last.out" "comment iface"
hasx "cache-explain: early-cutoff=interface-unchanged" "$T/last.out" "comment early"
hasx "cache-explain: built-objects=0" "$T/last.out" "comment"
nohas "cache-explain: decl-" "$T/last.out" "comment no decls"
[ ! -s "$CCLOG" ] || fail "semantic hit invoked cc"
same_as_clean "$out"
r comment-exact
hasx "cache-explain: match=exact" "$T/last.out" "comment converges"

# Line shift: frontend reruns, but no declaration/interface change; only geom.
: >"$CCLOG"
sed -i '1i # shifted line' "$fx/geom/a.ty"
r lineshift
hasx "cache-explain: reason=source-location-changed" "$T/last.out" "lineshift"
hasx "cache-explain: interface=unchanged" "$T/last.out" "lineshift iface"
hasx "cache-explain: early-cutoff=interface-unchanged" "$T/last.out" "lineshift early"
hasx "cache-explain: built-objects=1" "$T/last.out" "lineshift objects"
nohas "cache-explain: decl-" "$T/last.out" "lineshift no decl changes"
[ "$(grep -c ' -c ' "$CCLOG" || true)" -eq 1 ] || fail "lineshift rebuilt unrelated objects"
same_as_clean "$out"

# ---- [4] interface change in a function signature ----
restore_all
sed -i 's|fn mix(x: int) -> int:|fn mix(x: int, y: int) -> int:|' "$fx/geom/a.ty"
sed -i 's|return sq(x) + SCALE|return sq(x) + SCALE + y|' "$fx/geom/a.ty"
sed -i 's|geom.mix(3)|geom.mix(3, 5)|' "$fx/main.ty"
: >"$CCLOG"
r iface
hasx "cache-explain: result=miss" "$T/last.out" "iface"
hasx "cache-explain: interface=changed" "$T/last.out" "iface"
grep -qx "cache-explain: interface-changed-pkg=$fx/geom" "$T/last.out" || fail "iface changed pkg"
grep -qx "cache-explain: decl-interface-changed=$fx/geom/a.ty:fn:mix" "$T/last.out" || fail "iface decl event"
hasx "cache-explain: early-cutoff=interface-changed" "$T/last.out" "iface early"
grep -q "^cache-explain: built-object=.*pkg_.*main_[0-9]*\.o\$" "$T/last.out" || fail "iface did not rebuild main"
grep -q "^cache-explain: built-object=.*pkg_.*geom_[0-9]*\.o\$" "$T/last.out" || fail "iface did not rebuild geom"
[ "$(grep -c ' -c ' "$CCLOG" || true)" -ge 2 ] || fail "iface rebuild did not invoke cc twice"
same_as_clean "$out"

# ---- [5] const and struct/type interface changes ----
restore_all
sed -i 's|const SCALE = 2|const SCALE = 3|' "$fx/geom/a.ty"
r const-change
hasx "cache-explain: interface=changed" "$T/last.out" "const iface"
grep -qx "cache-explain: decl-interface-changed=$fx/geom/a.ty:const:SCALE" "$T/last.out" || fail "const decl event"
same_as_clean "$out"

restore_all
sed -i 's|    b: int|    c: int|' "$fx/geom/a.ty"
sed -i 's|p\.b|p.c|' "$fx/main.ty"
sed -i 's|geom.Pair(1, 2)|geom.Pair(1, 2)|' "$fx/main.ty"
python3 - "$fx/main.ty" "$fx/geom/a.ty" <<'PY'
import sys
mp, gp = sys.argv[1], sys.argv[2]
s=open(mp).read()
# Pair construction is positional, so field rename needs no call change.
open(mp,'w').write(s)
PY
r type-change
hasx "cache-explain: interface=changed" "$T/last.out" "type iface"
grep -qx "cache-explain: decl-interface-changed=$fx/geom/a.ty:struct:Pair" "$T/last.out" || fail "struct decl event"
same_as_clean "$out"

# ---- [6] added and removed declarations ----
restore_all
cat >>"$fx/geom/a.ty" <<'TY'

fn extra(x: int) -> int:
    return x + 1
TY
r decl-add
hasx "cache-explain: interface=changed" "$T/last.out" "add iface"
grep -qx "cache-explain: decl-added=$fx/geom/a.ty:fn:extra" "$T/last.out" || fail "decl-added"
same_as_clean "$out"
restore_all
r decl-remove
hasx "cache-explain: interface=changed" "$T/last.out" "remove iface"
grep -qx "cache-explain: decl-removed=$fx/geom/a.ty:fn:extra" "$T/last.out" || fail "decl-removed"
same_as_clean "$out"

# Package file-set addition is interface + declaration change.
restore_all
cat >"$fx/geom/extra.ty" <<'TY'
package geom

fn file_extra(x: int) -> int:
    return x + 2
TY
r file-add
hasx "cache-explain: interface=changed" "$T/last.out" "file add iface"
grep -qx "cache-explain: decl-added=$fx/geom/extra.ty:fn:file_extra" "$T/last.out" || fail "file add decl event"
same_as_clean "$out"
rm -f "$fx/geom/extra.ty"

# ---- [7] JSON explain on a body-only miss ----
restore_all
r json-base
sed -i 's|return x \* x|return x * x + 1|' "$fx/geom/a.ty"
run json-body --cc "$CCW" --cache "$c" --cache-explain --json --fast "$fx/main.ty" -o "$out"
head -1 "$T/last.out" >"$T/jb.json"
python3 - "$T/jb.json" "$fx/geom/a.ty" <<'PY' || fail "body JSON explain invalid"
import json,sys
j=json.load(open(sys.argv[1]))
assert j["schema"]=="tycho-cache-explain-json/v1", j
assert j["result"]=="miss" and j["match"]=="none", j
assert j["interface"]=="unchanged" and j["earlyCutoff"]=="body-only", j
assert len(j["builtObjects"])==1 and len(j["reusedObjects"])==3, j
assert j["declChanges"]==[{"file":sys.argv[2],"kind":"fn","name":"sq","change":"body"}], j
PY
same_as_clean "$out"

# ---- [8] old/malformed manifests safely miss and rebuild v3 ----
restore_all
r man-base
printf 'tycho-cache-manifest/v2\nK|x\nB|y\nW|0\n' >"$c/build.manifest"
: >"$CCLOG"
r man-v2
hasx "cache-explain: result=miss" "$T/last.out" "v2 manifest"
hasx "cache-explain: reason=manifest-version" "$T/last.out" "v2 manifest"
hasx "cache-explain: interface=unknown" "$T/last.out" "v2 manifest iface"
head -1 "$c/build.manifest" | grep -qx 'tycho-cache-manifest/v3' || fail "v2 manifest not rewritten"
hasx "cache-explain: built-objects=0" "$T/last.out" "v2 manifest reuses matching objects"
same_as_clean "$out"
printf 'tycho-cache-manifest/v3\nK|x\nB|y\nW|0\nS|bad\n' >"$c/build.manifest"
r man-mal
hasx "cache-explain: reason=manifest-malformed" "$T/last.out" "malformed manifest"
same_as_clean "$out"
printf 'tycho-cache-manifest/v3\nK|x\nB|y\nW|0\nQ|fn|n||c|/p\n' >"$c/build.manifest"
r man-malq
hasx "cache-explain: reason=manifest-malformed" "$T/last.out" "malformed Q manifest"
same_as_clean "$out"

# ---- [9] native comptime cache ----
ctfx="$T/ctfx"
ctc="$T/ctc"
mkdir -p "$ctfx" "$ctc"
cat >"$ctfx/main.ty" <<'TY'
package main

comptime fn heavy(n: int) -> int:
    s := 0
    for i in 0..<n:
        s += i * 3 + 1
    return s

comptime fn dbl(x: int) -> int:
    return x * 2

comptime fn bump(x: int) -> int:
    return dbl(x) + 5

const A = heavy(20)
const B = heavy(20)
const C = bump(A)

fn work() -> int:
    return 1

fn main():
    println(f"{A} {B} {C} {work()}")
TY
ctout="$T/ctbin"
ctclean() {
    "$TC" --fast "$ctfx/main.ty" -o "$T/ctclean" >/dev/null 2>&1 || fail "ct clean build failed"
    "$T/ctclean"
}
ctrun() {
    _l=$1; shift
    : >"$T/last.out"; : >"$T/last.err"
    if ! "$TC" "$@" >"$T/last.out" 2>"$T/last.err"; then
        cat "$T/last.out" "$T/last.err" >&2
        fail "$_l: comptime build failed"
    fi
}
ctsame() {
    want=$(ctclean)
    got=$("$ctout") || fail "ct binary failed"
    [ "$got" = "$want" ] || fail "$1: cached [$got] != clean [$want]"
}
ctrun cold --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
hasx "cache-explain: reason=no-manifest" "$T/last.out" "ct cold"
grep -q '^cache-explain: comptime-cache-misses=' "$T/last.out" || fail "ct cold missing misses"
misses=$(sed -n 's/^cache-explain: comptime-cache-misses=//p' "$T/last.out")
hits=$(sed -n 's/^cache-explain: comptime-cache-hits=//p' "$T/last.out")
pers=$(sed -n 's/^cache-explain: comptime-cache-persistent-hits=//p' "$T/last.out")
[ "$misses" -gt 0 ] || fail "ct cold reported no misses"
[ "$hits" -gt 0 ] || fail "ct cold reported no memo/double-parse hits"
[ "$pers" -gt 0 ] || fail "ct cold reported no persistent hits"
[ -d "$ctc/comptime" ] || fail "comptime cache dir missing"
n=$(find "$ctc/comptime" -name '*.val' | wc -l)
[ "$n" -ge 3 ] || fail "expected comptime cache entries, got $n"
f=$(find "$ctc/comptime" -name '*.val' | head -1)
head -1 "$f" | grep -qx 'tycho-comptime-cache/v1' || fail "bad comptime cache header"
ctsame cold

ctrun warm --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
hasx "cache-explain: match=exact" "$T/last.out" "ct warm"
hasx "cache-explain: comptime-cache-hits=0" "$T/last.out" "ct warm hits"
hasx "cache-explain: comptime-cache-misses=0" "$T/last.out" "ct warm misses"
ctsame warm

printf '# eof note\n' >>"$ctfx/main.ty"
ctrun comment --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
hasx "cache-explain: match=semantic" "$T/last.out" "ct comment"
hasx "cache-explain: comptime-cache-misses=0" "$T/last.out" "ct comment"
ctsame comment

# Line shift reruns the frontend; comptime evaluation is served from cache.
sed -i '1i # shift line' "$ctfx/main.ty"
ctrun shift --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
hasx "cache-explain: reason=source-location-changed" "$T/last.out" "ct shift"
hasx "cache-explain: interface=unchanged" "$T/last.out" "ct shift iface"
hasx "cache-explain: comptime-cache-misses=0" "$T/last.out" "ct shift misses"
[ "$(sed -n 's/^cache-explain: comptime-cache-persistent-hits=//p' "$T/last.out")" -gt 0 ] || fail "ct shift no persistent hits"
[ "$(sed -n 's/^cache-explain: comptime-cache-hits=//p' "$T/last.out")" -gt 0 ] || fail "ct shift no hits"
ctsame shift

# Non-comptime body edit: frontend reruns, comptime cache still hits.
sed -i 's|return 1|return 2|' "$ctfx/main.ty"
ctrun nbody --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
hasx "cache-explain: interface=unchanged" "$T/last.out" "ct nbody iface"
hasx "cache-explain: early-cutoff=body-only" "$T/last.out" "ct nbody early"
hasx "cache-explain: comptime-cache-misses=0" "$T/last.out" "ct nbody misses"
[ "$(sed -n 's/^cache-explain: comptime-cache-persistent-hits=//p' "$T/last.out")" -gt 0 ] || fail "ct nbody no persistent hits"
ctsame nbody

# Comptime function body edit invalidates by function source fingerprint.
sed -i 's|return dbl(x) + 5|return dbl(x) + 6|' "$ctfx/main.ty"
ctrun ctbody --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
grep -qx "cache-explain: decl-body-changed=$ctfx/main.ty:fn:bump" "$T/last.out" || fail "ct body decl event"
[ "$(sed -n 's/^cache-explain: comptime-cache-misses=//p' "$T/last.out")" -gt 0 ] || fail "ct body did not miss"
ctsame ctbody

# Dependency (helper comptime fn) body edit invalidates bump's cache key.
sed -i 's|return x \* 2|return x * 2 + 1|' "$ctfx/main.ty"
ctrun ctdep --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
[ "$(sed -n 's/^cache-explain: comptime-cache-misses=//p' "$T/last.out")" -gt 0 ] || fail "ct dep did not miss"
ctsame ctdep

# Argument edit invalidates.
sed -i 's|heavy(20)|heavy(25)|g' "$ctfx/main.ty"
ctrun ctarg --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
[ "$(sed -n 's/^cache-explain: comptime-cache-misses=//p' "$T/last.out")" -gt 0 ] || fail "ct arg did not miss"
ctsame ctarg

# Malformed value file fails closed (miss, recompute, rewrite) and parity holds.
f=$(ls -t "$ctc/comptime"/*.val | head -1)
printf 'garbage\n' >"$f"
sed -i '1i # another shift' "$ctfx/main.ty"
ctrun ctmal --cc "$CCW" --cache "$ctc" --cache-explain --fast "$ctfx/main.ty" -o "$ctout"
[ "$(sed -n 's/^cache-explain: comptime-cache-misses=//p' "$T/last.out")" -gt 0 ] || fail "ct malformed did not miss"
ctsame ctmal
head -1 "$f" | grep -qx 'tycho-comptime-cache/v1' || fail "malformed value not rewritten"

# JSON comptime counts on a frontend-rerun hit.
sed -i '1i # json shift' "$ctfx/main.ty"
ctrun ctjson --cc "$CCW" --cache "$ctc" --cache-explain --json --fast "$ctfx/main.ty" -o "$ctout"
head -1 "$T/last.out" >"$T/ct.json"
python3 - "$T/ct.json" <<'PY' || fail "comptime JSON explain invalid"
import json,sys
j=json.load(open(sys.argv[1]))
assert j["schema"]=="tycho-cache-explain-json/v1", j
assert j["comptimeCache"]["misses"]==0, j
assert j["comptimeCache"]["hits"]>0 and j["comptimeCache"]["persistentHits"]>0, j
PY

# Errors are never cached: a failing comptime build writes no value entries.
bad="$T/badfx"
badc="$T/badc"
mkdir -p "$bad" "$badc"
cat >"$bad/main.ty" <<'TY'
package main

comptime fn bad() -> int:
    x := 0
    return 1 / x

const X = bad()

fn main():
    println(str(X))
TY
failrun ctbad --cc "$CCW" --cache "$badc" --fast "$bad/main.ty" -o "$T/badbin"
[ ! -d "$badc/comptime" ] || {
    n=$(find "$badc/comptime" -name '*.val' 2>/dev/null | wc -l)
    [ "$n" -eq 0 ] || fail "failing comptime build wrote $n cache entries"
}

echo "cache-decls: ok (v3 declaration/interface manifest, early cutoff, text+JSON explain, comptime cache)"
