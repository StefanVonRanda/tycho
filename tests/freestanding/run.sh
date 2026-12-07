#!/bin/sh
# freestanding-check: a --freestanding --entry program is linked by the driver
# with -nostdlib, runs with no libc startup, and prints through the shim's raw
# write. Everything the link demands is provided by the heredoc shim below; the
# undefined set was read from the linker, not guessed. Linux-only (raw syscalls).
set -eu
cd "$(dirname "$0")/../.."

[ "$(uname -s)" = "Linux" ] || {
    echo "freestanding-check: SKIP (needs Linux raw syscalls; $(uname -s) found)"
    exit 0
}
[ -x ./tychoc1 ] || { echo "freestanding-check: FAILED (./tychoc1 is not built)"; exit 1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT INT TERM
TYCHOC=./tychoc1

fail() { echo "freestanding-check: FAILED: $1"; exit 1; }

cat >"$T/probe.ty" <<'TY'
fn main():
    s := "freestanding entry: ok"
    s = s + " args=" + str(len(args()))
    println(s)
TY

cat >"$T/shim.c" <<'C'
/* Freestanding shim: the whole libc surface this link demands, on raw Linux
 * x86-64 syscalls and a static bump allocator. _start calls tycho_probe and
 * exits by syscall; no libc startup runs. */
typedef unsigned long usize;

static long sy0(long n) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(n) : "rcx", "r11", "memory");
    return r;
}
static long sy1(long n, long a) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(n), "D"(a) : "rcx", "r11", "memory");
    return r;
}
static long sy2(long n, long a, long b) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(n), "D"(a), "S"(b) : "rcx", "r11", "memory");
    return r;
}
static long sy3(long n, long a, long b, long c) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(n), "D"(a), "S"(b), "d"(c) : "rcx", "r11", "memory");
    return r;
}

long write(int fd, const void *b, usize n) { return sy3(1, fd, (long)b, (long)n); }
long read(int fd, void *b, usize n) { return sy3(0, fd, (long)b, (long)n); }
long close(int fd) { return sy1(3, fd); }
long open(const char *p, int fl, int mode) { return sy3(2, (long)p, fl, mode); }

void _exit(int st) __attribute__((noreturn));
void _exit(int st) { sy1(60, st); __builtin_unreachable(); }
void exit(int st) { _exit(st); }

static unsigned char heap[1 << 20];
static usize heap_off;
void *malloc(usize n) {
    usize p = (heap_off + 15) & ~(usize)15;
    if (p + n > sizeof heap) return 0;
    heap_off = p + n;
    return heap + p;
}
void *calloc(usize n, usize sz) {
    usize t = n * sz, i;
    unsigned char *p = malloc(t);
    if (!p) return 0;
    for (i = 0; i < t; i += 1) p[i] = 0;
    return p;
}
void free(void *p) { (void)p; }

void *memcpy(void *d, const void *s, usize n) {
    unsigned char *a = d; const unsigned char *b = s; usize i;
    for (i = 0; i < n; i += 1) a[i] = b[i];
    return d;
}
void *memmove(void *d, const void *s, usize n) {
    unsigned char *a = d; const unsigned char *b = s; usize i;
    if (a < b) for (i = 0; i < n; i += 1) a[i] = b[i];
    else for (i = n; i > 0; i -= 1) a[i - 1] = b[i - 1];
    return d;
}
void *memset(void *d, int c, usize n) {
    unsigned char *a = d; usize i;
    for (i = 0; i < n; i += 1) a[i] = (unsigned char)c;
    return d;
}
usize strlen(const char *s) { usize n = 0; while (s[n]) n += 1; return n; }
int strcmp(const char *a, const char *b) {
    while (*a && *a == *b) { a += 1; b += 1; }
    return (unsigned char)*a - (unsigned char)*b;
}
void *memmem(const void *h, usize hn, const void *nd, usize nn) {
    const unsigned char *a = h, *b = nd; usize i;
    if (nn == 0) return (void *)h;
    for (i = 0; i + nn <= hn; i += 1) {
        usize j = 0;
        while (j < nn && a[i + j] == b[j]) j += 1;
        if (j == nn) return (void *)(a + i);
    }
    return 0;
}

