/* core:compress shim -- runtime-loaded bzip2 and vendored public-domain C
 * codecs (PPMd7/PPMd8, PKZIP Shrink/Reduce/Implode, Deflate64 decode).
 * Standard DEFLATE/gzip/zlib live in pure Tycho (deflate.ty); no libz dep. */
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <limits.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#include <pthread.h>
#endif
#include "../tycho.h"

#include "vendor/ppmd/ppmd_all.c"
#include "vendor/hwzip/hwzip_all.c"
#include "vendor/deflate64/zlib.h"

static voidpf dfx_zcalloc(voidpf opaque, unsigned items, unsigned size) {
    (void)opaque;
    return calloc(items, size);
}

static void dfx_zcfree(voidpf opaque, voidpf ptr) {
    (void)opaque;
    free(ptr);
}

#define zcalloc dfx_zcalloc
#define zcfree dfx_zcfree
#include "vendor/deflate64/deflate64_all.c"
#undef zcalloc
#undef zcfree

#define ZD_OK        0
#define ZD_CORRUPT   1
#define ZD_TRUNCATED 2
#define ZD_TOOBIG    3
#define ZD_FAILED    4

/* ---- bzip2, loaded at run time so core:compress keeps no hard link dep ---- */
typedef int (*bz_compress_fn)(char *, unsigned int *, char *, unsigned int, int, int, int);
typedef int (*bz_decompress_fn)(char *, unsigned int *, char *, unsigned int, int, int);

static bz_compress_fn bz_compress_p = NULL;
static bz_decompress_fn bz_decompress_p = NULL;

static void bz_load_once(void) {
#ifdef _WIN32
    HMODULE h = LoadLibraryA("libbz2.dll");
    if (!h) h = LoadLibraryA("bz2.dll");
    if (h) {
        bz_compress_p = (bz_compress_fn)(void *)GetProcAddress(h, "BZ2_bzBuffToBuffCompress");
        bz_decompress_p = (bz_decompress_fn)(void *)GetProcAddress(h, "BZ2_bzBuffToBuffDecompress");
    }
#else
    void *h = dlopen("libbz2.so.1", RTLD_LAZY);
    if (!h) h = dlopen("libbz2.so", RTLD_LAZY);
    if (!h) h = dlopen("libbz2.dylib", RTLD_LAZY);
    if (h) {
        bz_compress_p = (bz_compress_fn)dlsym(h, "BZ2_bzBuffToBuffCompress");
        bz_decompress_p = (bz_decompress_fn)dlsym(h, "BZ2_bzBuffToBuffDecompress");
    }
#endif
}

#ifdef _WIN32
static BOOL CALLBACK bz_init_once(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    bz_load_once();
    return TRUE;
}
static void bz_ensure(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    InitOnceExecuteOnce(&once, bz_init_once, NULL, NULL);
}
#else
static pthread_once_t bz_once = PTHREAD_ONCE_INIT;
static void bz_ensure(void) {
    pthread_once(&bz_once, bz_load_once);
}
#endif

tycho_int bzx_available(void) {
    bz_ensure();
    return (bz_compress_p && bz_decompress_p) ? 1 : 0;
}

/* BZ_OK is 0; BZ_OUTBUFF_FULL is -8; BZ_UNEXPECTED_EOF is -7; the data and
 * magic errors are -4/-5; memory/config are -3/-9. */
