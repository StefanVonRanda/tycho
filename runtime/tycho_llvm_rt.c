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
#include <pthread.h>
#include <stdatomic.h>
#include <sched.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>
#if defined(__linux__)
#include <sys/mman.h>
#include <malloc.h>
#endif

#if defined(__linux__) && defined(M_ARENA_MAX)
__attribute__((constructor)) static void ty_ll_rt_init(void) {
    mallopt(M_ARENA_MAX, 2);
}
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

/* Prototype storage bumps through zero-filled blocks. Single-threaded
 * programs use the global allocator directly; spawning the first task switches
 * every thread to its own TLS allocator. On Darwin a TLS load is an
 * out-of-line tlv_get_addr call, so keeping the common one-thread case off TLS
 * matters to allocation-heavy loops.
 *
 * Loop scratch regions (ty_ll_reg_push/reset/pop) are emitted only for loops
 * whose body the backend proved cannot let allocated values escape. Names in a
 * region survive until reset; reset rewinds the marked block and returns every
 * block allocated since the push to a per-thread pool. Blocks carry a small
 * header so a region can find and pool them; the Pool/current-block bookkeeping
 * stays out of the single-allocation fast path. */
typedef struct TyBlk {
    struct TyBlk *next;
    size_t cap;
    size_t mapped;
    size_t pad;
    struct TyBlk *own_next;
    int owned;
} TyBlk;
#define TY_BLK_HDR ((size_t)sizeof(TyBlk))

static _Atomic int ty_bump_mt = 0;
static char *ty_bump_gcur;
static char *ty_bump_gend;
static TyBlk *ty_blk_g;
static TyBlk *ty_pool_g;
static __thread char *ty_bump_cur;
static __thread char *ty_bump_end;
static __thread TyBlk *ty_blk_t;
static __thread TyBlk *ty_pool_t;
static __thread TyBlk *ty_own_t;
static __thread int ty_task_scrub;
static __thread int ty_task_keep;
/* Escape allocations: values promoted out of a worker scratch region (e.g.
 * channel payloads) live in durable per-thread blocks that are never reset or
 * returned to the pool. ty_ll_esc_begin/end redirect ty_bump while generated
 * escape helpers deep-copy a value. */
static __thread int ty_esc_on;
static __thread char *ty_esc_cur;
static __thread char *ty_esc_end;
static __thread TyBlk *ty_esc_blk;

typedef struct TyReg {
    char *cur;
    char *end;
    TyBlk *blk;
    TyBlk *extra;
    int tls;                    /* 0 global stack entry, 1 TLS entry, 2 noop */
    int fnreg;
    char *esc_cur;
    char *esc_end;
    TyBlk *esc_blk;
} TyReg;
#define TY_MAX_REG 256
static TyReg ty_regs_g[TY_MAX_REG];
static int ty_reg_gn = 0;
static int ty_reg_govf = 0;
static __thread TyReg ty_regs_t[TY_MAX_REG];
static __thread int ty_reg_tn = 0;
static __thread int ty_reg_tovf = 0;

static int ty_bump_is_mt(void) {
    return atomic_load_explicit(&ty_bump_mt, memory_order_acquire) != 0;
}

static TyBlk *ty_bump_block_new(size_t a) {
    size_t cap = a > (size_t)(1u << 20) ? a : (size_t)(1u << 20);
    size_t total = TY_BLK_HDR + cap;
    char *p = NULL;
    int mapped = 0;
#if defined(__linux__)
    const size_t hp = (size_t)2u << 20;
    total = (total + hp - 1u) & ~(hp - 1u);
    void *mp = mmap(NULL, total, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mp != MAP_FAILED) {
#ifdef MADV_HUGEPAGE
        madvise(mp, total, MADV_HUGEPAGE);
#endif
        p = (char *)mp;
        mapped = 1;
    }
#endif
    if (!p) {
        p = (char *)malloc(total);
        if (!p) ty_ll_oom();
    }
    TyBlk *b = (TyBlk *)p;
    b->next = NULL;
    b->cap = total - TY_BLK_HDR;
    b->mapped = (size_t)mapped;
    b->pad = 0;
    b->own_next = NULL;
    b->owned = 0;
    return b;
}

static TyBlk *ty_bump_block_get(size_t a) {
    TyBlk *b = NULL;
    if (!ty_bump_is_mt()) {
        if (ty_pool_g && ty_pool_g->cap >= a) {
            b = ty_pool_g;
            ty_pool_g = b->next;
        } else {
            for (TyBlk **link = &ty_pool_g; *link; link = &(*link)->next) {
                if ((*link)->cap >= a) {
                    b = *link;
                    *link = b->next;
                    break;
                }
            }
        }
    } else {
        if (ty_pool_t && ty_pool_t->cap >= a) {
            b = ty_pool_t;
            ty_pool_t = b->next;
        } else {
            for (TyBlk **link = &ty_pool_t; *link; link = &(*link)->next) {
                if ((*link)->cap >= a) {
                    b = *link;
                    *link = b->next;
                    break;
                }
            }
        }
    }
    if (!b) {
        b = ty_bump_block_new(a);
        if (ty_task_scrub) {
            b->owned = 1;
            b->own_next = ty_own_t;
            ty_own_t = b;
        }
    }
    b->next = NULL;
    return b;
}

static void ty_own_remove(TyBlk *b) {
    if (!b->owned) return;
    TyBlk **pp = &ty_own_t;
    while (*pp) {
        if (*pp == b) {
            *pp = b->own_next;
            break;
        }
        pp = &(*pp)->own_next;
    }
    b->owned = 0;
    b->own_next = NULL;
}

static void ty_bump_block_free_os(TyBlk *b) {
    ty_own_remove(b);
#if defined(__linux__)
    if (b->mapped) {
        munmap((void *)b, TY_BLK_HDR + b->cap);
        return;
    }
#endif
    free((void *)b);
}

static void ty_bump_block_put(TyBlk *b) {
    /* A one-off oversized block is not worth keeping in a thread pool. */
    if (b->cap > ((size_t)16u << 20)) {
        ty_bump_block_free_os(b);
        return;
    }
    if (!ty_bump_is_mt()) {
        b->next = ty_pool_g;
        ty_pool_g = b;
    } else {
        b->next = ty_pool_t;
        ty_pool_t = b;
    }
}

/* A task thread's free-list blocks die with its TLS; return them to the OS
 * before the thread exits (matching the C runtime's tycho_pool_flush). Live
 * blocks are never in this pool, so values handed to the waiter/channel stay
 * valid. */
static void ty_ll_pool_flush(void) {
    while (ty_pool_t) {
        TyBlk *b = ty_pool_t;
        ty_pool_t = b->next;
        ty_bump_block_free_os(b);
    }
}

static void ty_own_free_list(TyBlk *b) {
    while (b) {
        TyBlk *nx = b->own_next;
        b->owned = 0;
        b->own_next = NULL;
        ty_bump_block_free_os(b);
        b = nx;
    }
}

static void ty_ll_worker_free_all(void) {
    TyBlk *b = ty_own_t;
    ty_own_t = NULL;
    ty_pool_t = NULL;
    ty_blk_t = NULL;
    ty_bump_cur = NULL;
    ty_bump_end = NULL;
    ty_own_free_list(b);
}

static __attribute__((noinline)) void *ty_bump_refill(size_t a) {
    if (!ty_bump_is_mt()) {
        TyBlk *b = ty_bump_block_get(a);
        ty_blk_g = b;
        ty_bump_gcur = (char *)(b + 1);
        ty_bump_gend = ty_bump_gcur + b->cap;
        if (ty_reg_gn > 0 && ty_regs_g[ty_reg_gn - 1].tls == 0) {
            b->next = ty_regs_g[ty_reg_gn - 1].extra;
            ty_regs_g[ty_reg_gn - 1].extra = b;
        }
        void *p = ty_bump_gcur;
        ty_bump_gcur += a;
        return p;
    }
    TyBlk *b = ty_bump_block_get(a);
    ty_blk_t = b;
    ty_bump_cur = (char *)(b + 1);
    ty_bump_end = ty_bump_cur + b->cap;
    if (ty_reg_tn > 0 && ty_regs_t[ty_reg_tn - 1].tls == 1) {
        b->next = ty_regs_t[ty_reg_tn - 1].extra;
        ty_regs_t[ty_reg_tn - 1].extra = b;
    }
    void *p = ty_bump_cur;
    ty_bump_cur += a;
    return p;
}

/* Per-cell channel payload arena. A send deep-copies its payload into the
 * claimed cell's arena; the next send on the same cell reuses those blocks
 * after the receiver has cloned the payload out, and channel creation owns the
 * block list until channel free. */
typedef struct TyCellBlk {
    struct TyCellBlk *next;
    size_t cap;
    size_t used;
} TyCellBlk;
typedef struct {
    TyCellBlk *first;
    TyCellBlk *cur;
    TyCellBlk *last;
} TyCellArena;
#define TY_CELL_HDR ((sizeof(TyCellBlk) + 15u) & ~(size_t)15u)
static __thread TyCellArena *ty_cell_arena;

static void ty_cell_reset(TyCellArena *a) {
    for (TyCellBlk *b = a->first; b; b = b->next) b->used = 0;
    a->cur = a->first;
}

static void ty_cell_free(TyCellArena *a) {
    TyCellBlk *b = a->first;
    while (b) {
        TyCellBlk *nx = b->next;
        free(b);
        b = nx;
    }
    a->first = NULL;
    a->cur = NULL;
    a->last = NULL;
}

static void *ty_cell_alloc(TyCellArena *a, size_t n) {
    size_t al = (n + 15u) & ~(size_t)15u;
    if (al < n) ty_ll_oom();
    for (TyCellBlk *b = a->cur; b; b = b->next) {
        if (b->cap - b->used >= al) {
            void *p = (char *)b + TY_CELL_HDR + b->used;
            b->used += al;
            a->cur = b;
            return p;
        }
    }
    size_t cap = al > 65536u ? al : 65536u;
    TyCellBlk *nb = (TyCellBlk *)malloc(TY_CELL_HDR + cap);
    if (!nb) ty_ll_oom();
    nb->next = NULL;
    nb->cap = cap;
    nb->used = al;
    if (a->last) a->last->next = nb; else a->first = nb;
    a->last = nb;
    a->cur = nb;
    return (char *)nb + TY_CELL_HDR;
}

static inline void *ty_bump(size_t n) {
    size_t a = (n + 15u) & ~(size_t)15u;
    if (a < n) ty_ll_oom();
    if (ty_cell_arena) return ty_cell_alloc(ty_cell_arena, a);
    if (ty_esc_on) {
        if (ty_esc_blk && (size_t)(ty_esc_end - ty_esc_cur) >= a) {
            void *p = ty_esc_cur;
            ty_esc_cur += a;
            return p;
        }
        TyBlk *b = ty_bump_block_get(a);
        b->next = ty_esc_blk;
        ty_esc_blk = b;
        ty_esc_cur = (char *)(b + 1);
        ty_esc_end = ty_esc_cur + b->cap;
        void *p = ty_esc_cur;
        ty_esc_cur += a;
        return p;
    }
    if (!atomic_load_explicit(&ty_bump_mt, memory_order_acquire)) {
        if (ty_blk_g && (size_t)(ty_bump_gend - ty_bump_gcur) >= a) {
            void *p = ty_bump_gcur;
            ty_bump_gcur += a;
            return p;
        }
        return ty_bump_refill(a);
    }
    if (ty_blk_t && (size_t)(ty_bump_end - ty_bump_cur) >= a) {
        void *p = ty_bump_cur;
        ty_bump_cur += a;
        return p;
    }
    return ty_bump_refill(a);
}

