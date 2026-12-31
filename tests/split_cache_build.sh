#!/bin/sh
# Verifies `tychoc --cache <dir>` LLVM per-unit incremental build matches single-TU output.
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

# Flag parity: log the real cc argv for single-TU vs cached compile/link.
REAL_CC=$(command -v clang)
cat >"$tmp/ccwrap" <<'WRAP'
#!/bin/sh
printf '%s\n' "$*" >> "$CCLOG"
exec "$REAL_CC" "$@"
WRAP
chmod +x "$tmp/ccwrap"
codegen_flags() {
    tr ' ' '\n' | sed 's/^-flto.*$/-flto/' |
        grep -Ex '(-O[0-3]|-fwrapv|-ffp-contract=off|-flto|-Werror=lto-type-mismatch|-march=[^ ]+|-ffreestanding|-fno-builtin|-ffunction-sections|-fdata-sections|-g|-DTYCHO_DEBUG)' |
        sort -u || true
}
check_codegen_parity() { # label single.log cached.log single-basename cached-basename
    sl=$(grep -E " -o [^ ]*$3( |\$)" "$1" | head -1)
    ll=$(grep -E " -o [^ ]*$4( |\$)" "$2" | head -1)
    cl=$(grep -E -- ' -c .* -o ' "$2" | head -1)
    if [ -z "$sl" ] || [ -z "$ll" ] || [ -z "$cl" ]; then
        cat "$1" "$2"; echo "split-cache: $5: missing argv lines"; exit 1
    fi
    sf=$(printf '%s\n' "$sl" | codegen_flags)
    lf=$(printf '%s\n' "$ll" | codegen_flags)
    cf=$(printf '%s\n' "$cl" | codegen_flags)
    if [ "$sf" != "$lf" ] || [ "$sf" != "$cf" ]; then
        printf 'single flags:\n%s\ncached compile flags:\n%s\ncached link flags:\n%s\n' "$sf" "$cf" "$lf" >&2
        echo "split-cache: $5: codegen flags differ between single-TU and cached link/compile" >&2
        cat "$1" "$2"; exit 1
    fi
}

run_wrapped() { # logfile args...
    log=$1; shift
    : > "$log"
    CCLOG="$log" REAL_CC="$REAL_CC" ./tychoc --cc "$tmp/ccwrap" "$@"
}

run_wrapped "$tmp/single.log" "$tmp/main.ty" -o "$tmp/wsingle" >/dev/null
run_wrapped "$tmp/cached.log" --cache "$tmp/cache" "$tmp/main.ty" -o "$tmp/wcached" >/dev/null
w=$("$tmp/wcached")
[ "$w" = "OK v=7 x7=49" ] || { echo "split-cache: wrapped cached got '$w'"; exit 1; }
check_codegen_parity "$tmp/single.log" "$tmp/cached.log" wsingle wcached "release"
grep -Eq '(^| )-O3( |$)' "$tmp/cached.log" || { cat "$tmp/cached.log"; echo "split-cache: cached build not -O3"; exit 1; }
grep -Eq -- '-c .*pkg_.*\.ll' "$tmp/cached.log" ||
    { cat "$tmp/cached.log"; echo "split-cache: no per-package LLVM IR compiles seen"; exit 1; }
if "$REAL_CC" -flto=auto -E -x c /dev/null -o /dev/null 2>/dev/null; then
    lto_single=$(grep -E ' -o [^ ]*wsingle( |$)' "$tmp/single.log" | grep -c -- '-flto' || true)
    lto_compile=$(grep -E -- ' -c .* -o ' "$tmp/cached.log" | grep -c -- '-flto' || true)
    lto_link=$(grep -E ' -o [^ ]*wcached( |$)' "$tmp/cached.log" | grep -c -- '-flto' || true)
    [ "$lto_single" -ge 1 ] || { cat "$tmp/single.log"; echo "split-cache: single-TU has no LTO"; exit 1; }
    [ "$lto_compile" -ge 1 ] || { cat "$tmp/cached.log"; echo "split-cache: cached compiles have no LTO"; exit 1; }
    [ "$lto_link" -ge 1 ] || { cat "$tmp/cached.log"; echo "split-cache: cached link has no LTO"; exit 1; }
    if "$REAL_CC" -Werror -Werror=lto-type-mismatch -x c /dev/null -c -o /dev/null 2>/dev/null; then
        grep -E ' -o [^ ]*wcached( |$)' "$tmp/cached.log" | grep -q -- '-Werror=lto-type-mismatch' ||
            { cat "$tmp/cached.log"; echo "split-cache: cached LTO build lacks -Werror=lto-type-mismatch"; exit 1; }
    fi