void bzx_compress(const unsigned char *data, tycho_int len,
                  tycho_int *status, unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = ZD_FAILED;
    bz_ensure();
    if (!bz_compress_p || len < 0 || (uint64_t)len > UINT_MAX) return;
    size_t limit = (size_t)1024 * 1024 * 1024;
    size_t cap = (size_t)len + (size_t)len / 100 + 601;
    if (cap > limit) { *status = ZD_TOOBIG; return; }
    for (;;) {
        unsigned char *buf = (unsigned char *)malloc(cap);
        if (!buf) return;
        unsigned int destlen = (unsigned int)cap;
        int rc = bz_compress_p((char *)buf, &destlen, (char *)data, (unsigned int)len, 9, 0, 30);
        if (rc == 0) {
            *out = buf;
            *outlen = (tycho_int)destlen;
            *status = ZD_OK;
            return;
        }
        free(buf);
        if (rc == -8) {
            if (cap >= limit) { *status = ZD_TOOBIG; return; }
            cap = cap > limit / 2 ? limit : cap * 2;
            continue;
        }
        if (rc == -4 || rc == -5) { *status = ZD_CORRUPT; return; }
        if (rc == -7) { *status = ZD_TRUNCATED; return; }
        *status = ZD_FAILED;
        return;
    }
}

void bzx_decompress(const unsigned char *data, tycho_int len,
                    tycho_int *status, unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = ZD_FAILED;
    bz_ensure();
    if (!bz_decompress_p || len < 0 || (uint64_t)len > UINT_MAX) return;
    size_t limit = (size_t)1024 * 1024 * 1024;
    size_t cap = (size_t)len * 4 + 64;
    if (cap < 1024) cap = 1024;
    if (cap > limit) cap = limit;
    for (;;) {
        unsigned char *buf = (unsigned char *)malloc(cap);
        if (!buf) return;
        unsigned int destlen = (unsigned int)cap;
        int rc = bz_decompress_p((char *)buf, &destlen, (char *)data, (unsigned int)len, 0, 0);
        if (rc == 0) {
            *out = buf;
            *outlen = (tycho_int)destlen;
            *status = ZD_OK;
            return;
        }
        free(buf);
        if (rc == -8) {
            if (cap >= limit) { *status = ZD_TOOBIG; return; }
            cap = cap > limit / 2 ? limit : cap * 2;
            continue;
        }
        if (rc == -4 || rc == -5) { *status = ZD_CORRUPT; return; }
        if (rc == -7) { *status = ZD_TRUNCATED; return; }
        *status = ZD_FAILED;
        return;
    }
}

/* ---- PPMd and PKZIP legacy codecs ---------------------------------------- */

#define PPX_OK        0
#define PPX_CORRUPT   1
#define PPX_TRUNCATED 2
#define PPX_TOOBIG    3
#define PPX_FAILED    4
#define PPX_BAD_PROPS 5
#define PPX_BAD_OPT   6

#define PPX_MAX_OUT ((size_t)1 << 30)

static void ppx_clear(unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
}

static int ppx_size_ok(tycho_int n, size_t *out) {
    if (n < 0 || (uint64_t)n > (uint64_t)PPX_MAX_OUT) return 0;
    *out = (size_t)n;
    return 1;
}

static int ppx_ppmd_props_ok(tycho_int variant, tycho_int order,
                             tycho_int mem, tycho_int restore) {
    if (order < 2 || mem < 2048 || (uint64_t)mem > 0xFFFFFFF4u) return 0;
    if (variant == 0) {
        return order <= 64 && restore == 0;
    }
    if (variant == 1) {
        if (order > 16 || restore < 0 || restore > 2) return 0;
        if (restore == 1 && mem < 2064) return 0;
        return 1;
    }
    return 0;
}

typedef struct {
    IByteIn vt;
    const unsigned char *p;
    size_t n;
    size_t i;
    int overrun;
} PpxIn;

static Byte ppx_in_read(IByteInPtr p) {
    PpxIn *m = (PpxIn *)p;
    if (m->i >= m->n) {
        m->overrun = 1;
        return 0;
    }
    return m->p[m->i++];
}

typedef struct {
    IByteOut vt;
    unsigned char *p;
    size_t n;
    size_t cap;
    int oom;
} PpxOut;

