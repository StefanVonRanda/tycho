/* Tycho runtime - embedded verbatim into every generated C file.
 *
 * Memory model: implicit hierarchical arenas.
 *
 *   - Every scope (each proc, each if/else block, each loop) gets its own
 *     arena. An arena owns a singly-linked list of bump-allocated blocks
 *     and grows by adding blocks; it never reallocs a live block, so
 *     every pointer it hands out stays valid until the arena is reset or
 *     freed.
 *   - Arenas form a hierarchy: arena_child(parent) creates a child arena.
 *     A child is freed (its blocks released) when its scope ends; a loop's
 *     scratch arena is reset (blocks released) every iteration, so loop
 *     memory stays bounded.
 *
 * Data moves between arenas exactly two ways, and because each arena has
 * its own storage both are simply "allocate in the target arena":
 *
 *   1. Down, as a function argument: a pointer is passed to a callee. The
 *      callee's arena is a child, so the pointer outlives the call. No copy.
 *   2. Up, by being returned: the value is allocated directly in the
 *      caller's (parent) arena, so it survives the callee's arena being
 *      freed. Assigning to a variable owned by an outer scope works the
 *      same way - the compiler allocates the value in that variable's
 *      arena.
 *
 * No part of this is visible in Tycho source: a programmer only declares
 * and uses values, as if the language were dynamically managed.
 */

/* WINDOWS-ON-ARM: keep the CRT's printf, not mingw's. _GNU_SOURCE below makes
 * _mingw.h set __USE_MINGW_ANSI_STDIO=1, and mingw's snprintf formats a double
 * through the x87 80-bit extended layout -- right on x86_64 mingw, wrong on
 * aarch64 Windows where long double is 64 bits. There a SUBNORMAL double's
 * zero exponent field reads as the extended minimum exponent, so ty_fmt_shortest
 * would print 5e-324 as 3.3621031431120935e-4932. UCRT's printf, which every
 * Windows-on-ARM mingw links, is correct and still handles %zu/%lld/PRId64.
 * Scoped to ARM: windows-x86_64 keeps the printf its green lane was measured
 * with. See the longer note at the head of src/tychoc.c. */
#if defined(_WIN32) && (defined(__aarch64__) || defined(_M_ARM64) || defined(__arm__) || defined(_M_ARM))
#define __USE_MINGW_ANSI_STDIO 0
#endif
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#ifndef __has_feature
#define __has_feature(x) 0
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
#include <limits.h>    /* size/width limits (INT64_MIN for the div-overflow guard comes from <stdint.h>) */
#include <math.h>
#include <dirent.h>
#ifdef _WIN32
#include <windows.h>    /* GetActiveProcessorCount (tycho_ncpu), the stack guard's vectored handler */
#ifdef h_addr
#undef h_addr           /* <winsock.h> macro collides with Tycho C-mangled local `addr` */
#endif
#include <io.h>         /* _setmode/_fileno: binary stdout/stderr so \n stays \n (goldens are LF) */
#include <fcntl.h>      /* _O_BINARY for the same */
#endif
#include <pthread.h>   /* spawn/wait tasks; on modern glibc pthread_* lives in libc */
#ifndef _WIN32
#include <dlfcn.h>     /* optional OpenSSL SHA-256 acceleration; falls back below */
#endif
#if defined(__linux__) || defined(__APPLE__)
#include <execinfo.h>  /* TYCHO_BACKTRACE=1: symbols for the abort, resolved by addr2line */
#endif
#if (defined(__x86_64__) || defined(__i386__)) && (defined(__GNUC__) || defined(__clang__))
#include <immintrin.h> /* SHA-NI whole-file acceleration; the scalar path stays below */
#define TYCHO_SHA_NI 1
#endif
#include <signal.h>    /* the stack-overflow guard (sigaltstack/sigaction) */
#ifndef _WIN32
#if defined(__APPLE__)
#include <sys/ucontext.h> /* the faulting SP; <ucontext.h> exposes deprecated routines and now requires _XOPEN_SOURCE */
#else
#include <ucontext.h>  /* the faulting SP for the guard's SIGSEGV heuristic (Windows has no ucontext; the guard uses the distinct EXCEPTION_STACK_OVERFLOW code instead) */
#endif
#endif
#include <unistd.h>    /* sysconf(_SC_NPROCESSORS_ONLN) for parallel-for chunking */
#ifndef _WIN32
#include <fcntl.h>        /* open(): the main thread's stack bounds are read straight out of /proc/self/maps */
#include <sys/resource.h> /* getrlimit(RLIMIT_STACK), the size glibc itself pairs with that mapping */
#endif
#include <stdatomic.h> /* lock-free channel fast path (CC-5) */
#include <sched.h>     /* sched_yield in the spin-escalation ladder */
#include <time.h>      /* clock_gettime (clock()), time() (now()) */
#include <time.h>      /* timed parking */
#include <locale.h>    /* newlocale/uselocale: the "C" LC_NUMERIC used by tycho_float_to_str */
#include <stdint.h>
#include <inttypes.h>
typedef int64_t tycho_int;
#define TY_PRId PRId64
_Static_assert(sizeof(tycho_int)==8, "tycho int must be 64 bits");

#define TYCHO_BLOCK_DEFAULT (1u << 16)

#ifndef _WIN32

typedef struct { uintptr_t hi; uintptr_t lo; } TychoStackBounds;
static __thread TychoStackBounds g_stack_bounds = {0, 0};

#if defined(__linux__)
static uintptr_t tycho_hexrun(const char **pp, const char *end) {
    uintptr_t v = 0; const char *p = *pp;
    for (; p < end; p++) {
        unsigned c = (unsigned char)*p, d;
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else break;
        v = v * 16 + d;
    }
    *pp = p; return v;
}

/* glibc serves pthread_getattr_np for a SPAWNED thread out of the TCB, but for
 * the MAIN thread it parses /proc/self/maps with fscanf: 41 scanf calls, 86.7k
 * Ir, 19% of a two-line compile. Same file, same two fields, same rlimit and
 * same clamp against the mapping below -- read once and scanned by hand. */
static int tycho_main_stack_bounds(void) {
    static char buf[64 * 1024];   /* main thread only, before any task exists */
    int fd = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t held = 0;
    for (;;) {
        ssize_t n = read(fd, buf + held, sizeof buf - held);
        if (n <= 0) break;
        held += (size_t)n;
        if (held == sizeof buf) break;   /* truncated: the [stack] line may be past the end */
    }
    close(fd);
    /* the label ends its line, so a mapped FILE called "[stack]" cannot match */
    char *hit = (char *)memmem(buf, held, "[stack]\n", 8);
    if (!hit) return 0;
    char *ls = hit; while (ls > buf && ls[-1] != '\n') ls--;
    const char *p = ls;
    uintptr_t from = tycho_hexrun(&p, hit);
    if (p >= hit || *p != '-') return 0;
    p++;
    uintptr_t to = tycho_hexrun(&p, hit);
    if (to <= from) return 0;
    uintptr_t prev_to = 0;
    if (ls > buf) {   /* the mapping below, for glibc's own clamp */
        char *ps = ls - 1; while (ps > buf && ps[-1] != '\n') ps--;
        const char *q = ps;
        (void)tycho_hexrun(&q, ls);
        if (q < ls && *q == '-') { q++; prev_to = tycho_hexrun(&q, ls); }
    }
    struct rlimit rl;
    size_t size;
    if (getrlimit(RLIMIT_STACK, &rl) == 0 && rl.rlim_cur != RLIM_INFINITY) size = (size_t)rl.rlim_cur;
    else size = (size_t)-1;
    if (prev_to && prev_to < to && size > (size_t)(to - prev_to)) size = (size_t)(to - prev_to);
    if (size == (size_t)-1) size = to - from;
    g_stack_bounds.hi = to;
    g_stack_bounds.lo = to - size;
    return 1;
}
#endif

static void tycho_record_stack_bounds(int is_main) {
    /* stack grows DOWN: hi is the top, lo the bottom of the mapped region */
#if defined(__linux__)
    if (is_main && tycho_main_stack_bounds()) return;
    pthread_attr_t a;
    if (pthread_getattr_np(pthread_self(), &a) == 0) {
        void *addr; size_t size;
        if (pthread_attr_getstack(&a, &addr, &size) == 0) {
            g_stack_bounds.hi = (uintptr_t)addr + size;
            g_stack_bounds.lo = (uintptr_t)addr;
        }
        pthread_attr_destroy(&a);
    }
#else
    (void)is_main;
#endif
#if defined(__APPLE__)
    void *top = pthread_get_stackaddr_np(pthread_self());
    size_t size = pthread_get_stacksize_np(pthread_self());
    g_stack_bounds.hi = (uintptr_t)top;
    g_stack_bounds.lo = (uintptr_t)top - size;
#endif
}

static __thread char g_altstack[32 * 1024] __attribute__((aligned(16)));
static __thread stack_t g_previous_altstack;
static __thread int g_previous_altstack_valid;

static void tycho_fault_handler(int sig, siginfo_t *si, void *uctx) {
    uintptr_t sp = 0;
    ucontext_t *uc = (ucontext_t *)uctx;
#if defined(__APPLE__) && defined(__x86_64__)
    sp = (uintptr_t)uc->uc_mcontext->__ss.__rsp;
#elif defined(__APPLE__) && defined(__i386__)
    sp = (uintptr_t)uc->uc_mcontext->__ss.__esp;
#elif defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    sp = (uintptr_t)uc->uc_mcontext->__ss.__sp;
#elif defined(__x86_64__)
    sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__i386__)
    sp = (uintptr_t)uc->uc_mcontext.gregs[REG_ESP];
#elif defined(__aarch64__)
    sp = (uintptr_t)uc->uc_mcontext.sp;
#endif
    int overflow = 0;
    if (g_stack_bounds.hi && g_stack_bounds.lo) {
        uintptr_t margin = 64u * 1024;   /* within the last 64K: exhausted */
        overflow = (sp <= g_stack_bounds.lo + margin);
    }
    if (overflow) {
        /* write() and _exit are async-signal-safe; nothing else is used */
        static const char msg[] = "tycho: stack overflow -- recursion too deep\n";
        ssize_t w = write(2, msg, sizeof(msg) - 1); (void)w;
        _exit(1);
    }
    /* not a stack overflow: restore the default disposition and re-raise, so
     * the fault is a real crash (core dump, exit 139, debugger-visible) */
    signal(sig, SIG_DFL);
    raise(sig);
}

/* sigaltstack is PER-THREAD: the handler must run on an alternate stack that
 * the faulting thread itself configured, or it runs on the exhausted stack and
 * dies a second time. The constructor calls this for the main thread; the
 * task trampoline calls it for every spawned thread. sigaction itself is
 * process-wide, so it is installed once, here. */
static void tycho_stack_guard_thread_init(int is_main) {
    tycho_record_stack_bounds(is_main);
    stack_t ss; memset(&ss, 0, sizeof ss);
    ss.ss_sp = g_altstack; ss.ss_size = sizeof g_altstack;
    g_previous_altstack_valid = sigaltstack(&ss, &g_previous_altstack) == 0;
}

/* ASan installs its own per-thread altstack before the task trampoline and
 * expects that same mapping back at thread teardown. Restore the stack saved
 * above before the task returns; leaving Tycho's TLS buffer active makes ASan
 * try to munmap storage it does not own. */
static void tycho_stack_guard_thread_fini(void) {
#if defined(__SANITIZE_ADDRESS__) || __has_feature(address_sanitizer)
    if (g_previous_altstack_valid) sigaltstack(&g_previous_altstack, NULL);
#endif
}

__attribute__((constructor)) static void tycho_stack_guard_init(void) {
    tycho_stack_guard_thread_init(1);
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = tycho_fault_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
#if defined(__APPLE__)
    sigaction(SIGBUS, &sa, NULL);
#endif
}
#else
/* Windows vectored handler. AddVectoredExceptionHandler(1, ...) puts it FIRST
 * in the exception dispatch chain, before any frame-based SEH, and it runs on
 * the faulting thread -- main or a spawned task alike. */
static LONG WINAPI tycho_veh_handler(PEXCEPTION_POINTERS ep) {
    if (ep->ExceptionRecord->ExceptionCode == EXCEPTION_STACK_OVERFLOW) {
        static const char msg[] = "tycho: stack overflow -- recursion too deep\n";
        HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
        DWORD w;
        WriteFile(err, msg, sizeof(msg) - 1, &w, NULL);
        TerminateProcess(GetCurrentProcess(), 1);
    }
    return EXCEPTION_CONTINUE_SEARCH;
}
static void tycho_stack_guard_thread_init(int is_main) { (void)is_main; }   /* no per-thread state: the exception code names the fault */
static void tycho_stack_guard_thread_fini(void) { }
__attribute__((constructor)) static void tycho_stack_guard_init(void) {
    /* Binary stdout/stderr: the CRT's text mode translates \n to \r\n, so
     * every golden and every pipe would see different bytes than the POSIX
     * builds. stdin stays text mode: a CRLF input then reads as LF, matching
     * POSIX. */
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
    AddVectoredExceptionHandler(1, tycho_veh_handler);
}
#endif

typedef struct HBlock HBlock;
/* Payload begins at b + 1: the header size must preserve 8-byte alignment on ILP32 too. */
struct HBlock { _Alignas(8) HBlock *next; size_t cap; size_t off;
                /* TYCHO_ARENA_STATS only (FRICTION 275): the arena that holds the
                 * block (NULL while pooled), and every OS block on one list, so a
                 * report can say who holds memory NOW, not only who peaked. */
                const char *owner; HBlock *all_prev, *all_next;
                /* The allocating thread: a block freed on another thread must
                 * not stay in that thread's pool (FRICTION 289). */
                uintptr_t thr; };
static HBlock *g_all_blocks = NULL;
static pthread_mutex_t g_all_mu = PTHREAD_MUTEX_INITIALIZER;
static volatile sig_atomic_t g_stats_req = 0;   /* SIGUSR1: report at the next block_get */
/* block payload lives immediately after the header */

static inline uintptr_t tycho_block_thread(void) {
#ifdef _WIN32
    return (uintptr_t)GetCurrentThreadId();
#else
    return (uintptr_t)pthread_self();
#endif
}

/* Per-arena object free-list for liveness-driven recycling. When the compiler
 * proves a heap buffer is dead and uniquely owned (a reassigned loop-carried
 * local — value semantics guarantees no aliasing), it calls arena_recycle to
 * hand the buffer back; the next same-or-smaller arena_alloc reuses it instead
 * of bumping. This is FBIP-style in-place reuse derived from STATIC value
 * semantics, not runtime refcounts (cf. Perceus). Size-classed, so the
 * alloc-path lookup stays O(1)-ish. The list is per-arena, so arena_reset/
 * arena_free simply drop it (the chunks live in blocks that get pooled/rewound,
 * so a stale node could otherwise alias a fresh bump — clearing prevents that). */
typedef struct FreeNode { struct FreeNode *next; size_t size; } FreeNode;
#define TYCHO_NBKT 16
/* Large chunks (>= TYCHO_NBKT words) go in `lbkt`: four classes per power of
 * two, each [lo, lo + lo/4), a chunk filed by its size. This replaced ONE
 * best-fit list capped at 32 nodes (FRICTION 274): past the cap a recycled
 * buffer was dropped, and a long-lived arena that kept replacing struct-of-
 * array values of varied sizes grew without bound -- 320 MB per 300k
 * replacements in the probe, ~1 MB/s in a game's session arena. Neither table
 * is capped; a class spans under 25%, so its best-fit scan stays short. */
#define TYCHO_NLCLS 228                     /* (63 - 7 + 1) octaves x 4 */
static inline size_t tycho_lcls(size_t n) { /* n >= 128: the class whose range holds n */
    size_t lg = (size_t)(63 - __builtin_clzll((unsigned long long)n));
    return (lg - 7) * 4 + ((n >> (lg - 2)) & 3);
}
typedef struct { HBlock *head; size_t blocksz; FreeNode **bkt; FreeNode **lbkt; const char *name; } Arena;

static __thread const char *tycho_trap_file;
static __thread int tycho_trap_line;

#if defined(__GNUC__) || defined(__clang__)
#define TYCHO_NOINLINE __attribute__((noinline))
#else
#define TYCHO_NOINLINE
#endif

static TYCHO_NOINLINE void tycho_trap_at(const char *file, int line) {
    tycho_trap_file = file;
    tycho_trap_line = line;
}

static TYCHO_NOINLINE void tycho_trap_note(void) {
    if (tycho_trap_file)
        fprintf(stderr, "  at %s:%d\n", tycho_trap_file, tycho_trap_line);
#if defined(__linux__) || defined(__APPLE__)
    if (getenv("TYCHO_BACKTRACE")) {
        void *frames[64];
        int n = backtrace(frames, 64);
        fprintf(stderr, "  backtrace (%d frame(s); resolve with addr2line):\n", n);
        backtrace_symbols_fd(frames, n, 2);
    }
#endif
}

/* A trap's place: a helper called from program code takes its call site
 * (file, line: `#line` makes them the .ty source's) as tycho_sf/tycho_sl,
 * which shadow these; anywhere else they are null and the -g statement
 * record (tycho_trap_at) is all there is. Passed as arguments and read only
 * on the trapping path, the site costs the non-trapping path nothing. */
#if defined(__GNUC__) || defined(__clang__)
#define TYCHO_UNUSED __attribute__((unused))
#else
#define TYCHO_UNUSED
#endif
static TYCHO_UNUSED const char *const tycho_sf = 0;
static TYCHO_UNUSED const int tycho_sl = 0;
#define TYCHO_EXIT() do { if (tycho_sf) tycho_trap_at(tycho_sf, tycho_sl); tycho_trap_note(); exit(1); } while (0)
/* A check the compiler writes inline in program code: a `#line` comes before
 * every statement, so its own __FILE__/__LINE__ are the .ty source's. */
#define TYCHO_EXIT_HERE() do { tycho_trap_at(__FILE__, __LINE__); tycho_trap_note(); exit(1); } while (0)

static void tycho_oom(void) { fprintf(stderr, "tycho: out of memory\n"); TYCHO_EXIT(); }

/* Function invocation budgets (`budget(...)` on a Tycho fn). The active stack
 * is thread-local; a counted event during nested annotated calls charges every
 * active frame. One never-taken branch guards each runtime hot path. */
typedef struct TychoBudget {
    struct TychoBudget *prev;
    const char *fn;
    const char *file;
    int line;
    long long max_steps, steps;
    long long max_allocs, allocs;
    long long max_copies, copies;
} TychoBudget;

__thread TychoBudget *tycho_budget_top = NULL;

static TYCHO_NOINLINE void tycho_budget_exceeded(const TychoBudget *b, const char *metric, long long limit) {
    fprintf(stderr, "tycho: budget exceeded at %s:%d: function '%s' exceeded %s limit %lld\n",
            b->file ? b->file : "?", b->line, b->fn ? b->fn : "?", metric, limit);
    exit(1);
}

static TYCHO_UNUSED void tycho_budget_leave(TychoBudget *b) {
    if (tycho_budget_top == b) { tycho_budget_top = b->prev; return; }
    TychoBudget **pp = &tycho_budget_top;
    while (*pp) {
        if (*pp == b) { *pp = b->prev; return; }
        pp = &(*pp)->prev;
    }
}

static TYCHO_UNUSED void tycho_budget_enter(TychoBudget *b, const char *fn, const char *file, int line,
                               long long max_steps, long long max_allocs, long long max_copies) {
    b->prev = tycho_budget_top;
    b->fn = fn; b->file = file; b->line = line;
    b->max_steps = max_steps; b->steps = 0;
    b->max_allocs = max_allocs; b->allocs = 0;
    b->max_copies = max_copies; b->copies = 0;
    tycho_budget_top = b;
}

static inline TYCHO_UNUSED void tycho_budget_step(void) {
    for (TychoBudget *b = tycho_budget_top; b; b = b->prev)
        if (b->max_steps > 0 && ++b->steps > b->max_steps)
            tycho_budget_exceeded(b, "max_steps", b->max_steps);
}

static inline TYCHO_UNUSED void tycho_budget_alloc(void) {
    for (TychoBudget *b = tycho_budget_top; b; b = b->prev)
        if (b->max_allocs > 0 && ++b->allocs > b->max_allocs)
            tycho_budget_exceeded(b, "max_heap_allocs", b->max_allocs);
}

static inline TYCHO_UNUSED void tycho_budget_copy(void) {
    for (TychoBudget *b = tycho_budget_top; b; b = b->prev)
        if (b->max_copies > 0 && ++b->copies > b->max_copies)
            tycho_budget_exceeded(b, "max_buffer_copies", b->max_copies);
}

/* Integer division/modulo guard. The int-overflow contract
 * defines signed overflow as two's-complement
 * wrapping via -fwrapv -- but division is the one arithmetic op -fwrapv does NOT
 * make total: `x / 0` and `x % 0` are undefined (SIGFPE on x86), and INT64_MIN/-1
 * overflows the quotient (also a trap). Abort cleanly with a tycho: message, like
 * the bounds checks. INT64_MIN % -1 is mathematically 0, so modulo returns it
 * directly instead of trapping. Int `/`/`%` route through these (codegen). */
static tycho_int tycho_idiv_at(tycho_int a, tycho_int b, const char *tycho_sf, int tycho_sl) {
    if (b == 0) { fprintf(stderr, "tycho: division by zero\n"); TYCHO_EXIT(); }
    if (a == INT64_MIN && b == -1) { fprintf(stderr, "tycho: division overflow\n"); TYCHO_EXIT(); }
    return a / b;
}
static TYCHO_UNUSED tycho_int tycho_idiv(tycho_int a, tycho_int b) { return tycho_idiv_at(a, b, 0, 0); }
static tycho_int tycho_imod_at(tycho_int a, tycho_int b, const char *tycho_sf, int tycho_sl) {
    if (b == 0) { fprintf(stderr, "tycho: modulo by zero\n"); TYCHO_EXIT(); }
    if (a == INT64_MIN && b == -1) return 0;
    return a % b;
}
static TYCHO_UNUSED tycho_int tycho_imod(tycho_int a, tycho_int b) { return tycho_imod_at(a, b, 0, 0); }
/* Unsigned div/mod for u32/u64: same clean-abort guard as the signed path. No
 * overflow case (unsigned division never traps except on zero). */
static unsigned long long tycho_udiv_at(unsigned long long a, unsigned long long b, const char *tycho_sf, int tycho_sl) {
    if (b == 0) { fprintf(stderr, "tycho: division by zero\n"); TYCHO_EXIT(); }
    return a / b;
}
static TYCHO_UNUSED unsigned long long tycho_udiv(unsigned long long a, unsigned long long b) { return tycho_udiv_at(a, b, 0, 0); }
static unsigned long long tycho_umod_at(unsigned long long a, unsigned long long b, const char *tycho_sf, int tycho_sl) {
    if (b == 0) { fprintf(stderr, "tycho: modulo by zero\n"); TYCHO_EXIT(); }
    return a % b;
}
static TYCHO_UNUSED unsigned long long tycho_umod(unsigned long long a, unsigned long long b) { return tycho_umod_at(a, b, 0, 0); }
/* Shift guard. Shifting by >= the operand's bit width, or by a negative count, is
 * C undefined behavior -- the determinism contract requires a defined result.
 * A count >= width shifts every bit out, so the result is 0 (as Go, Odin, and
 * Swift all define). A negative count is a program bug (like a bad index), so
 * abort cleanly with a tycho: message. Signed `<<` is computed in unsigned to
 * dodge signed-overflow UB (the -fwrapv two's-complement contract); signed `>>`
 * stays arithmetic (sign-extending) for in-range counts. */
/* Preserve unsigned counts wider than INT64_MAX: treating them as signed first
 * makes e.g. a u64 count of 2^63 look negative instead of out-of-width. */
static long long tycho_shift_count_at(uint64_t n, int is_unsigned, const char *tycho_sf, int tycho_sl) {
    if (!is_unsigned && n > INT64_MAX) {
        fprintf(stderr, "tycho: negative shift count\n");
        TYCHO_EXIT();
    }
    return n > INT64_MAX ? INT64_MAX : (long long)n;
}
static TYCHO_UNUSED long long tycho_shift_count(uint64_t n, int is_unsigned) { return tycho_shift_count_at(n, is_unsigned, 0, 0); }
static tycho_int tycho_shl_i_at(tycho_int x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 64) return 0;
    return (tycho_int)((uint64_t)x << n);
}
static TYCHO_UNUSED tycho_int tycho_shl_i(tycho_int x, long long n) { return tycho_shl_i_at(x, n, 0, 0); }
static tycho_int tycho_shr_i_at(tycho_int x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 64) return 0;
    return x >> n;
}
static TYCHO_UNUSED tycho_int tycho_shr_i(tycho_int x, long long n) { return tycho_shr_i_at(x, n, 0, 0); }
static unsigned int tycho_shl_u32_at(unsigned int x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 32) return 0;
    return x << n;
}
static TYCHO_UNUSED unsigned int tycho_shl_u32(unsigned int x, long long n) { return tycho_shl_u32_at(x, n, 0, 0); }
static unsigned int tycho_shr_u32_at(unsigned int x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 32) return 0;
    return x >> n;
}
static TYCHO_UNUSED unsigned int tycho_shr_u32(unsigned int x, long long n) { return tycho_shr_u32_at(x, n, 0, 0); }
static unsigned long long tycho_shl_u64_at(unsigned long long x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 64) return 0;
    return x << n;
}
static TYCHO_UNUSED unsigned long long tycho_shl_u64(unsigned long long x, long long n) { return tycho_shl_u64_at(x, n, 0, 0); }
static unsigned long long tycho_shr_u64_at(unsigned long long x, long long n, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= 64) return 0;
    return x >> n;
}
static TYCHO_UNUSED unsigned long long tycho_shr_u64(unsigned long long x, long long n) { return tycho_shr_u64_at(x, n, 0, 0); }
/* Generic width-parameterized shift for the narrow sized ints (u8/u16/i8/i16) and
 * i32/i64: `w` is the type's bit width; the caller truncates the returned value to
 * the exact C type. Same guard as above (count >= width -> 0, negative -> abort).
 * shrn's `sgn` selects arithmetic (signed) vs logical (unsigned) fill; the caller
 * passes x already widened with the correct sign. */
static long long tycho_shln_at(long long x, long long n, int w, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= w) return 0;
    return (long long)((unsigned long long)x << n);
}
static TYCHO_UNUSED long long tycho_shln(long long x, long long n, int w) { return tycho_shln_at(x, n, w, 0, 0); }
static long long tycho_shrn_at(long long x, long long n, int w, int sgn, const char *tycho_sf, int tycho_sl) {
    if (n < 0) { fprintf(stderr, "tycho: negative shift count\n"); TYCHO_EXIT(); }
    if (n >= w) return 0;
    if (sgn) return x >> n;
    return (long long)((unsigned long long)x >> n);
}
static TYCHO_UNUSED long long tycho_shrn(long long x, long long n, int w, int sgn) { return tycho_shrn_at(x, n, w, sgn, 0, 0); }
/* Float-to-int guard. Casting a NaN or an out-of-range float to an integer is C
 * undefined behavior; the determinism contract requires a defined result, so
 * abort cleanly instead (Swift traps here too). In-range values still truncate
 * toward zero. The valid interval is [-2^63, 2^63); 2^63 is not a representable
 * tycho_int. The negated `>=/<` form also catches NaN (both comparisons are false). */
