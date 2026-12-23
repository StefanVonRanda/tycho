#!/bin/sh
# Verifies `tychoc --cache <dir>` split per-package incremental build matches single-TU output.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

cat >"$tmp/main.ty" <<'TY'
package main
import "core:strings"
import "core:thread"

enum Mode:
    Empty
    Val(int)

fn sq(i: int) -> int:
    return i * i

fn main():
    m := []string: int
    m["a"] = 7
    o := Val(m["a"])
    v := 0
    match o:
        Val(x): v = x
        Empty: v = -1
    xs := thread.par_range(8, 2, sq)
    s := strings.to_upper("ok")
    println(f"{s} v={v} x7={xs[7]}")
TY

./tychoc "$tmp/main.ty" -o "$tmp/single" >/dev/null
./tychoc --cache "$tmp/cache" "$tmp/main.ty" -o "$tmp/cached1" >/dev/null
./tychoc --cache "$tmp/cache" "$tmp/main.ty" -o "$tmp/cached2" >/dev/null
w=$("$tmp/single")
g1=$("$tmp/cached1")
g2=$("$tmp/cached2")
[ "$w" = "OK v=7 x7=49" ] || { echo "split-cache: single got '$w'"; exit 1; }
[ "$g1" = "$w" ] || { echo "split-cache: cached1 got '$g1' want '$w'"; exit 1; }
[ "$g2" = "$w" ] || { echo "split-cache: cached2 got '$g2' want '$w'"; exit 1; }

# Release flag parity: log the real cc argv for single-TU, cached, and --fast.
REAL_CC=$(command -v cc)
cat >"$tmp/ccwrap" <<'WRAP'
#!/bin/sh
printf '%s\n' "$*" >> "$CCLOG"
exec "$REAL_CC" "$@"
WRAP
chmod +x "$tmp/ccwrap"
: >"$tmp/single.log"
CCLOG="$tmp/single.log" REAL_CC="$REAL_CC" ./tychoc --cc "$tmp/ccwrap" "$tmp/main.ty" -o "$tmp/wsingle" >/dev/null
: >"$tmp/cached.log"
CCLOG="$tmp/cached.log" REAL_CC="$REAL_CC" ./tychoc --cc "$tmp/ccwrap" --cache "$tmp/cache" "$tmp/main.ty" -o "$tmp/wcached" >/dev/null
w=$("$tmp/wcached")
[ "$w" = "OK v=7 x7=49" ] || { echo "split-cache: wrapped cached got '$w'"; exit 1; }
grep -Eq '(^| )-O3( |$)' "$tmp/cached.log" || { cat "$tmp/cached.log"; echo "split-cache: cached build not -O3"; exit 1; }
grep -Eq '(-c .*)(support|pkg_).*' "$tmp/cached.log" && grep -Eq '^(.* )-c .* -o ' "$tmp/cached.log" ||
    { cat "$tmp/cached.log"; echo "split-cache: no per-package compiles seen"; exit 1; }
if "$REAL_CC" -flto=auto -E -x c /dev/null -o /dev/null 2>/dev/null; then
    lto_single=$(grep -E ' -o .*wsingle( |$)' "$tmp/single.log" | grep -c -- '-flto' || true)
    lto_compile=$(grep -E -- ' -c .* -o ' "$tmp/cached.log" | grep -c -- '-flto' || true)
    lto_link=$(grep -E ' -o .*wcached( |$)' "$tmp/cached.log" | grep -c -- '-flto' || true)
    [ "$lto_single" -ge 1 ] || { cat "$tmp/single.log"; echo "split-cache: single-TU has no LTO"; exit 1; }
    [ "$lto_compile" -ge 1 ] || { cat "$tmp/cached.log"; echo "split-cache: cached compiles have no LTO"; exit 1; }
    [ "$lto_link" -ge 1 ] || { cat "$tmp/cached.log"; echo "split-cache: cached link has no LTO"; exit 1; }
    if "$REAL_CC" -Werror -Werror=lto-type-mismatch -x c /dev/null -c -o /dev/null 2>/dev/null; then
        grep -E ' -o .*wcached( |$)' "$tmp/cached.log" | grep -q -- '-Werror=lto-type-mismatch' ||
            { cat "$tmp/cached.log"; echo "split-cache: cached LTO build lacks -Werror=lto-type-mismatch"; exit 1; }
    fi
fi
# --fast must switch to -O1 and drop LTO even when reusing the release cache.
: >"$tmp/fast.log"
CCLOG="$tmp/fast.log" REAL_CC="$REAL_CC" ./tychoc --cc "$tmp/ccwrap" --cache "$tmp/cache" --fast \
    "$tmp/main.ty" -o "$tmp/wfast" >/dev/null
[ "$("$tmp/wfast")" = "OK v=7 x7=49" ] || { echo "split-cache: --fast cached output"; exit 1; }
grep -Eq '(^| )-O1( |$)' "$tmp/fast.log" || { cat "$tmp/fast.log"; echo "split-cache: --fast not -O1"; exit 1; }
if grep -Eq '(^| )-flto' "$tmp/fast.log"; then
    cat "$tmp/fast.log"; echo "split-cache: --fast still used LTO"; exit 1
fi
echo "split-cache: ok (single-TU and --cache cold/warm agree; release -O3/LTO parity, --fast -O1 no-LTO)"
