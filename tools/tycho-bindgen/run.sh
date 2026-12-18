set -u
cd "$(dirname "$0")/../.." || exit 2          # repo root
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "no ./tychoc -- run 'make' first"; exit 2; }
export TYCHO_CORELIB="$PWD/corelib"
RECORD="${RECORD:-0}"
golden=tools/tycho-bindgen/expected.out
golden_applied=tools/tycho-bindgen/expected-applied.out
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
#include <stdint.h>
#include <dep.h>

struct Pair { int lo; long hi; unsigned char tag; };
struct Bad  { int *p; };
struct Kw   { int type; };
struct Fwd;
union U { int x; };
enum E { E_A };
enum Color { COLOR_RED, COLOR_GREEN = 5, COLOR_BLUE };
enum Small : unsigned char { SMALL_A = 1, SMALL_B = 200 };
enum Huge : __int128 { HUGE_A = 1 };
typedef enum Color color_t;
typedef color_t color2_t;
typedef long double ld_t;
typedef struct Box { int w; } Box;
typedef struct { int q; } Anon;
struct WitBox { int w; };
/* tycho: handle free=wit_win_close */
typedef struct WitBox *WitWin;
/* tycho: handle type=WitWin */
typedef void *ExtWin;
/* tycho: name=LitEvent */
typedef struct { int32_t kind; float x; } PlatEv;

long wit_pair_add(struct Pair *p, long d);
int wit_stat(struct Pair *out);
int wit_statc(const struct Pair *out);
int wit_box_area(const Box *b);
int wit_anon_area(const Anon *a);
int wit_kw(int type);
size_t wit_clen(const char *s);
size_t wit_sz(size_t v);
unsigned long long wit_big(unsigned long long v);
int wit_echo_int(int v);
double wit_scale(double d);
void *wit_null(void);
int wit_flags(_Bool b, unsigned short u, unsigned char c);
int wit_var(int n, ...);
long double wit_ld(void);
int wit_take_ld(ld_t v);
int wit_take_enum(enum E e);
int wit_take_color(color_t c);
int wit_take_color2(color2_t c);
int wit_take_small(enum Small s);
int wit_take_huge(enum Huge h);
int wit_fnptr(int (*cb)(int));
int (*wit_getcb(void))(int);
int wit_constp(int *const p);
int wit_ptr_read(int *p);
int *wit_buf(void);
int wit_sum4(int a[4]);
/* tycho: err=null */
const char *wit_maybe(int64_t ok);
int64_t wit_count(int64_t n);
int64_t wit_arr_sum(int64_t h, const int16_t *xs, int64_t n, int64_t tag);
int64_t wit_arr_i64(const int64_t *xs, int64_t n, int64_t bias);
int64_t wit_arr_u8(const uint8_t *bs, int64_t len);
int64_t wit_arr_n32(const int16_t *xs, int32_t n);
WitWin wit_win_open(int32_t w);
int32_t wit_win_close(WitWin w);
int32_t wit_win_width(WitWin w);
int32_t wit_win_closed(void);
PlatEv wit_ev(void);
int32_t wit_take_ev(PlatEv e);
/* tycho: ret=int */
int64_t wit_ret_int(void);
/* tycho: ret=int bytes=a,b */
int64_t wit_bytes_sum(const uint8_t *a, int64_t alen, const char *b, int64_t blen);
/* tycho: ret=[int] */
void wit_ret_ints(int64_t n, int64_t **out, int64_t *outlen);
/* tycho: bytes=src ret=bytes */
void wit_echo_bytes(const uint8_t *src, int64_t slen, uint8_t **out, int64_t *outlen);
/* tycho: inout=w,h */
void wit_dims(ExtWin win, int64_t *w, int64_t *h);
int64_t wit_boxes_sum(const Box *bs, int64_t n);
int64_t wit_strs_len(const char *const *ss, int64_t len);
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

