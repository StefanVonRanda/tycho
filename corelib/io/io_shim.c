/* core:io shim -- a bounded-memory streaming line reader over libc getline(3).
 *
 * read_lines() slurps a whole file into an array; this reads ONE line at a time
 * into a single reused buffer, so peak memory is O(longest line), not O(file).
 * The getline buffer is Tycho's to copy at the FFI boundary (arena-copied before
 * the next call overwrites it). Fail-closed: an unopenable path yields a null
 * handle; a read past EOF or on error yields NULL (-> None), never a partial or
 * stale line. Pure libc -- no external dependency, no `deps` file.
 */
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE          /* glibc: expose getline + ssize_t */
#endif
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <sys/stat.h>            /* stat(2) + S_ISDIR -- iox_stat_kind */
#include <dirent.h>             /* opendir(3) -- iox_dir_probe */
#include <fcntl.h>               /* open(2) + O_RDONLY -- iox_read_at */
#include <unistd.h>              /* pread(2) + close(2) -- iox_read_at */
#ifndef _WIN32
#include <sys/file.h>             /* flock(2) -- process-lifetime database locks */
#include <sys/mman.h>             /* mmap(2) -- read-only file mapping */
#endif
/* Every open(2) below MUST carry this. The MSVCRT open() defaults to TEXT
 * mode, which turns \n into \r\n on write and back on read -- on the byte
 * offsets iox_read_at/iox_write_at exist to address, that silently shifts
 * every byte after the first newline in a page and hands back a structure
 * whose string slots decode as NULL. It corrupted the tycho-kv B+ tree store
 * (same file size, contents shifted one byte from the first \n onward) and
 * crashed the next open of that store in tycho_str_copy(s=0x0). The fopen
 * calls in this file already say "rb"/"wb"; open(2) had no such marker.
 * POSIX has no text mode, so the flag does not exist there and is 0. */
#ifndef O_BINARY
#define O_BINARY 0
#endif

/* Flush the process stdout buffer. print/println are stdio-backed and can sit
 * in the buffer while a pipe reader waits; this is the explicit hand-off. */
int64_t iox_flush_stdout(void) { return fflush(stdout) == 0 ? 1 : 0; }
#ifdef _WIN32
#include <windows.h>           /* GetFileAttributesExA -- the UTC file time */
#include <io.h>                 /* _lseeki64 -- the pread/pwrite stand-ins */
#include <direct.h>             /* _mkdir -- the one-arg Windows mkdir */
#include <sys/utime.h>          /* _utime + struct _utimbuf -- iox_set_mtime */
#include <fcntl.h>              /* O_RDWR/O_CREAT are the same, but keep _O_BINARY honest */
/* mingw-w64 has none of getline(3)/pread(2)/pwrite(2) and a one-arg mkdir.
 * The getline stand-in is fgets-free: read one byte at a time into a doubling
 * buffer, strip the trailing newline (and a preceding \r -- the CRLF
 * convention). pread/pwrite keep the contract "read/write at an absolute
 * offset without disturbing the file position" via _lseeki64 + save/restore. */
static ssize_t ty_getline(char **bufp, size_t *capp, FILE *f) {
    size_t n = 0;
    for (;;) {
        if (n + 2 > *capp) {
            size_t nc = *capp ? *capp * 2 : 256;
            char *nb = realloc(*bufp, nc);
            if (!nb) return -1;               /* fail closed: caller sees EOF */
            *bufp = nb; *capp = nc;
        }
        int c = fgetc(f);
        if (c == EOF) { if (n == 0) return -1; (*bufp)[n] = '\0'; return (ssize_t)n; }
        if (c == '\n') { if (n > 0 && (*bufp)[n-1] == '\r') n--; (*bufp)[n] = '\0'; return (ssize_t)n; }
        (*bufp)[n++] = (char)c;
    }
}
static ssize_t ty_pread(int fd, void *buf, size_t n, long long off) {
    long long pos = _lseeki64(fd, 0, SEEK_CUR);
    if (pos < 0) return -1;
    if (_lseeki64(fd, off, SEEK_SET) < 0) return -1;
    ssize_t r = read(fd, buf, n);
    _lseeki64(fd, pos, SEEK_SET);
    return r;
}
static ssize_t ty_pwrite(int fd, const void *buf, size_t n, long long off) {
    long long pos = _lseeki64(fd, 0, SEEK_CUR);
    if (pos < 0) return -1;
    if (_lseeki64(fd, off, SEEK_SET) < 0) return -1;
    ssize_t r = write(fd, buf, n);
    _lseeki64(fd, pos, SEEK_SET);
    return r;
}
#define getline(b, c, f)  ty_getline((b), (c), (f))
#define pread(fd, b, n, o)  ty_pread((fd), (b), (n), (o))
#define pwrite(fd, b, n, o) ty_pwrite((fd), (b), (n), (o))
#define mkdir(p, m) _mkdir(p)   /* mingw's mkdir takes one argument */
#endif
#include "../tycho.h"

#define TY_RF_MISS 0
#define TY_RF_OK   1
#define TY_RF_DIR  2
#define TY_RF_ERR  3
#define TY_FS_EXISTS 4

/* tycho_rt.c's env-gated memfs (TYCHO_MEMFS=1); the runtime is linked into
 * every emitted binary, beside this shim. get: 1 hit (*out is a malloc'd
 * copy the caller frees), 0 miss, -1 out of memory. */
extern int tycho_memfs_enabled(void);
extern int tycho_memfs_get(const char *path, unsigned char **out, tycho_int *len);
extern int tycho_memfs_put(const char *path, const unsigned char *data, tycho_int len);
extern int tycho_memfs_read_file(const char *path, unsigned char **out, tycho_int *outlen);
extern int tycho_memfs_write_file(const char *path, const unsigned char *data, tycho_int datalen);
extern int tycho_memfs_write_at(const char *path, tycho_int off, const unsigned char *data, tycho_int datalen);
extern int tycho_memfs_append(const char *path, const unsigned char *data, tycho_int datalen);
extern int tycho_memfs_read_at(const char *path, tycho_int off, tycho_int n, unsigned char **out, tycho_int *outlen);
extern int tycho_memfs_stat_kind(const char *path);
extern int tycho_memfs_dir_probe(const char *path);
extern int tycho_memfs_stat_mtime(const char *path, tycho_int *mtime);
extern int tycho_memfs_set_mtime(const char *path, tycho_int mtime);
extern int tycho_memfs_stat_size(const char *path, tycho_int *size);
extern int tycho_memfs_stat_info(const char *path, tycho_int follow, tycho_int *kind,
                                 tycho_int *size, tycho_int *mtime, tycho_int *inode, tycho_int *device);
extern int tycho_memfs_same_file(const char *a, const char *b, tycho_int *same);
extern int tycho_memfs_make_dir(const char *path);
extern int tycho_memfs_remove(const char *path);
extern int tycho_memfs_rename(const char *src, const char *dst);
extern int tycho_memfs_copy_file(const char *src, const char *dst);
extern int tycho_memfs_symlink(const char *target, const char *linkp);
extern int tycho_memfs_read_link(const char *path, unsigned char **out, tycho_int *outlen);
extern int tycho_memfs_sync(const char *path);
extern int tycho_memfs_lock(const char *path);


typedef struct {
    FILE *f;
    char *buf;
    size_t cap;
    unsigned char *mem;
    tycho_int mem_len;
    tycho_int mem_pos;
} IoLines;

void *iox_open_lines(const char *path) {
    if (tycho_memfs_enabled()) {
        unsigned char *mem = NULL; tycho_int mem_len = 0;
        if (tycho_memfs_read_file(path, &mem, &mem_len) != TY_RF_OK) return NULL;
        IoLines *r = calloc(1, sizeof *r);
        if (!r) { free(mem); return NULL; }
        r->mem = mem; r->mem_len = mem_len; r->mem_pos = 0;
        return r;
    }
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;                             /* fail closed: cannot open */
    struct stat st;
    if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) {  /* glibc fopen opens directories */
        fclose(f);
        return NULL;
    }
    IoLines *r = calloc(1, sizeof *r);
    if (!r) { fclose(f); return NULL; }
    r->f = f;
    return r;
}

