/*
 * Minimal C runtime linked beside programs emitted by the LLVM prototype
 * backend (`tychoc --backend=llvm`). It is deliberately small: the C backend
 * still owns the complete runtime in runtime/tycho_rt.c. Types and layouts
 * match that runtime where they cross the IR boundary:
 *
 *   int, char, i64, u64   long long / unsigned long long  (8 bytes)
 *   bool                  int 0/1                         (4 bytes)
 *   u8..u64, i8..i64      the matching C width
 *   float / f32           double / float
 *   string, bytes         char * with an 8-byte length header at s - 8
 *   [T], [N]T             struct { void *data; long long len, cap; }
 *
 * All prototype storage bumps through never-freed zero-page blocks (the
 * prototype does not carry Arena ownership); the emitted IR calls only the
 * helpers declared in compiler/llvm/llvm.ty.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <locale.h>
#if defined(__linux__)
#include <sys/mman.h>
#endif

typedef struct {
    void *data;
    long long len;
    long long cap;
} TyArr;

static void ty_ll_oom(void) {
    fprintf(stderr, "tycho: out of memory\n");
    exit(1);
}

/* Prototype storage is never freed, so allocations bump through large
 * zero-filled blocks instead of going to malloc one value at a time. */
static char *ty_bump_cur;
static char *ty_bump_end;

static void *ty_bump(size_t n) {
    size_t a = (n + 15u) & ~(size_t)15u;
    if (a < n) ty_ll_oom();
    if (!ty_bump_cur || (size_t)(ty_bump_end - ty_bump_cur) < a) {
        size_t bs = a > (size_t)(8u << 20) ? a : (size_t)(8u << 20);
        char *blk = NULL;
#if defined(__linux__)
        const size_t hp = (size_t)2u << 20;
        bs = (bs + hp - 1u) & ~(hp - 1u);
        void *mp = mmap(NULL, bs, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mp != MAP_FAILED) {
#ifdef MADV_HUGEPAGE
            madvise(mp, bs, MADV_HUGEPAGE);
#endif
            blk = (char *)mp;
        }
#endif
        if (!blk) {
            blk = (char *)malloc(bs);
            if (!blk) ty_ll_oom();
        }
        ty_bump_cur = blk;
        ty_bump_end = blk + bs;
    }
    void *p = ty_bump_cur;
    ty_bump_cur += a;
    return p;
}

void *ty_ll_alloc(long long n) {
    if (n < 1) n = 1;
    void *p = ty_bump((size_t)n);
    memset(p, 0, (size_t)n);
    return p;
}

static char *ty_ll_str_alloc(long long n) {
    if (n < 0) {
        fprintf(stderr, "tycho: string length %lld out of range\n", n);
        exit(1);
    }
    char *base = (char *)ty_bump((size_t)(8 + n + 1));
    *(long long *)base = n;
    char *data = base + 8;
    data[n] = '\0';
    return data;
}

static char *ty_ll_str_new(const char *b, long long n) {
    char *r = ty_ll_str_alloc(n);
    if (n > 0 && b) memcpy(r, b, (size_t)n);
    return r;
}

long long ty_ll_str_len(const char *s) {
    if (!s) return 0;
    long long n = ((const long long *)s)[-1];
    return n < 0 ? ~n : n;
}

/* FFI `inout bytes`: a literal has a negative (~n) length header and lives in
 * read-only storage, so the callee gets a writable copy; an arena block is
 * already writable and keeps its identity so aliases observe the write. */
char *ty_ll_bytes_mutable(const char *v) {
    if (!v) return NULL;
    long long raw = ((const long long *)v)[-1];
    if (raw >= 0) return (char *)v;
    long long n = ~raw;
    char *r = ty_ll_str_alloc(n);
    if (n > 0) memcpy(r, v, (size_t)n);
    return r;
}

static void ty_ll_ffi_die(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    exit(1);
}