# [2] -o writes the same bytes stdout would.
( cd "$T" && "$B" --lib fx -I inc -o "$T/o.ty" fx.h ) >"$T/o.stdout" 2>&1 || bad "-o exited $?"
cmp -s "$T/o.ty" "$T/a.ty" || bad "-o output != stdout"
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

# [4] --apply-adapters: the suggestion, applied. The comment is gone and the
# declaration is the one a caller can use without editing it.
( cd "$T" && "$B" --lib fx -I inc --apply-adapters fx.h ) >"$T/apply.ty" 2>&1 \
    || bad "--apply-adapters exited $?"
grep -q '^# suggest:' "$T/apply.ty" && bad "--apply-adapters kept the suggestion comment"
grep -qx 'extern "fx" fn wit_stat(out=Pair, err=neg) -> Result(Pair, i32)' "$T/apply.ty" \
    || bad "--apply-adapters did not apply out=Pair/err=neg"

# [4b] the boundary rules, as text: an int64_t PARAMETER is `int` and an
# int64_t RETURN is `i64`; a const pointer followed by a count named `n` is
# [i16]; the err=null annotation makes the string return an Option.
grep -qx 'extern "fx" fn wit_count(n: int) -> i64' "$T/a.ty" \
    || bad "int64_t did not cross as int (param) / i64 (return)"
grep -qxF 'extern "fx" fn wit_arr_sum(h: int, xs: [i16], tag: int) -> i64' "$T/a.ty" \
    || bad "the const-pointer/count pair did not fold into [i16]"
grep -qxF 'extern "fx" fn wit_arr_i64(xs: [int], bias: int) -> i64' "$T/a.ty" \
    || bad "const int64_t * + count did not cross as [int]"
grep -qxF 'extern "fx" fn wit_arr_u8(bs: [u8]) -> i64' "$T/a.ty" \
    || bad "const uint8_t * + len did not cross as [u8]"
grep -qxF 'extern "fx" fn wit_arr_n32(xs: ptr, n: i32) -> i64' "$T/a.ty" \
    || bad "a 32-bit count wrongly folded into a 64-bit Tycho slice"
grep -qx 'extern "fx" fn wit_maybe(ok: int) -> Option(string)' "$T/a.ty" \
    || bad "the err=null annotation did not produce Option(string)"

# [4b'] handles and POD structs by value: the annotation on a pointer typedef
# emits the handle block and names every use of the typedef; a struct returned
# or taken by value crosses under its Tycho name (`name=` renames it); ret=int
# keeps an int64_t return spelled `int` for the callers written against it.
grep -qx 'handle WitWin:' "$T/a.ty" || bad "the handle typedef emitted no handle"
grep -qx '    free: wit_win_close' "$T/a.ty" || bad "the handle block lost its free fn"
grep -qx 'extern "fx" fn wit_win_open(w: i32) -> WitWin' "$T/a.ty" \
    || bad "the handle typedef did not map a return to WitWin"
grep -qx 'extern "fx" fn wit_win_width(w: WitWin) -> i32' "$T/a.ty" \
    || bad "the handle typedef did not map a parameter to WitWin"
grep -qx 'struct LitEvent:' "$T/a.ty" || bad "the name= annotation did not rename the POD struct"
grep -qx 'extern "fx" fn wit_ev() -> LitEvent' "$T/a.ty" \
    || bad "a POD struct return did not cross by value"
grep -qx 'extern "fx" fn wit_take_ev(e: LitEvent) -> i32' "$T/a.ty" \
    || bad "a POD struct parameter did not cross by value"
grep -qx 'extern "fx" fn wit_ret_int() -> int' "$T/a.ty" \
    || bad "the ret=int annotation did not keep the return Tycho int"
grep -qx 'extern "fx" fn wit_bytes_sum(a: bytes, b: bytes) -> int' "$T/a.ty" \
    || bad "bytes= annotation did not fold (ptr, len) pairs into bytes"
grep -qx 'extern "fx" fn wit_ret_ints(n: int) -> \[int\]' "$T/a.ty" \
    || bad "ret=[int] annotation did not fold out-params into -> [int]"
