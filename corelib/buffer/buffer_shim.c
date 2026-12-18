/* core:buffer shim -- zero-copy memcpy at the explicit FFI `ptr` boundary
 * (GPU mapped staging buffers, DMA rings, and readback pointers). */
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "../tycho.h"

tycho_int bufx_copy_bytes_to_ptr(void *dst, tycho_int off, const unsigned char *src, tycho_int len) {
    if (!dst || off < 0 || len < 0) return -1;
    if (len == 0) return 0;
    if (!src) return -1;
    memcpy((unsigned char *)dst + (size_t)off, src, (size_t)len);
    return len;
}

tycho_int bufx_copy_u8s_to_ptr(void *dst, tycho_int off, const uint8_t *src, tycho_int len) {
    if (!dst || off < 0 || len < 0) return -1;
    if (len == 0) return 0;
    if (!src) return -1;
    memcpy((unsigned char *)dst + (size_t)off, src, (size_t)len);
    return len;
}

tycho_int bufx_copy_f32s_to_ptr(void *dst, tycho_int off, const float *src, tycho_int len) {
    if (!dst || off < 0 || len < 0) return -1;
    if (len == 0) return 0;
    if (!src) return -1;
    size_t nbytes = (size_t)len * sizeof(float);
    memcpy((unsigned char *)dst + (size_t)off, src, nbytes);
    return (tycho_int)nbytes;
}

tycho_int bufx_copy_u32s_to_ptr(void *dst, tycho_int off, const uint32_t *src, tycho_int len) {
    if (!dst || off < 0 || len < 0) return -1;
    if (len == 0) return 0;
    if (!src) return -1;
    size_t nbytes = (size_t)len * sizeof(uint32_t);
    memcpy((unsigned char *)dst + (size_t)off, src, nbytes);
    return (tycho_int)nbytes;
}

void bufx_copy_from_ptr(void *src, tycho_int off, tycho_int n,
                        unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    if (!src || off < 0 || n <= 0) return;
    unsigned char *buf = malloc((size_t)n);
    if (!buf) return;
    memcpy(buf, (const unsigned char *)src + (size_t)off, (size_t)n);
    *out = buf;
    *outlen = n;
}
