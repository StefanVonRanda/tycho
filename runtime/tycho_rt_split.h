/* Split-TU runtime header for `tychoc --cache <dir>`.
 * Keeps runtime/tycho_rt.c untouched (single-TU builds stay byte-identical):
 *   - TYCHO_SPLIT_SUPPORT: included after tycho_rt.c in support.c; exports thin
 *     non-static wrappers for the few static helpers package units call.
 *   - Default (included by hdr.h in pkg_*.c / gen.c): declares runtime types,
 *     inline accessors, and extern prototypes against support.o. */
#ifdef TYCHO_SPLIT_SUPPORT

void _tyx_budget_enter(TychoBudget *b, const char *fn, const char *file, int line,
                       long long ms, long long ma, long long mc) { tycho_budget_enter(b, fn, file, line, ms, ma, mc); }
void _tyx_budget_leave(TychoBudget *b) { tycho_budget_leave(b); }
void _tyx_budget_step(void) { tycho_budget_step(); }
void _tyx_budget_copy(void) { tycho_budget_copy(); }
void _tyx_trap_at(const char *file, int line) { tycho_trap_at(file, line); }
void _tyx_trap_note(void) { tycho_trap_note(); }
tycho_int _tyx_idiv_at(tycho_int a, tycho_int b, const char *f, int l) { return tycho_idiv_at(a, b, f, l); }
tycho_int _tyx_imod_at(tycho_int a, tycho_int b, const char *f, int l) { return tycho_imod_at(a, b, f, l); }
unsigned long long _tyx_udiv_at(unsigned long long a, unsigned long long b, const char *f, int l) { return tycho_udiv_at(a, b, f, l); }
unsigned long long _tyx_umod_at(unsigned long long a, unsigned long long b, const char *f, int l) { return tycho_umod_at(a, b, f, l); }
long long _tyx_shift_count_at(uint64_t n, int is_u, const char *f, int l) { return tycho_shift_count_at(n, is_u, f, l); }
tycho_int _tyx_shl_i_at(tycho_int x, long long n, const char *f, int l) { return tycho_shl_i_at(x, n, f, l); }
tycho_int _tyx_shr_i_at(tycho_int x, long long n, const char *f, int l) { return tycho_shr_i_at(x, n, f, l); }
unsigned int _tyx_shl_u32_at(unsigned int x, long long n, const char *f, int l) { return tycho_shl_u32_at(x, n, f, l); }
unsigned int _tyx_shr_u32_at(unsigned int x, long long n, const char *f, int l) { return tycho_shr_u32_at(x, n, f, l); }
unsigned long long _tyx_shl_u64_at(unsigned long long x, long long n, const char *f, int l) { return tycho_shl_u64_at(x, n, f, l); }
unsigned long long _tyx_shr_u64_at(unsigned long long x, long long n, const char *f, int l) { return tycho_shr_u64_at(x, n, f, l); }
long long _tyx_shln_at(long long x, long long n, int w, const char *f, int l) { return tycho_shln_at(x, n, w, f, l); }
long long _tyx_shrn_at(long long x, long long n, int w, int sgn, const char *f, int l) { return tycho_shrn_at(x, n, w, sgn, f, l); }
tycho_int _tyx_f2i_at(double x, const char *f, int l) { return tycho_f2i_at(x, f, l); }
uint64_t _tyx_f2u64(double x) { return tycho_f2u64(x); }
void _tyx_cap_check(tycho_int n, size_t elem) { tycho_cap_check(n, elem); }
void _tyx_map_cap_check(tycho_int cap) { tycho_map_cap_check(cap); }
void _tyx_ew_len_at(tycho_int a, tycho_int b, const char *f, int l) { tycho_ew_len_at(a, b, f, l); }
void *_tyx_arena_alloc_zero(Arena *a, size_t n) { return arena_alloc_zero(a, n); }
int _tyx_arena_owns(Arena *a, const void *p) { return arena_owns(a, p); }
HTask *_tyx_task_new(void) { return tycho_task_new(); }
void _tyx_task_start(HTask *t, void *(*fn)(void *), void *arg) { tycho_task_start(t, fn, arg); }
void _tyx_task_join(HTask *t) { tycho_task_join(t); }
void _tyx_task_free(HTask *t) { tycho_task_free(t); }
void _tyx_task_finish(HTask *t) { tycho_task_finish(t); }
HChan *_tyx_chan_new(tycho_int cap) { return tycho_chan_new(cap); }
void _tyx_chan_close_at(HChan *ch, const char *f, int l) { tycho_chan_close_at(ch, f, l); }
void _tyx_chan_free(HChan *ch) { tycho_chan_free(ch); }
void _tyx_select_pause(int *spins) { tycho_select_pause(spins); }
long _tyx_ncpu(void) { return tycho_ncpu(); }
void _tyx_pool_flush(void) { tycho_pool_flush(); }
char *_tyx_bytes_mutable(Arena *a, char *v) { return tycho_bytes_mutable(a, v); }
void _tyx_bytes_commit(Arena *a, char **slot, tycho_int *lenp, char *orig, tycho_int orig_len) { tycho_bytes_commit(a, slot, lenp, orig, orig_len); }
void _tyx_str_oob_at(tycho_int i, tycho_int n, const char *f, int l) { tycho_str_oob_at(i, n, f, l); }
void _tyx_arr_oob_at(tycho_int i, tycho_int n, const char *f, int l) { tycho_arr_oob_at(i, n, f, l); }
void _tyx_arr_int_push_slow(Arena *a, TychoArrInt *xs, tycho_int v) { tycho_arr_int_push_slow(a, xs, v); }
uint64_t _tyx_ik_hash(tycho_int k) { return tycho_ik_hash(k); }
uint64_t _tyx_ik_hash_det(tycho_int k) { return tycho_ik_hash_det(k); }
uint64_t _tyx_ik_hash_map(tycho_int k) { return tycho_ik_hash_map(k); }
tycho_int _tyx_float_hashbits(double x) { return tycho_float_hashbits(x); }
uint64_t _tyx_si_hash(const char *s) { return tycho_si_hash(s); }
uint64_t _tyx_si_hash_det(const char *s) { return tycho_si_hash_det(s); }

