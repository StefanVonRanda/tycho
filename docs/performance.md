# Performance and memory

The reviewed claim and its enforced gate are in
[`bench/PERFORMANCE.md`](../bench/PERFORMANCE.md); the generated multi-size
tables are [`bench/RESULTS.md`](../bench/RESULTS.md) (GCC) and
[`bench/RESULTS-clang.md`](../bench/RESULTS-clang.md). This page explains what
the numbers mean and how the arena model is kept cheap. Every benchmark checks
its output against a golden; cross-language *ratios* are the claim, since
absolute times move with machine and toolchain.

## What to run

- `make bench-suite` — the 18-workload, three-size, six-language suite;
  `make bench-suite-gate` enforces the claim in `bench/PERFORMANCE.md`.
- `make bench` — the memory guards: each `bench/*.ty` program must stay under a
  peak-RSS bound. The in-place append (`acc = acc + x` growing one buffer) holds
  ~1.5 MB where the unoptimized path needs ~825 MB at the same N, so the 32 MB
  bound sits firmly between working and broken.
- `make bench-backends` — the same sources under GCC and clang. Tycho emits C,
  so a Tycho-vs-C number means something only when both use the same backend;
  report the backend with every number.
- `make bench-floor` — the empty-process floor. Rows within a few ms of it
  (`window int`, for one) measure process startup, not throughput.
- `bench/transpile/run.sh` — how long `tychoc` takes to turn one `.ty` file
  into C. It verifies the compile succeeds before timing it and reports the
  minimum of N runs.

## Compact array descriptor (2026-11-18)

Plan 3.1, part 1. A `[T]` value changed from a 24-byte `{data,len,cap}` value to
one 8-byte pointer to an arena block `[TychoArrHdr{len,cap}][elements…]`, with
`NULL` for the empty array. Slice semantics are unchanged in this part; the
zero-copy slice view is Part 2, not implemented here.

Probe (`sh bench/compact_array/run.sh`, median of 5, `probe.c` unchanged):

| workload | layout | peak MB | ms | checksum |
| --- | --- | ---: | ---: | --- |
| struct3 | wide | 199.3 | 107 | 2549033425 |
| struct3 | compact | 124.8 | 112 | 2549033425 |
| adj | wide | 41.1 | 92 | 104109079620331 |
| adj | compact | 35.4 | 77 | 104109079620331 |
| orders | wide | 167.6 | 89 | 149860480935 |
| orders | compact | 148.4 | 74 | 149860480935 |

`wide` and `compact` are the two hand-written layouts in the same probe; the
compiler now emits the compact one. Peak RSS falls 11–37%. `struct3` pays 5%
for the extra `len` load; `adj` and `orders` are 16–17% faster because the
elements share a cache line with the header.

Suite (`bench/suite.py` sources, sizes and flags at `medium`; both trees on
this host, one pinned core, twelve interleaved runs per tree, best time; every
row printed identical output):

| row | main ms | branch ms | delta | main MB | branch MB |
| --- | ---: | ---: | ---: | ---: | ---: |
| arr/default | 16 | 16 | 0% | 3.1 | 3.1 |
| json/default | 743 | 784 | +5.5% | 67.8 | 68.4 |
| string/default | 2 | 2 | 0% | 1.9 | 1.9 |
| dbquery/default | 232 | 231 | -0.4% | 4.5 | 4.5 |
| lru/default | 116 | 119 | +2.6% | 14.1 | 14.1 |
| invindex/side-growth | 247 | 296 | +19.8% | 74.4 | 74.1 |
| invindex/side-count-fill | 339 | 397 | +17.1% | 59.7 | 59.9 |
| invindex/map-growth | 178 | 187 | +5.1% | 52.6 | 52.4 |
| invindex/map-count-fill | 330 | 355 | +7.6% | 79.4 | 79.9 |