struct ts9 { long sec; long nsec; };
int clock_gettime(int clk, struct ts9 *tp) { return (int)sy2(228, clk, (long)tp); }
long time(long *t) {
    struct ts9 ts;
    if (clock_gettime(0, &ts) != 0) return -1;
    if (t) *t = ts.sec;
    return ts.sec;
}
int getpid(void) { return (int)sy0(39); }

/* stdout/stderr carry the program's output; the hash seed reads /dev/urandom
 * through fopen/fread/fclose. The rest are diagnostics and stats paths that
 * the runtime's retained constructors reference but never run under _start. */
typedef struct F9 { long fd; } F9;
static F9 out9 = { 1 }, err9 = { 2 };
void *stdout = &out9;
void *stderr = &err9;

static void put9(int fd, const void *p, usize n) {
    const unsigned char *b = p;
    while (n > 0) {
        long w = write(fd, b, n);
        if (w <= 0) return;
        b += w; n -= (usize)w;
    }
}
int fputs(const char *s, void *f) { put9((int)((F9 *)f)->fd, s, strlen(s)); return 0; }
usize fwrite(const void *p, usize sz, usize n, void *f) {
    put9((int)((F9 *)f)->fd, p, sz * n);
    return n;
}
void *fopen(const char *path, const char *mode) {
    int fl = (mode[0] == 'w') ? 577 : 0;   /* O_WRONLY|O_CREAT|O_TRUNC, else O_RDONLY */
    F9 *f = malloc(sizeof *f);
    long fd = open(path, fl, 0666);
    if (!f || fd < 0) { free(f); return 0; }
    f->fd = fd;
    return f;
}
usize fread(void *p, usize sz, usize n, void *f) {
    usize want = sz * n, got = 0;
    unsigned char *b = p;
    while (got < want) {
        long r = read((int)((F9 *)f)->fd, b + got, want - got);
        if (r <= 0) break;
        got += (usize)r;
    }
    return got / (sz ? sz : 1);
}
int fclose(void *f) { long fd = ((F9 *)f)->fd; free(f); return (int)close(fd); }

int fprintf(void *f, const char *fmt, ...) { (void)f; (void)fmt; return 0; }
int snprintf(char *b, usize n, const char *fmt, ...) {
    (void)fmt;
    if (n > 0) b[0] = 0;
    return 0;
}
void qsort(void *b, usize n, usize sz, int (*cmp)(const void *, const void *)) {
    (void)b; (void)n; (void)sz; (void)cmp;
}
int atexit(void (*fn)(void)) { (void)fn; return 0; }

char *getenv(const char *n) { (void)n; return 0; }
int getrlimit(int r, void *l) { (void)r; (void)l; return -1; }
int sigemptyset(void *s) { (void)s; return 0; }
int sigaction(int s, const void *a, void *o) { (void)s; (void)a; (void)o; return 0; }
int sigaltstack(const void *s, void *o) { (void)s; (void)o; return 0; }
void (*signal(int s, void (*h)(int)))(int) { (void)s; return h; }
int raise(int s) { (void)s; return 0; }
int backtrace(void **b, int n) { (void)b; (void)n; return 0; }
void backtrace_symbols_fd(void *const *b, int n, int fd) { (void)b; (void)n; (void)fd; }

int pthread_mutex_lock(void *m) { (void)m; return 0; }
int pthread_mutex_unlock(void *m) { (void)m; return 0; }
unsigned long pthread_self(void) { return 0; }
int pthread_getattr_np(unsigned long t, void *a) { (void)t; (void)a; return -1; }
int pthread_attr_destroy(void *a) { (void)a; return 0; }
int pthread_attr_getstack(const void *a, void **b, usize *s) { (void)a; (void)b; (void)s; return -1; }

/* The runtime keeps __thread state (arena block pool, stats, trap site). A
 * -nostdlib link has no loader to build the static TLS block, so build it from
 * the executable's PT_TLS: copy the image, zero .tbss, point fs at the block end
 * and put the self-pointer at fs. */
typedef struct {
    unsigned char id[16];
    unsigned short type, machine;
    unsigned int version;
    unsigned long entry, phoff, shoff;
    unsigned int flags;
    unsigned short ehsize, phentsize, phnum, shentsize, shnum, shstrndx;
} Eh9;
typedef struct {
    unsigned int type, flags;
    unsigned long off, vaddr, paddr, filesz, memsz, align;
} Ph9;
extern const Eh9 __ehdr_start;

