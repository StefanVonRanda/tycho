/* FFI test fixture — a tiny C library linked via `extern "ffidemo"`.
 * Exercises every Stage-1 boundary shape: scalar in/out (int + float) and
 * string in/out, plus a NULL string return (must surface as "" in tycho). */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>   /* int64_t: the FFI boundary uses Tycho's int64, and C `int64_t` is 32-bit on Windows */
#include <string.h>   /* strlen: a `[string]` element is an ordinary NUL-terminated C string */

static char buf[256];

const char *ffi_echo(const char *s) {        /* string -> string */
    snprintf(buf, sizeof buf, "[%s]", s ? s : "(null)");
    return buf;
}

int64_t ffi_sum3(int64_t a, int64_t b, int64_t c) {       /* ints -> int */
    return a + b + c;
}

double ffi_scale(double x, int64_t k) {          /* float + int -> float */
    return x * (double)k;
}

const char *ffi_maybe(const char *s) {        /* NULL-return path: empty -> NULL */
    return (!s || !*s) ? 0 : s;
}

/* Stage 2: opaque handles (ptr = void*). */
static int slot;
void *ffi_open(int64_t id) {                     /* int -> ptr; NULL handle for id <= 0 */
    if (id <= 0) return 0;
    slot = (int)id;
    return &slot;
}
int64_t ffi_read(void *h) {                       /* ptr -> int; -1 for a NULL handle */
    return h ? *(int *)h : -1;
}

/* bytes: crosses as (ptr,len). ffi_bsum takes a bytes param (two C args);
 * ffi_brev RETURNS bytes via the out-param shim — it malloc's *out (the tycho
 * runtime copies it into an arena and frees it). Length-carried, so interior
 * 0x00 round-trips (a NUL-terminated string API could not do this). */
int64_t ffi_bsum(const unsigned char *p, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += p[i];
    return s;
}
void ffi_brev(const unsigned char *p, int64_t n, unsigned char **out, int64_t *outlen) {
    unsigned char *r = (unsigned char *)malloc(n > 0 ? (size_t)n : 1);
    for (int64_t i = 0; i < n; i++) r[i] = p[n - 1 - i];
    *out = r;
    *outlen = n;
}

/* typed handle (FFI R2): a refcounted "resource". ffi_res_open bumps a live
 * count and returns an opaque handle; the compiler frees it via ffi_res_close
 * (the handle's `free:`) at scope exit -- so res_live returns to 0 iff the
 * destructor ran exactly once. */
static int64_t g_res_live = 0;
void *ffi_res_open(int64_t id) { (void)id; g_res_live++; return (void *)1; }
int64_t ffi_res_close(void *h) { (void)h; g_res_live--; return 0; }
int64_t ffi_res_use(void *h) { return h ? 7 : -1; }
int64_t ffi_res_live(void) { return g_res_live; }

/* FFI R3a: nullable string return. A hit returns a string; a miss returns NULL,
 * which `extern ... -> Option(string)` surfaces as None (where `-> string` would
 * silently map the NULL to ""). */
const char *ffi_get(int64_t key) { return key > 0 ? "hit" : 0; }

/* FFI R4: out-parameter constructors (the sqlite3_open(path, &db) -> rc shape).
 * ffi_mk writes an opaque handle through a `ptr` out-param (read back with ffi_read)
 * and returns a status; ffi_dbl writes through a scalar `int` out-param. The compiler
 * passes &local for each `inout` arg, so no hand-written shim is needed. */
int64_t ffi_mk(int64_t id, void **out) { if (id <= 0) { *out = 0; return -1; } slot = (int)id; *out = &slot; return 0; }
void ffi_dbl(int64_t a, int64_t *out) { *out = a * 2; }

/* FFI R4a: a plain POD struct as an `inout` out-param. The fields use fixed-width
 * C types; Tycho's i32 fields emit C int, so the layouts match. */
typedef struct { int32_t x, y, w, h; } FRect;
int64_t ffi_rect_bump(FRect *r, int64_t dx, int64_t dy) {
    if (!r) return -1;
    r->x += (int32_t)dx;
    r->y += (int32_t)dy;
    return (int64_t)r->x + r->y + r->w + r->h;
}

