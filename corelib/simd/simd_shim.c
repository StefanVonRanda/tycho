/* core:simd shim -- byte scanning/counting/equality: libc SIMD memchr/memcmp
 * plus explicit SSE2/AVX2/NEON counting loops with a scalar tail. */
#include <string.h>
#include <stdint.h>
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