static unsigned char tls_area[65536] __attribute__((aligned(64)));

static void tls_init(void) {
    const unsigned char *ph = (const unsigned char *)&__ehdr_start + __ehdr_start.phoff;
    unsigned int i;
    for (i = 0; i < __ehdr_start.phnum; i += 1) {
        const Ph9 *p9 = (const Ph9 *)(ph + (unsigned long)i * __ehdr_start.phentsize);
        if (p9->type != 7) continue;   /* PT_TLS */
        if (p9->memsz + 16 > sizeof tls_area || p9->align > 64) _exit(127);
        memcpy(tls_area, (const void *)p9->vaddr, p9->filesz);
        memset(tls_area + p9->filesz, 0, p9->memsz - p9->filesz);
        {
            unsigned char *tp = tls_area + p9->memsz;
            *(void **)tp = tp;
            if (sy2(158, 0x1002, (long)tp) != 0) _exit(127);   /* arch_prctl(ARCH_SET_FS) */
        }
        return;
    }
    _exit(127);
}

extern int tycho_probe(void);
/* The kernel enters _start with rsp 16-byte aligned where the C ABI expects an
 * 8-byte return address above it; realign once, then run and exit by syscall. */
__attribute__((force_align_arg_pointer, noreturn)) void _start(void) {
    tls_init();
    _exit(tycho_probe());
}
C

# 1. The real freestanding link: -nostdlib, static, no host startup.
"$TYCHOC" "$T/probe.ty" --entry tycho_probe --freestanding --shim "$T/shim.c" -o "$T/probe" \
    >"$T/build.log" 2>&1 || { cat "$T/build.log"; fail "freestanding link did not build"; }

rc=0
out="$("$T/probe" 2>"$T/err")" || rc=$?
[ "$rc" -eq 0 ] || { cat "$T/err"; fail "freestanding binary exited $rc"; }
[ "$out" = "freestanding entry: ok args=0" ] || fail "stdout was '$out'"
if [ -s "$T/err" ]; then cat "$T/err"; fail "freestanding binary wrote stderr"; fi

if readelf -l "$T/probe" | grep -q 'INTERP'; then fail "binary has a dynamic interpreter"; fi
nm "$T/probe" | grep -q ' T _start$' || fail "no _start symbol"
if nm "$T/probe" | grep -qE ' T __libc_start_main$'; then fail "libc startup is linked in"; fi

# 2. nm evidence for the named entry: LTO internalises it in the stripped link,
# so build the same program with -fno-lto and inspect that binary.
TYCHO_CFLAGS="-fno-lto" "$TYCHOC" "$T/probe.ty" --entry tycho_probe --freestanding \
    --shim "$T/shim.c" -o "$T/probe_nl" >"$T/build_nl.log" 2>&1 \
    || { cat "$T/build_nl.log"; fail "-fno-lto lto-off build did not build"; }
"$T/probe_nl" >"$T/out_nl" 2>&1 || fail "-fno-lto freestanding binary failed"
[ "$(cat "$T/out_nl")" = "freestanding entry: ok args=0" ] || fail "-fno-lto stdout differed"
nm "$T/probe_nl" | grep -q ' T tycho_probe$' || fail "--entry symbol tycho_probe missing"
if nm "$T/probe_nl" | grep -qE ' T main$'; then fail "freestanding binary still defines main"; fi

# 3. --entry without --freestanding: a callable named entry, no main.
"$TYCHOC" "$T/probe.ty" --entry tycho_probe --emit-c -o "$T/hostent" >/dev/null \
    || fail "--entry --emit-c did not emit"
cc -O3 -fwrapv -ffp-contract=off -pthread -Icorelib -c "$T/hostent.c" -o "$T/hostent.o" \
    || fail "host cc could not compile the entry unit"
nm "$T/hostent.o" | grep -q ' T tycho_probe$' || fail "host unit lost tycho_probe"
if nm "$T/hostent.o" | grep -qE ' T main$'; then fail "host unit still defines main"; fi

