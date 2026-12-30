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
#include <inttypes.h>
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
#if defined(__APPLE__)
#include <crt_externs.h>
#endif
#if defined(__linux__)
#include <sys/mman.h>
#include <malloc.h>
#endif
#if defined(__linux__) || defined(__APPLE__)
#include <execinfo.h>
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

typedef int64_t tycho_int;
#define TY_PRId PRId64

int tycho_memfs_enabled(void);
int tycho_memfs_read_file(const char *path, unsigned char **out, tycho_int *outlen);
int tycho_memfs_write_file(const char *path, const unsigned char *data, tycho_int len);
int tycho_memfs_list(const char *path, char ***names, tycho_int *count);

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
    /* TYCHO_ARENA_STATS: who holds the block now (NULL while pooled), the
     * allocating thread, every OS block on one list, and bumped bytes. */
    const char *owner;
    uintptr_t thr;
    struct TyBlk *all_prev, *all_next;
    size_t used;
    size_t align_pad;         /* keep sizeof(TyBlk) a multiple of 16 */
} TyBlk;
#define TY_BLK_HDR ((size_t)sizeof(TyBlk))
static TyBlk *ty_all_blocks = NULL;
static pthread_mutex_t ty_all_mu = PTHREAD_MUTEX_INITIALIZER;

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

/* Malloc-header owner records. Function scopes register large owner buffers
 * here for return pinning; scratch/region frames also register their
 * malloc-backed map/SoA buffers so growth reallocs and reset frees them. */
typedef struct TyOwnRec {
    struct TyOwnRec *next;
    void *data;
    void *base;
    void **ownslot;
    long long bytes;
    int escaped;
} TyOwnRec;

#define TY_REG_NFL 16
typedef struct TyReg {
    char *cur;
    char *end;
    TyBlk *blk;
    TyBlk *extra;
    TyOwnRec *own;
    int tls;                    /* 0 global stack entry, 1 TLS entry, 2 noop */
    int fnreg;
    int touched;
    uint32_t fl_mask;
    void *fl[TY_REG_NFL];       /* power-of-two recycled bump buffers (16 B .. 512 KiB) */
    char *esc_cur;
    char *esc_end;
    TyBlk *esc_blk;
    char *ret_cur;
    char *ret_end;
    TyBlk *ret_blk;
} TyReg;
#define TY_MAX_REG 256
static TyReg ty_regs_g[TY_MAX_REG];
static int ty_reg_gn = 0;
static int ty_reg_govf = 0;
static __thread TyReg ty_regs_t[TY_MAX_REG];
static __thread int ty_reg_tn = 0;
static __thread int ty_reg_tovf = 0;

/* Return copy-out targeting: when a heap-returning callee copies its result
 * out to its caller and the caller has an active region, the copy lands in a
 * reusable block owned by that parent region instead of the durable escape
 * arena, so loop/function regions reclaim temporary returned values. */
static __thread TyReg *ty_ret_stk[16];
static __thread int ty_ret_n = 0;
static inline int ty_ret_target_active(void) {
    return ty_ret_n > 0 && ty_ret_stk[ty_ret_n - 1] != NULL;
}
static inline int ty_escape_mh_ok(void) {
    return !ty_task_scrub;
}

static int ty_bump_is_mt(void) {
    return atomic_load_explicit(&ty_bump_mt, memory_order_acquire) != 0;
}

/* ---- arena stats (TYCHO_ARENA_STATS) -------------------------------------
 * Same opt-in report and exact line formats as runtime/tycho_rt.c, adapted to
 * this runtime's bump blocks/regions: allocations charge the current function
 * label (the proc prologue emits ty_ll_label_push/pop), counters stay
 * per-thread and publish at task end, and every OS block is on one list so
 * "blocks held now, by arena" reports live owners and pooled bytes. All
 * counters are guarded by g_arena_stats, so a stats-off run pays one branch
 * per allocation and nothing else. */
static int g_arena_stats = 0;
static uint64_t st_t0_ns;
static _Atomic long long st_live;
static atomic_size_t st_peak_live, st_alloc_calls, st_alloc_bytes,
                     st_alloc_reqs, st_recycle_hits, st_recycle_bytes,
                     st_os_bytes, st_os_blocks, st_block_gets,
                     st_arenas, st_arena_frees;
static atomic_size_t st_ns_os, st_ns_teardown, st_arena_free_noop;

static uint64_t st_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}
static void st_peak_up(atomic_size_t *pk, long long cur) {
    if (cur <= 0) return;
    size_t p = atomic_load_explicit(pk, memory_order_relaxed);
    while ((size_t)cur > p && !atomic_compare_exchange_weak_explicit(
            pk, &p, (size_t)cur, memory_order_relaxed, memory_order_relaxed)) {}
}
static void st_pub_live(long long d) {
    if (d) st_peak_up(&st_peak_live, atomic_fetch_add_explicit(&st_live, d, memory_order_relaxed) + d);
}
#define TYCHO_NLBL 4096
#define TYCHO_LBL_PROBE 24
typedef struct { _Atomic(const char *) key; _Atomic long long live; atomic_size_t peak, bytes, calls; } StLbl;
static StLbl st_lbl[TYCHO_NLBL];
static atomic_size_t st_lbl_lost;
static const char st_anon[] = "(unlabeled)";

static StLbl *st_slot(const char *name) {
    size_t h = (size_t)(const void *)name;
    h = (h >> 4) * (size_t)0x9e3779b1u;
    for (int i = 0; i < TYCHO_LBL_PROBE; i++) {
        StLbl *s = &st_lbl[(h + (size_t)i) & (TYCHO_NLBL - 1)];
        const char *k = atomic_load_explicit(&s->key, memory_order_acquire);
        if (k == name) return s;
        if (!k) {
            const char *empty = NULL;
            if (atomic_compare_exchange_strong_explicit(&s->key, &empty, name,
                    memory_order_acq_rel, memory_order_acquire)) return s;
            if (empty == name) return s;
        }
    }
    return NULL;
}
#define ST_BATCH (4 * 1024)
#define ST_TL_NLBL 1024
typedef struct { const char *key; StLbl *g; long long dlive, own, hi; size_t bytes, calls; } StTlLbl;
typedef struct {
    size_t alloc_calls, alloc_bytes, alloc_reqs, recycle_hits, recycle_bytes,
           os_bytes, os_blocks, block_gets, arenas, arena_frees, arena_free_noop,
           ns_os, ns_teardown;
    long long dlive, own, hi;
    StTlLbl *lbl;
} StTl;
static __thread StTl st_tl;

static void st_pub_lbl(StLbl *s, size_t calls, size_t bytes, long long d) {
    if (calls) atomic_fetch_add_explicit(&s->calls, calls, memory_order_relaxed);
    if (bytes) atomic_fetch_add_explicit(&s->bytes, bytes, memory_order_relaxed);
    if (d) st_peak_up(&s->peak, atomic_fetch_add_explicit(&s->live, d, memory_order_relaxed) + d);
}
static void st_tl_lbl_flush(StTlLbl *t) {
    if (t->g) st_pub_lbl(t->g, t->calls, t->bytes, t->dlive);
    else if (t->calls) atomic_fetch_add_explicit(&st_lbl_lost, t->calls, memory_order_relaxed);
    t->calls = 0; t->bytes = 0; t->dlive = 0;
}
static void st_lbl_charge(const char *name, size_t calls, size_t bytes, long long d) {
    if (!st_tl.lbl) st_tl.lbl = (StTlLbl *)calloc(ST_TL_NLBL, sizeof(StTlLbl));
    if (st_tl.lbl) {
        size_t h = ((size_t)(const void *)name >> 4) * (size_t)0x9e3779b1u;
        for (int i = 0; i < 8; i++) {
            StTlLbl *t = &st_tl.lbl[(h + (size_t)i) & (ST_TL_NLBL - 1)];
            if (!t->key) { t->key = name; t->g = st_slot(name); }
            if (t->key != name) continue;
            t->calls += calls; t->bytes += bytes; t->dlive += d;
            t->own += d;
            int high = t->own > t->hi;
            if (high) t->hi = t->own;
            if (t->g && (high || t->dlive >= ST_BATCH || t->dlive <= -ST_BATCH)) {
                st_pub_lbl(t->g, 0, 0, t->dlive);
                t->dlive = 0;
            }
            return;
        }
    }
    StLbl *s = st_slot(name);
    if (s) st_pub_lbl(s, calls, bytes, d);
    else if (calls) atomic_fetch_add_explicit(&st_lbl_lost, calls, memory_order_relaxed);
}
static void st_live_add(long long d) {
    st_tl.dlive += d;
    st_tl.own += d;
    int high = st_tl.own > st_tl.hi;
    if (high) st_tl.hi = st_tl.own;
    if (high || st_tl.dlive >= ST_BATCH || st_tl.dlive <= -ST_BATCH) { st_pub_live(st_tl.dlive); st_tl.dlive = 0; }
}
static void st_tl_flush(void) {
    if (!g_arena_stats) return;
    StTl *t = &st_tl;
#define ST_PUB(f, g) if (t->f) { atomic_fetch_add_explicit(&g, t->f, memory_order_relaxed); t->f = 0; }
    ST_PUB(alloc_calls, st_alloc_calls) ST_PUB(alloc_bytes, st_alloc_bytes)
    ST_PUB(alloc_reqs, st_alloc_reqs) ST_PUB(recycle_hits, st_recycle_hits)
    ST_PUB(recycle_bytes, st_recycle_bytes) ST_PUB(os_bytes, st_os_bytes)
    ST_PUB(os_blocks, st_os_blocks) ST_PUB(block_gets, st_block_gets)
    ST_PUB(arenas, st_arenas) ST_PUB(arena_frees, st_arena_frees)
    ST_PUB(arena_free_noop, st_arena_free_noop) ST_PUB(ns_os, st_ns_os)
    ST_PUB(ns_teardown, st_ns_teardown)
#undef ST_PUB
    st_pub_live(t->dlive); t->dlive = 0;
    if (t->lbl) for (int i = 0; i < ST_TL_NLBL; i++) if (t->lbl[i].key) st_tl_lbl_flush(&t->lbl[i]);
}

#define TY_LBL_MAX 1024
typedef struct { const char *name; int touched; } TyLblFrame;
static __thread TyLblFrame ty_lbl_stk[TY_LBL_MAX];
static __thread int ty_lbl_n = 0;
static __thread int ty_lbl_ovf = 0;

