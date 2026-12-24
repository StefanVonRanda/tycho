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
        const uint8x16_t eq = vshrq_n_u8(vceqq_u8(v, pat), 7); /* 0xFF -> 0x01 */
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


/* --- U8x16 / U8x32 byte vectors and lane masks -----------------------------
 * The Tycho side bridges a packed struct to a private POD struct of 16/32
 * scalar u8 fields (S_simd___P16_ / S_simd___P32_); that crosses by value as
 * `unsigned char` fields with no bytes allocation, no arena, and no free.
 * Keep these two C layouts in field order with corelib/simd/simd.ty. */
struct S_simd___P16_ {
    unsigned char f_a0;
    unsigned char f_a1;
    unsigned char f_a2;
    unsigned char f_a3;
    unsigned char f_a4;
    unsigned char f_a5;
    unsigned char f_a6;
    unsigned char f_a7;
    unsigned char f_a8;
    unsigned char f_a9;
    unsigned char f_a10;
    unsigned char f_a11;
    unsigned char f_a12;
    unsigned char f_a13;
    unsigned char f_a14;
    unsigned char f_a15;
};
typedef struct S_simd___P16_ S_simd___P16;
struct S_simd___P32_ {
    unsigned char f_a0;
    unsigned char f_a1;
    unsigned char f_a2;
    unsigned char f_a3;
    unsigned char f_a4;
    unsigned char f_a5;
    unsigned char f_a6;
    unsigned char f_a7;
    unsigned char f_a8;
    unsigned char f_a9;
    unsigned char f_a10;
    unsigned char f_a11;
    unsigned char f_a12;
    unsigned char f_a13;
    unsigned char f_a14;
    unsigned char f_a15;
    unsigned char f_a16;
    unsigned char f_a17;
    unsigned char f_a18;
    unsigned char f_a19;
    unsigned char f_a20;
    unsigned char f_a21;
    unsigned char f_a22;
    unsigned char f_a23;
    unsigned char f_a24;
    unsigned char f_a25;
    unsigned char f_a26;
    unsigned char f_a27;
    unsigned char f_a28;
    unsigned char f_a29;
    unsigned char f_a30;
    unsigned char f_a31;
};
typedef struct S_simd___P32_ S_simd___P32;
#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(S_simd___P16) == 16, "simd P16 layout");
_Static_assert(sizeof(S_simd___P32) == 32, "simd P32 layout");
#endif

#if defined(__GNUC__) || defined(__clang__)
typedef unsigned char simdx_v16 __attribute__((vector_size(16)));
typedef unsigned char simdx_v32 __attribute__((vector_size(32)));
#define SIMDX_HAS_VEC 1
#else
#define SIMDX_HAS_VEC 0
#endif

#if !defined(__AVX2__) && !defined(__SSE2__) && !defined(__ARM_NEON) && !defined(__aarch64__)
static uint32_t simdx_cmp_scalar(const void *ap, const void *bp, int n, int op) {
    const unsigned char *a = (const unsigned char *)ap;
    const unsigned char *b = (const unsigned char *)bp;
    uint32_t m = 0;
    for (int i = 0; i < n; i++) {
        unsigned av = a[i], bv = b[i];
        int ok = (op == 0) ? (av == bv) : (op == 1) ? (av < bv) : (av > bv);
        if (ok) m |= (uint32_t)1u << i;
    }
    return m;
}
#endif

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
static __m128i simdx_p16_load(S_simd___P16 a) {
    __m128i v;
    memcpy(&v, &a, sizeof v);
    return v;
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
static __m256i simdx_p32_load(S_simd___P32 a) {
    __m256i v;
    memcpy(&v, &a, sizeof v);
    return v;
}
#endif

uint16_t simdx_u8x16_cmpeq(S_simd___P16 a, S_simd___P16 b) {
#if defined(__AVX2__) || defined(__SSE2__)
    return (uint16_t)(unsigned)_mm_movemask_epi8(
        _mm_cmpeq_epi8(simdx_p16_load(a), simdx_p16_load(b)));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vceqq_u8(vld1q_u8((const unsigned char *)&a),
                                    vld1q_u8((const unsigned char *)&b)));
#else
    return (uint16_t)simdx_cmp_scalar(&a, &b, 16, 0);
#endif
}

