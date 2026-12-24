#!/bin/sh
# TYCHO_GPU_SIM=1 substitution coverage for core:gfxgpu: window and offscreen
# open/close, frames, scene frames, render_mesh, validation and null-handle
# fail-closed paths run with no display, SDL video/audio driver, or GPU device.
# The default path is controlled only through safe inputs that reject before
# touching SDL. The fixture itself is built in temp; no files land in the repo.
set -eu
cd "$(dirname "$0")/.."
TYCHO=${TYCHO:-$(pwd)}
[ -x "$TYCHO/tychoc" ] || { echo "FAIL gfxgpu_sim: no compiler at $TYCHO/tychoc" >&2; exit 1; }
PREFIX="${SHADER_PREFIX:-$PWD/build/shadercross}"
case "$PREFIX" in /*) ;; *) PREFIX="$PWD/$PREFIX" ;; esac
if [ -d "$PREFIX/lib64/pkgconfig" ] || [ -d "$PREFIX/lib/pkgconfig" ]; then
    PKG_CONFIG_PATH="$PREFIX/lib64/pkgconfig:$PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    export PKG_CONFIG_PATH
fi
if ! pkg-config --exists sdl3 2>/dev/null || ! pkg-config --exists sdl3-shadercross 2>/dev/null; then
    echo "skip gfxgpu_sim (no sdl3/sdl3-shadercross)"
    exit 0
fi
TMPBASE=${TMPDIR:-/tmp}
mkdir -p "$TMPBASE"
G=$(mktemp -d "$TMPBASE/tycho-gfxgpu-sim.XXXXXX")
trap 'rm -rf "$G"' EXIT INT TERM
export TYCHO_CORELIB="$PWD/corelib"
mkdir -p "$G/cwd"

cat > "$G/helper.c" <<'C'
#include <stdint.h>
#include <stdlib.h>

void *sim_fake_window(void) { return malloc(1); }
void sim_free_window(void *w) { free(w); }
void *sim_null_window(void) { return NULL; }
void *gfx_native_window(void *handle) { (void)handle; return NULL; }

int64_t sim_null_close(void) {
    extern int64_t gfxgpu_close(void *);
    return gfxgpu_close(NULL);
}
int64_t sim_null_close_offscreen(void) {
    extern int64_t gfxgpu_close_offscreen(void *);
    return gfxgpu_close_offscreen(NULL);
}
int64_t sim_null_frame(void) {
    extern int64_t gfxgpu_frame(void *, double);
    return gfxgpu_frame(NULL, 0.0);
}
int64_t sim_null_frame_scene(void) {
    extern int64_t gfxgpu_frame_scene(void *, const double *, int64_t,
                                      const double *, int64_t,
                                      const unsigned char *, int64_t,
                                      int64_t, int64_t);
    return gfxgpu_frame_scene(NULL, NULL, 0, NULL, 0, NULL, 0, 1, 1);
}
int64_t sim_render_ok(void *g, const double *verts, int64_t nfloats,
                      const double *mvp, int64_t nmvp) {
    extern void gfxgpu_render_mesh(void *, const double *, int64_t,
                                   const double *, int64_t,
                                   unsigned char **, int64_t *);
    unsigned char *p = (unsigned char *)(uintptr_t)1;
    int64_t n = -1;
    gfxgpu_render_mesh(g, verts, nfloats, mvp, nmvp, &p, &n);
    if (p != NULL || n != 0) return -1;
    gfxgpu_render_mesh(g, verts, nfloats, mvp, nmvp, NULL, NULL);
    return 0;
}
int64_t sim_null_render(void) {
    extern void gfxgpu_render_mesh(void *, const double *, int64_t,
                                   const double *, int64_t,
                                   unsigned char **, int64_t *);
    unsigned char *p = (unsigned char *)(uintptr_t)1;
    int64_t n = -1;
    gfxgpu_render_mesh(NULL, NULL, 0, NULL, 0, &p, &n);
    return (p == NULL && n == 0) ? 0 : -1;
}
int64_t sim_offscreen_close(void) {
    extern void *gfxgpu_open_offscreen(int64_t, int64_t);
    extern int64_t gfxgpu_close_offscreen(void *);
    void *g = gfxgpu_open_offscreen(4, 4);
    if (!g) return -1;
    int64_t rc = gfxgpu_close_offscreen(g);
    return rc == 0 ? 0 : -2;
}
C

cat > "$G/main.ty" <<'TY'
package main

import "core:gfxgpu"

handle Win:
    free: sim_free_window

extern fn sim_free_window(w: Win)
extern fn gfxgpu_open(w: Win) -> gfxgpu.Gpu
extern fn gfxgpu_open_offscreen(w: int, h: int) -> gfxgpu.Gpu
extern fn gfxgpu_frame(g: gfxgpu.Gpu, angle: float) -> int
extern fn gfxgpu_frame_scene(g: gfxgpu.Gpu, verts: [float], mvp: [float],
                             overlay: bytes, w: int, h: int) -> int

extern fn sim_fake_window() -> Win
extern fn sim_null_window() -> Win
extern fn sim_null_close() -> int
extern fn sim_null_close_offscreen() -> int
extern fn sim_null_frame() -> int
extern fn sim_null_frame_scene() -> int
extern fn sim_render_ok(g: gfxgpu.Gpu, verts: [float], mvp: [float]) -> int
extern fn sim_null_render() -> int
extern fn sim_offscreen_close() -> int

fn main():
    a := args()
    for i := 1; i < len(a); i += 1:
        if a[i] == "--default":
            w0 := sim_null_window()
            g0 := gfxgpu_open(w0)
            println("default_open_null=" + str(is_null(g0)))
            w1 := sim_fake_window()
            g1 := gfxgpu_open(w1)
            println("default_fake_open_null=" + str(is_null(g1)))
            o0 := gfxgpu_open_offscreen(0, 64)
            println("default_off_bad=" + str(is_null(o0)))
            println("default_frame=" + str(sim_null_frame()))
            println("default_scene=" + str(sim_null_frame_scene()))
            println("default_close=" + str(sim_null_close()))
            println("default_close_off=" + str(sim_null_close_offscreen()))
            println("default_render=" + str(sim_null_render()))
            println("gfxgpu-default-ok")
            return

    verts := [0.0, 0.0, 0.0, 1.0, 0.0, 0.0]
    bad_verts := [0.0, 0.0]
    mvp := [1.0, 0.0, 0.0, 0.0,
            0.0, 1.0, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
            0.0, 0.0, 0.0, 1.0]
    overlay := to_bytes("0123456789abcdef")

    w0 := sim_null_window()
    g0 := gfxgpu_open(w0)
    println("open_null=" + str(is_null(g0)))
    o0 := gfxgpu_open_offscreen(0, 64)
    println("off_bad0=" + str(is_null(o0)))
    o1 := gfxgpu_open_offscreen(-1, 64)
    println("off_badneg=" + str(is_null(o1)))
    o2 := gfxgpu_open_offscreen(16385, 64)
    println("off_badbig=" + str(is_null(o2)))

    off := gfxgpu_open_offscreen(64, 64)
    println("off_open=" + str(not is_null(off)))
    println("off_frame=" + str(gfxgpu_frame(off, 0.25)))
    println("off_scene=" + str(gfxgpu_frame_scene(off, verts, mvp, overlay, 2, 2)))
    println("off_render=" + str(sim_render_ok(off, verts, mvp)))
    close(off)
    println("off_closed=true")

    off2 := gfxgpu_open_offscreen(8, 8)
    println("off2_open=" + str(not is_null(off2)))
    println("off2_render=" + str(sim_render_ok(off2, verts, mvp)))
    close(off2)
    println("off2_closed=true")

    wf := sim_fake_window()
    win := gfxgpu_open(wf)
    println("win_open=" + str(not is_null(win)))
    println("win_frame0=" + str(gfxgpu_frame(win, 0.0)))
    println("win_frame1=" + str(gfxgpu_frame(win, 0.5)))
    println("win_scene=" + str(gfxgpu_frame_scene(win, verts, mvp, overlay, 2, 2)))
    println("win_scene_badverts=" + str(gfxgpu_frame_scene(win, bad_verts, mvp, overlay, 2, 2)))
    println("win_scene_badw=" + str(gfxgpu_frame_scene(win, verts, mvp, overlay, 0, 2)))
    println("win_scene_badh=" + str(gfxgpu_frame_scene(win, verts, mvp, overlay, 2, -1)))
    println("win_scene_badbig=" + str(gfxgpu_frame_scene(win, verts, mvp, overlay, 16385, 2)))
    println("win_scene_empty=" + str(gfxgpu_frame_scene(win, verts, mvp, to_bytes(""), 2, 2)))
    println("win_render=" + str(sim_render_ok(win, verts, mvp)))
    close(win)
    println("win_closed=true")

    println("null_frame=" + str(sim_null_frame()))
    println("null_scene=" + str(sim_null_frame_scene()))
    println("null_close=" + str(sim_null_close()))
    println("null_close_off=" + str(sim_null_close_offscreen()))
    println("null_render=" + str(sim_null_render()))
    println("offscreen_close_alias=" + str(sim_offscreen_close()))
    println("gfxgpu-sim-ok")
TY

"$TYCHO/tychoc" "$G/main.ty" --shim "$G/helper.c" -o "$G/gpu_sim" > "$G/build.log" 2>&1 \
    || { cat "$G/build.log" >&2; echo "FAIL gfxgpu_sim: compile fixture" >&2; exit 1; }

LIBPATH=""
for f in $(pkg-config --libs-only-L sdl3 sdl3-shadercross 2>/dev/null); do
    case "$f" in
        -L*) d=${f#-L}; LIBPATH="${LIBPATH:+$LIBPATH:}$d" ;;
    esac
done
for d in "$PREFIX/lib64" "$PREFIX/lib"; do
    [ -d "$d" ] && LIBPATH="${LIBPATH:+$LIBPATH:}$d"
done
LIBPATH="${LIBPATH:+$LIBPATH:}/usr/local/lib64:/usr/local/lib"

cat > "$G/expected" <<'EXP'
open_null=true
off_bad0=true
off_badneg=true
off_badbig=true
off_open=true
off_frame=-1
off_scene=-1
off_render=0
off_closed=true
off2_open=true
off2_render=0
off2_closed=true
win_open=true
win_frame0=0
win_frame1=0
win_scene=0
win_scene_badverts=-1
win_scene_badw=-1
win_scene_badh=-1
win_scene_badbig=-1
win_scene_empty=0
win_render=0
win_closed=true
null_frame=-1
null_scene=-1
null_close=0
null_close_off=0
null_render=0
offscreen_close_alias=0
gfxgpu-sim-ok
EXP

for n in 1 2 3; do
    ( cd "$G/cwd" && env -i TYCHO_GPU_SIM=1 LD_LIBRARY_PATH="$LIBPATH" "$G/gpu_sim" > "$G/sim$n.out" 2> "$G/sim$n.err" ) \
        || { cat "$G/sim$n.err" >&2; echo "FAIL gfxgpu_sim: sim run $n exited nonzero" >&2; exit 1; }
    [ ! -s "$G/sim$n.err" ] || { cat "$G/sim$n.err" >&2; echo "FAIL gfxgpu_sim: sim run $n wrote stderr" >&2; exit 1; }
    cmp -s "$G/expected" "$G/sim$n.out" \
        || { diff -u "$G/expected" "$G/sim$n.out" | head -80 >&2; echo "FAIL gfxgpu_sim: sim run $n output != golden" >&2; exit 1; }
done
cmp -s "$G/sim1.out" "$G/sim3.out" || { echo "FAIL gfxgpu_sim: sim runs differ" >&2; exit 1; }
[ -z "$(ls -A "$G/cwd")" ] || { echo "FAIL gfxgpu_sim: sim run left files in cwd: $(ls -A "$G/cwd")" >&2; exit 1; }

for mode in unset zero; do
    if [ "$mode" = unset ]; then
        ( cd "$G/cwd" && env -i LD_LIBRARY_PATH="$LIBPATH" "$G/gpu_sim" --default > "$G/def.out" 2> "$G/def.err" ) \
            || { cat "$G/def.err" >&2; echo "FAIL gfxgpu_sim: default ($mode) exited nonzero" >&2; exit 1; }
    else
        ( cd "$G/cwd" && env -i TYCHO_GPU_SIM=0 LD_LIBRARY_PATH="$LIBPATH" "$G/gpu_sim" --default > "$G/def.out" 2> "$G/def.err" ) \
            || { cat "$G/def.err" >&2; echo "FAIL gfxgpu_sim: default ($mode) exited nonzero" >&2; exit 1; }
    fi
    [ ! -s "$G/def.err" ] || { cat "$G/def.err" >&2; echo "FAIL gfxgpu_sim: default ($mode) wrote stderr" >&2; exit 1; }
    want='default_open_null=true
default_fake_open_null=true
default_off_bad=true
default_frame=-1
default_scene=-1
default_close=0
default_close_off=0
default_render=0
gfxgpu-default-ok'
    [ "$(cat "$G/def.out")" = "$want" ] \
        || { diff -u "$G/expected" "$G/def.out" | head -40 >&2; echo "FAIL gfxgpu_sim: default ($mode) control output moved" >&2; exit 1; }
done
[ -z "$(ls -A "$G/cwd")" ] || { echo "FAIL gfxgpu_sim: default run left files in cwd" >&2; exit 1; }

echo "ok   gfxgpu_sim: window/offscreen sim 3x deterministic, default control, no display"
