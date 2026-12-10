/* Minimal local zlib.h definitions for vendored contrib/infback9 (Deflate64).
 * Removes any compile- or link-time dependency on system libz. */
#ifndef TYCHO_LOCAL_ZLIB_H
#define TYCHO_LOCAL_ZLIB_H

#include <stddef.h>

#define ZLIB_VERSION "1.3.1"
#define ZEXTERN extern
#define ZEXPORT
#define FAR
#define OF(args) args
#define z_const const
#define Z_NULL 0

#define Z_OK            0
#define Z_STREAM_END    1
#define Z_NEED_DICT     2
#define Z_ERRNO        (-1)
#define Z_STREAM_ERROR (-2)
#define Z_DATA_ERROR   (-3)
#define Z_MEM_ERROR    (-4)
#define Z_BUF_ERROR    (-5)
#define Z_VERSION_ERROR (-6)

typedef unsigned char Byte;
typedef Byte FAR Bytef;
typedef unsigned int uInt;
typedef unsigned long uLong;
typedef void FAR *voidpf;
typedef void *voidp;
typedef char FAR charf;
typedef int FAR intf;
typedef uInt FAR uIntf;
typedef uLong FAR uLongf;
typedef long z_off_t;

typedef voidpf (*alloc_func)(voidpf opaque, uInt items, uInt size);
typedef void (*free_func)(voidpf opaque, voidpf address);
typedef unsigned (*in_func)(void FAR *, z_const unsigned char FAR * FAR *);
typedef int (*out_func)(void FAR *, unsigned char FAR *, unsigned);

struct internal_state;

typedef struct z_stream_s {
    z_const Bytef *next_in;
    uInt avail_in;
    uLong total_in;
    Bytef *next_out;
    uInt avail_out;
    uLong total_out;
    z_const char *msg;
    struct internal_state FAR *state;
    alloc_func zalloc;
    free_func zfree;
    voidpf opaque;
    int data_type;
    uLong adler;
    uLong reserved;
} z_stream;

typedef z_stream FAR *z_streamp;

#endif