uint16_t simdx_u8x16_cmplt(S_simd___P16 a, S_simd___P16 b) {
#if defined(__AVX2__) || defined(__SSE2__)
    return (uint16_t)(unsigned)_mm_movemask_epi8(
        simdx_lt_epu8_128(simdx_p16_load(a), simdx_p16_load(b)));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vcgtq_u8(vld1q_u8((const unsigned char *)&b),
                                     vld1q_u8((const unsigned char *)&a)));
#else
    return (uint16_t)simdx_cmp_scalar(&a, &b, 16, 1);
#endif
}

uint16_t simdx_u8x16_cmpgt(S_simd___P16 a, S_simd___P16 b) {
#if defined(__AVX2__) || defined(__SSE2__)
    return (uint16_t)(unsigned)_mm_movemask_epi8(
        simdx_gt_epu8_128(simdx_p16_load(a), simdx_p16_load(b)));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    return simdx_neon_mask16(vcgtq_u8(vld1q_u8((const unsigned char *)&a),
                                     vld1q_u8((const unsigned char *)&b)));
#else
    return (uint16_t)simdx_cmp_scalar(&a, &b, 16, 2);
#endif
}

uint32_t simdx_u8x32_cmpeq(S_simd___P32 a, S_simd___P32 b) {
#if defined(__AVX2__)
    return (uint32_t)(unsigned)_mm256_movemask_epi8(
        _mm256_cmpeq_epi8(simdx_p32_load(a), simdx_p32_load(b)));
#elif defined(__SSE2__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)pa),
        _mm_loadu_si128((const __m128i *)(const void *)pb)));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)(pa + 16)),
        _mm_loadu_si128((const __m128i *)(const void *)(pb + 16))));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = simdx_neon_mask16(vceqq_u8(vld1q_u8(pa), vld1q_u8(pb)));
    uint32_t m1 = simdx_neon_mask16(vceqq_u8(vld1q_u8(pa + 16), vld1q_u8(pb + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(&a, &b, 32, 0);
#endif
}

uint32_t simdx_u8x32_cmplt(S_simd___P32 a, S_simd___P32 b) {
#if defined(__AVX2__)
    return (uint32_t)(unsigned)_mm256_movemask_epi8(
        simdx_lt_epu8_256(simdx_p32_load(a), simdx_p32_load(b)));
#elif defined(__SSE2__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_lt_epu8_128(
        _mm_loadu_si128((const __m128i *)(const void *)pa),
        _mm_loadu_si128((const __m128i *)(const void *)pb)));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_lt_epu8_128(
        _mm_loadu_si128((const __m128i *)(const void *)(pa + 16)),
        _mm_loadu_si128((const __m128i *)(const void *)(pb + 16))));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(pb), vld1q_u8(pa)));
    uint32_t m1 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(pb + 16), vld1q_u8(pa + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(&a, &b, 32, 1);
#endif
}

uint32_t simdx_u8x32_cmpgt(S_simd___P32 a, S_simd___P32 b) {
#if defined(__AVX2__)
    return (uint32_t)(unsigned)_mm256_movemask_epi8(
        simdx_gt_epu8_256(simdx_p32_load(a), simdx_p32_load(b)));
#elif defined(__SSE2__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_gt_epu8_128(
        _mm_loadu_si128((const __m128i *)(const void *)pa),
        _mm_loadu_si128((const __m128i *)(const void *)pb)));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(simdx_gt_epu8_128(
        _mm_loadu_si128((const __m128i *)(const void *)(pa + 16)),
        _mm_loadu_si128((const __m128i *)(const void *)(pb + 16))));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    uint32_t m0 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(pa), vld1q_u8(pb)));
    uint32_t m1 = simdx_neon_mask16(vcgtq_u8(vld1q_u8(pa + 16), vld1q_u8(pb + 16)));
    return m0 | (m1 << 16);
#else
    return simdx_cmp_scalar(&a, &b, 32, 2);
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

uint16_t simdx_u8x16_movemask(S_simd___P16 a) {
#if defined(__AVX2__) || defined(__SSE2__)
    return (uint16_t)(unsigned)_mm_movemask_epi8(simdx_p16_load(a));
#elif defined(__ARM_NEON) || defined(__aarch64__)
    uint8x16_t v = vld1q_u8((const unsigned char *)&a);
    return simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(v), vdupq_n_s8(0)));
#else
    const unsigned char *p = (const unsigned char *)&a;
    uint16_t m = 0;
    for (int i = 0; i < 16; i++)
        if (p[i] & 0x80u) m = (uint16_t)(m | (uint16_t)(1u << i));
    return m;
#endif
}