static inline const char *ty_stats_label(void) {
    return ty_lbl_n > 0 ? ty_lbl_stk[ty_lbl_n - 1].name : NULL;
}
void ty_ll_label_push(const char *name) {
    if (__builtin_expect(!g_arena_stats, 1)) return;
    if (ty_lbl_ovf > 0 || ty_lbl_n >= TY_LBL_MAX) { ty_lbl_ovf++; return; }
    TyLblFrame *f = &ty_lbl_stk[ty_lbl_n++];
    f->name = name;
    f->touched = 0;
    st_tl.arenas++;
}
void ty_ll_label_pop(void) {
    if (__builtin_expect(!g_arena_stats, 1)) return;
    if (ty_lbl_ovf > 0) { ty_lbl_ovf--; return; }
    if (ty_lbl_n <= 0) return;
    TyLblFrame *f = &ty_lbl_stk[--ty_lbl_n];
    if (f->touched) st_tl.arena_frees++;
    else st_tl.arena_free_noop++;
}
static inline void ty_stats_touch(void) {
    if (ty_lbl_n > 0) ty_lbl_stk[ty_lbl_n - 1].touched = 1;
    if (ty_bump_mt) {
        if (ty_reg_tn > 0 && ty_reg_tovf == 0) ty_regs_t[ty_reg_tn - 1].touched = 1;
    } else if (ty_reg_gn > 0 && ty_reg_govf == 0) {
        ty_regs_g[ty_reg_gn - 1].touched = 1;
    }
}
static void ty_stats_charge(size_t bytes, int is_call) {
    if (!g_arena_stats) return;
    const char *lbl = ty_stats_label();
    if (is_call) { st_tl.alloc_calls++; st_tl.alloc_reqs++; }
    st_tl.alloc_bytes += bytes;
    st_live_add((long long)bytes);
    st_lbl_charge(lbl ? lbl : st_anon, is_call ? 1 : 0, bytes, (long long)bytes);
    ty_stats_touch();
}
static void ty_stats_live_drop(size_t bytes) {
    if (!g_arena_stats || !bytes) return;
    const char *lbl = ty_stats_label();
    st_live_add(-(long long)bytes);
    st_lbl_charge(lbl ? lbl : st_anon, 0, 0, -(long long)bytes);
}
static inline void ty_stats_alloc(size_t a) {
    if (__builtin_expect(g_arena_stats != 0, 0)) ty_stats_charge(a, 1);
}
static void ty_blk_unuse(TyBlk *b) {
    if (g_arena_stats && b->used) {
        size_t u = b->used;
        b->used = 0;
        ty_stats_live_drop(u);
    }
}
static void st_fmt(size_t n, char *out, size_t outsz) {
    const char *u[] = { "B", "KiB", "MiB", "GiB", "TiB" };
    double v = (double)n; int i = 0;
    while (v >= 1024.0 && i < 4) { v /= 1024.0; i++; }
    if (i == 0) snprintf(out, outsz, "%zu B", n);
    else        snprintf(out, outsz, "%.1f %s", v, u[i]);
}
#define TYCHO_LBL_SHOW 20
static int st_cmp(const void *x, const void *y) {
    StLbl *const *a = (StLbl *const *)x, *const *b = (StLbl *const *)y;
    size_t pa = atomic_load(&(*a)->peak), pb = atomic_load(&(*b)->peak);
    return pa < pb ? 1 : pa > pb ? -1 : 0;
}
size_t tycho_arena_owners(const char **names, uint64_t *bytes, uint64_t *used, uint64_t *blocks, size_t cap) {
    size_t k = 0;
    pthread_mutex_lock(&ty_all_mu);
    for (TyBlk *b = ty_all_blocks; b; b = b->all_next) {
        const char *o = b->owner ? b->owner : "(pool)";
        size_t i = 0;
        while (i < k && strcmp(names[i], o) != 0) i++;
        if (i == k) {
            if (k == cap) continue;
            names[k] = o;
            bytes[k] = used[k] = blocks[k] = 0;
            k++;
        }
        bytes[i] += b->cap;
        used[i] += b->owner ? b->used : 0;
        blocks[i] += 1;
    }
    pthread_mutex_unlock(&ty_all_mu);
    return k;
}
static void stats_dump(void) {
    st_tl_flush();
    char live[32], bump[32], os[32], rc_b[32], rc_byte[32], now[32];
    size_t gets = atomic_load(&st_block_gets), osbl = atomic_load(&st_os_blocks);
    size_t reuse = gets - osbl;
    size_t reqs = atomic_load(&st_alloc_reqs), hits = atomic_load(&st_recycle_hits);
    size_t hitb = atomic_load(&st_recycle_bytes), allocb = atomic_load(&st_alloc_bytes);
    st_fmt(atomic_load(&st_peak_live), live, sizeof live);
    long long lv = atomic_load(&st_live);
    st_fmt(lv > 0 ? (size_t)lv : 0, now, sizeof now);
    st_fmt(allocb, bump, sizeof bump);
    st_fmt(atomic_load(&st_os_bytes), os, sizeof os);
    st_fmt(hitb, rc_b, sizeof rc_b);
    st_fmt(allocb, rc_byte, sizeof rc_byte);
    fprintf(stderr,
        "\n[tycho arena stats]\n"
        "  peak live:   %s   (working-set high-water)\n"
        "  live now:    %s\n"
        "  bump-alloc:  %s over %zu allocations\n"
        "  recycle:     %zu of %zu allocs from free lists (%.1f%%), %s reused, %s bumped\n"
        "  OS reserved: %s over %zu blocks\n"
        "  block reuse: %zu of %zu requests from pool (%.1f%%)\n"
        "  arenas:      %zu created, %zu torn down, %zu already empty\n",
        live, now, bump, (size_t)atomic_load(&st_alloc_calls),
        hits, reqs, reqs ? 100.0 * (double)hits / (double)reqs : 0.0, rc_b, rc_byte,
        os, osbl,
        reuse, gets, gets ? 100.0 * (double)reuse / (double)gets : 0.0,
        (size_t)atomic_load(&st_arenas), (size_t)atomic_load(&st_arena_frees),
        (size_t)atomic_load(&st_arena_free_noop));
    {
        uint64_t wall = st_t0_ns ? (st_now_ns() - st_t0_ns) : 0;
        double os_ns = (double)atomic_load(&st_ns_os);
        double td_ns = (double)atomic_load(&st_ns_teardown);
        double w = (double)wall;
        const char *note = (w > 0.0 && os_ns + td_ns > w) ? "   (summed across threads; exceeds wall)" : "";
        fprintf(stderr,
            "  time:        %.3f ms wall\n"
            "               %.3f ms in malloc from the OS (%.1f%%)\n"
            "               %.3f ms in arena teardown (%.1f%%)%s\n"
            "               the bump path is deliberately not timed -- see the note\n"
            "               beside st_ns_os in the runtime; %zu allocations happened\n",
            w / 1e6, os_ns / 1e6, w > 0.0 ? 100.0 * os_ns / w : 0.0,
            td_ns / 1e6, w > 0.0 ? 100.0 * td_ns / w : 0.0, note,
            (size_t)atomic_load(&st_alloc_calls));
    }
    StLbl *rows[TYCHO_NLBL]; int n = 0;
    for (int i = 0; i < TYCHO_NLBL; i++)
        if (atomic_load(&st_lbl[i].key) && atomic_load(&st_lbl[i].bytes)) rows[n++] = &st_lbl[i];
    if (n) {
        qsort(rows, (size_t)n, sizeof rows[0], st_cmp);
        int show = (g_arena_stats > 1 || n < TYCHO_LBL_SHOW) ? n : TYCHO_LBL_SHOW;
        fprintf(stderr, "\n  by function (%d of %d shown, by peak):\n", show, n);
        for (int i = 0; i < show; i++) {
            char pk[32], by[32];
            st_fmt(atomic_load(&rows[i]->peak), pk, sizeof pk);
            st_fmt(atomic_load(&rows[i]->bytes), by, sizeof by);
            fprintf(stderr, "    %-24s %10s peak  %10s bump  %zu allocs\n",
                atomic_load(&rows[i]->key), pk, by, (size_t)atomic_load(&rows[i]->calls));
        }
        if (show < n)
            fprintf(stderr, "    ... %d more (TYCHO_ARENA_STATS=full lists every function)\n", n - show);
    }
    {
        const char *nm[64]; size_t kb[64], nb[64]; int k = 0; size_t pooled = 0;
        pthread_mutex_lock(&ty_all_mu);
        for (TyBlk *b = ty_all_blocks; b; b = b->all_next) {
            if (!b->owner) { pooled += b->cap; continue; }
            int i = 0;
            while (i < k && strcmp(nm[i], b->owner) != 0) i++;
            if (i == k) { if (k == 64) continue; nm[k] = b->owner; kb[k] = 0; nb[k] = 0; k++; }
            kb[i] += b->cap; nb[i]++;
        }
        pthread_mutex_unlock(&ty_all_mu);
        for (int i = 1; i < k; i++)
            for (int j = i; j > 0 && kb[j] > kb[j - 1]; j--) {
                const char *tn = nm[j]; nm[j] = nm[j - 1]; nm[j - 1] = tn;
                size_t t1 = kb[j]; kb[j] = kb[j - 1]; kb[j - 1] = t1;
                size_t t2 = nb[j]; nb[j] = nb[j - 1]; nb[j - 1] = t2;
            }
        char pb[32];
        st_fmt(pooled, pb, sizeof pb);
        fprintf(stderr, "\n  blocks held now, by arena (%s pooled):\n", pb);
        for (int i = 0; i < k && i < 12; i++) {
            char hb[32];
            st_fmt(kb[i], hb, sizeof hb);
            fprintf(stderr, "    %-24s %10s in %zu blocks\n", nm[i], hb, nb[i]);
        }
    }
    size_t lost = atomic_load(&st_lbl_lost);
    if (lost)
        fprintf(stderr, "  %zu allocations unattributed (label table full at %d entries)\n", lost, TYCHO_NLBL);
}
__attribute__((constructor)) static void ty_ll_stats_init(void) {
    const char *e = getenv("TYCHO_ARENA_STATS");
    if (e && *e && *e != '0') {
        st_t0_ns = st_now_ns();
        g_arena_stats = (*e == 'f' || *e == 'a') ? 2 : 1;
        atexit(stats_dump);
    }
}

static size_t ty_blk_next_g = (size_t)1u << 16;
static size_t ty_blk_cnt_g = 0;
static __thread size_t ty_blk_next_t = (size_t)1u << 16;
static __thread size_t ty_blk_cnt_t = 0;

static TyBlk *ty_bump_block_new(size_t a) {
    uint64_t t_os = g_arena_stats ? st_now_ns() : 0;
    const size_t hp = (size_t)2u << 20;
    int mt = ty_bump_is_mt();
    size_t cnt = mt ? ++ty_blk_cnt_t : ++ty_blk_cnt_g;
    const size_t max_blk = cnt >= 32u ? hp : ((size_t)256u << 10);
    size_t want = mt ? ty_blk_next_t : ty_blk_next_g;
    if (want < ((size_t)1u << 16)) want = (size_t)1u << 16;
    if (cnt >= 32u && want < hp) want = hp;
    size_t next_want = want < max_blk ? (want << 1) : max_blk;
    if (mt) ty_blk_next_t = next_want;
    else ty_blk_next_g = next_want;
    size_t cap = a > want ? a : want;
    size_t total = TY_BLK_HDR + cap;
    char *p = NULL;
    int mapped = 0;
#if defined(__linux__)
    if (total >= hp) {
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
    } else {
        total = (total + 4095u) & ~(size_t)4095u;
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
    b->owner = NULL;
    b->thr = (uintptr_t)pthread_self();
    b->used = 0;
    b->align_pad = 0;
    pthread_mutex_lock(&ty_all_mu);
    b->all_prev = NULL;
    b->all_next = ty_all_blocks;
    if (ty_all_blocks) ty_all_blocks->all_prev = b;
    ty_all_blocks = b;
    pthread_mutex_unlock(&ty_all_mu);
    if (g_arena_stats) {
        st_tl.ns_os += (size_t)(st_now_ns() - t_os);
        st_tl.os_bytes += TY_BLK_HDR + b->cap;
        st_tl.os_blocks++;
    }
    return b;
}

static TyBlk *ty_bump_block_get(size_t a) {
    TyBlk *b = NULL;
    if (g_arena_stats) st_tl.block_gets++;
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
    if (g_arena_stats) {
        const char *lbl = ty_stats_label();
        b->owner = lbl ? lbl : st_anon;
        b->used = 0;
    }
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
    ty_blk_unuse(b);
    pthread_mutex_lock(&ty_all_mu);
    if (b->all_prev) b->all_prev->all_next = b->all_next;
    else if (ty_all_blocks == b) ty_all_blocks = b->all_next;
    if (b->all_next) b->all_next->all_prev = b->all_prev;
    b->all_prev = b->all_next = NULL;
    pthread_mutex_unlock(&ty_all_mu);
#if defined(__linux__)
    if (b->mapped) {
        munmap((void *)b, TY_BLK_HDR + b->cap);
        return;
    }
#endif
    free((void *)b);
}

static void ty_bump_block_put(TyBlk *b) {
    ty_blk_unuse(b);
    b->owner = NULL;
    /* A one-off oversized block is not worth keeping in a thread pool. */
    if (b->cap > ((size_t)16u << 20)) {
        ty_bump_block_free_os(b);
        return;
    }
    /* A block freed on another thread must not stay in this thread's pool
     * forever (FRICTION 289). */
    if (b->thr != (uintptr_t)pthread_self()) {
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
        if (g_arena_stats) b->used = a;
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
    if (g_arena_stats) b->used = a;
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
    if (g_arena_stats) {
        size_t drop = 0;
        for (TyCellBlk *b = a->first; b; b = b->next) { drop += b->used; b->used = 0; }
        ty_stats_live_drop(drop);
    }
    for (TyCellBlk *b = a->first; b; b = b->next) b->used = 0;
    a->cur = a->first;
}

static void ty_cell_free(TyCellArena *a) {
    if (g_arena_stats) {
        size_t drop = 0;
        for (TyCellBlk *b = a->first; b; b = b->next) drop += b->used;
        ty_stats_live_drop(drop);
    }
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
    ty_stats_alloc(a);
    if (ty_cell_arena) return ty_cell_alloc(ty_cell_arena, a);
    if (ty_ret_n > 0) {
        TyReg *rr = ty_ret_stk[ty_ret_n - 1];
        if (rr) {
            if (!rr->ret_blk || (size_t)(rr->ret_end - rr->ret_cur) < a) {
                TyBlk *b = ty_bump_block_get(a);
                b->next = rr->extra;
                rr->extra = b;
                rr->ret_blk = b;
                rr->ret_cur = (char *)(b + 1);
                rr->ret_end = rr->ret_cur + b->cap;
            }
            void *p = rr->ret_cur;
            rr->ret_cur += a;
            return p;
        }
    }
    if (ty_esc_on) {
        if (ty_esc_blk && (size_t)(ty_esc_end - ty_esc_cur) >= a) {
            void *p = ty_esc_cur;
            ty_esc_cur += a;
            if (g_arena_stats) ty_esc_blk->used += a;
            return p;
        }
        TyBlk *b = ty_bump_block_get(a);
        b->next = ty_esc_blk;
        ty_esc_blk = b;
        ty_esc_cur = (char *)(b + 1);
        ty_esc_end = ty_esc_cur + b->cap;
        void *p = ty_esc_cur;
        ty_esc_cur += a;
        if (g_arena_stats) b->used = a;
        return p;
    }
    if (!atomic_load_explicit(&ty_bump_mt, memory_order_acquire)) {
        if (ty_blk_g && (size_t)(ty_bump_gend - ty_bump_gcur) >= a) {
            void *p = ty_bump_gcur;
            ty_bump_gcur += a;
            if (g_arena_stats) ty_blk_g->used += a;
            return p;
        }
        return ty_bump_refill(a);
    }
    if (ty_blk_t && (size_t)(ty_bump_end - ty_bump_cur) >= a) {
        void *p = ty_bump_cur;
        ty_bump_cur += a;
        if (g_arena_stats) ty_blk_t->used += a;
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
        r->own = NULL;
        r->tls = 0;
        r->fnreg = fnreg;
        r->touched = 0;
        r->fl_mask = 0;
        r->ret_cur = NULL;
        r->ret_end = NULL;
        r->ret_blk = NULL;
        if (fnreg) {
            r->esc_cur = ty_esc_cur;
            r->esc_end = ty_esc_end;
            r->esc_blk = ty_esc_blk;
        }
        if (g_arena_stats) st_tl.arenas++;
        return;
    }
    if (ty_reg_tn >= TY_MAX_REG) { ty_reg_tovf++; return; }
    TyReg *r = &ty_regs_t[ty_reg_tn++];
    r->cur = ty_bump_cur;
    r->end = ty_bump_end;
    r->blk = ty_blk_t;
    r->extra = NULL;
    r->own = NULL;
    r->tls = 1;
    r->fnreg = fnreg;
    r->touched = 0;
    r->ret_cur = NULL;
    r->ret_end = NULL;
    r->ret_blk = NULL;
    r->fl_mask = 0;
    if (fnreg) {
        r->esc_cur = ty_esc_cur;
        r->esc_end = ty_esc_end;
        r->esc_blk = ty_esc_blk;
    }
    if (g_arena_stats) st_tl.arenas++;
}

void ty_ll_reg_push(void) { ty_reg_push_impl(0); }
void ty_ll_fnreg_push(void) { ty_reg_push_impl(1); }

static void ty_blk_rewind_to(TyBlk *b, char *cur) {
    if (!g_arena_stats || !b) return;
    size_t save = 0;
    if (cur) {
        char *base = (char *)(b + 1);
        if (cur >= base && (size_t)(cur - base) <= b->used) save = (size_t)(cur - base);
        else save = b->used;
    }
    if (b->used > save) {
        size_t d = b->used - save;
        b->used = save;
        ty_stats_live_drop(d);
    }
}

static void ty_reg_esc_release(TyReg *r) {
    TyBlk *b = ty_esc_blk;
    while (b && b != r->esc_blk) {
        TyBlk *nx = b->next;
        b->next = NULL;
        ty_bump_block_put(b);
        b = nx;
    }
    ty_blk_rewind_to(r->esc_blk, r->esc_cur);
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
    ty_blk_rewind_to(r->blk, r->cur);
    TyOwnRec *o = r->own;
    r->own = NULL;
    while (o) {
        TyOwnRec *nx = o->next;
        if (o->base) free(o->base);
        free(o);
        o = nx;
    }
    r->ret_cur = NULL;
    r->ret_end = NULL;
    r->ret_blk = NULL;
    r->fl_mask = 0;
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
            if (g_arena_stats) {
                if (r->touched) st_tl.arena_frees++;
                else st_tl.arena_free_noop++;
            }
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
        if (g_arena_stats) {
            if (r->touched) st_tl.arena_frees++;
            else st_tl.arena_free_noop++;
        }
    }
    ty_reg_tn--;
}

void ty_ll_reg_pop(void) { ty_reg_pop_impl(0); }
void ty_ll_fnreg_pop(void) { ty_reg_pop_impl(1); }
void ty_ll_fnreg_pop_keep(void) { ty_reg_pop_impl(2); }

void ty_ll_esc_begin(void) { ty_esc_on++; }
void ty_ll_esc_end(void) { if (ty_esc_on > 0) ty_esc_on--; }

void ty_ll_ret_begin(void) {
    TyReg *target = NULL;
    if (ty_esc_on == 0) {
        if (ty_bump_is_mt()) {
            if (ty_reg_tovf == 0 && ty_reg_tn >= 2 &&
                    ty_regs_t[ty_reg_tn - 1].tls == 1 &&
                    ty_regs_t[ty_reg_tn - 2].tls == 1) {
                target = &ty_regs_t[ty_reg_tn - 2];
            }
        } else if (ty_reg_govf == 0 && ty_reg_gn >= 2 &&
                ty_regs_g[ty_reg_gn - 1].tls == 0 &&
                ty_regs_g[ty_reg_gn - 2].tls == 0) {
            target = &ty_regs_g[ty_reg_gn - 2];
        }
    }
    if (ty_ret_n < 16) {
        ty_ret_stk[ty_ret_n] = target;
        ty_ret_n++;
    }
}

void ty_ll_ret_end(void) {
    if (ty_ret_n > 0) ty_ret_n--;
}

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
#define TY_BUF_MAGIC_M      0x54594d40u
#define TY_BUF_MAGIC_B      0x54594240u
#define TY_BUF_MAGIC_S_BASE 0x54595340u
#define TY_BUF_MAGIC_S_MASK 0xfffffff0u
#define TY_BUF_IS_SLAB(mg)  (((mg) & TY_BUF_MAGIC_S_MASK) == TY_BUF_MAGIC_S_BASE)
#define TY_BUF_IS_HEAP(mg)  ((mg) == TY_BUF_MAGIC_M || TY_BUF_IS_SLAB(mg))
#define TY_BUF_SLAB_CLS(mg) ((int)((mg) & 0xfu))
#define TY_BUF_MAGIC_S(cls) (TY_BUF_MAGIC_S_BASE | (uint32_t)(cls))

/* Function-scoped lifetime for large strings/bytes and owner buffers.
 * Functions the backend proves can safely carry a scope push one; large
 * allocations (>= TY_LARGE_MIN) made outside scratch/escape arenas while a
 * scope is active live in malloc blocks registered in that scope. Before a
 * scope ends the backend pins every value reachable from the return; pinned
 * records move to the parent scope (or are kept alive at the root) and
 * unpinned blocks are freed. Untracked allocations keep the bump lifetime. */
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
    uint32_t magic;
    _Atomic uint32_t pad;
    void *own;
} TyBufHdr;
#define TY_BUF_HDR ((size_t)sizeof(TyBufHdr))

