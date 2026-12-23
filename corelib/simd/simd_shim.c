/* core:simd shim -- byte scanning/counting/equality: libc SIMD memchr/memcmp
 * plus explicit SSE2/AVX2/NEON counting loops with a scalar tail. */
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include "../tycho.h"

#if defined(__AVX2__) || defined(__SSE2__)
#include <immintrin.h>
#endif
#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

#if defined(__AVX2__) || defined(__SSE2__)
static tycho_int simdx_popcount(unsigned x) {
#if defined(__GNUC__) || defined(__clang__)
    return (tycho_int)__builtin_popcount(x);
#else
    tycho_int c = 0;
    while (x != 0) {
        x &= x - 1u;
        c += 1;
    }
    return c;
#endif
}
#endif

tycho_int simdx_find_byte(const unsigned char *p, tycho_int len, tycho_int needle,
                          tycho_int from) {
    if (!p || needle < 0 || needle > 255) return -1;
    if (from < 0) from = 0;
    if (from >= len) return -1;
    const unsigned char *hit = (const unsigned char *)memchr(p + from, (int)needle,
                                                             (size_t)(len - from));
    return hit ? (tycho_int)(hit - p) : -1;
}

tycho_int simdx_count_byte(const unsigned char *p, tycho_int len, tycho_int needle,
                           tycho_int from) {
    if (!p || needle < 0 || needle > 255) return 0;
    if (from < 0) from = 0;
    if (from >= len) return 0;
    const unsigned char *q = p + from;
    tycho_int rem = len - from;
    const unsigned char nd = (unsigned char)needle;
    tycho_int n = 0;
#if defined(__AVX2__)
    const __m256i pat = _mm256_set1_epi8((char)nd);
    while (rem >= 32) {
        const __m256i v = _mm256_loadu_si256((const __m256i *)(const void *)q);
        const unsigned m = (unsigned)_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, pat));
        n += simdx_popcount(m);
        q += 32;
        rem -= 32;
    }
#elif defined(__SSE2__)
    const __m128i pat = _mm_set1_epi8((char)nd);
    while (rem >= 16) {
        const __m128i v = _mm_loadu_si128((const __m128i *)(const void *)q);
        const unsigned m = (unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(v, pat));
        n += simdx_popcount(m);
        q += 16;
        rem -= 16;
    }
#elif defined(__ARM_NEON) || defined(__aarch64__)
    const uint8x16_t pat = vdupq_n_u8(nd);
    while (rem >= 16) {
        const uint8x16_t v = vld1q_u8(q);
        const uint8x16_t eq = vceqq_u8(v, pat);
        const uint16x8_t a = vpaddlq_u8(eq);
        const uint32x4_t b = vpaddlq_u16(a);
        n += (tycho_int)(vgetq_lane_u32(b, 0) + vgetq_lane_u32(b, 1) +
                         vgetq_lane_u32(b, 2) + vgetq_lane_u32(b, 3));
        q += 16;
        rem -= 16;
    }
#endif
    while (rem > 0) {
        n += (*q == nd) ? 1 : 0;
        q += 1;
        rem -= 1;
    }
    return n;
}

int simdx_equals_bytes(const unsigned char *a, tycho_int alen,
                       const unsigned char *b, tycho_int blen) {
    if (alen != blen) return 0;
    if (alen <= 0) return 1;
    if (!a || !b) return 0;
    return memcmp(a, b, (size_t)alen) == 0 ? 1 : 0;
}

tycho_int simdx_find_seq(const unsigned char *p, tycho_int len,
                         const unsigned char *needle, tycho_int nlen,
                         tycho_int from) {
    if (from < 0) from = 0;
    if (nlen == 0) return from > len ? -1 : from;
    if (len <= 0 || from >= len || nlen > len - from) return -1;
    if (!p || !needle) return -1;
    if (nlen == 1) return simdx_find_byte(p, len, needle[0], from);
    const unsigned char first = needle[0];
    const unsigned char *cur = p + from;
    const unsigned char *last = p + (len - nlen);
    while (cur <= last) {
        if (*cur != first) {
            const unsigned char *hit = (const unsigned char *)memchr(
                cur, first, (size_t)(last - cur + 1));
            if (!hit) return -1;
            cur = hit;
        }
        if (memcmp(cur + 1, needle + 1, (size_t)(nlen - 1)) == 0)
            return (tycho_int)(cur - p);
        cur += 1;
    }
    return -1;
}