static void ppx_out_write(IByteOutPtr p, Byte b) {
    PpxOut *m = (PpxOut *)p;
    if (m->oom) return;
    if (m->n >= m->cap) {
        size_t next = m->cap ? m->cap * 2 : 4096;
        if (next > PPX_MAX_OUT) {
            m->oom = 1;
            return;
        }
        unsigned char *q = (unsigned char *)realloc(m->p, next);
        if (!q) {
            m->oom = 1;
            return;
        }
        m->p = q;
        m->cap = next;
    }
    m->p[m->n++] = b;
}

static void *ppx_alloc(ISzAllocPtr p, size_t n) {
    (void)p;
    return malloc(n);
}

static void ppx_free(ISzAllocPtr p, void *q) {
    (void)p;
    free(q);
}

static const ISzAlloc ppx_allocator = { ppx_alloc, ppx_free };

void ppx_decompress_7z(const unsigned char *data, tycho_int len,
                       tycho_int order, tycho_int mem, tycho_int expected,
                       tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    size_t want;
    if (!ppx_ppmd_props_ok(0, order, mem, 0)) { *status = PPX_BAD_PROPS; return; }
    if (len < 0) { *status = PPX_BAD_OPT; return; }
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    if (want == 0) { *status = PPX_OK; return; }
    unsigned char *buf = (unsigned char *)malloc(want);
    if (!buf) return;

    PpxIn in;
    memset(&in, 0, sizeof in);
    in.vt.Read = ppx_in_read;
    in.p = data;
    in.n = (size_t)len;

    CPpmd7 p;
    Ppmd7_Construct(&p);
    if (!Ppmd7_Alloc(&p, (UInt32)mem, &ppx_allocator)) { free(buf); return; }
    Ppmd7_Init(&p, (unsigned)order);
    p.rc.dec.Stream = (IByteInPtr)&in;
    if (!Ppmd7z_RangeDec_Init(&p.rc.dec)) {
        Ppmd7_Free(&p, &ppx_allocator);
        free(buf);
        *status = PPX_TRUNCATED;
        return;
    }
    for (size_t i = 0; i < want; i++) {
        int sym = Ppmd7z_DecodeSymbol(&p);
        if (sym < 0) {
            *status = in.overrun ? PPX_TRUNCATED : PPX_CORRUPT;
            Ppmd7_Free(&p, &ppx_allocator);
            free(buf);
            return;
        }
        buf[i] = (unsigned char)sym;
    }
    Ppmd7_Free(&p, &ppx_allocator);
    *out = buf;
    *outlen = (tycho_int)want;
    *status = PPX_OK;
}

void ppx_compress_7z(const unsigned char *data, tycho_int len,
                     tycho_int order, tycho_int mem,
                     tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (!ppx_ppmd_props_ok(0, order, mem, 0)) { *status = PPX_BAD_PROPS; return; }
    if (len < 0 || (uint64_t)len > (uint64_t)PPX_MAX_OUT) { *status = PPX_BAD_OPT; return; }

    PpxOut o;
    memset(&o, 0, sizeof o);
    o.vt.Write = ppx_out_write;

    CPpmd7 p;
    Ppmd7_Construct(&p);
    if (!Ppmd7_Alloc(&p, (UInt32)mem, &ppx_allocator)) return;
    Ppmd7_Init(&p, (unsigned)order);
    p.rc.enc.Stream = (IByteOutPtr)&o;
    Ppmd7z_Init_RangeEnc(&p);
    const Byte *src = (const Byte *)(len ? data : (const unsigned char *)"");
    Ppmd7z_EncodeSymbols(&p, src, src + (size_t)len);
    Ppmd7z_Flush_RangeEnc(&p);
    Ppmd7_Free(&p, &ppx_allocator);
    if (o.oom) { free(o.p); return; }
    *out = o.p;
    *outlen = (tycho_int)o.n;
    *status = PPX_OK;
}