#define TY_SLAB_MAX 240u
#define TY_SLAB_NCLS 8
#define TY_SLAB_CHUNK (64u * 1024u)
static const size_t ty_slab_sz[TY_SLAB_NCLS] = { 32u, 48u, 64u, 80u, 96u, 128u, 192u, 256u };
static void *ty_slab_fl[TY_SLAB_NCLS];
static char *ty_slab_cur[TY_SLAB_NCLS];
static char *ty_slab_end[TY_SLAB_NCLS];

static inline int ty_slab_cls(size_t payload) {
    size_t tot = TY_BUF_HDR + payload;
    if (tot <= 32u) return 0;
    if (tot <= 48u) return 1;
    if (tot <= 64u) return 2;
    if (tot <= 80u) return 3;
    if (tot <= 96u) return 4;
    if (tot <= 128u) return 5;
    if (tot <= 192u) return 6;
    return 7;
}

static inline size_t ty_slab_stride(int cls) {
    return ty_slab_sz[cls];
}

static inline TyBufHdr *ty_slab_alloc_cls(int cls) {
    void *p = ty_slab_fl[cls];
    if (p) {
        ty_slab_fl[cls] = *(void **)p;
        return (TyBufHdr *)p;
    }
    size_t st = ty_slab_stride(cls);
    if (!ty_slab_cur[cls] || ty_slab_cur[cls] + st > ty_slab_end[cls]) {
        char *blk = (char *)malloc(TY_SLAB_CHUNK);
        if (!blk) ty_ll_oom();
        ty_slab_cur[cls] = blk;
        ty_slab_end[cls] = blk + TY_SLAB_CHUNK;
    }
    p = ty_slab_cur[cls];
    ty_slab_cur[cls] += st;
    return (TyBufHdr *)p;
}

static inline TyBufHdr *ty_slab_alloc(size_t payload) {
    int cls = ty_slab_cls(payload);
    TyBufHdr *h = ty_slab_alloc_cls(cls);
    h->magic = TY_BUF_MAGIC_S(cls);
    return h;
}

static inline void ty_slab_free_cls(TyBufHdr *h, int cls) {
    *(void **)h = ty_slab_fl[cls];
    ty_slab_fl[cls] = (void *)h;
}

static int ty_region_heap_ctx(void) {
    if (ty_cell_arena || ty_esc_on) return 0;
    if (ty_bump_is_mt()) return ty_reg_tovf == 0 && ty_reg_tn > 0;
    return ty_reg_govf == 0 && ty_reg_gn > 0;
}

/* Region-scoped malloc-header buffers (map key/value arrays, SoA fields, and
 * side indexes): geometric growth reallocs in place and the owning region
 * frame frees the final header on reset/pop, instead of abandoning fixed
 * bump generations inside the region. */
static void *ty_buf_alloc_region_h(size_t bytes, int zero) {
    TyBufHdr *h = (TyBufHdr *)malloc(TY_BUF_HDR + bytes);
    if (!h) ty_ll_oom();
    h->magic = TY_BUF_MAGIC_M;
    h->own = NULL;
    atomic_init(&h->pad, 0);
    TyOwnRec *r = (TyOwnRec *)malloc(sizeof(TyOwnRec));
    if (!r) ty_ll_oom();
    r->data = (char *)h + TY_BUF_HDR;
    r->base = h;
    r->ownslot = &h->own;
    r->bytes = (long long)bytes;
    r->escaped = 0;
    r->next = NULL;
    int tracked = 0;
    if (ty_bump_is_mt()) {
        if (ty_reg_tovf == 0 && ty_reg_tn > 0 &&
                ty_regs_t[ty_reg_tn - 1].tls == 1) {
            r->next = ty_regs_t[ty_reg_tn - 1].own;
            ty_regs_t[ty_reg_tn - 1].own = r;
            tracked = 1;
        }
    } else {
        if (ty_reg_govf == 0 && ty_reg_gn > 0 &&
                ty_regs_g[ty_reg_gn - 1].tls == 0) {
            r->next = ty_regs_g[ty_reg_gn - 1].own;
            ty_regs_g[ty_reg_gn - 1].own = r;
            tracked = 1;
        }
    }
    if (tracked) h->own = r;
    else free(r);
    void *d = (char *)h + TY_BUF_HDR;
    if (zero) memset(d, 0, bytes);
    return d;
}

static void *ty_buf_alloc(size_t bytes, int zero);

static void *ty_buf_alloc_map(size_t bytes, int zero) {
    if (ty_region_heap_ctx()) return ty_buf_alloc_region_h(bytes, zero);
    return ty_buf_alloc(bytes, zero);
}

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

static inline TyReg *ty_active_reg(void) {
    if (ty_cell_arena || ty_esc_on || ty_ret_target_active()) return NULL;
    if (ty_bump_is_mt()) {
        if (ty_reg_tovf == 0 && ty_reg_tn > 0 && ty_regs_t[ty_reg_tn - 1].tls == 1)
            return &ty_regs_t[ty_reg_tn - 1];
        return NULL;
    }
    if (ty_reg_govf == 0 && ty_reg_gn > 0 && ty_regs_g[ty_reg_gn - 1].tls == 0)
        return &ty_regs_g[ty_reg_gn - 1];
    return NULL;
}

static inline int ty_fl_bkt(size_t bytes) {
    if (bytes < 16u || bytes > ((size_t)1u << 19) || (bytes & (bytes - 1u)) != 0)
        return -1;
    return __builtin_ctzll((unsigned long long)bytes) - 4;
}

static void *ty_buf_alloc(size_t bytes, int zero) {
    if (bytes < TY_LARGE_MIN && !ty_buf_root_ctx() &&
            (!ty_esc_on || ty_ret_target_active() || !ty_escape_mh_ok())) {
        TyReg *r = ty_active_reg();
        if (r && r->fl_mask) {
            int b = ty_fl_bkt(bytes);
            if (b >= 0 && (r->fl_mask & (1u << b))) {
                void *p = r->fl[b];
                void *nx = *(void **)p;
                r->fl[b] = nx;
                if (!nx) r->fl_mask &= ~(1u << b);
                if (g_arena_stats) {
                    st_tl.alloc_reqs++;
                    st_tl.recycle_hits++;
                    st_tl.recycle_bytes += bytes;
                }
                if (zero) memset(p, 0, bytes);
                return p;
            }
        }
        void *p = ty_bump(bytes);
        if (zero && p) memset(p, 0, bytes);
        return p;
    }
    void *base = NULL;
    if (!ty_in_scratch()) {
        TyBufHdr *h = NULL;
        if (!ty_bump_is_mt() && !ty_scope_active() && bytes <= TY_SLAB_MAX) {
            h = ty_slab_alloc(bytes);
        } else {
            h = (TyBufHdr *)malloc(TY_BUF_HDR + bytes);
            if (!h) ty_ll_oom();
            h->magic = TY_BUF_MAGIC_M;
        }
        if (__builtin_expect(g_arena_stats, 0)) ty_stats_charge(TY_BUF_HDR + bytes, 1);
        h->own = NULL;
        base = (void *)h;
        if (!ty_esc_on && ty_scope_active()) {
            void *d = (char *)base + TY_BUF_HDR;
            h->own = ty_scope_track(d, base, &h->own, (long long)bytes);
        }
    } else {
        TyBufHdr *h = (TyBufHdr *)ty_bump(TY_BUF_HDR + bytes);
        h->magic = TY_BUF_MAGIC_B;
        h->own = NULL;
        base = (void *)h;
    }
    void *d = (char *)base + TY_BUF_HDR;
    if (zero) memset(d, 0, bytes);
    return d;
}

static int ty_buf_alloc_is_heap(size_t bytes) {
    if (ty_region_heap_ctx()) return 1;
    if (ty_buf_root_ctx()) return 1;
    if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok()) return 1;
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
            if (g_arena_stats) ty_stats_charge(grow, 0);
            return old;
        }
        return NULL;
    }
    if (ty_esc_on) {
        if (ty_esc_blk && (char *)old + olda == ty_esc_cur &&
                (size_t)(ty_esc_end - ty_esc_cur) >= grow) {
            ty_esc_cur += grow;
            if (g_arena_stats) { ty_esc_blk->used += grow; ty_stats_charge(grow, 0); }
            return old;
        }
        return NULL;
    }
    if (ty_bump_is_mt()) {
        if (ty_blk_t && (char *)old + olda == ty_bump_cur &&
                (size_t)(ty_bump_end - ty_bump_cur) >= grow) {
            ty_bump_cur += grow;
            if (g_arena_stats) { ty_blk_t->used += grow; ty_stats_charge(grow, 0); }
            return old;
        }
        return NULL;
    }
    if (ty_blk_g && (char *)old + olda == ty_bump_gcur &&
            (size_t)(ty_bump_gend - ty_bump_gcur) >= grow) {
        ty_bump_gcur += grow;
        if (g_arena_stats) { ty_blk_g->used += grow; ty_stats_charge(grow, 0); }
        return old;
    }
    return NULL;
}

static void *ty_buf_grow_ex(void *old, size_t oldbytes, size_t newbytes,
                            size_t copylen, int reg_heap) {
    TyBufHdr *h = NULL;
    int is_b = 0;
    if (old && !ty_cell_arena && (((uintptr_t)old & 15u) == 0)) {
        h = (TyBufHdr *)((char *)old - TY_BUF_HDR);
        uint32_t mg = h->magic;
        if (TY_BUF_IS_SLAB(mg)) {
            int ocls = TY_BUF_SLAB_CLS(mg);
            if (newbytes <= TY_SLAB_MAX && ty_slab_cls(newbytes) == ocls) {
                return old;
            }
            TyBufHdr *nh = NULL;
            if (!ty_bump_is_mt() && newbytes <= TY_SLAB_MAX) {
                nh = ty_slab_alloc(newbytes);
            } else {
                nh = (TyBufHdr *)malloc(TY_BUF_HDR + newbytes);
                if (!nh) ty_ll_oom();
                nh->magic = TY_BUF_MAGIC_M;
            }
            if (__builtin_expect(g_arena_stats, 0)) ty_stats_charge(TY_BUF_HDR + newbytes, 1);
            nh->own = NULL;
            atomic_init(&nh->pad, 0);
            void *nd = (char *)nh + TY_BUF_HDR;
            if (copylen > 0) memcpy(nd, old, copylen);
            h->magic = 0;
            if (!ty_bump_is_mt()) ty_slab_free_cls(h, ocls);
            return nd;
        }
        if (mg == TY_BUF_MAGIC_M) {
            TyOwnRec *r = (TyOwnRec *)h->own;
            TyBufHdr *nh = (TyBufHdr *)realloc(h, TY_BUF_HDR + newbytes);
            if (!nh) ty_ll_oom();
            nh->magic = TY_BUF_MAGIC_M;
            nh->own = r;
            if (r) {
                r->data = (char *)nh + TY_BUF_HDR;
                r->base = nh;
                r->ownslot = &nh->own;
                r->bytes = (long long)newbytes;
            }
            return (char *)nh + TY_BUF_HDR;
        }
        if (mg == TY_BUF_MAGIC_B) is_b = 1;
    }
    if (old) {
        void *nd = ty_buf_extend_raw(old, oldbytes, newbytes);
        if (nd) return nd;
    }
    void *nd = NULL;
    if (reg_heap && ty_region_heap_ctx()) nd = ty_buf_alloc_region_h(newbytes, 0);
    else nd = ty_buf_alloc(newbytes, 0);
    if (old && copylen > 0) memcpy(nd, old, copylen);
    if (old && !is_b && !reg_heap && oldbytes < TY_LARGE_MIN) {
        TyReg *r = ty_active_reg();
        if (r) {
            int b = ty_fl_bkt(oldbytes);
            if (b >= 0) {
                *(void **)old = (r->fl_mask & (1u << b)) ? r->fl[b] : NULL;
                r->fl[b] = old;
                r->fl_mask |= (1u << b);
            }
        }
    }
    return nd;
}

static void *ty_buf_grow(void *old, size_t oldbytes, size_t newbytes,
                         size_t copylen) {
    return ty_buf_grow_ex(old, oldbytes, newbytes, copylen, 0);
}

/* Malloc-backed strings for escaping copies: 16-byte aligned data (offset 48)
 * distinguishes them from bump/literal strings (8-byte aligned data at offset
 * 8), so ty_ll_str_release can free only owned copies on replacement. */
static char *ty_ll_str_mh(long long n, long long cap) {
    if (cap < n) cap = n;
    size_t pay = 16u + (size_t)cap + 1u;
    TyBufHdr *h = NULL;
    if (!ty_bump_is_mt() && pay <= TY_SLAB_MAX) {
        h = ty_slab_alloc(pay);
    } else {
        h = (TyBufHdr *)malloc(TY_BUF_HDR + pay);
        if (!h) ty_ll_oom();
        h->magic = TY_BUF_MAGIC_M;
    }
    h->own = NULL;
    atomic_init(&h->pad, 1);
    char *base = (char *)h;
    *(long long *)(base + TY_BUF_HDR + 8u) = n;
    char *data = base + TY_BUF_HDR + 16u;
    if (n > 0) memset(data, 0, (size_t)n);
    data[n] = '\0';
    return data;
}