/* The next line, WITHOUT its trailing '\n' (and a preceding '\r' if present), or
 * NULL at end of file / error. The pointer is valid only until the next call or
 * close_lines -- Tycho arena-copies it immediately at the FFI boundary. An empty
 * line returns "" (a non-NULL empty string), distinct from EOF's NULL. */
void iox_read_line(void *p, tycho_int *status, const unsigned char **out, tycho_int *outlen) {
    *status = 0; *out = NULL; *outlen = 0;
    if (!p) return;
    IoLines *r = p;
    ssize_t n;
    if (!r->f) {
        if (r->mem_pos >= r->mem_len) return;
        tycho_int start = r->mem_pos, end = start;
        while (end < r->mem_len && r->mem[end] != '\n') end++;
        r->mem_pos = end < r->mem_len ? end + 1 : end;
        while (end > start && (r->mem[end - 1] == '\n' || r->mem[end - 1] == '\r')) end--;
        n = (ssize_t)(end - start);
        if (n > 0) {
            char *nb = realloc(r->buf, (size_t)n + 1);
            if (!nb) { *status = -1; return; }
            r->buf = nb; r->cap = (size_t)n + 1;
            memcpy(r->buf, r->mem + start, (size_t)n);
            r->buf[n] = '\0';
        } else if (!r->buf) {
            r->buf = calloc(1, 1);
            if (!r->buf) { *status = -1; return; }
            r->cap = 1;
        } else r->buf[0] = '\0';
    } else {
        n = getline(&r->buf, &r->cap, r->f);
        if (n < 0) return;                               /* EOF or read error */
        while (n > 0 && (r->buf[n - 1] == '\n' || r->buf[n - 1] == '\r'))
            r->buf[--n] = '\0';
    }
    unsigned char *copy = malloc(n > 0 ? (size_t)n : 1);
    if (!copy) { *status = -1; return; }
    if (n > 0) memcpy(copy, r->buf, (size_t)n);
    *status = 1; *out = copy; *outlen = (tycho_int)n;
}

void iox_close_lines(void *p) {
    if (!p) return;
    IoLines *r = p;
    if (r->f) fclose(r->f);                          /* fclose exactly once */
    free(r->buf);
    free(r->mem);
    free(r);
}

static tycho_int ty_rf_errno(const char *path);


/* core:io's database lock is intentionally process-lifetime: tycho-db opens
 * exactly one store per process, and the kernel releases the lock on exit. */
static char *ty_io_lock_path = NULL;
#ifdef _WIN32
static HANDLE ty_io_lock_handle = INVALID_HANDLE_VALUE;
static OVERLAPPED ty_io_lock_overlapped;
#else
static int ty_io_lock_fd = -1;
#endif

tycho_int iox_lock_exclusive(const char *path) {
    if (ty_io_lock_path) return strcmp(ty_io_lock_path, path) == 0 ? TY_RF_OK : TY_RF_ERR;
    size_t n = strlen(path);
    char *saved = malloc(n + 1);
    if (!saved) return TY_RF_ERR;
    memcpy(saved, path, n + 1);
    if (tycho_memfs_enabled()) {
        tycho_int st = tycho_memfs_lock(path);
        if (st != TY_RF_OK) { free(saved); return st; }
        ty_io_lock_path = saved;
        return TY_RF_OK;
    }
#ifdef _WIN32
    HANDLE h = CreateFileA(path, GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD e = GetLastError();
        free(saved);
        if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) return TY_RF_MISS;
        return TY_RF_ERR;
    }
    memset(&ty_io_lock_overlapped, 0, sizeof ty_io_lock_overlapped);
    if (!LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
                    0, MAXDWORD, MAXDWORD, &ty_io_lock_overlapped)) {
        DWORD e = GetLastError();
        CloseHandle(h); free(saved);
        return e == ERROR_LOCK_VIOLATION ? TY_FS_EXISTS : TY_RF_ERR;
    }
    ty_io_lock_handle = h;
#else
    int flags = O_RDWR | O_CREAT | O_BINARY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags, 0600);
    if (fd < 0) { tycho_int st = ty_rf_errno(path); free(saved); return st; }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int e = errno;
        close(fd);
        free(saved);
        if (e == EWOULDBLOCK || e == EAGAIN) return TY_FS_EXISTS;
        return TY_RF_ERR;
    }
    ty_io_lock_fd = fd;
#endif
    ty_io_lock_path = saved;
    return TY_RF_OK;
}

/* Map a failed fopen/fread errno onto the status codes above. `path` lets a
 * failure that the platform refuses to classify be asked of the kernel: on
 * Windows, fopen/open of a DIRECTORY fails with EACCES (not POSIX's EISDIR),
 * so an EACCES is re-checked by stat -- a directory is TY_RF_DIR, anything
 * else stays a real permission/other error. */
static tycho_int ty_rf_errno(const char *path) {
    if (errno == ENOENT || errno == ENOTDIR) return TY_RF_MISS;
    if (errno == EISDIR) return TY_RF_DIR;
    if (errno == EACCES && path) {
        struct stat st;
        if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) return TY_RF_DIR;
    }
    return TY_RF_ERR;
}

void iox_read_link(const char *path, tycho_int *status,
                   unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_read_link(path, out, outlen);
        return;
    }
#ifndef _WIN32
    struct stat st;
    errno = 0;
    if (lstat(path, &st) != 0) { *status = ty_rf_errno(path); return; }
    if (!S_ISLNK(st.st_mode)) return;
    size_t cap = st.st_size > 0 ? (size_t)st.st_size + 1 : 4096;
    if (cap < 256) cap = 256;
    for (int tries = 0; tries < 8; tries += 1) {
        char *buf = malloc(cap);
        if (!buf) return;
        ssize_t n;
        do { n = readlink(path, buf, cap - 1); } while (n < 0 && errno == EINTR);
        if (n < 0) { free(buf); *status = ty_rf_errno(path); return; }
        if ((size_t)n < cap - 1) {
            buf[n] = 0;
            *out = (unsigned char *)buf;
            *outlen = (tycho_int)n;
            *status = TY_RF_OK;
            return;
        }
        free(buf);
        if (cap > (1u << 20)) return;
        cap *= 2;
    }
#else
    DWORD attrs = GetFileAttributesA(path);
    if (attrs == INVALID_FILE_ATTRIBUTES) {
        DWORD e = GetLastError();
        if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *status = TY_RF_MISS;
        return;
    }
    /* An existing reparse point: its target is not exposed as a string. */
    (void)attrs;
#endif
}

