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
echo "split-cache: ok (single-TU and --cache cold/warm agree)"