static TyBufHdr *ty_str_hdr(const char *s) {
    if (!s || ((uintptr_t)s & 15u) != 0) return NULL;
    long long n = ((const long long *)s)[-1];
    if (n < 0) return NULL;
    TyBufHdr *h = (TyBufHdr *)(s - (TY_BUF_HDR + 16u));
    return TY_BUF_IS_HEAP(h->magic) ? h : NULL;
}

char *ty_ll_str_ref(const char *p) {
    if (!p) return (char *)p;
    TyBufHdr *h = ty_str_hdr(p);
    if (h) {
        if (!ty_bump_is_mt()) {
            uint32_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
            atomic_store_explicit(&h->pad, c + 1, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&h->pad, 1, memory_order_relaxed);
        }
    }
    return (char *)p;
}

char *ty_ll_str_clone_or_ref(const char *s) {
    if (!s) return NULL;
    long long raw = ((const long long *)s)[-1];
    if (raw < 0) return (char *)s;
    if (ty_ret_target_active() || !ty_escape_mh_ok()) {
        /* Header + raw bytes + NUL; the bump block is 16-byte aligned, so
         * dropping the NUL byte lets the next block's header overwrite it. */
        char *base = (char *)ty_bump((size_t)raw + 9u);
        *(long long *)base = raw;
        char *r = base + 8;
        if (raw > 0) memcpy(r, s, (size_t)raw);
        r[raw] = '\0';
        return r;
    }
    TyBufHdr *h = ty_str_hdr(s);
    if (h) return ty_ll_str_ref(s);
    char *r = ty_ll_str_mh(raw, raw);
    if (raw > 0) memcpy(r, s, (size_t)raw);
    r[raw] = '\0';
    return r;
}

void ty_ll_str_release(void *p) {
    if (!p) return;
    const char *s = (const char *)p;
    TyBufHdr *h = ty_str_hdr(s);
    if (!h) return;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
        if (c > 1) {
            atomic_store_explicit(&h->pad, c - 1, memory_order_relaxed);
            return;
        }
    } else if (atomic_fetch_sub_explicit(&h->pad, 1, memory_order_acq_rel) > 1) {
        return;
    }
    uint32_t mg = h->magic;
    h->magic = 0;
    if (TY_BUF_IS_SLAB(mg)) { if (!ty_bump_is_mt()) ty_slab_free_cls(h, TY_BUF_SLAB_CLS(mg)); }
    else free(h);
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
    TyBufHdr *h = NULL;
    if (!ty_bump_is_mt() && (size_t)n <= TY_SLAB_MAX) {
        h = ty_slab_alloc((size_t)n);
    } else {
        h = (TyBufHdr *)malloc(TY_BUF_HDR + (size_t)n);
        if (!h) ty_ll_oom();
        h->magic = TY_BUF_MAGIC_M;
    }
    if (__builtin_expect(g_arena_stats, 0)) ty_stats_charge(TY_BUF_HDR + (size_t)n, 1);
    h->own = NULL;
    atomic_init(&h->pad, 1);
    void *d = (char *)h + TY_BUF_HDR;
    memset(d, 0, (size_t)n);
    return d;
}

/* Closure environment reference counting: env blocks allocated by
 * ty_ll_alloc_env (MAGIC_M/MAGIC_S) store atomic refs in TyBufHdr.pad. Scratch
 * bump env blocks have no header and retain/release are no-ops. */
void ty_ll_env_retain(void *p) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    if (!TY_BUF_IS_HEAP(h->magic)) return;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
        atomic_store_explicit(&h->pad, c + 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&h->pad, 1, memory_order_relaxed);
}

void ty_ll_env_set_finalizer(void *p, void *fin) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    if (TY_BUF_IS_HEAP(h->magic)) h->own = fin;
}

int ty_ll_env_dec(void *p) {
    if (!p || ((uintptr_t)p & 15u)) return 0;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    uint32_t mg = h->magic;
    if (!TY_BUF_IS_HEAP(mg)) return 0;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
        if (c > 1) {
            atomic_store_explicit(&h->pad, c - 1, memory_order_relaxed);
            return 0;
        }
        atomic_store_explicit(&h->pad, 0, memory_order_relaxed);
        return 1;
    }
    if (atomic_fetch_sub_explicit(&h->pad, 1, memory_order_acq_rel) > 1) return 0;
    return 1;
}

void ty_ll_env_release(void *p) {
    if (!p || ((uintptr_t)p & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)p - TY_BUF_HDR);
    uint32_t mg = h->magic;
    if (!TY_BUF_IS_HEAP(mg)) return;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&h->pad, memory_order_relaxed);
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
    if (TY_BUF_IS_SLAB(mg)) { if (!ty_bump_is_mt()) ty_slab_free_cls(h, TY_BUF_SLAB_CLS(mg)); }
    else free(h);
}

/* Release a malloc/slab-header array/vector data buffer created by ty_buf_alloc.
 * Raw bump/escape/cell buffers have no header and stay arena-owned; if the
 * buffer is tracked by a function scope, detach the scope record so the
 * scope cannot free it a second time (scope_end tolerates NULL base). */
void ty_ll_buf_release(void *data) {
    if (!data || ((uintptr_t)data & 15u)) return;
    TyBufHdr *h = (TyBufHdr *)((char *)data - TY_BUF_HDR);
    uint32_t mg = h->magic;
    if (!TY_BUF_IS_HEAP(mg)) return;
    if (h->own) {
        TyOwnRec *r = (TyOwnRec *)h->own;
        r->base = NULL;
        r->data = NULL;
        r->ownslot = NULL;
    }
    h->magic = 0;
    if (TY_BUF_IS_SLAB(mg)) { if (!ty_bump_is_mt()) ty_slab_free_cls(h, TY_BUF_SLAB_CLS(mg)); }
    else free(h);
}

static char *ty_ll_str_alloc(long long n) {
    if (n < 0) {
        fprintf(stderr, "tycho: string length %lld out of range\n", n);
        exit(1);
    }
    if (ty_cell_arena) {
        char *base = (char *)malloc((size_t)n + 9u);
        if (!base) ty_ll_oom();
        ty_stats_charge((size_t)n + 9u, 1);
        *(long long *)base = n;
        char *data = base + 8;
        data[n] = '\0';
        return data;
    }
    if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok())
        return ty_ll_str_mh(n, n);
    if ((size_t)n + 1u >= TY_LARGE_MIN && !ty_esc_on &&
            ty_scope_active()) {
        char *base = (char *)malloc((size_t)n + 9u);
        if (!base) ty_ll_oom();
        ty_stats_charge((size_t)n + 9u, 1);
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
        char *data = NULL;
        if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok()) {
            data = ty_ll_str_mh(len, nc);
        } else {
            char *base = (char *)ty_bump((size_t)nc + 8u);
            data = base + 8;
            *(long long *)base = len;
            if (len > 0 && s) memcpy(data, s, (size_t)len);
            data[len] = '\0';
        }
        if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok() && len > 0 && s) {
            memcpy(data, s, (size_t)len);
            data[len] = '\0';
        }
        if (cap > 0 && s) ty_ll_str_release((void *)s);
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

void ty_ll_acc_release(char **slot, LLStrAppend *st) {
    if (st && st->data && slot && *slot == st->data) {
        char *p = st->data;
        st->data = NULL;
        st->cap = 0;
        ty_ll_str_release(p);
    }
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
#if defined(__linux__) || defined(__APPLE__)
    if (getenv("TYCHO_BACKTRACE")) {
        void *frames[64];
        int n = backtrace(frames, 64);
        fprintf(stderr, "  backtrace (%d frame(s); resolve with addr2line):\n", n);
        backtrace_symbols_fd(frames, n, 2);
    }
#endif
}

void ty_ll_reserve_guard(long long n, long long elem) {
    if (elem < 1) elem = 1;
    if (n < 0 || (uint64_t)n > (uint64_t)(size_t)-1 / (uint64_t)elem) {
        fprintf(stderr, "tycho: reserve capacity %lld out of range\n", n);
        exit(1);
    }
}

void ty_ll_map_cap_guard(long long cap) {
    if (cap < 0 || cap > 2147483000LL ||
            (uint64_t)cap > (uint64_t)((size_t)-1) / (4u * sizeof(int))) {
        fprintf(stderr, "tycho: map capacity %lld out of range\n", cap);
        exit(1);
    }
}

__attribute__((cold, noreturn))
void ty_ll_str_oob_die(long long i, long long n, const char *file, long long line) {
    fprintf(stderr, "tycho: string index %lld out of bounds (len %lld)\n", i, n);
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_str_oob(long long i, long long n, const char *file, long long line) {
    if (i >= 0 && i < n) return;
    ty_ll_str_oob_die(i, n, file, line);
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

__attribute__((cold, noreturn))
void ty_ll_precondition_die(const char *file, long long line, const char *txt) {
    fprintf(stderr, "tycho: precondition failed at %s:%lld: requires(%s)\n",
            file ? file : "?", line, txt ? txt : "condition");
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

typedef struct { long long len; char s[8]; } TyAsciiStr;
static TyAsciiStr ty_ascii_tbl[128];
static int ty_ascii_ready = 0;

static void ty_ascii_init(void) {
    for (int i = 0; i < 128; i++) {
        ty_ascii_tbl[i].len = 1;
        ty_ascii_tbl[i].s[0] = (char)i;
        ty_ascii_tbl[i].s[1] = '\0';
    }
    ty_ascii_ready = 1;
}

char *ty_ll_char_to_str(long long c, const char *file, long long line) {
    if (c < 0 || c > 255) {
        fprintf(stderr, "tycho: chr(%lld) out of byte range 0..255\n", c);
        ty_ll_at(file, line);
        exit(1);
    }
    if (c < 128 && !ty_bump_is_mt()) {
        if (__builtin_expect(!ty_ascii_ready, 0)) ty_ascii_init();
        return ty_ascii_tbl[c].s;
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
    long long nc = need;
    if ((unsigned long long)nc > (unsigned long long)(SIZE_MAX / (size_t)esz)) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    void *nd = ty_buf_grow(a->data, (size_t)a->cap * (size_t)esz,
        (size_t)nc * (size_t)esz, (size_t)a->len * (size_t)esz);
    a->data = nd;
    a->cap = nc;
}

void ty_ll_arr_reserve_to(void *p, long long esz, long long cap) {
    if (!p || esz < 1 || cap <= 0) return;
    TyArr *a = (TyArr *)p;
    if (cap <= a->cap) return;
    if ((unsigned long long)cap > (unsigned long long)(SIZE_MAX / (size_t)esz)) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    void *nd = ty_buf_grow(a->data, (size_t)a->cap * (size_t)esz,
        (size_t)cap * (size_t)esz, (size_t)a->len * (size_t)esz);
    a->data = nd;
    a->cap = cap;
}

void ty_ll_arr_reserve_between(void *p, long long esz, long long lo, long long hi,
                               long long adj) {
    if (!p || esz < 1) return;
    __int128 d = (__int128)hi - (__int128)lo + (__int128)adj;
    if (d <= 0) return;
    if (d > (__int128)0x7fffffffffffffffLL) {
        fprintf(stderr, "tycho: array length overflow\n");
        exit(1);
    }
    ty_ll_arr_reserve_add(p, esz, (long long)d);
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

__attribute__((cold, noreturn))
void ty_ll_arr_pop_empty(const char *file, long long line) {
    fprintf(stderr, "tycho: pop from an empty array\n");
    ty_ll_at(file, line);
    exit(1);
}

void ty_ll_arr_pop(TyArr *a, void *out, long long esz,
                   const char *file, long long line) {
    if (a->len == 0) ty_ll_arr_pop_empty(file, line);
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
    if (tycho_memfs_enabled()) {
        unsigned char *copy = NULL; tycho_int n = 0;
        if (tycho_memfs_read_file(path, &copy, &n) != 1) return ty_ll_str_new("", 0);
        char *out = ty_ll_str_new(copy ? (const char *)copy : "", (long long)n);
        free(copy);
        return out;
    }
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
    if (tycho_memfs_enabled()) {
        tycho_int n = ty_ll_str_len(data);
        return tycho_memfs_write_file(path, (const unsigned char *)(data ? data : ""), n) == 1 ? 1 : 0;
    }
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
    if (tycho_memfs_enabled()) {
        char **names = NULL; tycho_int n = 0;
        tycho_memfs_list(path ? path : "", &names, &n);
        for (tycho_int i = 0; i < n; i++) {
            char *e = ty_ll_str_new(names[i], (long long)strlen(names[i]));
            ty_ll_arr_push(out, &e, (long long)sizeof(char *));
            free(names[i]);
        }
        free(names);
        return;
    }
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
#if defined(__APPLE__)
    int ac = *_NSGetArgc();
    char **av = *_NSGetArgv();
    ty_ll_arr_new(out, ac > 0 ? ac : 1, (long long)sizeof(char *));
    for (int i = 0; i < ac; i++) {
        const char *s = av[i] ? av[i] : "";
        char *e = ty_ll_str_new(s, (long long)strlen(s));
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
    }
    if (ac <= 0) {
        char *e = ty_ll_str_new("", 0);
        ty_ll_arr_push(out, &e, (long long)sizeof(char *));
    }
    return;
#endif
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
    if (ty_region_heap_ctx()) return ty_buf_alloc_region_h(bytes, 0);
    if (ty_buf_root_ctx() || (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok()))
        return ty_buf_alloc(bytes, 0);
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
        if (TY_BUF_IS_HEAP(h->magic)) {
            return ty_buf_grow_ex((void *)old, oldbytes, newbytes, oldbytes, 1);
        }
    }
    if (ty_buf_root_ctx()) {
        return ty_buf_grow_ex((void *)old, oldbytes, newbytes, oldbytes, 1);
    }
    if (ty_region_heap_ctx()) {
        void *p = ty_buf_alloc_region_h(newbytes, 0);
        if (old && oldbytes > 0) memcpy(p, old, oldbytes);
        return p;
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
 * Entries live in physical slots with a `live` byte each. Delete tombstones the
 * slot in O(1); iteration scans physical slots skipping dead ones, and append
 * compacts live entries in place once the dead fraction passes 1/8 (which
 * preserves order and bounds memory without O(n) deletes). Side indexes point
 * at physical slots (`idx`/`sidx` value = slot + 1, -1 tombstone, 0 empty). */
typedef struct {
    long long *sidx;
    long long sicap;
    long long sitomb;
    long long *hhash;
    long long *hnext;
    long long hcap;
    long long *hbucket;
    long long hbcap;
    int sidx_bump;
    int hb_bump;
    int hh_bump;
    int aux_heap;
} TyMapAux;

typedef struct {
    void *keys;
    void *vals;
    unsigned char *live;
    int32_t *idx;
    TyMapAux *aux;
    int32_t len;
    int32_t ecount;
    int32_t cap;
    int32_t icap;
    _Atomic uint32_t refs;
    uint32_t flags; /* bit 0: buf_heap, bit 1: desc_heap, bits 2-3: idx_bump, bits 4..: itomb */
} TyMapData;

static TyMapAux *ty_map_aux(TyMapData *m) {
    if (m->aux) return m->aux;
    int ah = ty_buf_alloc_is_heap(sizeof(TyMapAux));
    TyMapAux *a = (TyMapAux *)ty_buf_alloc_map(sizeof(TyMapAux), 1);
    a->aux_heap = ah;
    m->aux = a;
    return a;
}

static void ty_map_alloc_kvl(long long cap, long long ksz, long long vsz,
                             void **ok, void **ov, unsigned char **ol, int *is_heap) {
    size_t kb = (size_t)cap * (size_t)ksz;
    size_t vb = (size_t)cap * (size_t)vsz;
    size_t lb = (size_t)cap;
    size_t off_v = (kb + 7u) & ~(size_t)7u;
    size_t off_l = off_v + ((vb + 7u) & ~(size_t)7u);
    size_t total = off_l + lb;
    *is_heap = ty_buf_alloc_is_heap(total);
    void *buf = ty_buf_alloc_map(total, 1);
    *ok = buf;
    *ov = (char *)buf + off_v;
    *ol = (unsigned char *)buf + off_l;
}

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
    if (ty_region_heap_ctx()) {
        *bump = 2;
        return ty_buf_alloc_region_h(bytes, 1);
    }
    if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok()) {
        *bump = 2;
        return ty_buf_alloc(bytes, 1);
    }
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
    if (!p || bump == 1) return;
    if (bump == 2) {
        ty_ll_buf_release(p);
        return;
    }
    free(p);
}

static void *ty_map_idx32_alloc(long long n, int *bump) {
    if (n < 1 || (uint64_t)n > (uint64_t)(SIZE_MAX / sizeof(int32_t))) ty_ll_oom();
    size_t bytes = (size_t)n * sizeof(int32_t);
    if (ty_region_heap_ctx()) {
        *bump = 2;
        return ty_buf_alloc_region_h(bytes, 1);
    }
    if (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok()) {
        *bump = 2;
        return ty_buf_alloc(bytes, 1);
    }
    if (ty_map_in_region()) {
        *bump = 1;
        void *p = ty_bump(bytes);
        memset(p, 0, bytes);
        return p;
    }
    *bump = 0;
    void *p = calloc((size_t)n, sizeof(int32_t));
    if (!p) ty_ll_oom();
    return p;
}

void *ty_ll_map_new(long long cap, long long ksz, long long vsz) {
    if (cap < 0) cap = 0;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = NULL;
    int desc_heap = 0;
    if (ty_buf_root_ctx() ||
            (ty_esc_on && !ty_ret_target_active() && ty_escape_mh_ok())) {
        TyBufHdr *h = NULL;
        if (!ty_bump_is_mt() && sizeof(TyMapData) <= TY_SLAB_MAX) {
            h = ty_slab_alloc(sizeof(TyMapData));
        } else {
            h = (TyBufHdr *)malloc(TY_BUF_HDR + sizeof(TyMapData));
            if (!h) ty_ll_oom();
            h->magic = TY_BUF_MAGIC_M;
        }
        h->own = NULL;
        atomic_init(&h->pad, 1);
        m = (TyMapData *)((char *)h + TY_BUF_HDR);
        desc_heap = 1;
    } else {
        m = (TyMapData *)ty_bump(sizeof(TyMapData));
    }
    memset(m, 0, sizeof(TyMapData));
    atomic_init(&m->refs, 1u);
    m->flags = desc_heap ? 2u : 0u;
    if (cap > 0) {
        int bh = 0;
        ty_map_alloc_kvl(cap, ksz, vsz, &m->keys, &m->vals, &m->live, &bh);
        if (bh) m->flags |= 1u;
        m->cap = cap;
    }
    return m;
}

long long ty_ll_map_len(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    return m->len;
}

long long ty_ll_map_ecount(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    return m->ecount;
}

int ty_ll_map_live(void *p, long long i) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    return i >= 0 && i < m->ecount && m->live && m->live[i];
}

void ty_ll_map_mark_live(void *p, long long i) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (i < 0 || i >= m->cap || !m->live) return;
    if (i >= m->ecount) {
        m->live[i] = 1;
        m->ecount = i + 1;
        m->len += 1;
    } else if (!m->live[i]) {
        m->live[i] = 1;
        m->len += 1;
    }
}

void ty_ll_map_set_len(void *p, long long n) {
    if (!p) return;
    ((TyMapData *)p)->len = n;
}

void ty_ll_map_retain(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        atomic_store_explicit(&m->refs, c + 1u, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&m->refs, 1u, memory_order_relaxed);
}

int ty_ll_map_shared(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        return atomic_load_explicit(&m->refs, memory_order_relaxed) > 1u;
    }
    return atomic_load_explicit(&m->refs, memory_order_acquire) > 1u;
}

void ty_ll_map_drop(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        if (c > 0u) atomic_store_explicit(&m->refs, c - 1u, memory_order_relaxed);
        return;
    }
    uint32_t cur = atomic_load_explicit(&m->refs, memory_order_relaxed);
    while (cur > 0u && !atomic_compare_exchange_weak_explicit(
            &m->refs, &cur, cur - 1u, memory_order_acq_rel, memory_order_relaxed)) {}
}