/* --- U8x16 / U8x32 byte vectors and lane masks ----------------------------- */
static void simdx_emit(const unsigned char *p, tycho_int n,
                       unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    unsigned char *q = (unsigned char *)malloc((size_t)n);
    if (!q) return;
    memcpy(q, p, (size_t)n);
    *out = q;
    *outlen = n;
}

#if defined(__GNUC__) || defined(__clang__)
typedef unsigned char simdx_v16 __attribute__((vector_size(16)));
typedef unsigned char simdx_v32 __attribute__((vector_size(32)));
#define SIMDX_HAS_VEC 1
#else
#define SIMDX_HAS_VEC 0
#endif

static uint32_t simdx_cmp_scalar(const unsigned char *a, tycho_int alen,
                                 const unsigned char *b, tycho_int blen,
                                 int n, int op) {
    uint32_t m = 0;
    for (int i = 0; i < n; i++) {
        if (!a || i >= alen || !b || i >= blen) continue;
        unsigned av = a[i], bv = b[i];
        int ok = (op == 0) ? (av == bv) : (op == 1) ? (av < bv) : (av > bv);
        if (ok) m |= (uint32_t)1u << i;
    }
    return m;
}

#if defined(__ARM_NEON) || defined(__aarch64__)
static uint16_t simdx_neon_mask16(uint8x16_t v) {
    uint8_t t[16];
    vst1q_u8(t, v);
    uint16_t m = 0;
    for (int i = 0; i < 16; i++)
        if (t[i]) m = (uint16_t)(m | (uint16_t)(1u << i));
    return m;
}
#endif

#if defined(__AVX2__) || defined(__SSE2__)
static __m128i simdx_lt_epu8_128(__m128i a, __m128i b) {
    __m128i z = _mm_setzero_si128();
    __m128i le = _mm_cmpeq_epi8(_mm_subs_epu8(a, b), z);
    return _mm_andnot_si128(_mm_cmpeq_epi8(a, b), le);
}
static __m128i simdx_gt_epu8_128(__m128i a, __m128i b) {
    return simdx_lt_epu8_128(b, a);
}
#endif
#if defined(__AVX2__)
static __m256i simdx_lt_epu8_256(__m256i a, __m256i b) {
    __m256i z = _mm256_setzero_si256();
    __m256i le = _mm256_cmpeq_epi8(_mm256_subs_epu8(a, b), z);
    return _mm256_andnot_si256(_mm256_cmpeq_epi8(a, b), le);
}
static __m256i simdx_gt_epu8_256(__m256i a, __m256i b) {
    return simdx_lt_epu8_256(b, a);
}
#endif

uint16_t simdx_u8x16_cmpeq(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 16 || blen < 16)
        return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 0);
#if defined(__AVX2__) || defined(__SSE2__)
    __m128i va = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i vb = _mm_loadu_si128((const __m128i *)(const void *)b);
    return (uint16_t)(unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(va, vb));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vceqq_u8(vld1q_u8(a), vld1q_u8(b)));
#else
    return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 0);
#endif
}

uint16_t simdx_u8x16_cmplt(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 16 || blen < 16)
        return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 1);
#if defined(__AVX2__) || defined(__SSE2__)
    __m128i va = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i vb = _mm_loadu_si128((const __m128i *)(const void *)b);
    return (uint16_t)(unsigned)_mm_movemask_epi8(simdx_lt_epu8_128(va, vb));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vcgtq_u8(vld1q_u8(b), vld1q_u8(a)));
#else
    return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 1);
#endif
}

uint16_t simdx_u8x16_cmpgt(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 16 || blen < 16)
        return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 2);
#if defined(__AVX2__) || defined(__SSE2__)
    __m128i va = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i vb = _mm_loadu_si128((const __m128i *)(const void *)b);
    return (uint16_t)(unsigned)_mm_movemask_epi8(simdx_gt_epu8_128(va, vb));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vcgtq_u8(vld1q_u8(a), vld1q_u8(b)));
#else
    return (uint16_t)simdx_cmp_scalar(a, alen, b, blen, 16, 2);
#endif
}

uint32_t simdx_u8x32_cmpeq(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 32 || blen < 32)
        return simdx_cmp_scalar(a, alen, b, blen, 32, 0);
#if defined(__AVX2__)
    __m256i va = _mm256_loadu_si256((const __m256i *)(const void *)a);
    __m256i vb = _mm256_loadu_si256((const __m256i *)(const void *)b);
    return (uint32_t)(unsigned)_mm256_movemask_epi8(_mm256_cmpeq_epi8(va, vb));