void iox_read_stdin(tycho_int *status, unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
#endif
    size_t cap = 4096, len = 0;
    unsigned char *buf = malloc(cap);
    if (!buf) return;
    for (;;) {
        if (len == cap) {
            size_t nc = cap * 2;
            unsigned char *nb = realloc(buf, nc);
            if (!nb) { free(buf); return; }
            buf = nb; cap = nc;
        }
#ifdef _WIN32
        int n = _read(0, buf + len, (unsigned int)(cap - len));
#else
        ssize_t n = read(0, buf + len, cap - len);
#endif
        if (n < 0) {
            if (errno == EINTR) continue;              /* a signal, not a failure */
            free(buf);
            return;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    buf[len] = 0;
    *out = buf;
    *outlen = (tycho_int)len;
    *status = TY_RF_OK;
}

void iox_read_file(const char *path, tycho_int *status,
                   unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_read_file(path, out, outlen);
        return;
    }
    errno = 0;
    FILE *f = fopen(path, "rb");
    if (!f) { *status = ty_rf_errno(path); return; }      /* fail closed: empty result */
    /* Size the buffer from fstat, so a whole-file read costs ONE allocation and
     * no memcpy. The doubling below still runs -- a pipe, a /proc file or a file
     * that grew under us all report 0 or too little -- but it is the fallback,
     * not the normal path. cap is size+1 because the loop exits on a short
     * fread, and a buffer exactly the file's length would grow once to notice
     * EOF, copying every byte to learn nothing. */
    size_t cap = 4096, len = 0, n;
    struct stat rst;
    if (fstat(fileno(f), &rst) == 0 && S_ISREG(rst.st_mode) && rst.st_size > 0)
        cap = (size_t)rst.st_size + 1;
    unsigned char *buf = malloc(cap);
    if (!buf) { fclose(f); return; }
    errno = 0;
    while ((n = fread(buf + len, 1, cap - len, f)) > 0) {
        len += n;
        if (len == cap) {
            size_t nc = cap * 2;
            unsigned char *nb = realloc(buf, nc);
            if (!nb) { free(buf); fclose(f); return; }   /* fail closed */
            buf = nb; cap = nc;
        }
    }
    if (ferror(f)) {                                 /* a directory reaches here on glibc */
        *status = ty_rf_errno(path);
        free(buf);
        fclose(f);
        return;
    }
    fclose(f);
    *out = buf;
    *outlen = (tycho_int)len;
    *status = TY_RF_OK;
}

void iox_read_at(const char *path, tycho_int off, tycho_int n, tycho_int *status,
                 unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
    if (off < 0 || n < 0) return;                    /* fail closed, before open(2) */
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_read_at(path, off, n, out, outlen);
        return;
    }
    errno = 0;
    int fd = open(path, O_RDONLY | O_BINARY);
    if (fd < 0) { *status = ty_rf_errno(path); return; }
    struct stat st;
    if (fstat(fd, &st) != 0) { *status = ty_rf_errno(path); close(fd); return; }
    if (S_ISDIR(st.st_mode)) { *status = TY_RF_DIR; close(fd); return; }
    if (!S_ISREG(st.st_mode)) { close(fd); return; }  /* fifo/socket/device: TY_RF_ERR */
    tycho_int size = (tycho_int)st.st_size;
    if (off >= size) { *status = TY_RF_OK; close(fd); return; }   /* past EOF: 0 bytes, Ok */
    tycho_int avail = size - off;
    tycho_int want = n < avail ? n : avail;           /* bounded by the FILE, not by n */
    if (want == 0) { *status = TY_RF_OK; close(fd); return; }     /* n == 0: Ok, empty */
    unsigned char *buf = malloc((size_t)want);
    if (!buf) { close(fd); return; }                  /* fail closed: *out stays NULL */
    tycho_int got = 0;
    while (got < want) {
        ssize_t r = pread(fd, buf + got, (size_t)(want - got), (off_t)(off + got));
        if (r < 0) {
            if (errno == EINTR) continue;             /* a signal, not a failure */
            *status = ty_rf_errno(path);
            free(buf);
            close(fd);
            return;
        }
        if (r == 0) break;      /* the file shrank under us -- a short read, still Ok */
        got += (tycho_int)r;
    }
    close(fd);
    *out = buf;
    *outlen = got;
    *status = TY_RF_OK;
}

tycho_int iox_stat_kind(const char *path) {
    if (tycho_memfs_enabled()) return tycho_memfs_stat_kind(path);
    struct stat st;
    errno = 0;
    if (stat(path, &st) != 0) return ty_rf_errno(path);   /* ENOENT/ENOTDIR -> MISS */
    return S_ISDIR(st.st_mode) ? TY_RF_DIR : TY_RF_OK;
}

/* Can `path` be READ as a directory? The list_dir builtin hands back an empty
 * array for an unreadable directory and for a genuinely empty one alike, and it
 * has no status channel to tell them apart -- io.list_checked needs one, so the
 * question is asked here instead. Same status space as iox_stat_kind:
 *
 *      TY_RF_DIR  (2)  a directory, and opendir succeeded: the entries are readable
 *      TY_RF_OK   (1)  it exists and is not a directory
 *      TY_RF_MISS (0)  nothing is there
 *      TY_RF_ERR  (3)  it IS a directory and could not be opened (EACCES, ...)
 *
 * The handle is closed again rather than kept: list_dir opens its own, and a
 * cached DIR* would be a second lifetime for corelib to own. The window between
 * the two opens is real and unavoidable from here -- a directory whose mode
 * changes in it lists as empty, which is the pre-existing behaviour, not a new
 * one. */
tycho_int iox_dir_probe(const char *path) {
    tycho_int k = iox_stat_kind(path);
    if (k != TY_RF_DIR) return k;
    if (tycho_memfs_enabled()) return k;
    errno = 0;
    DIR *d = opendir(path);
    if (!d) return TY_RF_ERR;
    closedir(d);
    return TY_RF_DIR;
}

/* The MODIFICATION TIME of `path`, in whole seconds since the UNIX epoch,
 * written through *mtime. The return is the same status code space as
 * iox_stat_kind, minus the kind distinction:
 *
 *      TY_RF_OK   (1)  stat succeeded; *mtime holds the epoch seconds
 *      TY_RF_MISS (0)  no such path (ENOENT/ENOTDIR)
 *      TY_RF_ERR  (3)  it is there and cannot be stat'ed (EACCES, ELOOP, ...)
 *
 * WHY AN OUT-PARAM, AND WHY NOT JUST EXTEND iox_stat_kind. iox_stat_kind above
 * returns a plain scalar because the kind and the failure share one code space.
 * An mtime cannot join that space: it is an ordinary integer, so a file last
 * modified at epoch second 2 would be indistinguishable from TY_RF_DIR. So the
 * payload and the status have to occupy different slots -- the same separation
 * iox_read_file makes, with each half in whichever slot can hold it. There the
 * payload is `bytes`, which must be the return, so the status took the `inout`;
 * here the payload is a scalar, so it takes the `inout` and the status keeps the
 * return and its shared code space intact.
 *
 * A SIBLING, NOT AN EXTRA OUT-PARAM ON iox_stat_kind. Folding mtime into
 * iox_stat_kind would fetch both from one stat(2), but its three callers --
 * io.is_dir, io.exists and iox_make_dir below, which calls it from C -- would
 * each have to pass an mtime they discard, to spare a syscall for a caller that
 * did not ask. The cost of the split is one extra stat(2) for a caller that
 * wants both; a conditional GET that answers 304 wants only this one, and never
 * opens the file at all.
 *
 * WHOLE SECONDS ON PURPOSE. st_mtime is st_mtim.tv_sec on any POSIX.1-2008
 * system and the classic field everywhere else, so this needs no feature macro
 * and no macOS st_mtimespec spelling. The sub-second half (st_mtim.tv_nsec) is
 * deliberately dropped: HTTP-date is whole seconds, datetime.from_unix takes
 * whole seconds, and a second out-param nothing can consume is precision spent
 * on no one. A caller that needs nanoseconds adds a second `inout` here. */
tycho_int iox_stat_mtime(const char *path, tycho_int *mtime) {
    *mtime = 0;
    if (tycho_memfs_enabled()) return tycho_memfs_stat_mtime(path, mtime);
    struct stat st;
    errno = 0;
    if (stat(path, &st) != 0) return ty_rf_errno(path);   /* ENOENT/ENOTDIR -> MISS */
    *mtime = (tycho_int)st.st_mtime;
#ifdef _WIN32
    {
        WIN32_FILE_ATTRIBUTE_DATA fad;
        if (GetFileAttributesExA(path, GetFileExInfoStandard, &fad)) {
            unsigned long long t =
                ((unsigned long long)fad.ftLastWriteTime.dwHighDateTime << 32)
                | fad.ftLastWriteTime.dwLowDateTime;
            *mtime = (tycho_int)((long long)(t / 10000000ULL) - 11644473600LL);
        }
    }
#endif
    return TY_RF_OK;
}