void ppx_decompress_zip(const unsigned char *data, tycho_int len,
                        tycho_int order, tycho_int mem, tycho_int restore,
                        tycho_int expected, tycho_int *status,
                        unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (!ppx_ppmd_props_ok(1, order, mem, restore)) { *status = PPX_BAD_PROPS; return; }
    if (len < 0) { *status = PPX_BAD_OPT; return; }
    size_t want;
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    if (want == 0) { *status = PPX_OK; return; }
    unsigned char *buf = (unsigned char *)malloc(want);
    if (!buf) return;

    PpxIn in;
    memset(&in, 0, sizeof in);
    in.vt.Read = ppx_in_read;
    in.p = data;
    in.n = (size_t)len;

    CPpmd8 p;
    Ppmd8_Construct(&p);
    if (!Ppmd8_Alloc(&p, (UInt32)mem, &ppx_allocator)) { free(buf); return; }
    Ppmd8_Init(&p, (unsigned)order, (unsigned)restore);
    p.Stream.In = (IByteInPtr)&in;
    if (!Ppmd8_Init_RangeDec(&p)) {
        Ppmd8_Free(&p, &ppx_allocator);
        free(buf);
        *status = PPX_TRUNCATED;
        return;
    }
    for (size_t i = 0; i < want; i++) {
        int sym = Ppmd8_DecodeSymbol(&p);
        if (sym < 0) {
            *status = (sym == PPMD8_SYM_END) ? PPX_TRUNCATED : PPX_CORRUPT;
            Ppmd8_Free(&p, &ppx_allocator);
            free(buf);
            return;
        }
        buf[i] = (unsigned char)sym;
    }
    if (!Ppmd8_RangeDec_IsFinishedOK(&p)) {
        int sym = Ppmd8_DecodeSymbol(&p);
        if (sym != PPMD8_SYM_END) {
            *status = in.overrun ? PPX_TRUNCATED : PPX_CORRUPT;
            Ppmd8_Free(&p, &ppx_allocator);
            free(buf);
            return;
        }
    }
    Ppmd8_Free(&p, &ppx_allocator);
    *out = buf;
    *outlen = (tycho_int)want;
    *status = PPX_OK;
}

void ppx_compress_zip(const unsigned char *data, tycho_int len,
                      tycho_int order, tycho_int mem, tycho_int restore,
                      tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (!ppx_ppmd_props_ok(1, order, mem, restore)) { *status = PPX_BAD_PROPS; return; }
    if (len < 0 || (uint64_t)len > (uint64_t)PPX_MAX_OUT) { *status = PPX_BAD_OPT; return; }

    PpxOut o;
    memset(&o, 0, sizeof o);
    o.vt.Write = ppx_out_write;

    CPpmd8 p;
    Ppmd8_Construct(&p);
    if (!Ppmd8_Alloc(&p, (UInt32)mem, &ppx_allocator)) return;
    Ppmd8_Init(&p, (unsigned)order, (unsigned)restore);
    p.Stream.Out = (IByteOutPtr)&o;
    Ppmd8_Init_RangeEnc(&p);
    for (tycho_int i = 0; i < len; i++) Ppmd8_EncodeSymbol(&p, data[i]);
    Ppmd8_EncodeSymbol(&p, PPMD8_SYM_END);
    Ppmd8_Flush_RangeEnc(&p);
    Ppmd8_Free(&p, &ppx_allocator);
    if (o.oom) { free(o.p); return; }
    *out = o.p;
    *outlen = (tycho_int)o.n;
    *status = PPX_OK;
}

void pkx_unshrink(const unsigned char *data, tycho_int len, tycho_int expected,
                  tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0) { *status = PPX_BAD_OPT; return; }
    size_t want;
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    if (want == 0) { *status = PPX_OK; return; }
    unsigned char *buf = (unsigned char *)malloc(want);
    if (!buf) return;
    size_t src_used = 0, dst_used = 0;
    unshrnk_stat_t st = hwunshrink(data, (size_t)len, &src_used, buf, want, &dst_used);
    if (st == HWUNSHRINK_OK && dst_used == want) {
        *out = buf; *outlen = (tycho_int)want; *status = PPX_OK; return;
    }
    free(buf);
    if (st == HWUNSHRINK_FULL) *status = PPX_TOOBIG;
    else if (st == HWUNSHRINK_ERR) *status = PPX_CORRUPT;
    else *status = PPX_TRUNCATED;
}