int ty_ll_map_begin_destroy(void *p) {
    if (!p) return 0;
    TyMapData *m = (TyMapData *)p;
    if (!ty_bump_is_mt()) {
        uint32_t c = atomic_load_explicit(&m->refs, memory_order_relaxed);
        if (c > 1u) {
            atomic_store_explicit(&m->refs, c - 1u, memory_order_relaxed);
            return 0;
        }
        return 1;
    }
    if (atomic_fetch_sub_explicit(&m->refs, 1u, memory_order_acq_rel) > 1u) return 0;
    return 1;
}

void ty_ll_map_destroy(void *p) {
    if (!p) return;
    TyMapData *m = (TyMapData *)p;
    if ((m->flags & 1u) && m->keys) ty_ll_buf_release(m->keys);
    if (m->idx) ty_map_idx_free(m->idx, (int)((m->flags >> 2) & 3u));
    TyMapAux *a = m->aux;
    if (a) {
        ty_map_idx_free(a->sidx, a->sidx_bump);
        ty_map_idx_free(a->hbucket, a->hb_bump);
        ty_map_idx_free(a->hhash, a->hh_bump);
        ty_map_idx_free(a->hnext, a->hh_bump);
        int ah = a->aux_heap;
        m->aux = NULL;
        if (ah) ty_ll_buf_release(a);
    }
    m->keys = NULL;
    m->vals = NULL;
    m->live = NULL;
    m->idx = NULL;
    m->len = 0;
    m->ecount = 0;
    m->cap = 0;
    m->icap = 0;
    uint32_t fl = m->flags;
    m->flags = 0u;
    atomic_store_explicit(&m->refs, 0u, memory_order_relaxed);
    if (fl & 2u) ty_ll_buf_release(m);
}

static void ty_ll_map_compact(TyMapData *m, long long ksz, long long vsz);

