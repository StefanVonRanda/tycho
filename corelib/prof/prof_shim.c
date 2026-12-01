/* core:prof float bit transfer for the Spall stream header. */
#include <stdint.h>
#include <string.h>

uint64_t prx_f64_bits(double v) {
    uint64_t u;
    memcpy(&u, &v, sizeof u);
    return u;
}

double prx_f64_from_bits(uint64_t u) {
    double v;
    memcpy(&v, &u, sizeof v);
    return v;
}

/* The runtime's OS blocks by holder (runtime/tycho_rt.c@tycho_arena_owners),
   as "name\tbytes\n" lines for prof.arena_held. */
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
size_t tycho_arena_owners(const char **names, uint64_t *bytes, uint64_t *used, uint64_t *blocks, size_t cap);
static __thread char *g_held = NULL;
char *prx_arena_held(void) {
    const char *names[256];
    uint64_t bytes[256], used[256], blocks[256];
    size_t n = tycho_arena_owners(names, bytes, used, blocks, 256);
    size_t cap = 1;
    for (size_t i = 0; i < n; i++) cap += strlen(names[i]) + 72;
    char *p = realloc(g_held, cap);
    if (!p) return "";
    g_held = p;
    size_t at = 0;
    p[0] = 0;
    for (size_t i = 0; i < n; i++)
        at += (size_t)snprintf(p + at, cap - at, "%s\t%llu\t%llu\t%llu\n", names[i], (unsigned long long)bytes[i],
                               (unsigned long long)used[i], (unsigned long long)blocks[i]);
    return p;
}