static tycho_int tycho_f2i_at(double x, const char *tycho_sf, int tycho_sl) {
    if (!(x >= -9223372036854775808.0 && x < 9223372036854775808.0)) {
        fprintf(stderr, "tycho: float-to-int conversion out of range\n");
        TYCHO_EXIT();
    }
    return (tycho_int)x;
}
static TYCHO_UNUSED tycho_int tycho_f2i(double x) { return tycho_f2i_at(x, 0, 0); }
/* Float to a FIXED-WIDTH int (to_u8..to_i64). The spec calls these conversions
 * total, so unlike to_int they may not trap -- but a bare C cast of a NaN, an
 * infinity or an out-of-range value is undefined (C11 6.3.1.4p1). Defined answer:
 * a non-finite input is 0, a finite one truncates toward zero and then wraps
 * modulo 2^64, which is exactly how the int->sized cast already wraps. The caller
 * narrows this u64 to the target width. */
static uint64_t tycho_f2u64(double x) {
    if (!isfinite(x)) return 0;
    x = fmod(trunc(x), 18446744073709551616.0);   /* now |x| < 2^64, still integral */
    int neg = x < 0;
    if (neg) x = -x;
    /* (uint64_t)x is only defined below 2^64, and adding 2^64 to a negative x
     * would round to exactly 2^64 in binary64 -- so subtract the top bit in
     * FLOAT space (exact: x >= 2^63 has spacing 2048) and negate in INT space. */
    uint64_t u = x < 9223372036854775808.0
               ? (uint64_t)x
               : (uint64_t)(x - 9223372036854775808.0) + 0x8000000000000000ULL;
    return neg ? (uint64_t)0 - u : u;
}
/* reserve() takes a runtime int straight from user code: a negative or huge n
 * would make (size_t)n*elem wrap, allocating a tiny buffer under a huge cap --
 * every later push then writes out of bounds. Fail loudly instead. */
static void tycho_cap_check(tycho_int n, size_t elem) {
    if (n < 0 || (uint64_t)n > (size_t)-1 / elem) {
        fprintf(stderr, "tycho: reserve capacity %" TY_PRId " out of range\n", n);
        TYCHO_EXIT();
    }
}
/* Map index slots store entry numbers in `int`, and the open-addressed table
 * keeps at least one slot per two requested entries. Bound `cap` before
 * cap*2/next-power-of-two arithmetic, including on 32-bit size_t targets. */
static void tycho_map_cap_check(tycho_int cap) {
    if (cap < 0 || cap > 2147483000L ||
        (uint64_t)cap > (size_t)-1 / (4 * sizeof(int))) {
        fprintf(stderr, "tycho: map capacity %" TY_PRId " out of range\n", cap);
        TYCHO_EXIT();
    }
}

/* ---- arena stats (TYCHO_ARENA_STATS): opt-in memory observability ---------
 * The language whose thesis is "memory from structure" should be able to show
 * that memory stayed bounded and that blocks got reused. Set TYCHO_ARENA_STATS
 * to anything but empty/0 and a one-shot summary prints to stderr at exit.
 *
 * Scope: GLOBAL aggregates, not per-scope. Arenas carry no name at runtime, so
 * per-scope attribution would mean threading a label through every codegen emit
 * site -- deferred (ponytail: global first; add per-scope labels when a real
 * profiling need shows up). All counters are only touched when g_arena_stats is
 * set, so a normal run pays one never-taken branch per alloc.
 *
 * Threading: the block pool is thread-local, and so is the COUNTING: each thread
 * adds into its own StTl (below) and publishes to these shared atomics when a
 * task ends and at the final dump -- or, for live bytes, whenever its unpublished
 * delta passes ST_BATCH. Counting straight into the shared atomics made every
 * allocation a contended cache line: a 15-thread parallel for ran 80x slower with
 * stats on (25 ms -> 2029 ms; FRICTION 234). Totals are exact. Live bytes are
 * published at once whenever a thread's OWN live bytes reach a new high, and
 * otherwise once the unpublished delta passes ST_BATCH either way; a steady loop
 * stops setting highs after its first iterations, so it stops publishing. The
 * peak is then exact in a single thread, and with several it can be off by the
 * other threads' unpublished deltas, under ST_BATCH each. g_arena_stats is set once by a constructor (before main, before any
 * thread) and only read after, so it's a plain int. */
static int g_arena_stats = 0;
static size_t g_block_override = 0;   /* TYCHO_BLOCK env; 0 = TYCHO_BLOCK_DEFAULT */
static _Atomic long long st_live;    /* signed: a drop published before its allocations is transiently negative */
static atomic_size_t st_peak_live, st_alloc_calls, st_alloc_bytes,
                     st_alloc_reqs, st_recycle_hits, st_recycle_bytes,
                     st_os_bytes, st_os_blocks, st_block_gets,
                     st_arenas, st_arena_frees;

/* ---- where the TIME goes (TYCHO_ARENA_STATS) -----------------------------
 * The memory counters above show the model stays bounded. They say nothing
 * about what it COSTS, and "no GC" is a claim about time as much as space.
 *
 * WHAT IS TIMED, AND WHAT IS DELIBERATELY NOT. Only the paths that can take
 * real time: the malloc when the block pool cannot satisfy a request, and
 * arena teardown. The bump allocator is NOT timed and must not be -- a bump is
 * a few nanoseconds and clock_gettime is an order of magnitude more, so timing
 * it would report mostly the cost of asking what time it is, and would slow the
 * very path the design exists to keep fast. Its COUNT is already reported; a
 * per-bump cost belongs in a microbenchmark, not in a counter that changes the
 * thing it counts.
 *
 * So `os` + `teardown` against `wall` reads as: everything not accounted for
 * here is the program doing its own work. That is the number worth having. */
static atomic_size_t st_ns_os, st_ns_teardown, st_arena_free_noop;
static uint64_t st_t0_ns;                    /* set by the constructor, before main */

static uint64_t st_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

static void st_peak_up(atomic_size_t *pk, long long cur) {   /* high-water CAS, shared by the global and per-label counters */
    if (cur <= 0) return;
    size_t p = atomic_load_explicit(pk, memory_order_relaxed);
    while ((size_t)cur > p && !atomic_compare_exchange_weak_explicit(
            pk, &p, (size_t)cur, memory_order_relaxed, memory_order_relaxed)) {}
}
static void st_pub_live(long long d) {  /* publish a live-byte delta; track high-water */
    if (d) st_peak_up(&st_peak_live, atomic_fetch_add_explicit(&st_live, d, memory_order_relaxed) + d);
}
static size_t st_chain_off(HBlock *b) { size_t s = 0; for (; b; b = b->next) s += b->off; return s; }

/* ---- per-function residency ---------------------------------------------
 * "Where does the memory live?" needs an answer per scope, not just a total.
 * Every arena carries a `name` (the proc prologue stamps its own function name;
 * arena_child copies it down to block/loop arenas), so an allocation is charged
 * to the function whose arena OWNS it -- which is the honest attribution: a
 * value returned up into the caller's arena is the caller's residency, not the
 * callee's.
 *
 * Storage is a fixed open-addressed table keyed by the label POINTER (labels are
 * string literals in one translation unit, so pointer identity == name identity;
 * no hashing of characters, no allocation from inside the allocator). Slots are
 * claimed with a CAS, so no lock is taken on the alloc path. A label that finds
 * no free slot within the probe window is counted in st_lbl_lost and REPORTED --
 * a truncated profile that says so beats a tidy one that lies. */
#define TYCHO_NLBL 4096             /* power of two; ~1k allocating functions, x4 for per-scope labels */
#define TYCHO_LBL_PROBE 24
typedef struct { _Atomic(const char *) key; _Atomic long long live; atomic_size_t peak, bytes, calls; } StLbl;
static StLbl st_lbl[TYCHO_NLBL];
static atomic_size_t st_lbl_lost;
static const char st_anon[] = "(unlabeled)";   /* task roots, channel cells, statement temporaries */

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
            if (empty == name) return s;   /* lost the race to an identical label */
        }
    }
    return NULL;
}
/* ---- per-thread counting (see "Threading" above) ------------------------- */
#define ST_BATCH (4 * 1024)         /* live-byte delta a thread holds before publishing */
#define ST_TL_NLBL 1024             /* per-thread label slots; a miss counts straight into the shared table */
typedef struct { const char *key; StLbl *g; long long dlive, own, hi; size_t bytes, calls; } StTlLbl;
typedef struct {
    size_t alloc_calls, alloc_bytes, alloc_reqs, recycle_hits, recycle_bytes,
           os_bytes, os_blocks, block_gets, arenas, arena_frees, arena_free_noop,
           ns_os, ns_teardown;
    long long dlive, own, hi;       /* unpublished delta; this thread's own live bytes and their high */
    StTlLbl *lbl;                   /* calloc'd on first use */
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
/* Charge (calls, bytes, live delta) to a label through this thread's table. */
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
    StLbl *s = st_slot(name);       /* no thread slot: straight to the shared table */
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
/* Publish everything this thread has counted: at task end and at the dump. */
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
static void st_lbl_alloc(const Arena *a, size_t n) {   /* charge it to the arena's owning function */
    st_lbl_charge(a->name ? a->name : st_anon, 1, n, (long long)n);
}
static void st_drop_live(Arena *a) {  /* whole arena chain going away/rewound */
    size_t s = st_chain_off(a->head);
    if (!s) return;
    st_live_add(-(long long)s);
    st_lbl_charge(a->name ? a->name : st_anon, 0, 0, -(long long)s);
}

static void st_fmt(size_t n, char *out, size_t outsz) {
    const char *u[] = { "B", "KiB", "MiB", "GiB", "TiB" };
    double v = (double)n; int i = 0;
    while (v >= 1024.0 && i < 4) { v /= 1024.0; i++; }
    if (i == 0) snprintf(out, outsz, "%zu B", n);
    else        snprintf(out, outsz, "%.1f %s", v, u[i]);
}

#define TYCHO_LBL_SHOW 20            /* rows printed unless TYCHO_ARENA_STATS=full */
static int st_cmp(const void *x, const void *y) {   /* by peak, descending */
    StLbl *const *a = (StLbl *const *)x, *const *b = (StLbl *const *)y;
    size_t pa = atomic_load(&(*a)->peak), pb = atomic_load(&(*b)->peak);
    return pa < pb ? 1 : pa > pb ? -1 : 0;
}

/* The OS blocks held now, summed by the arena that holds each (its owning
 * function's name; "(pool)" for blocks free in a pool): up to `cap` rows into
 * names/bytes, the row count returned. Always kept (a block records its holder
 * when an arena takes it), so a program can account its own memory by owner
 * -- corelib/prof's arena_held. FRICTION 275. */
size_t tycho_arena_owners(const char **names, uint64_t *bytes, uint64_t *used, uint64_t *blocks, size_t cap) {
    size_t k = 0;
    pthread_mutex_lock(&g_all_mu);
    for (HBlock *b = g_all_blocks; b; b = b->all_next) {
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
        used[i] += b->owner ? b->off : 0;   /* bumped so far: an upper bound, freed slots inside count */
        blocks[i] += 1;
    }
    pthread_mutex_unlock(&g_all_mu);
    return k;
}

static void stats_dump(void) {
    st_tl_flush();   /* the dumping thread's own counts; every task flushed at its end */
    char live[32], bump[32], os[32], rc_b[32], rc_byte[32];
    size_t gets = atomic_load(&st_block_gets), osbl = atomic_load(&st_os_blocks);
    size_t reuse = gets - osbl;   /* every block_get either mallocs or reuses a pooled block */
    size_t reqs = atomic_load(&st_alloc_reqs), hits = atomic_load(&st_recycle_hits);
    size_t hitb = atomic_load(&st_recycle_bytes), allocb = atomic_load(&st_alloc_bytes);
    st_fmt(atomic_load(&st_peak_live), live, sizeof live);
    char now[32];
    long long lv = atomic_load(&st_live);
    st_fmt(lv > 0 ? (size_t)lv : 0, now, sizeof now);
    st_fmt(atomic_load(&st_alloc_bytes), bump, sizeof bump);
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

    /* Time. `rest` is wall minus what the arena spent, so it is the program's
     * own work PLUS the untimed bump path -- named that way rather than called
     * "application time", because a bump is not free and this does not measure
     * it. Threads make the arena figures a SUM across threads, which can exceed
     * a wall clock; the percentages are marked when that happens rather than
     * silently reading over 100. */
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
            w / 1e6,
            os_ns / 1e6, w > 0.0 ? 100.0 * os_ns / w : 0.0,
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
    {   /* who holds the OS blocks now: a slow leak into a long-lived arena
         * shows here while every peak stays flat (FRICTION 275) */
        const char *nm[64]; size_t kb[64], nb[64]; int k = 0; size_t pooled = 0;
        pthread_mutex_lock(&g_all_mu);
        for (HBlock *b = g_all_blocks; b; b = b->all_next) {
            if (!b->owner) { pooled += b->cap; continue; }
            int i = 0;
            while (i < k && strcmp(nm[i], b->owner) != 0) i++;
            if (i == k) { if (k == 64) continue; nm[k] = b->owner; kb[k] = 0; nb[k] = 0; k++; }
            kb[i] += b->cap; nb[i]++;
        }
        pthread_mutex_unlock(&g_all_mu);
        for (int i = 1; i < k; i++)          /* by bytes held, largest first */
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
    if (lost)   /* say so rather than quietly under-report */
        fprintf(stderr, "  %zu allocations unattributed (label table full at %d entries)\n", lost, TYCHO_NLBL);
}

/* SIGUSR1 with TYCHO_ARENA_STATS: only a flag here (stderr is not
 * async-signal-safe); the next block_get prints the report. A leaking program
 * takes blocks, so it reports promptly. */
static void stats_on_signal(int sig) { (void)sig; g_stats_req = 1; }

/* Runs before main (gcc/clang, same family as the __thread pool below). Reads
 * the env once; when off, nothing else in this file does any work. */
__attribute__((constructor)) static void stats_init(void) {
    const char *e = getenv("TYCHO_ARENA_STATS");
    /* 1 = summary + the top TYCHO_LBL_SHOW functions; "full"/"all" = every function. */
    if (e && *e && *e != '0') {
        st_t0_ns = st_now_ns(); g_arena_stats = (*e == 'f' || *e == 'a') ? 2 : 1; atexit(stats_dump);
#ifdef SIGUSR1
        signal(SIGUSR1, stats_on_signal);   /* a report on demand, from a running program */
#endif
    }
    /* TYCHO_BLOCK: override the default block size (bytes); 0/absent = default.
     * Digits by hand: glibc redirects strtol to __isoc23_strtol@GLIBC_2.38. */
    const char *bs = getenv("TYCHO_BLOCK");
    /* `long long`, not `long`: long is 32-bit on Windows (LLP64), where both
     * the accumulator and `1L << 40` are undefined -- the cap could not be
     * reached and the shift is UB. Caught by `make mingw-warn`. */
    if (bs && *bs) { long long v = 0; const char *q = bs; while (*q >= '0' && *q <= '9' && v < (1LL << 40)) v = v * 10 + (*q++ - '0'); if (q != bs && v > 0) g_block_override = (size_t)v; }
}

static __thread HBlock *g_block_pool = NULL;

static HBlock *block_get(size_t cap) {
    if (cap > SIZE_MAX - sizeof(HBlock)) tycho_oom();
    if (g_arena_stats) {
        st_tl.block_gets++;
        if (g_stats_req) { g_stats_req = 0; stats_dump(); }
    }
    if (g_block_pool && g_block_pool->cap >= cap) {  /* fast path: head fits (uniform sizes) */
        HBlock *b = g_block_pool;
        g_block_pool = b->next;
        b->off = 0;
        b->next = NULL;
        return b;
    }
    /* head too small for an over-sized request (e.g. a geometrically grown array
     * buffer > blocksz): scan the pool for a block that fits rather than malloc a
     * fresh one and leave the suitable larger block buried -- otherwise variable
     * large blocks never get reused and the pool grows pass over pass. */
    for (HBlock **link = &g_block_pool; *link; link = &(*link)->next)
        if ((*link)->cap >= cap) {
            HBlock *b = *link;
            *link = b->next;
            b->off = 0;
            b->next = NULL;
            return b;
        }
    uint64_t t_os = g_arena_stats ? st_now_ns() : 0;
    HBlock *b = (HBlock *)malloc(sizeof(HBlock) + cap);
    if (!b) tycho_oom();
    if (g_arena_stats) {
        st_tl.ns_os += (size_t)(st_now_ns() - t_os);
        st_tl.os_bytes += sizeof(HBlock) + cap;
        st_tl.os_blocks++;
    }
    b->cap = cap;
    b->off = 0;
    b->next = NULL;
    b->owner = NULL;
    b->all_prev = b->all_next = NULL;
    b->thr = tycho_block_thread();
    {   /* always: a block from the OS is rare, and tycho_arena_owners needs every one */
        pthread_mutex_lock(&g_all_mu);
        b->all_next = g_all_blocks;
        if (g_all_blocks) g_all_blocks->all_prev = b;
        g_all_blocks = b;
        pthread_mutex_unlock(&g_all_mu);
    }
    return b;
}

/* Off the holders list and back to the OS. Kept out of line: arena_free is on
 * every scope exit and a freed block is the rare path. */
__attribute__((noinline)) static void block_free_os(HBlock *b) {
    pthread_mutex_lock(&g_all_mu);
    if (b->all_prev) b->all_prev->all_next = b->all_next;
    else if (g_all_blocks == b) g_all_blocks = b->all_next;
    if (b->all_next) b->all_next->all_prev = b->all_prev;
    pthread_mutex_unlock(&g_all_mu);
    free(b);
}

static void block_put(HBlock *b) {     /* a block back on the pool for reuse */
    b->owner = NULL;
    /* A task/channel block allocated on a worker and freed by the waiter, or
     * vice versa: pooling it here would hide it from every other thread's
     * pool for the life of this one (FRICTION 289). */
    if (b->thr != tycho_block_thread()) {
        block_free_os(b);
        return;
    }
    b->next = g_block_pool;
    g_block_pool = b;
}

static void block_release_chain(HBlock *b) {     /* push a block chain onto the pool */
    while (b) { HBlock *nx = b->next; block_put(b); b = nx; }
}

/* A dying arena's blocks. One bigger than the arena's block size exists only
 * because a single allocation outgrew it -- a level's lightmap, a big array's
 * growth -- and is a one-off: pooled, the next small arena takes it and keeps
 * it (Bistro's `window_frames:1` held 128 MB for 184 B, `mem__report_cpu` 64 MB
 * for 64 B). Return those to the OS; pool the block-sized rest. Reset still
 * pools everything: the same loop's next iteration may ask again. */
static void block_release_chain_os(HBlock *b, size_t blocksz) {
    while (b) {
        HBlock *nx = b->next;
        if (b->cap > blocksz) block_free_os(b);
        else block_put(b);
        b = nx;
    }
}

Arena arena_new(size_t blocksz) {
    if (g_arena_stats) st_tl.arenas++;
    Arena a;
    a.head = NULL;
    a.blocksz = blocksz ? blocksz : (g_block_override ? g_block_override : TYCHO_BLOCK_DEFAULT);
    a.bkt = NULL;                            /* lazily allocated on first tiny recycle */
    a.lbkt = NULL;
    a.name = NULL;                           /* a proc prologue stamps its own name; children inherit it */
    return a;
}

/* Hand a proven-dead, uniquely-owned buffer back to its arena for reuse. `n` is
 * the buffer's byte size. Stored only if it can hold a FreeNode header and the
 * list isn't full (else dropped — it still frees normally at arena_reset/free).
 * SOUND because: the caller has proven nothing else references this buffer
 * (value semantics ⇒ unique ownership), and arena_alloc only ever bumps FORWARD,
 * so a recycled chunk (already below the bump pointer) can never overlap a fresh
 * bump — each region is handed out by exactly one path at a time. */
void arena_recycle(Arena *a, void *p, size_t n) {
    /* An arena with no block owns no buffer, so nothing is ever recycled into
     * one. That keeps an INVARIANT arena_reset_i leans on: head == NULL implies
     * no bucket table and no free list (a dropped recycle is always safe -- the
     * buffer still frees with its own arena). */
    /* Not below a full node, even for an exact class that needs only the
     * link: an 8-byte chunk corrupted the self-hosted compiler (a one-element
     * array was 8 bytes then) because something still read it after the
     * recycle. Compact arrays now start at a 16-byte header plus payload
     * (FRICTION 274). */
    /* Round BEFORE the node-size test: a caller passes the LOGICAL size (a
     * short string is 8 + len + 1, so 9..15 for a 16-byte allocation), and
     * testing that unrounded dropped every short string ever recycled. An
     * 8-byte chunk still rounds to 8 and is still refused below. */
    if (!p || !a->head) return;
    n = (n + 7u) & ~(size_t)7u;             /* match arena_alloc's rounding so size classes line up */
    if (n < sizeof(FreeNode)) return;
    size_t k = n >> 3;                       /* 8-byte size class */
    FreeNode *fn = (FreeNode *)p;
    if (k < TYCHO_NBKT) {                      /* tiny object: O(1) per-class push, NO cap (this is what lets
                                              * an eviction window's dead records all be reused) */
        if (!a->bkt) {                        /* first tiny recycle for this arena: allocate the table */
            a->bkt = (FreeNode **)calloc(TYCHO_NBKT, sizeof(FreeNode *));
            if (!a->bkt) return;              /* OOM: drop the chunk (still freed at arena_reset/free) */
        }
        fn->next = a->bkt[k];
        a->bkt[k] = fn;
        return;
    }
    if (!a->lbkt) {                           /* first large recycle for this arena */
        a->lbkt = (FreeNode **)calloc(TYCHO_NLCLS, sizeof(FreeNode *));
        if (!a->lbkt) return;
    }
    size_t c = tycho_lcls(n);
    fn->size = n;
    fn->next = a->lbkt[c];
    a->lbkt[c] = fn;
}

Arena arena_child(Arena *parent) {   /* inherit the label: a block/loop arena reports under its enclosing proc */
    Arena a = arena_new(parent->blocksz);
    a.name = parent->name;
    return a;
}

/* Every statement in reference-shaped emitted code opens a scratch arena, so
 * this runs 6.3M times compiling compiler/main.ty and reaching it through a
 * call -- which returns a 48-byte struct through memory, twice, once out of
 * arena_new and once out of arena_child -- cost 15 Ir for six field stores.
 * Inlined the fields are built in place. arena_new's blocksz ternary folds
 * away: a parent's blocksz is ALWAYS non-zero (arena_new resolves 0 to the
 * override or the default and children inherit it), so the two global loads
 * were dead. */
static inline Arena arena_child_i(Arena *parent) {
    if (__builtin_expect(g_arena_stats != 0, 0))
        st_tl.arenas++;
    Arena a;
    a.head = NULL;
    a.blocksz = parent->blocksz;
    a.bkt = NULL;
    a.lbkt = NULL;
    a.name = parent->name;
    return a;
}
#define arena_child(p) arena_child_i((p))

/* Does `p` point inside one of this arena's blocks? Used by element-overwrite
 * recycling (MM-9) to recycle ONLY buffers this arena owns -- an interned string
 * literal (malloc'd, immortal, possibly shared) or a buffer from another arena
 * must never be handed to a free list. O(blocks); the list is short for a
 * recycling arena (it stays bounded precisely because recycling works). */
static int arena_owns(Arena *a, const void *p) {
    for (HBlock *b = a->head; b; b = b->next) {
        const char *base = (const char *)(b + 1);
        if ((const char *)p >= base && (const char *)p < base + b->cap) return 1;
    }
    return 0;
}

static void *arena_alloc_slow(Arena *a, size_t n) {
    n = (n + 7u) & ~(size_t)7u;             /* 8-byte align (max align of Tycho types: tycho_int/double/ptr) */
    size_t k = n >> 3;                       /* 8-byte size class */
    if (g_arena_stats) st_tl.alloc_reqs++;
    /* reuse a recycled buffer first. Tiny objects: O(1) exact-class pop from the
     * segregated list -- no scan, no cap. Larger objects: best fit in the size class over
     * the large-class table `lbkt` (a huge recycled buffer is never wasted on a tiny
     * request -- which would defeat reuse for a geometrically-grown array). Both
     * lists are empty for any arena that never recycles, so this is one predictable
     * branch on the hot path. */
    if (k < TYCHO_NBKT) {
        if (a->bkt && a->bkt[k]) {
            FreeNode *fn = a->bkt[k]; a->bkt[k] = fn->next;
            if (g_arena_stats) { st_tl.recycle_hits++; st_tl.recycle_bytes += n; }
            return (void *)fn;
        }
    } else if (a->lbkt) {
        /* n's own class by best fit over a bounded few (first fit let a small
         * request take the larger chunk its class also held, so the largest
         * requests found theirs taken and bumped again); then the next classes
         * up to one octave, whose every chunk holds more than n. */
        size_t c = tycho_lcls(n);
        FreeNode **best = NULL, **link = &a->lbkt[c];
        for (int i = 0; *link && i < 32; i++, link = &(*link)->next)
            if ((*link)->size >= n && (!best || (*link)->size < (*best)->size)) {
                best = link;
                if ((*link)->size == n) break;
            }
        for (size_t u = c + 1; !best && u < c + 5 && u < TYCHO_NLCLS; u++)
            if (a->lbkt[u]) best = &a->lbkt[u];
        if (best) {
            FreeNode *fn = *best; *best = fn->next;
            if (g_arena_stats) { st_tl.recycle_hits++; st_tl.recycle_bytes += n; }
            return (void *)fn;
        }
    }
    if (!a->head || a->head->off + n > a->head->cap) {
        size_t cap = n > a->blocksz ? n : a->blocksz;
        HBlock *b = block_get(cap);
        b->owner = a->name ? a->name : "(unlabeled)";
        b->next = a->head;
        a->head = b;
    }
    void *p = (char *)(a->head + 1) + a->head->off;
    a->head->off += n;
    if (g_arena_stats) {
        st_tl.alloc_calls++;
        st_tl.alloc_bytes += n;
        st_live_add((long long)n);   /* recycle-reuse returns earlier and never bumps, so st_live == sum of block offsets */
        st_lbl_alloc(a, n);   /* charge it to the arena's owning function */
    }
    return p;
}

/* The bump is ~6 instructions; reaching it through a call to the full routine
 * (size classes, both free lists, the block check, four stats branches) cost
 * ~32, and compiling compiler/main.ty makes 30M of these -- 35% of the whole
 * profile. The fast path is inlined and the rest left out of line. The guards
 * are exactly the conditions under which the slow path would have bumped
 * anyway: a head block with room, no free list of either kind on this arena,
 * and stats off. */
/* The caller below has already rounded n, already proven this size class has
 * nothing to recycle and already tested the stats flag -- so when its fast path
 * fails, the ONLY reason left is a head block that is absent or full. Re-entering
 * the full routine repeats all of that: round8, the size class, both free lists
 * and two stats branches were 8.6e6 of arena_alloc_slow's 31.1e6 Ir, measured.
 * Inlining the refill instead was tried in 983a5fad and LOST (+38.1e6), because
 * arena_alloc_i is inlined at ~30M sites and stops fitting; this keeps the body
 * the same size and only re-points its tail call. */
static void *arena_alloc_refill(Arena *a, size_t n) {
    size_t k = n >> 3;
    int reusable = (k < TYCHO_NBKT) ? (a->bkt != NULL && a->bkt[k] != NULL)
                                    : (a->lbkt != NULL);
    if (__builtin_expect(!reusable && !g_arena_stats, 1)) {
        size_t cap = n > a->blocksz ? n : a->blocksz;
        HBlock *b = block_get(cap);
        b->owner = a->name ? a->name : "(unlabeled)";   /* who holds it: tycho_arena_owners */
        b->next = a->head;
        a->head = b;
        void *p = (char *)(a->head + 1) + a->head->off;
        a->head->off += n;
        return p;
    }
    return arena_alloc_slow(a, n);
}

static inline void *arena_alloc_i(Arena *a, size_t n) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_alloc();
    n = (n + 7u) & ~(size_t)7u;
    HBlock *h = a->head;
    size_t k = n >> 3;
    /* The slow path reuses a chunk only if THIS size class has one. Testing the
     * bucket table's mere EXISTENCE sent every later allocation in the arena
     * down the slow path, and an arena gets that table the first time anything
     * in it recycles -- which is any arena that has ever grown an array. */
    int reusable = (k < TYCHO_NBKT) ? (a->bkt != NULL && a->bkt[k] != NULL)
                                    : (a->lbkt != NULL);
    if (__builtin_expect(h != NULL && h->off + n <= h->cap
                         && !reusable && !g_arena_stats, 1)) {
        void *p = (char *)(h + 1) + h->off;
        h->off += n;
        return p;
    }
    return arena_alloc_refill(a, n);
}

/* Kept as a real symbol: a corelib shim is compiled standalone by make
 * shim-check and links against this, and only the generated C in THIS
 * translation unit gets the inline form below. */
void *arena_alloc(Arena *a, size_t n) { return arena_alloc_i(a, n); }
#define arena_alloc(a, n) arena_alloc_i((a), (n))

/* Reset for reuse (a loop's scratch arena, each iteration): RETAIN the head
 * block and just rewind it (off=0), releasing only any overflow blocks to the
 * pool. The common case -- a loop body whose per-iteration allocations fit in
 * one block -- then does zero pool traffic per iteration, only a pointer rewind. */
static inline void arena_reset_i(Arena *a) {
    HBlock *b = a->head;
    /* A loop whose body allocated nothing has no state to rewind. This is the
     * common apply/read loop: the scratch arena is passed through a call but
     * never touched. One load decides it: with no block there is no bucket
     * table or free list either (arena_recycle's invariant), and nothing for
     * stats to drop. Testing all four fields after an opaque call -- the call
     * may have written the arena, so each is reloaded -- cost sort_by's merge
     * loop 16% (FRICTION 236). */
    if (!b)
        return;
    if (__builtin_expect(!g_arena_stats && b && b->off == 0 && !b->next &&
                         !a->bkt && !a->lbkt, 1))
        return;
    /* chunks live in blocks we're about to rewind/pool, so drop every free-list.
     * Keep the bucket table itself (the arena is being reused) -- just clear its
     * entries; only recycling arenas ever allocated one, so this is skipped wholesale
     * for the common non-recycling scratch arena. */
    if (a->bkt) for (int i = 0; i < TYCHO_NBKT; i++) a->bkt[i] = NULL;
    if (a->lbkt) for (int i = 0; i < TYCHO_NLCLS; i++) a->lbkt[i] = NULL;
    if (!b) return;
    if (g_arena_stats) st_drop_live(a);   /* head rewound + overflow pooled: whole chain's live goes to 0 */
    block_release_chain(b->next);   /* overflow blocks -> pool */
    b->next = NULL;
    b->off = 0;                     /* keep & reuse the head block */
}
/* Kept as a real symbol for separately compiled shims; generated C gets the
 * inline form through the macro below. */
void arena_reset(Arena *a) { arena_reset_i(a); }
#define arena_reset(a) arena_reset_i((a))

/* Release the arena entirely (scope/call end): all blocks go to the pool. */
/* Split hot/cold on purpose. arena_free runs at EVERY scope exit, and merely
 * MENTIONING st_now_ns() in its body cost 1.7x on bench/binary_trees (511ms vs
 * 302ms) even with g_arena_stats off and the clock never called -- a call in the
 * body is enough to change how this function is compiled into its callers. The
 * pointer work lives in arena_free_hot; the clock lives only in the cold half. */
static inline void arena_free_hot(Arena *a) {
    if (a->bkt) { free(a->bkt); a->bkt = NULL; }   /* release the lazily-allocated tables */
    if (a->lbkt) { free(a->lbkt); a->lbkt = NULL; }
    block_release_chain_os(a->head, a->blocksz);
    a->head = NULL;
}

__attribute__((noinline)) static void arena_free_stats(Arena *a) {
    /* An arena with nothing to release (most per-statement scratch arenas) is
     * counted but not timed: two clock reads per empty scope were most of what
     * stats mode cost a single thread (FRICTION 234). */
    if (!a->head && !a->bkt && !a->lbkt) {
        st_tl.arena_free_noop++;
        return;
    }
    uint64_t t_td = st_now_ns();
    /* Count a TEARDOWN, not a call. A waited task's root is freed twice by
     * design -- eagerly at the wait, then again by the scope-exit
     * tycho_task_finish, which the runtime documents as a no-op because
     * head/bkt/lbkt are already NULL. Counting the call made "arenas
     * created" and "arenas freed" disagree by one per waited task: a two-task
     * program reported 11 created and 13 freed, which reads as a leak in the
     * one report whose job is to show there is not one.
     *
     * "Released something" is the honest predicate: it is false for the
     * redundant free, and also for an arena created and never allocated into
     * -- which is a real arena whose teardown genuinely does nothing, so the
     * two figures can differ for that reason and it is information, not an
     * artefact. The redundant calls are reported separately rather than
     * hidden. */
    st_tl.arena_frees++;
    st_drop_live(a);
    arena_free_hot(a);
    st_tl.ns_teardown += (size_t)(st_now_ns() - t_td);
}

/* Release the arena entirely (scope/call end): all blocks go to the pool. */
void arena_free(Arena *a) {
    if (g_arena_stats) { arena_free_stats(a); return; }
    arena_free_hot(a);
}

/* The mirror of arena_child_i: 6.3M of the 7.2M arena_free calls compiling
 * compiler/main.ty are on a per-statement scratch arena that was never
 * allocated into, so there is nothing to release and the whole 16.7 Ir is call
 * overhead. With no head block there are no chunks, hence no free lists -- they
 * are cleared anyway so the struct is left exactly as arena_free_hot leaves it. */
static inline void arena_free_i(Arena *a) {
    if (__builtin_expect(a->head == NULL && a->bkt == NULL && a->lbkt == NULL && !g_arena_stats, 1))
        return;
    arena_free(a);
}
#define arena_free(a) arena_free_i((a))

/* ---- tasks (CC-1: `spawn f(args)` / `wait(t)`) --------------------------
 * A task is one OS thread running one tycho function call against a private
 * arena tree rooted at `root`. The thread boundary is tycho's existing call
 * convention: arguments are deep-copied INTO root before the thread starts
 * (the generated spawn site does this), the function's return value lands in
 * root (root is passed as the callee's _parent), and wait() deep-copies the
 * result OUT into the waiting scope's arena before freeing the whole tree.
 * After copy-in, spawner and task share zero bytes -- no locks needed beyond
 * the ones inside pthread create/join. */
typedef struct { pthread_t th; Arena root; void *ret; int done; } HTask;

static HTask *tycho_task_new(void) {
    HTask *t = (HTask *)malloc(sizeof(HTask));
    if (!t) tycho_oom();
    t->root = arena_new(0);
    t->ret = NULL;
    t->done = 0;
    return t;
}

/* Free this thread's block pool back to the OS. Called as the LAST thing a
 * spawned thread does: blocks its scopes released into the thread-local pool
 * would otherwise become unreachable when the thread (and its TLS) dies.
 * Blocks still owned by the task's root tree are NOT in the pool -- they're
 * freed later by wait() on the waiting thread, into that thread's pool. */
static void tycho_pool_flush(void) {   /* a task's thread is ending */
    st_tl_flush();
    while (g_block_pool) {
        HBlock *b = g_block_pool; g_block_pool = b->next;
        block_free_os(b);
    }
}

/* Bounded concurrency: `spawn` (and each parallel-for chunk) is a 1:1 OS thread,
 * so `spawn` in a loop without joining is an unbounded thread fork-bomb that
 * exhausts the host. Cap the number of CONCURRENTLY-LIVE tasks (started but not
 * yet joined) and fail closed past it. This is a hard ceiling, not a pool: every
 * admitted task still gets its own thread and runs immediately, so a task that
 * blocks on a channel waiting for another task never starves (no queueing). Only
 * a genuine runaway aborts. Default 1024; TYCHO_MAX_TASKS overrides. */
static _Atomic tycho_int g_live_tasks = 0;
static tycho_int tycho_max_tasks(void) {
    static tycho_int m = 0;   /* benign race: every thread computes the same value */
    if (m == 0) { const char *e = getenv("TYCHO_MAX_TASKS"); m = (e && *e && atol(e) >= 1) ? atol(e) : 1024; }
    return m;
}

/* per-thread stack bounds for the overflow guard (see the guard section) */
static void *tycho_task_trampoline(void *p) {
    typedef struct { void *(*fn)(void *); void *arg; } TaskStart;
    TaskStart *start = (TaskStart *)p;
    tycho_stack_guard_thread_init(0);   /* per-thread bounds + altstack (POSIX); no-op (Windows) */
    void *r = start->fn(start->arg);
    tycho_stack_guard_thread_fini();   /* ASan: clear before thread destroy (POSIX); no-op (Windows) */
    return r;
}

static void tycho_task_start(HTask *t, void *(*fn)(void *), void *arg) {
    if (atomic_fetch_add(&g_live_tasks, 1) + 1 > tycho_max_tasks()) {
        atomic_fetch_sub(&g_live_tasks, 1);
        fprintf(stderr, "tycho: too many concurrent tasks (max %" TY_PRId "); raise TYCHO_MAX_TASKS to override\n", tycho_max_tasks());
        TYCHO_EXIT();
    }
    /* The trampoline installs THIS thread's stack bounds and alternate stack
     * (both per-thread), so deep recursion inside a spawned task fails closed
     * under the same guard as the main thread. The
     * start struct lives in the task's root arena (bump alloc, freed with the
     * tree at tycho_task_free): a heap malloc/free per spawn would be a real
     * cost on spawn-bound workloads (parallel-for), and a stack local would
     * race -- the child may read it after this frame is gone. */
    typedef struct { void *(*fn)(void *); void *arg; } TaskStart;
    TaskStart *start = (TaskStart *)arena_alloc(&t->root, sizeof *start);
    start->fn = fn; start->arg = arg;
    if (pthread_create(&t->th, NULL, tycho_task_trampoline, start) != 0) {
        atomic_fetch_sub(&g_live_tasks, 1);
        fprintf(stderr, "tycho: spawn failed (cannot create thread)\n");
        TYCHO_EXIT();
    }
}

/* CC-2 affine backstop: a named task's handle struct stays alive until its
 * variable's scope exit (tycho_task_finish below frees it), so a second wait
 * lands HERE on done==1 and dies loudly -- a defined error, never a freed
 * read or a double pthread_join (UB). */
static void tycho_task_join(HTask *t) {
    if (t->done) { fprintf(stderr, "tycho: task already waited\n"); TYCHO_EXIT(); }
    pthread_join(t->th, NULL);
    t->done = 1;
    atomic_fetch_sub(&g_live_tasks, 1);   /* reaped: free a slot under the spawn cap */
}

static void tycho_task_free(HTask *t) { arena_free(&t->root); free(t); }

/* CC-2 implicit join, emitted by the compiler at every scope exit (block end,
 * break/continue, early return, proc end) for each task variable dying there:
 * join if never waited, then release everything. arena_free on an already-
 * freed root is a no-op (head/bkt/lbkt are NULLed), so a waited task --
 * whose tree was reclaimed eagerly at the wait -- just frees its handle. */
static void tycho_task_finish(HTask *t) {
    if (!t->done) { pthread_join(t->th, NULL); t->done = 1; atomic_fetch_sub(&g_live_tasks, 1); }   /* reap an un-waited task: free its cap slot */
    arena_free(&t->root);
    free(t);
}

static void *ty_aligned_alloc64(size_t n) {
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
static void ty_aligned_free64(void *aligned) {
#ifdef _WIN32
    free((void *)((uintptr_t *)aligned)[-1]);
#else
    free(aligned);
#endif
}

typedef struct __attribute__((aligned(64))) {
    _Atomic tycho_int seq;     /* Vyukov sequence: ==pos -> sender may claim; ==pos+1 -> receiver may */
    tycho_int  pos;            /* the claim ticket, stashed between claim and commit (cell-exclusive) */
    void *val;
    Arena arena;          /* payload bytes live here from send-copy until the cell is reused */
} HCell;                  /* line-aligned: a consumer's seq store on cell k must not contend with
                           * the producer touching cell k+1 through a straddled line */

typedef struct {
    HCell *cells;
    tycho_int   cap;                    /* power of two >= requested capacity */
    /* enq and deq each get their own cache line (Vyukov's original layout):
     * the producer CASes enq while every consumer CASes deq -- packed together
     * they false-share one line and the ping-pong throttles BOTH sides,
     * worst exactly when the ring runs near-empty (consumers outpace the
     * producer) or near-full. */
    char _pad0[64];
    _Atomic tycho_int enq;              /* next send ticket */
    char _pad1[64];
    _Atomic tycho_int deq;              /* next recv ticket */
    char _pad2[64];
    _Atomic int  closed;
    _Atomic int  waiters;          /* parked threads; >0 makes publishers take the wake slow path */
    pthread_mutex_t mu;            /* parking only -- never held on the data path */
    pthread_cond_t  cv;
} HChan;

static HChan *tycho_chan_new(tycho_int cap) {
    if (cap < 1) { fprintf(stderr, "tycho: channel capacity must be >= 1\n"); TYCHO_EXIT(); }
    /* Minimum ring size 2: with one cell the published state (seq == pos+1)
     * and the recycled next-lap state (seq == pos+cap) are the same value, so
     * a second send claims the cell before the receiver takes the first value
     * (freeing its payload) and the receiver waits forever. Vyukov's queue
     * requires buffer_size >= 2 for exactly this reason. */
    const size_t max_cells = (size_t)-1 / sizeof(HCell);
    if ((uint64_t)cap > max_cells) {
        fprintf(stderr, "tycho: channel capacity too large\n"); TYCHO_EXIT();
    }
    tycho_int c2 = 2;
    while (c2 < cap) {
        if (c2 > INT64_MAX / 2 || (uint64_t)c2 > max_cells / 2) {
            fprintf(stderr, "tycho: channel capacity too large\n"); TYCHO_EXIT();
        }
        c2 *= 2;
    }
    HChan *ch = (HChan *)malloc(sizeof(HChan));
    if (!ch) tycho_oom();
    ch->cells = (HCell *)ty_aligned_alloc64((size_t)c2 * sizeof(HCell));
    if (!ch->cells) tycho_oom();
    for (tycho_int i = 0; i < c2; i++) {
        atomic_store_explicit(&ch->cells[i].seq, i, memory_order_relaxed);
        ch->cells[i].pos = 0;
        ch->cells[i].val = NULL;
        ch->cells[i].arena = arena_new(0);
    }
    ch->cap = c2;
    atomic_store_explicit(&ch->enq, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->deq, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->closed, 0, memory_order_relaxed);
    atomic_store_explicit(&ch->waiters, 0, memory_order_relaxed);
    pthread_mutex_init(&ch->mu, NULL);
    pthread_cond_init(&ch->cv, NULL);
    return ch;
}

static void tycho_chan_park(HChan *ch) {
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

static void tycho_chan_wake(HChan *ch) {        /* publisher slow path: only when someone is parked */
    if (atomic_load_explicit(&ch->waiters, memory_order_relaxed) > 0) {
        pthread_mutex_lock(&ch->mu);
        pthread_cond_signal(&ch->cv);          /* ONE waiter: a commit publishes one cell, so waking
                                                * all N is a thundering herd (N-1 respin + repark per
                                                * item). close() still broadcasts. The timed park
                                                * (1ms) self-heals any wake the signal/park race drops. */
        pthread_mutex_unlock(&ch->mu);
    }
}

/* Claim a send cell: spins, escalates, parks; dies on a closed channel. The
 * returned cell is EXCLUSIVE until tycho_chan_send_commit -- the caller copies
 * the payload into c->arena (already recycled here) with no lock held. */
static HCell *tycho_chan_send_cell(HChan *ch) {
    tycho_int pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
    int spins = 0;
    for (;;) {
        HCell *c = &ch->cells[pos & (ch->cap - 1)];
        tycho_int d = atomic_load_explicit(&c->seq, memory_order_acquire) - pos;
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->enq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                if (atomic_load_explicit(&ch->closed, memory_order_acquire)) {
                    fprintf(stderr, "tycho: send on a closed channel\n"); TYCHO_EXIT();
                }
                arena_free(&c->arena);          /* recycle the previous payload's bytes */
                c->pos = pos;
                return c;
            }
            /* CAS failure reloaded pos; retry */
        } else if (d < 0) {                     /* full */
            if (atomic_load_explicit(&ch->closed, memory_order_acquire)) {
                fprintf(stderr, "tycho: send on a closed channel\n"); TYCHO_EXIT();
            }
            if (++spins < 256) { /* tight spin */ }
            else if (spins < 512) sched_yield();
            else { tycho_chan_park(ch); spins = 0; }
            pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
        } else {
            pos = atomic_load_explicit(&ch->enq, memory_order_relaxed);
        }
    }
}

static void tycho_chan_send_commit(HChan *ch, HCell *c, void *val) {
    c->val = val;
    atomic_store_explicit(&c->seq, c->pos + 1, memory_order_release);   /* publish to receivers */
    tycho_chan_wake(ch);
}

/* Claim the next ready cell, or NULL once the channel is closed AND drained
 * (no committed value at deq and nothing in flight: enq == deq). The cell is
 * exclusive until tycho_chan_recv_commit -- copy the value out first. */
static HCell *tycho_chan_recv_cell(HChan *ch) {
    tycho_int pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
    int spins = 0;
    for (;;) {
        HCell *c = &ch->cells[pos & (ch->cap - 1)];
        tycho_int d = atomic_load_explicit(&c->seq, memory_order_acquire) - (pos + 1);
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->deq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                c->pos = pos;
                return c;
            }
        } else if (d < 0) {                     /* nothing committed at pos */
            if (atomic_load_explicit(&ch->closed, memory_order_acquire)
                && atomic_load_explicit(&ch->enq, memory_order_acquire) == pos)
                return NULL;                    /* closed + drained */
            if (++spins < 256) { /* tight spin */ }
            else if (spins < 512) sched_yield();
            else { tycho_chan_park(ch); spins = 0; }
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        } else {
            pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
        }
    }
}