/* SET the modification time of `path` to `mtime` epoch seconds -- the write side
 * of iox_stat_mtime, and the same status code space as it.
 *
 * ATIME IS LEFT ALONE. utimensat's UTIME_OMIT says "do not touch this one", which
 * is why it is used here over utime(2): utime's struct carries both times, so
 * restoring an mtime through it would silently stamp the access time too. Windows
 * has no utimensat, so there the atime is read back and passed through unchanged.
 *
 * A DIRECTORY IS TY_RF_OK, matching iox_stat_mtime and not iox_stat_size: a
 * directory has a modification time, it is the one iox_stat_mtime handed out, and
 * an extractor restoring a tree must be able to give it back. */
tycho_int iox_set_mtime(const char *path, tycho_int mtime) {
    if (tycho_memfs_enabled()) return tycho_memfs_set_mtime(path, mtime);
    errno = 0;
#ifdef _WIN32
    struct stat st;
    struct _utimbuf ub;
    if (stat(path, &st) != 0) return ty_rf_errno(path);
    if (S_ISDIR(st.st_mode)) {
        HANDLE h = CreateFileA(path, FILE_WRITE_ATTRIBUTES,
                               FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (h == INVALID_HANDLE_VALUE) return TY_RF_ERR;
        unsigned long long t = (unsigned long long)mtime * 10000000ULL + 116444736000000000ULL;
        FILETIME ft;
        ft.dwLowDateTime  = (DWORD)(t & 0xFFFFFFFFULL);
        ft.dwHighDateTime = (DWORD)(t >> 32);
        BOOL ok = SetFileTime(h, NULL, NULL, &ft);
        CloseHandle(h);
        return ok ? TY_RF_OK : TY_RF_ERR;
    }
    ub.actime = (time_t)st.st_atime;
    ub.modtime = (time_t)mtime;
    if (_utime(path, &ub) != 0) return ty_rf_errno(path);
#else
    struct timespec ts[2];
    ts[0].tv_sec = 0;             ts[0].tv_nsec = UTIME_OMIT;
    ts[1].tv_sec = (time_t)mtime; ts[1].tv_nsec = 0;
    if (utimensat(AT_FDCWD, path, ts, 0) != 0) return ty_rf_errno(path);
#endif
    return TY_RF_OK;
}

tycho_int iox_stat_size(const char *path, tycho_int *size) {
    *size = 0;
    if (tycho_memfs_enabled()) return tycho_memfs_stat_size(path, size);
    struct stat st;
    errno = 0;
    if (stat(path, &st) != 0) return ty_rf_errno(path);   /* ENOENT/ENOTDIR -> MISS */
    if (S_ISDIR(st.st_mode)) return TY_RF_DIR;
    if (!S_ISREG(st.st_mode)) return TY_RF_ERR;       /* fifo/socket/device: no length */
    *size = (tycho_int)st.st_size;
    return TY_RF_OK;
}

/* The file-kind codes shared with core:io.FileKind. Keep them in the same
 * order as the Tycho enum; the wrapper maps the integer once. */
#define TY_KIND_FILE    0
#define TY_KIND_DIR     1
#define TY_KIND_SYMLINK 2
#define TY_KIND_FIFO    3
#define TY_KIND_SOCKET  4
#define TY_KIND_DEVICE  5
#define TY_KIND_OTHER   6

#ifndef S_ISLNK
#define S_ISLNK(m) 0
#endif
#ifndef S_ISFIFO
#define S_ISFIFO(m) 0
#endif
#ifndef S_ISSOCK
#define S_ISSOCK(m) 0
#endif
#ifndef S_ISCHR
#define S_ISCHR(m) 0
#endif
#ifndef S_ISBLK
#define S_ISBLK(m) 0
#endif

static tycho_int ty_kind_from_mode(unsigned int mode) {
    if (S_ISREG(mode))  return TY_KIND_FILE;
    if (S_ISDIR(mode))  return TY_KIND_DIR;
    if (S_ISLNK(mode))  return TY_KIND_SYMLINK;
    if (S_ISFIFO(mode)) return TY_KIND_FIFO;
    if (S_ISSOCK(mode)) return TY_KIND_SOCKET;
    if (S_ISCHR(mode) || S_ISBLK(mode)) return TY_KIND_DEVICE;
    return TY_KIND_OTHER;
}

#ifdef _WIN32
static tycho_int ty_win_attrs_handle(const char *path, HANDLE *out);
#endif

/* stat/lstat in one call: kind, size, mtime, inode and device. `follow` is 1
 * for stat(2) and 0 for lstat(2); the caller is io.stat/lstat. Size is reported
 * only for regular files (and, on POSIX, for a symlink's target length under
 * lstat); a directory's st_size is its entry array, not a readable length. */
tycho_int iox_stat_info(const char *path, tycho_int follow,
                        tycho_int *kind, tycho_int *size, tycho_int *mtime,
                        tycho_int *inode, tycho_int *device) {
    *kind = TY_KIND_FILE;
    *size = 0; *mtime = 0; *inode = 0; *device = 0;
    if (tycho_memfs_enabled())
        return tycho_memfs_stat_info(path, follow, kind, size, mtime, inode, device);
    struct stat st;
    errno = 0;
#ifdef _WIN32
    if (stat(path, &st) != 0) return ty_rf_errno(path);
    *kind = ty_kind_from_mode(st.st_mode);
    if (!follow) {
        DWORD attrs = GetFileAttributesA(path);
        if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_REPARSE_POINT))
            *kind = TY_KIND_SYMLINK;
    }
    if (*kind == TY_KIND_FILE) *size = (tycho_int)st.st_size;
#else
    if (follow ? stat(path, &st) : lstat(path, &st)) return ty_rf_errno(path);
    *kind = ty_kind_from_mode(st.st_mode);
    if (*kind == TY_KIND_FILE || *kind == TY_KIND_SYMLINK)
        *size = (tycho_int)st.st_size;
#endif
    *mtime = (tycho_int)st.st_mtime;
#ifndef _WIN32
    *inode = (tycho_int)st.st_ino;
    *device = (tycho_int)st.st_dev;
#else
    /* Windows' stat() reports local time and leaves st_ino/st_dev at 0; the UTC
     * path is the one iox_stat_mtime already uses, and the identity comes from
     * the open handle so io.stat/io.same_file agree on hard links. */
    {
        WIN32_FILE_ATTRIBUTE_DATA fad;
        if (GetFileAttributesExA(path, GetFileExInfoStandard, &fad)) {
            unsigned long long t =
                ((unsigned long long)fad.ftLastWriteTime.dwHighDateTime << 32)
                | fad.ftLastWriteTime.dwLowDateTime;
            *mtime = (tycho_int)((long long)(t / 10000000ULL) - 11644473600LL);
        }
        HANDLE h = INVALID_HANDLE_VALUE;
        if (ty_win_attrs_handle(path, &h) == TY_RF_OK) {
            BY_HANDLE_FILE_INFORMATION fi;
            if (GetFileInformationByHandle(h, &fi)) {
                *device = (tycho_int)fi.dwVolumeSerialNumber;
                *inode = (tycho_int)(((unsigned long long)fi.nFileIndexHigh << 32)
                                     | fi.nFileIndexLow);
            }
            CloseHandle(h);
        }
    }
#endif
    return TY_RF_OK;
}

#ifdef _WIN32
static tycho_int ty_win_attrs_handle(const char *path, HANDLE *out) {
    *out = CreateFileA(path, FILE_READ_ATTRIBUTES,
                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                       NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (*out != INVALID_HANDLE_VALUE) return TY_RF_OK;
    {
        DWORD e = GetLastError();
        if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) return TY_RF_MISS;
        return TY_RF_ERR;
    }
}
#endif