static void ty_ll_map_grow(TyMapData *m, long long ksz, long long vsz) {
    if (m->cap > 0 && m->ecount >= m->cap) {
        long long dead = m->ecount - m->len;
        if (dead * 8 > m->cap) {
            ty_ll_map_compact(m, ksz, vsz);
            if (m->ecount < m->cap) return;
        }
    }
    long long nc = m->cap ? m->cap * 2 : 2;
    void *oldk = m->keys;
    void *oldv = m->vals;
    unsigned char *oldl = m->live;
    void *nk = NULL;
    void *nv = NULL;
    unsigned char *nlv = NULL;
    int bh = 0;
    ty_map_alloc_kvl(nc, ksz, vsz, &nk, &nv, &nlv, &bh);
    if (m->ecount > 0) {
        memcpy(nk, oldk, (size_t)m->ecount * (size_t)ksz);
        memcpy(nv, oldv, (size_t)m->ecount * (size_t)vsz);
        memcpy(nlv, oldl, (size_t)m->ecount);
    }
    if ((m->flags & 1u) && oldk) ty_ll_buf_release(oldk);
    m->keys = nk;
    m->vals = nv;
    m->live = nlv;
    if (bh) m->flags |= 1u;
    else m->flags &= ~1u;
    m->cap = nc;
    if (m->aux && m->aux->hhash) {
        TyMapAux *a = m->aux;
        int nbm = 0;
        long long *nh = (long long *)ty_map_idx_alloc(nc, &nbm);
        long long *nn = (long long *)ty_map_idx_alloc(nc, &nbm);
        if (m->ecount > 0) {
            memcpy(nh, a->hhash, (size_t)m->ecount * sizeof(long long));
            memcpy(nn, a->hnext, (size_t)m->ecount * sizeof(long long));
        }
        ty_map_idx_free(a->hhash, a->hh_bump);
        ty_map_idx_free(a->hnext, a->hh_bump);
        a->hhash = nh;
        a->hnext = nn;
        a->hcap = nc;
        a->hh_bump = nbm;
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
    TyMapAux *a = ty_map_aux(m);
    if (!a->hhash || a->hcap <= idx) {
        long long nc = a->hcap ? a->hcap * 2 : 8;
        while (nc <= idx) nc *= 2;
        int nbm = 0;
        long long *nh = (long long *)ty_map_idx_alloc(nc, &nbm);
        long long *nn = (long long *)ty_map_idx_alloc(nc, &nbm);
        if (a->hhash && m->ecount > 0) {
            memcpy(nh, a->hhash, (size_t)m->ecount * sizeof(long long));
            memcpy(nn, a->hnext, (size_t)m->ecount * sizeof(long long));
        }
        ty_map_idx_free(a->hhash, a->hh_bump);
        ty_map_idx_free(a->hnext, a->hh_bump);
        a->hhash = nh;
        a->hnext = nn;
        a->hcap = nc;
        a->hh_bump = nbm;
    }
    if (!a->hbucket || a->hbcap < (m->len + 1) * 2 + 2) {
        long long nc = 16;
        while (nc < (m->len + 1) * 2 + 2) nc *= 2;
        int nbm = 0;
        long long *nb = (long long *)ty_map_idx_alloc(nc, &nbm);
        ty_map_idx_free(a->hbucket, a->hb_bump);
        a->hbucket = nb;
        a->hbcap = nc;
        a->hb_bump = nbm;
        for (long long j = 0; j < m->ecount; j++) {
            if (!m->live[j]) continue;
            long long b = a->hhash[j] & (nc - 1);
            a->hnext[j] = a->hbucket[b];
            a->hbucket[b] = j + 1;
        }
    }
    a->hhash[idx] = hash;
    long long b = hash & (a->hbcap - 1);
    a->hnext[idx] = a->hbucket[b];
    a->hbucket[b] = idx + 1;
}

long long ty_ll_map_hfind(void *p, long long hash, long long prev) {
    if (!p) return -1;
    TyMapData *m = (TyMapData *)p;
    TyMapAux *a = m->aux;
    if (m->len <= 0 || !a || !a->hbucket || a->hbcap <= 0) return -1;
    long long cur1;
    if (prev < 0) {
        long long b = hash & (a->hbcap - 1);
        cur1 = a->hbucket[b];
    } else {
        if (prev >= m->ecount || prev >= a->hcap) return -1;
        cur1 = a->hnext[prev];
    }
    while (cur1 > 0) {
        long long cur = cur1 - 1;
        if (cur >= a->hcap) return -1;
        if (cur < m->ecount && m->live[cur] && a->hhash[cur] == hash) return cur;
        cur1 = a->hnext[cur];
    }
    return -1;
}

void ty_ll_map_ensure(void *p, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (m->ecount < m->cap) return;
    ty_ll_map_grow(m, ksz, vsz);
}

/* Odd-multiplier hash: a permutation modulo 2^64, so distinct keys never
 * collide before the table mask like C's integer map hash. */
static inline __attribute__((always_inline)) unsigned long long ty_ll_hash_i(long long k) {
    return (unsigned long long)k * 0x9e3779b97f4a7c15ULL;
}

static void ty_ll_map_irehash(TyMapData *m, long long want) {
    long long nc = 8;
    long long need = want * 2;
    while (nc < need) nc *= 2;
    int32_t *ni;
    if (m->idx && m->icap >= nc) {
        nc = m->icap;
        ni = m->idx;
        memset(ni, 0, (size_t)nc * sizeof(int32_t));
    } else {
        int nbm = 0;
        ni = (int32_t *)ty_map_idx32_alloc(nc, &nbm);
        if (m->idx) ty_map_idx_free(m->idx, (int)((m->flags >> 2) & 3u));
        m->flags = (m->flags & ~12u) | (((uint32_t)nbm & 3u) << 2);
    }
    m->idx = ni;
    m->icap = (int32_t)nc;
    m->flags &= 15u; /* clear itomb */
    long long mask = nc - 1;
    long long *ok = (long long *)m->keys;
    for (long long i = 0; i < m->ecount; i++) {
        if (!m->live[i]) continue;
        long long h = (long long)(ty_ll_hash_i(ok[i]) & (unsigned long long)mask);
        while (ni[h] != 0) h = (h + 1) & mask;
        ni[h] = (int32_t)(i + 1);
    }
}

static inline __attribute__((always_inline)) long long ty_ll_map_ifind(TyMapData *m, long long k) {
    if (!m || m->len <= 0) return -1;
    int32_t *idx = m->idx;
    if (!idx || m->icap < m->len * 2) {
        /* Lookups never allocate: a map with no usable side index is scanned
         * linearly (insertion/slot paths maintain the index afterwards). */
        long long *ok = (long long *)m->keys;
        long long ec = m->ecount;
        if (m->len == ec) {
            for (long long i = 0; i < ec; i++)
                if (ok[i] == k) return i;
            return -1;
        }
        for (long long i = 0; i < ec; i++)
            if (m->live[i] && ok[i] == k) return i;
        return -1;
    }
    long long mask = (long long)m->icap - 1;
    long long h = (long long)(ty_ll_hash_i(k) & (unsigned long long)mask);
    long long *ok = (long long *)m->keys;
    for (;;) {
        int32_t v = idx[h];
        if (v == 0) return -1;
        if (v > 0 && ok[v - 1] == k) return (long long)(v - 1);
        h = (h + 1) & mask;
    }
}

static inline __attribute__((always_inline)) void ty_ll_map_iput_idx(TyMapData *m, long long i) {
    int32_t *idx = m->idx;
    long long mask = (long long)m->icap - 1;
    long long k = ((long long *)m->keys)[i];
    long long h = (long long)(ty_ll_hash_i(k) & (unsigned long long)mask);
    long long tomb = -1;
    for (;;) {
        int32_t v = idx[h];
        if (v == 0) break;
        if (v == -1 && tomb < 0) tomb = h;
        else if (v == (int32_t)(i + 1)) return;
        h = (h + 1) & mask;
    }
    if (tomb >= 0) {
        idx[tomb] = (int32_t)(i + 1);
        uint32_t tb = m->flags >> 4;
        if (tb > 0) m->flags = (m->flags & 15u) | ((tb - 1u) << 4);
    } else {
        idx[h] = (int32_t)(i + 1);
    }
}

__attribute__((always_inline)) long long ty_ll_map_find_i(void *p, long long k) {
    return ty_ll_map_ifind((TyMapData *)p, k);
}

/* Integer-keyed m[k] place: find or append a key at the tail with the zero
 * value bytes at `zero`, updating the side index and the `%tycho_map` length. */
static __attribute__((noinline)) void *ty_ll_map_slot_i_slow(void *mvp, long long k,
                       long long ksz, long long vsz, const void *zero) {
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = *(TyMapData **)mvp;
    if (!m) {
        m = (TyMapData *)ty_ll_map_new(0, ksz, vsz);
        *(TyMapData **)mvp = m;
    }
    if (m->ecount >= m->cap) ty_ll_map_grow(m, ksz, vsz);
    long long i = m->ecount;
    if (ksz == 8) {
        ((long long *)m->keys)[i] = k;
    } else {
        memset((char *)m->keys + (size_t)i * (size_t)ksz, 0, (size_t)ksz);
        memcpy((char *)m->keys + (size_t)i * (size_t)ksz, &k,
               (size_t)ksz < 8 ? (size_t)ksz : 8);
    }
    memcpy((char *)m->vals + (size_t)i * (size_t)vsz, zero, (size_t)vsz);
    m->live[i] = 1;
    m->ecount = (int32_t)(i + 1);
    m->len = m->len + 1;
    if (m->idx || m->ecount >= 8) {
        long long tb = (long long)(m->flags >> 4);
        if (!m->idx || (m->len + tb) * 2 > m->icap)
            ty_ll_map_irehash(m, m->len);
        else
            ty_ll_map_iput_idx(m, i);
    }
    int32_t l32 = (int32_t)m->len;
    *(int32_t *)((char *)mvp + 8) = l32;
    return (char *)m->vals + (size_t)i * (size_t)vsz;
}

__attribute__((always_inline)) void *ty_ll_map_slot_i(void *mvp, long long k, long long ksz, long long vsz,
                       const void *zero) {
    TyMapData *m = *(TyMapData **)mvp;
    if (__builtin_expect(m != NULL, 1)) {
        long long i = ty_ll_map_ifind(m, k);
        if (__builtin_expect(i >= 0, 1))
            return (char *)m->vals + (size_t)i * (size_t)vsz;
    }
    return ty_ll_map_slot_i_slow(mvp, k, ksz, vsz, zero);
}

void ty_ll_map_del_i(void *p, long long i, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (i < 0 || i >= m->ecount || !m->live || !m->live[i]) return;
    long long k = 0;
    memcpy(&k, (char *)m->keys + (size_t)i * (size_t)ksz,
           (size_t)ksz < 8 ? (size_t)ksz : 8);
    if (m->idx && m->icap > 0) {
        long long mask = (long long)m->icap - 1;
        long long h = (long long)(ty_ll_hash_i(k) & (unsigned long long)mask);
        for (;;) {
            int32_t v = m->idx[h];
            if (v == 0) break;
            if (v == (int32_t)(i + 1)) {
                m->idx[h] = -1;
                uint32_t tb = (m->flags >> 4) + 1u;
                m->flags = (m->flags & 15u) | (tb << 4);
                break;
            }
            h = (h + 1) & mask;
        }
    }
    m->live[i] = 0;
    m->len = m->len - 1;
    long long tb = (long long)(m->flags >> 4);
    if (m->idx && tb > 16 && tb * 2 > m->icap)
        ty_ll_map_irehash(m, m->len);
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
    TyMapAux *a = ty_map_aux(m);
    long long nc = 16;
    long long need = want * 2;
    while (nc < need) nc *= 2;
    long long *ni;
    if (a->sidx && a->sicap >= nc) {
        nc = a->sicap;
        ni = a->sidx;
        memset(ni, 0, (size_t)nc * sizeof(long long));
    } else {
        int nbm = 0;
        ni = (long long *)ty_map_idx_alloc(nc, &nbm);
        ty_map_idx_free(a->sidx, a->sidx_bump);
        a->sidx_bump = nbm;
    }
    a->sidx = ni;
    a->sicap = nc;
    a->sitomb = 0;
    long long mask = nc - 1;
    const char **ok = (const char **)m->keys;
    for (long long i = 0; i < m->ecount; i++) {
        if (!m->live[i]) continue;
        long long h = (long long)(ty_ll_hash_s(ok[i]) & (unsigned long long)mask);
        while (ni[h] != 0) h = (h + 1) & mask;
        ni[h] = i + 1;
    }
}

static void ty_ll_map_compact(TyMapData *m, long long ksz, long long vsz) {
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    long long oldcount = m->ecount;
    if (oldcount <= m->len) return;
    TyMapAux *a = m->aux;
    long long w = 0;
    for (long long r = 0; r < oldcount; r++) {
        if (!m->live[r]) continue;
        if (w != r) {
            memmove((char *)m->keys + (size_t)w * (size_t)ksz,
                    (char *)m->keys + (size_t)r * (size_t)ksz,
                    (size_t)ksz);
            memmove((char *)m->vals + (size_t)w * (size_t)vsz,
                    (char *)m->vals + (size_t)r * (size_t)vsz,
                    (size_t)vsz);
            if (a && a->hhash) {
                a->hhash[w] = a->hhash[r];
                a->hnext[w] = a->hnext[r];
            }
        }
        m->live[w] = 1;
        w++;
    }
    for (long long r = w; r < oldcount; r++) m->live[r] = 0;
    m->ecount = w;
    if (m->idx) ty_ll_map_irehash(m, m->len);
    if (a && a->sidx) ty_ll_map_srehash(m, m->len);
    if (a && a->hhash && a->hbucket && a->hbcap > 0) {
        memset(a->hbucket, 0, (size_t)a->hbcap * sizeof(long long));
        for (long long j = 0; j < m->ecount; j++) {
            long long b = a->hhash[j] & (a->hbcap - 1);
            a->hnext[j] = a->hbucket[b];
            a->hbucket[b] = j + 1;
        }
    }
}

static inline __attribute__((always_inline)) long long ty_ll_map_sfind(TyMapData *m, const char *k) {
    if (!m || m->len <= 0) return -1;
    TyMapAux *a = m->aux;
    if (!a || !a->sidx || a->sicap < m->len * 2) {
        const char **ok = (const char **)m->keys;
        long long ec = m->ecount;
        if (m->len == ec) {
            for (long long i = 0; i < ec; i++)
                if (ty_ll_str_eq_i(ok[i], k)) return i;
            return -1;
        }
        for (long long i = 0; i < ec; i++)
            if (m->live[i] && ty_ll_str_eq_i(ok[i], k)) return i;
        return -1;
    }
    long long mask = a->sicap - 1;
    long long h = (long long)(ty_ll_hash_s(k) & (unsigned long long)mask);
    const char **ok = (const char **)m->keys;
    for (;;) {
        long long v = a->sidx[h];
        if (v == 0) return -1;
        if (v > 0 && ty_ll_str_eq_i(ok[v - 1], k)) return v - 1;
        h = (h + 1) & mask;
    }
}

static inline __attribute__((always_inline)) void ty_ll_map_sput_idx(TyMapData *m, long long i) {
    TyMapAux *a = m->aux;
    long long mask = a->sicap - 1;
    const char *k = ((const char **)m->keys)[i];
    long long h = (long long)(ty_ll_hash_s(k) & (unsigned long long)mask);
    long long tomb = -1;
    for (;;) {
        long long v = a->sidx[h];
        if (v == 0) break;
        if (v == -1 && tomb < 0) tomb = h;
        else if (v == i + 1) return;
        h = (h + 1) & mask;
    }
    if (tomb >= 0) {
        a->sidx[tomb] = i + 1;
        a->sitomb -= 1;
    } else {
        a->sidx[h] = i + 1;
    }
}

long long ty_ll_map_find_s(void *p, const char *k) {
    return ty_ll_map_sfind((TyMapData *)p, k);
}

static __attribute__((noinline)) void *ty_ll_map_slot_s_slow(void *mvp, const char *k,
                       long long ksz, long long vsz, const void *zero) {
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = *(TyMapData **)mvp;
    if (!m) {
        m = (TyMapData *)ty_ll_map_new(0, ksz, vsz);
        *(TyMapData **)mvp = m;
    }
    if (m->ecount >= m->cap) ty_ll_map_grow(m, ksz, vsz);
    long long i = m->ecount;
    ((const char **)m->keys)[i] = ty_ll_str_clone_or_ref(k);
    memcpy((char *)m->vals + (size_t)i * (size_t)vsz, zero, (size_t)vsz);
    m->live[i] = 1;
    m->ecount = i + 1;
    m->len = m->len + 1;
    TyMapAux *a = m->aux;
    if ((a && a->sidx) || m->ecount >= 8) {
        if (!a || !a->sidx || (m->len + a->sitomb) * 2 > a->sicap)
            ty_ll_map_srehash(m, m->len);
        else
            ty_ll_map_sput_idx(m, i);
    }
    int32_t l32 = (int32_t)m->len;
    *(int32_t *)((char *)mvp + 8) = l32;
    return (char *)m->vals + (size_t)i * (size_t)vsz;
}

void *ty_ll_map_slot_s(void *mvp, const char *k, long long ksz, long long vsz,
                       const void *zero) {
    TyMapData *m = *(TyMapData **)mvp;
    if (__builtin_expect(m != NULL, 1)) {
        long long i = ty_ll_map_sfind(m, k);
        if (__builtin_expect(i >= 0, 1))
            return (char *)m->vals + (size_t)i * (size_t)vsz;
    }
    return ty_ll_map_slot_s_slow(mvp, k, ksz, vsz, zero);
}

void ty_ll_map_del_s(void *p, long long i, long long ksz, long long vsz) {
    if (!p) return;
    if (ksz < 1) ksz = 1;
    if (vsz < 1) vsz = 1;
    TyMapData *m = (TyMapData *)p;
    if (i < 0 || i >= m->ecount || !m->live || !m->live[i]) return;
    const char *ks = ksz == 8 ? ((const char **)m->keys)[i] : NULL;
    TyMapAux *a = m->aux;
    if (a && a->sidx && a->sicap > 0) {
        long long mask = a->sicap - 1;
        long long h = (long long)(ty_ll_hash_s(ks) & (unsigned long long)mask);
        for (;;) {
            long long v = a->sidx[h];
            if (v == 0) break;
            if (v == i + 1) {
                a->sidx[h] = -1;
                a->sitomb += 1;
                break;
            }
            h = (h + 1) & mask;
        }
    }
    m->live[i] = 0;
    m->len = m->len - 1;
    if (a && a->sidx && a->sitomb > 16 && a->sitomb * 2 > a->sicap)
        ty_ll_map_srehash(m, m->len);
    if (ksz == 8) ty_ll_str_release((void *)ks);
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
    if (i < 0 || i >= m->ecount || !m->live || !m->live[i]) return;
    m->live[i] = 0;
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
    st_tl_flush();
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


/* Process-local in-memory filesystem (TYCHO_MEMFS=1), shared with the C
 * runtime's corelib shims and builtin file entry points. Paths resolve against
 * a virtual cwd (initial /) and are lexically normalised (. and .. and //
 * collapsed); / is the implicit root. Parents must exist like a real
 * filesystem; listings sort lexicographically. Whole-file, ranged and
 * positional writes/reads, dirs, remove, rename, copy, symlink,
 * stat/lstat/mtime/size/same_file, sync, lock, chmod bits and deterministic
 * temp entries under the virtual TMPDIR are covered. No real path is touched;
 * nothing persists across processes. Initial mtimes are 0 for determinism and
 * can be changed with set_mtime. Default off. */
typedef struct TyMemfsEnt {
    char *path;
    unsigned char *data;
    tycho_int len;
    int kind;                 /* 0 file, 1 dir, 2 symlink */
    char *target;             /* symlink target text */
    tycho_int mtime;
    tycho_int mode;           /* permission bits set by chmod (metadata only) */
    tycho_int inode;
    struct TyMemfsEnt *next;
} TyMemfsEnt;
enum { TY_MF_FILE = 0, TY_MF_DIR = 1, TY_MF_SYMLINK = 2 };
#define TY_MF_MISS 0
#define TY_MF_OK   1
#define TY_MF_DIR_ST 2
#define TY_MF_ERR  3
#define TY_MF_EXISTS 4
typedef struct {
    int kind;
    tycho_int size;
    tycho_int mtime;
    tycho_int mode;
    tycho_int inode;
    tycho_int device;
} TyMemfsStat;
typedef struct TyMemfsEnvEnt {
    char *name;
    char *value;              /* NULL is an explicit unset tombstone */
    struct TyMemfsEnvEnt *next;
} TyMemfsEnvEnt;
static TyMemfsEnt *ty_memfs_head = NULL;
static pthread_mutex_t ty_memfs_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t ty_memfs_once = PTHREAD_ONCE_INIT;
static int ty_memfs_on = 0;
static tycho_int ty_memfs_next_inode = 10;
static tycho_int ty_memfs_root_mtime[2] = {0, 0};
static tycho_int ty_memfs_root_mode = 0755;
static pthread_mutex_t ty_memfs_cwd_mu = PTHREAD_MUTEX_INITIALIZER;
static char ty_memfs_cwd[4096] = "/";
static tycho_int ty_memfs_temp_seq = 0;
static TyMemfsEnvEnt *ty_memfs_env_head = NULL;
static pthread_mutex_t ty_memfs_env_mu = PTHREAD_MUTEX_INITIALIZER;
static void ty_memfs_init(void) { const char *e = getenv("TYCHO_MEMFS"); ty_memfs_on = (e && *e && strcmp(e, "0") != 0); }
int tycho_memfs_enabled(void) { pthread_once(&ty_memfs_once, ty_memfs_init); return ty_memfs_on; }

static char *ty_memfs_strdup(const char *s) {
    size_t n = strlen(s) + 1;
    char *r = (char *)malloc(n);
    if (r) memcpy(r, s, n);
    return r;
}

static char *ty_memfs_norm(const char *path) {
    if (!path || !*path) return NULL;
    char *joined = NULL;
    const char *src = path;
    if (path[0] != '/') {
        char cwd[sizeof ty_memfs_cwd];
        pthread_mutex_lock(&ty_memfs_cwd_mu);
        memcpy(cwd, ty_memfs_cwd, sizeof cwd);
        pthread_mutex_unlock(&ty_memfs_cwd_mu);
        size_t cl = strlen(cwd), pl = strlen(path);
        joined = (char *)malloc(cl + pl + 2);
        if (!joined) return NULL;
        memcpy(joined, cwd, cl);
        joined[cl] = '/';
        memcpy(joined + cl + 1, path, pl + 1);
        src = joined;
    }
    int rooted = src[0] == '/';
    size_t n = strlen(src);
    char *buf = (char *)malloc(n + 1);
    char **comps = (char **)malloc((n / 2 + 2) * sizeof(char *));
    if (!buf || !comps) { free(buf); free(comps); free(joined); return NULL; }
    memcpy(buf, src, n + 1);
    size_t nc = 0;
    char *p = buf;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *seg = p;
        while (*p && *p != '/') p++;
        if (*p) *p++ = '\0';
        if (strcmp(seg, ".") == 0) continue;
        if (strcmp(seg, "..") == 0) {
            if (nc > 0 && strcmp(comps[nc - 1], "..") != 0) { nc--; continue; }
            if (rooted) continue;
        }
        comps[nc++] = seg;
    }
    char *out = (char *)malloc(n + 3);
    if (!out) { free(buf); free(comps); free(joined); return NULL; }
    size_t o = 0;
    if (rooted) out[o++] = '/';
    for (size_t i = 0; i < nc; i++) {
        size_t cl = strlen(comps[i]);
        if (o > 0 && out[o - 1] != '/') out[o++] = '/';
        memcpy(out + o, comps[i], cl);
        o += cl;
    }
    if (o == 0) out[o++] = '.';
    out[o] = '\0';
    free(buf);
    free(comps);
    free(joined);
    return out;
}

static int ty_memfs_is_root(const char *key) {
    return strcmp(key, ".") == 0 || strcmp(key, "/") == 0;
}

static char *ty_memfs_parent(const char *key) {
    if (ty_memfs_is_root(key)) return NULL;
    const char *slash = strrchr(key, '/');
    if (!slash) return ty_memfs_strdup(".");
    if (slash == key) return ty_memfs_strdup("/");
    size_t n = (size_t)(slash - key);
    char *r = (char *)malloc(n + 1);
    if (!r) return NULL;
    memcpy(r, key, n);
    r[n] = '\0';
    return r;
}

static int ty_memfs_is_prefix(const char *key, const char *path) {
    size_t kl = strlen(key);
    return strlen(path) > kl && strncmp(path, key, kl) == 0 && path[kl] == '/';
}

static TyMemfsEnt *ty_memfs_find_locked(const char *key) {
    for (TyMemfsEnt *e = ty_memfs_head; e; e = e->next)
        if (strcmp(e->path, key) == 0) return e;
    return NULL;
}

static void ty_memfs_free_ent(TyMemfsEnt *e) {
    free(e->path);
    free(e->data);
    free(e->target);
    free(e);
}

static void ty_memfs_unlink_locked(TyMemfsEnt *target) {
    TyMemfsEnt **pp = &ty_memfs_head;
    while (*pp && *pp != target) pp = &(*pp)->next;
    if (*pp) { *pp = target->next; ty_memfs_free_ent(target); }
}

static char *ty_memfs_join_target(const char *linkkey, const char *target) {
    const char *t = target ? target : "";
    if (t[0] == '/') return ty_memfs_norm(t);
    char *par = ty_memfs_parent(linkkey);
    if (!par) par = ty_memfs_strdup(".");
    if (!par) return NULL;
    size_t pl = strlen(par), tl = strlen(t);
    char *tmp = (char *)malloc(pl + tl + 2);
    if (!tmp) { free(par); return NULL; }
    if (strcmp(par, ".") == 0) memcpy(tmp, t, tl + 1);
    else if (strcmp(par, "/") == 0) { tmp[0] = '/'; memcpy(tmp + 1, t, tl + 1); }
    else { memcpy(tmp, par, pl); tmp[pl] = '/'; memcpy(tmp + pl + 1, t, tl + 1); }
    free(par);
    char *r = ty_memfs_norm(tmp);
    free(tmp);
    return r;
}

static int ty_memfs_stat_locked(const char *key, int follow, TyMemfsStat *st, TyMemfsEnt **out) {
    if (out) *out = NULL;
    if (ty_memfs_is_root(key)) {
        st->kind = TY_MF_DIR;
        st->size = 0;
        st->mtime = ty_memfs_root_mtime[key[0] == '/' ? 1 : 0];
        st->mode = ty_memfs_root_mode;
        st->inode = key[0] == '/' ? 2 : 1;
        st->device = 1;
        return TY_MF_OK;
    }
    char *owned = NULL;
    const char *cur = key;
    TyMemfsEnt *e = NULL;
    int hops = 0;
    for (;;) {
        e = ty_memfs_find_locked(cur);
        if (!e) { free(owned); return TY_MF_MISS; }
        if (follow && e->kind == TY_MF_SYMLINK) {
            if (++hops > 40) { free(owned); return TY_MF_ERR; }
            char *nxt = ty_memfs_join_target(cur, e->target);
            if (!nxt) { free(owned); return TY_MF_ERR; }
            free(owned);
            owned = nxt;
            cur = owned;
            continue;
        }
        break;
    }
    st->kind = e->kind;
    st->mtime = e->mtime;
    st->mode = e->mode;
    st->inode = e->inode;
    st->device = 1;
    if (e->kind == TY_MF_FILE) st->size = e->len;
    else if (e->kind == TY_MF_SYMLINK) st->size = e->target ? (tycho_int)strlen(e->target) : 0;
    else st->size = 0;
    if (out) *out = e;
    free(owned);
    return TY_MF_OK;
}

static int ty_memfs_parent_dir_locked(const char *key) {
    if (ty_memfs_is_root(key)) return 1;
    char *par = ty_memfs_parent(key);
    if (!par) return 0;
    TyMemfsStat st;
    int ok = 0;
    if (ty_memfs_stat_locked(par, 1, &st, NULL) == TY_MF_OK && st.kind == TY_MF_DIR) ok = 1;
    free(par);
    return ok;
}

static TyMemfsEnt *ty_memfs_new_ent_locked(const char *key, int kind) {
    TyMemfsEnt *e = (TyMemfsEnt *)malloc(sizeof *e);
    if (!e) return NULL;
    e->path = ty_memfs_strdup(key);
    e->data = NULL;
    e->target = NULL;
    if (!e->path) { free(e); return NULL; }
    e->len = 0;
    e->kind = kind;
    e->mtime = 0;
    e->mode = kind == TY_MF_DIR ? 0755 : (kind == TY_MF_SYMLINK ? 0777 : 0644);
    e->inode = ty_memfs_next_inode++;
    e->next = ty_memfs_head;
    ty_memfs_head = e;
    return e;
}

static int ty_memfs_set_data_locked(TyMemfsEnt *e, const unsigned char *data, tycho_int len) {
    if (len < 0 || (len > 0 && !data)) return 0;
    unsigned char *copy = (unsigned char *)malloc(len > 0 ? (size_t)len : 1);
    if (!copy) return 0;
    if (len > 0) memcpy(copy, data, (size_t)len);
    free(e->data);
    e->data = copy;
    e->len = len;
    return 1;
}

int tycho_memfs_get(const char *path, unsigned char **out, tycho_int *len) {
    *out = NULL; *len = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return 0;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 1, &st, &e);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r == TY_MF_MISS ? 0 : -1; }
    if (st.kind != TY_MF_FILE) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return -1; }
    unsigned char *copy = (unsigned char *)malloc(e->len > 0 ? (size_t)e->len : 1);
    if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return -1; }
    if (e->len > 0) memcpy(copy, e->data, (size_t)e->len);
    *out = copy; *len = e->len;
    pthread_mutex_unlock(&ty_memfs_mu);
    free(key);
    return 1;
}