#else

#ifndef TYCHO_RT_SPLIT_H
#define TYCHO_RT_SPLIT_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
#include <stdint.h>
#include <inttypes.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#ifndef _WIN32
#include <pthread.h>
#endif

#ifndef TYCHO_INT_T
#define TYCHO_INT_T
typedef int64_t tycho_int;
#endif
#define TY_PRId PRId64

#if defined(__GNUC__) || defined(__clang__)
#define TYCHO_UNUSED __attribute__((unused))
#else
#define TYCHO_UNUSED
#endif

typedef struct HBlock HBlock;
typedef struct FreeNode FreeNode;
struct HBlock {
    _Alignas(8) HBlock *next;
    size_t cap;
    size_t off;
    const char *owner;
    HBlock *all_prev, *all_next;
    uintptr_t thr;
};
typedef struct { HBlock *head; size_t blocksz; FreeNode **bkt; FreeNode **lbkt; const char *name; } Arena;
typedef struct TychoBudget {
    struct TychoBudget *prev;
    const char *fn;
    const char *file;
    int line;
    long long max_steps, steps;
    long long max_allocs, allocs;
    long long max_copies, copies;
} TychoBudget;
extern __thread TychoBudget *tycho_budget_top;
#ifdef _WIN32
typedef struct { void *th; Arena root; void *ret; int done; } HTask;
#else
typedef struct { pthread_t th; Arena root; void *ret; int done; } HTask;
#endif
typedef struct HCell HCell;
typedef struct HChan HChan;
typedef struct { const char *data; tycho_int len; } TychoStrView;
typedef struct { char *data; tycho_int cap; } TychoStrAppend;
typedef struct { tycho_int *data; tycho_int len; tycho_int cap; } TychoArrInt;
typedef struct { double *data; tycho_int len; tycho_int cap; } TychoArrFloat;
typedef struct { char **data; tycho_int len; tycho_int cap; } TychoArrStr;
typedef struct { char **ekeys; tycho_int *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapSI;
typedef struct { char **ekeys; double *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapSF;
typedef struct { tycho_int *ekeys; tycho_int *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapII;
typedef struct { tycho_int *ekeys; double *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapIF;

static TYCHO_UNUSED const char *const tycho_sf = 0;
static TYCHO_UNUSED const int tycho_sl = 0;

extern void _tyx_budget_enter(TychoBudget *b, const char *fn, const char *file, int line,
                               long long ms, long long ma, long long mc);
extern void _tyx_budget_leave(TychoBudget *b);
extern void _tyx_budget_step(void);
extern void _tyx_budget_copy(void);
#define tycho_budget_enter _tyx_budget_enter
#define tycho_budget_leave _tyx_budget_leave
#define tycho_budget_step _tyx_budget_step
#define tycho_budget_copy _tyx_budget_copy
extern void _tyx_trap_at(const char *file, int line);
extern void _tyx_trap_note(void);
#define tycho_trap_at _tyx_trap_at
#define tycho_trap_note _tyx_trap_note
#define TYCHO_EXIT() do { if (tycho_sf) _tyx_trap_at(tycho_sf, tycho_sl); _tyx_trap_note(); exit(1); } while (0)
#define TYCHO_EXIT_HERE() do { _tyx_trap_at(__FILE__, __LINE__); _tyx_trap_note(); exit(1); } while (0)

#define TYCHO_LIT(s) (__extension__ ({ \
    static const struct { \
        tycho_int n; \
        char b[sizeof s]; \
    } _l = { ~(tycho_int)(sizeof s - 1), s }; \
    (char *)_l.b; \
}))

static inline int tycho_str_is_view(const char *s) { return ((uintptr_t)s & 1u) != 0; }
static inline const TychoStrView *tycho_str_view_of(const char *s) { return (const TychoStrView *)((uintptr_t)s & ~(uintptr_t)1u); }
static inline const char *tycho_str_data(const char *s) { return tycho_str_is_view(s) ? tycho_str_view_of(s)->data : s; }

extern Arena arena_new(size_t blocksz);
extern Arena arena_child(Arena *parent);
extern void *arena_alloc(Arena *a, size_t n);
extern void arena_reset(Arena *a);
extern void arena_free(Arena *a);
extern void arena_recycle(Arena *a, void *p, size_t n);
extern void *_tyx_arena_alloc_zero(Arena *a, size_t n);
extern int _tyx_arena_owns(Arena *a, const void *p);
#define arena_alloc_zero _tyx_arena_alloc_zero
#define arena_owns _tyx_arena_owns

extern tycho_int _tyx_idiv_at(tycho_int a, tycho_int b, const char *f, int l);
extern tycho_int _tyx_imod_at(tycho_int a, tycho_int b, const char *f, int l);
extern unsigned long long _tyx_udiv_at(unsigned long long a, unsigned long long b, const char *f, int l);
extern unsigned long long _tyx_umod_at(unsigned long long a, unsigned long long b, const char *f, int l);
extern long long _tyx_shift_count_at(uint64_t n, int is_u, const char *f, int l);
extern tycho_int _tyx_shl_i_at(tycho_int x, long long n, const char *f, int l);
extern tycho_int _tyx_shr_i_at(tycho_int x, long long n, const char *f, int l);
extern unsigned int _tyx_shl_u32_at(unsigned int x, long long n, const char *f, int l);
extern unsigned int _tyx_shr_u32_at(unsigned int x, long long n, const char *f, int l);
extern unsigned long long _tyx_shl_u64_at(unsigned long long x, long long n, const char *f, int l);
extern unsigned long long _tyx_shr_u64_at(unsigned long long x, long long n, const char *f, int l);
extern long long _tyx_shln_at(long long x, long long n, int w, const char *f, int l);
extern long long _tyx_shrn_at(long long x, long long n, int w, int sgn, const char *f, int l);
extern tycho_int _tyx_f2i_at(double x, const char *f, int l);
extern uint64_t _tyx_f2u64(double x);
extern void _tyx_cap_check(tycho_int n, size_t elem);
extern void _tyx_map_cap_check(tycho_int cap);
extern void _tyx_ew_len_at(tycho_int a, tycho_int b, const char *f, int l);
extern HTask *_tyx_task_new(void);
extern void _tyx_task_start(HTask *t, void *(*fn)(void *), void *arg);
extern void _tyx_task_join(HTask *t);
extern void _tyx_task_free(HTask *t);
extern void _tyx_task_finish(HTask *t);
extern HChan *_tyx_chan_new(tycho_int cap);
extern void _tyx_chan_close_at(HChan *ch, const char *f, int l);
extern void _tyx_chan_free(HChan *ch);
extern void _tyx_select_pause(int *spins);
extern long _tyx_ncpu(void);
extern void _tyx_pool_flush(void);
extern char *_tyx_bytes_mutable(Arena *a, char *v);
extern void _tyx_bytes_commit(Arena *a, char **slot, tycho_int *lenp, char *orig, tycho_int orig_len);
extern void _tyx_str_oob_at(tycho_int i, tycho_int n, const char *f, int l);
extern void _tyx_arr_oob_at(tycho_int i, tycho_int n, const char *f, int l);
extern void _tyx_arr_int_push_slow(Arena *a, TychoArrInt *xs, tycho_int v);
extern uint64_t _tyx_ik_hash(tycho_int k);
extern uint64_t _tyx_ik_hash_det(tycho_int k);
extern uint64_t _tyx_ik_hash_map(tycho_int k);
extern tycho_int _tyx_float_hashbits(double x);
extern uint64_t _tyx_si_hash(const char *s);
extern uint64_t _tyx_si_hash_det(const char *s);

#define tycho_f2u64 _tyx_f2u64
#define tycho_cap_check _tyx_cap_check
#define tycho_map_cap_check _tyx_map_cap_check
#define tycho_task_new _tyx_task_new
#define tycho_task_start _tyx_task_start
#define tycho_task_join _tyx_task_join
#define tycho_task_free _tyx_task_free
#define tycho_task_finish _tyx_task_finish
#define tycho_chan_new _tyx_chan_new
#define tycho_chan_free _tyx_chan_free
#define tycho_select_pause _tyx_select_pause
#define tycho_ncpu _tyx_ncpu
#define tycho_pool_flush _tyx_pool_flush
#define tycho_bytes_mutable _tyx_bytes_mutable
#define tycho_bytes_commit _tyx_bytes_commit
#define tycho_arr_oob_at _tyx_arr_oob_at
#define tycho_ik_hash _tyx_ik_hash
#define tycho_ik_hash_det _tyx_ik_hash_det
#define tycho_ik_hash_map _tyx_ik_hash_map
#define tycho_float_hashbits _tyx_float_hashbits
#define tycho_si_hash _tyx_si_hash
#define tycho_si_hash_det _tyx_si_hash_det

extern char *tycho_str_concat(Arena *a, const char *x, const char *y);
extern char *tycho_str_concat3(Arena *a, const char *s0, const char *s1, const char *s2);
extern char *tycho_str_concat4(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3);
extern char *tycho_str_concat5(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3, const char *s4);
extern char *tycho_str_concat6(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3, const char *s4, const char *s5);
extern void tycho_str_append(Arena *a, char **s, TychoStrAppend *st, const char *e);
extern char *tycho_str_concat_char(Arena *a, const char *x, tycho_int c);
extern void tycho_str_append_char(Arena *a, char **s, TychoStrAppend *st, tycho_int c);
extern char *tycho_str_intern_copy(Arena *a, char *s);
extern char *tycho_str_intern(char *s);
extern char *tycho_str_copy(Arena *a, const char *s);
extern char *tycho_str_from_c(Arena *a, const char *s);
extern char *tycho_bytes_from_c(Arena *a, unsigned char *p, tycho_int n);
extern void tycho_print(const char *s);
extern void tycho_print_s(const char *s);
extern void tycho_eprint(const char *s);
extern tycho_int tycho_str_len(const char *s);
extern TychoStrView tycho_str_view_make(const char *s, tycho_int start, tycho_int end);
extern TychoStrView tycho_str_view_make_auto(const char *s, tycho_int start);
extern char *tycho_str_view_alloc(Arena *a, const char *s, tycho_int start, tycho_int end);
extern char *tycho_str_view_alloc_auto(Arena *a, const char *s, tycho_int start);
extern void tycho_str_view_init(TychoStrView *v, const char *s, tycho_int start, tycho_int end);
extern char *tycho_str_cstr(Arena *a, const char *s);
extern int tycho_str_eq(const char *a, const char *b);
extern int tycho_str_cmp(const char *a, const char *b);
extern tycho_int tycho_str_get_at(const char *s, tycho_int i, const char *f, int l);
extern tycho_int tycho_str_get_n_at(const char *s, tycho_int i, tycho_int n, const char *f, int l);
extern char *tycho_str_substr(Arena *a, const char *s, tycho_int start, tycho_int end);
extern tycho_int tycho_str_find(const char *s, const char *sub);
extern char *tycho_input(Arena *a);
extern char *tycho_read_all(Arena *a);
extern tycho_int tycho_clock(void);
extern tycho_int tycho_now(void);
extern tycho_int tycho_write_file(const char *path, const char *data);
extern char *tycho_getenv(Arena *a, const char *name);
extern char *tycho_read_file(Arena *a, const char *path);
extern TychoArrStr tycho_args(Arena *a);
extern TychoArrStr tycho_list_dir(Arena *a, const char *path);
extern char *tycho_chr_at(Arena *a, tycho_int n, const char *f, int l);
extern void tycho_die(const char *msg);
extern char *tycho_int_to_str(Arena *a, tycho_int n);
extern char *tycho_uint_to_str(Arena *a, unsigned long long u);
extern char *tycho_bool_to_str(Arena *a, tycho_int b);
extern char *tycho_float_to_str(Arena *a, double x);
extern char *tycho_bytes_from_intarr(Arena *a, TychoArrInt arr);
extern void tycho_pk_check(const int *w, int nw, tycho_int size);
extern int tycho_pk_is_le(void);
extern char *tycho_pack(Arena *a, const void *v, const int *w, int nw, tycho_int size);
extern void tycho_unpack(void *out, const int *w, int nw, tycho_int size, const char *b, const char *ty);
extern char *tycho_pack_arr(Arena *a, const void *data, tycho_int n, const int *w, int nw, tycho_int size);
extern void *tycho_unpack_arr(Arena *a, const char *b, const int *w, int nw, tycho_int size, const char *ty, tycho_int *out_n);
extern void tycho_str_recycle(Arena *a, const char *s);
extern void tycho_str_slot_set(Arena *a, char **slot, const char *v);
extern TychoArrStr tycho_str_split_at(Arena *a, const char *s, const char *sep, const char *f, int l);
extern int tycho_str_split_next_at(const char *s, const char *sep, tycho_int *pos, TychoStrView *v, const char *f, int l);
extern char *tycho_sha256_hex_bytes(const unsigned char *data, tycho_int len);

extern TychoArrInt tycho_arr_int_with_cap(Arena *a, tycho_int cap);
extern TychoArrInt tycho_arr_int_from_c(Arena *a, tycho_int *p, tycho_int n);
extern void tycho_arr_int_reserve(Arena *a, TychoArrInt *xs, tycho_int n);
extern void tycho_arr_int_append_bytes(Arena *a, TychoArrInt *xs, const char *s, tycho_int n);
static inline void tycho_arr_int_push(Arena *a, TychoArrInt *xs, tycho_int v) {
    if (xs->len == xs->cap) { _tyx_arr_int_push_slow(a, xs, v); return; }
    xs->data[xs->len++] = v;
}
extern tycho_int tycho_arr_int_pop_at(Arena *a, TychoArrInt *xs, const char *f, int l);
extern tycho_int tycho_arr_int_get_at(TychoArrInt xs, tycho_int i, const char *f, int l);
extern void tycho_arr_int_set_at(TychoArrInt *xs, tycho_int i, tycho_int v, const char *f, int l);
extern tycho_int *tycho_arr_int_ptr_at(TychoArrInt *xs, tycho_int i, const char *f, int l);
extern void tycho_arr_int_grow(Arena *a, tycho_int **data, tycho_int *cap, tycho_int len);
extern TychoArrInt tycho_arr_int_copy(Arena *a, TychoArrInt src);
extern int tycho_arr_int_eq(TychoArrInt x, TychoArrInt y);
extern void tycho_arr_int_recycle(Arena *a, TychoArrInt xs);
extern uint64_t tycho_arr_int_hash(TychoArrInt x);
extern uint64_t tycho_arr_int_hash_det(TychoArrInt x);
extern char *tycho_arr_int_str(Arena *a, TychoArrInt xs);

extern TychoArrFloat tycho_arr_float_with_cap(Arena *a, tycho_int cap);
extern TychoArrFloat tycho_arr_float_from_c(Arena *a, double *p, tycho_int n);
extern void tycho_arr_float_reserve(Arena *a, TychoArrFloat *xs, tycho_int n);
extern void tycho_arr_float_push(Arena *a, TychoArrFloat *xs, double v);
extern void tycho_arr_float_grow(Arena *a, double **data, tycho_int *cap, tycho_int len);
extern double tycho_arr_float_pop_at(Arena *a, TychoArrFloat *xs, const char *f, int l);
extern double tycho_arr_float_get_at(TychoArrFloat xs, tycho_int i, const char *f, int l);
extern void tycho_arr_float_set_at(TychoArrFloat *xs, tycho_int i, double v, const char *f, int l);
extern double *tycho_arr_float_ptr_at(TychoArrFloat *xs, tycho_int i, const char *f, int l);
extern TychoArrFloat tycho_arr_float_copy(Arena *a, TychoArrFloat src);
extern int tycho_arr_float_eq(TychoArrFloat x, TychoArrFloat y);
extern void tycho_arr_float_recycle(Arena *a, TychoArrFloat xs);
extern uint64_t tycho_arr_float_hash(TychoArrFloat x);
extern uint64_t tycho_arr_float_hash_det(TychoArrFloat x);
extern char *tycho_arr_float_str(Arena *a, TychoArrFloat xs);

extern TychoArrStr tycho_arr_str_with_cap(Arena *a, tycho_int cap);
extern void tycho_arr_str_reserve(Arena *a, TychoArrStr *xs, tycho_int n);
extern void tycho_arr_str_push(Arena *a, TychoArrStr *xs, const char *v);
extern void tycho_arr_str_push_move(Arena *a, TychoArrStr *xs, const char *v);
extern void tycho_arr_str_grow(Arena *a, char ***data, tycho_int *cap, tycho_int len);
extern char *tycho_arr_str_pop_at(Arena *a, TychoArrStr *xs, const char *f, int l);
extern void tycho_arr_str_pop_drop(Arena *a, TychoArrStr *xs);
extern char *tycho_arr_str_get_at(TychoArrStr xs, tycho_int i, const char *f, int l);
extern void tycho_arr_str_set_at(Arena *a, TychoArrStr *xs, tycho_int i, const char *v, const char *f, int l);
extern char **tycho_arr_str_ptr_at(TychoArrStr *xs, tycho_int i, const char *f, int l);
extern TychoArrStr tycho_arr_str_copy(Arena *a, TychoArrStr src);
extern int tycho_arr_str_eq(TychoArrStr x, TychoArrStr y);
extern void tycho_arr_str_recycle(Arena *a, TychoArrStr xs);
extern uint64_t tycho_arr_str_hash(TychoArrStr x);
extern uint64_t tycho_arr_str_hash_det(TychoArrStr x);
extern char *tycho_arr_str_str(Arena *a, TychoArrStr xs);

extern TychoMapSI tycho_map_si_with_cap(Arena *a, tycho_int cap);
extern void tycho_map_si_reserve(Arena *a, TychoMapSI *m, tycho_int cap);
extern void tycho_map_si_put(Arena *a, TychoMapSI *m, const char *k, tycho_int v);
extern tycho_int *tycho_map_si_slotptr(Arena *a, TychoMapSI *m, const char *k);
extern void tycho_map_si_del(TychoMapSI *m, const char *k);
extern TychoMapSI tycho_map_si_copy(Arena *a, TychoMapSI src);
extern TychoMapSI tycho_map_si_set(Arena *a, TychoMapSI m, const char *k, tycho_int v);
extern TychoMapSI tycho_map_si_del_pure(Arena *a, TychoMapSI m, const char *k);
extern tycho_int tycho_map_si_get(TychoMapSI m, const char *k, tycho_int dflt);
extern int tycho_map_si_has(TychoMapSI m, const char *k);
extern TychoArrStr tycho_map_si_keys(Arena *a, TychoMapSI m);
extern int tycho_map_si_eq(TychoMapSI x, TychoMapSI y);
extern void tycho_map_si_recycle(Arena *a, TychoMapSI m);
extern char *tycho_map_si_str(Arena *a, TychoMapSI m);

extern TychoMapSF tycho_map_sf_with_cap(Arena *a, tycho_int cap);
extern void tycho_map_sf_reserve(Arena *a, TychoMapSF *m, tycho_int cap);
extern void tycho_map_sf_put(Arena *a, TychoMapSF *m, const char *k, double v);
extern double *tycho_map_sf_slotptr(Arena *a, TychoMapSF *m, const char *k);
extern void tycho_map_sf_del(TychoMapSF *m, const char *k);
extern TychoMapSF tycho_map_sf_copy(Arena *a, TychoMapSF src);
extern TychoMapSF tycho_map_sf_set(Arena *a, TychoMapSF m, const char *k, double v);
extern TychoMapSF tycho_map_sf_del_pure(Arena *a, TychoMapSF m, const char *k);
extern double tycho_map_sf_get(TychoMapSF m, const char *k, double dflt);
extern int tycho_map_sf_has(TychoMapSF m, const char *k);
extern TychoArrStr tycho_map_sf_keys(Arena *a, TychoMapSF m);
extern int tycho_map_sf_eq(TychoMapSF x, TychoMapSF y);
extern void tycho_map_sf_recycle(Arena *a, TychoMapSF m);
extern char *tycho_map_sf_str(Arena *a, TychoMapSF m);

extern TychoMapII tycho_map_ii_with_cap(Arena *a, tycho_int cap);
extern void tycho_map_ii_reserve(Arena *a, TychoMapII *m, tycho_int cap);
extern void tycho_map_ii_put(Arena *a, TychoMapII *m, tycho_int k, tycho_int v);
extern tycho_int *tycho_map_ii_slotptr(Arena *a, TychoMapII *m, tycho_int k);
extern void tycho_map_ii_del(TychoMapII *m, tycho_int k);
extern TychoMapII tycho_map_ii_copy(Arena *a, TychoMapII src);
extern TychoMapII tycho_map_ii_set(Arena *a, TychoMapII m, tycho_int k, tycho_int v);
extern TychoMapII tycho_map_ii_del_pure(Arena *a, TychoMapII m, tycho_int k);
extern tycho_int tycho_map_ii_get(TychoMapII m, tycho_int k, tycho_int dflt);
extern int tycho_map_ii_has(TychoMapII m, tycho_int k);
extern TychoArrInt tycho_map_ii_keys(Arena *a, TychoMapII m);
extern int tycho_map_ii_eq(TychoMapII x, TychoMapII y);
extern void tycho_map_ii_recycle(Arena *a, TychoMapII m);
extern char *tycho_map_ii_str(Arena *a, TychoMapII m);

extern TychoMapIF tycho_map_if_with_cap(Arena *a, tycho_int cap);
extern void tycho_map_if_reserve(Arena *a, TychoMapIF *m, tycho_int cap);
extern void tycho_map_if_put(Arena *a, TychoMapIF *m, tycho_int k, double v);
extern double *tycho_map_if_slotptr(Arena *a, TychoMapIF *m, tycho_int k);
extern void tycho_map_if_del(TychoMapIF *m, tycho_int k);
extern TychoMapIF tycho_map_if_copy(Arena *a, TychoMapIF src);
extern TychoMapIF tycho_map_if_set(Arena *a, TychoMapIF m, tycho_int k, double v);
extern TychoMapIF tycho_map_if_del_pure(Arena *a, TychoMapIF m, tycho_int k);
extern double tycho_map_if_get(TychoMapIF m, tycho_int k, double dflt);
extern int tycho_map_if_has(TychoMapIF m, tycho_int k);
extern TychoArrInt tycho_map_if_keys(Arena *a, TychoMapIF m);
extern int tycho_map_if_eq(TychoMapIF x, TychoMapIF y);
extern void tycho_map_if_recycle(Arena *a, TychoMapIF m);
extern char *tycho_map_if_str(Arena *a, TychoMapIF m);

#define tycho_arr_float_get(...) tycho_arr_float_get_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_float_pop(...) tycho_arr_float_pop_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_float_ptr(...) tycho_arr_float_ptr_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_float_set(...) tycho_arr_float_set_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_int_get(...) tycho_arr_int_get_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_int_pop(...) tycho_arr_int_pop_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_int_ptr(...) tycho_arr_int_ptr_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_int_set(...) tycho_arr_int_set_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_str_get(...) tycho_arr_str_get_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_str_pop(...) tycho_arr_str_pop_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_str_ptr(...) tycho_arr_str_ptr_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_arr_str_set(...) tycho_arr_str_set_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_chan_close(...) _tyx_chan_close_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_chr(...) tycho_chr_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_ew_len(...) _tyx_ew_len_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_f2i(...) _tyx_f2i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_idiv(...) _tyx_idiv_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_imod(...) _tyx_imod_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shift_count(...) _tyx_shift_count_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_i(...) _tyx_shl_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_u32(...) _tyx_shl_u32_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_u64(...) _tyx_shl_u64_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shln(...) _tyx_shln_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_i(...) _tyx_shr_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_u32(...) _tyx_shr_u32_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_u64(...) _tyx_shr_u64_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shrn(...) _tyx_shrn_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_get(s, i) tycho_str_get_at((s), (i), __FILE__, __LINE__)
#define tycho_str_get_n(s, i, n) tycho_str_get_n_at((s), (i), (n), __FILE__, __LINE__)
#define tycho_str_oob(...) _tyx_str_oob_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_split(...) tycho_str_split_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_split_next(...) tycho_str_split_next_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_udiv(...) _tyx_udiv_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_umod(...) _tyx_umod_at(__VA_ARGS__, __FILE__, __LINE__)

#endif
#endif