/* Do two paths name the same file? POSIX compares (st_dev, st_ino); Windows
 * compares the volume serial and the 64-bit file index from the open handle.
 * This is the hard-link answer a duplicate finder needs: same_file(a, b) is
 * true for two names of one inode and false for two independent copies. */
tycho_int iox_same_file(const char *a, const char *b, tycho_int *same) {
    *same = 0;
    if (tycho_memfs_enabled()) return tycho_memfs_same_file(a, b, same);
#ifdef _WIN32
    HANDLE ha = INVALID_HANDLE_VALUE, hb = INVALID_HANDLE_VALUE;
    tycho_int sa = ty_win_attrs_handle(a, &ha);
    if (sa != TY_RF_OK) return sa;
    tycho_int sb = ty_win_attrs_handle(b, &hb);
    if (sb != TY_RF_OK) { CloseHandle(ha); return sb; }
    BY_HANDLE_FILE_INFORMATION ia, ib;
    int oa = GetFileInformationByHandle(ha, &ia);
    int ob = GetFileInformationByHandle(hb, &ib);
    CloseHandle(ha);
    CloseHandle(hb);
    if (!oa || !ob) return TY_RF_ERR;
    *same = (ia.dwVolumeSerialNumber == ib.dwVolumeSerialNumber &&
             ia.nFileIndexHigh == ib.nFileIndexHigh &&
             ia.nFileIndexLow == ib.nFileIndexLow) ? 1 : 0;
#else
    struct stat sa, sb;
    errno = 0;
    if (stat(a, &sa) != 0) return ty_rf_errno(a);
    errno = 0;
    if (stat(b, &sb) != 0) return ty_rf_errno(b);
    *same = (sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino) ? 1 : 0;
#endif
    return TY_RF_OK;
}

/* One code the read/stat space has no use for: the path is occupied by something
 * that is NOT a directory, so make_dir cannot have what it asked for. TY_RF_OK
 * cannot carry it -- OK already means "I did it" below. */
#define TY_FS_EXISTS 4

tycho_int iox_make_dir(const char *path) {
    if (tycho_memfs_enabled()) return tycho_memfs_make_dir(path);
    errno = 0;
    if (mkdir(path, 0777) == 0) return TY_RF_OK;
    if (errno == EEXIST)                                  /* who is in the way? */
        return iox_stat_kind(path) == TY_RF_DIR ? TY_RF_DIR : TY_FS_EXISTS;
    return ty_rf_errno(path);
}

tycho_int iox_remove(const char *path) {
    if (tycho_memfs_enabled()) return tycho_memfs_remove(path);
    errno = 0;
#ifdef _WIN32
    /* Windows remove() is unlink()-only: a directory needs _rmdir. stat once
     * to know which -- then the errno mapping above handles the rest
     * (ENOTEMPTY stays a real error, ENOENT is the already-gone answer). */
    struct stat st;
    if (stat(path, &st) != 0) return ty_rf_errno(path);
    if (S_ISDIR(st.st_mode)) {
        if (_rmdir(path) == 0) return TY_RF_OK;
        return ty_rf_errno(path);
    }
    if (remove(path) == 0) return TY_RF_OK;
    return ty_rf_errno(path);
#else
    if (remove(path) == 0) return TY_RF_OK;
    return ty_rf_errno(path);
#endif
}

/* Write ALL of `data` (datalen bytes) to `path`, truncating it first. Same
 * status code space as iox_read_file:
 *
 *      TY_RF_OK   (1)  every byte was written (datalen == 0 truncates and is Ok)
 *      TY_RF_MISS (0)  a path component does not exist (ENOENT/ENOTDIR)
 *      TY_RF_DIR  (2)  the path names a directory
 *      TY_RF_ERR  (3)  could not write -- EACCES, ENOSPC, EROFS, EISDIR on
 *                      some platforms, or a PARTIAL write (disk full mid-file)
 *
 * All-or-nothing: a partial fwrite is an error, not a short success. A file
 * that half-wrote is worse than one that did not write -- the caller can
 * remove() the residue -- and the length is known, so a short write is never
 * ambiguous. `data` arrives as `const unsigned char *` plus an implicit length
 * (the compiler's bytes-input FFI shape); NULL with datalen 0 is the empty
 * bytes value and must not be written. */
void iox_write_at(const char *path, tycho_int off,
                  const unsigned char *data, tycho_int datalen, tycho_int *status) {
    *status = TY_RF_ERR;
    if (off < 0 || datalen < 0) return;            /* fail closed, before open(2) */
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_write_at(path, off, data, datalen);
        return;
    }
    errno = 0;
    int fd = open(path, O_RDWR | O_CREAT | O_BINARY, 0644);   /* create if absent, like write_bytes */
    if (fd < 0) { *status = ty_rf_errno(path); return; }
    if (datalen > 0 && data) {
        ssize_t w;
        do { w = pwrite(fd, data, (size_t)datalen, (off_t)off); }
        while (w < 0 && errno == EINTR);
        if (w != (ssize_t)datalen) { *status = ty_rf_errno(path); close(fd); return; }  /* partial: error, fail closed */
    }
    if (close(fd) != 0) { *status = ty_rf_errno(path); return; }
    *status = TY_RF_OK;
}

void iox_write_bytes(const char *path, const unsigned char *data,
                     tycho_int datalen, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_write_file(path, data, datalen);
        return;
    }
    errno = 0;
    FILE *f = fopen(path, "wb");
    if (!f) { *status = ty_rf_errno(path); return; }       /* fail closed: nothing written */
    if (datalen > 0 && data && fwrite(data, 1, (size_t)datalen, f) != (size_t)datalen) {
        *status = ty_rf_errno(path);                        /* partial write: an error */
        fclose(f);
        return;
    }
    if (fclose(f) != 0) { *status = ty_rf_errno(path); return; }
    *status = TY_RF_OK;
}

/* Atomic same-filesystem replacement. A checkpoint replaces an existing store
 * without changing its access policy just because the sibling temp was created
 * under the process umask. */
/* A symbolic link at linkp naming target (a file or a directory). */
void iox_symlink(const char *target, const char *linkp, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_symlink(target, linkp);
        return;
    }
    errno = 0;
#ifdef _WIN32
    DWORD a = GetFileAttributesA(target);
    DWORD fl = (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY)) ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0;
    fl |= 0x2;     /* SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE (developer mode) */
    if (CreateSymbolicLinkA(linkp, target, fl)) { *status = TY_RF_OK; return; }
    DWORD e = GetLastError();
    if (e == ERROR_PATH_NOT_FOUND) *status = TY_RF_MISS;
#else
    if (symlink(target, linkp) == 0) *status = TY_RF_OK;
    else *status = ty_rf_errno(linkp);
#endif
}

void iox_rename(const char *src, const char *dst, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_rename(src, dst);
        return;
    }
    errno = 0;
#ifdef _WIN32
    /* ReplaceFile preserves the replaced file's security descriptor (including
     * its ACL); MoveFileEx handles a new destination. */
    if (GetFileAttributesA(dst) != INVALID_FILE_ATTRIBUTES) {
        if (ReplaceFileA(dst, src, NULL, 0, NULL, NULL)) {
            *status = TY_RF_OK;
            return;
        }
        DWORD e = GetLastError();
        if (e != ERROR_FILE_NOT_FOUND && e != ERROR_PATH_NOT_FOUND) {
            if (e == ERROR_ACCESS_DENIED) *status = TY_RF_ERR;
            else if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *status = TY_RF_MISS;
            return;
        }
    }
    if (MoveFileExA(src, dst, MOVEFILE_WRITE_THROUGH)) {
        *status = TY_RF_OK;
        return;
    }
    DWORD e = GetLastError();
    if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *status = TY_RF_MISS;