/* Region stack operations. A push records the current block and bump offset;
 * reset returns every later block to the pool and rewinds to that mark; pop
 * resets once more and drops the frame. A region whose allocation mode changed
 * (a spawn happened inside it) is abandoned without rewinding, which leaks at
 * most that loop's blocks and can never point a live value at freed storage. */
static void ty_reg_push_impl(int fnreg) {
    if (!ty_bump_is_mt()) {
        if (ty_reg_gn >= TY_MAX_REG) { ty_reg_govf++; return; }
        TyReg *r = &ty_regs_g[ty_reg_gn++];
        r->cur = ty_bump_gcur;
        r->end = ty_bump_gend;
        r->blk = ty_blk_g;
        r->extra = NULL;
        r->tls = 0;
        r->fnreg = fnreg;
        if (fnreg) {
            r->esc_cur = ty_esc_cur;
            r->esc_end = ty_esc_end;
            r->esc_blk = ty_esc_blk;
        }
        return;
    }
    if (ty_reg_tn >= TY_MAX_REG) { ty_reg_tovf++; return; }
    TyReg *r = &ty_regs_t[ty_reg_tn++];
    r->cur = ty_bump_cur;
    r->end = ty_bump_end;
    r->blk = ty_blk_t;
    r->extra = NULL;
    r->tls = 1;
    r->fnreg = fnreg;
    if (fnreg) {
        r->esc_cur = ty_esc_cur;
        r->esc_end = ty_esc_end;
        r->esc_blk = ty_esc_blk;
    }
}

void ty_ll_reg_push(void) { ty_reg_push_impl(0); }
void ty_ll_fnreg_push(void) { ty_reg_push_impl(1); }

static void ty_reg_esc_release(TyReg *r) {
    TyBlk *b = ty_esc_blk;
    while (b && b != r->esc_blk) {
        TyBlk *nx = b->next;
        b->next = NULL;
        ty_bump_block_put(b);
        b = nx;
    }
    ty_esc_blk = r->esc_blk;
    ty_esc_cur = r->esc_cur;
    ty_esc_end = r->esc_end;
}

static void ty_reg_release(TyReg *r, int is_tls) {
    TyBlk *e = r->extra;
    r->extra = NULL;
    while (e) {
        TyBlk *nx = e->next;
        ty_bump_block_put(e);
        e = nx;
    }
    if (!is_tls) {
        ty_bump_gcur = r->cur;
        ty_bump_gend = r->end;
        ty_blk_g = r->blk;
    } else {
        ty_bump_cur = r->cur;
        ty_bump_end = r->end;
        ty_blk_t = r->blk;
    }
}

void ty_ll_reg_reset(void) {
    int is_tls = ty_bump_is_mt();
    if (!is_tls) {
        if (ty_reg_govf > 0 || ty_reg_gn <= 0) return;
        TyReg *r = &ty_regs_g[ty_reg_gn - 1];
        if (r->tls == 0) ty_reg_release(r, 0);
        return;
    }
    if (ty_reg_tovf > 0 || ty_reg_tn <= 0) return;
    TyReg *r = &ty_regs_t[ty_reg_tn - 1];
    if (r->tls == 1) ty_reg_release(r, 1);
}

static void ty_reg_pop_impl(int mode) {
    int is_tls = ty_bump_is_mt();
    if (!is_tls) {
        if (ty_reg_govf > 0) { ty_reg_govf--; return; }
        if (ty_reg_gn <= 0) return;
        TyReg *r = &ty_regs_g[ty_reg_gn - 1];
        if (r->tls == 0) {
            if (mode == 1 && r->fnreg) ty_reg_esc_release(r);
            ty_reg_release(r, 0);
        }
        ty_reg_gn--;
        return;
    }
    if (ty_reg_tovf > 0) { ty_reg_tovf--; return; }
    if (ty_reg_tn <= 0) return;
    TyReg *r = &ty_regs_t[ty_reg_tn - 1];
    if (r->tls == 1) {
        if (mode == 1 && r->fnreg) ty_reg_esc_release(r);
        ty_reg_release(r, 1);
    }
    ty_reg_tn--;
}

void ty_ll_reg_pop(void) { ty_reg_pop_impl(0); }
void ty_ll_fnreg_pop(void) { ty_reg_pop_impl(1); }
void ty_ll_fnreg_pop_keep(void) { ty_reg_pop_impl(2); }

void ty_ll_esc_begin(void) { ty_esc_on++; }
void ty_ll_esc_end(void) { if (ty_esc_on > 0) ty_esc_on--; }

void *ty_ll_alloc(long long n) {
    if (n < 1) n = 1;
    void *p = ty_bump((size_t)n);
    memset(p, 0, (size_t)n);
    return p;
}

/* Large owner buffers (>= 1 MiB) outside scratch regions are malloc-backed
 * with a small hidden header so geometric growth can realloc and release the
 * dead prefix instead of abandoning every generation in bump blocks. Scratch
 * regions keep bump storage so reset reclaims it; untagged/interior view
 * pointers (magic mismatch) always take the fresh-copy path. */
#define TY_LARGE_MIN ((size_t)1u << 20)
#define TY_BUF_MAGIC_M 0x54594255464d4147ULL
#define TY_BUF_MAGIC_B 0x545942554642554dULL

/* Function-scoped lifetime for large strings/bytes and owner buffers.
 * Functions the backend proves can safely carry a scope push one; large
 * allocations (>= TY_LARGE_MIN) made outside scratch/escape arenas while a
 * scope is active live in malloc blocks registered in that scope. Before a
 * scope ends the backend pins every value reachable from the return; pinned
 * records move to the parent scope (or are kept alive at the root) and
 * unpinned blocks are freed. Untracked allocations keep the bump lifetime. */
typedef struct TyOwnRec {
    struct TyOwnRec *next;
    void *data;
    void *base;
    void **ownslot;
    long long bytes;
    int escaped;
} TyOwnRec;
typedef struct {
    TyOwnRec *head;
} TyOwnScope;
#define TY_SCOPE_MAX 256
static TyOwnScope ty_sc_g[TY_SCOPE_MAX];
static int ty_sc_gn = 0;
static int ty_sc_gover = 0;
static __thread TyOwnScope ty_sc_t[TY_SCOPE_MAX];
static __thread int ty_sc_tn = 0;
static __thread int ty_sc_tover = 0;

static int ty_scope_active(void) {
    if (ty_bump_is_mt()) return ty_sc_tover == 0 && ty_sc_tn > 0;
    return ty_sc_gover == 0 && ty_sc_gn > 0;
}

static TyOwnRec *ty_scope_track(void *data, void *base, void **ownslot,
                                long long bytes) {
    TyOwnRec *r = (TyOwnRec *)malloc(sizeof(TyOwnRec));
    if (!r) ty_ll_oom();
    r->data = data;
    r->base = base;
    r->ownslot = ownslot;
    r->bytes = bytes;
    r->escaped = 0;
    if (ty_bump_is_mt()) {
        if (ty_sc_tover > 0 || ty_sc_tn <= 0) { free(r); return NULL; }
        r->next = ty_sc_t[ty_sc_tn - 1].head;
        ty_sc_t[ty_sc_tn - 1].head = r;
    } else {
        if (ty_sc_gover > 0 || ty_sc_gn <= 0) { free(r); return NULL; }
        r->next = ty_sc_g[ty_sc_gn - 1].head;
        ty_sc_g[ty_sc_gn - 1].head = r;
    }
    return r;
}

void ty_ll_scope_begin(void) {
    if (ty_bump_is_mt()) {
        if (ty_sc_tover > 0) { ty_sc_tover++; return; }
        if (ty_sc_tn >= TY_SCOPE_MAX) { ty_sc_tover = 1; return; }
        ty_sc_t[ty_sc_tn].head = NULL;
        ty_sc_tn++;
        return;
    }
    if (ty_sc_gover > 0) { ty_sc_gover++; return; }
    if (ty_sc_gn >= TY_SCOPE_MAX) { ty_sc_gover = 1; return; }
    ty_sc_g[ty_sc_gn].head = NULL;
    ty_sc_gn++;
}

void ty_ll_scope_end(void) {
    if (ty_bump_is_mt()) {
        if (ty_sc_tover > 0) { ty_sc_tover--; return; }
        if (ty_sc_tn <= 0) return;
        TyOwnScope *sc = &ty_sc_t[ty_sc_tn - 1];
        TyOwnRec *e = sc->head;
        sc->head = NULL;
        ty_sc_tn--;
        while (e) {
            TyOwnRec *nx = e->next;
            if (e->escaped) {
                e->escaped = 0;
                if (ty_sc_tn > 0) {
                    e->next = ty_sc_t[ty_sc_tn - 1].head;
                    ty_sc_t[ty_sc_tn - 1].head = e;
                } else {
                    if (e->ownslot) *e->ownslot = NULL;
                    free(e);
                }
            } else {
                free(e->base);
                free(e);
            }
            e = nx;
        }
        return;
    }
    if (ty_sc_gover > 0) { ty_sc_gover--; return; }
    if (ty_sc_gn <= 0) return;
    TyOwnScope *sc = &ty_sc_g[ty_sc_gn - 1];
    TyOwnRec *e = sc->head;
    sc->head = NULL;
    ty_sc_gn--;
    while (e) {
        TyOwnRec *nx = e->next;
        if (e->escaped) {
            e->escaped = 0;
            if (ty_sc_gn > 0) {
                e->next = ty_sc_g[ty_sc_gn - 1].head;
                ty_sc_g[ty_sc_gn - 1].head = e;
            } else {
                if (e->ownslot) *e->ownslot = NULL;
                free(e);
            }
        } else {
            free(e->base);
            free(e);
        }
        e = nx;
    }
}

void ty_ll_scope_pin(const void *p) {
    if (!p) return;
    TyOwnRec *e = NULL;
    if (ty_bump_is_mt()) {
        if (ty_sc_tover > 0 || ty_sc_tn <= 0) return;
        e = ty_sc_t[ty_sc_tn - 1].head;
    } else {
        if (ty_sc_gover > 0 || ty_sc_gn <= 0) return;
        e = ty_sc_g[ty_sc_gn - 1].head;
    }
    uintptr_t pv = (uintptr_t)p;
    while (e) {
        uintptr_t d = (uintptr_t)e->data;
        if (pv >= d && pv < d + (uintptr_t)e->bytes) {
            e->escaped = 1;
            return;
        }
        e = e->next;
    }
}

typedef struct {
    uint64_t magic;
    uint64_t bytes;
    void *own;
    _Atomic uint64_t pad;
} TyBufHdr;
#define TY_BUF_HDR ((size_t)sizeof(TyBufHdr))

static int ty_in_scratch(void) {
    if (ty_cell_arena) return 1;
    if (ty_esc_on) return 0;
    if (ty_bump_is_mt()) return ty_reg_tn > 0;
    return ty_reg_gn > 0;
}

static int ty_buf_root_ctx(void) {
    if (ty_cell_arena || ty_esc_on) return 0;
    if (ty_bump_is_mt()) return ty_reg_tn == 0;
    return ty_reg_gn == 0;
}

static void *ty_buf_alloc(size_t bytes, int zero) {
    if (bytes < TY_LARGE_MIN && !ty_buf_root_ctx()) {
        void *p = ty_bump(bytes);
        if (zero && p) memset(p, 0, bytes);
        return p;
    }
    void *base = NULL;
    if (!ty_in_scratch()) {
        TyBufHdr *h = (TyBufHdr *)malloc(TY_BUF_HDR + bytes);
        if (!h) ty_ll_oom();
        h->magic = TY_BUF_MAGIC_M;
        h->bytes = (uint64_t)bytes;
        h->own = NULL;
        base = (void *)h;
        if (!ty_esc_on && ty_scope_active()) {
            void *d = (char *)base + TY_BUF_HDR;
            h->own = ty_scope_track(d, base, &h->own, (long long)bytes);
        }
    } else {
        TyBufHdr *h = (TyBufHdr *)ty_bump(TY_BUF_HDR + bytes);
        h->magic = TY_BUF_MAGIC_B;
        h->bytes = (uint64_t)bytes;
        h->own = NULL;
        base = (void *)h;
    }
    void *d = (char *)base + TY_BUF_HDR;
    if (zero) memset(d, 0, bytes);
    return d;
}