void pkx_explode(const unsigned char *data, tycho_int len, tycho_int expected,
                 tycho_int flags, tycho_int *status,
                 unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0) { *status = PPX_BAD_OPT; return; }
    size_t want;
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    if (want == 0) { *status = PPX_OK; return; }
    unsigned char *buf = (unsigned char *)malloc(want);
    if (!buf) return;
    size_t src_used = 0;
    explode_stat_t st = hwexplode(data, (size_t)len, want,
                                  (flags & 2) != 0, (flags & 4) != 0, 0,
                                  &src_used, buf);
    if (st == HWEXPLODE_OK) {
        *out = buf; *outlen = (tycho_int)want; *status = PPX_OK; return;
    }
    free(buf);
    *status = PPX_CORRUPT;
}

void pkx_expand(const unsigned char *data, tycho_int len, tycho_int expected,
                tycho_int factor, tycho_int *status,
                unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0 || factor < 1 || factor > 4) { *status = PPX_BAD_OPT; return; }
    size_t want;
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    if (want == 0) { *status = PPX_OK; return; }
    unsigned char *buf = (unsigned char *)malloc(want);
    if (!buf) return;
    size_t src_used = 0;
    expand_stat_t st = hwexpand(data, (size_t)len, want, (int)factor, &src_used, buf);
    if (st == HWEXPAND_OK) {
        *out = buf; *outlen = (tycho_int)want; *status = PPX_OK; return;
    }
    free(buf);
    *status = PPX_CORRUPT;
}

void pkx_shrink(const unsigned char *data, tycho_int len,
                tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0 || (uint64_t)len > (uint64_t)PPX_MAX_OUT) { *status = PPX_BAD_OPT; return; }
    size_t cap = (size_t)len * 2 + 4096;
    if (cap > PPX_MAX_OUT) cap = PPX_MAX_OUT;
    for (;;) {
        unsigned char *buf = (unsigned char *)malloc(cap);
        if (!buf) return;
        size_t used = 0;
        if (hwshrink(data, (size_t)len, buf, cap, &used)) {
            *out = buf; *outlen = (tycho_int)used; *status = PPX_OK; return;
        }
        free(buf);
        if (cap >= PPX_MAX_OUT) { *status = PPX_TOOBIG; return; }
        cap = cap > PPX_MAX_OUT / 2 ? PPX_MAX_OUT : cap * 2;
    }
}

void pkx_implode(const unsigned char *data, tycho_int len, tycho_int flags,
                 tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0 || (uint64_t)len > (uint64_t)PPX_MAX_OUT) { *status = PPX_BAD_OPT; return; }
    size_t cap = (size_t)len * 2 + 4096;
    if (cap > PPX_MAX_OUT) cap = PPX_MAX_OUT;
    for (;;) {
        unsigned char *buf = (unsigned char *)malloc(cap);
        if (!buf) return;
        size_t used = 0;
        if (hwimplode(data, (size_t)len, (flags & 2) != 0, (flags & 4) != 0,
                      buf, cap, &used)) {
            *out = buf; *outlen = (tycho_int)used; *status = PPX_OK; return;
        }
        free(buf);
        if (cap >= PPX_MAX_OUT) { *status = PPX_TOOBIG; return; }
        cap = cap > PPX_MAX_OUT / 2 ? PPX_MAX_OUT : cap * 2;
    }
}

