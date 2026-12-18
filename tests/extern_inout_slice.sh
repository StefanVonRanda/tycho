#!/bin/sh
# Verifies extern fn `inout [T]` mutable slices, core:buffer ptr transfers, and io.file_read_at_ptr.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
export TYCHO_CORELIB="$PWD/corelib"

cat >"$tmp/shim.c" <<'C'
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { float x; float y; } Vec2P;

void c_scale_f32(float *xs, int64_t n, float k) {
    for (int64_t i = 0; i < n; i++) xs[i] *= k;
}
void c_inc_u32(uint32_t *xs, int64_t n) {
    for (int64_t i = 0; i < n; i++) xs[i] += 10u;
}
void c_bump_vec(Vec2P *vs, int64_t n) {
    for (int64_t i = 0; i < n; i++) { vs[i].x += 1.0f; vs[i].y += 2.0f; }
}
void *c_staging_new(int64_t n) { return calloc(1, (size_t)n); }
void c_staging_free(void *p) { free(p); }
C

cat >"$tmp/main.ty" <<'TY'
package main
import "core:buffer"
import "core:io"

struct Vec2P:
    x: f32
    y: f32

extern fn c_scale_f32(xs: inout [f32], k: f32)
extern fn c_inc_u32(xs: inout [u32])
extern fn c_bump_vec(vs: inout [Vec2P])
extern fn c_staging_new(n: int) -> ptr
extern fn c_staging_free(p: ptr)

fn main():
    fs := [to_f32(1.5), to_f32(2.0), to_f32(4.0)]
    c_scale_f32(&fs, to_f32(2.0))
    us := [to_u32(1), to_u32(2)]
    c_inc_u32(&us)
    vs := [Vec2P(to_f32(3.0), to_f32(4.0))]
    c_bump_vec(&vs)

    st := c_staging_new(64)
    n1 := buffer.copy_f32s_to_ptr(st, 0, fs)
    n2 := buffer.copy_u32s_to_ptr(st, 16, us)
    b := buffer.new()
    buffer.write(&b, "GPU!")
    n3 := buffer.copy_buf_to_ptr(st, 32, b)
    rb := buffer.copy_from_ptr(st, 32, 4)

    p := "/tmp/tycho_ptr_read_test.bin"
    match io.open_write(p):
        Ok(wf):
            match io.file_write(wf, to_bytes("STREAM_XX")):
                Ok(_): pass
                Err(_): pass
            match io.file_write_at_ptr(wf, 7, st, 32, 2):
                Ok(_): pass
                Err(_): pass
            match io.file_flush(wf):
                Ok: pass
                Err(_): pass
            io.file_close(wf)
        Err(_): pass
    got_ptr := 0
    match io.open_read(p):
        Ok(fh):
            match io.file_read_at_ptr(fh, 0, st, 40, 9):
                Ok(n): got_ptr = n
                Err(_): pass
            io.file_close(fh)
        Err(_): pass
    rb2 := buffer.copy_from_ptr(st, 40, got_ptr)
    c_staging_free(st)
    match io.remove(p):
        Ok(_): pass
        Err(_): pass

    println(f"f32={to_int(fs[0])},{to_int(fs[2])} u32={to_int(us[0])},{to_int(us[1])} vec={to_int(vs[0].x)},{to_int(vs[0].y)} ptr={n1},{n2},{n3},{to_str(rb)} io={got_ptr},{to_str(rb2)}")
TY

for compiler in tychoc tychoc1; do
    ./$compiler "$tmp/main.ty" --shim "$tmp/shim.c" -o "$tmp/$compiler" >/dev/null
    got=$("$tmp/$compiler")
    want="f32=3,8 u32=11,12 vec=4,6 ptr=12,8,4,GPU! io=9,STREAM_GP"
    [ "$got" = "$want" ] || { echo "extern-inout-slice: $compiler got '$got' want '$want'"; exit 1; }
done
echo "extern-inout-slice: ok (inout [T], core:buffer ptr transfer, io.file_read_at_ptr)"