int tycho_memfs_write_file(const char *path, const unsigned char *data, tycho_int len);
int tycho_memfs_put(const char *path, const unsigned char *data, tycho_int len) {
    return tycho_memfs_write_file(path, data, len) == TY_MF_OK ? 1 : 0;
}

int tycho_memfs_read_file(const char *path, unsigned char **out, tycho_int *outlen) {
    *out = NULL; *outlen = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 1, &st, &e);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r; }
    if (st.kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    if (st.kind != TY_MF_FILE) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    unsigned char *copy = (unsigned char *)malloc(e->len > 0 ? (size_t)e->len : 1);
    if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (e->len > 0) memcpy(copy, e->data, (size_t)e->len);
    *out = copy; *outlen = e->len;
    pthread_mutex_unlock(&ty_memfs_mu);
    free(key);
    return TY_MF_OK;
}

int tycho_memfs_write_file(const char *path, const unsigned char *data, tycho_int len) {
    if (len < 0 || (len > 0 && !data)) return TY_MF_ERR;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (e) {
        if (e->kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
        if (e->kind == TY_MF_SYMLINK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        int ok = ty_memfs_set_data_locked(e, data, len);
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return ok ? TY_MF_OK : TY_MF_ERR;
    }
    if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    TyMemfsEnt *ne = ty_memfs_new_ent_locked(key, TY_MF_FILE);
    if (!ne) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (!ty_memfs_set_data_locked(ne, data, len)) {
        ty_memfs_unlink_locked(ne);
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return TY_MF_ERR;
    }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_append(const char *path, const unsigned char *data, tycho_int len) {
    if (len < 0 || (len > 0 && !data)) return TY_MF_ERR;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (e) {
        if (e->kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
        if (e->kind == TY_MF_SYMLINK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        if (len == 0) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_OK; }
        if (e->len > INT64_MAX - len) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        tycho_int nl = e->len + len;
        unsigned char *copy = (unsigned char *)malloc((size_t)nl);
        if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        if (e->len > 0) memcpy(copy, e->data, (size_t)e->len);
        memcpy(copy + e->len, data, (size_t)len);
        free(e->data); e->data = copy; e->len = nl;
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return TY_MF_OK;
    }
    if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    TyMemfsEnt *ne = ty_memfs_new_ent_locked(key, TY_MF_FILE);
    if (!ne) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (!ty_memfs_set_data_locked(ne, data, len)) {
        ty_memfs_unlink_locked(ne);
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return TY_MF_ERR;
    }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_write_at(const char *path, tycho_int off, const unsigned char *data, tycho_int len) {
    if (off < 0 || len < 0 || (len > 0 && !data)) return TY_MF_ERR;
    if (off > INT64_MAX - len) return TY_MF_ERR;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (!e) {
        if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
        e = ty_memfs_new_ent_locked(key, TY_MF_FILE);
        if (!e) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        e->data = (unsigned char *)malloc(1);
        if (!e->data) { ty_memfs_unlink_locked(e); pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
        e->len = 0;
    } else if (e->kind == TY_MF_DIR) {
        pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST;
    } else if (e->kind == TY_MF_SYMLINK) {
        pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR;
    }
    if (len == 0) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_OK; }
    tycho_int need = off + len;
    tycho_int nl = e->len > need ? e->len : need;
    unsigned char *copy = (unsigned char *)malloc(nl > 0 ? (size_t)nl : 1);
    if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (nl > 0) memset(copy, 0, (size_t)nl);
    if (e->len > 0) memcpy(copy, e->data, (size_t)e->len);
    if (len > 0) memcpy(copy + off, data, (size_t)len);
    free(e->data); e->data = copy; e->len = nl;
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_read_at(const char *path, tycho_int off, tycho_int n,
                        unsigned char **out, tycho_int *outlen) {
    *out = NULL; *outlen = 0;
    if (off < 0 || n < 0) return TY_MF_ERR;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 1, &st, &e);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r; }
    if (st.kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    if (st.kind != TY_MF_FILE) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (off >= e->len || n == 0) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_OK; }
    tycho_int avail = e->len - off;
    tycho_int want = n < avail ? n : avail;
    unsigned char *copy = (unsigned char *)malloc((size_t)want);
    if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    memcpy(copy, e->data + off, (size_t)want);
    *out = copy; *outlen = want;
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_stat_kind(const char *path) {
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    if (r != TY_MF_OK) return r;
    return st.kind == TY_MF_DIR ? TY_MF_DIR_ST : TY_MF_OK;
}

int tycho_memfs_dir_probe(const char *path) { return tycho_memfs_stat_kind(path); }

int tycho_memfs_stat_mtime(const char *path, tycho_int *mtime) {
    *mtime = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    if (r == TY_MF_OK) *mtime = st.mtime;
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return r;
}

int tycho_memfs_set_mtime(const char *path, tycho_int mtime) {
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) {
        ty_memfs_root_mtime[key[0] == '/' ? 1 : 0] = mtime;
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return TY_MF_OK;
    }
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 1, &st, &e);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r; }
    if (e) e->mtime = mtime;
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_stat_size(const char *path, tycho_int *size) {
    *size = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    if (r == TY_MF_OK) {
        if (st.kind == TY_MF_DIR) r = TY_MF_DIR_ST;
        else if (st.kind != TY_MF_FILE) r = TY_MF_ERR;
        else *size = st.size;
    }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return r;
}

int tycho_memfs_stat_info(const char *path, tycho_int follow,
                          tycho_int *kind, tycho_int *size, tycho_int *mtime,
                          tycho_int *inode, tycho_int *device) {
    *kind = 0; *size = 0; *mtime = 0; *inode = 0; *device = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, follow != 0, &st, NULL);
    if (r == TY_MF_OK) {
        *kind = st.kind;
        *size = st.size;
        *mtime = st.mtime;
        *inode = st.inode;
        *device = st.device;
    }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return r;
}

int tycho_memfs_same_file(const char *a, const char *b, tycho_int *same) {
    *same = 0;
    char *ka = ty_memfs_norm(a), *kb = ty_memfs_norm(b);
    if (!ka || !kb) { free(ka); free(kb); return TY_MF_MISS; }
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat sa, sb;
    int ra = ty_memfs_stat_locked(ka, 1, &sa, NULL);
    int rb = TY_MF_OK;
    if (ra == TY_MF_OK) rb = ty_memfs_stat_locked(kb, 1, &sb, NULL);
    if (ra == TY_MF_OK && rb == TY_MF_OK)
        *same = (sa.device == sb.device && sa.inode == sb.inode) ? 1 : 0;
    pthread_mutex_unlock(&ty_memfs_mu);
    free(ka); free(kb);
    return ra != TY_MF_OK ? ra : rb;
}

int tycho_memfs_make_dir(const char *path) {
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (e) {
        int st = e->kind == TY_MF_DIR ? TY_MF_DIR_ST : TY_MF_EXISTS;
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return st;
    }
    if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    TyMemfsEnt *ne = ty_memfs_new_ent_locked(key, TY_MF_DIR);
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return ne ? TY_MF_OK : TY_MF_ERR;
}

static int ty_memfs_has_descendant_locked(const char *key) {
    if (ty_memfs_is_root(key)) return 1;
    for (TyMemfsEnt *e = ty_memfs_head; e; e = e->next)
        if (ty_memfs_is_prefix(key, e->path)) return 1;
    return 0;
}

int tycho_memfs_remove(const char *path) {
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (!e) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    if (e->kind == TY_MF_DIR && ty_memfs_has_descendant_locked(key)) {
        pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR;
    }
    ty_memfs_unlink_locked(e);
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_rename(const char *src, const char *dst) {
    char *ks = ty_memfs_norm(src), *kd = ty_memfs_norm(dst);
    if (!ks || !kd) { free(ks); free(kd); return TY_MF_MISS; }
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(ks) || ty_memfs_is_root(kd)) {
        pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR;
    }
    if (strcmp(ks, kd) == 0) {
        TyMemfsEnt *same = ty_memfs_find_locked(ks);
        int st = same ? TY_MF_OK : TY_MF_MISS;
        pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return st;
    }
    TyMemfsEnt *se = ty_memfs_find_locked(ks);
    if (!se) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_MISS; }
    if (se->kind == TY_MF_DIR && ty_memfs_is_prefix(ks, kd)) {
        pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR;
    }
    if (!ty_memfs_parent_dir_locked(kd)) {
        pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_MISS;
    }
    TyMemfsEnt *de = ty_memfs_find_locked(kd);
    if (de) {
        if (se->kind == TY_MF_DIR) {
            if (de->kind == TY_MF_DIR) {
                if (ty_memfs_has_descendant_locked(kd)) {
                    pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR;
                }
                ty_memfs_unlink_locked(de);
            } else {
                pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR;
            }
        } else {
            if (de->kind == TY_MF_DIR) {
                pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_DIR_ST;
            }
            ty_memfs_unlink_locked(de);
        }
    }
    size_t sl = strlen(ks);
    if (se->kind == TY_MF_DIR) {
        for (TyMemfsEnt *e = ty_memfs_head; e; e = e->next) {
            if (e == se || !ty_memfs_is_prefix(ks, e->path)) continue;
            const char *suffix = e->path + sl;
            size_t nl = strlen(kd) + strlen(suffix) + 1;
            char *np = (char *)malloc(nl);
            if (!np) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR; }
            snprintf(np, nl, "%s%s", kd, suffix);
            free(e->path);
            e->path = np;
        }
    }
    char *np = ty_memfs_strdup(kd);
    if (!np) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR; }
    free(se->path);
    se->path = np;
    pthread_mutex_unlock(&ty_memfs_mu);
    free(ks); free(kd);
    return TY_MF_OK;
}