static int ty_buf_alloc_is_heap(size_t bytes) {
    if (ty_buf_root_ctx()) return 1;
    if (bytes >= TY_LARGE_MIN && ty_esc_on) return 1;
    return 0;
}

/* Grow a buffer in place when it is the most recent allocation of the
 * current bump/escape/cell arena: the old storage is extended by moving the
 * arena cursor, so no copy or abandoned prefix is needed. */
static void *ty_buf_extend_raw(void *old, size_t oldbytes, size_t newbytes) {
    if (!old) return NULL;
    size_t olda = (oldbytes + 15u) & ~(size_t)15u;
    size_t newa = (newbytes + 15u) & ~(size_t)15u;
    if (newa <= olda) return old;
    size_t grow = newa - olda;
    if (ty_cell_arena) {
        TyCellBlk *c = ty_cell_arena->cur;
        if (!c) return NULL;
        char *base = (char *)c + TY_CELL_HDR;
        if ((char *)old + olda == base + c->used &&
                c->cap - c->used >= grow) {
            c->used += grow;
            return old;
        }
        return NULL;
    }
    if (ty_esc_on) {
        if (ty_esc_blk && (char *)old + olda == ty_esc_cur &&
                (size_t)(ty_esc_end - ty_esc_cur) >= grow) {
            ty_esc_cur += grow;
            return old;
        }
        return NULL;
    }
    if (ty_bump_is_mt()) {
        if (ty_blk_t && (char *)old + olda == ty_bump_cur &&
                (size_t)(ty_bump_end - ty_bump_cur) >= grow) {
            ty_bump_cur += grow;
            return old;
        }
        return NULL;
    }
    if (ty_blk_g && (char *)old + olda == ty_bump_gcur &&
            (size_t)(ty_bump_gend - ty_bump_gcur) >= grow) {
        ty_bump_gcur += grow;
        return old;
    }
    return NULL;
}

static void *ty_buf_grow(void *old, size_t oldbytes, size_t newbytes,
                         size_t copylen) {
    TyBufHdr *h = NULL;
    int is_b = 0;
    if (old && !ty_cell_arena && (((uintptr_t)old & 15u) == 0)) {
        h = (TyBufHdr *)((char *)old - TY_BUF_HDR);
        if (h->magic == TY_BUF_MAGIC_M) {
            TyOwnRec *r = (TyOwnRec *)h->own;
            TyBufHdr *nh = (TyBufHdr *)realloc(h, TY_BUF_HDR + newbytes);
            if (!nh) ty_ll_oom();
            nh->magic = TY_BUF_MAGIC_M;
            nh->bytes = (uint64_t)newbytes;
            nh->own = r;
            if (r) {
                r->data = (char *)nh + TY_BUF_HDR;
                r->base = nh;
                r->ownslot = &nh->own;
                r->bytes = (long long)newbytes;
            }
            return (char *)nh + TY_BUF_HDR;
        }
        if (h->magic == TY_BUF_MAGIC_B) is_b = 1;
    }
    if (old) {
        void *nd = ty_buf_extend_raw(old, oldbytes, newbytes);
        if (nd) {
            if (is_b && h) h->bytes = (uint64_t)newbytes;
            return nd;
        }
    }
    void *nd = ty_buf_alloc(newbytes, 0);
    if (old && copylen > 0) memcpy(nd, old, copylen);
    return nd;
}

/* Closure environment allocation: scratch/regional contexts keep raw bump
 * storage (freed with the region); root contexts use an untracked
 * malloc-header block so eligible closure-slot cleanup can release it via
 * ty_ll_buf_release without scope tracking risking an escaping env. */
void *ty_ll_alloc_env(long long n) {
    if (n < 1) n = 1;
    if (ty_cell_arena || ty_in_scratch()) {
        void *p = ty_bump((size_t)n);
        memset(p, 0, (size_t)n);
        return p;
    }
    TyBufHdr *h = (TyBufHdr *)malloc(TY_BUF_HDR + (size_t)n);
    if (!h) ty_ll_oom();
    h->magic = TY_BUF_MAGIC_M;
    h->bytes = (uint64_t)n;
    h->own = NULL;
    atomic_init(&h->pad, 1);
    void *d = (char *)h + TY_BUF_HDR;
    memset(d, 0, (size_t)n);
    return d;
}

/* Closure environment reference counting: env blocks allocated by
 * ty_ll_alloc_env (MAGIC_M) store atomic refs in TyBufHdr.pad. Scratch/raw
 * bump env blocks have no M header and retain/release are no-ops. */
void ty_ll_env_retain(void *p) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    if (h->magic != TY_BUF_MAGIC_M) return;
    if (!ty_bump_is_mt()) {
        uint64_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
        atomic_store_explicit(&h->pad, c + 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&h->pad, 1, memory_order_relaxed);
}

void ty_ll_env_set_finalizer(void *p, void *fin) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    if (h->magic == TY_BUF_MAGIC_M) h->own = fin;
}

void ty_ll_env_release(void *p) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    if (h->magic != TY_BUF_MAGIC_M) return;
    if (!ty_bump_is_mt()) {
        uint64_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
        if (c > 1) {
            atomic_store_explicit(&h->pad, c - 1, memory_order_relaxed);
            return;
        }
    } else if (atomic_fetch_sub_explicit(&h->pad, 1, memory_order_acq_rel) > 1) {
        return;
    }
    void *fin = h->own;
    h->own = NULL;
    h->magic = 0;
    if (fin) {
        typedef void (*TyEnvFin)(void *);
        ((TyEnvFin)fin)(p);
    }
    free(h);
}

/* Release a malloc-header array/vector data buffer created by ty_buf_alloc.
 * Raw bump/escape/cell buffers have no M header and stay arena-owned; if the
 * buffer is tracked by a function scope, detach the scope record so the
 * scope cannot free it a second time (scope_end tolerates NULL base). */
void ty_ll_buf_release(void *data) {
    if (!data || ((uintptr_t)data & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)data - TY_BUF_HDR);
    if (h->magic != TY_BUF_MAGIC_M) return;
    if (h->own) {
        TyOwnRec *r = (TyOwnRec *)h->own;
        r->base = NULL;
        r->data = NULL;
        r->ownslot = NULL;
    }
    h->magic = 0;
    free(h);
}

static char *ty_ll_str_alloc(long long n) {
    if (n < 0) {
        fprintf(stderr, "tycho: string length %lld out of range\n", n);
        exit(1);
    }
    if (ty_cell_arena) {
        char *base = (char *)malloc((size_t)n + 9u);
        if (!base) ty_ll_oom();
        *(long long *)base = n;
        char *data = base + 8;
        data[n] = '\0';
        return data;
    }
    if ((size_t)n + 1u >= TY_LARGE_MIN && !ty_esc_on &&
            ty_scope_active()) {
        char *base = (char *)malloc((size_t)n + 9u);
        if (!base) ty_ll_oom();
        *(long long *)base = n;
        char *data = base + 8;
        data[n] = '\0';
        ty_scope_track(data, base, NULL, n + 1);
        return data;
    }
    char *base = (char *)ty_bump((size_t)(8 + n + 1));
    *(long long *)base = n;
    char *data = base + 8;
    data[n] = '\0';
    return data;
}

/* Short copies stay inline: the call into the platform memcpy costs more than
 * an overlapping 8/4-byte move for the sub-16-byte pieces string builders
 * handle. Larger copies still go to memcpy. */
static inline void ty_ll_mcpy(char *d, const char *s, long long n) {
    if (n >= 8) {
        if (n <= 16) {
            uint64_t h, t;
            memcpy(&h, s, 8);
            memcpy(&t, s + n - 8, 8);
            memcpy(d, &h, 8);
            memcpy(d + n - 8, &t, 8);
            return;
        }
    } else if (n >= 4) {
        uint32_t h, t;
        memcpy(&h, s, 4);
        memcpy(&t, s + n - 4, 4);
        memcpy(d, &h, 4);
        memcpy(d + n - 4, &t, 4);
        return;
    } else {
        for (long long i = 0; i < n; i++) d[i] = s[i];
        return;
    }
    memcpy(d, s, (size_t)n);
}

static char *ty_ll_str_new(const char *b, long long n) {
    char *r = ty_ll_str_alloc(n);
    if (n > 0 && b) ty_ll_mcpy(r, b, n);
    return r;
}

long long ty_ll_str_len(const char *s) {
    if (!s) return 0;
    long long n = ((const long long *)s)[-1];
    return n < 0 ? ~n : n;
}

