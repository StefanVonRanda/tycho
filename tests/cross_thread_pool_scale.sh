#!/bin/sh
# FRICTION 289: blocks allocated by a worker task and freed after join on the
# joining thread must not stay in that thread's pool forever. Repeated
# par_map/spawn cycles must keep pooled (held-but-free) memory bounded while
# preserving results and order.
set -eu
cd "$(dirname "$0")/.."
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM
unset TYCHO_BLOCK TYCHO_THREADS 2>/dev/null || true

cat > "$t/main.ty" <<'TY'
package main
import "core:thread"

struct Tile:
    id: int
    data: [u8]

fn make_tile(i: int) -> Tile:
    d := []u8
    reserve(d, 4096)
    for k := 0; k < 4096; k += 1:
        push(d, to_u8((i * 7 + k) & 255))
    return Tile(i, d)

fn spawn_bytes(i: int) -> [u8]:
    d := []u8
    reserve(d, 4096)
    for k := 0; k < 4096; k += 1:
        push(d, to_u8((i * 7 + k) & 255))
    return d

fn main():
    xs := []int
    for i := 0; i < 8; i += 1:
        push(xs, i)
    total := 0
    for r := 0; r < 100; r += 1:
        ys := thread.par_map(xs, 16, make_tile)
        for y in ys:
            total += y.id * 1000003 + to_int(y.data[0]) + to_int(y.data[4095])
    for r := 0; r < 100; r += 1:
        t := spawn spawn_bytes(r)
        got := wait(t)
        total += to_int(got[0]) + to_int(got[4095])
    println(str(total))
TY

pooled_bytes() {
    awk '/blocks held now, by arena \(/ {
        s=$0; sub(/^.*\(/, "", s); sub(/ pooled\).*$/, "", s);
        split(s, a, " "); v=a[1]+0; u=a[2]; m=1;
        if (u=="KiB") m=1024;
        else if (u=="MiB") m=1048576;
        else if (u=="GiB") m=1073741824;
        printf "%.0f\n", v*m;
    }' "$1"
}

for cc in tychoc tychoc1; do
    [ -x "./$cc" ] || { echo "cross-thread-pool-scale: no ./$cc -- run 'make' first" >&2; exit 2; }
    ./$cc "$t/main.ty" -o "$t/$cc" >/dev/null
    TYCHO_ARENA_STATS=1 "$t/$cc" >"$t/out" 2>"$t/err"
    got=$(cat "$t/out")
    [ "$got" = "2800096288" ] || {
        echo "cross-thread-pool-scale: $cc printed '$got', expected 2800096288" >&2
        exit 1
    }
    b=$(pooled_bytes "$t/err")
    [ -n "$b" ] || { echo "cross-thread-pool-scale: $cc report lacks pooled bytes" >&2; exit 1; }
    [ "$b" -le 4194304 ] || {
        echo "cross-thread-pool-scale: $cc held $b pooled bytes after 200 par_map/spawn cycles (> 4 MiB)" >&2
        exit 1
    }
done
echo "cross-thread-pool-scale: repeated par_map/spawn cycles keep pooled blocks bounded under both compilers"