#else
    struct stat srcst, dstst;
    if (lstat(src, &srcst) == 0 && S_ISREG(srcst.st_mode)) {
        int dr = lstat(dst, &dstst);
        if (dr == 0 && S_ISREG(dstst.st_mode)) {
            if (chmod(src, dstst.st_mode & 07777) != 0) {
                *status = ty_rf_errno(src);
                return;
            }
        } else if (dr != 0 && errno != ENOENT && errno != ENOTDIR) {
            *status = ty_rf_errno(dst);
            return;
        }
    }
    if (rename(src, dst) == 0) *status = TY_RF_OK;
    else *status = ty_rf_errno(src);
#endif
}

/* Copy `src` over `dst` (truncating it), STREAMING through a fixed buffer: peak
 * memory is the buffer, not the file. The whole reason it exists is that the
 * alternative -- read the file into a string and write the string -- costs a
 * copy of the file at every hop, and tychoc1 was paying six of them for the
 * 140 KB runtime source on every compile.
 *
 * SRC IS OPENED FIRST AND DST IS NOT TOUCHED UNTIL IT SUCCEEDS. A caller trying
 * a list of candidate sources (driver.write_runtime does) must not have its
 * destination truncated by a candidate that was never there. */
void iox_copy_file(const char *src, const char *dst, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_copy_file(src, dst);
        return;
    }
    errno = 0;
    FILE *in = fopen(src, "rb");
    if (!in) { *status = ty_rf_errno(src); return; }       /* dst untouched */
    struct stat cst;
    if (fstat(fileno(in), &cst) == 0) {
        if (S_ISDIR(cst.st_mode)) {
            *status = TY_RF_DIR; fclose(in); return;       /* glibc opens a dir, reads fail */
        }
        struct stat dstst;
        if (stat(dst, &dstst) == 0 && cst.st_dev == dstst.st_dev && cst.st_ino == dstst.st_ino) {
            *status = TY_RF_OK; fclose(in); return;        /* same file (including a symlink): copying is a no-op */
        }
    }
    errno = 0;
    FILE *out = fopen(dst, "wb");
    if (!out) { *status = ty_rf_errno(dst); fclose(in); return; }
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, in)) > 0) {
        if (fwrite(buf, 1, n, out) != n) {                 /* partial: an error */
            *status = ty_rf_errno(dst); fclose(in); fclose(out); return;
        }
    }
    if (ferror(in)) { *status = ty_rf_errno(src); fclose(in); fclose(out); return; }
    fclose(in);
    if (fclose(out) != 0) { *status = ty_rf_errno(dst); return; }
    *status = TY_RF_OK;
}

/* Append `n` bytes of `data` to `path`, creating it if absent. `data` is a Tycho
 * string passed as a bare pointer with its length alongside, so an embedded NUL
 * survives and nothing is copied on the way in -- the point of the call. */
void iox_append_str(const char *path, const char *data, tycho_int n,
                    tycho_int *status) {
    *status = TY_RF_ERR;
    if (n < 0) return;                                     /* fail closed */
    if (tycho_memfs_enabled()) {
        *status = tycho_memfs_append(path, (const unsigned char *)data, n);
        return;
    }
    errno = 0;
    FILE *f = fopen(path, "ab");
    if (!f) { *status = ty_rf_errno(path); return; }
    if (n > 0 && data && fwrite(data, 1, (size_t)n, f) != (size_t)n) {
        *status = ty_rf_errno(path);
        fclose(f);
        return;
    }
    if (fclose(f) != 0) { *status = ty_rf_errno(path); return; }
    *status = TY_RF_OK;
}

/* One more code the read/stat space has no use for: the OBJECT IS REAL AND THE
 * PLATFORM CANNOT SYNC IT. It is deliberately not TY_RF_ERR, because the two
 * demand opposite moves from a caller -- see iox_sync below. */
#define TY_FS_UNSUP 5

/* fsync(2) `path`: return only once the kernel says the bytes AND the metadata
 * are on the storage device, not merely in the page cache.
 *
 *      TY_RF_OK     (1)  the device acknowledged the flush
 *      TY_RF_MISS   (0)  no such path (ENOENT/ENOTDIR)
 *      TY_FS_UNSUP  (5)  it is there and this platform/filesystem has no flush
 *                        for it -- see WHY THIS IS NOT AN ERROR CODE below
 *      TY_RF_ERR    (3)  it is there and the flush FAILED: EIO, ENOSPC on a
 *                        delayed-allocation filesystem, a dead device
 *
 * Every other writer here returns once close(2) succeeded, which reaches the
 * page cache and no further: enough to survive the WRITING PROCESS dying, never
 * enough to survive the machine dying, because the page cache is RAM.
 *
 * A DIRECTORY IS A LEGAL ARGUMENT AND IS TY_RF_OK (matching iox_stat_mtime, not
 * iox_stat_size) because it is the half of durability everyone forgets: a
 * file's CONTENTS and its NAME live in different places, and fsync of the file
 * flushes only the first. A freshly created file synced without its parent can
 * come back from a power cut as a file that does not exist, data intact and
 * unreachable. O_RDONLY is also the only mode a directory can be opened in.
 *
 * TY_FS_UNSUP IS NOT TY_RF_ERR, on iox_make_dir's TY_FS_EXISTS test: one failed
 * syscall, two opposite next moves. TY_RF_ERR means the kernel tried to push the
 * data and the device refused -- the write is LOST. TY_FS_UNSUP means the data
 * is exactly where every other core:io writer leaves it and the platform has no
 * stronger promise available, which a caller may degrade to and say so. And it
 * is never a silent TY_RF_OK: claiming a flush that did not happen would rebuild
 * the false durability claim this call exists to remove, one layer lower. */
tycho_int iox_sync(const char *path) {
    if (tycho_memfs_enabled()) return tycho_memfs_sync(path);
    errno = 0;
#ifdef _WIN32
    /* No Windows API flushes a DIRECTORY ENTRY: FlushFileBuffers (which _commit
     * wraps) needs a handle opened for writing, and a directory cannot be opened
     * that way. Flushing NTFS's metadata means a volume handle and Administrator.
     * So the directory half is honestly unavailable here rather than quietly
     * skipped -- a caller creating a file on Windows learns that the NAME is not
     * covered instead of being told it is. */
    struct stat st;
    if (stat(path, &st) != 0) return ty_rf_errno(path);
    if (S_ISDIR(st.st_mode)) return TY_FS_UNSUP;
    /* O_WRONLY, unlike the POSIX branch: _commit -> FlushFileBuffers requires
     * GENERIC_WRITE on the handle and fails ERROR_ACCESS_DENIED without it. */
    int fd = open(path, O_WRONLY | O_BINARY);
    if (fd < 0) return ty_rf_errno(path);
    if (_commit(fd) != 0) { int e = errno; close(fd); errno = e; return TY_RF_ERR; }
    if (close(fd) != 0) return ty_rf_errno(path);
    return TY_RF_OK;
#else
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_BINARY);
    if (fd < 0) return ty_rf_errno(path);
    int r;
    do { r = fsync(fd); } while (r != 0 && errno == EINTR);   /* a signal is not a failure */
    if (r != 0) {
        /* EINVAL is what Linux returns for an fd whose object has no flush (a
         * fifo, a socket, some pseudo-filesystems); ENOTSUP/EOPNOTSUPP is the
         * same answer elsewhere. Everything else means the flush was attempted
         * and did not land, which is data loss. */
        tycho_int st = TY_RF_ERR;
        if (errno == EINVAL || errno == ENOTSUP
#if defined(EOPNOTSUPP) && EOPNOTSUPP != ENOTSUP
            || errno == EOPNOTSUPP
#endif
           ) st = TY_FS_UNSUP;
        close(fd);
        return st;
    }
    /* close(2) can report a deferred write error; a sync that succeeded and then
     * failed to close has not proven what it claims. */
    if (close(fd) != 0) return ty_rf_errno(path);
    return TY_RF_OK;