static void tycho_chan_recv_commit(HChan *ch, HCell *c) {
    atomic_store_explicit(&c->seq, c->pos + ch->cap, memory_order_release);   /* recycle to senders */
    tycho_chan_wake(ch);
}

/* Non-blocking receive for `select`: 1 = got a cell (commit it after the
 * copy-out), 0 = open but empty right now, 2 = closed and drained. */
static int tycho_chan_try_recv(HChan *ch, HCell **out) {
    tycho_int pos = atomic_load_explicit(&ch->deq, memory_order_relaxed);
    for (;;) {
        HCell *c = &ch->cells[pos & (ch->cap - 1)];
        tycho_int d = atomic_load_explicit(&c->seq, memory_order_acquire) - (pos + 1);
        if (d == 0) {
            if (atomic_compare_exchange_weak_explicit(&ch->deq, &pos, pos + 1,
                                                      memory_order_relaxed, memory_order_relaxed)) {
                c->pos = pos;
                *out = c;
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

/* select's wait ladder when every arm is open-but-empty: tight retries, then
 * yields, then a bounded sleep -- a select cannot park on N condvars, so this
 * caps both the idle CPU burn and the worst-case wake latency (~50us). */
static void tycho_select_pause(int *spins) {
    (*spins)++;
    if (*spins < 64) return;
    if (*spins < 256) { sched_yield(); return; }
    struct timespec ts = { 0, 50000 };
    nanosleep(&ts, NULL);
}

static void tycho_chan_close_at(HChan *ch, const char *tycho_sf, int tycho_sl) {
    pthread_mutex_lock(&ch->mu);
    if (atomic_load_explicit(&ch->closed, memory_order_relaxed)) {
        fprintf(stderr, "tycho: channel already closed\n"); TYCHO_EXIT();
    }
    atomic_store_explicit(&ch->closed, 1, memory_order_release);
    pthread_cond_broadcast(&ch->cv);            /* receivers drain then see None; senders die loudly */
    pthread_mutex_unlock(&ch->mu);
}
static TYCHO_UNUSED void tycho_chan_close(HChan *ch) { tycho_chan_close_at(ch, 0, 0); }

static void tycho_chan_free(HChan *ch) {
    for (tycho_int i = 0; i < ch->cap; i++) arena_free(&ch->cells[i].arena);
    ty_aligned_free64(ch->cells);
    pthread_mutex_destroy(&ch->mu);
    pthread_cond_destroy(&ch->cv);
    free(ch);
}

/* CC-3 parallel for: how many chunk tasks to fan out. TYCHO_THREADS overrides
 * (useful for benchmarks and for pinning tests); otherwise online CPU count.
 * Integer +,* reductions are chunk-count-independent (associative, exact), so
 * results never depend on this value -- float reductions may reassociate. */
static long tycho_ncpu(void) {
    const char *e = getenv("TYCHO_THREADS");
    if (e && *e) { long v = atol(e); if (v >= 1) return v; }
#ifdef _WIN32
    /* Windows has no sysconf; processor count from the system API. */
    return (long)GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? n : 1;
#endif
}

/* Allocate a string with `n` data bytes: an 8-byte length header sits just
 * before the returned pointer (tycho_str_len reads it in O(1)), the data is
 * NUL-terminated, and the pointer is a valid C `char *` (the header is hidden
 * "behind" it, so printf/strcmp/strstr stay unaffected). 8-byte arena alignment
 * keeps the header word aligned. */
static char *tycho_str_alloc(Arena *a, tycho_int n) {
    /* guard a negative/corrupted length: (size_t)(8 + n + 1) would otherwise
     * wrap to a huge request. Lengths are 64-bit, so a positive value can't
     * overflow the size_t computation on a 64-bit host. */
    if (n < 0) {
        fprintf(stderr, "tycho: string length %" TY_PRId " out of range\n", n);
        TYCHO_EXIT();
    }
    char *base = (char *)arena_alloc(a, (size_t)(8 + n + 1));
    *(tycho_int *)base = n;
    char *data = base + 8;
    data[n] = '\0';
    return data;
}

/* O4: a non-escaping slice is a stack TychoStrView with the low pointer bit
 * set. The view carries (parent data, length); no bytes are copied. It is only
 * created for a call argument, so its stack lifetime covers the call. Any
 * retention path calls tycho_str_copy, which materializes a normal string. */
typedef struct { const char *data; tycho_int len; } TychoStrView;
static inline int tycho_str_is_view(const char *s) {
    return ((uintptr_t)s & (uintptr_t)1) != 0;
}
static inline const TychoStrView *tycho_str_view_of(const char *s) {
    return (const TychoStrView *)((uintptr_t)s & ~(uintptr_t)1);
}
static inline const char *tycho_str_data(const char *s) {
    return tycho_str_is_view(s) ? tycho_str_view_of(s)->data : s;
}

/* The short move every string builder here uses: at these sizes -- and a
 * compiler's pieces are almost all under 16 bytes -- the call into glibc's AVX
 * memcpy costs more than the move. The 8- and 4-byte forms OVERLAP their halves
 * rather than reading past the end, so nothing outside [s, s+n) is touched. */
static inline void tycho_mcpy(char *d, const char *s, tycho_int n) {
    if (n >= 8) {
        if (n <= 16) {
            uint64_t h, t;
            memcpy(&h, s, 8); memcpy(&t, s + n - 8, 8);
            memcpy(d, &h, 8); memcpy(d + n - 8, &t, 8);
            return;
        }
    } else if (n >= 4) {
        uint32_t h, t;
        memcpy(&h, s, 4); memcpy(&t, s + n - 4, 4);
        memcpy(d, &h, 4); memcpy(d + n - 4, &t, 4);
        return;
    } else {
        for (tycho_int i = 0; i < n; i++) d[i] = s[i];
        return;
    }
    memcpy(d, s, (size_t)n);
}

tycho_int tycho_str_len(const char *s);
char *tycho_str_copy(Arena *a, const char *s);

char *tycho_str_concat(Arena *a, const char *x, const char *y) {
    const char *xd = tycho_str_data(x), *yd = tycho_str_data(y);
    tycho_int lx = tycho_str_len(x), ly = tycho_str_len(y);
    char *r = tycho_str_alloc(a, lx + ly);
    tycho_mcpy(r, xd, lx);
    tycho_mcpy(r + lx, yd, ly);
    return r;
}

/* Multi-piece concat: the compiler flattens an all-string `a + b + c [+ d [+ e]]`
 * chain to ONE of these instead of N-2 chained tycho_str_concat calls, so a
 * k-piece concat does ONE allocation + one copy per piece (no throwaway
 * intermediates, no re-copying the growing prefix). */
#define TYCHO_SLEN(s) tycho_str_len(s)
char *tycho_str_concat3(Arena *a, const char *s0, const char *s1, const char *s2) {
    tycho_int n0 = TYCHO_SLEN(s0), n1 = TYCHO_SLEN(s1), n2 = TYCHO_SLEN(s2);
    const char *d0 = tycho_str_data(s0), *d1 = tycho_str_data(s1), *d2 = tycho_str_data(s2);
    char *r = tycho_str_alloc(a, n0 + n1 + n2), *p = r;
    tycho_mcpy(p, d0, n0); p += n0; tycho_mcpy(p, d1, n1); p += n1; tycho_mcpy(p, d2, n2);
    return r;
}
char *tycho_str_concat4(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3) {
    tycho_int n0 = TYCHO_SLEN(s0), n1 = TYCHO_SLEN(s1), n2 = TYCHO_SLEN(s2), n3 = TYCHO_SLEN(s3);
    const char *d0 = tycho_str_data(s0), *d1 = tycho_str_data(s1), *d2 = tycho_str_data(s2), *d3 = tycho_str_data(s3);
    char *r = tycho_str_alloc(a, n0 + n1 + n2 + n3), *p = r;
    tycho_mcpy(p, d0, n0); p += n0; tycho_mcpy(p, d1, n1); p += n1; tycho_mcpy(p, d2, n2); p += n2; tycho_mcpy(p, d3, n3);
    return r;
}
char *tycho_str_concat5(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3, const char *s4) {
    tycho_int n0 = TYCHO_SLEN(s0), n1 = TYCHO_SLEN(s1), n2 = TYCHO_SLEN(s2), n3 = TYCHO_SLEN(s3), n4 = TYCHO_SLEN(s4);
    const char *d0 = tycho_str_data(s0), *d1 = tycho_str_data(s1), *d2 = tycho_str_data(s2), *d3 = tycho_str_data(s3), *d4 = tycho_str_data(s4);
    char *r = tycho_str_alloc(a, n0 + n1 + n2 + n3 + n4), *p = r;
    tycho_mcpy(p, d0, n0); p += n0; tycho_mcpy(p, d1, n1); p += n1; tycho_mcpy(p, d2, n2); p += n2; tycho_mcpy(p, d3, n3); p += n3; tycho_mcpy(p, d4, n4);
    return r;
}
char *tycho_str_concat6(Arena *a, const char *s0, const char *s1, const char *s2, const char *s3, const char *s4, const char *s5) {
    tycho_int n0 = TYCHO_SLEN(s0), n1 = TYCHO_SLEN(s1), n2 = TYCHO_SLEN(s2), n3 = TYCHO_SLEN(s3), n4 = TYCHO_SLEN(s4), n5 = TYCHO_SLEN(s5);
    const char *d0 = tycho_str_data(s0), *d1 = tycho_str_data(s1), *d2 = tycho_str_data(s2), *d3 = tycho_str_data(s3), *d4 = tycho_str_data(s4), *d5 = tycho_str_data(s5);
    char *r = tycho_str_alloc(a, n0 + n1 + n2 + n3 + n4 + n5), *p = r;
    tycho_mcpy(p, d0, n0); p += n0; tycho_mcpy(p, d1, n1); p += n1; tycho_mcpy(p, d2, n2); p += n2; tycho_mcpy(p, d3, n3); p += n3; tycho_mcpy(p, d4, n4); p += n4; tycho_mcpy(p, d5, n5);
    return r;
}

/* Append state belongs to a binding, not the string representation. Generated
 * inout calls forward that binding's state; projections without persistent
 * metadata use fresh per-call state. Fresh state MUST copy on first append:
 * incoming storage may still be borrowed. Only buffers grown by THIS state
 * may be mutated. Rebinding invalidates capacity by pointer identity; nested
 * calls share state, and length always comes from the current header. */
typedef struct { char *data; tycho_int cap; } TychoStrAppend;

static tycho_int tycho_str_append_room(Arena *a, char **s, TychoStrAppend *st, tycho_int extra) {
    tycho_int len = tycho_str_len(*s);
    if (len < 0 || extra < 0 || len > INT64_MAX - extra - 1) tycho_oom();
    tycho_int need = len + extra + 1;
    size_t limit = SIZE_MAX - 8u;
    if ((uint64_t)need > (uint64_t)limit) tycho_oom();
    tycho_int cap = st->data == *s ? st->cap : 0;
    if (need > cap) {
        tycho_int nc = cap ? cap : 16;
        while (nc < need) {
            if (nc > INT64_MAX / 2 || (uint64_t)nc > (uint64_t)limit / 2) {
                nc = need;
                break;
            }
            nc *= 2;
        }
        char *nb = (char *)arena_alloc(a, (size_t)nc + 8u) + 8;
        memcpy(nb, tycho_str_data(*s), (size_t)len);   /* the old buffer remains live for self-append */
        *s = nb;
        st->data = nb;
        st->cap = nc;
    }
    return len;
}

/* Geometric growth in the binding's owner arena. memmove handles s = s + s;
 * on growth the operand still points at the old, live arena allocation. */
void tycho_str_append(Arena *a, char **s, TychoStrAppend *st, const char *e) {
    tycho_int el = tycho_str_len(e);
    const char *ed = tycho_str_data(e);
    tycho_int len = tycho_str_append_room(a, s, st, el);
    memmove(*s + len, ed, (size_t)el);
    len += el;
    (*s)[len] = '\0';
    ((tycho_int *)*s)[-1] = len;
}

/* string + char: one-byte append, no strlen/snprintf. `c` is a byte carried in
 * a tycho_int (Tycho's char type). New buffer lives in arena `a` (cf. tycho_str_concat). */
char *tycho_str_concat_char(Arena *a, const char *x, tycho_int c) {
    tycho_int lx = tycho_str_len(x);   /* header length: byte-safe */
    const char *xd = tycho_str_data(x);
    char *r = tycho_str_alloc(a, lx + 1);
    memcpy(r, xd, (size_t)lx);
    r[lx] = (char)c;
    return r;
}

/* In-place one-byte append for the accumulator `acc = acc + c` where c is a
 * char. Same uniqueness/geometric-growth contract as tycho_str_append. */
void tycho_str_append_char(Arena *a, char **s, TychoStrAppend *st, tycho_int c) {
    tycho_int len = tycho_str_append_room(a, s, st, 1);
    (*s)[len++] = (char)c;
    (*s)[len] = '\0';
    ((tycho_int *)*s)[-1] = len;
}

static const struct { tycho_int n; char z[8]; } ty_str_empty = { 0, { 0 } };

/* value-semantic copy of a string into arena `a`. Used when a bare string
 * variable is returned or assigned to an outer scope: the variable is only
 * a pointer into a scope about to be freed, so the bytes must be copied
 * into the destination arena to survive (cf. tycho_arr_int_copy). */
/* Short strings copy inline. A compiler copies names, keywords and operators by
 * the million and they are almost all under 16 bytes, where the call into the
 * AVX memcpy costs more than the move. The 8- and 4-byte forms OVERLAP their
 * two halves rather than reading past the end, so nothing outside [s, s+n) is
 * touched. */
#define TYCHO_INTERN_MAX 1024
static char *tycho_intern_tab[TYCHO_INTERN_MAX];
static int tycho_intern_n;
/* The table is process-global, but string-map keys are inserted from spawned
 * tasks. Serialize lookup+insert: the interned bytes are immortal, so the
 * pointer remains valid after unlock. */
static pthread_mutex_t tycho_intern_mu = PTHREAD_MUTEX_INITIALIZER;
char *tycho_str_intern(char *s);
char *tycho_str_intern_copy(Arena *a, char *s) {
    if (tycho_str_is_view(s)) s = tycho_str_copy(a, s);
    if (((const tycho_int *)s)[-1] < 0) return s;
    char *r = tycho_str_intern(s);
    return r == s ? tycho_str_copy(a, s) : r;
}

char *tycho_str_intern(char *s) {
    if (!s || tycho_str_is_view(s)) return s;
    tycho_int raw = ((const tycho_int *)s)[-1];
    if (raw < 0) return s;
    tycho_int n = raw;
    if (n <= 0 || n > 4096) return s;
    uint64_t h = 1469598103934665603ULL;
    for (tycho_int i = 0; i < n; i++) { h ^= (unsigned char)s[i]; h *= 1099511628211ULL; }
    unsigned slot = (unsigned)(h & (TYCHO_INTERN_MAX - 1));
    pthread_mutex_lock(&tycho_intern_mu);
    for (int probe = 0; probe < 16; probe++) {
        char *e = tycho_intern_tab[(slot + probe) & (TYCHO_INTERN_MAX - 1)];
        if (!e) break;
        if (tycho_str_len(e) == n && memcmp(e, s, (size_t)n) == 0) {
            pthread_mutex_unlock(&tycho_intern_mu);
            return e;
        }
    }
    if (tycho_intern_n >= TYCHO_INTERN_MAX) {
        pthread_mutex_unlock(&tycho_intern_mu);
        return s;
    }
    char *p = (char *)malloc((size_t)(8 + n + 1));
    if (!p) {
        pthread_mutex_unlock(&tycho_intern_mu);
        return s;
    }
    *(tycho_int *)p = ~n;
    memcpy(p + 8, s, (size_t)n); p[8 + n] = 0;
    char *r = p + 8;
    int inserted = 0;
    for (int probe = 0; probe < 16; probe++) {
        unsigned ix = (slot + probe) & (TYCHO_INTERN_MAX - 1);
        if (!tycho_intern_tab[ix]) { tycho_intern_tab[ix] = r; tycho_intern_n++; inserted = 1; break; }
    }
    if (!inserted) { free(p); r = s; }   /* collision window full: skip interning */
    pthread_mutex_unlock(&tycho_intern_mu);
    return r;
}

char *tycho_str_copy(Arena *a, const char *s) {
    /* A C-zero composite (notably a map-miss `(V){0}` default or a slotptr-inserted
     * zero) carries NULL string members; NULL is the empty string here, sharing the
     * immortal object exactly as a zero-length copy does below -- the same fail-open
     * shape tycho_str_recycle already accepts. Without this, copying a missing
     * composite map value dereferences NULL reading the length header. */
    if (!s) return (char *)ty_str_empty.z;
    if (tycho_str_is_view(s)) {
        tycho_int vn = tycho_str_view_of(s)->len;
        const char *vd = tycho_str_view_of(s)->data;
        if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
        char *vr = tycho_str_alloc(a, vn);
        if (vn > 0) tycho_mcpy(vr, vd, vn);
        return vr;
    }
    tycho_int raw = ((const tycho_int *)s)[-1];
    if (raw < 0) return (char *)s;   /* immortal literal: immutable, so sharing is value-identical */
    tycho_int n = raw;   /* header length: a value-semantic copy of a Tycho string preserves every byte */
    /* 87% of the 13.5M copies compiling compiler/main.ty are <= 7 bytes (measured),
     * where tycho_mcpy's branch tree costs more than the move. A string sits in
     * round8(8 + n + 1) bytes -- exactly 16 here -- so 8 data bytes are addressable
     * at BOTH ends; the slack past n stays inside the same allocation. Widening it
     * to n <= 16 measured 12.2e6 Ir WORSE: the longer body stops callers inlining it. */
    /* 1..7, so the 16.9% that carry NO bytes fall out of the SAME compare rather
     * than costing the short path a branch (844.5e6 Ir this way, 853.8e6 nested). */
    if ((uint64_t)(n - 1) <= 6u) {
        if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
        char *base = (char *)arena_alloc(a, 16u);   /* round8(8 + n + 1), constant for 1 <= n <= 7 */
        *(tycho_int *)base = n;
        char *r = base + 8;
        uint64_t w; memcpy(&w, s, 8); memcpy(r, &w, 8);   /* n <= 7, so the source's own terminator at s[n] rides along */
        return r;
    }
    /* A zero-byte string owns nothing, so it shares one immortal object -- the
     * status an interned literal already has, which is why arena_recycle's
     * arena_owns guard copes with a pointer no arena owns. const on purpose: the
     * in-place writers (tycho_str_append/_append_char) reach an accumulator at
     * fresh append state and grow into their own buffer before any store. */
    if (n == 0) return (char *)ty_str_empty.z;
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    char *r = tycho_str_alloc(a, n);
    tycho_mcpy(r, s, n);
    return r;
}

/* Ingest a bare C string (NO length header — getenv, argv, a C-library return)
 * into a length-headered Tycho string. strlen-bounded, because a C string ends at
 * its first NUL by definition. Use this at every boundary where foreign bytes
 * enter Tycho's string world; tycho_str_copy above is for Tycho strings only. */
char *tycho_str_from_c(Arena *a, const char *s) {
    size_t n = strlen(s);
    char *r = tycho_str_alloc(a, (tycho_int)n);
    memcpy(r, s, n);
    return r;
}

/* FFI: copy a C-owned (ptr,len) byte buffer returned by an extern into an arena
 * `bytes` value (same length-headered repr as string), then free() the C buffer.
 * Out-param-shim convention: the extern malloc's *out, Tycho copies + frees it.
 * NULL/empty -> a zero-length bytes. Length-carried, so interior 0x00 is fine. */
char *tycho_bytes_from_c(Arena *a, unsigned char *p, tycho_int n) {
    if (n < 0) n = 0;
    char *r = tycho_str_alloc(a, p ? n : 0);
    if (p) { if (n > 0) memcpy(r, p, (size_t)n); free(p); }
    return r;
}

/* A string literal: a statically initialised, length-headered object, so there
 * is no runtime work and nothing to synchronise. It replaced a lazily interned
 * function-local static, which two `parallel for` workers reaching the same
 * literal published with no ordering. `sizeof s` is the exact decoded length + 1
 * -- the lexer refuses \0 and \xNN -- and the 8-byte header lands immediately
 * before the data pointer, the layout tycho_str_alloc gives every string. */
#define TYCHO_LIT(s) (__extension__ ({ \
    static const struct { \
        tycho_int n; \
        char b[sizeof s]; \
    } _l = { ~(tycho_int)(sizeof s - 1), s }; \
    (char *)_l.b; \
}))

void tycho_print(const char *s) { fputs(s, stdout); }   /* bare C string: codegen newline, FFI read-once borrow */
void tycho_print_s(const char *s) { fwrite(tycho_str_data(s), 1, (size_t)tycho_str_len(s), stdout); }   /* a Tycho string: all bytes, incl. interior NUL */
void tycho_eprint(const char *s) { fputs(s, stderr); }   /* non-fatal stderr write (warnings) */

/* --- string builtins ------------------------------------------------------
 * Strings are NUL-terminated byte buffers (char *). len/index are byte-
 * oriented. substr returns a fresh copy in the target arena (value
 * semantics, like everything else); its range is clamped Python-style. */

tycho_int tycho_str_len(const char *s) {
    if (tycho_str_is_view(s)) return tycho_str_view_of(s)->len;
    tycho_int n = ((const tycho_int *)s)[-1];
    return n < 0 ? ~n : n;   /* a negative header is an immortal literal */
}

/* Build a view of [start, end); bounds are clamped exactly as
 * tycho_str_substr. The parent may itself be a view. Returning the struct lets
 * codegen put it in a block-scope compound literal whose address is valid for
 * the whole call expression (a statement-expression local would die first). */
TychoStrView tycho_str_view_make(const char *s, tycho_int start, tycho_int end) {
    const char *d = tycho_str_data(s);
    tycho_int n = tycho_str_len(s);
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (end < start) end = start;
    TychoStrView v = { d + start, end - start };
    return v;
}
TychoStrView tycho_str_view_make_auto(const char *s, tycho_int start) {
    return tycho_str_view_make(s, start, tycho_str_len(s));
}
/* The arena owns the 16-byte view; its lifetime covers the synchronous call.
 * No payload bytes are copied. A retention path materializes the string. */
char *tycho_str_view_alloc(Arena *a, const char *s, tycho_int start, tycho_int end) {
    TychoStrView *v = (TychoStrView *)arena_alloc(a, sizeof(TychoStrView));
    *v = tycho_str_view_make(s, start, end);
    return (char *)((uintptr_t)v | (uintptr_t)1);
}
char *tycho_str_view_alloc_auto(Arena *a, const char *s, tycho_int start) {
    TychoStrView *v = (TychoStrView *)arena_alloc(a, sizeof(TychoStrView));
    *v = tycho_str_view_make_auto(s, start);
    return (char *)((uintptr_t)v | (uintptr_t)1);
}
void tycho_str_view_init(TychoStrView *v, const char *s, tycho_int start, tycho_int end) {
    *v = tycho_str_view_make(s, start, end);
}

/* FFI boundary: a C char* must be NUL-terminated, which a slice is not. A
 * normal Tycho string already is; a view is materialized in the call arena. */
char *tycho_str_cstr(Arena *a, const char *s) {
    return tycho_str_is_view(s) ? tycho_str_copy(a, s) : (char *)s;
}

/* Byte-safe lexicographic compare: -1/0/1, using the length headers (NOT NUL
 * termination) so a string with an interior '\0' (e.g. from read_file of a binary
 * file) compares by its true bytes. Replaces strcmp everywhere a Tycho string is
 * compared (==, !=, <, >, <=, >=, map keys, array equality). */
/* EQUALITY, which is most of what a compiler asks: the lengths settle it
 * without touching the bytes, and unequal lengths are the common case (every
 * `k == "op"` against a keyword of a different size). tycho_str_cmp has to
 * memcmp the common prefix even then, because it must return an ORDER.
 *
 * The short path is inline: a map key compare is two loads and a loop over at
 * most eight bytes, and the exported call made it a function call at every
 * lookup. The >8-byte memcmp stays out of line so the inline body stays small. */
static __attribute__((noinline)) int tycho_str_eq_long(const char *a, const char *b,
                                                       const char *ad, const char *bd,
                                                       tycho_int la) {
    return memcmp(ad + 1, bd + 1, (size_t)(la - 1)) == 0;
}
static inline __attribute__((always_inline)) int tycho_str_eq_i(const char *a, const char *b) {
    /* Byte 0 BEFORE the lengths, mirroring tycho_str_cmp (983a5fad): it settles
     * 75% of a compile's compares off one load pair, while the length headers
     * sit at a negative offset and cost two. Measured: length-first here was
     * 91.1e6 Ir on server/main.ty against 90.2e6 for str_cmp; byte-0-first is
     * what makes str_eq actually beat it. Byte 0 is readable even when empty. */
    const char *ad = tycho_str_data(a), *bd = tycho_str_data(b);
    if (ad[0] != bd[0]) return 0;
    tycho_int la = tycho_str_len(a), lb = tycho_str_len(b);
    if (la != lb) return 0;
    if (la == 0 || a == b) return 1;
    if (la <= 8) {
        for (tycho_int i = 1; i < la; i++) if (ad[i] != bd[i]) return 0;
        return 1;
    }
    return tycho_str_eq_long(a, b, ad, bd, la);
}
int tycho_str_eq(const char *a, const char *b) { return tycho_str_eq_i(a, b); }
#define tycho_str_eq(a, b) tycho_str_eq_i((a), (b))
int tycho_str_cmp(const char *a, const char *b) {
    /* 75% of the 6.3M compares compiling compiler/main.ty are settled by byte 0
     * (measured), and byte 0 is readable even when empty: a NUL there orders an
     * empty string first, the same answer the general path below gives. */
    const char *ad = tycho_str_data(a), *bd = tycho_str_data(b);
    unsigned char c0 = (unsigned char)ad[0], d0 = (unsigned char)bd[0];
    if (c0 != d0) return c0 < d0 ? -1 : 1;
    tycho_int la = tycho_str_len(a), lb = tycho_str_len(b);
    tycho_int n = la < lb ? la : lb;
    /* Same trade as tycho_str_eq above, and it applies to the ORDER too: an
     * order still has to compare the common prefix when the lengths differ, but
     * at these lengths memcmp's own setup costs more than the bytes. Unsigned,
     * because that is how memcmp orders and this must agree with it exactly. */
    if (n <= 8) {
        for (tycho_int i = 1; i < n; i++) {
            unsigned char ca = (unsigned char)ad[i], cb = (unsigned char)bd[i];
            if (ca != cb) return ca < cb ? -1 : 1;
        }
        return la < lb ? -1 : (la > lb ? 1 : 0);
    }
    int c = memcmp(ad + 1, bd + 1, (size_t)(n - 1));
    if (c != 0) return c < 0 ? -1 : 1;
    return la < lb ? -1 : (la > lb ? 1 : 0);
}

static __attribute__((noinline)) void tycho_str_oob_at(tycho_int i, tycho_int n, const char *tycho_sf, int tycho_sl) {
    fprintf(stderr, "tycho: string index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, n);
    TYCHO_EXIT();
}
static TYCHO_UNUSED void tycho_str_oob(tycho_int i, tycho_int n) { tycho_str_oob_at(i, n, 0, 0); }

static TYCHO_UNUSED __attribute__((noinline, cold, noreturn)) void tycho_arr_oob_at(tycho_int i, tycho_int n, const char *tycho_sf, int tycho_sl) {
    fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, n);
    TYCHO_EXIT();
}

/* The hot string byte read. It used to be an out-of-line call whose body held
 * the fprintf/exit slow path, so gcc declined to inline it and every `s[i]` in
 * a parser was a function call. The slow path is now separately out of line and
 * generated C reaches this through the macro below: json_tree parse+fold drops
 * 290.7e6 -> 194.0e6 cycles and 1.286e9 -> 895e6 Ir at the large size. The
 * exported symbols stay real for separately compiled shims. */
static inline __attribute__((always_inline)) tycho_int tycho_str_get_i_at(const char *s, tycho_int i, const char *tycho_sf, int tycho_sl) {
    tycho_int n = tycho_str_len(s);
    if (__builtin_expect(i < 0 || i >= n, 0)) tycho_str_oob_at(i, n, tycho_sf, tycho_sl);
    return (tycho_int)(unsigned char)tycho_str_data(s)[i];   /* unsigned: 0..255, never negative */
}
static TYCHO_UNUSED inline tycho_int tycho_str_get_i(const char *s, tycho_int i) { return tycho_str_get_i_at(s, i, 0, 0); }

tycho_int tycho_str_get_at(const char *s, tycho_int i, const char *tycho_sf, int tycho_sl) { return tycho_str_get_i_at(s, i, tycho_sf, tycho_sl); }
tycho_int tycho_str_get(const char *s, tycho_int i) { return tycho_str_get_at(s, i, 0, 0); }
#define tycho_str_get(s, i) tycho_str_get_i((s), (i))

/* Same bounds-checked byte read, but the caller passes the length — used when the
 * codegen has hoisted strlen(s) into a sidecar for an indexed, never-reassigned
 * string (its length is loop-invariant). Turns an O(n)-per-access bounds check
 * into O(1), so indexing a string in a loop is O(n) not O(n^2). */
static inline __attribute__((always_inline)) tycho_int tycho_str_get_n_i_at(const char *s, tycho_int i, tycho_int n, const char *tycho_sf, int tycho_sl) {
    if (__builtin_expect(i < 0 || i >= n, 0)) tycho_str_oob_at(i, n, tycho_sf, tycho_sl);
    return (tycho_int)(unsigned char)tycho_str_data(s)[i];
}
static TYCHO_UNUSED inline tycho_int tycho_str_get_n_i(const char *s, tycho_int i, tycho_int n) { return tycho_str_get_n_i_at(s, i, n, 0, 0); }
tycho_int tycho_str_get_n_at(const char *s, tycho_int i, tycho_int n, const char *tycho_sf, int tycho_sl) { return tycho_str_get_n_i_at(s, i, n, tycho_sf, tycho_sl); }
tycho_int tycho_str_get_n(const char *s, tycho_int i, tycho_int n) { return tycho_str_get_n_at(s, i, n, 0, 0); }
#define tycho_str_get_n(s, i, n) tycho_str_get_n_i((s), (i), (n))

/* substring [start, end); out-of-range bounds are clamped, not an error */
char *tycho_str_substr(Arena *a, const char *s, tycho_int start, tycho_int end) {
    tycho_int n = tycho_str_len(s);   /* header length: byte-safe */
    const char *sd = tycho_str_data(s);
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (end < start) end = start;
    tycho_int m = end - start;
    char *r = tycho_str_alloc(a, m);
    tycho_mcpy(r, sd + start, m);
    return r;
}

/* byte index of the first occurrence of sub in s, or -1 if absent. Byte-safe:
 * scans by the length headers, not NUL, so interior '\0' bytes are matched. */
tycho_int tycho_str_find(const char *s, const char *sub) {
    const char *sd = tycho_str_data(s), *pd = tycho_str_data(sub);
    tycho_int ls = tycho_str_len(s), lsub = tycho_str_len(sub);
    if (lsub == 0) return 0;
    if (lsub > ls) return -1;
    unsigned char first = (unsigned char)pd[0];
    if (lsub == 1) {
        const char *p = (const char *)memchr(sd, first, (size_t)ls);
        return p ? (tycho_int)(p - sd) : -1;
    }
    tycho_int last = ls - lsub, i = 0;
    for (;;) {
        const char *p = (const char *)memchr(sd + i, first, (size_t)(last - i + 1));
        if (!p) return -1;
        tycho_int at = (tycho_int)(p - sd);
        if (memcmp(sd + at + 1, pd + 1, (size_t)(lsub - 1)) == 0) return at;
        i = at + 1;
    }
}

char *tycho_input(Arena *a) {
    size_t cap = 128, len = 0;
    char *buf = (char *)arena_alloc(a, cap);
    int c;
    fflush(stdout);                          /* flush any prompt first */
    while ((c = getchar()) != EOF && c != '\n') {
        if (len + 1 >= cap) {
            size_t ncap = cap * 2;
            char *nb = (char *)arena_alloc(a, ncap);
            memcpy(nb, buf, len);
            buf = nb;
            cap = ncap;
        }
        buf[len++] = (char)c;
    }
    char *r = tycho_str_alloc(a, (tycho_int)len);
    memcpy(r, buf, len);
    return r;
}

/* read ALL of stdin into one string (the whole source file), newlines and all.
 * Unlike tycho_input (one line, can't tell EOF from a blank line), this is what
 * a source-to-source tool needs: `tychoc-tycho < src.ty > out.c`. */
char *tycho_read_all(Arena *a) {
    size_t cap = 4096, len = 0;
    char *buf = (char *)arena_alloc(a, cap);
    int c;
    while ((c = getchar()) != EOF) {
        if (len + 1 >= cap) {
            size_t ncap = cap * 2;
            char *nb = (char *)arena_alloc(a, ncap);
            memcpy(nb, buf, len);
            buf = nb;
            cap = ncap;
        }
        buf[len++] = (char)c;
    }
    char *r = tycho_str_alloc(a, (tycho_int)len);
    memcpy(r, buf, len);
    return r;
}

/* Test substitution (blood step 3b), env-gated and read once lazily:
 * TYCHO_MEMFS=1 routes tycho_read_file/tycho_write_file, the core:io shim, the
 * list_dir builtin and core:os chmod/temp/cwd/env hooks to one process-local
 * in-memory filesystem. Paths resolve against a virtual cwd (initial /) and
 * are lexically normalised (. and .. and // collapsed); / is the implicit root.
 * Parents must exist like a real filesystem; listings sort lexicographically.
 * Whole-file, ranged and positional writes/reads, dirs, remove, rename, copy,
 * symlink, stat/lstat/mtime/size/same_file, sync, lock, chmod bits and
 * deterministic temp entries under the virtual TMPDIR are covered. No real
 * path is touched; nothing persists across processes. Initial mtimes are 0
 * for determinism and can be changed with set_mtime. Default off.
 * TYCHO_FIXED_CLOCK_NS=<int64>: tycho_clock returns it verbatim, tycho_now
 * returns it / 10^9. Internal runtime timers call clock_gettime directly,
 * never these builtins, so fixing them cannot stall runtime logic. */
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

static pthread_once_t ty_fixed_clock_once = PTHREAD_ONCE_INIT;
static int ty_fixed_clock_on = 0;
static tycho_int ty_fixed_clock_ns = 0;
static void ty_fixed_clock_init(void) {
    const char *e = getenv("TYCHO_FIXED_CLOCK_NS");
    if (!e || !*e) return;
    char *end = NULL;
    long long v = strtoll(e, &end, 10);
    if (end != e) { ty_fixed_clock_on = 1; ty_fixed_clock_ns = (tycho_int)v; }
}
static int ty_fixed_clock(tycho_int *ns) {
    pthread_once(&ty_fixed_clock_once, ty_fixed_clock_init);
    if (!ty_fixed_clock_on) return 0;
    *ns = ty_fixed_clock_ns;
    return 1;
}

/* clock(): monotonic nanoseconds since an arbitrary epoch -- for measuring
 * elapsed time (diffs are meaningful; the absolute value is not). now():
 * wall-clock seconds since the UNIX epoch -- for timestamps. Both return Tycho
 * `int` (C tycho_int, 64-bit), so ns fit for ~292 years. */
tycho_int tycho_clock(void) {
    tycho_int fixed;
    if (ty_fixed_clock(&fixed)) return fixed;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (tycho_int)ts.tv_sec * 1000000000L + (tycho_int)ts.tv_nsec;
}
tycho_int tycho_now(void) {
    tycho_int fixed;
    if (ty_fixed_clock(&fixed)) return fixed / 1000000000L;
    return (tycho_int)time(NULL);
}

/* write_file(path, data): write data's exact bytes (length from the string
 * header, so embedded NULs survive) to path, truncating it. 1 on success, 0 if
 * the file couldn't be opened or the write was short. */
tycho_int tycho_write_file(const char *path, const char *data) {
    if (tycho_memfs_enabled())
        return tycho_memfs_put(path, (const unsigned char *)tycho_str_data(data), tycho_str_len(data)) ? 1 : 0;
    FILE *f = fopen(path, "wb");
    if (!f) return 0;
    tycho_int n = tycho_str_len(data);
    size_t w = fwrite(tycho_str_data(data), 1, (size_t)n, f);
    /* fwrite lands in the stdio buffer; ENOSPC/EIO surface at the FLUSH, which
     * fclose performs. Ignoring its status reported a full disk as a success. */
    int ok = (w == (size_t)n) && ferror(f) == 0;
    if (fclose(f) != 0) ok = 0;
    return ok ? 1 : 0;
}

/* getenv(name): the environment variable's value as a string, or "" if unset. */
char *tycho_getenv(Arena *a, const char *name) {
    const char *v = getenv(name);
    return tycho_str_from_c(a, v ? v : "");   /* env value is a bare C string */
}

/* read_file(path): the whole file as a string, or "" if it can't be opened. */
char *tycho_read_file(Arena *a, const char *path) {
    if (tycho_memfs_enabled()) {
        unsigned char *copy = NULL; tycho_int n = 0;
        if (tycho_memfs_read_file(path, &copy, &n) != TY_MF_OK) return tycho_str_from_c(a, "");
        char *r = tycho_str_alloc(a, n);
        if (n > 0) memcpy(r, copy, (size_t)n);
        free(copy);
        return r;
    }
    FILE *f = fopen(path, "rb");
    if (!f) return tycho_str_from_c(a, "");
    size_t cap = 4096, len = 0;
    char *buf = (char *)arena_alloc(a, cap);
    size_t n;
    while ((n = fread(buf + len, 1, cap - len, f)) > 0) {
        len += n;
        if (len == cap) {
            size_t ncap = cap * 2;
            char *nb = (char *)arena_alloc(a, ncap);
            memcpy(nb, buf, len);
            buf = nb;
            cap = ncap;
        }
    }
    fclose(f);
    char *r = tycho_str_alloc(a, (tycho_int)len);
    memcpy(r, buf, len);
    return r;
}

/* args(): the program's argv as a string array (args()[0] is the program name).
 * The emitted `main` stashes argc/argv here. */
static int    tycho_argc = 0;
static char **tycho_argv = NULL;

/* chr(n): the one-byte string for byte value n (0..255) — the inverse of the
 * `s[i] -> int` byte read. A value outside 0..255 is a program error and aborts
 * cleanly (like a bad index), rather than silently masking to a byte. n==0 is a
 * real NUL byte, one byte tycho_int: strings are byte-safe. */
char *tycho_chr_at(Arena *a, tycho_int n, const char *tycho_sf, int tycho_sl) {
    if (n < 0 || n > 255) { fprintf(stderr, "tycho: chr(%" TY_PRId ") out of byte range 0..255\n", n); TYCHO_EXIT(); }
    char *r = tycho_str_alloc(a, 1);
    r[0] = (char)n;
    return r;
}
char *tycho_chr(Arena *a, tycho_int n) { return tycho_chr_at(a, n, 0, 0); }

/* die(msg): the error path for a Tycho-written compiler (and any tool) — print
 * to stderr and exit non-zero. Never returns; declared T_VOID, so a non-void
 * function that dies in a branch still gets its defensive fallback return. */
void tycho_die(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    TYCHO_EXIT();
}

/* FFI `inout bytes`: the value normally points at an arena block whose 8-byte
 * header holds the length. A literal, interned or view value has no writable
 * storage, and NULL means "empty", so an extern that writes through the
 * buffer gets a mutable arena copy first. A NULL stays NULL. */
static char *tycho_bytes_mutable(Arena *a, char *v) {
    if (!v) return NULL;
    if (tycho_str_is_view(v)) {
        tycho_int n = tycho_str_view_of(v)->len;
        char *r = tycho_str_alloc(a, n);
        if (n > 0) memcpy(r, tycho_str_view_of(v)->data, (size_t)n);
        return r;
    }
    tycho_int raw = ((const tycho_int *)v)[-1];
    if (raw >= 0) return v;   /* ordinary arena block: already writable */
    tycho_int n = ~raw;       /* immortal literal */
    char *r = tycho_str_alloc(a, n);
    if (n > 0) memcpy(r, v, (size_t)n);
    return r;
}

/* FFI `inout bytes`: write the callee's result back through the caller's slot.
 * The callee may shrink the buffer or hand back a slice of it, never grow it;
 * a moved pointer is validated against the caller's span before the copy. */
static void tycho_bytes_commit(Arena *a, char **slot, tycho_int *lenp, char *orig,
        tycho_int origlen) {
    tycho_int n = *lenp;
    char *p = *slot;
    if (n < 0) tycho_die("extern inout bytes: callee set a negative length");
    if (!orig) {
        if (n != 0)
            tycho_die("extern inout bytes: callee returned a non-empty buffer for an empty input");
        return;
    }
    if (p == orig) {
        if (n > origlen)
            tycho_die("extern inout bytes: callee grew the buffer in place");
        if (n != origlen) ((tycho_int *)orig)[-1] = n;
        return;
    }
    if (!p || (uintptr_t)p < (uintptr_t)orig ||
            (uintptr_t)p + (uintptr_t)n > (uintptr_t)orig + (uintptr_t)origlen)
        tycho_die("extern inout bytes: callee returned a pointer outside the caller's buffer");
    char *r = tycho_str_alloc(a, n);
    if (n > 0) memcpy(r, p, (size_t)n);
    *slot = r;
}

char *tycho_int_to_str(Arena *a, tycho_int n) {
    /* hand-rolled itoa: no snprintf format parsing. Digits written backward then
     * copied out. Unsigned magnitude so LONG_MIN negates without UB. */
    char tmp[24];
    int i = (int)sizeof tmp;
    uint64_t u = n < 0 ? -(uint64_t)n : (uint64_t)n;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    if (n < 0) tmp[--i] = '-';
    int m = (int)sizeof tmp - i;
    char *r = tycho_str_alloc(a, m);
    memcpy(r, tmp + i, (size_t)m);
    return r;
}

/* Unsigned to string (u32/u64): plain decimal, no sign. */
char *tycho_uint_to_str(Arena *a, unsigned long long u) {
    char tmp[24];
    int i = (int)sizeof tmp;
    do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
    int m = (int)sizeof tmp - i;
    char *r = tycho_str_alloc(a, m);
    memcpy(r, tmp + i, (size_t)m);
    return r;
}

/* Bool to string: the words "true"/"false" (not 1/0). A bool is carried as a
 * tycho_int 0/1, so any non-zero prints "true". */
char *tycho_bool_to_str(Arena *a, tycho_int b) {
    const char *s = b ? "true" : "false";
    int m = (int)strlen(s);
    char *r = tycho_str_alloc(a, m);
    memcpy(r, s, (size_t)m);
    return r;
}

#ifndef _WIN32
/* Windows has no POSIX newlocale/uselocale (only the MSVC-style _locale_t);
 * ty_c_numeric stays 0 there and tycho_float_to_str takes the
 * ty_fix_decimal_point fallback below -- the same leg as any POSIX host
 * where newlocale fails. */
static locale_t       ty_c_numeric;
static pthread_once_t ty_c_numeric_once = PTHREAD_ONCE_INIT;

static void ty_c_numeric_init(void) {
    ty_c_numeric = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);   /* 0 on failure */
}
#endif