grep -qx 'extern "fx" fn wit_echo_bytes(src: bytes) -> bytes' "$T/a.ty" \
    || bad "bytes= + ret=bytes did not produce (src: bytes) -> bytes"
grep -qx 'extern "fx" fn wit_dims(win: WitWin, w: inout int, h: inout int)' "$T/a.ty" \
    || bad "handle type= + inout= did not produce (win: WitWin, w: inout int, h: inout int)"
grep -qx 'extern "fx" fn wit_boxes_sum(bs: \[Box\]) -> i64' "$T/a.ty" \
    || bad "const Box * + n did not fold into [Box]"
grep -qx 'extern "fx" fn wit_strs_len(ss: \[string\]) -> i64' "$T/a.ty" \
    || bad "const char *const * + len did not fold into [string]"
grep -q 'handle ExtWin' "$T/a.ty" && bad "handle type= emitted a duplicate handle block"
grep -q 'PlatEv' "$T/a.ty" && bad "the C tag leaked instead of the annotated Tycho name"

# [4c] --no-lib: the plain `extern fn` the auto-attached <pkg>_shim.c needs,
# and --package: a generated file that is a package member, not a fragment.
( cd "$T" && "$B" --no-lib --package fx -I inc fx.h ) >"$T/plain.ty" 2>&1 \
    || bad "--no-lib/--package exited $?"
grep -qx 'extern fn wit_echo_int(v: i32) -> i32' "$T/plain.ty" \
    || bad "--no-lib did not emit the plain extern form"
grep -q 'extern "' "$T/plain.ty" && bad "--no-lib named a library"
[ "$(sed -n '1p' "$T/plain.ty")" = "package fx" ] || bad "--package did not lead with the package line"

# [4d] --ptr-fields: opt-in opaque `ptr` fields in generated C POD structs.
( cd "$T" && "$B" --lib fx --ptr-fields -I inc fx.h ) >"$T/ptrf.ty" 2>&1 \
    || bad "--ptr-fields exited $?"
grep -qx 'struct Bad:' "$T/ptrf.ty" || bad "--ptr-fields did not emit struct Bad"
grep -qx '    p: ptr' "$T/ptrf.ty" || bad "--ptr-fields did not map int *p to ptr"

if [ "$RECORD" = 1 ]; then
    [ "$fail" -eq 0 ] || { echo "FAIL: refusing to RECORD from a failed run"; exit 1; }
    cp "$T/a.ty" "$golden"
    cp "$T/apply.ty" "$golden_applied"
    echo "rec  tycho-bindgen"
fi
[ -f "$golden" ] || { echo "FAIL: no golden -- run RECORD=1 sh tools/tycho-bindgen/run.sh"; exit 1; }
if [ "$fail" -eq 0 ] && ! cmp -s "$T/a.ty" "$golden"; then
    bad "output != golden"; diff "$golden" "$T/a.ty" | sed 's/^/      /'
fi
[ -f "$golden_applied" ] || { echo "FAIL: no applied golden -- run RECORD=1 sh tools/tycho-bindgen/run.sh"; exit 1; }
if [ "$fail" -eq 0 ] && ! cmp -s "$T/apply.ty" "$golden_applied"; then
    bad "--apply-adapters output != applied golden"; diff "$golden_applied" "$T/apply.ty" | sed 's/^/      /'
fi

# [5] the CLI fails closed
( cd "$T" && "$B" fx.h ) >/dev/null 2>"$T/nolib.err"
[ $? -eq 2 ] || bad "missing --lib did not exit 2"
grep -q 'lib NAME is required' "$T/nolib.err" || bad "missing --lib did not say so"

