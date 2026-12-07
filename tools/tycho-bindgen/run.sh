set -u
cd "$(dirname "$0")/../.." || exit 2          # repo root
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "no ./tychoc -- run 'make' first"; exit 2; }
export TYCHO_CORELIB="$PWD/corelib"
RECORD="${RECORD:-0}"
golden=tools/tycho-bindgen/expected.out
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "FAIL: $*"; fail=1; }

B="$T/bindgen"
if ! "$TYCHOC" tools/tycho-bindgen/main.ty -o "$B" >"$T/build.log" 2>&1; then
    echo "FAIL: tychoc compile"; sed 's/^/      /' "$T/build.log"
    echo "tycho-bindgen: FAIL"; exit 1
fi

# the fixture: one header, one included header that must NOT leak, and every
# supported/skipped construct the tool knows.
mkdir -p "$T/inc" "$T/tmpdir"
cat > "$T/inc/dep.h" <<'HDR'
struct Dep { int v; };
int dep_fn(int x);
HDR
cat > "$T/fx.h" <<'HDR'
#include <stddef.h>
#include <dep.h>

struct Pair { int lo; long hi; unsigned char tag; };
struct Bad  { int *p; };
struct Fwd;
union U { int x; };
enum E { E_A };

long wit_pair_add(struct Pair *p, long d);
int wit_stat(struct Pair *out);
int wit_statc(const struct Pair *out);
size_t wit_clen(const char *s);
size_t wit_sz(size_t v);
unsigned long long wit_big(unsigned long long v);
int wit_echo_int(int v);
double wit_scale(double d);
void *wit_null(void);
int wit_flags(_Bool b, unsigned short u, unsigned char c);
int wit_var(int n, ...);
long double wit_ld(void);
int wit_take_enum(enum E e);
int wit_fnptr(int (*cb)(int));
int wit_constp(int *const p);
HDR

# [1] stdout, twice: deterministic, and == the golden. Run from $T so the
# header comment carries the path exactly as given, never an absolute one.
( cd "$T" && TMPDIR="$T/tmpdir" "$B" --lib fx -I inc fx.h ) >"$T/a.ty" 2>"$T/a.err" \
    || bad "bindgen exited $?"
( cd "$T" && "$B" --lib fx -I inc fx.h ) >"$T/b.ty" 2>&1 || bad "bindgen (second run) exited $?"
[ -s "$T/a.err" ] && { bad "wrote to stderr on a good header"; sed 's/^/      /' "$T/a.err"; }
if [ "$fail" -eq 0 ] && ! cmp -s "$T/a.ty" "$T/b.ty"; then
    bad "not deterministic: two runs over one header differ"
fi
left=$(find "$T/tmpdir" -type f | wc -l)
[ "$left" -eq 0 ] || bad "left $left temp file(s) behind: $(find "$T/tmpdir" -type f)"

if [ "$RECORD" = 1 ]; then
    [ "$fail" -eq 0 ] || { echo "FAIL: refusing to RECORD from a failed run"; exit 1; }
    cp "$T/a.ty" "$golden"; echo "rec  tycho-bindgen"
fi
[ -f "$golden" ] || { echo "FAIL: no golden -- run RECORD=1 sh tools/tycho-bindgen/run.sh"; exit 1; }
if [ "$fail" -eq 0 ] && ! cmp -s "$T/a.ty" "$golden"; then
    bad "output != golden"; diff "$golden" "$T/a.ty" | sed 's/^/      /'
fi

# [2] -o writes the same bytes stdout would.
( cd "$T" && "$B" --lib fx -I inc -o "$T/o.ty" fx.h ) >"$T/o.stdout" 2>&1 || bad "-o exited $?"
cmp -s "$T/o.ty" "$golden" || bad "-o output != golden"
[ -s "$T/o.stdout" ] && bad "-o also wrote to stdout"

# [3] --adapters: the suggestions, exactly, and ONLY where the stat shape matches
( cd "$T" && "$B" --lib fx -I inc --adapters fx.h ) >"$T/adapters.ty" 2>&1 || bad "--adapters exited $?"
grep '^# suggest:' "$T/adapters.ty" >"$T/suggest.txt" || bad "--adapters emitted no suggestion"
cat > "$T/want_suggest.txt" <<'SUG'
# suggest: out=Pair, err=neg -> Result(Pair, i32)
SUG
cmp -s "$T/suggest.txt" "$T/want_suggest.txt" || {
    bad "--adapters suggestions differ"; diff "$T/want_suggest.txt" "$T/suggest.txt" | sed 's/^/      /'
}
# the non-adapter run must carry none
grep -q '^# suggest:' "$T/a.ty" && bad "a suggestion leaked into the plain run"