uint32_t simdx_u8x32_movemask(S_simd___P32 a) {
#if defined(__AVX2__)
    return (uint32_t)(unsigned)_mm256_movemask_epi8(simdx_p32_load(a));
#elif defined(__SSE2__)
    const unsigned char *p = (const unsigned char *)&a;
    uint32_t m0 = (uint32_t)(unsigned)_mm_movemask_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)p));
    uint32_t m1 = (uint32_t)(unsigned)_mm_movemask_epi8(
        _mm_loadu_si128((const __m128i *)(const void *)(p + 16)));
    return m0 | (m1 << 16);
#elif defined(__ARM_NEON) || defined(__aarch64__)
    const unsigned char *p = (const unsigned char *)&a;
    uint32_t m0 = simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(vld1q_u8(p)), vdupq_n_s8(0)));
    uint32_t m1 = simdx_neon_mask16(vcltq_s8(vreinterpretq_s8_u8(vld1q_u8(p + 16)), vdupq_n_s8(0)));
    return m0 | (m1 << 16);
#else
    const unsigned char *p = (const unsigned char *)&a;
    uint32_t m = 0;
    for (int i = 0; i < 32; i++)
        if (p[i] & 0x80u) m |= (uint32_t)1u << i;
    return m;
#endif
}

#if SIMDX_HAS_VEC
#define SIMDX_BIT_RAW16(NAME, OP) \
static S_simd___P16 simdx_bit16_##NAME(S_simd___P16 a, S_simd___P16 b) { \
    simdx_v16 va, vb, vr; \
    memcpy(&va, &a, 16); memcpy(&vb, &b, 16); \
    vr = va OP vb; \
    S_simd___P16 r; memcpy(&r, &vr, 16); return r; \
}
#define SIMDX_BIT_RAW32(NAME, OP) \
static S_simd___P32 simdx_bit32_##NAME(S_simd___P32 a, S_simd___P32 b) { \
    simdx_v32 va, vb, vr; \
    memcpy(&va, &a, 32); memcpy(&vb, &b, 32); \
    vr = va OP vb; \
    S_simd___P32 r; memcpy(&r, &vr, 32); return r; \
}
#else
#define SIMDX_BIT_RAW16(NAME, OP) \
static S_simd___P16 simdx_bit16_##NAME(S_simd___P16 a, S_simd___P16 b) { \
    const unsigned char *pa = (const unsigned char *)&a; \
    const unsigned char *pb = (const unsigned char *)&b; \
    unsigned char r[16]; \
    for (int i = 0; i < 16; i++) r[i] = (unsigned char)(pa[i] OP pb[i]); \
    S_simd___P16 o; memcpy(&o, r, 16); return o; \
}
#define SIMDX_BIT_RAW32(NAME, OP) \
static S_simd___P32 simdx_bit32_##NAME(S_simd___P32 a, S_simd___P32 b) { \
    const unsigned char *pa = (const unsigned char *)&a; \
    const unsigned char *pb = (const unsigned char *)&b; \
    unsigned char r[32]; \
    for (int i = 0; i < 32; i++) r[i] = (unsigned char)(pa[i] OP pb[i]); \
    S_simd___P32 o; memcpy(&o, r, 32); return o; \
}
#endif

SIMDX_BIT_RAW16(and, &)
SIMDX_BIT_RAW16(or, |)
SIMDX_BIT_RAW16(xor, ^)
SIMDX_BIT_RAW32(and, &)
SIMDX_BIT_RAW32(or, |)
SIMDX_BIT_RAW32(xor, ^)

S_simd___P16 simdx_u8x16_bit_and(S_simd___P16 a, S_simd___P16 b) { return simdx_bit16_and(a, b); }
S_simd___P16 simdx_u8x16_bit_or(S_simd___P16 a, S_simd___P16 b) { return simdx_bit16_or(a, b); }
S_simd___P16 simdx_u8x16_bit_xor(S_simd___P16 a, S_simd___P16 b) { return simdx_bit16_xor(a, b); }
S_simd___P32 simdx_u8x32_bit_and(S_simd___P32 a, S_simd___P32 b) { return simdx_bit32_and(a, b); }
S_simd___P32 simdx_u8x32_bit_or(S_simd___P32 a, S_simd___P32 b) { return simdx_bit32_or(a, b); }
S_simd___P32 simdx_u8x32_bit_xor(S_simd___P32 a, S_simd___P32 b) { return simdx_bit32_xor(a, b); }