# [6] end-to-end oracle: generated declarations + driver, linked against a C
# shim built from the SAME header. The printed values pin the ABI: a wrong
# width, a wrong struct layout, or a lost enum value changes them.
cat > "$T/shim.c" <<'SHIM'
#include <assert.h>
#include <stdlib.h>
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
int wit_statc(const struct Pair *out) { return out->lo + (int)out->tag; }
int wit_box_area(const Box *b) { return b->w * 2; }
int wit_anon_area(const Anon *a) { return a->q + 1; }
size_t wit_clen(const char *s) { return strlen(s); }
size_t wit_sz(size_t v) { return v; }
unsigned long long wit_big(unsigned long long v) { return v + 1; }
int wit_echo_int(int v) { return v; }
double wit_scale(double d) { return d * 2.0; }
void *wit_null(void) { return 0; }
int wit_flags(_Bool b, unsigned short u, unsigned char c) {
    return (b ? 100000 : 0) + (int)u + (int)c;
}

/* The enum arrives as its C integer type; the assert pins the value the Tycho
   constant carried across, so a shifted enumerator numbering fails loudly. */
int wit_take_enum(enum E e) { assert(e == E_A); return (int)e + 1; }
int wit_take_color(color_t c) { assert(c == COLOR_BLUE); return (int)c + 100; }
int wit_take_color2(color2_t c) { assert(c == COLOR_GREEN); return (int)c + 100; }
int wit_take_small(enum Small s) { assert(s == SMALL_B); return (int)s; }

/* A real object pointer, not a sentinel: wit_buf hands out this array, so a
   ptr that lost the address (or a wrong-width round trip) is visible. */
static int gbuf[4] = { 10, 20, 30, 45 };
int *wit_buf(void) { return gbuf; }
int wit_ptr_read(int *p) { assert(p == gbuf); return p[0]; }
int wit_sum4(int a[4]) { return a ? a[0] + a[1] + a[2] + a[3] : -1; }
int wit_fnptr(int (*cb)(int)) { assert(cb == 0); return 4242; }

/* int64_t params cross as Tycho int, an int64_t return as i64; a `const
   T *, int64_t n` pair folds into `[T]`, so C sees `(h, ptr, len, tag)`. */
int64_t wit_count(int64_t n) { return n + 1; }
const char *wit_maybe(int64_t ok) { return ok ? "yes" : 0; }
int64_t wit_arr_sum(int64_t h, const int16_t *xs, int64_t n, int64_t tag) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += xs[i];
    return s + h * 1000 + tag * 10000;
}
int64_t wit_arr_i64(const int64_t *xs, int64_t n, int64_t bias) {
    int64_t s = bias;
    for (int64_t i = 0; i < n; i++) s += xs[i];
    return s;
}
int64_t wit_arr_u8(const uint8_t *bs, int64_t len) {
    int64_t s = 0;
    for (int64_t i = 0; i < len; i++) s += bs[i];
    return s;
}
int64_t wit_arr_n32(const int16_t *xs, int32_t n) {
    return xs ? (int64_t)n : -(int64_t)n;
}

/* A handle is the C pointer the opener returned; the free fn runs at the
   owner's scope exit, which wit_win_closed observes from a later call. */
static int wit_closed;
WitWin wit_win_open(int32_t w) {
    WitWin b = (WitWin)calloc(1, sizeof *b);
    b->w = w;
    return b;
}
int32_t wit_win_close(WitWin w) { wit_closed += 1; free(w); return 0; }
int32_t wit_win_width(WitWin w) { return w->w; }
int32_t wit_win_closed(void) { return wit_closed; }