#elif defined(__SSE2__)
    __m128i a0 = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i b0 = _mm_loadu_si128((const __m128i *)(const void *)b);
    __m128i a1 = _mm_loadu_si128((const __m128i *)(const void *)(a + 16));
    __m128i b1 = _mm_loadu_si128((const __m128i *)(const void *)(b + 16));
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(a0, b0));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(a1, b1));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint32_t m0 = simdx_neon_mask16(vceqq_u8(vld1q_u8(a), vld1q_u8(b)));
    uint32_t m1 = simdx_neon_mask16(vceqq_u8(vld1q_u8(a + 16), vld1q_u8(b + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(a, alen, b, blen, 32, 0);
#endif
}

uint32_t simdx_u8x32_cmplt(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 32 || blen < 32)
        return simdx_cmp_scalar(a, alen, b, blen, 32, 1);
#if defined(__AVX2__)
    __m256i va = _mm256_loadu_si256((const __m256i *)(const void *)a);
    __m256i vb = _mm256_loadu_si256((const __m256i *)(const void *)b);
    return (uint32_t)(unsigned)_mm256_movemask_epi8(simdx_lt_epu8_256(va, vb));
#elif defined(__SSE2__)
    __m128i a0 = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i b0 = _mm_loadu_si128((const __m128i *)(const void *)b);
    __m128i a1 = _mm_loadu_si128((const __m128i *)(const void *)(a + 16));
    __m128i b1 = _mm_loadu_si128((const __m128i *)(const void *)(b + 16));
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_lt_epu8_128(a0, b0));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_lt_epu8_128(a1, b1));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint32_t m0 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(b), vld1q_u8(a)));
    uint32_t m1 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(b + 16), vld1q_u8(a + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(a, alen, b, blen, 32, 1);
#endif
}

uint32_t simdx_u8x32_cmpgt(const unsigned char *a, tycho_int alen,
                           const unsigned char *b, tycho_int blen) {
    if (!a || !b || alen < 32 || blen < 32)
        return simdx_cmp_scalar(a, alen, b, blen, 32, 2);
#if defined(__AVX2__)
    __m256i va = _mm256_loadu_si256((const __m256i *)(const void *)a);
    __m256i vb = _mm256_loadu_si256((const __m256i *)(const void *)b);
    return (uint32_t)(unsigned)_mm256_movemask_epi8(simdx_gt_epu8_256(va, vb));
#elif defined(__SSE2__)
    __m128i a0 = _mm_loadu_si128((const __m128i *)(const void *)a);
    __m128i b0 = _mm_loadu_si128((const __m128i *)(const void *)b);
    __m128i a1 = _mm_loadu_si128((const __m128i *)(const void *)(a + 16));
    __m128i b1 = _mm_loadu_si128((const __m128i *)(const void *)(b + 16));
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_gt_epu8_128(a0, b0));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_gt_epu8_128(a1, b1));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint32_t m0 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(a), vld1q_u8(b)));
    uint32_t m1 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(a + 16), vld1q_u8(b + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(a, alen, b, blen, 32, 2);
#endif
}

tycho_int simdx_u8x16_popcount(uint16_t m) {
#if defined(__GNUC__) || defined(__clang__)
    return (tycho_int)__builtin_popcount((unsigned)m);
#else
    tycho_int c = 0;
    while (m) { m = (uint16_t)(m & (uint16_t)(m - 1)); c += 1; }
    return c;
#endif
}

tycho_int simdx_u8x32_popcount(uint32_t m) {
#if defined(__GNUC__) || defined(__clang__)
    return (tycho_int)__builtin_popcount((unsigned)m);
#else
    tycho_int c = 0;
    while (m) { m &= m - 1u; c += 1; }
    return c;
#endif
}

uint16_t simdx_u8x16_movemask(const unsigned char *a, tycho_int alen) {
    if (!a || alen < 16) return 0;
#if defined(__AVX2__) || defined(__SSE2__)
    return (uint16_t)(unsigned)_mm_movemask_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)a));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint8x16_t v = vld1q_u8(a);
    return simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(v), vdupq_n_s8(0)));
#else
    uint16_t m = 0;
    for (int i = 0; i < 16; i++)
        if (a[i] & 0x80u) m = (uint16_t)(m | (uint16_t)(1u << i));
    return m;