char *ty_ll_str_clone(const char *s) {
    long long n = ty_ll_str_len(s);
    return ty_ll_str_new(s, n);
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
    if (la > 0) ty_ll_mcpy(r, a, la);
    if (lb > 0) ty_ll_mcpy(r + la, b, lb);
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
        if (l > 0) ty_ll_mcpy(r + off, p[i], l);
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

/* Geometric in-place string accumulator (`out = out + piece`). The append
 * state remembers the buffer this accumulator owns; the first append copies the
 * initial (possibly shared/literal) string into a fresh buffer, and later
 * appends grow geometrically in place. Mirrors the C runtime's TychoStrAppend
 * soundness contract (a moved/aliased binding never reuses the state). */
typedef struct {
    char *data;
    long long cap;
} LLStrAppend;

static long long ty_ll_str_append_room(char **slot, LLStrAppend *st, long long extra) {
    const char *s = *slot;
    long long len = ty_ll_str_len(s);
    if (len < 0 || extra < 0 || len > INT64_MAX - extra - 1) ty_ll_oom();
    long long need = len + extra + 1;
    long long cap = (st->data == *slot) ? st->cap : 0;
    if (need > cap) {
        long long nc = cap ? cap : 16;
        while (nc < need) {
            if (nc > INT64_MAX / 2) { nc = need; break; }
            nc *= 2;
        }
        char *base = (char *)ty_bump((size_t)nc + 8u);
        char *data = base + 8;
        *(long long *)base = len;
        if (len > 0 && s) memcpy(data, s, (size_t)len);
        data[len] = '\0';
        *slot = data;
        st->data = data;
        st->cap = nc;
    }
    return len;
}

void ty_ll_str_append(char **slot, LLStrAppend *st, const char *e) {
    long long el = ty_ll_str_len(e);
    long long len = ty_ll_str_append_room(slot, st, el);
    if (el > 0 && e) memmove(*slot + len, e, (size_t)el);
    len += el;
    (*slot)[len] = '\0';
    ((long long *)*slot)[-1] = len;
}

void ty_ll_str_append_char(char **slot, LLStrAppend *st, long long c) {
    long long len = ty_ll_str_append_room(slot, st, 1);
    (*slot)[len++] = (char)c;
    (*slot)[len] = '\0';
    ((long long *)*slot)[-1] = len;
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
    if (la > 0) ty_ll_mcpy(r, a, la);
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

char *ty_ll_str_substr(const char *s, long long start, long long end) {
    long long n = ty_ll_str_len(s);
    if (!s) s = "";
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (end < start) end = start;
    return ty_ll_str_new(s + start, end - start);
}

long long ty_ll_str_find(const char *s, const char *sub) {
    long long ls = ty_ll_str_len(s), lsub = ty_ll_str_len(sub);
    const char *sd = s ? s : "", *pd = sub ? sub : "";
    if (lsub == 0) return 0;
    if (lsub > ls) return -1;
    for (long long i = 0; i + lsub <= ls; i++) {
        if (sd[i] == pd[0] && memcmp(sd + i + 1, pd + 1, (size_t)(lsub - 1)) == 0)
            return i;
    }
    return -1;
}

char *ty_ll_bytes_from_i64(const long long *p, long long n) {
    if (n < 0) n = 0;
    char *r = ty_ll_str_alloc(n);
    for (long long i = 0; i < n; i++)
        r[i] = (char)(p ? (p[i] & 0xFF) : 0);
    return r;
}

char *ty_ll_bytes_new(long long n) {
    if (n < 0) n = 0;
    return ty_ll_str_alloc(n);
}

void ty_ll_put_le(char *dst, long long v, long long n) {
    if (!dst || n < 1) return;
    unsigned long long u = (unsigned long long)v;
    for (long long i = 0; i < n && i < 8; i++)
        ((unsigned char *)dst)[i] = (unsigned char)((u >> (i * 8)) & 0xFFu);
}

long long ty_ll_get_le(const char *src, long long n) {
    unsigned long long u = 0;
    if (!src || n < 1) return 0;
    for (long long i = 0; i < n && i < 8; i++)
        u |= ((unsigned long long)((const unsigned char *)src)[i]) << (i * 8);
    return (long long)u;
}

void ty_ll_unpack_expect(const char *b, long long size, const char *tname) {
    long long n = ty_ll_str_len(b);
    if (n != size) {
        fprintf(stderr, "from_bytes$(%s): expected %lld bytes, got %lld\n",
                tname ? tname : "?", size, n);
        exit(1);
    }
}

void ty_ll_unpack_arr_expect(const char *b, long long esz, const char *tname) {
    long long n = ty_ll_str_len(b);
    if (esz <= 0 || n % esz != 0) {
        fprintf(stderr, "from_bytes$(%s): length %lld is not a multiple of %lld\n",
                tname ? tname : "?", n, esz);
        exit(1);
    }
}

/* push([int], bytes): each byte widens to one element; push([u8], bytes):
 * each byte as itself. Both grow geometrically and copy existing elements. */
void ty_ll_arr_int_append_bytes(TyArr *a, const char *b) {
    long long n = ty_ll_str_len(b);
    if (n <= 0) return;
    long long need = a->len + n;
    if (need < a->len) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    if (need > a->cap) {
        long long nc = a->cap > 0 ? a->cap : 4;
        while (nc < need) {
            if (nc > 1152921504606846976LL) { nc = need; break; }
            nc *= 2;
        }
        long long *nd = (long long *)ty_buf_grow(a->data,
            (size_t)a->cap * sizeof(long long),
            (size_t)nc * sizeof(long long),
            (size_t)a->len * sizeof(long long));
        a->data = nd;
        a->cap = nc;
    }
    long long *d = (long long *)a->data;
    for (long long i = 0; i < n; i++)
        d[a->len + i] = (unsigned char)b[i];
    a->len = need;
}

void ty_ll_arr_u8_append_bytes(TyArr *a, const char *b) {
    long long n = ty_ll_str_len(b);
    if (n <= 0) return;
    long long need = a->len + n;
    if (need < a->len) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    if (need > a->cap) {
        long long nc = a->cap * 2;
        if (nc < need) nc = need;
        char *nd = (char *)ty_buf_grow(a->data, (size_t)a->cap,
            (size_t)nc, (size_t)a->len);
        a->data = nd;
        a->cap = nc;
    }
    memcpy((char *)a->data + a->len, b, (size_t)n);
    a->len = need;
}

static inline __attribute__((always_inline)) int ty_ll_str_eq_i(const char *a, const char *b) {
    const char *ad = a ? a : "";
    const char *bd = b ? b : "";
    if (ad[0] != bd[0]) return 0;
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    if (la != lb) return 0;
    if (la == 0 || a == b) return 1;
    if (la <= 8) {
        for (long long i = 1; i < la; i++) if (ad[i] != bd[i]) return 0;
        return 1;
    }
    return memcmp(ad + 1, bd + 1, (size_t)(la - 1)) == 0;
}

int ty_ll_str_eq(const char *a, const char *b) {
    return ty_ll_str_eq_i(a, b);
}

int ty_ll_str_cmp(const char *a, const char *b) {
    const char *ad = a ? a : "";
    const char *bd = b ? b : "";
    unsigned char c0 = (unsigned char)ad[0], d0 = (unsigned char)bd[0];
    if (c0 != d0) return c0 < d0 ? -1 : 1;
    long long la = ty_ll_str_len(a), lb = ty_ll_str_len(b);
    long long n = la < lb ? la : lb;
    if (n <= 8) {
        for (long long i = 1; i < n; i++) {
            unsigned char ca = (unsigned char)ad[i], cb = (unsigned char)bd[i];
            if (ca != cb) return ca < cb ? -1 : 1;
        }
        return la < lb ? -1 : (la > lb ? 1 : 0);
    }
    int c = memcmp(ad + 1, bd + 1, (size_t)(n - 1));
    if (c != 0) return c < 0 ? -1 : 1;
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

__attribute__((cold, noreturn))
void ty_ll_arr_oob_die(long long i, long long n, const char *file, long long line) {
    fprintf(stderr, "tycho: index %lld out of bounds (len %lld)\n", i, n);
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_arr_oob(long long i, long long n, const char *file, long long line) {
    if (i >= 0 && i < n) return;
    ty_ll_arr_oob_die(i, n, file, line);
}

__attribute__((cold, noreturn))
void ty_ll_vec_oob_die(long long i, long long n) {
    fprintf(stderr, "tycho: index %lld out of bounds (len %lld)\n", i, n);
    exit(1);
}

void ty_ll_vec_oob(long long i, long long n) {
    if (i >= 0 && i < n) return;
    ty_ll_vec_oob_die(i, n);
}

void ty_ll_aw_len(long long a, long long b, const char *file, long long line) {
    if (a == b) return;
    fprintf(stderr, "tycho: element-wise arithmetic on arrays of different lengths (%lld and %lld)\n", a, b);
    ty_ll_at(file, line);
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

__attribute__((always_inline)) extern inline char *ty_ll_int_to_str(long long n) {
    char tmp[24];
    int i = (int)sizeof tmp;
    unsigned long long u = n < 0 ? -(unsigned long long)n : (unsigned long long)n;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    if (n < 0) tmp[--i] = '-';
    int m = (int)sizeof tmp - i;
    char *r = ty_ll_str_alloc(m);
    ty_ll_mcpy(r, tmp + i, m);
    return r;
}

__attribute__((always_inline)) extern inline char *ty_ll_uint_to_str(long long un) {
    unsigned long long u = (unsigned long long)un;
    char tmp[24];
    int i = (int)sizeof tmp;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    int m = (int)sizeof tmp - i;
    char *r = ty_ll_str_alloc(m);
    ty_ll_mcpy(r, tmp + i, m);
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

#ifndef _WIN32
static locale_t       ty_ll_c_numeric;
static pthread_once_t ty_ll_c_numeric_once = PTHREAD_ONCE_INIT;

static void ty_ll_c_numeric_init(void) {
    ty_ll_c_numeric = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
}
#endif

static int ty_ll_fix_decimal_point(char *s, int n) {
    struct lconv *lc = localeconv();
    const char *dp = (lc && lc->decimal_point && lc->decimal_point[0])
                         ? lc->decimal_point : ".";
    size_t dplen = strlen(dp);
    if (dplen == 1 && dp[0] == '.') return n;
    char *at = strstr(s, dp);
    if (!at) return n;
    *at = '.';
    memmove(at + 1, at + dplen, (size_t)((s + n) - (at + dplen)) + 1);
    return n - (int)dplen + 1;
}

char *ty_ll_float_to_str(double x) {
    char tmp[64];
    int m;
#ifndef _WIN32
    pthread_once(&ty_ll_c_numeric_once, ty_ll_c_numeric_init);
    if (ty_ll_c_numeric) {
        locale_t prev = uselocale(ty_ll_c_numeric);
        m = ty_ll_fmt_shortest(tmp, sizeof tmp, x);
        uselocale(prev);
    } else
#endif
    {
        m = ty_ll_fmt_shortest(tmp, sizeof tmp, x);
        m = ty_ll_fix_decimal_point(tmp, m);
    }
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

long long tycho_test_make_locale_hostile(void) {
    static const char *cands[] = { "", "da_DK.UTF-8", "da_DK.utf8", "da_DK",
                                   "de_DE.UTF-8", "fr_FR.UTF-8",
                                   "Danish_Denmark.1252", "German_Germany.1252",
                                   "French_France.1252", NULL };
    for (int i = 0; cands[i]; i++) {
        if (!setlocale(LC_NUMERIC, cands[i])) continue;
        struct lconv *lc = localeconv();
        if (lc && lc->decimal_point && strcmp(lc->decimal_point, ".") != 0) return 1;
    }
    setlocale(LC_NUMERIC, "C");
    return 0;
}

long long tycho_test_float_roundtrip_prec(double x, long long prec) {
#ifndef _WIN32
    pthread_once(&ty_ll_c_numeric_once, ty_ll_c_numeric_init);
    if (!ty_ll_c_numeric) return -1;
    char tmp[64];
    locale_t prev = uselocale(ty_ll_c_numeric);
    snprintf(tmp, sizeof tmp, "%.*g", (int)prec, x);
    double back = strtod(tmp, NULL);
    uselocale(prev);
    return (back == x && signbit(back) == signbit(x)) ? 1 : 0;
#else
    (void)prec;
    return -1;
#endif
}

long long tycho_test_float_roundtrip(double x) {
#ifndef _WIN32
    pthread_once(&ty_ll_c_numeric_once, ty_ll_c_numeric_init);
    if (!ty_ll_c_numeric) return -1;
    char *s = ty_ll_float_to_str(x);
    locale_t prev = uselocale(ty_ll_c_numeric);
    double back = strtod(s, NULL);
    uselocale(prev);
    return (back == x && signbit(back) == signbit(x)) ? 1
           : (x != x && back != back) ? 1 : 0;
#else
    return -1;
#endif
}

/* -------- deterministic hashes for the `hash(x)` builtin ---------------- */
static uint64_t ty_ll_hash_i64_det_raw(long long k) {
    uint64_t x = ((uint64_t)k ^ UINT64_C(0x9e3779b97f4a7c15)) + UINT64_C(0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)) * UINT64_C(0x94d049bb133111eb);
    return x ^ (x >> 31);
}

long long ty_ll_hash_i64_det(long long k) {
    return (long long)ty_ll_hash_i64_det_raw(k);
}

long long ty_ll_hash_f64_det(double x) {
    uint64_t bits;
    if (x == 0.0) x = 0.0;
    memcpy(&bits, &x, sizeof bits);
    return (long long)ty_ll_hash_i64_det_raw((long long)bits);
}

#define TY_LL_SIPROUND(v0, v1, v2, v3) do { \
    v0 += v1; v1 = (v1 << 13) | (v1 >> 51); v1 ^= v0; v0 = (v0 << 32) | (v0 >> 32); \
    v2 += v3; v3 = (v3 << 16) | (v3 >> 48); v3 ^= v2; \
    v0 += v3; v3 = (v3 << 21) | (v3 >> 43); v3 ^= v0; \
    v2 += v1; v1 = (v1 << 17) | (v1 >> 47); v1 ^= v2; v2 = (v2 << 32) | (v2 >> 32); \
} while (0)

static uint64_t ty_ll_siphash13(const unsigned char *in, uint64_t inlen,
                                uint64_t k0, uint64_t k1) {
    uint64_t v0 = UINT64_C(0x736f6d6570736575) ^ k0;
    uint64_t v1 = UINT64_C(0x646f72616e646f6d) ^ k1;
    uint64_t v2 = UINT64_C(0x6c7967656e657261) ^ k0;
    uint64_t v3 = UINT64_C(0x7465646279746573) ^ k1;
    uint64_t b = inlen << 56;
    uint64_t whole = inlen - (inlen % 8);
    const unsigned char *end = in + whole;
    for (; in != end; in += 8) {
        uint64_t m = 0;
        for (int i = 0; i < 8; i++) m |= (uint64_t)in[i] << (8 * i);
        v3 ^= m; TY_LL_SIPROUND(v0, v1, v2, v3); v0 ^= m;
    }
    uint64_t left = inlen & 7;
    for (uint64_t i = 0; i < left; i++) b |= (uint64_t)in[i] << (8 * i);
    v3 ^= b; TY_LL_SIPROUND(v0, v1, v2, v3); v0 ^= b;
    v2 ^= 0xff;
    TY_LL_SIPROUND(v0, v1, v2, v3);
    TY_LL_SIPROUND(v0, v1, v2, v3);
    TY_LL_SIPROUND(v0, v1, v2, v3);
    return v0 ^ v1 ^ v2 ^ v3;
}

long long ty_ll_hash_str_det(const char *s) {
    long long n = ty_ll_str_len(s);
    return (long long)ty_ll_siphash13((const unsigned char *)(s ? s : ""),
        (uint64_t)n, UINT64_C(0x736f6d6570736575), UINT64_C(0x646f72616e646f6d));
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
    out->data = cap > 0 ? ty_buf_alloc((size_t)cap * (size_t)esz, 1) : NULL;
}

void ty_ll_arr_reserve_add(void *p, long long esz, long long extra) {
    if (!p || extra <= 0) return;
    if (esz < 1) esz = 1;
    TyArr *a = (TyArr *)p;
    if (extra > 0x7fffffffffffffffLL - a->len) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    long long need = a->len + extra;
    if (need <= a->cap) return;
    long long nc = a->cap > 0 ? a->cap : 4;
    while (nc < need) {
        if (nc > 0x3fffffffffffffffLL) { nc = need; break; }
        nc *= 2;
    }
    if ((unsigned long long)nc > (unsigned long long)(SIZE_MAX / (size_t)esz)) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    void *nd = ty_buf_grow(a->data, (size_t)a->cap * (size_t)esz,
        (size_t)nc * (size_t)esz, (size_t)a->len * (size_t)esz);
    a->data = nd;
    a->cap = nc;
}

void ty_ll_arr_push(TyArr *a, const void *elem, long long esz) {
    if (esz < 1) esz = 1;
    if (a->len >= a->cap) {
        long long nc = a->cap ? a->cap * 2 : 4;
        void *nd = ty_buf_grow(a->data, (size_t)a->cap * (size_t)esz,
            (size_t)nc * (size_t)esz, (size_t)a->len * (size_t)esz);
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
    out->data = n > 0 ? ty_buf_alloc((size_t)n * (size_t)esz, 0) : NULL;
    if (n > 0 && src->data)
        memcpy(out->data, (const char *)src->data + lo * esz, (size_t)n * (size_t)esz);
}

void ty_ll_arr_view(TyArr *out, const TyArr *src, long long has_start,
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
    out->data = n > 0 ? (void *)((char *)src->data + lo * esz) : NULL;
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
    out->data = n > 0 ? ty_buf_alloc((size_t)n * (size_t)esz, 0) : NULL;
    if (n > 0 && src->data)
        memcpy(out->data, src->data, (size_t)n * (size_t)esz);
}

char *ty_ll_read_file(const char *path) {
    if (!path) return ty_ll_str_new("", 0);
    FILE *f = fopen(path, "rb");
    if (!f) return ty_ll_str_new("", 0);
    size_t cap = 4096, n = 0;
    char *b = (char *)malloc(cap);
    if (!b) { fclose(f); ty_ll_oom(); }
    size_t r;
    while ((r = fread(b + n, 1, cap - n, f)) > 0) {
        n += r;
        if (n == cap) {
            cap *= 2;
            char *nb = (char *)realloc(b, cap);
            if (!nb) { free(b); fclose(f); ty_ll_oom(); }
            b = nb;
        }
    }
    fclose(f);
    char *out = ty_ll_str_new(b, (long long)n);
    free(b);
    return out;
}

int ty_ll_write_file(const char *path, const char *data) {
    if (!path) return 0;
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    long long n = ty_ll_str_len(data);
    size_t w = 0;
    if (n > 0) w = fwrite(data ? data : "", 1, (size_t)n, f);
    int cerr = fclose(f);
    return (cerr == 0 && (n <= 0 || w == (size_t)n)) ? 1 : 0;
}

char *ty_ll_getenv(const char *name) {
    const char *v = getenv(name ? name : "");
    if (!v) return ty_ll_str_new("", 0);
    return ty_ll_str_new(v, (long long)strlen(v));
}

void ty_ll_list_dir(TyArr *out, const char *path) {
    ty_ll_arr_new(out, 4, (long long)sizeof(char *));
    DIR *d = opendir(path ? path : "");
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.' &&
            (de->d_name[1] == '\0' || (de->d_name[1] == '.' && de->d_name[2] == '\0')))
            continue;
        char *e = ty_ll_str_new(de->d_name, (long long)strlen(de->d_name));
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
    }
    closedir(d);
}

void ty_ll_str_split(TyArr *out, const char *s, const char *sep) {
    long long sl = ty_ll_str_len(s), pl = ty_ll_str_len(sep);
    const char *sd = s ? s : "", *pd = sep ? sep : "";
    if (pl == 0) {
        fprintf(stderr, "tycho: split with an empty separator\n");
        exit(1);
    }
    ty_ll_arr_new(out, 4, (long long)sizeof(char *));
    long long start = 0, i = 0;
    while (i + pl <= sl) {
        if (memcmp(sd + i, pd, (size_t)pl) == 0) {
            char *field = ty_ll_str_new(sd + start, i - start);
            ty_ll_arr_push(out, &field, (long long)sizeof(char *));
            i += pl;
            start = i;
        } else {
            i++;
        }
    }
    char *tail = ty_ll_str_new(sd + start, sl - start);
    ty_ll_arr_push(out, &tail, (long long)sizeof(char *));
}

double ty_ll_pow(double a, double b) { return pow(a, b); }
double ty_ll_sqrt(double a) { return sqrt(a); }
double ty_ll_floor(double a) { return floor(a); }
double ty_ll_fabs(double a) { return fabs(a); }

char *ty_ll_input(void) {
    size_t cap = 128, n = 0;
    char *b = (char *)malloc(cap);
    if (!b) ty_ll_oom();
    fflush(stdout);
    int c;
    while ((c = getchar()) != EOF && c != '\n') {
        if (n + 1 >= cap) {
            cap *= 2;
            char *nb = (char *)realloc(b, cap);
            if (!nb) { free(b); ty_ll_oom(); }
            b = nb;
        }
        b[n++] = (char)c;
    }
    char *r = ty_ll_str_new(b, (long long)n);
    free(b);
    return r;
}

char *ty_ll_read_all(void) {
    size_t cap = 4096, n = 0;
    char *b = (char *)malloc(cap);
    if (!b) ty_ll_oom();
    int c;
    while ((c = getchar()) != EOF) {
        if (n + 1 >= cap) {
            cap *= 2;
            char *nb = (char *)realloc(b, cap);
            if (!nb) { free(b); ty_ll_oom(); }
            b = nb;
        }
        b[n++] = (char)c;
    }
    char *r = ty_ll_str_new(b, (long long)n);
    free(b);
    return r;
}

void ty_ll_args(TyArr *out) {
    ty_ll_arr_new(out, 4, (long long)sizeof(char *));
    FILE *f = fopen("/proc/self/cmdline", "rb");
    if (!f) {
        char *e = ty_ll_str_new("", 0);
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
        return;
    }
    size_t cap = 256, n = 0;
    char *b = (char *)malloc(cap);
    if (!b) { fclose(f); ty_ll_oom(); }
    int c;
    while ((c = fgetc(f)) != EOF) {
        if (n + 1 >= cap) {
            cap *= 2;
            char *nb = (char *)realloc(b, cap);
            if (!nb) { free(b); fclose(f); ty_ll_oom(); }
            b = nb;
        }
        b[n++] = (char)c;
    }
    fclose(f);
    size_t start = 0;
    for (size_t i = 0; i < n; i++) {
        if (b[i] == '\0') {
            char *e = ty_ll_str_new(b + start, (long long)(i - start));
            ty_ll_arr_push(out, &e, (long long)sizeof(char *));
            start = i + 1;
        }
    }
    if (start < n) {
        char *e = ty_ll_str_new(b + start, (long long)(n - start));
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
    }
    free(b);
    if (out->len == 0) {
        char *e = ty_ll_str_new("", 0);
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
    }
}

long long ty_ll_clock(void) {
    const char *e = getenv("TYCHO_FIXED_CLOCK_NS");
    if (e && *e) return strtoll(e, NULL, 10);
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000LL + (long long)ts.tv_nsec;
}

long long ty_ll_now(void) {
    const char *e = getenv("TYCHO_FIXED_CLOCK_NS");
    if (e && *e) return strtoll(e, NULL, 10) / 1000000000LL;
    return (long long)time(NULL);
}

void ty_ll_exit(long long code) { exit((int)code); }

/* SoA field-buffer helpers: root-context buffers use the malloc-backed
 * header path so growth reallocs instead of abandoning bump prefixes;
 * region/escape/cell buffers stay raw bump with in-place extension when
 * possible. */
static void *ty_buf_alloc_soa(size_t bytes) {
    if (bytes == 0) return NULL;
    if (ty_buf_root_ctx()) return ty_buf_alloc(bytes, 0);
    return ty_bump(bytes);
}

void *ty_ll_buf_copy(const void *src, long long bytes) {
    if (bytes <= 0) return NULL;
    void *p = ty_buf_alloc_soa((size_t)bytes);
    if (src) memcpy(p, src, (size_t)bytes);
    return p;
}

void *ty_ll_buf_grow(const void *old, long long len, long long nc,
                     long long esz) {
    if (nc < 1) nc = 1;
    if (esz < 1) esz = 1;
    size_t oldbytes = len > 0 ? (size_t)len * (size_t)esz : 0;
    size_t newbytes = (size_t)nc * (size_t)esz;
    if (old && !ty_cell_arena && (((uintptr_t)old & 15u) == 0)) {
        TyBufHdr *h = (TyBufHdr *)((char *)old - TY_BUF_HDR);
        if (h->magic == TY_BUF_MAGIC_M) {
            return ty_buf_grow((void *)old, oldbytes, newbytes, oldbytes);
        }
    }
    if (ty_buf_root_ctx()) {
        return ty_buf_grow((void *)old, oldbytes, newbytes, oldbytes);
    }
    if (old) {
        void *nd = ty_buf_extend_raw((void *)old, oldbytes, newbytes);
        if (nd) return nd;
    }
    void *p = ty_bump(newbytes);
    if (old && oldbytes > 0) memcpy(p, old, oldbytes);
    return p;
}

void *ty_ll_buf_slice(const void *src, long long lo, long long n,
                      long long esz) {
    if (n <= 0 || esz < 1) return NULL;
    void *p = ty_buf_alloc_soa((size_t)n * (size_t)esz);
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
    long long *sidx;
    long long sicap;
    long long sitomb;
    long long *hhash;
    long long *hnext;
    long long hcap;
    long long *hbucket;
    long long hbcap;
    int idx_bump;
    int sidx_bump;
    int hb_bump;
    int hh_bump;
    int keys_heap;
    int vals_heap;
    _Atomic long long refs;
    int desc_heap;
} TyMapData;

/* Side indexes up to 1 MiB live in the bump allocator: they are reclaimed
 * with their loop/function/call region (or channel cell arena) instead of
 * leaking a per-map calloc; larger tables keep the heap path and are freed on
 * rehash. */
static int ty_map_in_region(void) {
    if (ty_cell_arena || ty_esc_on) return 1;
    if (ty_bump_is_mt()) return ty_reg_tn > 0;
    return ty_reg_gn > 0;
}

static void *ty_map_idx_alloc(long long n, int *bump) {
    if (n < 1 || (uint64_t)n > (uint64_t)(SIZE_MAX / sizeof(long long))) ty_ll_oom();
    size_t bytes = (size_t)n * sizeof(long long);
    if (ty_map_in_region()) {
        *bump = 1;
        void *p = ty_bump(bytes);
        memset(p, 0, bytes);
        return p;
    }
    *bump = 0;
    void *p = calloc((size_t)n, sizeof(long long));
    if (!p) ty_ll_oom();
    return p;
}

static void ty_map_idx_free(void *p, int bump) {
    if (!p || bump) return;
    free(p);
}

void *ty_ll_map_new(long long cap, long long ksz, long long vsz) {
    if (cap < 0) cap = 0;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = NULL;
    int desc_heap = 0;
    if (ty_buf_root_ctx()) {
        TyBufHdr *h = (TyBufHdr *)malloc(TY_BUF_HDR + sizeof(TyMapData));
        if (!h) ty_ll_oom();
        h->magic = TY_BUF_MAGIC_M;
        h->bytes = (uint64_t)sizeof(TyMapData);
        h->own = NULL;
        atomic_init(&h->pad, 1);
        m = (TyMapData *)((char *)h + TY_BUF_HDR);
        desc_heap = 1;
    } else {
        m = (TyMapData *)ty_bump(sizeof(TyMapData));
    }
    memset(m, 0, sizeof(TyMapData));
    atomic_init(&m->refs, 1);
    m->desc_heap = desc_heap;
    if (cap > 0) {
        size_t kb = (size_t)cap * (size_t)ksz;
        size_t vb = (size_t)cap * (size_t)vsz;
        m->keys_heap = ty_buf_alloc_is_heap(kb);
        m->vals_heap = ty_buf_alloc_is_heap(vb);
        m->keys = ty_buf_alloc(kb, 1);
        m->vals = ty_buf_alloc(vb, 1);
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

void ty_ll_map_retain(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        long long c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        atomic_store_explicit(&m->refs, c + 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&m->refs, 1, memory_order_relaxed);
}

int ty_ll_map_shared(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        return atomic_load_explicit(&m->refs, memory_order_relaxed) > 1;
    }
    return atomic_load_explicit(&m->refs, memory_order_acquire) > 1;
}

void ty_ll_map_drop(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        long long c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        if (c > 0) atomic_store_explicit(&m->refs, c - 1, memory_order_relaxed);
        return;
    }
    long long cur = atomic_load_explicit(&m->refs, memory_order_relaxed);
    while (cur > 0 && !atomic_compare_exchange_weak_explicit(
            &m->refs, &cur, cur - 1, memory_order_acq_rel, memory_order_relaxed)) {}
}

int ty_ll_map_begin_destroy(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        long long c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        if (c > 1) {
            atomic_store_explicit(&m->refs, c - 1, memory_order_relaxed);
            return 0;
        }
        return 1;
    }
    if (atomic_fetch_sub_explicit(&m->refs, 1, memory_order_acq_rel) > 1) return 0;
    return 1;
}

void ty_ll_map_destroy(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (m->keys_heap && m->keys) ty_ll_buf_release(m->keys);
    if (m->vals_heap && m->vals) ty_ll_buf_release(m->vals);
    ty_map_idx_free(m->idx, m->idx_bump);
    ty_map_idx_free(m->sidx, m->sidx_bump);
    ty_map_idx_free(m->hbucket, m->hb_bump);
    ty_map_idx_free(m->hhash, m->hh_bump);
    ty_map_idx_free(m->hnext, m->hh_bump);
    m->keys = NULL;
    m->vals = NULL;
    m->idx = NULL;
    m->sidx = NULL;
    m->hbucket = NULL;
    m->hhash = NULL;
    m->hnext = NULL;
    m->len = 0;
    m->cap = 0;
    m->icap = 0;
    m->sicap = 0;
    m->hbcap = 0;
    m->hcap = 0;
    m->keys_heap = 0;
    m->vals_heap = 0;
    m->idx_bump = 0;
    m->sidx_bump = 0;
    m->hb_bump = 0;
    m->hh_bump = 0;
    atomic_store_explicit(&m->refs, 0, memory_order_relaxed);
    if (m->desc_heap) {
        m->desc_heap = 0;
        ty_ll_buf_release(m);
    }
}

static void ty_ll_map_grow(TyMapData *m, long long ksz, long long vsz) {
    long long nc = m->cap ? m->cap * 2 : 4;
    void *oldk = m->keys;
    void *oldv = m->vals;
    size_t nkb = (size_t)nc * (size_t)ksz;
    size_t nvb = (size_t)nc * (size_t)vsz;
    void *nk = ty_buf_grow(oldk, (size_t)m->cap * (size_t)ksz,
        nkb, (size_t)m->len * (size_t)ksz);
    void *nv = ty_buf_grow(oldv, (size_t)m->cap * (size_t)vsz,
        nvb, (size_t)m->len * (size_t)vsz);
    int kh = m->keys_heap;
    int vh = m->vals_heap;
    if (nk != oldk) kh = kh || ty_buf_alloc_is_heap(nkb);
    if (nv != oldv) vh = vh || ty_buf_alloc_is_heap(nvb);
    m->keys = nk;
    m->vals = nv;
    m->keys_heap = kh;
    m->vals_heap = vh;
    m->cap = nc;
    if (m->hhash) {
        int nbm = 0;
        long long *nh = (long long *)ty_map_idx_alloc(nc, &nbm);
        long long *nn = (long long *)ty_map_idx_alloc(nc, &nbm);
        if (m->len > 0) {
            memcpy(nh, m->hhash, (size_t)m->len * sizeof(long long));
            memcpy(nn, m->hnext, (size_t)m->len * sizeof(long long));
        }
        ty_map_idx_free(m->hhash, m->hh_bump);
        ty_map_idx_free(m->hnext, m->hh_bump);
        m->hhash = nh;
        m->hnext = nn;
        m->hcap = nc;
        m->hh_bump = nbm;
    }
}

/* Composite-key side index: a per-entry 64-bit hash plus bucket chains of
 * entry indices (entry+1, 0 empty). Generated find/slot code computes the
 * structural hash and verifies equality, calling hfind repeatedly to walk
 * hash matches in the bucket; hadd links a newly appended entry. */
void ty_ll_map_hadd(void *p, long long idx, long long hash) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (idx < 0) return;
    if (!m->hhash || m->hcap <= idx) {
        long long nc = m->hcap ? m->hcap * 2 : 8;
        while (nc <= idx) nc *= 2;
        int nbm = 0;
        long long *nh = (long long *)ty_map_idx_alloc(nc, &nbm);
        long long *nn = (long long *)ty_map_idx_alloc(nc, &nbm);
        if (m->hhash && m->len > 0) {
            memcpy(nh, m->hhash, (size_t)m->len * sizeof(long long));
            memcpy(nn, m->hnext, (size_t)m->len * sizeof(long long));
        }
        ty_map_idx_free(m->hhash, m->hh_bump);
        ty_map_idx_free(m->hnext, m->hh_bump);
        m->hhash = nh;
        m->hnext = nn;
        m->hcap = nc;
        m->hh_bump = nbm;
    }
    if (!m->hbucket || m->hbcap < (m->len + 1) * 2 + 2) {
        long long nc = 16;
        while (nc < (m->len + 1) * 2 + 2) nc *= 2;
        int nbm = 0;
        long long *nb = (long long *)ty_map_idx_alloc(nc, &nbm);
        ty_map_idx_free(m->hbucket, m->hb_bump);
        m->hbucket = nb;
        m->hbcap = nc;
        m->hb_bump = nbm;
        for (long long j = 0; j < m->len; j++) {
            long long b = m->hhash[j] & (nc - 1);
            m->hnext[j] = m->hbucket[b];
            m->hbucket[b] = j + 1;
        }
    }
    m->hhash[idx] = hash;
    long long b = hash & (m->hbcap - 1);
    m->hnext[idx] = m->hbucket[b];
    m->hbucket[b] = idx + 1;
}

long long ty_ll_map_hfind(void *p, long long hash, long long prev) {
    if (!p) return -1;
    TyMapData *m = (TyMapData *)p;
    if (m->len <= 0 || !m->hbucket || m->hbcap <= 0) return -1;
    long long cur1;
    if (prev < 0) {
        long long b = hash & (m->hbcap - 1);
        cur1 = m->hbucket[b];
    } else {
        if (prev >= m->len || prev >= m->hcap) return -1;
        cur1 = m->hnext[prev];
    }
    while (cur1 > 0) {
        long long cur = cur1 - 1;
        if (cur >= m->hcap) return -1;
        if (cur < m->len && m->hhash[cur] == hash) return cur;
        cur1 = m->hnext[cur];
    }
    return -1;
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
    int nbm = 0;
    long long *ni = (long long *)ty_map_idx_alloc(nc, &nbm);
    long long *ok = (long long *)m->keys;
    for (long long i = 0; i < m->len; i++) {
        long long mask = nc - 1;
        long long h = (long long)(ty_ll_hash_i(ok[i]) & (unsigned long long)mask);
        while (ni[h] != 0) h = (h + 1) & mask;
        ni[h] = i + 1;
    }
    ty_map_idx_free(m->idx, m->idx_bump);
    m->idx = ni;
    m->icap = nc;
    m->idx_bump = nbm;
    m->itomb = 0;
}

static inline __attribute__((always_inline)) long long ty_ll_map_ifind(TyMapData *m, long long k) {
    if (!m || m->len <= 0) return -1;
    if (!m->idx || m->icap < m->len * 2) {
        /* Lookups never allocate: a map with no usable side index is scanned
         * linearly (insertion/slot paths maintain the index afterwards). */
        long long *ok = (long long *)m->keys;
        for (long long i = 0; i < m->len; i++)
            if (ok[i] == k) return i;
        return -1;
    }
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

static inline __attribute__((always_inline)) unsigned long long ty_ll_hash_s(const char *k) {
    long long n = ty_ll_str_len(k);
    const unsigned char *p = (const unsigned char *)(k ? k : "");
    unsigned long long h = 1469598103934665603ULL;
    for (long long i = 0; i < n; i++) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void ty_ll_map_srehash(TyMapData *m, long long want) {
    long long nc = 16;
    long long need = want * 2;
    while (nc < need) nc *= 2;
    int nbm = 0;
    long long *ni = (long long *)ty_map_idx_alloc(nc, &nbm);
    const char **ok = (const char **)m->keys;
    for (long long i = 0; i < m->len; i++) {
        long long mask = nc - 1;
        long long h = (long long)(ty_ll_hash_s(ok[i]) & (unsigned long long)mask);
        while (ni[h] != 0) h = (h + 1) & mask;
        ni[h] = i + 1;
    }
    ty_map_idx_free(m->sidx, m->sidx_bump);
    m->sidx = ni;
    m->sicap = nc;
    m->sidx_bump = nbm;
    m->sitomb = 0;
}

static inline __attribute__((always_inline)) long long ty_ll_map_sfind(TyMapData *m, const char *k) {
    if (!m || m->len <= 0) return -1;
    if (!m->sidx || m->sicap < m->len * 2) {
        const char **ok = (const char **)m->keys;
        for (long long i = 0; i < m->len; i++)
            if (ty_ll_str_eq_i(ok[i], k)) return i;
        return -1;
    }
    long long mask = m->sicap - 1;
    long long h = (long long)(ty_ll_hash_s(k) & (unsigned long long)mask);
    const char **ok = (const char **)m->keys;
    for (;;) {
        long long v = m->sidx[h];
        if (v == 0) return -1;
        if (v > 0 && ty_ll_str_eq_i(ok[v - 1], k)) return v - 1;
        h = (h + 1) & mask;
    }
}

static inline __attribute__((always_inline)) void ty_ll_map_sput_idx(TyMapData *m, long long i) {
    if ((m->len + m->sitomb + 1) * 2 > m->sicap)
        ty_ll_map_srehash(m, m->len + 1);
    long long mask = m->sicap - 1;
    const char *k = ((const char **)m->keys)[i];
    long long h = (long long)(ty_ll_hash_s(k) & (unsigned long long)mask);
    long long tomb = -1;
    for (;;) {
        long long v = m->sidx[h];
        if (v == 0) break;
        if (v == -1 && tomb < 0) tomb = h;
        else if (v == i + 1) return;
        h = (h + 1) & mask;
    }
    if (tomb >= 0) {
        m->sidx[tomb] = i + 1;
        m->sitomb -= 1;
    } else {
        m->sidx[h] = i + 1;
    }
}

long long ty_ll_map_find_s(void *p, const char *k) {
    return ty_ll_map_sfind((TyMapData *)p, k);
}

void *ty_ll_map_slot_s(void *mvp, const char *k, long long ksz, long long vsz,
                       const void *zero) {
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = *(TyMapData **)mvp;
    if (!m) {
        m = (TyMapData *)ty_ll_map_new(0, ksz, vsz);
        *(TyMapData **)mvp = m;
    }
    long long i = ty_ll_map_sfind(m, k);
    if (i >= 0) return (char *)m->vals + (size_t)i * (size_t)vsz;
    if (m->len >= m->cap) ty_ll_map_grow(m, ksz, vsz);
    i = m->len;
    ((const char **)m->keys)[i] = k;
    memcpy((char *)m->vals + (size_t)i * (size_t)vsz, zero, (size_t)vsz);
    m->len = i + 1;
    if (!m->sidx || (m->len + m->sitomb + 1) * 2 > m->sicap)
        ty_ll_map_srehash(m, m->len);
    else
        ty_ll_map_sput_idx(m, i);
    int32_t l32 = (int32_t)m->len;
    *(int32_t *)((char *)mvp + 8) = l32;
    return (char *)m->vals + (size_t)i * (size_t)vsz;
}

void ty_ll_map_del_s(void *p, long long i, long long ksz, long long vsz) {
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
    if (m->sidx) {
        for (long long j = 0; j < m->sicap; j++) {
            long long v = m->sidx[j];
            if (v == i + 1) {
                m->sidx[j] = -1;
                m->sitomb += 1;
            } else if (v > i + 1) {
                m->sidx[j] = v - 1;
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
        if (m->hhash) {
            memmove(m->hhash + i, m->hhash + i + 1, (size_t)tail * sizeof(long long));
            memmove(m->hnext + i, m->hnext + i + 1, (size_t)tail * sizeof(long long));
        }
    }
    m->len = m->len - 1;
    if (m->hhash && m->hbucket && m->hbcap > 0) {
        memset(m->hbucket, 0, (size_t)m->hbcap * sizeof(long long));
        for (long long j = 0; j < m->len; j++) {
            long long b = m->hhash[j] & (m->hbcap - 1);
            m->hnext[j] = m->hbucket[b];
            m->hbucket[b] = j + 1;
        }
    }
}

void ty_ll_soa_pop_empty(void) {
    fprintf(stderr, "tycho: pop from an empty array\n");
    exit(1);
}

void ty_ll_fn_null_die(void) {
    fprintf(stderr, "tycho: call of a null function value\n");
    exit(1);
}

/* ---- bounded channels, tasks, select and parallel-for helpers ----------
 * The same bounded queue and task lifecycle as runtime/tycho_rt.c, without
 * arenas: payload cells, arguments and results are malloc blocks owned by the
 * queue slot or the task and released with them. Deep copies in and out are
 * the generated clone helpers' work; these functions only move element bytes
 * and synchronize. */

static void ty_ll_conc_die(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    exit(1);
}

typedef struct __attribute__((aligned(64))) {
    _Atomic long long seq;
    long long pos;
    void *val;
    TyCellArena arena;
} LLChanCell;

typedef struct {
    LLChanCell *cells;
    long long cap;
    char _pad0[64];
    _Atomic long long enq;
    char _pad1[64];
    _Atomic long long deq;
    char _pad2[64];
    _Atomic int closed;
    _Atomic int waiters;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    long long esize;
} LLChan;

static void *ty_ll_aligned_alloc64(size_t n) {
#ifdef _WIN32
    unsigned char *p = malloc(n + 63 + 8);
    if (!p) return NULL;
    uintptr_t a = ((uintptr_t)p + 8 + 63) & ~(uintptr_t)63;
    ((uintptr_t *)a)[-1] = (uintptr_t)p;
    return (void *)a;
#else
    return aligned_alloc(64, n);
#endif
}

static void ty_ll_aligned_free64(void *aligned) {
#ifdef _WIN32
    free((void *)((uintptr_t *)aligned)[-1]);
#else
    free(aligned);
#endif
}

static void ty_ll_chan_park(LLChan *ch) {
    pthread_mutex_lock(&ch->mu);
    atomic_fetch_add_explicit(&ch->waiters, 1, memory_order_relaxed);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_nsec += 1000000;
    if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
    pthread_cond_timedwait(&ch->cv, &ch->mu, &ts);
    atomic_fetch_sub_explicit(&ch->waiters, 1, memory_order_relaxed);
    pthread_mutex_unlock(&ch->mu);
}

static void ty_ll_chan_wake(LLChan *ch) {
    if (atomic_load_explicit(&ch->waiters, memory_order_relaxed) > 0) {
        pthread_mutex_lock(&ch->mu);
        pthread_cond_signal(&ch->cv);
        pthread_mutex_unlock(&ch->mu);
    }
}

void *ty_ll_chan_new(long long cap, long long esize) {
    if (cap < 1) ty_ll_conc_die("tycho: channel capacity must be >= 1");
    const size_t max_cells = (size_t)-1 / sizeof(LLChanCell);
    if ((uint64_t)cap > max_cells) ty_ll_conc_die("tycho: channel capacity too large");
    long long c2 = 2;
    while (c2 < cap) {
        if (c2 > INT64_MAX / 2 || (uint64_t)c2 > max_cells / 2)
            ty_ll_conc_die("tycho: channel capacity too large");
        c2 *= 2;
    }
    if (esize < 1) esize = 1;
    LLChan *ch = (LLChan *)malloc(sizeof(LLChan));
    if (!ch) ty_ll_oom();
    ch->cells = (LLChanCell *)ty_ll_aligned_alloc64((size_t)c2 * sizeof(LLChanCell));
    if (!ch->cells) ty_ll_oom();
    memset(ch->cells, 0, (size_t)c2 * sizeof(LLChanCell));
    for (long long i = 0; i < c2; i++) {
        atomic_store_explicit(&ch->cells[i].seq, i, memory_order_relaxed);
        ch->cells[i].pos = 0;
        ch->cells[i].val = malloc((size_t)esize);
        if (!ch->cells[i].val) ty_ll_oom();
    }
    ch->cap = c2;
    ch->esize = esize;
    atomic_store_explicit(&ch->enq, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->deq, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->closed, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->waiters, 0, memory_order_relaxed);
    pthread_mutex_init(&ch->mu, NULL);
    pthread_cond_init(&ch->cv, NULL);
    return ch;
}

static LLChanCell *ty_ll_chan_send_cell(LLChan *ch) {
    long long pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
    int spins = 0;
    for (;;) {
        LLChanCell *c = &ch->cells[pos & (ch->cap - 1)];
        long long d = atomic_load_explicit(&c->seq, memory_order_acquire) - pos;
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->enq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                if (atomic_load_explicit(&ch->closed, memory_order_acquire))
                    ty_ll_conc_die("tycho: send on a closed channel");
                c->pos = pos;
                return c;
            }
        } else if (d < 0) {
            if (atomic_load_explicit(&ch->closed, memory_order_acquire))
                ty_ll_conc_die("tycho: send on a closed channel");
            if (++spins < 256) { }
            else if (spins < 512) sched_yield();
            else { ty_ll_chan_park(ch); spins = 0; }
            pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
        } else {
            pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
        }
    }
}

void ty_ll_chan_send(void *p, const void *src, long long size) {
    LLChan *ch = (LLChan *)p;
    if (ty_task_scrub) ty_task_keep = 1;
    LLChanCell *c = ty_ll_chan_send_cell(ch);
    if (size < 1) size = 1;
    memcpy(c->val, src, (size_t)size);
    atomic_store_explicit(&c->seq, c->pos + 1, memory_order_release);
    ty_ll_chan_wake(ch);
}

void *ty_ll_chan_send_begin(void *p) {
    LLChan *ch = (LLChan *)p;
    LLChanCell *c = ty_ll_chan_send_cell(ch);
    ty_cell_reset(&c->arena);
    ty_cell_arena = &c->arena;
    return (void *)c;
}

void ty_ll_chan_send_commit(void *p, void *cell, const void *src, long long size) {
    LLChan *ch = (LLChan *)p;
    LLChanCell *c = (LLChanCell *)cell;
    if (size < 1) size = 1;
    memcpy(c->val, src, (size_t)size);
    ty_cell_arena = NULL;
    atomic_store_explicit(&c->seq, c->pos + 1, memory_order_release);
    ty_ll_chan_wake(ch);
}

static LLChanCell *ty_ll_chan_recv_cell(LLChan *ch) {
    long long pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
    int spins = 0;
    for (;;) {
        LLChanCell *c = &ch->cells[pos & (ch->cap - 1)];
        long long d = atomic_load_explicit(&c->seq, memory_order_acquire) - (pos + 1);
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->deq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                c->pos = pos;
                return c;
            }
        } else if (d < 0) {
            if (atomic_load_explicit(&ch->closed, memory_order_acquire)
                && atomic_load_explicit(&ch->enq, memory_order_acquire) == pos)
                return NULL;
            if (++spins < 256) { }
            else if (spins < 512) sched_yield();
            else { ty_ll_chan_park(ch); spins = 0; }
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        } else {
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        }
    }
}

static void ty_ll_chan_recv_commit(LLChan *ch, LLChanCell *c) {
    atomic_store_explicit(&c->seq, c->pos + ch->cap, memory_order_release);
    ty_ll_chan_wake(ch);
}

int ty_ll_chan_recv(void *p, void *dst, long long size) {
    LLChan *ch = (LLChan *)p;
    LLChanCell *c = ty_ll_chan_recv_cell(ch);
    if (!c) return 0;
    if (size < 1) size = 1;
    memcpy(dst, c->val, (size_t)size);
    ty_ll_chan_recv_commit(ch, c);
    return 1;
}

int ty_ll_chan_try_recv(void *p, void *dst, long long size) {
    LLChan *ch = (LLChan *)p;
    long long pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
    LLChanCell *c = NULL;
    for (;;) {
        LLChanCell *cp = &ch->cells[pos & (ch->cap - 1)];
        long long d = atomic_load_explicit(&cp->seq, memory_order_acquire) - (pos + 1);
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->deq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                cp->pos = pos;
                c = cp;
                break;
            }
        } else if (d < 0) {
            if (atomic_load_explicit(&ch->closed, memory_order_acquire)
                && atomic_load_explicit(&ch->enq, memory_order_acquire) == pos)
                return 2;
            return 0;
        } else {
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        }
    }
    if (size < 1) size = 1;
    memcpy(dst, c->val, (size_t)size);
    ty_ll_chan_recv_commit(ch, c);
    return 1;
}