/* By value, both ways: the same ten-scalar-shape ABI the platform poll uses. */
PlatEv wit_ev(void) {
    PlatEv e = { 7, 2.5f };
    return e;
}
int32_t wit_take_ev(PlatEv e) { return e.kind + (int32_t)e.x; }
int64_t wit_ret_int(void) { return 4294967296LL; }
int64_t wit_bytes_sum(const uint8_t *a, int64_t alen, const char *b, int64_t blen) {
    int64_t s = 0;
    for (int64_t i = 0; i < alen; i++) s += a[i];
    for (int64_t i = 0; i < blen; i++) s += (unsigned char)b[i];
    return s;
}
void wit_ret_ints(int64_t n, int64_t **out, int64_t *outlen) {
    int64_t *p = (int64_t *)malloc((size_t)n * sizeof(int64_t));
    for (int64_t i = 0; i < n; i++) p[i] = (i + 1) * 10;
    *out = p;
    *outlen = n;
}
void wit_echo_bytes(const uint8_t *src, int64_t slen, uint8_t **out, int64_t *outlen) {
    uint8_t *p = (uint8_t *)malloc((size_t)slen);
    memcpy(p, src, (size_t)slen);
    *out = p;
    *outlen = slen;
}
void wit_dims(ExtWin win, int64_t *w, int64_t *h) {
    WitWin b = (WitWin)win;
    *w = b->w;
    *h = b->w * 2;
}
int64_t wit_boxes_sum(const Box *bs, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += bs[i].w;
    return s;
}
int64_t wit_strs_len(const char *const *ss, int64_t len) {
    int64_t s = 0;
    for (int64_t i = 0; i < len; i++) s += (int64_t)strlen(ss[i]);
    return s;
}
SHIM

mkdir -p "$T/prog" "$T/prog_apply"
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
    println("statc=" + str(wit_statc(&q)))
    b := Box(to_i32(21))
    println("box=" + str(wit_box_area(&b)))
    an := Anon(to_i32(41))
    println("anon=" + str(wit_anon_area(&an)))
    println("clen=" + str(wit_clen("hello, bindgen")))
    println("sz=" + str(wit_sz(to_u64(4294967297))))
    println("big=" + str(wit_big(to_u64(9007199254740993))))
    println("i32_high=" + str(wit_echo_int(to_i32(-2147483647 - 1))))
    println("scale=" + str(wit_scale(2.5)))
    println("null=" + str(is_null(wit_null())))
    println("flags=" + str(wit_flags(true, to_u16(65535), to_u8(255))))
    println("enuma=" + str(wit_take_enum(E_A)))
    println("color=" + str(wit_take_color(COLOR_BLUE)))
    println("color2=" + str(wit_take_color2(COLOR_GREEN)))
    println("small=" + str(wit_take_small(SMALL_B)))
    buf := wit_buf()
    println("ptr_read=" + str(wit_ptr_read(buf)))
    println("sum4=" + str(wit_sum4(buf)))
    println("sum4null=" + str(wit_sum4(null)))
    println("fnptr=" + str(wit_fnptr(null)))
    xs := []i16
    push(xs, to_i16(10))
    push(xs, to_i16(-20))
    push(xs, to_i16(30))
    println("arr=" + str(wit_arr_sum(7, xs, 11)))
    println("arri64=" + str(wit_arr_i64([100, 200, 300], 5)))
    bs := []u8
    push(bs, to_u8(1))
    push(bs, to_u8(200))
    println("arru8=" + str(wit_arr_u8(bs)))
    println("arrn32=" + str(wit_arr_n32(null, to_i32(4))))
    println("count=" + str(wit_count(4294967296)))
    match wit_maybe(1):
        Some(s): println("maybe=" + s)
        None: println("maybe=none")
    match wit_maybe(0):
        Some(s): println("maybe2=" + s)
        None: println("maybe2=none")
    println("winw=" + str(win_probe()))
    println("winclosed=" + str(wit_win_closed()))
    ev := wit_ev()
    println("ev=" + str(ev.kind) + "," + str(ev.x))
    println("takeev=" + str(wit_take_ev(ev)))
    println("retint=" + str(wit_ret_int()))
    println("bsum=" + str(wit_bytes_sum(to_bytes("AB"), to_bytes("a" + chr(0) + "b"))))
    ri := wit_ret_ints(3)
    println("retints=" + str(len(ri)) + ":" + str(ri[0]) + "," + str(ri[2]))
    eb := wit_echo_bytes(to_bytes("x" + chr(0) + "y"))
    println("echob=" + str(len(eb)) + ":" + str(eb[0]) + "," + str(eb[1]) + "," + str(eb[2]))
    println("boxes=" + str(wit_boxes_sum([Box(to_i32(3)), Box(to_i32(4))])))
    println("strslen=" + str(wit_strs_len(["ab", "cde"])))