# 4. The host-linked path is unchanged: a normal build still has main and runs.
"$TYCHOC" "$T/probe.ty" -o "$T/host" >"$T/build_host.log" 2>&1 \
    || { cat "$T/build_host.log"; fail "host-linked build regressed"; }
[ "$("$T/host")" = "freestanding entry: ok args=1" ] || fail "host-linked binary output changed"
nm "$T/host" | grep -q ' T main$' || fail "host-linked binary has no main"

# --freestanding must not drop the user's --link flags: a missing library has
# to reach cc and fail the link, not vanish.
if "$TYCHOC" "$T/probe.ty" --entry tycho_probe --freestanding --shim "$T/shim.c" \
    --link tycho_no_such_lib -o "$T/nolink" >"$T/link.out" 2>"$T/link.err"; then
    fail "--freestanding dropped --link"
fi
grep -q 'tycho_no_such_lib' "$T/link.err" \
    || { cat "$T/link.err"; fail "--link flag did not reach cc"; }

# 5. --entry validation and its stable message.
if "$TYCHOC" "$T/probe.ty" --entry 9bad -o "$T/bad" >"$T/bad.out" 2>"$T/bad.err"; then
    fail "--entry 9bad was accepted"
fi
grep -Fqx "tychoc: --entry: '9bad' is not a C identifier (want [A-Za-z_][A-Za-z0-9_]*)" \
    "$T/bad.err" || { cat "$T/bad.err"; fail "--entry 9bad message changed"; }

if "$TYCHOC" "$T/probe.ty" --entry >"$T/miss.out" 2>"$T/miss.err"; then
    fail "--entry with no name was accepted"
fi
grep -Fqx "tychoc: --entry: missing name (want a C identifier)" "$T/miss.err" \
    || { cat "$T/miss.err"; fail "--entry missing-name message changed"; }

# 6. --entry-section: the attribute is a placement request. The default linker
# script folds `.text.*` input sections into `.text`, so the proof is the
# OBJECT: its section list carries .text.boot and the symbol is filed there.
cat >"$T/pod.ty" <<'TY'
struct BootInfo:
    magic: u32
    argc: int

fn tycho_probe(info: BootInfo):
    println("magic=" + str(info.magic) + " argc=" + str(info.argc))

fn main():
    pass
TY

"$TYCHOC" "$T/pod.ty" --entry tycho_probe --entry-section .text.boot --emit-c \
    -o "$T/sec" >/dev/null 2>"$T/sec.err" \
    || { cat "$T/sec.err"; fail "--entry-section did not emit"; }
cc -O1 -fno-lto -ffunction-sections -fwrapv -ffp-contract=off -pthread -Icorelib \
    -c "$T/sec.c" -o "$T/sec.o" || fail "entry-section unit did not compile"
objdump -t "$T/sec.o" | grep -qE '\.text\.boot[[:space:]]+[0-9a-f]+ tycho_probe$' \
    || { objdump -t "$T/sec.o" | grep tycho_probe; fail "entry is not in .text.boot"; }
objdump -h "$T/sec.o" | grep -q '\.text\.boot' \
    || { objdump -h "$T/sec.o"; fail "no .text.boot section in the object"; }
# The same flag with no --entry places the default main, and is legal there too.
"$TYCHOC" "$T/pod.ty" --entry-section .text.boot --emit-c -o "$T/msec" >/dev/null \
    || fail "--entry-section without --entry did not emit"
cc -O1 -fno-lto -ffunction-sections -fwrapv -ffp-contract=off -pthread -Icorelib \
    -c "$T/msec.c" -o "$T/msec.o" || fail "main-section unit did not compile"
objdump -t "$T/msec.o" | grep -qE '\.text\.boot[[:space:]]+[0-9a-f]+ main$' \
    || fail "--entry-section did not place main"
objdump -h "$T/msec.o" | grep -q '\.text\.boot' \
    || fail "no .text.boot section for main"

# 7. A one-parameter entry carries its value BY VALUE: the shim's _start builds
# the struct and calls the entry, and the program prints the fields it received.
sed -e 's|^extern int tycho_probe(void);$|typedef struct { unsigned int magic; long long argc; } S_BootInfo;\nextern int tycho_probe(S_BootInfo);|' \
    -e 's|^    _exit(tycho_probe());$|    S_BootInfo bi;\n    bi.magic = 7u; bi.argc = 3;\n    _exit(tycho_probe(bi));|' \
    "$T/shim.c" >"$T/shim_pod.c"