void *ty_ll_chan_recv_claim(void *p) {
    LLChan *ch = (LLChan *)p;
    return (void *)ty_ll_chan_recv_cell(ch);
}

void *ty_ll_chan_cell_val(void *cell) {
    return ((LLChanCell *)cell)->val;
}

void ty_ll_chan_cell_done(void *p, void *cell) {
    LLChan *ch = (LLChan *)p;
    ty_ll_chan_recv_commit(ch, (LLChanCell *)cell);
}

int ty_ll_chan_try_claim(void *p, void **cellout) {
    LLChan *ch = (LLChan *)p;
    long long pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
    for (;;) {
        LLChanCell *cp = &ch->cells[pos & (ch->cap - 1)];
        long long d = atomic_load_explicit(&cp->seq, memory_order_acquire) - (pos + 1);
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->deq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                cp->pos = pos;
                *cellout = (void *)cp;
                return 1;
            }
        } else if (d < 0) {
            if (atomic_load_explicit(&ch->closed, memory_order_acquire)
                && atomic_load_explicit(&ch->enq, memory_order_acquire) == pos)
                return 2;
            return 0;
        } else {
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        }
    }
}

void ty_ll_select_pause(void *sp) {
    long long *spins = (long long *)sp;
    (*spins)++;
    if (*spins < 64) return;
    if (*spins < 256) { sched_yield(); return; }
    struct timespec ts = { 0, 50000 };
    nanosleep(&ts, NULL);
}