#endif
}

uint32_t simdx_u8x32_movemask(const unsigned char *a, tycho_int alen) {
    if (!a || alen < 32) return 0;
#if defined(__AVX2__)
    return (uint32_t)(unsigned)_mm256_movemask_epi8(
        _mm256_loadu_si256((const __m256i *)(const void *)a));
#elif defined(__SSE2__)
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)a));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)(a + 16)));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint8x16_t lo = vld1q_u8(a);
    uint8x16_t hi = vld1q_u8(a + 16);
    uint32_t m0 = simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(lo), vdupq_n_s8(0)));
    uint32_t m1 = simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(hi), vdupq_n_s8(0)));
    return m0 | (m1 << 16);
#else
    uint32_t m = 0;
    for (int i = 0; i < 32; i++)
        if (a[i] & 0x80u) m |= (uint32_t)1u << i;
    return m;
#endif
}

#if SIMDX_HAS_VEC
#define SIMDX_BIT_RAW16(NAME, OP) \
static void simdx_bit16_##NAME(const unsigned char *a, const unsigned char *b, unsigned char *r) { \
    simdx_v16 va, vb, vr; \
    memcpy(&va, a, 16); memcpy(&vb, b, 16); \
    vr = va OP vb; \
    memcpy(r, &vr, 16); \
}
#define SIMDX_BIT_RAW32(NAME, OP) \
static void simdx_bit32_##NAME(const unsigned char *a, const unsigned char *b, unsigned char *r) { \
    simdx_v32 va, vb, vr; \
    memcpy(&va, a, 32); memcpy(&vb, b, 32); \
    vr = va OP vb; \
    memcpy(r, &vr, 32); \
}
#else
#define SIMDX_BIT_RAW16(NAME, OP) \
static void simdx_bit16_##NAME(const unsigned char *a, const unsigned char *b, unsigned char *r) { \
    for (int i = 0; i < 16; i++) r[i] = (unsigned char)(a[i] OP b[i]); \
}
#define SIMDX_BIT_RAW32(NAME, OP) \
static void simdx_bit32_##NAME(const unsigned char *a, const unsigned char *b, unsigned char *r) { \
    for (int i = 0; i < 32; i++) r[i] = (unsigned char)(a[i] OP b[i]); \
}
#endif

SIMDX_BIT_RAW16(and, &)
SIMDX_BIT_RAW16(or, |)
SIMDX_BIT_RAW16(xor, ^)
SIMDX_BIT_RAW32(and, &)
SIMDX_BIT_RAW32(or, |)
SIMDX_BIT_RAW32(xor, ^)

#define SIMDX_DEF_BITWISE16(NAME) \
void simdx_u8x16_bit_##NAME(const unsigned char *a, tycho_int alen, \
                            const unsigned char *b, tycho_int blen, \
                            unsigned char **out, tycho_int *outlen) { \
    unsigned char r[16]; \
    if (!a || !b || alen < 16 || blen < 16) { memset(r, 0, sizeof r); simdx_emit(r, 16, out, outlen); return; } \
    simdx_bit16_##NAME(a, b, r); \
    simdx_emit(r, 16, out, outlen); \
}
#define SIMDX_DEF_BITWISE32(NAME) \
void simdx_u8x32_bit_##NAME(const unsigned char *a, tycho_int alen, \
                            const unsigned char *b, tycho_int blen, \
                            unsigned char **out, tycho_int *outlen) { \
    unsigned char r[32]; \
    if (!a || !b || alen < 32 || blen < 32) { memset(r, 0, sizeof r); simdx_emit(r, 32, out, outlen); return; } \
    simdx_bit32_##NAME(a, b, r); \
    simdx_emit(r, 32, out, outlen); \
}
SIMDX_DEF_BITWISE16(and)
SIMDX_DEF_BITWISE16(or)
SIMDX_DEF_BITWISE16(xor)
SIMDX_DEF_BITWISE32(and)
SIMDX_DEF_BITWISE32(or)
SIMDX_DEF_BITWISE32(xor)

void simdx_u8x16_bit_not(const unsigned char *a, tycho_int alen,
                         unsigned char **out, tycho_int *outlen) {
    unsigned char r[16];
    if (!a || alen < 16) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 16, out, outlen);
        return;
    }
#if SIMDX_HAS_VEC
    simdx_v16 va, vr;
    memcpy(&va, a, 16);
    vr = ~va;
    memcpy(r, &vr, 16);