void pkx_reduce(const unsigned char *data, tycho_int len, tycho_int factor,
                tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0 || factor < 1 || factor > 4) { *status = PPX_BAD_OPT; return; }
    if ((uint64_t)len > (uint64_t)PPX_MAX_OUT) { *status = PPX_BAD_OPT; return; }
    size_t cap = (size_t)len * 2 + 4096;
    if (cap > PPX_MAX_OUT) cap = PPX_MAX_OUT;
    for (;;) {
        unsigned char *buf = (unsigned char *)malloc(cap);
        if (!buf) return;
        size_t used = 0;
        if (hwreduce(data, (size_t)len, (int)factor, buf, cap, &used)) {
            *out = buf; *outlen = (tycho_int)used; *status = PPX_OK; return;
        }
        free(buf);
        if (cap >= PPX_MAX_OUT) { *status = PPX_TOOBIG; return; }
        cap = cap > PPX_MAX_OUT / 2 ? PPX_MAX_OUT : cap * 2;
    }
}

/* ---- Deflate64 (PKZIP method 9) ------------------------------------------ */

typedef struct {
    const unsigned char *p;
    size_t n;
    size_t i;
} DfxIn;

static unsigned dfx_in_cb(void *d, z_const unsigned char **buf) {
    DfxIn *m = (DfxIn *)d;
    if (m->i >= m->n) {
        *buf = (z_const unsigned char *)"";
        return 0;
    }
    size_t k = m->n - m->i;
    *buf = (unsigned char *)(m->p + m->i);
    m->i = m->n;
    return (unsigned)k;
}

typedef struct {
    unsigned char *p;
    size_t n;
    size_t cap;
    int too_big;
} DfxOut;

static int dfx_out_cb(void *d, unsigned char *buf, unsigned len) {
    DfxOut *o = (DfxOut *)d;
    if (len > o->cap - o->n) {
        o->too_big = 1;
        return 1;
    }
    if (len) memcpy(o->p + o->n, buf, len);
    o->n += len;
    return 0;
}

static int dfx_decode(const unsigned char *data, size_t len,
                      unsigned char *dst, size_t cap, size_t *got) {
    unsigned char *window = (unsigned char *)malloc(65536);
    if (!window) return PPX_FAILED;
    z_stream s;
    memset(&s, 0, sizeof s);
    DfxIn in;
    in.p = data;
    in.n = len;
    in.i = 0;
    DfxOut out;
    out.p = dst;
    out.n = 0;
    out.cap = cap;
    out.too_big = 0;
    int rc = inflateBack9Init(&s, window);
    if (rc != Z_OK) { free(window); return PPX_FAILED; }
    rc = inflateBack9(&s, dfx_in_cb, &in, dfx_out_cb, &out);
    inflateBack9End(&s);
    free(window);
    *got = out.n;
    if (out.too_big) return PPX_TOOBIG;
    if (rc == Z_STREAM_END) return PPX_OK;
    if (rc == Z_MEM_ERROR) return PPX_FAILED;
    if (rc == Z_BUF_ERROR) return PPX_TRUNCATED;
    return PPX_CORRUPT;
}

void dfx_decompress(const unsigned char *data, tycho_int len, tycho_int expected,
                    tycho_int *status, unsigned char **out, tycho_int *outlen) {
    ppx_clear(out, outlen);
    *status = PPX_FAILED;
    if (len < 0) { *status = PPX_BAD_OPT; return; }
    size_t want;
    if (!ppx_size_ok(expected, &want)) { *status = PPX_TOOBIG; return; }
    unsigned char *buf = (unsigned char *)malloc(want ? want : 1);
    if (!buf) return;
    size_t got = 0;
    int st = dfx_decode(data, (size_t)len, buf, want, &got);
    if (st == PPX_OK && got == want) {
        *out = buf;
        *outlen = (tycho_int)want;
        *status = PPX_OK;
        return;
    }
    free(buf);
    *status = st == PPX_OK ? PPX_TRUNCATED : st;
}
