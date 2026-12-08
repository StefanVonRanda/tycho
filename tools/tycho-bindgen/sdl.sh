set -u
cd "$(dirname "$0")/../.." || exit 2          # repo root
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "no ./tychoc -- run 'make' first"; exit 2; }
export TYCHO_CORELIB="$PWD/corelib"
for f in /usr/include/SDL3/SDL_rect.h /usr/include/SDL3/SDL_timer.h /usr/include/SDL3/SDL_init.h; do
    [ -f "$f" ] || { echo "SKIP: bindgen-sdl needs $f"; exit 0; }
done

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "FAIL: $*"; fail=1; }

B="$T/bindgen"
if ! "$TYCHOC" tools/tycho-bindgen/main.ty -o "$B" >"$T/build.log" 2>&1; then
    echo "FAIL: tychoc compile"; sed 's/^/      /' "$T/build.log"
    echo "tycho-bindgen SDL3: FAIL"; exit 1
fi

"$B" --lib SDL3 /usr/include/SDL3/SDL_rect.h >"$T/rect.ty" 2>"$T/rect.err" \
    || bad "SDL_rect.h generation exited $?"
[ -s "$T/rect.err" ] && bad "SDL_rect.h wrote to stderr"
"$B" --lib SDL3 /usr/include/SDL3/SDL_timer.h >"$T/timer.ty" 2>"$T/timer.err" \
    || bad "SDL_timer.h generation exited $?"
[ -s "$T/timer.err" ] && bad "SDL_timer.h wrote to stderr"
"$B" --lib SDL3 /usr/include/SDL3/SDL_init.h >"$T/init.ty" 2>"$T/init.err" \
    || bad "SDL_init.h generation exited $?"
[ -s "$T/init.err" ] && bad "SDL_init.h wrote to stderr"

# The mapping is checked, not just the link: libc must not leak, the structs
# must be POD, and a const pointer must be callable as inout.
if grep -q 'strerror_r\|fwscanf\|wscanf' "$T/rect.ty" "$T/timer.ty"; then
    bad "a libc declaration leaked"
fi
for s in SDL_Point SDL_Rect SDL_FRect SDL_FPoint; do
    grep -qx "struct $s:" "$T/rect.ty" || bad "struct $s not emitted"
done
grep -qx 'extern "SDL3" fn SDL_HasRectIntersection(A: inout SDL_Rect, B: inout SDL_Rect) -> bool' "$T/rect.ty" \
    || bad "SDL_HasRectIntersection is not callable with inout SDL_Rect"
grep -qx 'extern "SDL3" fn SDL_RectEmpty(r: inout SDL_Rect) -> bool' "$T/rect.ty" \
    || bad "SDL_RectEmpty is not callable with inout SDL_Rect"
grep -qx 'extern "SDL3" fn SDL_GetTicks() -> u64' "$T/timer.ty" \
    || bad "SDL_GetTicks has the wrong shape"
grep -qx 'extern "SDL3" fn SDL_Init(flags: u32) -> bool' "$T/init.ty" \
    || bad "SDL_Init has the wrong shape"

# SDL_RectEmpty is a forced-inline header function, not an SDL3 export. Give
# the generated extern a real symbol that runs the header's own body.
cat > "$T/shim.c" <<'SHIM'
#include <stdbool.h>
#define SDL_RectEmpty tycho_sdl_rect_empty_inline
#include <SDL3/SDL_rect.h>
#undef SDL_RectEmpty
bool SDL_RectEmpty(const SDL_Rect *r) { return tycho_sdl_rect_empty_inline(r); }
SHIM

mkdir -p "$T/prog"
{
    printf 'package main\n\n'
    cat "$T/rect.ty" "$T/timer.ty" "$T/init.ty"
    cat <<'DRIVER'
fn main():
    println("inited=" + str(SDL_Init(to_u32(0))))
    a := SDL_Rect(to_i32(0), to_i32(0), to_i32(10), to_i32(10))
    b := SDL_Rect(to_i32(5), to_i32(5), to_i32(10), to_i32(10))
    c := SDL_Rect(to_i32(40), to_i32(40), to_i32(2), to_i32(2))
    println("hit=" + str(SDL_HasRectIntersection(&a, &b)))
    println("miss=" + str(SDL_HasRectIntersection(&a, &c)))
    println("empty=" + str(SDL_RectEmpty(&a)))
    SDL_Delay(to_u32(2))
    println("ticks=" + str(SDL_GetTicks()))
DRIVER
} > "$T/prog/main.ty"

if [ "$fail" -eq 0 ]; then
    if ! "$TYCHOC" "$T/prog/main.ty" --shim "$T/shim.c" --link SDL3 -o "$T/run" >"$T/link.log" 2>&1; then
        bad "generated declarations + driver do not link against SDL3"
        sed 's/^/      /' "$T/link.log"
    elif ! "$T/run" >"$T/got.txt" 2>&1; then
        bad "the linked SDL3 program exited $?"
        sed 's/^/      /' "$T/got.txt"
    else
        head -4 "$T/got.txt" >"$T/got4.txt"
        cat > "$T/want4.txt" <<'WANT'
inited=true
hit=true
miss=false
empty=false
WANT
        cmp -s "$T/got4.txt" "$T/want4.txt" || {
            bad "intersection/empty values differ"
            diff "$T/want4.txt" "$T/got.txt" | sed 's/^/      /'
        }
        t=$(sed -n 's/^ticks=//p' "$T/got.txt")
        awk -v t="$t" 'BEGIN { exit !(t ~ /^[0-9]+$/ && t + 0 > 0) }' \
            || bad "SDL_GetTicks returned '$t' (want > 0)"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "tycho-bindgen SDL3: green (rect structs and inout const params generated; overlap=true, disjoint=false, empty=false, ticks > 0; linked against libSDL3)"
else
    echo "tycho-bindgen SDL3: FAIL"; exit 1
fi