#else
    for (int i = 0; i < 16; i++) r[i] = (unsigned char)~a[i];
#endif
    simdx_emit(r, 16, out, outlen);
}

void simdx_u8x32_bit_not(const unsigned char *a, tycho_int alen,
                         unsigned char **out, tycho_int *outlen) {
    unsigned char r[32];
    if (!a || alen < 32) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 32, out, outlen);
        return;
    }
#if SIMDX_HAS_VEC
    simdx_v32 va, vr;
    memcpy(&va, a, 32);
    vr = ~va;
    memcpy(r, &vr, 32);
#else
    for (int i = 0; i < 32; i++) r[i] = (unsigned char)~a[i];
#endif
    simdx_emit(r, 32, out, outlen);
}

void simdx_u8x16_select(uint16_t mask, const unsigned char *a, tycho_int alen,
                        const unsigned char *b, tycho_int blen,
                        unsigned char **out, tycho_int *outlen) {
    unsigned char r[16];
    if (!a || !b || alen < 16 || blen < 16) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 16, out, outlen);
        return;
    }
    unsigned char m[16];
    for (int i = 0; i < 16; i++)
        m[i] = (unsigned char)(((mask >> i) & 1u) ? 0xFFu : 0u);
#if SIMDX_HAS_VEC
    simdx_v16 va, vb, vm, vr;
    memcpy(&va, a, 16); memcpy(&vb, b, 16); memcpy(&vm, m, 16);
    vr = (vm & va) | (~vm & vb);
    memcpy(r, &vr, 16);
#else
    for (int i = 0; i < 16; i++) r[i] = m[i] ? a[i] : b[i];
#endif
    simdx_emit(r, 16, out, outlen);
}

void simdx_u8x32_select(uint32_t mask, const unsigned char *a, tycho_int alen,
                        const unsigned char *b, tycho_int blen,
                        unsigned char **out, tycho_int *outlen) {
    unsigned char r[32];
    if (!a || !b || alen < 32 || blen < 32) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 32, out, outlen);
        return;
    }
    unsigned char m[32];
    for (int i = 0; i < 32; i++)
        m[i] = (unsigned char)(((mask >> i) & 1u) ? 0xFFu : 0u);
#if SIMDX_HAS_VEC
    simdx_v32 va, vb, vm, vr;
    memcpy(&va, a, 32); memcpy(&vb, b, 32); memcpy(&vm, m, 32);
    vr = (vm & va) | (~vm & vb);
    memcpy(r, &vr, 32);
#else
    for (int i = 0; i < 32; i++) r[i] = m[i] ? a[i] : b[i];
#endif
    simdx_emit(r, 32, out, outlen);
}

void simdx_u8x16_swizzle(const unsigned char *v, tycho_int vlen,
                         const unsigned char *idx, tycho_int ilen,
                         unsigned char **out, tycho_int *outlen) {
    unsigned char r[16];
    if (!v || !idx || vlen < 16 || ilen < 16) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 16, out, outlen);
        return;
    }
#if defined(__SSSE3__) || defined(__AVX2__)
    __m128i vv = _mm_loadu_si128((const __m128i *)(const void *)v);
    __m128i ii = _mm_and_si128(
        _mm_loadu_si128((const __m128i *)(const void *)idx),
        _mm_set1_epi8(15));
    __m128i rr = _mm_shuffle_epi8(vv, ii);
    _mm_storeu_si128((__m128i *)(void *)r, rr);
#elif defined(__aarch64__)
    uint8x16_t vv = vld1q_u8(v);
    uint8x16_t ii = vandq_u8(vld1q_u8(idx), vdupq_n_u8(15));
    vst1q_u8(r, vqtbl1q_u8(vv, ii));
#else
    for (int i = 0; i < 16; i++) r[i] = v[idx[i] & 15u];
#endif
    simdx_emit(r, 16, out, outlen);
}

void simdx_u8x32_swizzle(const unsigned char *v, tycho_int vlen,
                         const unsigned char *idx, tycho_int ilen,
                         unsigned char **out, tycho_int *outlen) {
    unsigned char r[32];
    if (!v || !idx || vlen < 32 || ilen < 32) {
        memset(r, 0, sizeof r);
        simdx_emit(r, 32, out, outlen);
        return;
    }
    for (int i = 0; i < 32; i++) r[i] = v[idx[i] & 31u];
    simdx_emit(r, 32, out, outlen);
}