/* FFI R4b: POD structs by value/return and a [POD] parameter. The C ABI is the
 * generated C struct's ABI; the shim's fields must match the Tycho layout. */
typedef struct { int32_t x, y; } FVec;
FVec ffi_vec_add(FVec a, FVec b) {
    FVec r = { a.x + b.x, a.y + b.y };
    return r;
}
int64_t ffi_vec_sum(FVec v) { return (int64_t)v.x + v.y; }
int64_t ffi_vec_arr_sum(const FVec *v, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += (int64_t)v[i].x + v[i].y;
    return s;
}

/* Sized return / to_ptr coverage. ffi_neg returns a negative C int and is
 * declared `-> i32`, so the emitted prototype matches exactly. ffi_ptrval echoes
 * a pointer's integer value, so to_ptr(-1) (a SQLITE_TRANSIENT-style sentinel)
 * round-trips. */
int  ffi_neg(void)        { return -7; }
int64_t ffi_ptrval(void *p)  { return (int64_t)p; }

/* arrays cross as (const T*, int64_t): ffi_isum sums an [int], ffi_favg averages a
 * [float]. Proves [int]/[float] params reach C as a flat (pointer, length) pair. */
int64_t   ffi_isum(const int64_t *xs, int64_t n)   { int64_t s = 0; for (int64_t i = 0; i < n; i++) s += xs[i]; return s; }
double ffi_favg(const double *xs, int64_t n) { if (n == 0) return 0.0; double s = 0; for (int64_t i = 0; i < n; i++) s += xs[i]; return s / (double)n; }

/* array RETURN via the out-param shim: ffi_iota returns [0..n) as an [int];
 * ffi_dscale takes a [float] and returns a scaled [float] (param AND return). The
 * shim malloc's *out; tycho_arr_*_from_c copies into the arena and frees it. */
void ffi_iota(int64_t n, int64_t **out, int64_t *outlen) {
    if (n < 0) n = 0;
    int64_t *p = (int64_t *)malloc(n ? (size_t)n * sizeof(int64_t) : 1);
    for (int64_t i = 0; i < n; i++) p[i] = i;
    *out = p; *outlen = n;
}
void ffi_dscale(const double *xs, int64_t n, double k, double **out, int64_t *outlen) {
    if (n < 0) n = 0;
    double *p = (double *)malloc(n ? (size_t)n * sizeof(double) : 1);
    for (int64_t i = 0; i < n; i++) p[i] = xs[i] * k;
    *out = p; *outlen = n;
}

/* `[string]` crosses as (const char *const *, int64_t) — BORROWED for the call, so
 * neither of these keeps `v` or any v[i] after returning. ffi_sfold mixes each
 * element's length AND its first byte, so a wrong element pointer, a wrong stride or
 * a wrong count all change the number; n == 0 must never dereference v (which is
 * NULL for an empty array). ffi_spick proves an element is a usable C string. */
int64_t ffi_sfold(const char *const *v, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += (int64_t)strlen(v[i]) * 10 + (unsigned char)v[i][0];
    return s;
}
const char *ffi_spick(const char *const *v, int64_t n, int64_t i) {
    return (i >= 0 && i < n) ? v[i] : "<oob>";
}

/* Interior NUL (docs/spec/14-ffi.md §24.1): a `string` crosses as a bare char*, so the
 * callee's strlen sees the prefix only, and a C buffer holding one comes back strlen-bounded. */
int64_t ffi_clen(const char *s) { return (int64_t)strlen(s); }
const char *ffi_nulstr(void) { static const char b[4] = {'h', 0, 'i', 0}; return b; }

/* `inout bytes` (§24.1): the callee gets the caller's slot plus its length and
 * must leave the slot inside the caller's buffer. ffi_bmut shrinks in place,
 * ffi_bshift answers a slice two bytes in, ffi_bempty leaves an empty value
 * alone. g_bflags records what the C side saw, for main.ty to assert. */