void ty_ll_bytes_commit(char **slot, long long *lenp, char *orig, long long origlen) {
    long long n = *lenp;
    char *p = *slot;
    if (n < 0) ty_ll_ffi_die("extern inout bytes: callee set a negative length");
    if (!orig) {
        if (n != 0)
            ty_ll_ffi_die("extern inout bytes: callee returned a non-empty buffer for an empty input");
        return;
    }
    if (p == orig) {
        if (n > origlen)
            ty_ll_ffi_die("extern inout bytes: callee grew the buffer in place");
        if (n != origlen) ((long long *)orig)[-1] = n;
        return;
    }
    if (!p || (uintptr_t)p < (uintptr_t)orig ||
            (uintptr_t)p + (uintptr_t)n > (uintptr_t)orig + (uintptr_t)origlen)
        ty_ll_ffi_die("extern inout bytes: callee returned a pointer outside the caller's buffer");
    char *r = ty_ll_str_alloc(n);
    if (n > 0) memcpy(r, p, (size_t)n);
    *slot = r;
}

char *ty_ll_str_concat(const char *a, const char *b) {
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    char *r = ty_ll_str_alloc(la + lb);
    if (la > 0) memcpy(r, a, (size_t)la);
    if (lb > 0) memcpy(r + la, b, (size_t)lb);
    return r;
}

/* Concatenation chains (`a + b + c + ...`, up to six parts) are flattened by
 * the backend into one call so intermediate strings are never allocated or
 * copied. */
static char *ty_ll_str_catv(const char **p, long long n) {
    long long total = 0;
    for (long long i = 0; i < n; i++) total += ty_ll_str_len(p[i]);
    char *r = ty_ll_str_alloc(total);
    long long off = 0;
    for (long long i = 0; i < n; i++) {
        long long l = ty_ll_str_len(p[i]);
        if (l > 0) memcpy(r + off, p[i], (size_t)l);
        off += l;
    }
    return r;
}

char *ty_ll_str_concat3(const char *a, const char *b, const char *c) {
    const char *p[3] = { a, b, c };
    return ty_ll_str_catv(p, 3);
}

char *ty_ll_str_concat4(const char *a, const char *b, const char *c, const char *d) {
    const char *p[4] = { a, b, c, d };
    return ty_ll_str_catv(p, 4);
}

char *ty_ll_str_concat5(const char *a, const char *b, const char *c, const char *d,
                        const char *e) {
    const char *p[5] = { a, b, c, d, e };
    return ty_ll_str_catv(p, 5);
}

char *ty_ll_str_concat6(const char *a, const char *b, const char *c, const char *d,
                        const char *e, const char *f) {
    const char *p[6] = { a, b, c, d, e, f };
    return ty_ll_str_catv(p, 6);
}

/* C boundary: ingest a bare NUL-terminated char* (NULL stays NULL and reads
 * as the empty string everywhere, so err=null can still see the NULL). */
char *ty_ll_str_from_c(const char *p) {
    if (!p) return NULL;
    return ty_ll_str_new(p, (long long)strlen(p));
}

char *ty_ll_bytes_from_c(unsigned char *p, long long n) {
    if (n < 0) n = 0;
    long long m = p ? n : 0;
    char *r = ty_ll_str_alloc(m);
    if (p) {
        if (n > 0) memcpy(r, p, (size_t)n);
        free(p);
    }
    return r;
}

void *ty_ll_arr_take(void *p, long long *lenp, long long esz) {
    long long n = *lenp;
    if (!p || n < 0) n = 0;
    if (esz < 1) esz = 1;
    void *r = NULL;
    if (n > 0) {
        r = ty_bump((size_t)n * (size_t)esz);
        memcpy(r, p, (size_t)n * (size_t)esz);
    }
    if (p) free(p);
    *lenp = n;
    return r;
}

/* C boundary: a Tycho string is NUL-terminated; NULL becomes the empty C
 * string so a callee never sees a NULL where C returned "". */
const char *ty_ll_str_cstr(const char *p) {
    return p ? p : "";
}

char *ty_ll_str_concat_char(const char *a, long long c) {
    long long la = ty_ll_str_len(a);
    char *r = ty_ll_str_alloc(la + 1);
    if (la > 0) memcpy(r, a, (size_t)la);
    r[la] = (char)(unsigned char)c;
    return r;
}