/* Fallback path only: rewrite the running locale's decimal separator (which may
 * be several bytes) to a single '.' in place. Returns the new length. %g emits at
 * most one separator, so one rewrite is enough. */
static int ty_fix_decimal_point(char *s, int n) {
    struct lconv *lc = localeconv();
    const char *dp   = (lc && lc->decimal_point && lc->decimal_point[0]) ? lc->decimal_point : ".";
    size_t dplen     = strlen(dp);
    if (dplen == 1 && dp[0] == '.') return n;        /* already C-like */
    char *at = strstr(s, dp);
    if (!at) return n;                               /* integral, or inf/nan: no separator */
    *at = '.';
    memmove(at + 1, at + dplen, (size_t)((s + n) - (at + dplen)) + 1);   /* +1 carries the NUL */
    return n - (int)dplen + 1;
}

static int ty_fmt_shortest(char *b, size_t bs, double x) {
    /* a NaN prints as "nan" on every target: its sign bit is the platform's
     * (x86-64's 0/0 sets it, arm64's does not), and "-nan" would make str()
     * of the same computation differ between them (FRICTION 254) */
    if (x != x) return snprintf(b, bs, "nan");
    int m = 0;
    for (int p = 15; p <= 17; p++) {
        m = snprintf(b, bs, "%.*g", p, x);
        if (p == 17 || strtod(b, NULL) == x) break;
    }
    return m;
}