fn win_probe() -> i32:
    h := wit_win_open(to_i32(42))
    dw := 0
    dh := 0
    wit_dims(h, &dw, &dh)
    println("dims=" + str(dw) + "x" + str(dh))
    return wit_win_width(h)
DRIVER
} > "$T/prog/main.ty"

{
    printf 'package main\n\n'
    cat "$T/apply.ty"
    cat <<'DRIVER'
fn main():
    match wit_stat():
        Ok(p): println("applied=" + str(p.lo) + "," + str(p.hi) + "," + str(p.tag))
        Err(e): println("applied_err=" + str(e))
DRIVER
} > "$T/prog_apply/main.ty"

cat > "$T/want.txt" <<'WANT'
pair_add=4294967314
stat_ret=0
stat=-2147483648,9007199254740993,200
statc=-2147483448
box=42
anon=42
clen=14
sz=4294967297
big=9007199254740994
i32_high=-2147483648
scale=5.0
null=true
flags=165790
enuma=1
color=106
color2=105
small=200
ptr_read=10
sum4=105
sum4null=-1
fnptr=4242
arr=117020
arri64=605
arru8=201
arrn32=-4
count=4294967297
maybe=yes
maybe2=none
dims=42x84
winw=42
winclosed=1
ev=7,2.5
takeev=9
retint=4294967296
bsum=326
retints=3:10,30
echob=3:120,0,121
boxes=7
strslen=5
WANT

cat > "$T/want_apply.txt" <<'WANT'
applied=-2147483648,9007199254740993,200
WANT

if ! cc -O2 -c "$T/shim.c" -I "$T" -I "$T/inc" -o "$T/shim.o" >"$T/cc.log" 2>&1; then
    bad "the C shim does not compile"; sed 's/^/      /' "$T/cc.log"
elif ! ar rcs "$T/libfx.a" "$T/shim.o" 2>>"$T/cc.log"; then
    bad "ar could not build libfx.a"; sed 's/^/      /' "$T/cc.log"
elif ! "$TYCHOC" "$T/prog/main.ty" -o "$T/prog/run" -L "$T" >"$T/link.log" 2>&1; then
    bad "generated declarations + driver do not build"; sed 's/^/      /' "$T/link.log"
elif ! "$TYCHOC" "$T/prog_apply/main.ty" -o "$T/prog_apply/run" -L "$T" >"$T/link_apply.log" 2>&1; then
    bad "the applied-adapter declaration does not build"; sed 's/^/      /' "$T/link_apply.log"
else
    "$T/prog/run" >"$T/got.txt" 2>&1 || bad "the linked program exited $?"
    cmp -s "$T/got.txt" "$T/want.txt" || {
        bad "e2e values differ"; diff "$T/want.txt" "$T/got.txt" | sed 's/^/      /'
    }
    "$T/prog_apply/run" >"$T/got_apply.txt" 2>&1 || bad "the applied program exited $?"
    cmp -s "$T/got_apply.txt" "$T/want_apply.txt" || {
        bad "applied e2e values differ"; diff "$T/want_apply.txt" "$T/got_apply.txt" | sed 's/^/      /'
    }
fi

if [ "$fail" -eq 0 ]; then
    echo "tycho-bindgen: green (== golden twice; -o == stdout; suggestions exact; --apply-adapters decl builds and runs; --no-lib/--package exact; int64_t/array/err=null rules pinned; handle typedef + free, POD struct by value/return, name= and ret=int pinned; temp file cleaned; CLI exit 2 without --lib; generated decls + driver link against the C shim and print the pinned widths, enum values, handle free and pointer addresses)"
else
    echo "tycho-bindgen: FAIL"; exit 1
fi