S_simd___P16 simdx_u8x16_bit_not(S_simd___P16 a) {
    S_simd___P16 r;
    unsigned char *pr = (unsigned char *)&r;
    const unsigned char *pa = (const unsigned char *)&a;
#if SIMDX_HAS_VEC
    simdx_v16 va, vr;
    memcpy(&va, &a, 16);
    vr = ~va;
    memcpy(pr, &vr, 16);
#else
    for (int i = 0; i < 16; i++) pr[i] = (unsigned char)~pa[i];
#endif
    (void)pa;
    return r;
}

S_simd___P32 simdx_u8x32_bit_not(S_simd___P32 a) {
    S_simd___P32 r;
    unsigned char *pr = (unsigned char *)&r;
    const unsigned char *pa = (const unsigned char *)&a;
#if SIMDX_HAS_VEC
    simdx_v32 va, vr;
    memcpy(&va, &a, 32);
    vr = ~va;
    memcpy(pr, &vr, 32);
#else
    for (int i = 0; i < 32; i++) pr[i] = (unsigned char)~pa[i];
#endif
    (void)pa;
    return r;
}

S_simd___P16 simdx_u8x16_select(uint16_t mask, S_simd___P16 a, S_simd___P16 b) {
    unsigned char m[16];
    for (int i = 0; i < 16; i++)
        m[i] = (unsigned char)(((mask >> i) & 1u) ? 0xFFu : 0u);
#if SIMDX_HAS_VEC
    simdx_v16 va, vb, vm, vr;
    memcpy(&va, &a, 16); memcpy(&vb, &b, 16); memcpy(&vm, m, 16);
    vr = (vm & va) | (~vm & vb);
    S_simd___P16 r; memcpy(&r, &vr, 16); return r;
#else
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    unsigned char r[16];
    for (int i = 0; i < 16; i++) r[i] = m[i] ? pa[i] : pb[i];
    S_simd___P16 o; memcpy(&o, r, 16); return o;
#endif
}

S_simd___P32 simdx_u8x32_select(uint32_t mask, S_simd___P32 a, S_simd___P32 b) {
    unsigned char m[32];
    for (int i = 0; i < 32; i++)
        m[i] = (unsigned char)(((mask >> i) & 1u) ? 0xFFu : 0u);
#if SIMDX_HAS_VEC
    simdx_v32 va, vb, vm, vr;
    memcpy(&va, &a, 32); memcpy(&vb, &b, 32); memcpy(&vm, m, 32);
    vr = (vm & va) | (~vm & vb);
    S_simd___P32 r; memcpy(&r, &vr, 32); return r;
#else
    const unsigned char *pa = (const unsigned char *)&a;
    const unsigned char *pb = (const unsigned char *)&b;
    unsigned char r[32];
    for (int i = 0; i < 32; i++) r[i] = m[i] ? pa[i] : pb[i];
    S_simd___P32 o; memcpy(&o, r, 32); return o;
#endif
}

S_simd___P16 simdx_u8x16_swizzle(S_simd___P16 v, S_simd___P16 idx) {
    const unsigned char *pv = (const unsigned char *)&v;
    const unsigned char *pi = (const unsigned char *)&idx;
    unsigned char r[16];
#if defined(__SSSE3__) || defined(__AVX2__)
    __m128i vv = _mm_loadu_si128((const __m128i *)(const void *)pv);
    __m128i ii = _mm_and_si128(
        _mm_loadu_si128((const __m128i *)(const void *)pi),
        _mm_set1_epi8(15));
    __m128i rr = _mm_shuffle_epi8(vv, ii);
    _mm_storeu_si128((__m128i *)(void *)r, rr);
#elif defined(__aarch64__)
    uint8x16_t vv = vld1q_u8(pv);
    uint8x16_t ii = vandq_u8(vld1q_u8(pi), vdupq_n_u8(15));
    vst1q_u8(r, vqtbl1q_u8(vv, ii));
#else
    for (int i = 0; i < 16; i++) r[i] = pv[pi[i] & 15u];
#endif
    S_simd___P16 o; memcpy(&o, r, 16); return o;
}

S_simd___P32 simdx_u8x32_swizzle(S_simd___P32 v, S_simd___P32 idx) {
    const unsigned char *pv = (const unsigned char *)&v;
    const unsigned char *pi = (const unsigned char *)&idx;
    unsigned char r[32];
    for (int i = 0; i < 32; i++) r[i] = pv[pi[i] & 31u];
    S_simd___P32 o; memcpy(&o, r, 32); return o;
}