int tycho_memfs_copy_file(const char *src, const char *dst) {
    char *ks = ty_memfs_norm(src), *kd = ty_memfs_norm(dst);
    if (!ks || !kd) { free(ks); free(kd); return TY_MF_MISS; }
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st; TyMemfsEnt *se = NULL;
    int r = ty_memfs_stat_locked(ks, 1, &st, &se);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return r; }
    if (st.kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_DIR_ST; }
    if (st.kind != TY_MF_FILE) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR; }
    if (ty_memfs_is_root(kd)) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_DIR_ST; }
    TyMemfsEnt *de = ty_memfs_find_locked(kd);
    int created = 0;
    if (de == se) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_OK; }
    if (de) {
        if (de->kind == TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_DIR_ST; }
        if (de->kind == TY_MF_SYMLINK) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR; }
    } else {
        if (!ty_memfs_parent_dir_locked(kd)) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_MISS; }
        de = ty_memfs_new_ent_locked(kd, TY_MF_FILE);
        if (!de) { pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR; }
        created = 1;
    }
    if (!ty_memfs_set_data_locked(de, se->data, se->len)) {
        if (created) ty_memfs_unlink_locked(de);
        pthread_mutex_unlock(&ty_memfs_mu); free(ks); free(kd); return TY_MF_ERR;
    }
    pthread_mutex_unlock(&ty_memfs_mu);
    free(ks); free(kd);
    return TY_MF_OK;
}

int tycho_memfs_symlink(const char *target, const char *linkp) {
    if (!target || !*target) return TY_MF_ERR;
    char *key = ty_memfs_norm(linkp);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key) || ty_memfs_find_locked(key)) {
        pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR;
    }
    if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    TyMemfsEnt *e = ty_memfs_new_ent_locked(key, TY_MF_SYMLINK);
    if (!e) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    e->target = ty_memfs_strdup(target);
    if (!e->target) { ty_memfs_unlink_locked(e); pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_read_link(const char *path, unsigned char **out, tycho_int *outlen) {
    *out = NULL; *outlen = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 0, &st, &e);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r; }
    if (st.kind != TY_MF_SYMLINK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    tycho_int n = e->target ? (tycho_int)strlen(e->target) : 0;
    unsigned char *copy = (unsigned char *)malloc(n > 0 ? (size_t)n : 1);
    if (!copy) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (n > 0) memcpy(copy, e->target, (size_t)n);
    *out = copy; *outlen = n;
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_sync(const char *path) {
    int k = tycho_memfs_stat_kind(path);
    if (k == TY_MF_MISS) return TY_MF_MISS;
    if (k == TY_MF_ERR) return TY_MF_ERR;
    return TY_MF_OK;
}

int tycho_memfs_lock(const char *path) {
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_DIR_ST; }
    TyMemfsEnt *e = ty_memfs_find_locked(key);
    if (e) {
        int st = e->kind == TY_MF_DIR ? TY_MF_DIR_ST : TY_MF_OK;
        pthread_mutex_unlock(&ty_memfs_mu); free(key);
        return st;
    }
    if (!ty_memfs_parent_dir_locked(key)) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_MISS; }
    TyMemfsEnt *ne = ty_memfs_new_ent_locked(key, TY_MF_FILE);
    if (!ne) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR; }
    if (!ty_memfs_set_data_locked(ne, NULL, 0)) {
        ty_memfs_unlink_locked(ne);
        pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_ERR;
    }
    pthread_mutex_unlock(&ty_memfs_mu); free(key);
    return TY_MF_OK;
}

int tycho_memfs_chmod(const char *path, tycho_int mode) {
    char *key = ty_memfs_norm(path);
    if (!key) return 1;
    tycho_int bits = mode & 07777;
    pthread_mutex_lock(&ty_memfs_mu);
    if (ty_memfs_is_root(key)) {
        ty_memfs_root_mode = bits;
        pthread_mutex_unlock(&ty_memfs_mu);
        free(key);
        return 0;
    }
    TyMemfsStat st; TyMemfsEnt *e = NULL;
    int r = ty_memfs_stat_locked(key, 1, &st, &e);
    int rc;
    if (r == TY_MF_OK && e) { e->mode = bits; rc = 0; }
    else if (r == TY_MF_MISS) rc = 1;
    else rc = 4;
    pthread_mutex_unlock(&ty_memfs_mu);
    free(key);
    return rc;
}

int tycho_memfs_getcwd(char *out, tycho_int outsz) {
    if (!out || outsz <= 0) return 0;
    pthread_mutex_lock(&ty_memfs_cwd_mu);
    size_t n = strlen(ty_memfs_cwd);
    int ok = n < (size_t)outsz;
    if (ok) memcpy(out, ty_memfs_cwd, n + 1);
    pthread_mutex_unlock(&ty_memfs_cwd_mu);
    return ok;
}

int tycho_memfs_chdir(const char *path) {
    char *key = ty_memfs_norm(path);
    if (!key) return 1;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    pthread_mutex_unlock(&ty_memfs_mu);
    int rc;
    if (r == TY_MF_MISS) rc = 1;
    else if (r != TY_MF_OK) rc = 4;
    else if (st.kind != TY_MF_DIR) rc = 3;
    else {
        pthread_mutex_lock(&ty_memfs_cwd_mu);
        if (strlen(key) >= sizeof ty_memfs_cwd) rc = 4;
        else { memcpy(ty_memfs_cwd, key, strlen(key) + 1); rc = 0; }
        pthread_mutex_unlock(&ty_memfs_cwd_mu);
    }
    free(key);
    return rc;
}

static int ty_memfs_ensure_dir_locked(const char *key) {
    if (ty_memfs_is_root(key)) return 1;
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    if (r == TY_MF_OK) return st.kind == TY_MF_DIR;
    if (r != TY_MF_MISS) return 0;
    char *par = ty_memfs_parent(key);
    if (!par) return 0;
    int ok = ty_memfs_ensure_dir_locked(par);
    free(par);
    if (!ok) return 0;
    TyMemfsEnt *ne = ty_memfs_new_ent_locked(key, TY_MF_DIR);
    if (!ne) return 0;
    ne->mode = 0755;
    return 1;
}

int tycho_memfs_env_get(const char *name, char *out, tycho_int outsz);

int tycho_memfs_make_temp(const char *prefix, tycho_int is_dir, char *out, tycho_int outsz) {
    if (!out || outsz <= 0) return 0;
    char envbuf[4096];
    const char *envbase = NULL;
    int er = tycho_memfs_env_get("TMPDIR", envbuf, (tycho_int)sizeof envbuf);
    if (er == 1) envbase = envbuf;
    else if (er == 0) envbase = "/tmp";
    else if (er == -2) return 0;
    else envbase = getenv("TMPDIR");
    if (!envbase || !*envbase) envbase = "/tmp";
    char *base = ty_memfs_norm(envbase);
    if (!base) return 0;
    const char *pfx = (prefix && *prefix) ? prefix : "tmp"; if (strchr(pfx, '/') || strchr(pfx, '\\')) { free(base); return 0; }
    size_t bl = strlen(base), pl = strlen(pfx);
    size_t cap = bl + pl + 32;
    char *cand = (char *)malloc(cap);
    if (!cand) { free(base); return 0; }
    pthread_mutex_lock(&ty_memfs_mu);
    int ok = ty_memfs_ensure_dir_locked(base);
    if (ok) {
        ok = 0;
        for (int i = 0; i < 1000000; i++) {
            ty_memfs_temp_seq++;
            char suffix[32];
            snprintf(suffix, sizeof suffix, "%06" TY_PRId, ty_memfs_temp_seq);
            if (strcmp(base, "/") == 0)
                snprintf(cand, cap, "/%s%s", pfx, suffix);
            else
                snprintf(cand, cap, "%s/%s%s", base, pfx, suffix);
            if (ty_memfs_find_locked(cand)) continue;
            if (strlen(cand) >= (size_t)outsz) break;
            TyMemfsEnt *ne = ty_memfs_new_ent_locked(cand, is_dir ? TY_MF_DIR : TY_MF_FILE);
            if (!ne) break;
            ne->mode = is_dir ? 0700 : 0600;
            memcpy(out, cand, strlen(cand) + 1);
            ok = 1;
            break;
        }
    }
    pthread_mutex_unlock(&ty_memfs_mu);
    free(cand);
    free(base);
    return ok;
}

int tycho_memfs_env_get(const char *name, char *out, tycho_int outsz) {
    if (!name) return -1;
    if (!out || outsz <= 0) return -2;
    pthread_mutex_lock(&ty_memfs_env_mu);
    TyMemfsEnvEnt *e = ty_memfs_env_head;
    while (e && strcmp(e->name, name) != 0) e = e->next;
    int rc = -1;
    if (e) {
        if (!e->value) rc = 0;
        else if (strlen(e->value) >= (size_t)outsz) rc = -2;
        else { memcpy(out, e->value, strlen(e->value) + 1); rc = 1; }
    }
    pthread_mutex_unlock(&ty_memfs_env_mu);
    return rc;
}

int tycho_memfs_env_set(const char *name, const char *value) {
    if (!name || !*name || !value) return -1;
    char *copy = ty_memfs_strdup(value);
    if (!copy) return -1;
    pthread_mutex_lock(&ty_memfs_env_mu);
    TyMemfsEnvEnt *e = ty_memfs_env_head;
    while (e && strcmp(e->name, name) != 0) e = e->next;
    if (e) {
        free(e->value);
        e->value = copy;
        pthread_mutex_unlock(&ty_memfs_env_mu);
        return 0;
    }
    e = (TyMemfsEnvEnt *)malloc(sizeof *e);
    if (!e) { pthread_mutex_unlock(&ty_memfs_env_mu); free(copy); return -1; }
    e->name = ty_memfs_strdup(name);
    if (!e->name) {
        pthread_mutex_unlock(&ty_memfs_env_mu);
        free(copy); free(e);
        return -1;
    }
    e->value = copy;
    e->next = ty_memfs_env_head;
    ty_memfs_env_head = e;
    pthread_mutex_unlock(&ty_memfs_env_mu);
    return 0;
}

int tycho_memfs_env_unset(const char *name) {
    if (!name || !*name) return -1;
    pthread_mutex_lock(&ty_memfs_env_mu);
    TyMemfsEnvEnt *e = ty_memfs_env_head;
    while (e && strcmp(e->name, name) != 0) e = e->next;
    if (e) {
        free(e->value);
        e->value = NULL;
        pthread_mutex_unlock(&ty_memfs_env_mu);
        return 0;
    }
    e = (TyMemfsEnvEnt *)malloc(sizeof *e);
    if (!e) { pthread_mutex_unlock(&ty_memfs_env_mu); return -1; }
    e->name = ty_memfs_strdup(name);
    if (!e->name) {
        pthread_mutex_unlock(&ty_memfs_env_mu);
        free(e);
        return -1;
    }
    e->value = NULL;
    e->next = ty_memfs_env_head;
    ty_memfs_env_head = e;
    pthread_mutex_unlock(&ty_memfs_env_mu);
    return 0;
}

static int ty_memfs_cmp_str(const void *a, const void *b) {
    return strcmp(*(const char * const *)a, *(const char * const *)b);
}

static int ty_memfs_direct_child(const char *key, const char *path, const char **base) {
    if (strcmp(key, ".") == 0) {
        if (path[0] == '/' || strchr(path, '/')) return 0;
        *base = path;
        return 1;
    }
    if (strcmp(key, "/") == 0) {
        if (path[0] != '/') return 0;
        const char *r = path + 1;
        if (!*r || strchr(r, '/')) return 0;
        *base = r;
        return 1;
    }
    size_t kl = strlen(key);
    if (strncmp(path, key, kl) != 0 || path[kl] != '/') return 0;
    const char *r = path + kl + 1;
    if (!*r || strchr(r, '/')) return 0;
    *base = r;
    return 1;
}

int tycho_memfs_list(const char *path, char ***names, tycho_int *count) {
    *names = NULL; *count = 0;
    char *key = ty_memfs_norm(path);
    if (!key) return TY_MF_MISS;
    pthread_mutex_lock(&ty_memfs_mu);
    TyMemfsStat st;
    int r = ty_memfs_stat_locked(key, 1, &st, NULL);
    if (r != TY_MF_OK) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return r; }
    if (st.kind != TY_MF_DIR) { pthread_mutex_unlock(&ty_memfs_mu); free(key); return TY_MF_OK; }
    char **arr = NULL;
    tycho_int n = 0, cap = 0;
    for (TyMemfsEnt *e = ty_memfs_head; e; e = e->next) {
        const char *base = NULL;
        if (!ty_memfs_direct_child(key, e->path, &base)) continue;
        if (n == cap) {
            tycho_int nc = cap ? cap * 2 : 8;
            char **na = (char **)realloc(arr, (size_t)nc * sizeof(char *));
            if (!na) {
                for (tycho_int i = 0; i < n; i++) free(arr[i]);
                free(arr);
                pthread_mutex_unlock(&ty_memfs_mu); free(key);
                return TY_MF_ERR;
            }
            arr = na; cap = nc;
        }
        arr[n] = ty_memfs_strdup(base);
        if (!arr[n]) {
            for (tycho_int i = 0; i < n; i++) free(arr[i]);
            free(arr);
            pthread_mutex_unlock(&ty_memfs_mu); free(key);
            return TY_MF_ERR;
        }
        n++;
    }
    pthread_mutex_unlock(&ty_memfs_mu);
    free(key);
    if (n > 1) qsort(arr, (size_t)n, sizeof(char *), ty_memfs_cmp_str);
    *names = arr;
    *count = n;
    return TY_MF_DIR_ST;
}