void ty_ll_chan_close(void *p, const char *sf, long long sl) {
    LLChan *ch = (LLChan *)p;
    pthread_mutex_lock(&ch->mu);
    if (atomic_load_explicit(&ch->closed, memory_order_relaxed)) {
        pthread_mutex_unlock(&ch->mu);
        fprintf(stderr, "tycho: channel already closed\n");
        if (sf) fprintf(stderr, "  at %s:%lld\n", sf, sl);
        exit(1);
    }
    atomic_store_explicit(&ch->closed, 1, memory_order_release);
    pthread_cond_broadcast(&ch->cv);
    pthread_mutex_unlock(&ch->mu);
}

void ty_ll_chan_free(void *p) {
    if (!p) return;
    LLChan *ch = (LLChan *)p;
    for (long long i = 0; i < ch->cap; i++) {
        ty_cell_free(&ch->cells[i].arena);
        free(ch->cells[i].val);
    }
    ty_ll_aligned_free64(ch->cells);
    pthread_mutex_destroy(&ch->mu);
    pthread_cond_destroy(&ch->cv);
    free(ch);
}

long long ty_ll_ncpu(void) {
    const char *e = getenv("TYCHO_THREADS");
    if (e && *e) { long v = atol(e); if (v >= 1) return (long long)v; }
#ifdef _WIN32
    return 1;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (long long)n : 1;
#endif
}