#endif
}

typedef struct {
    int fd;
    int writable;
    tycho_int size;
    int memfs;
    char *path;
    tycho_int pos;
} IoFile;

static char *iox_memfs_path_copy(const char *path) {
    size_t n = strlen(path) + 1;
    char *r = malloc(n);
    if (r) memcpy(r, path, n);
    return r;
}

void *iox_file_open_read(const char *path, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        tycho_int k = tycho_memfs_stat_kind(path);
        if (k == TY_RF_DIR) { *status = TY_RF_DIR; return NULL; }
        if (k != TY_RF_OK) { *status = k; return NULL; }
        tycho_int sz = 0;
        if (tycho_memfs_stat_size(path, &sz) != TY_RF_OK) { *status = TY_RF_ERR; return NULL; }
        IoFile *f = calloc(1, sizeof *f);
        if (!f) return NULL;
        f->fd = -1;
        f->memfs = 1;
        f->size = sz;
        f->path = iox_memfs_path_copy(path);
        if (!f->path) { free(f); return NULL; }
        *status = TY_RF_OK;
        return f;
    }
    errno = 0;
    int flags = O_RDONLY | O_BINARY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags);
    if (fd < 0) { *status = ty_rf_errno(path); return NULL; }
    struct stat st;
    if (fstat(fd, &st) != 0) { *status = ty_rf_errno(path); close(fd); return NULL; }
    if (S_ISDIR(st.st_mode)) { *status = TY_RF_DIR; close(fd); return NULL; }
    if (!S_ISREG(st.st_mode)) { close(fd); return NULL; }
    IoFile *f = calloc(1, sizeof *f);
    if (!f) { close(fd); return NULL; }
    f->fd = fd;
    f->writable = 0;
    f->size = (tycho_int)st.st_size;
    *status = TY_RF_OK;
    return f;
}

void *iox_file_open_write(const char *path, tycho_int rw, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        tycho_int st = rw ? tycho_memfs_lock(path) : tycho_memfs_write_file(path, NULL, 0);
        if (st == TY_RF_DIR) { *status = TY_RF_DIR; return NULL; }
        if (st != TY_RF_OK) { *status = st; return NULL; }
        tycho_int sz = 0;
        if (tycho_memfs_stat_size(path, &sz) != TY_RF_OK) { *status = TY_RF_ERR; return NULL; }
        IoFile *f = calloc(1, sizeof *f);
        if (!f) return NULL;
        f->fd = -1;
        f->writable = 1;
        f->memfs = 1;
        f->size = sz;
        f->path = iox_memfs_path_copy(path);
        if (!f->path) { free(f); return NULL; }
        *status = TY_RF_OK;
        return f;
    }
    errno = 0;
    int flags = (rw ? O_RDWR : (O_WRONLY | O_TRUNC)) | O_CREAT | O_BINARY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags, 0666);
    if (fd < 0) { *status = ty_rf_errno(path); return NULL; }
    struct stat st;
    if (fstat(fd, &st) != 0) { *status = ty_rf_errno(path); close(fd); return NULL; }
    if (S_ISDIR(st.st_mode)) { *status = TY_RF_DIR; close(fd); return NULL; }
    IoFile *f = calloc(1, sizeof *f);
    if (!f) { close(fd); return NULL; }
    f->fd = fd;
    f->writable = 1;
    f->size = (tycho_int)st.st_size;
    *status = TY_RF_OK;
    return f;
}

static tycho_int iox_file_cur_size(IoFile *f) {
    if (!f) return -1;
    if (f->memfs) {
        tycho_int sz = 0;
        if (tycho_memfs_stat_size(f->path, &sz) == TY_RF_OK) f->size = sz;
        return f->size;
    }
    if (f->fd < 0) return -1;
    if (f->writable) {
        struct stat st;
        if (fstat(f->fd, &st) == 0) f->size = (tycho_int)st.st_size;
    }
    return f->size;
}

tycho_int iox_file_size(void *p) {
    if (!p) return -1;
    return iox_file_cur_size((IoFile *)p);
}

void iox_file_read_at(void *p, tycho_int off, tycho_int n, tycho_int *status,
                      unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
    if (!p || off < 0 || n < 0) return;
    IoFile *f = (IoFile *)p;
    if (f->memfs) {
        *status = tycho_memfs_read_at(f->path, off, n, out, outlen);
        return;
    }
    if (f->fd < 0) return;
    tycho_int sz = iox_file_cur_size(f);
    if (off >= sz || n == 0) { *status = TY_RF_OK; return; }
    tycho_int avail = sz - off;
    tycho_int want = n < avail ? n : avail;
    unsigned char *buf = malloc((size_t)want);
    if (!buf) return;
    tycho_int got = 0;
    while (got < want) {
        ssize_t r = pread(f->fd, buf + got, (size_t)(want - got), (off_t)(off + got));
        if (r < 0) {
            if (errno == EINTR) continue;
            free(buf);
            return;
        }
        if (r == 0) break;
        got += (tycho_int)r;
    }
    *out = buf;
    *outlen = got;
    *status = TY_RF_OK;
}

tycho_int iox_file_read_at_ptr(void *p, tycho_int off, void *dst, tycho_int dst_off,
                               tycho_int n, tycho_int *status) {
    *status = TY_RF_ERR;
    if (!p || !dst || off < 0 || dst_off < 0 || n < 0) return 0;
    IoFile *f = (IoFile *)p;
    if (f->memfs) {
        unsigned char *buf = NULL; tycho_int got = 0;
        int st = tycho_memfs_read_at(f->path, off, n, &buf, &got);
        *status = st;
        if (st != TY_RF_OK) return 0;
        if (got > 0) memcpy((unsigned char *)dst + (size_t)dst_off, buf, (size_t)got);
        free(buf);
        return got;
    }
    if (f->fd < 0) return 0;
    tycho_int sz = iox_file_cur_size(f);
    if (off >= sz || n == 0) { *status = TY_RF_OK; return 0; }
    tycho_int avail = sz - off;
    tycho_int want = n < avail ? n : avail;
    unsigned char *out = (unsigned char *)dst + (size_t)dst_off;
    tycho_int got = 0;
    while (got < want) {
        ssize_t r = pread(f->fd, out + got, (size_t)(want - got), (off_t)(off + got));
        if (r < 0) {
            if (errno == EINTR) continue;
            return got;
        }
        if (r == 0) break;
        got += (tycho_int)r;
    }
    *status = TY_RF_OK;
    return got;
}

tycho_int iox_file_write(void *p, const unsigned char *data, tycho_int n, tycho_int *status) {
    *status = TY_RF_ERR;
    if (!p || n < 0) return 0;
    IoFile *f = (IoFile *)p;
    if (f->memfs) {
        if (!f->writable) return 0;
        if (n == 0) { *status = TY_RF_OK; return 0; }
        if (!data) return 0;
        int st = tycho_memfs_write_at(f->path, f->pos, data, n);
        if (st != TY_RF_OK) { *status = st; return 0; }
        f->pos += n;
        if (f->pos > f->size) f->size = f->pos;
        *status = TY_RF_OK;
        return n;
    }
    if (f->fd < 0 || !f->writable) return 0;
    if (n == 0) { *status = TY_RF_OK; return 0; }
    if (!data) return 0;
    tycho_int sent = 0;
    while (sent < n) {
        ssize_t w = write(f->fd, data + sent, (size_t)(n - sent));
        if (w < 0) {
            if (errno == EINTR) continue;
            return sent;
        }
        if (w == 0) return sent;
        sent += (tycho_int)w;
    }
    *status = TY_RF_OK;
    return sent;
}

