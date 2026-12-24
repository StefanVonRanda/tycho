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
 * Strings are malloc'ed (the prototype does not carry Arena ownership); the
 * emitted IR calls only the helpers declared in compiler/llvm/llvm.ty.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <locale.h>

typedef struct {
    void *data;
    long long len;
    long long cap;
} TyArr;

static void ty_ll_oom(void) {
    fprintf(stderr, "tycho: out of memory\n");
    exit(1);
}

void *ty_ll_alloc(long long n) {
    if (n < 1) n = 1;
    void *p = calloc(1, (size_t)n);
    if (!p) ty_ll_oom();
    return p;
}

static char *ty_ll_str_alloc(long long n) {
    if (n < 0) {
        fprintf(stderr, "tycho: string length %lld out of range\n", n);
        exit(1);
    }
    char *base = (char *)malloc((size_t)(8 + n + 1));
    if (!base) ty_ll_oom();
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

char *ty_ll_str_concat(const char *a, const char *b) {
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    char *r = ty_ll_str_alloc(la + lb);
    if (la > 0) memcpy(r, a, (size_t)la);
    if (lb > 0) memcpy(r + la, b, (size_t)lb);
    return r;
}

/* C boundary: ingest a bare NUL-terminated char* (NULL stays NULL and reads
 * as the empty string everywhere, so err=null can still see the NULL). */
char *ty_ll_str_from_c(const char *p) {
    if (!p) return NULL;
    return ty_ll_str_new(p, (long long)strlen(p));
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
    out->data = cap > 0 ? malloc((size_t)cap * (size_t)esz) : NULL;
    if (cap > 0 && !out->data) ty_ll_oom();
}

void ty_ll_arr_push(TyArr *a, const void *elem, long long esz) {
    if (esz < 1) esz = 1;
    if (a->len >= a->cap) {
        long long nc = a->cap ? a->cap * 2 : 4;
        void *nd = realloc(a->data, (size_t)nc * (size_t)esz);
        if (!nd) ty_ll_oom();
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
    out->data = n > 0 ? malloc((size_t)n * (size_t)esz) : NULL;
    if (n > 0 && !out->data) ty_ll_oom();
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
    out->data = n > 0 ? malloc((size_t)n * (size_t)esz) : NULL;
    if (n > 0 && !out->data) ty_ll_oom();
    if (n > 0 && src->data)
        memcpy(out->data, src->data, (size_t)n * (size_t)esz);
}

/* SoA field-buffer helpers: fresh malloc'd storage, copied bytes, and no
 * free (the prototype's malloc-without-free ownership model, like arr_clone). */
void *ty_ll_buf_copy(const void *src, long long bytes) {
    if (bytes <= 0) return NULL;
    void *p = malloc((size_t)bytes);
    if (!p) ty_ll_oom();
    if (src) memcpy(p, src, (size_t)bytes);
    return p;
}

void *ty_ll_buf_grow(const void *old, long long len, long long nc,
                     long long esz) {
    if (nc < 1) nc = 1;
    if (esz < 1) esz = 1;
    void *p = malloc((size_t)nc * (size_t)esz);
    if (!p) ty_ll_oom();
    if (len > 0 && old) memcpy(p, old, (size_t)len * (size_t)esz);
    return p;
}

void *ty_ll_buf_slice(const void *src, long long lo, long long n,
                      long long esz) {
    if (n <= 0 || esz < 1) return NULL;
    void *p = malloc((size_t)n * (size_t)esz);
    if (!p) ty_ll_oom();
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
 * equality/cloning. A NULL data pointer is the empty/zero map. */
typedef struct {
    void *keys;
    void *vals;
    long long len;
    long long cap;
} TyMapData;

void *ty_ll_map_new(long long cap, long long ksz, long long vsz) {
    if (cap < 0) cap = 0;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)calloc(1, sizeof(TyMapData));
    if (!m) ty_ll_oom();
    if (cap > 0) {
        m->keys = malloc((size_t)cap * (size_t)ksz);
        m->vals = malloc((size_t)cap * (size_t)vsz);
        if (!m->keys || !m->vals) ty_ll_oom();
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

void ty_ll_map_ensure(void *p, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (m->len < m->cap) return;
    long long nc = m->cap ? m->cap * 2 : 4;
    void *nk = realloc(m->keys, (size_t)nc * (size_t)ksz);
    if (!nk) ty_ll_oom();
    void *nv = realloc(m->vals, (size_t)nc * (size_t)vsz);
    if (!nv) ty_ll_oom();
    m->keys = nk;
    m->vals = nv;
    m->cap = nc;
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