char *ty_ll_str_slice(const char *s, long long has_start, long long start,
                      long long has_end, long long end) {
    long long n = ty_ll_str_len(s);
    if (!s) s = "";
    if (!has_start) start = 0;
    if (!has_end) end = n;
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (end < start) end = start;
    return ty_ll_str_new(s + start, end - start);
}

int ty_ll_str_eq(const char *a, const char *b) {
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    if (la != lb) return 0;
    if (la == 0 || a == b) return 1;
    return memcmp(a, b, (size_t)la) == 0;
}

int ty_ll_str_cmp(const char *a, const char *b) {
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    long long n = la < lb ? la : lb;
    if (n > 0) {
        int c = memcmp(a, b, (size_t)n);
        if (c != 0) return c < 0 ? -1 : 1;
    }
    return la < lb ? -1 : (la > lb ? 1 : 0);
}

static void ty_ll_at(const char *file, long long line) {
    if (file) fprintf(stderr, "  at %s:%lld\n", file, line);
}

void ty_ll_str_oob(long long i, long long n, const char *file, long long line) {
    if (i >= 0 && i < n) return;
    fprintf(stderr, "tycho: string index %lld out of bounds (len %lld)\n", i, n);
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_arr_oob(long long i, long long n, const char *file, long long line) {
    if (i >= 0 && i < n) return;
    fprintf(stderr, "tycho: index %lld out of bounds (len %lld)\n", i, n);
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_vec_oob(long long i, long long n) {
    if (i >= 0 && i < n) return;
    fprintf(stderr, "tycho: index %lld out of bounds (len %lld)\n", i, n);
    exit(1);
}

void ty_ll_die(const char *msg, const char *file, long long line) {
    fprintf(stderr, "%s\n", msg ? msg : "");
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_print_s(const char *s) {
    if (!s) return;
    fwrite(s, 1, (size_t)ty_ll_str_len(s), stdout);
}

void ty_ll_eprint_s(const char *s) {
    if (!s) return;
    fwrite(s, 1, (size_t)ty_ll_str_len(s), stderr);
}

void ty_ll_putchar(long long c) { fputc((int)(unsigned char)c, stdout); }
void ty_ll_eputchar(long long c) { fputc((int)(unsigned char)c, stderr); }

char *ty_ll_int_to_str(long long n) {
    char tmp[24];
    int i = (int)sizeof tmp;
    unsigned long long u = n < 0 ? -(unsigned long long)n : (unsigned long long)n;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    if (n < 0) tmp[--i] = '-';
    int m = (int)sizeof tmp - i;
    char *r = ty_ll_str_alloc(m);
    memcpy(r, tmp + i, (size_t)m);
    return r;
}

char *ty_ll_uint_to_str(long long un) {
    unsigned long long u = (unsigned long long)un;
    char tmp[24];
    int i = (int)sizeof tmp;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    int m = (int)sizeof tmp - i;
    char *r = ty_ll_str_alloc(m);
    memcpy(r, tmp + i, (size_t)m);
    return r;
}

char *ty_ll_bool_to_str(long long b) {
    return ty_ll_str_new(b ? "true" : "false", b ? 4 : 5);
}

char *ty_ll_char_to_str(long long c, const char *file, long long line) {
    if (c < 0 || c > 255) {
        fprintf(stderr, "tycho: chr(%lld) out of byte range 0..255\n", c);
        ty_ll_at(file, line);
        exit(1);
    }
    char one = (char)(unsigned char)c;
    return ty_ll_str_new(&one, 1);
}

char *ty_ll_chr(long long c, const char *file, long long line) {
    return ty_ll_char_to_str(c, file, line);
}

static int ty_ll_fmt_shortest(char *b, size_t bs, double x) {
    if (x != x) return snprintf(b, bs, "nan");
    int m = 0;
    for (int p = 15; p <= 17; p++) {
        m = snprintf(b, bs, "%.*g", p, x);
        if (p == 17 || strtod(b, NULL) == x) break;
    }
    return m;
}

char *ty_ll_float_to_str(double x) {
    char tmp[64];
    int m = ty_ll_fmt_shortest(tmp, sizeof tmp, x);
    int floaty = 0;
    for (int i = 0; i < m; i++) {
        char c = tmp[i];
        if (c == '.' || c == 'e' || c == 'E' || c == 'n' || c == 'N' ||
                c == 'i' || c == 'I') { floaty = 1; break; }
    }
    if (!floaty && m + 2 < (int)sizeof tmp) {
        tmp[m++] = '.'; tmp[m++] = '0'; tmp[m] = '\0';
    }
    return ty_ll_str_new(tmp, m);
}

long long ty_ll_idiv(long long a, long long b, const char *file, long long line) {
    if (b == 0) {
        fprintf(stderr, "tycho: division by zero\n");
        ty_ll_at(file, line);
        exit(1);
    }
    if (a == (-9223372036854775807LL - 1) && b == -1) {
        fprintf(stderr, "tycho: division overflow\n");
        ty_ll_at(file, line);
        exit(1);
    }
    return a / b;
}

long long ty_ll_imod(long long a, long long b, const char *file, long long line) {
    if (b == 0) {
        fprintf(stderr, "tycho: modulo by zero\n");
        ty_ll_at(file, line);
        exit(1);
    }
    if (a == (-9223372036854775807LL - 1) && b == -1) return 0;
    return a % b;
}

long long ty_ll_udiv(long long a, long long b, const char *file, long long line) {
    if (b == 0) {
        fprintf(stderr, "tycho: division by zero\n");
        ty_ll_at(file, line);
        exit(1);
    }
    return (long long)((unsigned long long)a / (unsigned long long)b);
}

long long ty_ll_umod(long long a, long long b, const char *file, long long line) {
    if (b == 0) {
        fprintf(stderr, "tycho: modulo by zero\n");
        ty_ll_at(file, line);
        exit(1);
    }
    return (long long)((unsigned long long)a % (unsigned long long)b);
}

long long ty_ll_shl(long long x, long long n, long long w,
                    const char *file, long long line) {
    if (n < 0) {
        fprintf(stderr, "tycho: negative shift count\n");
        ty_ll_at(file, line);
        exit(1);
    }
    if (n >= w) return 0;
    return (long long)((unsigned long long)x << n);
}

long long ty_ll_shr(long long x, long long n, long long w, long long sgn,
                    const char *file, long long line) {
    if (n < 0) {
        fprintf(stderr, "tycho: negative shift count\n");
        ty_ll_at(file, line);
        exit(1);
    }
    if (n >= w) return 0;
    if (sgn) return x >> n;
    return (long long)((unsigned long long)x >> n);
}

long long ty_ll_f2i(double x, const char *file, long long line) {
    if (!(x >= -9223372036854775808.0 && x < 9223372036854775808.0)) {
        fprintf(stderr, "tycho: float-to-int conversion out of range\n");
        ty_ll_at(file, line);
        exit(1);
    }
    return (long long)x;
}

long long ty_ll_f2u64(double x) {
    if (!isfinite(x)) return 0;
    x = fmod(trunc(x), 18446744073709551616.0);
    int neg = x < 0;
    if (neg) x = -x;
    unsigned long long u = x < 9223372036854775808.0
        ? (unsigned long long)x
        : (unsigned long long)(x - 9223372036854775808.0) + 0x8000000000000000ULL;
    u = neg ? (unsigned long long)0 - u : u;
    return (long long)u;
}

double ty_ll_fmod(double a, double b) { return fmod(a, b); }

void ty_ll_arr_new(TyArr *out, long long cap, long long esz) {
    if (cap < 0) cap = 0;
    if (esz < 1) esz = 1;
    out->len = 0;
    out->cap = cap;
    out->data = cap > 0 ? ty_bump((size_t)cap * (size_t)esz) : NULL;
}

void ty_ll_arr_push(TyArr *a, const void *elem, long long esz) {
    if (esz < 1) esz = 1;
    if (a->len >= a->cap) {
        long long nc = a->cap ? a->cap * 2 : 4;
        void *nd = ty_bump((size_t)nc * (size_t)esz);
        if (a->len > 0 && a->data)
            memcpy(nd, a->data, (size_t)a->len * (size_t)esz);
        a->data = nd;
        a->cap = nc;
    }
    memcpy((char *)a->data + a->len * esz, elem, (size_t)esz);
    a->len += 1;
}

void ty_ll_bnd_push(TyArr *a, const void *elem, long long esz, long long capn,
                    const char *file, long long line) {
    if (a->len >= capn) {
        fprintf(stderr, "tycho: push to a full bounded[%lld]\n", capn);
        ty_ll_at(file, line);
        exit(1);
    }
    ty_ll_arr_push(a, elem, esz);
}

/* xs[a:b] on an array: a fresh buffer, trapping outside 0..len like C. */
void ty_ll_arr_slice(TyArr *out, const TyArr *src, long long has_start,
                     long long start, long long has_end, long long end,
                     long long esz, const char *file, long long line) {
    long long lo = has_start ? start : 0;
    long long hi = has_end ? end : src->len;
    if (lo < 0 || hi > src->len || lo > hi) {
        fprintf(stderr, "tycho: slice [%lld:%lld] out of bounds (len %lld)\n",
                lo, hi, src->len);
        ty_ll_at(file, line);
        exit(1);
    }
    long long n = hi - lo;
    if (esz < 1) esz = 1;
    out->len = n;
    out->cap = n;
    out->data = n > 0 ? ty_bump((size_t)n * (size_t)esz) : NULL;
    if (n > 0 && src->data)
        memcpy(out->data, (const char *)src->data + lo * esz, (size_t)n * (size_t)esz);
}

void ty_ll_arr_pop(TyArr *a, void *out, long long esz,
                   const char *file, long long line) {
    if (a->len == 0) {
        fprintf(stderr, "tycho: pop from an empty array\n");
        ty_ll_at(file, line);
        exit(1);
    }
    a->len -= 1;
    if (esz < 1) esz = 1;
    memcpy(out, (char *)a->data + a->len * esz, (size_t)esz);
}

void ty_ll_arr_clone(TyArr *out, const TyArr *src, long long esz) {
    if (esz < 1) esz = 1;
    long long n = src->len > 0 ? src->len : 0;
    out->len = n;
    out->cap = n;
    out->data = n > 0 ? ty_bump((size_t)n * (size_t)esz) : NULL;
    if (n > 0 && src->data)
        memcpy(out->data, src->data, (size_t)n * (size_t)esz);
}

/* SoA field-buffer helpers: fresh bump storage, copied bytes, and no
 * free (the prototype's malloc-without-free ownership model, like arr_clone). */
void *ty_ll_buf_copy(const void *src, long long bytes) {
    if (bytes <= 0) return NULL;
    void *p = ty_bump((size_t)bytes);
    if (src) memcpy(p, src, (size_t)bytes);
    return p;
}

void *ty_ll_buf_grow(const void *old, long long len, long long nc,
                     long long esz) {
    if (nc < 1) nc = 1;
    if (esz < 1) esz = 1;
    void *p = ty_bump((size_t)nc * (size_t)esz);
    if (len > 0 && old) memcpy(p, old, (size_t)len * (size_t)esz);
    return p;
}

void *ty_ll_buf_slice(const void *src, long long lo, long long n,
                      long long esz) {
    if (n <= 0 || esz < 1) return NULL;
    void *p = ty_bump((size_t)n * (size_t)esz);
    if (src) memcpy(p, (const char *)src + lo * esz, (size_t)n * (size_t)esz);
    return p;
}

void ty_ll_soa_slice_bounds(long long len, long long lo, long long hi,
                            const char *file, long long line) {
    if (lo < 0 || hi > len || lo > hi) {
        fprintf(stderr, "tycho: slice [%lld:%lld] out of bounds (len %lld)\n",
                lo, hi, len);
        ty_ll_at(file, line);
        exit(1);
    }
}

/* Map storage: a generic insertion-ordered entry array. Keys and values are
 * raw element bytes at their own strides; the generated per-map helpers supply
 * equality/cloning. A NULL data pointer is the empty/zero map.
 *
 * Integer-keyed maps additionally keep an open-addressed side index (entry
 * number + 1 in `idx`, -1 tombstone, 0 empty) so lookups do not scan the
 * insertion-ordered entry array; the entry array itself stays authoritative
 * for order, deletion shifts and re-insertion at the tail. */
typedef struct {
    void *keys;
    void *vals;
    long long len;
    long long cap;
    long long *idx;
    long long icap;
    long long itomb;
} TyMapData;

void *ty_ll_map_new(long long cap, long long ksz, long long vsz) {
    if (cap < 0) cap = 0;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)ty_bump(sizeof(TyMapData));
    memset(m, 0, sizeof(TyMapData));
    if (cap > 0) {
        m->keys = ty_bump((size_t)cap * (size_t)ksz);
        m->vals = ty_bump((size_t)cap * (size_t)vsz);
        m->cap = cap;
    }
    return m;
}

long long ty_ll_map_len(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    return m->len;
}

void ty_ll_map_set_len(void *p, long long n) {
    if (!p) return;
    ((TyMapData *)p)->len = n;
}

static void ty_ll_map_grow(TyMapData *m, long long ksz, long long vsz) {
    long long nc = m->cap ? m->cap * 2 : 4;
    void *nk = ty_bump((size_t)nc * (size_t)ksz);
    void *nv = ty_bump((size_t)nc * (size_t)vsz);
    if (m->len > 0) {
        memcpy(nk, m->keys, (size_t)m->len * (size_t)ksz);
        memcpy(nv, m->vals, (size_t)m->len * (size_t)vsz);
    }
    m->keys = nk;
    m->vals = nv;
    m->cap = nc;
}

void ty_ll_map_ensure(void *p, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (m->len < m->cap) return;
    ty_ll_map_grow(m, ksz, vsz);
}

/* Odd-multiplier hash: a permutation modulo 2^64, so distinct keys never
 * collide before the table mask like C's integer map hash. */
static inline __attribute__((always_inline)) unsigned long long ty_ll_hash_i(long long k) {
    return (unsigned long long)k * 0x9e3779b97f4a7c15ULL;
}

static void ty_ll_map_irehash(TyMapData *m, long long want) {
    long long nc = 16;
    long long need = want * 2;
    while (nc < need) nc *= 2;
    long long *ni = (long long *)calloc((size_t)nc, sizeof(long long));
    if (!ni) ty_ll_oom();
    long long *ok = (long long *)m->keys;
    for (long long i = 0; i < m->len; i++) {
        long long mask = nc - 1;
        long long h = (long long)(ty_ll_hash_i(ok[i]) & (unsigned long long)mask);
        while (ni[h] != 0) h = (h + 1) & mask;
        ni[h] = i + 1;
    }
    free(m->idx);
    m->idx = ni;
    m->icap = nc;
    m->itomb = 0;
}

static inline __attribute__((always_inline)) long long ty_ll_map_ifind(TyMapData *m, long long k) {
    if (!m || m->len <= 0) return -1;
    if (!m->idx || m->icap < m->len * 2 + 2) ty_ll_map_irehash(m, m->len + 1);
    long long mask = m->icap - 1;
    long long h = (long long)(ty_ll_hash_i(k) & (unsigned long long)mask);
    long long *ok = (long long *)m->keys;
    for (;;) {
        long long v = m->idx[h];
        if (v == 0) return -1;
        if (v > 0 && ok[v - 1] == k) return v - 1;
        h = (h + 1) & mask;
    }
}

static inline __attribute__((always_inline)) void ty_ll_map_iput_idx(TyMapData *m, long long i) {
    if ((m->len + m->itomb + 1) * 2 > m->icap)
        ty_ll_map_irehash(m, m->len + 1);
    long long mask = m->icap - 1;
    long long k = ((long long *)m->keys)[i];
    long long h = (long long)(ty_ll_hash_i(k) & (unsigned long long)mask);
    long long tomb = -1;
    for (;;) {
        long long v = m->idx[h];
        if (v == 0) break;
        if (v == -1 && tomb < 0) tomb = h;
        else if (v == i + 1) return;
        h = (h + 1) & mask;
    }
    if (tomb >= 0) {
        m->idx[tomb] = i + 1;
        m->itomb -= 1;
    } else {
        m->idx[h] = i + 1;
    }
}

__attribute__((always_inline)) long long ty_ll_map_find_i(void *p, long long k) {
    return ty_ll_map_ifind((TyMapData *)p, k);
}

/* Integer-keyed m[k] place: find or append a key at the tail with the zero
 * value bytes at `zero`, updating the side index and the `%tycho_map` length. */
void *ty_ll_map_slot_i(void *mvp, long long k, long long ksz, long long vsz,
                       const void *zero) {
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = *(TyMapData **)mvp;
    if (!m) {
        m = (TyMapData *)ty_ll_map_new(0, ksz, vsz);
        *(TyMapData **)mvp = m;
    }
    long long i = ty_ll_map_ifind(m, k);
    if (i >= 0) return (char *)m->vals + (size_t)i * (size_t)vsz;
    if (m->len >= m->cap) ty_ll_map_grow(m, ksz, vsz);
    i = m->len;
    memset((char *)m->keys + (size_t)i * (size_t)ksz, 0, (size_t)ksz);
    memcpy((char *)m->keys + (size_t)i * (size_t)ksz, &k,
           (size_t)ksz < 8 ? (size_t)ksz : 8);
    memcpy((char *)m->vals + (size_t)i * (size_t)vsz, zero, (size_t)vsz);
    m->len = i + 1;
    if (!m->idx || (m->len + m->itomb + 1) * 2 > m->icap)
        ty_ll_map_irehash(m, m->len);
    else
        ty_ll_map_iput_idx(m, i);
    int32_t l32 = (int32_t)m->len;
    *(int32_t *)((char *)mvp + 8) = l32;
    return (char *)m->vals + (size_t)i * (size_t)vsz;
}

void ty_ll_map_del_i(void *p, long long i, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (i < 0 || i >= m->len) return;
    long long tail = m->len - i - 1;
    if (tail > 0) {
        memmove((char *)m->keys + (size_t)i * (size_t)ksz,
                (char *)m->keys + (size_t)(i + 1) * (size_t)ksz,
                (size_t)tail * (size_t)ksz);
        memmove((char *)m->vals + (size_t)i * (size_t)vsz,
                (char *)m->vals + (size_t)(i + 1) * (size_t)vsz,
                (size_t)tail * (size_t)vsz);
    }
    m->len = m->len - 1;
    if (m->idx) {
        for (long long j = 0; j < m->icap; j++) {
            long long v = m->idx[j];
            if (v == i + 1) {
                m->idx[j] = -1;
                m->itomb += 1;
            } else if (v > i + 1) {
                m->idx[j] = v - 1;
            }
        }
    }
}

void *ty_ll_map_keyptr(void *p, long long i, long long ksz) {
    if (!p) return NULL;
    if (ksz < 1) ksz = 1;
    TyMapData *m = (TyMapData *)p;
    return (char *)m->keys + (size_t)i * (size_t)ksz;
}

void *ty_ll_map_valptr(void *p, long long i, long long vsz) {
    if (!p) return NULL;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    return (char *)m->vals + (size_t)i * (size_t)vsz;
}

void ty_ll_map_del_at(void *p, long long i, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (i < 0 || i >= m->len) return;
    long long tail = m->len - i - 1;
    if (tail > 0) {
        memmove((char *)m->keys + (size_t)i * (size_t)ksz,
                (char *)m->keys + (size_t)(i + 1) * (size_t)ksz,
                (size_t)tail * (size_t)ksz);
        memmove((char *)m->vals + (size_t)i * (size_t)vsz,
                (char *)m->vals + (size_t)(i + 1) * (size_t)vsz,
                (size_t)tail * (size_t)vsz);
    }
    m->len = m->len - 1;
}

void ty_ll_soa_pop_empty(void) {
    fprintf(stderr, "tycho: pop from an empty array\n");
    exit(1);
}

void ty_ll_fn_null_die(void) {
    fprintf(stderr, "tycho: call of a null function value\n");
    exit(1);
}