tycho_int iox_file_write_at(void *p, tycho_int off, const unsigned char *data, tycho_int n,
                            tycho_int *status) {
    *status = TY_RF_ERR;
    if (!p || off < 0 || n < 0) return 0;
    IoFile *f = (IoFile *)p;
    if (f->memfs) {
        if (!f->writable) return 0;
        if (n == 0) { *status = TY_RF_OK; return 0; }
        if (!data) return 0;
        int st = tycho_memfs_write_at(f->path, off, data, n);
        if (st != TY_RF_OK) { *status = st; return 0; }
        if (off + n > f->size) f->size = off + n;
        *status = TY_RF_OK;
        return n;
    }
    if (f->fd < 0 || !f->writable) return 0;
    if (n == 0) { *status = TY_RF_OK; return 0; }
    if (!data) return 0;
    tycho_int sent = 0;
    while (sent < n) {
        ssize_t w = pwrite(f->fd, data + sent, (size_t)(n - sent), (off_t)(off + sent));
        if (w < 0) {
            if (errno == EINTR) continue;
            return sent;
        }
        if (w == 0) return sent;
        sent += (tycho_int)w;
    }
    if (off + sent > f->size) f->size = off + sent;
    *status = TY_RF_OK;
    return sent;
}

tycho_int iox_file_write_u8(void *p, const uint8_t *xs, tycho_int len, tycho_int *status) {
    return iox_file_write(p, (const unsigned char *)xs, len, status);
}

tycho_int iox_file_write_at_ptr(void *p, tycho_int off, const void *src, tycho_int src_off,
                                tycho_int n, tycho_int *status) {
    *status = TY_RF_ERR;
    if (!src || src_off < 0) return 0;
    return iox_file_write_at(p, off, (const unsigned char *)src + (size_t)src_off, n, status);
}

void iox_file_flush(void *p, tycho_int *status) {
    *status = TY_RF_ERR;
    if (!p) return;
    IoFile *f = (IoFile *)p;
    if (f->memfs) {
        *status = tycho_memfs_sync(f->path) == TY_RF_OK ? TY_RF_OK : TY_RF_ERR;
        return;
    }
    if (f->fd < 0) return;
#ifdef _WIN32
    if (_commit(f->fd) != 0) return;
#else
    int r;
    do { r = fsync(f->fd); } while (r != 0 && errno == EINTR);
    if (r != 0) return;
#endif
    *status = TY_RF_OK;
}

void iox_file_close(void *p) {
    if (!p) return;
    IoFile *f = (IoFile *)p;
    if (f->fd >= 0) {
        close(f->fd);
        f->fd = -1;
    }
    free(f->path);
    free(f);
}

tycho_int iox_file_read_at_u8(void *p, tycho_int off, uint8_t *dst, tycho_int dst_len,
                              tycho_int dst_off, tycho_int n, tycho_int *status) {
    *status = TY_RF_ERR;
    if (!p || off < 0 || dst_off < 0 || n < 0) return 0;
    if (dst_off > dst_len || n > dst_len - dst_off) return 0;
    if (n == 0) { *status = TY_RF_OK; return 0; }
    if (!dst) return 0;
    return iox_file_read_at_ptr(p, off, dst, dst_off, n, status);
}

typedef struct {
    unsigned char *data;
    tycho_int size;
    int owns_heap;
#ifdef _WIN32
    HANDLE fh;
    HANDLE mh;
#endif
} IoMmap;

void *iox_mmap_open(const char *path, tycho_int *status) {
    *status = TY_RF_ERR;
    if (tycho_memfs_enabled()) {
        unsigned char *buf = NULL; tycho_int n = 0;
        int st = tycho_memfs_read_file(path, &buf, &n);
        if (st == TY_RF_MISS) { *status = TY_RF_MISS; return NULL; }
        if (st == TY_RF_DIR) { *status = TY_RF_DIR; return NULL; }
        if (st != TY_RF_OK) return NULL;
        IoMmap *m = calloc(1, sizeof *m);
        if (!m) { free(buf); return NULL; }
        m->owns_heap = 1;
        m->size = n;
        if (n > 0) m->data = buf;
        else free(buf);
        *status = TY_RF_OK;
        return m;
    }
    errno = 0;
#ifdef _WIN32
    struct stat st;
    if (stat(path, &st) != 0) { *status = ty_rf_errno(path); return NULL; }
    if (S_ISDIR(st.st_mode)) { *status = TY_RF_DIR; return NULL; }
    if (!S_ISREG(st.st_mode)) return NULL;
    IoMmap *m = calloc(1, sizeof *m);
    if (!m) return NULL;
    m->fh = INVALID_HANDLE_VALUE;
    m->mh = NULL;
    m->size = (tycho_int)st.st_size;
    if (m->size == 0) { *status = TY_RF_OK; return m; }
    HANDLE fh = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (fh == INVALID_HANDLE_VALUE) { free(m); return NULL; }
    HANDLE mh = CreateFileMappingA(fh, NULL, PAGE_READONLY, 0, 0, NULL);
    if (!mh) { CloseHandle(fh); free(m); return NULL; }
    void *view = MapViewOfFile(mh, FILE_MAP_READ, 0, 0, 0);
    if (!view) { CloseHandle(mh); CloseHandle(fh); free(m); return NULL; }
    m->fh = fh;
    m->mh = mh;
    m->data = (unsigned char *)view;
    *status = TY_RF_OK;
    return m;
#else
    int flags = O_RDONLY | O_BINARY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags);
    if (fd < 0) { *status = ty_rf_errno(path); return NULL; }
    struct stat st;
    if (fstat(fd, &st) != 0) { *status = ty_rf_errno(path); close(fd); return NULL; }
    if (S_ISDIR(st.st_mode)) { *status = TY_RF_DIR; close(fd); return NULL; }
    if (!S_ISREG(st.st_mode)) { close(fd); return NULL; }
    IoMmap *m = calloc(1, sizeof *m);
    if (!m) { close(fd); return NULL; }
    m->size = (tycho_int)st.st_size;
    if (m->size > 0) {
        void *addr = mmap(NULL, (size_t)m->size, PROT_READ, MAP_PRIVATE, fd, 0);
        close(fd);
        if (addr == MAP_FAILED) { free(m); return NULL; }
        m->data = (unsigned char *)addr;
    } else {
        close(fd);
    }
    *status = TY_RF_OK;
    return m;
#endif
}

tycho_int iox_mmap_size(void *p) {
    if (!p) return -1;
    IoMmap *m = (IoMmap *)p;
    return m->size;
}

void *iox_mmap_ptr(void *p) {
    if (!p) return NULL;
    IoMmap *m = (IoMmap *)p;
    return m->data;
}

void iox_mmap_read_at(void *p, tycho_int off, tycho_int n, tycho_int *status,
                      unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RF_ERR;
    if (!p || off < 0 || n < 0) return;
    IoMmap *m = (IoMmap *)p;
    if (m->size < 0) return;
    if (off >= m->size || n == 0) { *status = TY_RF_OK; return; }
    tycho_int avail = m->size - off;
    tycho_int want = n < avail ? n : avail;
    unsigned char *buf = malloc((size_t)want);
    if (!buf) return;
    memcpy(buf, m->data + off, (size_t)want);
    *out = buf;
    *outlen = want;
    *status = TY_RF_OK;
}

void iox_mmap_close(void *p) {
    if (!p) return;
    IoMmap *m = (IoMmap *)p;
    if (m->owns_heap) {
        free(m->data);
        m->data = NULL;
        m->size = -1;
        free(m);
        return;
    }
#ifdef _WIN32
    if (m->data) { UnmapViewOfFile(m->data); m->data = NULL; }
    if (m->mh) { CloseHandle(m->mh); m->mh = NULL; }
    if (m->fh != INVALID_HANDLE_VALUE) { CloseHandle(m->fh); m->fh = INVALID_HANDLE_VALUE; }
#else
    if (m->data && m->size > 0) {
        munmap(m->data, (size_t)m->size);
        m->data = NULL;
    }
#endif
    m->size = -1;
    free(m);
}