Suite RSS is flat: these workloads hold one live array per document or term,
not the struct-of-arrays shape the probe models, so the header shrink moves
peak by less than a percent either way. The two `[int]` posting-list forms
(`invindex` side-*) are 17–20% slower: every `len` and element address behind
the handle is one more dependent load, and these lists are walked per query.
The design's stop condition — a `struct3` time regression above 10% — is not
triggered, so part 1 ships with the invindex cost recorded. The mitigation
named in design section 11 — hoisting `len` and `data` out of read loops — is
implemented; the measured result follows.

The emitter's read-only cursor pass hoists `TY_ADATA` and `TY_ALEN` for a plain
array name, and for a `base[i].field` projection whose root already has a
cursor, inside a three-clause `for` when neither the root nor the index is
written and the array is not grown. Interleaved A/B against `ab525d27`
(`MEMCAP_MB=0 RUNS=11 make bench-ab BASE=origin/main`, same host, 11 pairs):

| row | main ms | branch ms | ratio | verdict |
| --- | ---: | ---: | ---: | --- |
| winagg/winagg_count | 105.2 | 120.4 | 1.145 | regression, recorded below |
| invindex/invindex_exact | 339.3 | 394.2 | 1.162 | regression, recorded below |

The other fourteen rows are unchanged beyond noise; the largest remaining
ratio was `window` 1.087, which does not beat the second-fastest test. A
second run of the same command at the merge gate measured 1.150 and 1.189 for
the two rows, with the other fourteen still under the rule. A
parent-only A/B (`BASE=2d6e55e6`, the commit before the projection hoist) is
16/16 ok: `winagg` 116.1 → 115.7 ms (0.996), `invindex` 396.8 → 400.0 ms
(1.008). The hoist changes `invindex`'s C by the intended cursor lines plus one
fresh-id renumbering, and leaves `winagg`/`window` byte-identical, so the
residual cost is part 1's handle indirection in the map/string passes, not the
posting-list read. Substituting the second projected field would need a bounds
proof the loop does not have: `j < len(freqs)` does not bound `docs`, which
stays on the checked get.

The profile says that cost is memory latency, not extra work. On `winagg_count`
the branch retires 1.1% fewer instructions (2.133B against 2.157B) but 16.7%
more cycles (574M against 492M) and takes 18% more L1-dcache load misses (73.8M
against 62.5M); dTLB misses fall from 21.9k to 4.4k. Cycle attribution is
unchanged — `main` ~55%, `mapM0_find` ~33%, `mapM1_find` ~8% — so no helper is
at fault. Every array access behind the 8-byte handle is one more dependent
load than the old inline descriptor's fields, and this benchmark does 10M
pushes through map-projected arrays. No peephole removes that load; buying it
back means inlining `len`/`cap` into the value, which is the 24-byte descriptor
phase 3.1 replaced.

So there is no waiver. `bench/ab.py` applies the 1.05 rule to every row, and
`BASE=origin/main` fails these two until this branch merges. The regression is
recorded as the price of the uniform 8-byte array value the FFI track is built
on, with suite RSS flat (above) and the other fourteen rows unmoved. The merge
moves the baseline: once `origin/main` carries the descriptor, the same A/B
compares it against itself, and any later change that pushes either row above
1.05 fails against the new base. `make ci` and the push hook compare the pushed
tip with its parent, so they do not measure this cumulative cost;
`BASE=origin/main` is the run that does.

## A real program at flat memory

[`examples/json.ty`](../examples/json.ty) is a ~200-line recursive-descent JSON
parser over a recursive `Json` sum type, with no `malloc`/`free`/refcount/GC in
the source. Parsing 5,000,000 documents in a loop holds a flat ~10 MB: each
document's tree is reclaimed when its iteration's arena resets. Clean under
ASan + LeakSanitizer.

## How the per-scope cost is kept down

The arena model wins where it was designed to (the `acc = acc + s` loop becomes
an in-place O(n) append) and pays a per-scope tax everywhere else: every block
scope and call does `arena_child` / `arena_reset` / `arena_free`. Five
mechanisms keep that tax off the hot path:

- **Block pool** (`runtime/tycho_rt.c`): freed blocks go to a thread-local
  free-list instead of `free`, and allocation takes from it first. Per-scope
  block churn becomes pointer traffic with no page re-faulting.
- **Block-retaining reset**: a loop's scratch arena keeps its head block and
  rewinds it, so a one-block-per-iteration loop does no pool traffic.
- **Elided child arenas**: `if`/`match` blocks use the enclosing scope's arena;
  escaping values promote to `_parent` either way.
- **Borrowed read-only params**: a heap-bearing struct parameter the body never
  mutates is borrowed, not deep-copied.
- **Push-loop fusion**: a loop that only `push`es to a local array keeps the
  descriptor in C locals across the loop.

The profiler notes behind these are in
[internals/runtime-tuning.md](internals/runtime-tuning.md).

## Arena internals, measured

`TYCHO_ARENA_STATS=full <program>` prints a one-shot summary at exit: peak live
bytes, total bump-allocated bytes, the free-list recycle rate, OS-reserved
bytes, the block-pool reuse rate, and a per-statement residency table (see
[debugging.md](debugging.md#where-the-memory-lives-tycho_arena_stats)). At the
default 64 KiB block:

| workload | peak live | OS reserved | slack | block reuse | free-list recycle |
|----------|-----------|-------------|-------|-------------|-------------------|
| interp (5.6M-node tree interpreter) | 250.6 MiB | 250.8 MiB | 0.08% | 99.8% | 0 of 59.4M (held tree) |
| json (recursive-descent parse) | 37.6 MiB | 38.1 MiB | 1.3% | 99.8% | ~0 of 5.5M (held tree) |
| gcscan (large held set of small objects) | 63.5 MiB | 64.1 MiB | 0.9% | 37.3% | 0 of 6.0M (held) |
| lru (delete-heavy map churn) | 33.0 MiB | 33.3 MiB | 0.9% | 0.0% | 16 of 89 (18.0%) |
| optstr_build (loop-carried rebuild) | 144 B | 64.0 KiB | — | 50% | 1.0M of 6.0M (16.7%) |
| loop_scratch (per-iteration scratch) | 40 B | 64.0 KiB | — | 50% | 0 of 10.0M |

- **At scale the model is tight**: large workloads hold their live set within
  0.1–1.3% of what they reserve. The 64 KiB block shows up as slack only on toy
  programs.
- **Free-list recycling is workload-shaped**: zero where the working set stays
  live (trees), up to ~17% of allocations where loop-carried rebuilds hand dead
  buffers back.
- **Loop scratch peaks near zero**: the per-iteration `arena_reset` keeps a
  loop's live bytes at one iteration's worth — `loop_scratch` makes 10M
  allocations and peaks at 40 B.

`TYCHO_BLOCK=<bytes>` overrides the block size per run. It is a memory-only
knob: across 8–256 KiB, peak live is identical, slack moves by ≤4%, and wall
time is flat, so the 64 KiB default stands.

## Speed

Against idiomatic per-node C/Rust allocation, Tycho wins the allocation-heavy
tree workloads on time and memory; an expert C arena beats it on `binary` time
while Tycho keeps the memory edge. Tycho trails C and Rust on flat array
pipelines, and bounds checks are not the reason: with every index site's check
stripped from the C, those pipelines run no faster than with every check kept
(`TYCHOC_NO_BOUNDS_ELISION=1`), and the one check the default build keeps on
`window int` costs nothing measurable at 200M iterations. `--bounds-report`
lists the index sites a build keeps.

## Where it costs

Pointer-shaped data (graphs, doubly-linked lists) costs more unless you use the
flat-pool idiom: hold all nodes in one array and link them by integer index.
Arenas reclaim at *scope exit*, not incrementally, so a long-lived scope holds
its transients until it returns — scope them in an inner function. The full
loss column, with the idiom for each case, is in
[internals/value-semantics-limits.md](internals/value-semantics-limits.md).