TYCHO_CFLAGS="-fno-lto" "$TYCHOC" "$T/pod.ty" --entry tycho_probe --freestanding \
    --shim "$T/shim_pod.c" -o "$T/pod" >"$T/pod.log" 2>&1 \
    || { cat "$T/pod.log"; fail "POD entry did not build"; }
pod_out="$("$T/pod" 2>"$T/pod.err")" || { cat "$T/pod.err"; fail "POD entry failed"; }
[ "$pod_out" = "magic=7 argc=3" ] || fail "POD entry printed '$pod_out'"

# 8. An int parameter, and an int return mirrored as the C entry's status: the
# shim exits with what the entry returned, so 42 in must come back as 43 out.
cat >"$T/int.ty" <<'TY'
fn tycho_int_entry(n: int) -> int:
    println("int entry " + str(n))
    return n + 1

fn main():
    pass
TY
sed -e 's|^extern int tycho_probe(void);$|extern int tycho_int_entry(long long);|' \
    -e 's|^    _exit(tycho_probe());$|    _exit(tycho_int_entry(42));|' \
    "$T/shim.c" >"$T/shim_int.c"
TYCHO_CFLAGS="-fno-lto" "$TYCHOC" "$T/int.ty" --entry tycho_int_entry --freestanding \
    --shim "$T/shim_int.c" -o "$T/int" >"$T/int.log" 2>&1 \
    || { cat "$T/int.log"; fail "int entry did not build"; }
irc=0
int_out="$("$T/int" 2>"$T/int.err")" || irc=$?
[ "$irc" -eq 43 ] || { cat "$T/int.err"; fail "int entry exited $irc, not 43"; }
[ "$int_out" = "int entry 42" ] || fail "int entry printed '$int_out'"
nm "$T/int" | grep -q ' T tycho_int_entry$' || fail "int entry symbol missing"

# 9. Refusals, each with its exact message.
cat >"$T/refuse.ty" <<'TY'
fn tycho_ptr(s: string):
    println(s)

fn tycho_two(a: int, b: int):
    println(str(a + b))

fn main():
    pass
TY

if "$TYCHOC" "$T/refuse.ty" --entry tycho_ptr --emit-c >"$T/r1.out" 2>"$T/r1.err"; then
    fail "--entry accepted a pointer parameter"
fi
grep -Fqx "tychoc: --entry: 'tycho_ptr' parameter 's' has type 'string', which cannot cross the entry by value (only a scalar or a plain scalar-field struct does; a pointer is opaque in Tycho: it could be passed but never read)" \
    "$T/r1.err" || { cat "$T/r1.err"; fail "pointer-parameter message changed"; }

if "$TYCHOC" "$T/refuse.ty" --entry tycho_two --emit-c >"$T/r2.out" 2>"$T/r2.err"; then
    fail "--entry accepted a two-parameter function"
fi
grep -Fqx "tychoc: --entry: 'tycho_two' takes 2 parameters (an entry takes at most one)" \
    "$T/r2.err" || { cat "$T/r2.err"; fail "two-parameter message changed"; }

if "$TYCHOC" "$T/probe.ty" --entry-section '.text boot' -o "$T/r3" >"$T/r3.out" 2>"$T/r3.err"; then
    fail "--entry-section accepted an illegal name"
fi
grep -Fqx "tychoc: --entry-section: '.text boot' is not a section name (want [A-Za-z0-9._-]+)" \
    "$T/r3.err" || { cat "$T/r3.err"; fail "section-name message changed"; }

if "$TYCHOC" "$T/probe.ty" --entry-section >"$T/r4.out" 2>"$T/r4.err"; then
    fail "--entry-section with no name was accepted"
fi
grep -Fqx "tychoc: --entry-section: missing name (want a section name)" "$T/r4.err" \
    || { cat "$T/r4.err"; fail "--entry-section missing-name message changed"; }

echo "freestanding-check: ok (raw _start, no libc, entry/exit/output, section and argument entry verified)"
