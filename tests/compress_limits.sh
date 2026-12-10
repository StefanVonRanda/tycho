#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || make -s tychoc1 >/dev/null
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM

cp -R corelib "$t/corelib-tiny"
sed 's/const _DEFLATE_MAX_OUT = 1073741824/const _DEFLATE_MAX_OUT = 65536/' \
    "$t/corelib-tiny/compress/deflate.ty" > "$t/deflate.patched" \
    && mv "$t/deflate.patched" "$t/corelib-tiny/compress/deflate.ty"
grep -q 'const _DEFLATE_MAX_OUT = 65536' "$t/corelib-tiny/compress/deflate.ty" || {
    echo "compress-limits: ceiling patch did not apply" >&2; exit 1; }

mkdir -p "$t/p"
cat > "$t/p/main.ty" <<'TY'
package main
import "core:compress"

fn make_buf(n: int) -> bytes:
    u := []u8
    reserve(u, n)
    for i := 0; i < n; i += 1:
        push(u, to_u8(120))
    return to_bytes(u)

fn main():
    ok_g := compress.compress(make_buf(65536))
    big_g := compress.compress(make_buf(65537))
    match compress.decompress(ok_g):
        Ok(v):
            if len(v) != 65536 or v[0] != 120 or v[65535] != 120:
                die("gzip exact limit mismatch")
        Err(_):
            die("gzip exact limit rejected")
    match compress.decompress(big_g):
        Err(compress.TooBig):
            pass
        _:
            die("gzip limit+1 was not TooBig")
    ok_r := compress.raw_compress(make_buf(65536))
    big_r := compress.raw_compress(make_buf(65537))
    match compress.raw_decompress(ok_r):
        Ok(v):
            if len(v) != 65536:
                die("raw exact limit mismatch")
        Err(_):
            die("raw exact limit rejected")
    match compress.raw_decompress(big_r):
        Err(compress.TooBig):
            pass
        _:
            die("raw limit+1 was not TooBig")
    println("compress-limits: green (inclusive output cap; overflow rejected on gzip and raw deflate)")
TY

TYCHO_CORELIB="$t/corelib-tiny" "$TYCHOC" "$t/p/main.ty" -o "$t/compress-limits" >/dev/null
"$t/compress-limits"