char *tycho_float_to_str(Arena *a, double x) {
    char tmp[64];
    int m;
#ifndef _WIN32
    pthread_once(&ty_c_numeric_once, ty_c_numeric_init);
    if (ty_c_numeric) {
        locale_t prev = uselocale(ty_c_numeric);
        m = ty_fmt_shortest(tmp, sizeof tmp, x);
        uselocale(prev);                             /* prev may be LC_GLOBAL_LOCALE; that is legal */
    } else
#endif
    {
        m = ty_fmt_shortest(tmp, sizeof tmp, x);
        m = ty_fix_decimal_point(tmp, m);
    }
    int floaty = 0;
    for (int i = 0; i < m; i++) {
        char c = tmp[i];
        if (c == '.' || c == 'e' || c == 'E' || c == 'n' || c == 'N' || c == 'i' || c == 'I') { floaty = 1; break; }
    }
    if (!floaty && m + 2 < (int)sizeof tmp) { tmp[m++] = '.'; tmp[m++] = '0'; tmp[m] = '\0'; }
    char *r = tycho_str_alloc(a, m);
    memcpy(r, tmp, (size_t)m);
    return r;
}

tycho_int tycho_test_make_locale_hostile(void) {
    static const char *cands[] = { "", "da_DK.UTF-8", "da_DK.utf8", "da_DK",
                                   "de_DE.UTF-8", "fr_FR.UTF-8",
                                   "Danish_Denmark.1252",
                                   "German_Germany.1252",
                                   "French_France.1252", NULL };
    for (int i = 0; cands[i]; i++) {
        if (!setlocale(LC_NUMERIC, cands[i])) continue;
        struct lconv *lc = localeconv();
        if (lc && lc->decimal_point && strcmp(lc->decimal_point, ".") != 0) return 1;
    }
    setlocale(LC_NUMERIC, "C");      /* none was hostile: leave a known state */
    return 0;
}

tycho_int tycho_test_float_roundtrip_prec(double x, tycho_int prec) {
#ifndef _WIN32
    pthread_once(&ty_c_numeric_once, ty_c_numeric_init);
    if (!ty_c_numeric) return -1;
    char tmp[64];
    locale_t prev = uselocale(ty_c_numeric);
    snprintf(tmp, sizeof tmp, "%.*g", (int)prec, x);
    double back = strtod(tmp, NULL);
    uselocale(prev);
    return (back == x && signbit(back) == signbit(x)) ? 1 : 0;
#else
    _locale_t cl = _create_locale(LC_NUMERIC, "C");
    if (!cl) return -1;
    char tmp[64];
    int n = snprintf(tmp, sizeof tmp, "%.*g", (int)prec, x);
    if (n > 0 && n < (int)sizeof tmp) ty_fix_decimal_point(tmp, n);
    double back = _strtod_l(tmp, NULL, cl);
    _free_locale(cl);
    return (back == x && signbit(back) == signbit(x)) ? 1 : 0;
#endif
}

tycho_int tycho_test_float_roundtrip(double x) {
#ifndef _WIN32
    pthread_once(&ty_c_numeric_once, ty_c_numeric_init);
    if (!ty_c_numeric) return -1;
    Arena a  = arena_new(0);
    char *s  = tycho_float_to_str(&a, x);
    locale_t prev = uselocale(ty_c_numeric);
    double back   = strtod(s, NULL);
    uselocale(prev);
    arena_free(&a);
    return (back == x && signbit(back) == signbit(x)) ? 1 : (x != x && back != back) ? 1 : 0;
#else
    /* Windows: tycho_float_to_str already produces C-locale text on this
     * platform (its own ty_fix_decimal_point fallback), so only the READ needs a
     * "C" locale, which _strtod_l provides. See the prec variant above. */
    _locale_t cl = _create_locale(LC_NUMERIC, "C");
    if (!cl) return -1;
    Arena a  = arena_new(0);
    char *s  = tycho_float_to_str(&a, x);
    double back = _strtod_l(s, NULL, cl);
    arena_free(&a);
    _free_locale(cl);
    return (back == x && signbit(back) == signbit(x)) ? 1 : (x != x && back != back) ? 1 : 0;
#endif
}

/* --- [int] arrays ---------------------------------------------------------
 * A TychoArrInt is a value (passed/copied by value, 3 words). Its backing
 * buffer lives in the arena that owns the variable holding it; growth
 * allocates a fresh, larger buffer in that arena (old one wasted but
 * bounded by geometric growth, reclaimed when the arena ends). */

typedef struct { tycho_int *data; tycho_int len; tycho_int cap; } TychoArrInt;

TychoArrInt tycho_arr_int_with_cap(Arena *a, tycho_int cap) {
    TychoArrInt r;
    r.len = 0;
    r.cap = cap;
    r.data = cap > 0 ? (tycho_int *)arena_alloc(a, (size_t)cap * sizeof(tycho_int)) : NULL;
    return r;
}

/* Build a bytes value from an [int] array, each element truncated to a byte
 * (`& 0xFF`). The dual of `s[i]` reads: lets pure Tycho assemble a binary buffer
 * -- interior 0x00 included -- that a string can't hold. `to_bytes([int])`. */
char *tycho_bytes_from_intarr(Arena *a, TychoArrInt arr) {
    tycho_int n = arr.len; if (n < 0) n = 0;
    char *r = tycho_str_alloc(a, n);
    for (tycho_int i = 0; i < n; i++) r[i] = (char)(arr.data[i] & 0xFF);
    return r;
}

/* --- packed struct <-> bytes (V2b) -----------------------------------------
 * The wire order is LITTLE-ENDIAN on every host, never the host's own. Every
 * binary record this tree hand-assembles -- ZIP, BMP, the .tyc container, the
 * db log frame -- is little-endian by its own specification, and a host-order
 * bridge would be silently wrong on a big-endian machine in a way no test run
 * here could ever see. The field-width table is emitted by the compiler with
 * `sizeof`, so ilp32 and lp64 agree by construction rather than by a width the
 * compiler guessed; the widths are re-summed here and compared against the
 * struct's own sizeof, which is the control on that agreement.
 *
 * A packed struct has no padding, so its storage IS the record: one memcpy of
 * exactly `size` bytes moves it either way, and the only remaining work is
 * per-field byte reversal, which runs on a big-endian host and nowhere else. */
void tycho_pk_check(const int *w, int nw, tycho_int size) {
    tycho_int tot = 0;
    for (int i = 0; i < nw; i++) {
        if (w[i] != 1 && w[i] != 2 && w[i] != 4 && w[i] != 8)
            tycho_die("tycho: a packed field width is not 1, 2, 4 or 8");
        tot += w[i];
    }
    if (tot != size)
        tycho_die("tycho: a packed struct's field widths do not sum to its size");
}

int tycho_pk_is_le(void) { const unsigned short p = 1; return *(const unsigned char *)&p; }

/* Reverse each field in place: host order <-> little-endian, involutive, so the
 * same pass serves both directions. */
static void tycho_pk_swap(unsigned char *o, const int *w, int nw) {
    tycho_int off = 0;
    for (int i = 0; i < nw; i++) {
        for (int k = 0; k < w[i] / 2; k++) {
            unsigned char t = o[off + k];
            o[off + k] = o[off + w[i] - 1 - k];
            o[off + w[i] - 1 - k] = t;
        }
        off += w[i];
    }
}

/* to_bytes(v) over a packed struct: exactly `size` bytes, fields in declaration
 * order, each little-endian. */
char *tycho_pack(Arena *a, const void *v, const int *w, int nw, tycho_int size) {
    tycho_pk_check(w, nw, size);
    char *r = tycho_str_alloc(a, size);
    memcpy(r, v, (size_t)size);
    if (!tycho_pk_is_le()) tycho_pk_swap((unsigned char *)r, w, nw);
    return r;
}

/* from_bytes$(T)(b): the length must be EXACTLY the struct's size. A lower bound
 * would accept a truncated record and read whatever followed it, which is the
 * failure mode every hand-rolled reader in this tree guards by hand. */
void tycho_unpack(void *out, const int *w, int nw, tycho_int size,
                  const char *b, const char *tname) {
    tycho_int n = tycho_str_len(b);
    if (n != size) {
        char m[192];
        snprintf(m, sizeof m, "from_bytes$(%s): expected %lld bytes, got %lld",
                 tname, (long long)size, (long long)n);
        tycho_die(m);
    }
    tycho_pk_check(w, nw, size);
    memcpy(out, tycho_str_data(b), (size_t)size);
    if (!tycho_pk_is_le()) tycho_pk_swap((unsigned char *)out, w, nw);
}

/* to_bytes(xs) over a [packed T]: n records of `size` bytes, record order kept,
 * each record little-endian. One allocation for the whole array. */
char *tycho_pack_arr(Arena *a, const void *data, tycho_int n, const int *w, int nw,
                     tycho_int size) {
    tycho_pk_check(w, nw, size);
    if (n < 0) n = 0;
    if (size <= 0 || (uint64_t)n > (size_t)-1 / (size_t)size)
        tycho_die("tycho: packed array size out of range");
    tycho_int tot = n * size;
    char *r = tycho_str_alloc(a, tot);
    if (tot > 0) memcpy(r, data, (size_t)tot);
    if (!tycho_pk_is_le()) {
        for (tycho_int i = 0; i < n; i++)
            tycho_pk_swap((unsigned char *)r + i * size, w, nw);
    }
    return r;
}

/* from_bytes$( [T] )(b): len(b) must be a WHOLE number of records. A remainder
 * is refused by name, exactly like the one-record read above -- a truncated
 * last record is not silently dropped. */
void *tycho_unpack_arr(Arena *a, const char *b, const int *w, int nw, tycho_int size,
                       const char *tname, tycho_int *out_len) {
    tycho_int nb = tycho_str_len(b);
    tycho_pk_check(w, nw, size);
    if (size <= 0 || nb % size != 0) {
        char m[192];
        snprintf(m, sizeof m, "from_bytes$(%s): length %lld is not a multiple of %lld",
                 tname, (long long)nb, (long long)size);
        tycho_die(m);
    }
    tycho_int n = nb / size;
    void *r = 0;
    if (nb > 0) {
        r = arena_alloc(a, (size_t)nb);
        memcpy(r, tycho_str_data(b), (size_t)nb);
        if (!tycho_pk_is_le()) {
            for (tycho_int i = 0; i < n; i++)
                tycho_pk_swap((unsigned char *)r + i * size, w, nw);
        }
    }
    *out_len = n;
    return r;
}

/* FFI: copy a C-owned (ptr, len) tycho_int buffer (from an extern `-> [int]`, out-param
 * shim) into an arena array, then free it -- the [int] analogue of
 * tycho_bytes_from_c. NULL p yields the empty array (nothing to free). */
TychoArrInt tycho_arr_int_from_c(Arena *a, tycho_int *p, tycho_int n) {
    if (n < 0) n = 0;
    TychoArrInt r = tycho_arr_int_with_cap(a, p ? n : 0);
    if (p) { if (n > 0) memcpy(r.data, p, (size_t)n * sizeof(tycho_int)); r.len = n; free(p); }
    return r;
}

void tycho_arr_int_reserve(Arena *a, TychoArrInt *xs, tycho_int n) {
    tycho_cap_check(n, sizeof(tycho_int));
    if (n <= xs->cap) return;
    tycho_int *nd = (tycho_int *)arena_alloc(a, (size_t)n * sizeof(tycho_int));
    if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(tycho_int));
    if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(tycho_int));
    xs->data = nd; xs->cap = n;
}

/* push([int], bytes): widen each byte into one element with ONE growth step.
 * The per-byte tycho_arr_int_push path re-checks capacity and doubles ~20 times
 * to reach a multi-megabyte buffer; here the final length is known up front. */
void tycho_arr_int_append_bytes(Arena *a, TychoArrInt *xs, const char *s, tycho_int n) {
    if (n <= 0) return;
    tycho_int need = xs->len + n;
    if (need < xs->len) tycho_die("tycho: array length overflow");
    if (need > xs->cap) {
        tycho_int ncap = xs->cap > 0 ? xs->cap : 4;
        while (ncap < need) {
            if (ncap > 1152921504606846976LL) { ncap = need; break; }  /* 1 << 60 */
            ncap *= 2;
        }
        tycho_arr_int_reserve(a, xs, ncap);
    }
    tycho_int *d = xs->data + xs->len;
    for (tycho_int i = 0; i < n; i++) d[i] = (unsigned char)s[i];
    xs->len = need;
}

static void tycho_arr_int_push_slow(Arena *a, TychoArrInt *xs, tycho_int v) {
    tycho_int ncap = xs->cap ? xs->cap * 2 : 4;
    tycho_int *nd = (tycho_int *)arena_alloc(a, (size_t)ncap * sizeof(tycho_int));
    if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(tycho_int));
    if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(tycho_int));  /* old buffer is dead+unique */
    xs->data = nd;
    xs->cap = ncap;
    xs->data[xs->len++] = v;
}
/* The common case is inlined at the call site; only growth calls out. */
static inline void tycho_arr_int_push(Arena *a, TychoArrInt *xs, tycho_int v) {
    if (xs->len < xs->cap) { xs->data[xs->len++] = v; return; }
    tycho_arr_int_push_slow(a, xs, v);
}

/* pop: shrink + return the last element. int/float pass through (no heap); the
 * arena is unused. Dies on an empty array (a value must always be returned). */
tycho_int tycho_arr_int_pop_at(Arena *a, TychoArrInt *xs, const char *tycho_sf, int tycho_sl) {
    (void)a;
    if (xs->len == 0) { fprintf(stderr, "tycho: pop from an empty array\n"); TYCHO_EXIT(); }
    return xs->data[--xs->len];
}
tycho_int tycho_arr_int_pop(Arena *a, TychoArrInt *xs) { return tycho_arr_int_pop_at(a, xs, 0, 0); }

tycho_int tycho_arr_int_get_at(TychoArrInt xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs.len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs.len);
        TYCHO_EXIT();
    }
    return xs.data[i];
}
tycho_int tycho_arr_int_get(TychoArrInt xs, tycho_int i) { return tycho_arr_int_get_at(xs, i, 0, 0); }

void tycho_arr_int_set_at(TychoArrInt *xs, tycho_int i, tycho_int v, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len);
        TYCHO_EXIT();
    }
    xs->data[i] = v;
}
void tycho_arr_int_set(TychoArrInt *xs, tycho_int i, tycho_int v) { tycho_arr_int_set_at(xs, i, v, 0, 0); }

/* Grow hook for push-loop fusion: when a loop pushes to a local array, codegen
 * caches data/cap/len in C locals (registers) and writes elements directly --
 * the array descriptor never goes through memory in the hot path. This is the
 * slow path, called only when the cached cursor is full; it reallocs in `a` and
 * updates the caller's cached *data and *cap (geometric, recycling the old buffer --
 * same policy as tycho_arr_int_push). */
void tycho_arr_int_grow(Arena *a, tycho_int **data, tycho_int *cap, tycho_int len) {
    tycho_int nc = *cap ? *cap * 2 : 4;
    tycho_int *nd = (tycho_int *)arena_alloc(a, (size_t)nc * sizeof(tycho_int));
    if (len) memcpy(nd, *data, (size_t)len * sizeof(tycho_int));
    if (*cap) arena_recycle(a, *data, (size_t)*cap * sizeof(tycho_int));
    *data = nd; *cap = nc;
}

/* value-semantic copy: independent buffer in arena `a` */
TychoArrInt tycho_arr_int_copy(Arena *a, TychoArrInt src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoArrInt r = tycho_arr_int_with_cap(a, src.len);
    r.len = src.len;
    if (src.len) memcpy(r.data, src.data, (size_t)src.len * sizeof(tycho_int));
    return r;
}

/* structural equality: same length and equal elements (value semantics) */
int tycho_arr_int_eq(TychoArrInt x, TychoArrInt y) {
    if (x.len != y.len) return 0;
    for (tycho_int i = 0; i < x.len; i++)
        if (x.data[i] != y.data[i]) return 0;
    return 1;
}

/* --- [float] arrays -------------------------------------------------------
 * Exactly TychoArrInt with double elements (a value word, no heap nesting), so
 * every op mirrors the int array. Equality is bitwise via ==, with the usual
 * float caveats. */

typedef struct { double *data; tycho_int len; tycho_int cap; } TychoArrFloat;

TychoArrFloat tycho_arr_float_with_cap(Arena *a, tycho_int cap) {
    TychoArrFloat r;
    r.len = 0;
    r.cap = cap;
    r.data = cap > 0 ? (double *)arena_alloc(a, (size_t)cap * sizeof(double)) : NULL;
    return r;
}

/* FFI: copy a C-owned (ptr, len) double buffer (from an extern `-> [float]`) into
 * an arena array, then free it. NULL p yields the empty array. */
TychoArrFloat tycho_arr_float_from_c(Arena *a, double *p, tycho_int n) {
    if (n < 0) n = 0;
    TychoArrFloat r = tycho_arr_float_with_cap(a, p ? n : 0);
    if (p) { if (n > 0) memcpy(r.data, p, (size_t)n * sizeof(double)); r.len = n; free(p); }
    return r;
}

void tycho_arr_float_reserve(Arena *a, TychoArrFloat *xs, tycho_int n) {
    tycho_cap_check(n, sizeof(double));
    if (n <= xs->cap) return;
    double *nd = (double *)arena_alloc(a, (size_t)n * sizeof(double));
    if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(double));
    if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(double));
    xs->data = nd; xs->cap = n;
}

void tycho_arr_float_push(Arena *a, TychoArrFloat *xs, double v) {
    if (xs->len == xs->cap) {
        tycho_int ncap = xs->cap ? xs->cap * 2 : 4;
        double *nd = (double *)arena_alloc(a, (size_t)ncap * sizeof(double));
        if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(double));
        if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(double));  /* old buffer is dead+unique */
        xs->data = nd;
        xs->cap = ncap;
    }
    xs->data[xs->len++] = v;
}

/* push-loop fusion grow hook (see tycho_arr_int_grow) */
void tycho_arr_float_grow(Arena *a, double **data, tycho_int *cap, tycho_int len) {
    tycho_int nc = *cap ? *cap * 2 : 4;
    double *nd = (double *)arena_alloc(a, (size_t)nc * sizeof(double));
    if (len) memcpy(nd, *data, (size_t)len * sizeof(double));
    if (*cap) arena_recycle(a, *data, (size_t)*cap * sizeof(double));
    *data = nd; *cap = nc;
}

double tycho_arr_float_pop_at(Arena *a, TychoArrFloat *xs, const char *tycho_sf, int tycho_sl) {
    (void)a;
    if (xs->len == 0) { fprintf(stderr, "tycho: pop from an empty array\n"); TYCHO_EXIT(); }
    return xs->data[--xs->len];
}
double tycho_arr_float_pop(Arena *a, TychoArrFloat *xs) { return tycho_arr_float_pop_at(a, xs, 0, 0); }

double tycho_arr_float_get_at(TychoArrFloat xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs.len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs.len);
        TYCHO_EXIT();
    }
    return xs.data[i];
}
double tycho_arr_float_get(TychoArrFloat xs, tycho_int i) { return tycho_arr_float_get_at(xs, i, 0, 0); }

void tycho_arr_float_set_at(TychoArrFloat *xs, tycho_int i, double v, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len);
        TYCHO_EXIT();
    }
    xs->data[i] = v;
}
void tycho_arr_float_set(TychoArrFloat *xs, tycho_int i, double v) { tycho_arr_float_set_at(xs, i, v, 0, 0); }

TychoArrFloat tycho_arr_float_copy(Arena *a, TychoArrFloat src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoArrFloat r = tycho_arr_float_with_cap(a, src.len);
    r.len = src.len;
    if (src.len) memcpy(r.data, src.data, (size_t)src.len * sizeof(double));
    return r;
}

int tycho_arr_float_eq(TychoArrFloat x, TychoArrFloat y) {
    if (x.len != y.len) return 0;
    for (tycho_int i = 0; i < x.len; i++)
        if (x.data[i] != y.data[i]) return 0;
    return 1;
}

/* --- [string] arrays ------------------------------------------------------
 * Like TychoArrInt, but the elements are char* whose bytes live in an arena.
 * The lifetime seam (see tycho_str_copy) nests here: every operation that
 * moves a string *into* the array (push/set/literal/copy) must copy the
 * bytes into the array's owning arena, and copying the array must deep-copy
 * each element too — otherwise a promoted array keeps pointers into a freed
 * scope. */