void ty_ll_par_width_check(long long pk) {
    if (pk < 1 || pk > 64) {
        fprintf(stderr, "parallel width out of range 1..64\n");
        exit(1);
    }
}

typedef struct {
    pthread_t th;
    void *(*fn)(void *);
    void *argblock;
    void *ret;
    int done;
    int scrub;
    void *owns;
} LLTask;

static _Atomic long long ty_ll_live_tasks = 0;

static long long ty_ll_max_tasks(void) {
    static long long m = 0;
    if (m == 0) {
        const char *e = getenv("TYCHO_MAX_TASKS");
        m = (e && *e && atol(e) >= 1) ? atol(e) : 1024;
    }
    return m;
}

static void *ty_ll_task_trampoline(void *p) {
    LLTask *t = (LLTask *)p;
    ty_task_scrub = t->scrub;
    ty_task_keep = 0;
    void *r = t->fn(t->argblock);
    if (t->scrub == 1) {
        if (!ty_task_keep) {
            ty_ll_worker_free_all();
        } else {
            ty_ll_pool_flush();
        }
    } else if (t->scrub == 2) {
        ty_ll_pool_flush();
        if (!ty_task_keep) {
            t->owns = ty_own_t;
        }
        ty_own_t = NULL;
    } else {
        ty_ll_pool_flush();
    }
    ty_task_scrub = 0;
    ty_task_keep = 0;
    return r;
}