# [4] the CLI fails closed
( cd "$T" && "$B" fx.h ) >/dev/null 2>"$T/nolib.err"
[ $? -eq 2 ] || bad "missing --lib did not exit 2"
grep -q 'lib NAME is required' "$T/nolib.err" || bad "missing --lib did not say so"

# [5] end-to-end oracle: generated declarations + driver, linked against a C
# shim built from the SAME header. The printed values pin the ABI: a wrong
# width or a wrong struct layout changes them.
cat > "$T/shim.c" <<'SHIM'
#include <string.h>
#include "fx.h"

long wit_pair_add(struct Pair *p, long d) {
    return (long)p->lo + p->hi + (long)p->tag + d;
}
int wit_stat(struct Pair *out) {
    out->lo = -2147483647 - 1;
    out->hi = (long)9007199254740993ULL;
    out->tag = 200;
    return 0;
}
size_t wit_clen(const char *s) { return strlen(s); }
size_t wit_sz(size_t v) { return v; }
unsigned long long wit_big(unsigned long long v) { return v + 1; }
int wit_echo_int(int v) { return v; }
double wit_scale(double d) { return d * 2.0; }
void *wit_null(void) { return 0; }
int wit_flags(_Bool b, unsigned short u, unsigned char c) {
    return (b ? 100000 : 0) + (int)u + (int)c;
}
SHIM

mkdir -p "$T/prog"
{
    printf 'package main\n\n'
    cat "$T/a.ty"
    cat <<'DRIVER'
fn main():
    p := Pair(to_i32(5), to_i64(6), to_u8(7))
    println("pair_add=" + str(wit_pair_add(&p, to_i64(4294967296))))
    q := Pair(to_i32(0), to_i64(0), to_u8(0))
    println("stat_ret=" + str(wit_stat(&q)))
    println("stat=" + str(q.lo) + "," + str(q.hi) + "," + str(q.tag))
    println("clen=" + str(wit_clen("hello, bindgen")))
    println("sz=" + str(wit_sz(to_u64(4294967297))))
    println("big=" + str(wit_big(to_u64(9007199254740993))))
    println("i32_high=" + str(wit_echo_int(to_i32(-2147483647 - 1))))
    println("scale=" + str(wit_scale(2.5)))
    println("null=" + str(is_null(wit_null())))
    println("flags=" + str(wit_flags(true, to_u16(65535), to_u8(255))))
DRIVER
} > "$T/prog/main.ty"

cat > "$T/want.txt" <<'WANT'
pair_add=4294967314
stat_ret=0
stat=-2147483648,9007199254740993,200
clen=14
sz=4294967297
big=9007199254740994
i32_high=-2147483648
scale=5.0
null=true
flags=165790
WANT

if ! cc -O2 -c "$T/shim.c" -I "$T" -I "$T/inc" -o "$T/shim.o" >"$T/cc.log" 2>&1; then
    bad "the C shim does not compile"; sed 's/^/      /' "$T/cc.log"
elif ! ar rcs "$T/libfx.a" "$T/shim.o" 2>>"$T/cc.log"; then
    bad "ar could not build libfx.a"; sed 's/^/      /' "$T/cc.log"
elif ! "$TYCHOC" "$T/prog/main.ty" -o "$T/prog/run" -L "$T" >"$T/link.log" 2>&1; then
    bad "generated declarations + driver do not build"; sed 's/^/      /' "$T/link.log"
else
    "$T/prog/run" >"$T/got.txt" 2>&1 || bad "the linked program exited $?"
    cmp -s "$T/got.txt" "$T/want.txt" || {
        bad "e2e values differ"; diff "$T/want.txt" "$T/got.txt" | sed 's/^/      /'
    }
fi

if [ "$fail" -eq 0 ]; then
    echo "tycho-bindgen: green (== golden twice; -o == stdout; suggestions exact; temp file cleaned; CLI exit 2 without --lib; generated decls + driver link against the C shim and print the pinned widths)"
else
    echo "tycho-bindgen: FAIL"; exit 1
fi