typedef struct { char **data; tycho_int len; tycho_int cap; } TychoArrStr;

TychoArrStr tycho_arr_str_with_cap(Arena *a, tycho_int cap) {
    TychoArrStr r;
    r.len = 0;
    r.cap = cap;
    r.data = cap > 0 ? (char **)arena_alloc(a, (size_t)cap * sizeof(char *)) : NULL;
    return r;
}

void tycho_arr_str_reserve(Arena *a, TychoArrStr *xs, tycho_int n) {
    tycho_cap_check(n, sizeof(char *));
    if (n <= xs->cap) return;
    char **nd = (char **)arena_alloc(a, (size_t)n * sizeof(char *));
    if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(char *));
    if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(char *));
    xs->data = nd; xs->cap = n;
}

void tycho_arr_str_push(Arena *a, TychoArrStr *xs, const char *v) {
    if (xs->len == xs->cap) {
        tycho_int ncap = xs->cap ? xs->cap * 2 : 4;
        char **nd = (char **)arena_alloc(a, (size_t)ncap * sizeof(char *));
        if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(char *));
        if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(char *));  /* dead spine; strings live on via nd */
        xs->data = nd;
        xs->cap = ncap;
    }
    xs->data[xs->len++] = tycho_str_copy(a, v);   /* copy bytes into owner arena */
}

/* O3: the source is a dead local in the array's own arena, so the array can
 * adopt its bytes instead of copying them. The compiler proves uniqueness and
 * same-arena lifetime before emitting this call. */
void tycho_arr_str_push_move(Arena *a, TychoArrStr *xs, const char *v) {
    if (xs->len == xs->cap) {
        tycho_int ncap = xs->cap ? xs->cap * 2 : 4;
        char **nd = (char **)arena_alloc(a, (size_t)ncap * sizeof(char *));
        if (xs->len) memcpy(nd, xs->data, (size_t)xs->len * sizeof(char *));
        if (xs->cap) arena_recycle(a, xs->data, (size_t)xs->cap * sizeof(char *));
        xs->data = nd;
        xs->cap = ncap;
    }
    xs->data[xs->len++] = (char *)v;
}

/* push-loop fusion grow hook (see tycho_arr_int_grow): regrows the SPINE (the
 * char* pointer buffer) in `a`; the strings it points to were already copied
 * into `a` at each fused store, so the shallow pointer memcpy keeps them. */
void tycho_arr_str_grow(Arena *a, char ***data, tycho_int *cap, tycho_int len) {
    tycho_int nc = *cap ? *cap * 2 : 4;
    char **nd = (char **)arena_alloc(a, (size_t)nc * sizeof(char *));
    if (len) memcpy(nd, *data, (size_t)len * sizeof(char *));
    if (*cap) arena_recycle(a, *data, (size_t)*cap * sizeof(char *));
    *data = nd; *cap = nc;
}

void tycho_str_recycle(Arena *a, const char *s);
char *tycho_arr_str_pop_at(Arena *a, TychoArrStr *xs, const char *tycho_sf, int tycho_sl) {
    if (xs->len == 0) { fprintf(stderr, "tycho: pop from an empty array\n"); TYCHO_EXIT(); }
    xs->len--;
    char *old = xs->data[xs->len];
    char *out = tycho_str_copy(a, old);   /* deep-copy out before releasing the owned slot */
    tycho_str_recycle(a, old);
    return out;
}
char *tycho_arr_str_pop(Arena *a, TychoArrStr *xs) { return tycho_arr_str_pop_at(a, xs, 0, 0); }

/* A discarded pop: the element is released in place, with no copy of it that
 * would leak (a `for len(xs) > 0: pop(xs)` drain of a [string]). */
void tycho_arr_str_pop_drop(Arena *a, TychoArrStr *xs) {
    if (xs->len == 0) { fprintf(stderr, "tycho: pop from an empty array\n"); TYCHO_EXIT(); }
    tycho_str_recycle(a, xs->data[--xs->len]);
}

char *tycho_arr_str_get_at(TychoArrStr xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs.len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs.len);
        TYCHO_EXIT();
    }
    return xs.data[i];
}
char *tycho_arr_str_get(TychoArrStr xs, tycho_int i) { return tycho_arr_str_get_at(xs, i, 0, 0); }

/* Bounds-checked element-pointer projection for the SCALAR array families, so an
 * `inout` on a scalar element (`inc(&a[i])`) has a mutable lvalue -- the composite
 * arrays already emit a per-type tycho_arr_C<id>_ptr for this, but the built-in
 * int/float/str arrays had none, so gen_lvalue emitted a bogus tycho_arr_C<garbage>
 * _ptr and the C failed to compile. Mirrors the composite _ptr contract. */
tycho_int *tycho_arr_int_ptr_at(TychoArrInt *xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) { fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len); TYCHO_EXIT(); }
    return &xs->data[i];
}
tycho_int *tycho_arr_int_ptr(TychoArrInt *xs, tycho_int i) { return tycho_arr_int_ptr_at(xs, i, 0, 0); }
double *tycho_arr_float_ptr_at(TychoArrFloat *xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) { fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len); TYCHO_EXIT(); }
    return &xs->data[i];
}
double *tycho_arr_float_ptr(TychoArrFloat *xs, tycho_int i) { return tycho_arr_float_ptr_at(xs, i, 0, 0); }
char **tycho_arr_str_ptr_at(TychoArrStr *xs, tycho_int i, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) { fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len); TYCHO_EXIT(); }
    return &xs->data[i];
}
char **tycho_arr_str_ptr(TychoArrStr *xs, tycho_int i) { return tycho_arr_str_ptr_at(xs, i, 0, 0); }

void tycho_str_recycle(Arena *a, const char *s) {
    if (s && !tycho_str_is_view(s) && ((const tycho_int *)s)[-1] >= 0 && arena_owns(a, s - 8))
        arena_recycle(a, (void *)(s - 8), (size_t)(8 + (size_t)tycho_str_len(s) + 1));
}

void tycho_str_slot_set(Arena *a, char **slot, const char *v) {
    /* Copy first: v may alias the old slot. Once the new allocation exists,
     * the old string is dead and can be recycled if this arena owns it. */
    char *old = *slot;
    char *nw = tycho_str_copy(a, v);
    if (old && !tycho_str_is_view(old) && arena_owns(a, old - 8)) {
        size_t on = ((size_t)(8 + (size_t)tycho_str_len(old) + 1) + 7u) & ~(size_t)7u;
        arena_recycle(a, old - 8, on);
    }
    *slot = nw;
}

void tycho_arr_str_set_at(Arena *a, TychoArrStr *xs, tycho_int i, const char *v, const char *tycho_sf, int tycho_sl) {
    if (i < 0 || i >= xs->len) {
        fprintf(stderr, "tycho: index %" TY_PRId " out of bounds (len %" TY_PRId ")\n", i, xs->len);
        TYCHO_EXIT();
    }
    /* MM-9: the overwritten element is dead by value semantics. The shared
     * string-slot helper copies before recycling, including self-assignment. */
    tycho_str_slot_set(a, &xs->data[i], v);
}
void tycho_arr_str_set(Arena *a, TychoArrStr *xs, tycho_int i, const char *v) { tycho_arr_str_set_at(a, xs, i, v, 0, 0); }

/* value-semantic copy: independent buffer AND independent element bytes in a */
TychoArrStr tycho_arr_str_copy(Arena *a, TychoArrStr src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoArrStr r = tycho_arr_str_with_cap(a, src.len);
    r.len = src.len;
    for (tycho_int i = 0; i < src.len; i++) r.data[i] = tycho_str_copy(a, src.data[i]);
    return r;
}

/* structural equality: same length and byte-equal elements (value semantics) */
int tycho_arr_str_eq(TychoArrStr x, TychoArrStr y) {
    if (x.len != y.len) return 0;
    for (tycho_int i = 0; i < x.len; i++)
        if (tycho_str_cmp(x.data[i], y.data[i]) != 0) return 0;
    return 1;
}

void tycho_arr_int_recycle(Arena *a, TychoArrInt xs) {
    if (xs.cap > 0) arena_recycle(a, xs.data, (size_t)xs.cap * sizeof(*xs.data));
}
void tycho_arr_float_recycle(Arena *a, TychoArrFloat xs) {
    if (xs.cap > 0) arena_recycle(a, xs.data, (size_t)xs.cap * sizeof(*xs.data));
}
void tycho_arr_str_recycle(Arena *a, TychoArrStr xs) {
    for (tycho_int i = 0; i < xs.len; i++) tycho_str_recycle(a, xs.data[i]);
    if (xs.cap > 0) arena_recycle(a, xs.data, (size_t)xs.cap * sizeof(*xs.data));
}

/* split s on a (non-empty) separator into a fresh [string] in arena a.
 * n separators -> n+1 fields (leading/trailing/adjacent seps yield empty
 * fields); an empty s yields one empty field. An empty separator has no
 * well-defined splitting, so fail closed rather than guess. */
TychoArrStr tycho_str_split_at(Arena *a, const char *s, const char *sep, const char *tycho_sf, int tycho_sl) {
    const char *sd = tycho_str_data(s), *pd = tycho_str_data(sep);
    tycho_int sl = tycho_str_len(s), pl = tycho_str_len(sep);   /* byte-safe: header lengths, not strlen/strstr */
    if (pl == 0) {
        fprintf(stderr, "tycho: split with an empty separator\n");
        TYCHO_EXIT();
    }
    TychoArrStr r = tycho_arr_str_with_cap(a, 4);
    tycho_int start = 0, i = 0;
    while (i + pl <= sl) {
        if (memcmp(sd + i, pd, (size_t)pl) == 0) {   /* field is [start, i) */
            char *field = tycho_str_alloc(a, i - start);
            memcpy(field, sd + start, (size_t)(i - start));
            tycho_arr_str_push(a, &r, field);
            i += pl; start = i;
        } else {
            i++;
        }
    }
    /* last field: [start, sl) -- byte-safe, no strlen on a tail that may hold a NUL */
    char *tail = tycho_str_alloc(a, sl - start);
    memcpy(tail, sd + start, (size_t)(sl - start));
    tycho_arr_str_push(a, &r, tail);
    return r;
}
TychoArrStr tycho_str_split(Arena *a, const char *s, const char *sep) { return tycho_str_split_at(a, s, sep, 0, 0); }

/* 4.3: `for part in split(s, sep)` with read-only parts. Each call yields the
 * next field tycho_str_split would return, as a view of s: no array, no copy.
 * *pos is the next field's start, -1 once the tail field has been yielded. */
int tycho_str_split_next_at(const char *s, const char *sep, tycho_int *pos, TychoStrView *v, const char *tycho_sf, int tycho_sl) {
    tycho_int start = *pos;
    if (start < 0) return 0;
    const char *sd = tycho_str_data(s), *pd = tycho_str_data(sep);
    tycho_int sl = tycho_str_len(s), pl = tycho_str_len(sep);
    if (pl == 0) {
        fprintf(stderr, "tycho: split with an empty separator\n");
        TYCHO_EXIT();
    }
    for (tycho_int i = start; i + pl <= sl; i++) {
        if (memcmp(sd + i, pd, (size_t)pl) == 0) {
            v->data = sd + start; v->len = i - start; *pos = i + pl;
            return 1;
        }
    }
    v->data = sd + start; v->len = sl - start; *pos = -1;
    return 1;
}
int tycho_str_split_next(const char *s, const char *sep, tycho_int *pos, TychoStrView *v) { return tycho_str_split_next_at(s, sep, pos, v, 0, 0); }

/* Single-pass construction of fresh names plus their index in an arena tail.
 * Names grow upward, temporary pointers downward. No arena allocation may occur
 * between the first add and finish: libc readdir/closedir never use this arena.
 * Both groups have ONE arena owner; no blocks are shared between logical arenas.
 * Grow the index window geometrically inside the available tail, so a tiny
 * listing does not touch the far end of a mostly empty 64 KiB block. */
typedef struct {
    Arena *arena;
    HBlock *block;
    size_t begin, low, high, end, limit;
    tycho_int len;
} TychoDirBuild;

static int tycho_dir_build_add(TychoDirBuild *b, const char *name) {
    size_t n = strlen(name);
    if (n > SIZE_MAX - 16u || (uint64_t)n > INT64_MAX) return 0;
    size_t span = (n + 16u) & ~(size_t)7u;   /* header + bytes + NUL, rounded to 8 */
    if (!b->block) {
        Arena *a = b->arena;
        size_t need = span + sizeof(char *);
        if (need < span || need > SIZE_MAX - 7u) return 0;
        need = (need + 7u) & ~(size_t)7u;
        if (!a->head || need > a->head->cap - a->head->off) {
            /* Prefer ordinary recycling over acquiring a special fresh tail. */
            if (a->bkt || a->lbkt) return 0;
            size_t cap = need > a->blocksz ? need : a->blocksz;
            HBlock *h = block_get(cap);
            h->owner = a->name ? a->name : "(unlabeled)";
            h->next = a->head; a->head = h;
        }
        b->block = a->head; b->begin = a->head->off;
        b->limit = (a->head->cap - b->begin) & ~(size_t)7u;
        b->end = b->limit < 256u ? b->limit : 256u;
        b->high = b->end;
    }
    if (span > b->limit - b->low || sizeof(char *) > b->limit - b->low - span) return 0;
    size_t required = b->low + span + sizeof(char *);
    size_t pointers = b->end - b->high;
    if (pointers > b->limit - required) return 0;
    char *base = (char *)(b->block + 1) + b->begin;
    if (span + sizeof(char *) > b->high - b->low) {
        size_t end = b->end;
        while (end < required + pointers)
            end = end > b->limit / 2u ? b->limit : end * 2u;
        size_t high = end - pointers;
        memmove(base + high, base + b->high, pointers);
        b->high = high; b->end = end;
    }
    char *field = base + b->low;
    *(tycho_int *)field = (tycho_int)n;
    memcpy(field + 8, name, n);
    memset(field + 8 + n, 0, span - 8 - n);
    b->low += span;
    b->high -= sizeof(char *);
    *(char **)(base + b->high) = field + 8;
    b->len++;
    return 1;
}

static TychoArrStr tycho_dir_build_finish(TychoDirBuild *b) {
    TychoArrStr r = {NULL, b->len, b->len};
    if (!b->len) return r;
    char *base = (char *)(b->block + 1) + b->begin;
    char **index = (char **)(base + b->high);
    for (tycho_int i = 0; i < b->len / 2; i++) {
        char *p = index[i]; index[i] = index[b->len - 1 - i]; index[b->len - 1 - i] = p;
    }
    size_t bytes = (size_t)b->len * sizeof(char *);
    memmove(base + b->low, index, bytes);
    /* Use the real allocation path for bump accounting AND recycled chunks.
     * A recycle hit can publish elsewhere; relocate the fresh pointers then.
     * Nothing is exposed until this commit, and the temporary index is dead. */
    char *out = arena_alloc(b->arena, b->low + bytes);
    if (out != base) memcpy(out, base, b->low + bytes);
    r.data = (char **)(out + b->low);
    if (out != base) for (tycho_int i = 0; i < r.len; i++)
        r.data[i] = out + (r.data[i] - base);
    return r;
}

TychoArrStr tycho_list_dir(Arena *a, const char *path) {
    TychoArrStr r = {NULL, 0, 0};
    if (tycho_memfs_enabled()) {
        char **names = NULL; tycho_int n = 0;
        tycho_memfs_list(path, &names, &n);
        for (tycho_int i = 0; i < n; i++) {
            tycho_arr_str_push(a, &r, tycho_str_from_c(a, names[i]));
            free(names[i]);
        }
        free(names);
        return r;
    }
    TychoDirBuild build = {0}; build.arena = a;
    DIR *d = opendir(path);
    if (!d) return r;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.' &&
            (de->d_name[1] == '\0' || (de->d_name[1] == '.' && de->d_name[2] == '\0')))
            continue;   /* skip "." and ".." */
        if (!tycho_dir_build_add(&build, de->d_name)) break;
    }
    r = tycho_dir_build_finish(&build);
    /* The first colliding entry has NOT been consumed. Finish packing before
     * entering this ordinary growing loop; no tail reservation remains live. */
    for (; de; de = readdir(d)) {
        if (de->d_name[0] == '.' &&
            (de->d_name[1] == '\0' || (de->d_name[1] == '.' && de->d_name[2] == '\0')))
            continue;
        if (r.len == r.cap) {
            tycho_int cap = 8;
            while (cap <= r.len) { tycho_cap_check(cap, 2u * sizeof(char *)); cap *= 2; }
            tycho_arr_str_reserve(a, &r, cap);
        }
        /* This fresh libc name has no Tycho snapshot to detach from. Copy it
         * directly into its final owner once, including on the growing path. */
        r.data[r.len++] = tycho_str_from_c(a, de->d_name);
    }
    closedir(d);
    return r;
}

/* args(): the program's command-line arguments as a string array. */
TychoArrStr tycho_args(Arena *a) {
    TychoArrStr r = tycho_arr_str_with_cap(a, tycho_argc > 0 ? tycho_argc : 1);
    for (int i = 0; i < tycho_argc; i++)
        tycho_arr_str_push(a, &r, tycho_str_from_c(a, tycho_argv[i]));   /* argv[i] is a bare C string */
    return r;
}

/* ----------------------------------------------------------- Map(string,int)
 * A TychoMapSI is a value (5 words, passed/copied by value like TychoArr*). Its
 * backing tables live in an arena. Open addressing, linear probe, power-of-two
 * capacity. keys[i]==NULL means empty. Delete is linear-probe BACKWARD-SHIFT
 * (later probe-chain entries slide back into the gap), so the table stays
 * tombstone-free and `used == len` — both count live entries and rehash grows on
 * load only. (The TYCHO_MAP_TOMB sentinel and the tombstone branches in
 * _slot/_find below are now vestigial: delete shifts instead of tombstoning, so a
 * tombstone is never created.) A 0-cap map is the empty literal; the first insert
 * allocates.
 *
 * Value semantics, same as the arrays: `m2 = map_set(m, k, v)` returns a NEW
 * map (deep copy + insert) so `m` is unchanged; the compiler rewrites the
 * uniquely-owned accumulator shape `m = map_set(m, ...)` to map_put in place
 * (cf. the in-place string append) so a build-up loop is amortized O(1) per
 * insert instead of O(n) deep-copy each step. `m = map_del(m, k)` is rewritten
 * the same way to an in-place backward-shift delete. Key bytes are copied into the
 * owning arena exactly as [string] elements are (the lifetime seam nests). */
typedef struct { char **ekeys; tycho_int *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapSI;

/* the tombstone sentinel: a unique non-NULL char* that is never a real key. */
static char tycho_map_tomb_;
#define TYCHO_MAP_TOMB (&tycho_map_tomb_)
static int tycho_map_live(const char *p) { return p != NULL && p != TYCHO_MAP_TOMB; }

/* Insertion-order list (`nxt`/`prv`/`head`/`tail`): every map keeps its live keys
 * in the order they were first inserted, so keys()/`for k in m` iterate
 * deterministically in insertion order — independent of bucket layout or hash
 * seed. This is what lets a random per-process hash seed not change observable
 * output (a rebuild's output stays byte-identical). The order is an
 * intrusive doubly-linked list over the table SLOTS: nxt[s]/prv[s] index sibling
 * slots (-1 = end) and head/tail are slot indices, so insert is an O(1) append
 * and delete is an O(1) unlink — a delete-heavy map (e.g. an LRU) stays O(1) per
 * op instead of O(n) array-compaction. The list is rebuilt on rehash (slot
 * indices change) by walking the old list in order. It is slot-indexed, so one
 * pair of helpers serves every key type. */
static void tycho_ord_link(tycho_int *nxt, tycho_int *prv, tycho_int *head, tycho_int *tail, tycho_int s) {   /* append slot s to the tail */
    prv[s] = *tail; nxt[s] = -1;
    if (*tail >= 0) nxt[*tail] = s; else *head = s;
    *tail = s;
}
static void tycho_ord_unlink(tycho_int *nxt, tycho_int *prv, tycho_int *head, tycho_int *tail, tycho_int s) { /* remove slot s, keep order */
    if (prv[s] >= 0) nxt[prv[s]] = nxt[s]; else *head = nxt[s];
    if (nxt[s] >= 0) prv[nxt[s]] = prv[s]; else *tail = prv[s];
}

/* ---- hash seed (hash-flooding hardening) ----------------------------------
 * A random per-process key seeds the map hashes, so an attacker who controls
 * map keys cannot precompute colliding keys (an algorithmic-complexity DoS:
 * crafted collisions turn O(1) probes into O(n) chains). The seed is read once
 * from the OS at startup -- tycho_hash_seed_init() is emitted as the first
 * statement of main(), before any map is touched. keys()/`for k in m` iterate
 * in INSERTION order (independent of the seed), so the random seed never
 * changes a program's observable output -- only its internal bucket layout. */
static uint64_t tycho_hash_k0 = UINT64_C(0x736f6d6570736575);   /* default key; overwritten at startup */
static uint64_t tycho_hash_k1 = UINT64_C(0x646f72616e646f6d);
static uint64_t tycho_ik_seed = 0;

static void tycho_hash_seed_init(void) {
    uint64_t buf[3];
    FILE *f = fopen("/dev/urandom", "rb");
    int ok = (f && fread(buf, sizeof buf, 1, f) == 1);
    if (f) fclose(f);
    if (ok) {
        tycho_hash_k0 = buf[0]; tycho_hash_k1 = buf[1]; tycho_ik_seed = buf[2];
    } else {                                  /* fallback: time XOR pid (weaker, but never unseeded) */
        uint64_t t = (uint64_t)time(NULL) ^ ((uint64_t)getpid() << 16);
        tycho_hash_k0 ^= t; tycho_hash_k1 ^= t * UINT64_C(0x9e3779b97f4a7c15); tycho_ik_seed = t;
    }
}

/* SipHash-1-3 (1 compression round / 3 finalization rounds): a keyed PRF whose
 * output an attacker cannot predict without the per-process key. Fast enough to
 * be the default map hash; strong enough to defeat collision crafting. */
#define TYCHO_SIPROUND(v0,v1,v2,v3) do { \
    v0 += v1; v1 = (v1 << 13) | (v1 >> 51); v1 ^= v0; v0 = (v0 << 32) | (v0 >> 32); \
    v2 += v3; v3 = (v3 << 16) | (v3 >> 48); v3 ^= v2; \
    v0 += v3; v3 = (v3 << 21) | (v3 >> 43); v3 ^= v0; \
    v2 += v1; v1 = (v1 << 17) | (v1 >> 47); v1 ^= v2; v2 = (v2 << 32) | (v2 >> 32); \
} while (0)
static uint64_t tycho_siphash13(const unsigned char *in, uint64_t inlen, uint64_t k0, uint64_t k1) {
    uint64_t v0 = UINT64_C(0x736f6d6570736575) ^ k0;
    uint64_t v1 = UINT64_C(0x646f72616e646f6d) ^ k1;
    uint64_t v2 = UINT64_C(0x6c7967656e657261) ^ k0;
    uint64_t v3 = UINT64_C(0x7465646279746573) ^ k1;
    uint64_t b = inlen << 56;
    uint64_t whole = inlen - (inlen % 8);
    const unsigned char *end = in + whole;
    for (; in != end; in += 8) {
        /* one movq on a little-endian target; the byte-at-a-time spelling below
         * is the same value and stays for anything else */
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        uint64_t m; memcpy(&m, in, 8);
#else
        uint64_t m = (uint64_t)in[0] | ((uint64_t)in[1] << 8) | ((uint64_t)in[2] << 16) | ((uint64_t)in[3] << 24)
                        | ((uint64_t)in[4] << 32) | ((uint64_t)in[5] << 40) | ((uint64_t)in[6] << 48) | ((uint64_t)in[7] << 56);
#endif
        v3 ^= m; TYCHO_SIPROUND(v0, v1, v2, v3); v0 ^= m;
    }
    uint64_t left = inlen & 7;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    if (left >= 4) {   /* two overlapping loads cover 4..7 bytes without a per-byte loop */
        uint32_t lo, hi; memcpy(&lo, in, 4); memcpy(&hi, in + left - 4, 4);
        b |= (uint64_t)lo | ((uint64_t)hi << (8 * (left - 4)));
    } else for (uint64_t i = 0; i < left; i++) b |= (uint64_t)in[i] << (8 * i);
#else
    for (uint64_t i = 0; i < left; i++) b |= (uint64_t)in[i] << (8 * i);   /* tail bytes (no fallthrough switch) */
#endif
    v3 ^= b; TYCHO_SIPROUND(v0, v1, v2, v3); v0 ^= b;
    v2 ^= 0xff;
    TYCHO_SIPROUND(v0, v1, v2, v3); TYCHO_SIPROUND(v0, v1, v2, v3); TYCHO_SIPROUND(v0, v1, v2, v3);
    return v0 ^ v1 ^ v2 ^ v3;
}

static uint64_t tycho_si_hash(const char *s) {        /* keyed SipHash-1-3 */
    tycho_int n = tycho_str_len(s);   /* hash the true bytes (header length), not up to a NUL */
    return tycho_siphash13((const unsigned char *)tycho_str_data(s), (uint64_t)n, tycho_hash_k0, tycho_hash_k1);
}
/* Deterministic (cross-run stable) variants for the PUBLIC `hash(x)` builtin:
 * fixed keys/seed, never overwritten at startup, so the same value hashes the
 * same on every run and every machine -- usable for checksums and content
 * addressing. The MAP's internal hashing stays seeded (hash-flooding defense);
 * only the user-facing hash(x) is deterministic. */
#define TYCHO_HASH_DET_K0 UINT64_C(0x736f6d6570736575)   /* the SipHash reference key */
#define TYCHO_HASH_DET_K1 UINT64_C(0x646f72616e646f6d)
static uint64_t tycho_si_hash_det(const char *s) {
    tycho_int n = tycho_str_len(s);
    return tycho_siphash13((const unsigned char *)s, (uint64_t)n, TYCHO_HASH_DET_K0, TYCHO_HASH_DET_K1);
}