fi
# --fast must switch to -O1 and drop LTO on both compile and link even when
# reusing the release cache.
run_wrapped "$tmp/fast_single.log" --fast "$tmp/main.ty" -o "$tmp/wfastsingle" >/dev/null
run_wrapped "$tmp/fast.log" --cache "$tmp/cache" --fast "$tmp/main.ty" -o "$tmp/wfast" >/dev/null
[ "$("$tmp/wfast")" = "OK v=7 x7=49" ] || { echo "split-cache: --fast cached output"; exit 1; }
check_codegen_parity "$tmp/fast_single.log" "$tmp/fast.log" wfastsingle wfast "fast"
grep -Eq '(^| )-O1( |$)' "$tmp/fast.log" || { cat "$tmp/fast.log"; echo "split-cache: --fast not -O1"; exit 1; }
if grep -Eq '(^| )-flto' "$tmp/fast.log"; then
    cat "$tmp/fast.log"; echo "split-cache: --fast still used LTO"; exit 1
fi
# Debug keeps -O0/-g/-DTYCHO_DEBUG on compile and link, with no LTO.
run_wrapped "$tmp/dbg_single.log" -g "$tmp/main.ty" -o "$tmp/wdbgsingle" >/dev/null
run_wrapped "$tmp/dbg.log" --cache "$tmp/cache" -g "$tmp/main.ty" -o "$tmp/wdbg" >/dev/null
[ "$("$tmp/wdbg")" = "OK v=7 x7=49" ] || { echo "split-cache: -g cached output"; exit 1; }
check_codegen_parity "$tmp/dbg_single.log" "$tmp/dbg.log" wdbgsingle wdbg "debug"
grep -E ' -o [^ ]*wdbg( |$)' "$tmp/dbg.log" | grep -q -- '-O0' ||
    { cat "$tmp/dbg.log"; echo "split-cache: debug link not -O0"; exit 1; }
grep -E ' -o [^ ]*wdbg( |$)' "$tmp/dbg.log" | grep -q -- '-DTYCHO_DEBUG' ||
    { cat "$tmp/dbg.log"; echo "split-cache: debug link not -DTYCHO_DEBUG"; exit 1; }
# --native is the machine's actual -march flag and must reach the LTO link too.
if "$REAL_CC" -march=native -E -x c /dev/null -o /dev/null 2>/dev/null; then
    run_wrapped "$tmp/nat_single.log" --native "$tmp/main.ty" -o "$tmp/wnatsingle" >/dev/null
    run_wrapped "$tmp/nat.log" --cache "$tmp/cache-native" --native "$tmp/main.ty" -o "$tmp/wnat" >/dev/null
    [ "$("$tmp/wnat")" = "OK v=7 x7=49" ] || { echo "split-cache: --native cached output"; exit 1; }
    check_codegen_parity "$tmp/nat_single.log" "$tmp/nat.log" wnatsingle wnat "native"
    grep -E ' -o [^ ]*wnat( |$)' "$tmp/nat.log" | grep -q -- '-march=native' ||
        { cat "$tmp/nat.log"; echo "split-cache: native link lacks -march=native"; exit 1; }
fi
echo "split-cache: ok (single-TU and --cache cold/warm agree; release/-g/--fast/--native compile+link flag parity)"