void *ty_ll_task_new(void) {
    LLTask *t = (LLTask *)malloc(sizeof(LLTask));
    if (!t) ty_ll_oom();
    memset(t, 0, sizeof(LLTask));
    return t;
}

void *ty_ll_task_arg(void *p, long long n) {
    (void)p;
    if (n < 1) n = 1;
    void *b = calloc(1, (size_t)n);
    if (!b) ty_ll_oom();
    return b;
}

static void ty_ll_task_start_impl(void *p, void *fn, void *arg, int scrub) {
    LLTask *t = (LLTask *)p;
    if (atomic_fetch_add(&ty_ll_live_tasks, 1) + 1 > ty_ll_max_tasks()) {
        atomic_fetch_sub(&ty_ll_live_tasks, 1);
        fprintf(stderr, "tycho: too many concurrent tasks (max %lld); raise TYCHO_MAX_TASKS to override\n",
                ty_ll_max_tasks());
        exit(1);
    }
    t->fn = (void *(*)(void *))fn;
    t->argblock = arg;
    t->scrub = scrub;
    t->owns = NULL;
    if (ty_task_scrub) ty_task_keep = 1;
    atomic_store_explicit(&ty_bump_mt, 1, memory_order_release);
    if (pthread_create(&t->th, NULL, ty_ll_task_trampoline, t) != 0) {
        atomic_fetch_sub(&ty_ll_live_tasks, 1);
        ty_ll_conc_die("tycho: spawn failed (cannot create thread)");
    }
}

void ty_ll_task_start(void *p, void *fn, void *arg) {
    ty_ll_task_start_impl(p, fn, arg, 0);
}

void ty_ll_task_start_worker(void *p, void *fn, void *arg) {
    ty_ll_task_start_impl(p, fn, arg, 1);
}

void ty_ll_task_start_reclaim(void *p, void *fn, void *arg) {
    ty_ll_task_start_impl(p, fn, arg, 2);
}

void ty_ll_task_keep_current(void) {
    if (ty_task_scrub) ty_task_keep = 1;
}

void ty_ll_task_join(void *p) {
    LLTask *t = (LLTask *)p;
    if (!t) return;
    if (t->done) ty_ll_conc_die("tycho: task already waited");
    pthread_join(t->th, NULL);
    t->done = 1;
    atomic_fetch_sub(&ty_ll_live_tasks, 1);
}

void *ty_ll_task_ret(void *p) {
    LLTask *t = (LLTask *)p;
    return t ? t->ret : NULL;
}

void *ty_ll_task_set_ret(void *p, long long n) {
    LLTask *t = (LLTask *)p;
    if (n < 1) n = 1;
    void *b = calloc(1, (size_t)n);
    if (!b) ty_ll_oom();
    t->ret = b;
    return b;
}

void ty_ll_task_release(void *p) {
    LLTask *t = (LLTask *)p;
    if (!t) return;
    if (t->argblock) { free(t->argblock); t->argblock = NULL; }
    if (t->ret) { free(t->ret); t->ret = NULL; }
    if (t->owns) { ty_own_free_list((TyBlk *)t->owns); t->owns = NULL; }
}

void ty_ll_task_free(void *p) {
    LLTask *t = (LLTask *)p;
    if (!t) return;
    ty_ll_task_release(t);
    free(t);
}

void ty_ll_task_finish(void *p) {
    LLTask *t = (LLTask *)p;
    if (!t) return;
    if (!t->done) {
        pthread_join(t->th, NULL);
        t->done = 1;
        atomic_fetch_sub(&ty_ll_live_tasks, 1);
    }
    ty_ll_task_release(t);
    free(t);
}

/* Corelib C shims link against the C runtime's opt-in TYCHO_MEMFS store. The
 * LLVM runtime carries no in-memory filesystem, so the shims must still link;
 * enabling TYCHO_MEMFS fails closed rather than touching the real filesystem.
 * When disabled the shims never call the other stubs. Weak symbols keep a full
 * runtime authoritative if one is ever linked beside this one. */
__attribute__((weak)) unsigned long tycho_arena_owners(const char **names, unsigned long long *bytes,
        unsigned long long *used, unsigned long long *blocks, unsigned long cap) {
    (void)names; (void)bytes; (void)used; (void)blocks; (void)cap;
    return 0;
}

__attribute__((weak)) int tycho_memfs_enabled(void) {
    const char *e = getenv("TYCHO_MEMFS");
    if (e && *e && strcmp(e, "0") != 0) {
        fprintf(stderr, "tycho: TYCHO_MEMFS is not supported by the LLVM backend runtime\n");
        exit(1);
    }
    return 0;
}
__attribute__((weak)) int tycho_memfs_get(const char *p, unsigned char **o, long long *l) { (void)p; (void)o; (void)l; return 0; }
__attribute__((weak)) int tycho_memfs_put(const char *p, const unsigned char *d, long long l) { (void)p; (void)d; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_read_file(const char *p, unsigned char **o, long long *l) { (void)p; (void)o; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_write_file(const char *p, const unsigned char *d, long long l) { (void)p; (void)d; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_write_at(const char *p, long long off, const unsigned char *d, long long l) { (void)p; (void)off; (void)d; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_append(const char *p, const unsigned char *d, long long l) { (void)p; (void)d; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_read_at(const char *p, long long off, long long n, unsigned char **o, long long *l) { (void)p; (void)off; (void)n; (void)o; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_stat_kind(const char *p) { (void)p; return 0; }
__attribute__((weak)) int tycho_memfs_dir_probe(const char *p) { (void)p; return 0; }
__attribute__((weak)) int tycho_memfs_stat_mtime(const char *p, long long *m) { (void)p; (void)m; return 0; }
__attribute__((weak)) int tycho_memfs_set_mtime(const char *p, long long m) { (void)p; (void)m; return -1; }
__attribute__((weak)) int tycho_memfs_stat_size(const char *p, long long *s) { (void)p; (void)s; return 0; }
__attribute__((weak)) int tycho_memfs_stat_info(const char *p, long long f, long long *k, long long *s, long long *m, long long *i, long long *d) { (void)p; (void)f; (void)k; (void)s; (void)m; (void)i; (void)d; return 0; }
__attribute__((weak)) int tycho_memfs_same_file(const char *a, const char *b, long long *s) { (void)a; (void)b; (void)s; return 0; }
__attribute__((weak)) int tycho_memfs_make_dir(const char *p) { (void)p; return -1; }
__attribute__((weak)) int tycho_memfs_remove(const char *p) { (void)p; return -1; }
__attribute__((weak)) int tycho_memfs_rename(const char *a, const char *b) { (void)a; (void)b; return -1; }
__attribute__((weak)) int tycho_memfs_copy_file(const char *a, const char *b) { (void)a; (void)b; return -1; }
__attribute__((weak)) int tycho_memfs_symlink(const char *t, const char *l) { (void)t; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_read_link(const char *p, unsigned char **o, long long *l) { (void)p; (void)o; (void)l; return -1; }
__attribute__((weak)) int tycho_memfs_sync(const char *p) { (void)p; return -1; }
__attribute__((weak)) int tycho_memfs_lock(const char *p) { (void)p; return -1; }
__attribute__((weak)) int tycho_memfs_chmod(const char *p, long long m) { (void)p; (void)m; return -1; }
__attribute__((weak)) int tycho_memfs_chdir(const char *p) { (void)p; return -1; }
__attribute__((weak)) int tycho_memfs_getcwd(char *o, long long n) { (void)o; (void)n; return 0; }
__attribute__((weak)) int tycho_memfs_make_temp(const char *p, long long d, char *o, long long n) { (void)p; (void)d; (void)o; (void)n; return -1; }
__attribute__((weak)) int tycho_memfs_env_get(const char *n, char *o, long long s) { (void)n; (void)o; (void)s; return 0; }
__attribute__((weak)) int tycho_memfs_env_set(const char *n, const char *v) { (void)n; (void)v; return -1; }
__attribute__((weak)) int tycho_memfs_env_unset(const char *n) { (void)n; return -1; }