TychoMapSI tycho_map_si_with_cap(Arena *a, tycho_int cap) {
    tycho_map_cap_check(cap);
    TychoMapSI m; m.len = 0; m.ecount = 0;
    if (cap <= 0) { m.ekeys = NULL; m.evals = NULL; m.elive = NULL; m.idx = NULL; m.ecap = 0; m.icap = 0; return m; }
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    m.ecap = ec; m.icap = ic;
    m.ekeys = (char **)arena_alloc(a, (size_t)ec * sizeof(char *));
    m.evals = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    m.elive = (unsigned char *)arena_alloc(a, (size_t)ec);
    m.idx   = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) m.idx[i] = 0;
    return m;
}
/* find k, return its ENTRY index or -1 (index table is tombstone-free). */
static tycho_int tycho_map_si_find(TychoMapSI m, const char *k) {
    if (m.icap == 0) return -1;
    uint64_t mask = (uint64_t)m.icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(k) & mask); int e;
    while ((e = m.idx[i]) != 0) {
        if (tycho_str_cmp(m.ekeys[e - 1], k) == 0) return e - 1;
        i = (tycho_int)((i + 1) & mask);
    }
    return -1;
}
static void tycho_map_si_idx_put(TychoMapSI *m, tycho_int ei) {
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(m->ekeys[ei]) & mask);
    while (m->idx[i] != 0) i = (tycho_int)((i + 1) & mask);
    m->idx[i] = (int)(ei + 1);
}
static void tycho_map_si_idx_grow(Arena *a, TychoMapSI *m) {
    tycho_int ic = m->icap ? m->icap * 2 : 8;
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_si_idx_put(m, e);
}
static void tycho_map_si_compact(TychoMapSI *m) {   /* in-place, NO alloc: drop tombstones, keep order, rebuild index */
    tycho_int w = 0;
    for (tycho_int r = 0; r < m->ecount; r++) if (m->elive[r]) {
        if (w != r) { m->ekeys[w] = m->ekeys[r]; m->evals[w] = m->evals[r]; m->elive[w] = 1; }
        w++;
    }
    m->ecount = w;
    for (tycho_int i = 0; i < m->icap; i++) m->idx[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) tycho_map_si_idx_put(m, e);
}
static tycho_int tycho_map_si_append(Arena *a, TychoMapSI *m, char *k, tycho_int v) {
    if (m->ecount == m->ecap) {
        tycho_int dead = m->ecount - m->len;
        if (dead > m->ecap / 2) tycho_map_si_compact(m);
        else {
            tycho_int nc = m->ecap ? m->ecap * 2 : 8;
            char ** nk = (char **)arena_alloc(a, (size_t)nc * sizeof(char *));
            tycho_int * nv = (tycho_int *)arena_alloc(a, (size_t)nc * sizeof(tycho_int));
            unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)nc);
            for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
            m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = nc;
        }
    }
    if (m->ecount >= 2147483000L) { fprintf(stderr, "tycho: [string:int] map exceeds 2^31 entries\n"); abort(); }
    tycho_int e = m->ecount++;
    m->ekeys[e] = k; m->evals[e] = v; m->elive[e] = 1;
    return e;
}
/* reserve(m, n): pre-size for >= n entries, preserving live entries (see ii). */
void tycho_map_si_reserve(Arena *a, TychoMapSI *m, tycho_int cap) {
    tycho_map_cap_check(cap);
    if (cap == 0) return;
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    if (m->ecap >= ec && m->icap >= ic) return;
    char **nk = (char **)arena_alloc(a, (size_t)ec * sizeof(char **));
    tycho_int *nv = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)ec);
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
    m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = ec;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_si_idx_put(m, e);
}
void tycho_map_si_put(Arena *a, TychoMapSI *m, const char *k, tycho_int v) {
    tycho_int e = tycho_map_si_find(*m, k);
    if (e >= 0) { m->evals[e] = v; return; }
    if ((m->len + 1) * 2 > m->icap) tycho_map_si_idx_grow(a, m);
    tycho_int ne = tycho_map_si_append(a, m, tycho_str_copy(a, k), v);
    m->len++;
    tycho_map_si_idx_put(m, ne);
}
tycho_int *tycho_map_si_slotptr(Arena *a, TychoMapSI *m, const char *k) {
    tycho_int e = tycho_map_si_find(*m, k);
    if (e >= 0) return &m->evals[e];
    if ((m->len + 1) * 2 > m->icap) tycho_map_si_idx_grow(a, m);
    tycho_int ne = tycho_map_si_append(a, m, tycho_str_copy(a, k), 0L);
    m->len++;
    tycho_map_si_idx_put(m, ne);
    return &m->evals[ne];
}
void tycho_map_si_del(TychoMapSI *m, const char *k) {
    if (m->icap == 0) return;
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(k) & mask), found = -1;
    while (m->idx[i] != 0) {
        if (tycho_str_cmp(m->ekeys[m->idx[i] - 1], k) == 0) { found = i; break; }
        i = (tycho_int)((i + 1) & mask);
    }
    if (found < 0) return;
    tycho_int ei = m->idx[found] - 1;
    m->elive[ei] = 0; m->len--;
    tycho_int g = found;
    for (;;) {
        m->idx[g] = 0;
        tycho_int j = g;
        for (;;) {
            j = (tycho_int)((j + 1) & mask);
            if (m->idx[j] == 0) return;
            tycho_int h = (tycho_int)(tycho_si_hash(m->ekeys[m->idx[j] - 1]) & mask);
            if (g <= j) { if (g < h && h <= j) continue; }
            else        { if (g < h || h <= j) continue; }
            break;
        }
        m->idx[g] = m->idx[j]; g = j;
    }
}
TychoMapSI tycho_map_si_copy(Arena *a, TychoMapSI src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoMapSI r = tycho_map_si_with_cap(a, src.len ? src.len : 0);
    for (tycho_int e = 0; e < src.ecount; e++) if (src.elive[e]) tycho_map_si_put(a, &r, src.ekeys[e], src.evals[e]);
    return r;
}
TychoMapSI tycho_map_si_set(Arena *a, TychoMapSI m, const char *k, tycho_int v) {
    TychoMapSI r = tycho_map_si_copy(a, m); tycho_map_si_put(a, &r, k, v); return r;
}
TychoMapSI tycho_map_si_del_pure(Arena *a, TychoMapSI m, const char *k) {
    TychoMapSI r = tycho_map_si_copy(a, m); tycho_map_si_del(&r, k); return r;
}
tycho_int tycho_map_si_get(TychoMapSI m, const char *k, tycho_int dflt) {
    tycho_int e = tycho_map_si_find(m, k); return e < 0 ? dflt : m.evals[e];
}
int tycho_map_si_has(TychoMapSI m, const char *k) { return tycho_map_si_find(m, k) >= 0; }
TychoArrStr tycho_map_si_keys(Arena *a, TychoMapSI m) {
    TychoArrStr r = tycho_arr_str_with_cap(a, m.len);
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) tycho_arr_str_push(a, &r, m.ekeys[e]);
    return r;
}
int tycho_map_si_eq(TychoMapSI x, TychoMapSI y) {
    if (x.len != y.len) return 0;
    for (tycho_int e = 0; e < x.ecount; e++) if (x.elive[e]) {
        tycho_int s = tycho_map_si_find(y, x.ekeys[e]);
        if (s < 0 || y.evals[s] != x.evals[e]) return 0;
    }
    return 1;
}

/* ----------------------------------------------------------- Map(string,float)
 * Exactly TychoMapSI with `double` values (string keys, float values) — the
 * same open-addressing table, sharing tycho_map_live, tycho_si_hash, and its
 * (now-vestigial) tombstone sentinel. Only the value word's type differs. */
typedef struct { char **ekeys; double *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapSF;

TychoMapSF tycho_map_sf_with_cap(Arena *a, tycho_int cap) {
    tycho_map_cap_check(cap);
    TychoMapSF m; m.len = 0; m.ecount = 0;
    if (cap <= 0) { m.ekeys = NULL; m.evals = NULL; m.elive = NULL; m.idx = NULL; m.ecap = 0; m.icap = 0; return m; }
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    m.ecap = ec; m.icap = ic;
    m.ekeys = (char **)arena_alloc(a, (size_t)ec * sizeof(char *));
    m.evals = (double *)arena_alloc(a, (size_t)ec * sizeof(double));
    m.elive = (unsigned char *)arena_alloc(a, (size_t)ec);
    m.idx   = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) m.idx[i] = 0;
    return m;
}
/* find k, return its ENTRY index or -1 (index table is tombstone-free). */
static tycho_int tycho_map_sf_find(TychoMapSF m, const char *k) {
    if (m.icap == 0) return -1;
    uint64_t mask = (uint64_t)m.icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(k) & mask); int e;
    while ((e = m.idx[i]) != 0) {
        if (tycho_str_cmp(m.ekeys[e - 1], k) == 0) return e - 1;
        i = (tycho_int)((i + 1) & mask);
    }
    return -1;
}
static void tycho_map_sf_idx_put(TychoMapSF *m, tycho_int ei) {
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(m->ekeys[ei]) & mask);
    while (m->idx[i] != 0) i = (tycho_int)((i + 1) & mask);
    m->idx[i] = (int)(ei + 1);
}
static void tycho_map_sf_idx_grow(Arena *a, TychoMapSF *m) {
    tycho_int ic = m->icap ? m->icap * 2 : 8;
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_sf_idx_put(m, e);
}
static void tycho_map_sf_compact(TychoMapSF *m) {   /* in-place, NO alloc: drop tombstones, keep order, rebuild index */
    tycho_int w = 0;
    for (tycho_int r = 0; r < m->ecount; r++) if (m->elive[r]) {
        if (w != r) { m->ekeys[w] = m->ekeys[r]; m->evals[w] = m->evals[r]; m->elive[w] = 1; }
        w++;
    }
    m->ecount = w;
    for (tycho_int i = 0; i < m->icap; i++) m->idx[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) tycho_map_sf_idx_put(m, e);
}
static tycho_int tycho_map_sf_append(Arena *a, TychoMapSF *m, char *k, double v) {
    if (m->ecount == m->ecap) {
        tycho_int dead = m->ecount - m->len;
        if (dead > m->ecap / 2) tycho_map_sf_compact(m);
        else {
            tycho_int nc = m->ecap ? m->ecap * 2 : 8;
            char ** nk = (char **)arena_alloc(a, (size_t)nc * sizeof(char *));
            double * nv = (double *)arena_alloc(a, (size_t)nc * sizeof(double));
            unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)nc);
            for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
            m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = nc;
        }
    }
    if (m->ecount >= 2147483000L) { fprintf(stderr, "tycho: [string:float] map exceeds 2^31 entries\n"); abort(); }
    tycho_int e = m->ecount++;
    m->ekeys[e] = k; m->evals[e] = v; m->elive[e] = 1;
    return e;
}
/* reserve(m, n): pre-size for >= n entries, preserving live entries (see ii). */
void tycho_map_sf_reserve(Arena *a, TychoMapSF *m, tycho_int cap) {
    tycho_map_cap_check(cap);
    if (cap == 0) return;
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    if (m->ecap >= ec && m->icap >= ic) return;
    char **nk = (char **)arena_alloc(a, (size_t)ec * sizeof(char **));
    double *nv = (double *)arena_alloc(a, (size_t)ec * sizeof(double));
    unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)ec);
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
    m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = ec;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_sf_idx_put(m, e);
}
void tycho_map_sf_put(Arena *a, TychoMapSF *m, const char *k, double v) {
    tycho_int e = tycho_map_sf_find(*m, k);
    if (e >= 0) { m->evals[e] = v; return; }
    if ((m->len + 1) * 2 > m->icap) tycho_map_sf_idx_grow(a, m);
    tycho_int ne = tycho_map_sf_append(a, m, tycho_str_copy(a, k), v);
    m->len++;
    tycho_map_sf_idx_put(m, ne);
}
double *tycho_map_sf_slotptr(Arena *a, TychoMapSF *m, const char *k) {
    tycho_int e = tycho_map_sf_find(*m, k);
    if (e >= 0) return &m->evals[e];
    if ((m->len + 1) * 2 > m->icap) tycho_map_sf_idx_grow(a, m);
    tycho_int ne = tycho_map_sf_append(a, m, tycho_str_copy(a, k), 0.0);
    m->len++;
    tycho_map_sf_idx_put(m, ne);
    return &m->evals[ne];
}
void tycho_map_sf_del(TychoMapSF *m, const char *k) {
    if (m->icap == 0) return;
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_si_hash(k) & mask), found = -1;
    while (m->idx[i] != 0) {
        if (tycho_str_cmp(m->ekeys[m->idx[i] - 1], k) == 0) { found = i; break; }
        i = (tycho_int)((i + 1) & mask);
    }
    if (found < 0) return;
    tycho_int ei = m->idx[found] - 1;
    m->elive[ei] = 0; m->len--;
    tycho_int g = found;
    for (;;) {
        m->idx[g] = 0;
        tycho_int j = g;
        for (;;) {
            j = (tycho_int)((j + 1) & mask);
            if (m->idx[j] == 0) return;
            tycho_int h = (tycho_int)(tycho_si_hash(m->ekeys[m->idx[j] - 1]) & mask);
            if (g <= j) { if (g < h && h <= j) continue; }
            else        { if (g < h || h <= j) continue; }
            break;
        }
        m->idx[g] = m->idx[j]; g = j;
    }
}
TychoMapSF tycho_map_sf_copy(Arena *a, TychoMapSF src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoMapSF r = tycho_map_sf_with_cap(a, src.len ? src.len : 0);
    for (tycho_int e = 0; e < src.ecount; e++) if (src.elive[e]) tycho_map_sf_put(a, &r, src.ekeys[e], src.evals[e]);
    return r;
}
TychoMapSF tycho_map_sf_set(Arena *a, TychoMapSF m, const char *k, double v) {
    TychoMapSF r = tycho_map_sf_copy(a, m); tycho_map_sf_put(a, &r, k, v); return r;
}
TychoMapSF tycho_map_sf_del_pure(Arena *a, TychoMapSF m, const char *k) {
    TychoMapSF r = tycho_map_sf_copy(a, m); tycho_map_sf_del(&r, k); return r;
}
double tycho_map_sf_get(TychoMapSF m, const char *k, double dflt) {
    tycho_int e = tycho_map_sf_find(m, k); return e < 0 ? dflt : m.evals[e];
}
int tycho_map_sf_has(TychoMapSF m, const char *k) { return tycho_map_sf_find(m, k) >= 0; }
TychoArrStr tycho_map_sf_keys(Arena *a, TychoMapSF m) {
    TychoArrStr r = tycho_arr_str_with_cap(a, m.len);
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) tycho_arr_str_push(a, &r, m.ekeys[e]);
    return r;
}
int tycho_map_sf_eq(TychoMapSF x, TychoMapSF y) {
    if (x.len != y.len) return 0;
    for (tycho_int e = 0; e < x.ecount; e++) if (x.elive[e]) {
        tycho_int s = tycho_map_sf_find(y, x.ekeys[e]);
        if (s < 0 || y.evals[s] != x.evals[e]) return 0;
    }
    return 1;
}

/* ------------------------------------------------------------- Map(int, V)
 * Int-keyed maps (TychoMapII: int->int, TychoMapIF: int->float). Same open-
 * addressing table as the string-keyed maps, but the key is a `tycho_int` value, so
 * there is no NULL/sentinel free in the key array (0 is a real key): an `occ`
 * byte per slot tracks 0=empty / 1=live instead (delete backward-shifts, so the
 * vestigial 2=tombstone is never set). Keys are plain values (no arena copy).
 * tycho_ik_hash mixes the bits so sequential int keys do not cluster. */
static uint64_t tycho_ik_hash(tycho_int k) {        /* seeded SplitMix64 finalizer */
    uint64_t x = ((uint64_t)k ^ tycho_ik_seed) + UINT64_C(0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)) * UINT64_C(0x94d049bb133111eb);
    return x ^ (x >> 31);
}
/* Integer map keys do not need the SplitMix finalizer. With a power-of-two
 * table and odd multiplier, k -> k*odd is a permutation modulo 2^64, so
 * distinct 64-bit keys cannot collide; XOR with the per-process seed is also
 * bijective. This is the same property the C table uses, without weakening
 * hash-flood resistance for integer keys. */
static uint64_t tycho_ik_hash_map(tycho_int k) {
    return ((uint64_t)k * UINT64_C(0x9e3779b97f4a7c15)) ^ tycho_ik_seed;
}
static uint64_t tycho_ik_hash_det(tycho_int k) {    /* deterministic twin: fixed seed (the golden ratio gamma) */
    uint64_t x = ((uint64_t)k ^ UINT64_C(0x9e3779b97f4a7c15)) + UINT64_C(0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)) * UINT64_C(0x94d049bb133111eb);
    return x ^ (x >> 31);
}
/* Equal floating-point zeroes (including -0.0) must share a hash when nested
 * inside composite map keys. Return canonicalized IEEE-754 bits for both paths. */
static tycho_int tycho_float_hashbits(double x) {
    union { double d; tycho_int i; } bits;
    if (x == 0.0) x = 0.0;
    bits.d = x;
    return bits.i;
}
/* Deep hash of a scalar array, for composite map keys. Order-SENSITIVE (the multiply
 * runs before the xor), seeded from the per-process key, folding each element's hash
 * so equal-by-== arrays hash equal. Composite-element arrays get a generated hash. */
uint64_t tycho_arr_int_hash(TychoArrInt x) {
    uint64_t h = tycho_hash_k0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_ik_hash(x.data[i]);
    return h;
}
uint64_t tycho_arr_int_hash_det(TychoArrInt x) {
    uint64_t h = TYCHO_HASH_DET_K0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_ik_hash_det(x.data[i]);
    return h;
}
uint64_t tycho_arr_float_hash(TychoArrFloat x) {
    uint64_t h = tycho_hash_k0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_ik_hash(tycho_float_hashbits(x.data[i]));
    return h;
}
uint64_t tycho_arr_float_hash_det(TychoArrFloat x) {
    uint64_t h = TYCHO_HASH_DET_K0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_ik_hash_det(tycho_float_hashbits(x.data[i]));
    return h;
}
uint64_t tycho_arr_str_hash(TychoArrStr x) {
    uint64_t h = tycho_hash_k0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_si_hash(x.data[i]);
    return h;
}
uint64_t tycho_arr_str_hash_det(TychoArrStr x) {
    uint64_t h = TYCHO_HASH_DET_K0;
    for (tycho_int i = 0; i < x.len; i++) h = h * UINT64_C(1099511628211) ^ tycho_si_hash_det(x.data[i]);
    return h;
}

typedef struct { tycho_int *ekeys; tycho_int *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapII;
typedef struct { tycho_int *ekeys; double *evals; unsigned char *elive; int *idx; tycho_int len, ecount, ecap, icap; } TychoMapIF;

TychoMapII tycho_map_ii_with_cap(Arena *a, tycho_int cap) {
    tycho_map_cap_check(cap);
    TychoMapII m; m.len = 0; m.ecount = 0;
    if (cap <= 0) { m.ekeys = NULL; m.evals = NULL; m.elive = NULL; m.idx = NULL; m.ecap = 0; m.icap = 0; return m; }
    tycho_int ec = 8; while (ec < cap) ec *= 2;               /* entry capacity >= cap */
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;           /* index capacity, load <= 0.5 */
    m.ecap = ec; m.icap = ic;
    m.ekeys = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    m.evals = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    m.elive = (unsigned char *)arena_alloc(a, (size_t)ec);
    m.idx   = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) m.idx[i] = 0;
    return m;
}
/* find k, return its ENTRY index or -1. The index table is tombstone-free
 * (delete backward-shifts it), so every non-zero slot points at a LIVE entry. */
static tycho_int tycho_map_ii_find(TychoMapII m, tycho_int k) {
    if (m.icap == 0) return -1;
    uint64_t mask = (uint64_t)m.icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(k) & mask); int e;
    while ((e = m.idx[i]) != 0) {
        if (m.ekeys[e - 1] == k) return e - 1;
        i = (tycho_int)((i + 1) & mask);
    }
    return -1;
}
static void tycho_map_ii_idx_put(TychoMapII *m, tycho_int ei) {   /* place entry ei into the (tombstone-free) index */
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(m->ekeys[ei]) & mask);
    while (m->idx[i] != 0) i = (tycho_int)((i + 1) & mask);
    m->idx[i] = (int)(ei + 1);
}
static void tycho_map_ii_idx_grow(Arena *a, TychoMapII *m) { /* double the index, re-hash live entries */
    tycho_int ic = m->icap ? m->icap * 2 : 8;
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_ii_idx_put(m, e);
}
static void tycho_map_ii_compact(TychoMapII *m) {           /* in-place, NO alloc: drop tombstones, keep order, rebuild index */
    tycho_int w = 0;
    for (tycho_int r = 0; r < m->ecount; r++) if (m->elive[r]) {
        if (w != r) { m->ekeys[w] = m->ekeys[r]; m->evals[w] = m->evals[r]; m->elive[w] = 1; }
        w++;
    }
    m->ecount = w;                                          /* == len */
    for (tycho_int i = 0; i < m->icap; i++) m->idx[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) tycho_map_ii_idx_put(m, e);
}
static tycho_int tycho_map_ii_append(Arena *a, TychoMapII *m, tycho_int k, tycho_int v) {
    if (m->ecount == m->ecap) {
        tycho_int dead = m->ecount - m->len;
        if (dead > m->ecap / 2) tycho_map_ii_compact(m);    /* reclaim tombstones in place -> churn bound (bench/lru) */
        else {                                              /* grow entries by doubling */
            tycho_int nc = m->ecap ? m->ecap * 2 : 8;
            tycho_int *nk = (tycho_int *)arena_alloc(a, (size_t)nc * sizeof(tycho_int));
            tycho_int *nv = (tycho_int *)arena_alloc(a, (size_t)nc * sizeof(tycho_int));
            unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)nc);
            for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
            m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = nc;
        }
    }
    if (m->ecount >= 2147483000L) { fprintf(stderr, "tycho: [int:int] map exceeds 2^31 entries\n"); abort(); }
    tycho_int e = m->ecount++;
    m->ekeys[e] = k; m->evals[e] = v; m->elive[e] = 1;
    return e;
}
void tycho_map_ii_reserve(Arena *a, TychoMapII *m, tycho_int cap) {
    tycho_map_cap_check(cap);
    if (cap == 0) return;
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    if (m->ecap >= ec && m->icap >= ic) return;
    tycho_int *nk = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    tycho_int *nv = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)ec);
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
    m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = ec;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_ii_idx_put(m, e);
}
void tycho_map_ii_put(Arena *a, TychoMapII *m, tycho_int k, tycho_int v) {
    tycho_int e = tycho_map_ii_find(*m, k);
    if (e >= 0) { m->evals[e] = v; return; }                /* update existing */
    if ((m->len + 1) * 2 > m->icap) tycho_map_ii_idx_grow(a, m);
    tycho_int ne = tycho_map_ii_append(a, m, k, v);
    m->len++;
    tycho_map_ii_idx_put(m, ne);
}
/* find-or-insert k, return &entry value (#2). See tycho_map_si_slotptr; zero is 0. */
tycho_int *tycho_map_ii_slotptr(Arena *a, TychoMapII *m, tycho_int k) {
    tycho_int e = tycho_map_ii_find(*m, k);
    if (e >= 0) return &m->evals[e];
    if ((m->len + 1) * 2 > m->icap) tycho_map_ii_idx_grow(a, m);
    tycho_int ne = tycho_map_ii_append(a, m, k, 0L);
    m->len++;
    tycho_map_ii_idx_put(m, ne);
    return &m->evals[ne];
}
void tycho_map_ii_del(TychoMapII *m, tycho_int k) {
    if (m->icap == 0) return;
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(k) & mask), found = -1;   /* locate k's index slot */
    while (m->idx[i] != 0) {
        if (m->ekeys[m->idx[i] - 1] == k) { found = i; break; }
        i = (tycho_int)((i + 1) & mask);
    }
    if (found < 0) return;
    tycho_int ei = m->idx[found] - 1;
    m->elive[ei] = 0; m->len--;                             /* tombstone the entry; entries array keeps insertion order */
    tycho_int g = found;                                         /* backward-shift the index to drop slot `found` (index stays tombstone-free) */
    for (;;) {
        m->idx[g] = 0;                                      /* g is the gap */
        tycho_int j = g;
        for (;;) {
            j = (tycho_int)((j + 1) & mask);
            if (m->idx[j] == 0) return;                     /* chain ended at an empty slot */
            tycho_int h = (tycho_int)(tycho_ik_hash_map(m->ekeys[m->idx[j] - 1]) & mask);   /* home slot of the entry at j */
            if (g <= j) { if (g < h && h <= j) continue; }  /* h cyclically in (g,j]: must stay */
            else        { if (g < h || h <= j) continue; }
            break;                                          /* entry at j can slide back into the gap */
        }
        m->idx[g] = m->idx[j]; g = j;
    }
}
TychoMapII tycho_map_ii_copy(Arena *a, TychoMapII src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoMapII r = tycho_map_ii_with_cap(a, src.len ? src.len : 0);
    for (tycho_int e = 0; e < src.ecount; e++) if (src.elive[e]) tycho_map_ii_put(a, &r, src.ekeys[e], src.evals[e]);
    return r;
}
TychoMapII tycho_map_ii_set(Arena *a, TychoMapII m, tycho_int k, tycho_int v) {
    TychoMapII r = tycho_map_ii_copy(a, m); tycho_map_ii_put(a, &r, k, v); return r;
}
TychoMapII tycho_map_ii_del_pure(Arena *a, TychoMapII m, tycho_int k) {
    TychoMapII r = tycho_map_ii_copy(a, m); tycho_map_ii_del(&r, k); return r;
}
tycho_int tycho_map_ii_get(TychoMapII m, tycho_int k, tycho_int dflt) {
    tycho_int e = tycho_map_ii_find(m, k); return e < 0 ? dflt : m.evals[e];
}
int tycho_map_ii_has(TychoMapII m, tycho_int k) { return tycho_map_ii_find(m, k) >= 0; }
TychoArrInt tycho_map_ii_keys(Arena *a, TychoMapII m) {
    TychoArrInt r = tycho_arr_int_with_cap(a, m.len);
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) tycho_arr_int_push(a, &r, m.ekeys[e]);
    return r;
}
int tycho_map_ii_eq(TychoMapII x, TychoMapII y) {
    if (x.len != y.len) return 0;
    for (tycho_int e = 0; e < x.ecount; e++) if (x.elive[e]) {
        tycho_int s = tycho_map_ii_find(y, x.ekeys[e]);
        if (s < 0 || y.evals[s] != x.evals[e]) return 0;
    }
    return 1;
}