static int64_t g_bflags = 0;
void ffi_bmut(unsigned char **p, int64_t *n) {
    if (*p && *n >= 4) { (*p)[0] = 'X'; (*p)[1] = 'Y'; *n = 2; }
}
void ffi_bshift(unsigned char **p, int64_t *n) {
    if (!*p || *n < 2) return;
    g_bflags = (int64_t)((*p)[0] == 'a' && (*p)[1] == 'b');   /* prefix before the move point */
    *p += 2;
    *n -= 2;
}
void ffi_bempty(unsigned char **p, int64_t *n) {
    g_bflags = (int64_t)(*p == 0) | ((int64_t)(*n == 0) << 1);
}
void ffi_blet(unsigned char **p, int64_t *n) {
    if (*p && *n >= 2) { (*p)[0] = 'Z'; (*p)[1] = 'Z'; }
}
void ffi_btrap(unsigned char **p, int64_t *n) { (void)n; if (*p) *p -= 1; }
/* The other two reachable commit traps: a length that cannot describe any
 * buffer, and a grow the caller's allocation cannot hold. */
void ffi_bneg(unsigned char **p, int64_t *n) { (void)p; *n = -1; }
void ffi_bgrow(unsigned char **p, int64_t *n) { (void)p; *n += 1; }
int64_t ffi_bflags(void) { return g_bflags; }

/* FRICTION 213: arrays of sized scalars cross as (const T *, len), stored flat. */
double ffi_f32_arr_sum(const float *v, int64_t n) {
    double s = 0;
    for (int64_t i = 0; i < n; i++) s += v[i];
    return s;
}

int64_t ffi_u32_arr_last(const uint32_t *v, int64_t n) {
    return n > 0 ? (int64_t)v[n - 1] : -1;
}

int64_t ffi_u8_arr_sum(const uint8_t *v, int64_t n) {
    int64_t s = 0;
    for (int64_t i = 0; i < n; i++) s += v[i];
    return s;
}

/* `err=neg` (FFI R6): Result(T, E) does not cross. The raw C return is the Ok
 * payload T and a negative value is the Err, so the compiler synthesizes the
 * Result at the call site. ffi_neg_open returns the key when positive, -1
 * otherwise; ffi_neg_read pairs the adapter with `inout bytes` and answers the
 * byte count or -9. */
int64_t ffi_neg_open(int64_t key) { return key > 0 ? key : -1; }

int64_t ffi_neg_read(int64_t fd, unsigned char **p, int64_t *n) {
    if (fd < 0) return -9;
    if (*p && *n >= 2) { (*p)[0] = 'O'; (*p)[1] = 'K'; }
    return *n;
}

/* `out=T` (§24.1.2): the Ok payload is written through a hidden pointer that
 * sits at the parameter's DECLARED position, and the raw return carries only
 * the Err. ffi_stat's size is a function of the visible path argument, so a
 * mis-ordered or missing argument cannot fake a match. ffi_stat_first puts the
 * pointer FIRST (the position proof); ffi_stat_scalar is the scalar payload. */
struct FStat { int64_t size; int64_t mode; int64_t nlink; double ratio; };

int64_t ffi_stat(const char *path, struct FStat *out) {
    if (!path || path[0] != '/') return -2;
    out->size  = (int64_t)strlen(path) * 100;
    out->mode  = 420;
    out->nlink = 3;
    out->ratio = 1.5;
    return 0;
}
int64_t ffi_stat_first(struct FStat *out, int64_t key) {
    if (key < 0) return -3;
    out->size  = key * 2;
    out->mode  = key;
    out->nlink = 9;
    out->ratio = (double)key / 4.0;
    return 0;
}
int64_t ffi_stat_scalar(int64_t v, int64_t *out) {
    if (v < 0) return -7;
    *out = v * 3;
    return 0;
}

/* `err=null` (§24.1.2): the C function reports failure with NULL and the call
 * site synthesizes the declared Option. ffi_nullptr answers &slot or NULL;
 * ffi_nullptr_ok compares a returned pointer with that SAME address on the C
 * side, so a Some arm carrying a re-cast or truncated value cannot pass.
 * ffi_nullstr answers a literal or NULL, proving the string arm's arena copy. */
void *ffi_nullptr(int64_t key) { return key > 0 ? (void *)&slot : 0; }
int64_t ffi_nullptr_ok(void *p) { return p == (void *)&slot; }
const char *ffi_nullstr(int64_t key) { return key > 0 ? "null-hit" : 0; }