/* TychoMapIF: identical table, double values. */
TychoMapIF tycho_map_if_with_cap(Arena *a, tycho_int cap) {
    tycho_map_cap_check(cap);
    TychoMapIF m; m.len = 0; m.ecount = 0;
    if (cap <= 0) { m.ekeys = NULL; m.evals = NULL; m.elive = NULL; m.idx = NULL; m.ecap = 0; m.icap = 0; return m; }
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    m.ecap = ec; m.icap = ic;
    m.ekeys = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int));
    m.evals = (double *)arena_alloc(a, (size_t)ec * sizeof(double));
    m.elive = (unsigned char *)arena_alloc(a, (size_t)ec);
    m.idx   = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) m.idx[i] = 0;
    return m;
}
/* find k, return its ENTRY index or -1 (index table is tombstone-free). */
static tycho_int tycho_map_if_find(TychoMapIF m, tycho_int k) {
    if (m.icap == 0) return -1;
    uint64_t mask = (uint64_t)m.icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(k) & mask); int e;
    while ((e = m.idx[i]) != 0) {
        if (m.ekeys[e - 1] == k) return e - 1;
        i = (tycho_int)((i + 1) & mask);
    }
    return -1;
}
static void tycho_map_if_idx_put(TychoMapIF *m, tycho_int ei) {
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(m->ekeys[ei]) & mask);
    while (m->idx[i] != 0) i = (tycho_int)((i + 1) & mask);
    m->idx[i] = (int)(ei + 1);
}
static void tycho_map_if_idx_grow(Arena *a, TychoMapIF *m) {
    tycho_int ic = m->icap ? m->icap * 2 : 8;
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_if_idx_put(m, e);
}
static void tycho_map_if_compact(TychoMapIF *m) {   /* in-place, NO alloc: drop tombstones, keep order, rebuild index */
    tycho_int w = 0;
    for (tycho_int r = 0; r < m->ecount; r++) if (m->elive[r]) {
        if (w != r) { m->ekeys[w] = m->ekeys[r]; m->evals[w] = m->evals[r]; m->elive[w] = 1; }
        w++;
    }
    m->ecount = w;
    for (tycho_int i = 0; i < m->icap; i++) m->idx[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) tycho_map_if_idx_put(m, e);
}
static tycho_int tycho_map_if_append(Arena *a, TychoMapIF *m, tycho_int k, double v) {
    if (m->ecount == m->ecap) {
        tycho_int dead = m->ecount - m->len;
        if (dead > m->ecap / 2) tycho_map_if_compact(m);
        else {
            tycho_int nc = m->ecap ? m->ecap * 2 : 8;
            tycho_int * nk = (tycho_int *)arena_alloc(a, (size_t)nc * sizeof(tycho_int));
            double * nv = (double *)arena_alloc(a, (size_t)nc * sizeof(double));
            unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)nc);
            for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
            m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = nc;
        }
    }
    if (m->ecount >= 2147483000L) { fprintf(stderr, "tycho: [int:float] map exceeds 2^31 entries\n"); abort(); }
    tycho_int e = m->ecount++;
    m->ekeys[e] = k; m->evals[e] = v; m->elive[e] = 1;
    return e;
}
/* reserve(m, n): pre-size for >= n entries, preserving live entries (see ii). */
void tycho_map_if_reserve(Arena *a, TychoMapIF *m, tycho_int cap) {
    tycho_map_cap_check(cap);
    if (cap == 0) return;
    tycho_int ec = 8; while (ec < cap) ec *= 2;
    tycho_int ic = 8; while (ic < cap * 2) ic *= 2;
    if (m->ecap >= ec && m->icap >= ic) return;
    tycho_int *nk = (tycho_int *)arena_alloc(a, (size_t)ec * sizeof(tycho_int *));
    double *nv = (double *)arena_alloc(a, (size_t)ec * sizeof(double));
    unsigned char *nl = (unsigned char *)arena_alloc(a, (size_t)ec);
    int *ni = (int *)arena_alloc(a, (size_t)ic * sizeof(int));
    for (tycho_int i = 0; i < ic; i++) ni[i] = 0;
    for (tycho_int e = 0; e < m->ecount; e++) { nk[e] = m->ekeys[e]; nv[e] = m->evals[e]; nl[e] = m->elive[e]; }
    m->ekeys = nk; m->evals = nv; m->elive = nl; m->ecap = ec;
    m->idx = ni; m->icap = ic;
    for (tycho_int e = 0; e < m->ecount; e++) if (m->elive[e]) tycho_map_if_idx_put(m, e);
}
void tycho_map_if_put(Arena *a, TychoMapIF *m, tycho_int k, double v) {
    tycho_int e = tycho_map_if_find(*m, k);
    if (e >= 0) { m->evals[e] = v; return; }
    if ((m->len + 1) * 2 > m->icap) tycho_map_if_idx_grow(a, m);
    tycho_int ne = tycho_map_if_append(a, m, k, v);
    m->len++;
    tycho_map_if_idx_put(m, ne);
}
double *tycho_map_if_slotptr(Arena *a, TychoMapIF *m, tycho_int k) {
    tycho_int e = tycho_map_if_find(*m, k);
    if (e >= 0) return &m->evals[e];
    if ((m->len + 1) * 2 > m->icap) tycho_map_if_idx_grow(a, m);
    tycho_int ne = tycho_map_if_append(a, m, k, 0.0);
    m->len++;
    tycho_map_if_idx_put(m, ne);
    return &m->evals[ne];
}
void tycho_map_if_del(TychoMapIF *m, tycho_int k) {
    if (m->icap == 0) return;
    uint64_t mask = (uint64_t)m->icap - 1;
    tycho_int i = (tycho_int)(tycho_ik_hash_map(k) & mask), found = -1;
    while (m->idx[i] != 0) {
        if (m->ekeys[m->idx[i] - 1] == k) { found = i; break; }
        i = (tycho_int)((i + 1) & mask);
    }
    if (found < 0) return;
    tycho_int ei = m->idx[found] - 1;
    m->elive[ei] = 0; m->len--;
    tycho_int g = found;
    for (;;) {
        m->idx[g] = 0;
        tycho_int j = g;
        for (;;) {
            j = (tycho_int)((j + 1) & mask);
            if (m->idx[j] == 0) return;
            tycho_int h = (tycho_int)(tycho_ik_hash_map(m->ekeys[m->idx[j] - 1]) & mask);
            if (g <= j) { if (g < h && h <= j) continue; }
            else        { if (g < h || h <= j) continue; }
            break;
        }
        m->idx[g] = m->idx[j]; g = j;
    }
}
TychoMapIF tycho_map_if_copy(Arena *a, TychoMapIF src) {
    if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_copy();
    TychoMapIF r = tycho_map_if_with_cap(a, src.len ? src.len : 0);
    for (tycho_int e = 0; e < src.ecount; e++) if (src.elive[e]) tycho_map_if_put(a, &r, src.ekeys[e], src.evals[e]);
    return r;
}
TychoMapIF tycho_map_if_set(Arena *a, TychoMapIF m, tycho_int k, double v) {
    TychoMapIF r = tycho_map_if_copy(a, m); tycho_map_if_put(a, &r, k, v); return r;
}
TychoMapIF tycho_map_if_del_pure(Arena *a, TychoMapIF m, tycho_int k) {
    TychoMapIF r = tycho_map_if_copy(a, m); tycho_map_if_del(&r, k); return r;
}
double tycho_map_if_get(TychoMapIF m, tycho_int k, double dflt) {
    tycho_int e = tycho_map_if_find(m, k); return e < 0 ? dflt : m.evals[e];
}
int tycho_map_if_has(TychoMapIF m, tycho_int k) { return tycho_map_if_find(m, k) >= 0; }
TychoArrInt tycho_map_if_keys(Arena *a, TychoMapIF m) {
    TychoArrInt r = tycho_arr_int_with_cap(a, m.len);
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) tycho_arr_int_push(a, &r, m.ekeys[e]);
    return r;
}
int tycho_map_if_eq(TychoMapIF x, TychoMapIF y) {
    if (x.len != y.len) return 0;
    for (tycho_int e = 0; e < x.ecount; e++) if (x.elive[e]) {
        tycho_int s = tycho_map_if_find(y, x.ekeys[e]);
        if (s < 0 || y.evals[s] != x.evals[e]) return 0;
    }
    return 1;
}

void tycho_map_si_recycle(Arena *a, TychoMapSI m) {
    for (tycho_int e = 0; e < m.ecount; e++) tycho_str_recycle(a, m.ekeys[e]);
    if (m.ecap > 0) {
        arena_recycle(a, m.ekeys, (size_t)m.ecap * sizeof(*m.ekeys));
        arena_recycle(a, m.evals, (size_t)m.ecap * sizeof(*m.evals));
        arena_recycle(a, m.elive, (size_t)m.ecap);
    }
    if (m.icap > 0) arena_recycle(a, m.idx, (size_t)m.icap * sizeof(*m.idx));
}
void tycho_map_sf_recycle(Arena *a, TychoMapSF m) {
    for (tycho_int e = 0; e < m.ecount; e++) tycho_str_recycle(a, m.ekeys[e]);
    if (m.ecap > 0) {
        arena_recycle(a, m.ekeys, (size_t)m.ecap * sizeof(*m.ekeys));
        arena_recycle(a, m.evals, (size_t)m.ecap * sizeof(*m.evals));
        arena_recycle(a, m.elive, (size_t)m.ecap);
    }
    if (m.icap > 0) arena_recycle(a, m.idx, (size_t)m.icap * sizeof(*m.idx));
}
void tycho_map_ii_recycle(Arena *a, TychoMapII m) {
    if (m.ecap > 0) {
        arena_recycle(a, m.ekeys, (size_t)m.ecap * sizeof(*m.ekeys));
        arena_recycle(a, m.evals, (size_t)m.ecap * sizeof(*m.evals));
        arena_recycle(a, m.elive, (size_t)m.ecap);
    }
    if (m.icap > 0) arena_recycle(a, m.idx, (size_t)m.icap * sizeof(*m.idx));
}
void tycho_map_if_recycle(Arena *a, TychoMapIF m) {
    if (m.ecap > 0) {
        arena_recycle(a, m.ekeys, (size_t)m.ecap * sizeof(*m.ekeys));
        arena_recycle(a, m.evals, (size_t)m.ecap * sizeof(*m.evals));
        arena_recycle(a, m.elive, (size_t)m.ecap);
    }
    if (m.icap > 0) arena_recycle(a, m.idx, (size_t)m.icap * sizeof(*m.idx));
}

/* ---- str() of built-in containers (F5) ------------------------------------
 * Render an aggregate to a length-headered Tycho string for str()/println.
 * Format: arrays `[e0, e1]`, maps `[k: v]` (string keys raw, no quotes -- str
 * of a string is identity), elements joined by ", ". Maps iterate in insertion
 * order (the nxt/head list), so output is deterministic and seed-invariant.
 * Composite-element arrays/maps get a generated tycho_str_* helper instead;
 * these four fixed-element families live here (shared, one definition). Built
 * by folding tycho_str_concat -- O(n^2) in piece count, fine for a debug print. */
char *tycho_arr_int_str(Arena *a, TychoArrInt xs) {
    char *r = tycho_str_from_c(a, "[");
    for (tycho_int i = 0; i < xs.len; i++) {
        if (i) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", "));
        r = tycho_str_concat(a, r, tycho_int_to_str(a, xs.data[i]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_arr_float_str(Arena *a, TychoArrFloat xs) {
    char *r = tycho_str_from_c(a, "[");
    for (tycho_int i = 0; i < xs.len; i++) {
        if (i) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", "));
        r = tycho_str_concat(a, r, tycho_float_to_str(a, xs.data[i]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_arr_str_str(Arena *a, TychoArrStr xs) {
    char *r = tycho_str_from_c(a, "[");
    for (tycho_int i = 0; i < xs.len; i++) {
        if (i) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", "));
        r = tycho_str_concat(a, r, xs.data[i]);   /* string element: raw (str is identity) */
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_map_si_str(Arena *a, TychoMapSI m) {
    char *r = tycho_str_from_c(a, "["); int first = 1;
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) {
        if (!first) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", ")); first = 0;
        r = tycho_str_concat(a, r, m.ekeys[e]);
        r = tycho_str_concat(a, r, tycho_str_from_c(a, ": "));
        r = tycho_str_concat(a, r, tycho_int_to_str(a, m.evals[e]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_map_sf_str(Arena *a, TychoMapSF m) {
    char *r = tycho_str_from_c(a, "["); int first = 1;
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) {
        if (!first) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", ")); first = 0;
        r = tycho_str_concat(a, r, m.ekeys[e]);
        r = tycho_str_concat(a, r, tycho_str_from_c(a, ": "));
        r = tycho_str_concat(a, r, tycho_float_to_str(a, m.evals[e]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_map_ii_str(Arena *a, TychoMapII m) {
    char *r = tycho_str_from_c(a, "["); int first = 1;
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) {
        if (!first) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", ")); first = 0;
        r = tycho_str_concat(a, r, tycho_int_to_str(a, m.ekeys[e]));
        r = tycho_str_concat(a, r, tycho_str_from_c(a, ": "));
        r = tycho_str_concat(a, r, tycho_int_to_str(a, m.evals[e]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}
char *tycho_map_if_str(Arena *a, TychoMapIF m) {
    char *r = tycho_str_from_c(a, "["); int first = 1;
    for (tycho_int e = 0; e < m.ecount; e++) if (m.elive[e]) {
        if (!first) r = tycho_str_concat(a, r, tycho_str_from_c(a, ", ")); first = 0;
        r = tycho_str_concat(a, r, tycho_int_to_str(a, m.ekeys[e]));
        r = tycho_str_concat(a, r, tycho_str_from_c(a, ": "));
        r = tycho_str_concat(a, r, tycho_float_to_str(a, m.evals[e]));
    }
    return tycho_str_concat(a, r, tycho_str_from_c(a, "]"));
}

/* Element-wise arithmetic on two growable [T] arrays needs equal lengths, and a
 * [T] length is only known at runtime. A mismatch is a bug in the program, not
 * a value to invent a result for -- padding the short side or truncating the
 * long one would both be a silent wrong answer -- so name BOTH lengths and die,
 * the same shape as an out-of-bounds index (tycho_f2i and tycho_cap_check near
 * the top of this file are the model; see the note left in their place).
 * A fixed [N]T mismatch never reaches here: N is static, so the compiler
 * refuses it outright. */
static void tycho_ew_len_at(tycho_int a, tycho_int b, const char *tycho_sf, int tycho_sl) {
    fprintf(stderr, "tycho: element-wise arithmetic on arrays of different lengths "
                    "(%" TY_PRId " and %" TY_PRId ")\n", a, b);
    TYCHO_EXIT();
}
static TYCHO_UNUSED void tycho_ew_len(tycho_int a, tycho_int b) { tycho_ew_len_at(a, b, 0, 0); }

/* SHA-256 used by the CLI tree hasher. The pure-Tycho implementation remains
 * available for streaming users; this C path is a per-file fast path. */
static uint32_t tycho_sha_rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }
/* SHA-NI compression for whole-file hashing, adapted from Jeffrey Walton's
 * public-domain SHA-Intrinsics (Intel/miTLS); only the loop bound changed. */
#ifdef TYCHO_SHA_NI
static int tycho_sha256_has_shani(void) {
    return __builtin_cpu_supports("sha") && __builtin_cpu_supports("sse4.1");
}
__attribute__((target("sha,sse4.1")))
static void tycho_sha256_compress_shani(uint32_t state[8], const unsigned char *data, size_t blocks)
{
    __m128i STATE0, STATE1;
    __m128i MSG, TMP;
    __m128i MSG0, MSG1, MSG2, MSG3;
    __m128i ABEF_SAVE, CDGH_SAVE;
    const __m128i MASK = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);

    TMP = _mm_loadu_si128((const __m128i*) &state[0]);
    STATE1 = _mm_loadu_si128((const __m128i*) &state[4]);

    TMP = _mm_shuffle_epi32(TMP, 0xB1);
    STATE1 = _mm_shuffle_epi32(STATE1, 0x1B);
    STATE0 = _mm_alignr_epi8(TMP, STATE1, 8);
    STATE1 = _mm_blend_epi16(STATE1, TMP, 0xF0);

    for (size_t blk = 0; blk < blocks; blk++)
    {
        ABEF_SAVE = STATE0;
        CDGH_SAVE = STATE1;

        MSG = _mm_loadu_si128((const __m128i*) (data+0));
        MSG0 = _mm_shuffle_epi8(MSG, MASK);
        MSG = _mm_add_epi32(MSG0, _mm_set_epi64x(0xE9B5DBA5B5C0FBCFULL, 0x71374491428A2F98ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);

        MSG1 = _mm_loadu_si128((const __m128i*) (data+16));
        MSG1 = _mm_shuffle_epi8(MSG1, MASK);
        MSG = _mm_add_epi32(MSG1, _mm_set_epi64x(0xAB1C5ED5923F82A4ULL, 0x59F111F13956C25BULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG0 = _mm_sha256msg1_epu32(MSG0, MSG1);

        MSG2 = _mm_loadu_si128((const __m128i*) (data+32));
        MSG2 = _mm_shuffle_epi8(MSG2, MASK);
        MSG = _mm_add_epi32(MSG2, _mm_set_epi64x(0x550C7DC3243185BEULL, 0x12835B01D807AA98ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG1 = _mm_sha256msg1_epu32(MSG1, MSG2);

        MSG3 = _mm_loadu_si128((const __m128i*) (data+48));
        MSG3 = _mm_shuffle_epi8(MSG3, MASK);
        MSG = _mm_add_epi32(MSG3, _mm_set_epi64x(0xC19BF1749BDC06A7ULL, 0x80DEB1FE72BE5D74ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG3, MSG2, 4);
        MSG0 = _mm_add_epi32(MSG0, TMP);
        MSG0 = _mm_sha256msg2_epu32(MSG0, MSG3);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG2 = _mm_sha256msg1_epu32(MSG2, MSG3);

        MSG = _mm_add_epi32(MSG0, _mm_set_epi64x(0x240CA1CC0FC19DC6ULL, 0xEFBE4786E49B69C1ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG0, MSG3, 4);
        MSG1 = _mm_add_epi32(MSG1, TMP);
        MSG1 = _mm_sha256msg2_epu32(MSG1, MSG0);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG3 = _mm_sha256msg1_epu32(MSG3, MSG0);

        MSG = _mm_add_epi32(MSG1, _mm_set_epi64x(0x76F988DA5CB0A9DCULL, 0x4A7484AA2DE92C6FULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG1, MSG0, 4);
        MSG2 = _mm_add_epi32(MSG2, TMP);
        MSG2 = _mm_sha256msg2_epu32(MSG2, MSG1);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG0 = _mm_sha256msg1_epu32(MSG0, MSG1);

        MSG = _mm_add_epi32(MSG2, _mm_set_epi64x(0xBF597FC7B00327C8ULL, 0xA831C66D983E5152ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG2, MSG1, 4);
        MSG3 = _mm_add_epi32(MSG3, TMP);
        MSG3 = _mm_sha256msg2_epu32(MSG3, MSG2);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG1 = _mm_sha256msg1_epu32(MSG1, MSG2);

        MSG = _mm_add_epi32(MSG3, _mm_set_epi64x(0x1429296706CA6351ULL,  0xD5A79147C6E00BF3ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG3, MSG2, 4);
        MSG0 = _mm_add_epi32(MSG0, TMP);
        MSG0 = _mm_sha256msg2_epu32(MSG0, MSG3);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG2 = _mm_sha256msg1_epu32(MSG2, MSG3);

        MSG = _mm_add_epi32(MSG0, _mm_set_epi64x(0x53380D134D2C6DFCULL, 0x2E1B213827B70A85ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG0, MSG3, 4);
        MSG1 = _mm_add_epi32(MSG1, TMP);
        MSG1 = _mm_sha256msg2_epu32(MSG1, MSG0);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG3 = _mm_sha256msg1_epu32(MSG3, MSG0);

        MSG = _mm_add_epi32(MSG1, _mm_set_epi64x(0x92722C8581C2C92EULL, 0x766A0ABB650A7354ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG1, MSG0, 4);
        MSG2 = _mm_add_epi32(MSG2, TMP);
        MSG2 = _mm_sha256msg2_epu32(MSG2, MSG1);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG0 = _mm_sha256msg1_epu32(MSG0, MSG1);

        MSG = _mm_add_epi32(MSG2, _mm_set_epi64x(0xC76C51A3C24B8B70ULL, 0xA81A664BA2BFE8A1ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG2, MSG1, 4);
        MSG3 = _mm_add_epi32(MSG3, TMP);
        MSG3 = _mm_sha256msg2_epu32(MSG3, MSG2);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG1 = _mm_sha256msg1_epu32(MSG1, MSG2);

        MSG = _mm_add_epi32(MSG3, _mm_set_epi64x(0x106AA070F40E3585ULL, 0xD6990624D192E819ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG3, MSG2, 4);
        MSG0 = _mm_add_epi32(MSG0, TMP);
        MSG0 = _mm_sha256msg2_epu32(MSG0, MSG3);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG2 = _mm_sha256msg1_epu32(MSG2, MSG3);

        MSG = _mm_add_epi32(MSG0, _mm_set_epi64x(0x34B0BCB52748774CULL, 0x1E376C0819A4C116ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG0, MSG3, 4);
        MSG1 = _mm_add_epi32(MSG1, TMP);
        MSG1 = _mm_sha256msg2_epu32(MSG1, MSG0);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);
        MSG3 = _mm_sha256msg1_epu32(MSG3, MSG0);

        MSG = _mm_add_epi32(MSG1, _mm_set_epi64x(0x682E6FF35B9CCA4FULL, 0x4ED8AA4A391C0CB3ULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG1, MSG0, 4);
        MSG2 = _mm_add_epi32(MSG2, TMP);
        MSG2 = _mm_sha256msg2_epu32(MSG2, MSG1);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);

        MSG = _mm_add_epi32(MSG2, _mm_set_epi64x(0x8CC7020884C87814ULL, 0x78A5636F748F82EEULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        TMP = _mm_alignr_epi8(MSG2, MSG1, 4);
        MSG3 = _mm_add_epi32(MSG3, TMP);
        MSG3 = _mm_sha256msg2_epu32(MSG3, MSG2);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);

        MSG = _mm_add_epi32(MSG3, _mm_set_epi64x(0xC67178F2BEF9A3F7ULL, 0xA4506CEB90BEFFFAULL));
        STATE1 = _mm_sha256rnds2_epu32(STATE1, STATE0, MSG);
        MSG = _mm_shuffle_epi32(MSG, 0x0E);
        STATE0 = _mm_sha256rnds2_epu32(STATE0, STATE1, MSG);

        STATE0 = _mm_add_epi32(STATE0, ABEF_SAVE);
        STATE1 = _mm_add_epi32(STATE1, CDGH_SAVE);

        data += 64;
    }

    TMP = _mm_shuffle_epi32(STATE0, 0x1B);
    STATE1 = _mm_shuffle_epi32(STATE1, 0xB1);
    STATE0 = _mm_blend_epi16(TMP, STATE1, 0xF0);
    STATE1 = _mm_alignr_epi8(STATE1, TMP, 8);

    _mm_storeu_si128((__m128i*) &state[0], STATE0);
    _mm_storeu_si128((__m128i*) &state[4], STATE1);
}

#else
#define tycho_sha256_has_shani() 0
#endif

static void tycho_sha256_compress_scalar(uint32_t h[8], const unsigned char *p, size_t blocks) {
    static const uint32_t k[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
    };
    for (size_t blk = 0; blk < blocks; blk++, p += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; i++)
            w[i] = ((uint32_t)p[4*i]<<24)|((uint32_t)p[4*i+1]<<16)|
                   ((uint32_t)p[4*i+2]<<8)|p[4*i+3];
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = tycho_sha_rotr(w[i-15],7)^tycho_sha_rotr(w[i-15],18)^(w[i-15]>>3);
            uint32_t s1 = tycho_sha_rotr(w[i-2],17)^tycho_sha_rotr(w[i-2],19)^(w[i-2]>>10);
            w[i] = w[i-16]+s0+w[i-7]+s1;
        }
        uint32_t a=h[0],b=h[1],c=h[2],d=h[3],e=h[4],f=h[5],g=h[6],hh=h[7];
        for (int i=0;i<64;i++) {
            uint32_t S1=tycho_sha_rotr(e,6)^tycho_sha_rotr(e,11)^tycho_sha_rotr(e,25);
            uint32_t ch=(e&f)^(~e&g), t1=hh+S1+ch+k[i]+w[i];
            uint32_t S0=tycho_sha_rotr(a,2)^tycho_sha_rotr(a,13)^tycho_sha_rotr(a,22);
            uint32_t mj=(a&b)^(a&c)^(b&c), t2=S0+mj;
            hh=g;g=f;f=e;e=d+t1;d=c;c=b;b=a;a=t1+t2;
        }
        h[0]+=a;h[1]+=b;h[2]+=c;h[3]+=d;h[4]+=e;h[5]+=f;h[6]+=g;h[7]+=hh;
    }
}

char *tycho_sha256_hex_bytes(const unsigned char *data, tycho_int len) {
    if (len < 0) return NULL;
    int shani = tycho_sha256_has_shani();
#ifndef _WIN32
    typedef unsigned char *(*sha256_fn)(const unsigned char *, size_t, unsigned char *);
    static sha256_fn accel;
    static int tried;
    if (!shani && !tried) {
        void *lib = dlopen("libcrypto.so.3", RTLD_LAZY);
        if (!lib) lib = dlopen("libcrypto.so", RTLD_LAZY);
        if (lib) accel = (sha256_fn)dlsym(lib, "SHA256");
        tried = 1;
    }
    if (!shani && accel) {
        unsigned char d[32];
        if (accel(data, (size_t)len, d)) {
            static const char hx[] = "0123456789abcdef";
            static __thread char out[65];
            for (int i = 0; i < 32; i++) {
                out[i*2] = hx[d[i] >> 4];
                out[i*2+1] = hx[d[i] & 15];
            }
            out[64] = 0;
            return out;
        }
    }
#endif
    uint32_t h[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    tycho_int full = len / 64;
    tycho_int rem = len - full * 64;
    tycho_int tailn = rem < 56 ? 64 : 128;
    unsigned char tail[128];
    if (rem > 0) memcpy(tail, data + full * 64, (size_t)rem);
    tail[rem] = 0x80;
    memset(tail + rem + 1, 0, (size_t)(tailn - rem - 9));
    uint64_t bits = (uint64_t)len * 8;
    for (int i = 0; i < 8; i++) tail[tailn - 8 + i] = (unsigned char)(bits >> (56 - 8 * i));
#ifdef TYCHO_SHA_NI
    if (shani) {
        if (full > 0) tycho_sha256_compress_shani(h, data, (size_t)full);
        tycho_sha256_compress_shani(h, tail, (size_t)(tailn / 64));
    } else
#endif
    {
        if (full > 0) tycho_sha256_compress_scalar(h, data, (size_t)full);
        tycho_sha256_compress_scalar(h, tail, (size_t)(tailn / 64));
    }
    static const char hx[]="0123456789abcdef";
    static __thread char out[65];
    for (int i=0;i<8;i++) for (int j=0;j<4;j++) {
        unsigned char v=(unsigned char)(h[i]>>(24-8*j));
        out[i*8+j*2]=hx[v>>4]; out[i*8+j*2+1]=hx[v&15];
    }
    out[64]=0;
    return out;
}

/* Zero-initialized allocation for primitive zero-fill loops. Allocations larger
 * than blocksz go straight to calloc() so the OS backs untouched pages lazily
 * instead of faulting every page in a user push loop. */
static TYCHO_UNUSED void *arena_alloc_zero(Arena *a, size_t n) {
    if (n == 0) return NULL;
    size_t rn = (n + 7u) & ~(size_t)7u;
    if (rn > a->blocksz) {
        uint64_t t_os = g_arena_stats ? st_now_ns() : 0;
        if (__builtin_expect(tycho_budget_top != NULL, 0)) tycho_budget_alloc();
        HBlock *b = (HBlock *)calloc(1, sizeof(HBlock) + rn);
        if (!b) tycho_oom();
        if (g_arena_stats) {
            st_tl.alloc_reqs++;
            st_tl.alloc_calls++;
            st_tl.alloc_bytes += rn;
            st_live_add((long long)rn);
            st_lbl_alloc(a, rn);
            st_tl.ns_os += (size_t)(st_now_ns() - t_os);
            st_tl.os_bytes += sizeof(HBlock) + rn;
            st_tl.os_blocks++;
        }
        b->cap = rn;
        b->off = rn;
        b->owner = a->name ? a->name : "(unlabeled)";
        b->thr = tycho_block_thread();
        {
            pthread_mutex_lock(&g_all_mu);
            b->all_next = g_all_blocks;
            if (g_all_blocks) g_all_blocks->all_prev = b;
            g_all_blocks = b;
            pthread_mutex_unlock(&g_all_mu);
        }
        if (a->head) {
            b->next = a->head->next;
            a->head->next = b;
        } else {
            b->next = NULL;
            a->head = b;
        }
        return (void *)(b + 1);
    }
    void *p = arena_alloc_i(a, n);
    memset(p, 0, n);
    return p;
}

/* Program code calls the trapping helpers through these, so the call site
 * rides along to TYCHO_EXIT (tycho_str_get / _get_n reach them through
 * their own macros). */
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
#define tycho_chan_close(...) tycho_chan_close_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_chr(...) tycho_chr_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_ew_len(...) tycho_ew_len_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_f2i(...) tycho_f2i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_idiv(...) tycho_idiv_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_imod(...) tycho_imod_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shift_count(...) tycho_shift_count_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_i(...) tycho_shl_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_u32(...) tycho_shl_u32_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shl_u64(...) tycho_shl_u64_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shln(...) tycho_shln_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_i(...) tycho_shr_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_u32(...) tycho_shr_u32_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shr_u64(...) tycho_shr_u64_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_shrn(...) tycho_shrn_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_get_i(...) tycho_str_get_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_get_n_i(...) tycho_str_get_n_i_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_oob(...) tycho_str_oob_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_split(...) tycho_str_split_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_str_split_next(...) tycho_str_split_next_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_udiv(...) tycho_udiv_at(__VA_ARGS__, __FILE__, __LINE__)
#define tycho_umod(...) tycho_umod_at(__VA_ARGS__, __FILE__, __LINE__)
