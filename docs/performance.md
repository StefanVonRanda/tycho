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
- `make bench-backends` — the same sources under GCC and clang for the C/native
  ports, saved as `bench/RESULTS.md` and `bench/RESULTS-clang.md`. Tycho uses
  the LLVM backend (clang) in both reports; `--tycho-backend c` selects the C
  emitter for an A/B, and the C emitter remains the differential oracle.
- `make bench-llvm` — preliminary C-backend vs LLVM-backend benchmark over the
  shared subset; method, flags and limits are in
  [internals/llvm-backend.md](internals/llvm-backend.md#performance-benchmark).
- `make bench-floor` — the empty-process floor. Rows within a few ms of it
  (`window int`, for one) measure process startup, not throughput.
- `bench/transpile/run.sh` — how long `tychoc` takes to turn one `.ty` file
  into C. It verifies the compile succeeds before timing it and reports the
  minimum of N runs.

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
- **Push-loop fusion and reserve sizing**: counted loops with one direct push
  reserve their exact trip count once and emit unchecked sequential stores;
  explicit array `reserve(n)` grows to the requested capacity instead of
  rediscovering it through geometric push growth.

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

## Invocation budgets and the inactive path

`budget(max_steps=N, max_heap_allocs=M, max_buffer_copies=K)` is flow-sensitive
instrumentation, not a global runtime mode. An unannotated function has
identical emitted C; the shared runtime allocation fast path and generated copy
helpers each add one thread-local null check predicted not to be taken, and the
step counter exists only in loops of a function with `max_steps`. A 20-million
iteration allocation/copy benchmark, with identical emitted function bodies
before and after the hooks, measured 0.270s baseline versus 0.273s hooked
(median of 9, 1.05%; best-of-9 0.15%). The extra checks sit beside the existing
arena-stats and recycle checks. With a frame active, each counted
event walks the active (usually one-frame) thread-local stack and increments
the matching counter; copy and allocation hooks also run for unannotated
callees while an annotated caller is on the stack. See
[debugging.md](debugging.md#invocation-budgets-budget) for the counted events
and limits and [§15.1](spec/11-functions.md#151-declarations) for the contract.

## Per-frame temporaries in a long-lived arena

Every allocation belongs to the arena of the scope it is created in, or to the
destination binding's arena when a value is returned, written through `inout`
or stored in a field/container. Statement temporaries are freed at statement
end, but a temporary that lands in a long-lived binding, struct field or array
stays in that long-lived arena until the enclosing scope exits. A per-frame
`bytes` conversion or freshly built string can therefore accumulate for the
whole session even though only the latest frame is read.

For example, converting a fixed 4-float group with `from_bytes$` over a fresh
112-byte zero-filled buffer on every visible group of every frame allocated two
112-byte buffers per group per frame on cache-miss frames — a per-frame cost
that grew the session arena instead of reclaiming. Avoid it:

- **Hoist constants.** Build constant strings, bytes and tables once outside
  the loop/frame and reuse them.
- **Keep fixed data inline.** Prefer scalar fields, fixed `[N]T`/`vector[N]T`
  fields and `packed struct` values, and mutate them in place through `inout`
  instead of serializing to bytes and parsing back every frame. A fixed array
  or plain POD struct is copied by value with no heap buffer.
- **Reuse a scratch buffer.** Keep one `[u8]`/`buffer.Buffer` and overwrite or
  `arrays.fill`/`clear` it, or scope the per-frame work in an inner function so
  its arena resets or frees on return.
- **Measure the retention.** `TYCHO_ARENA_STATS=full` reports `live now`, `OS
  reserved` and per-function rows; `prof.arena_held()` reports current blocks
  by owning function (`(pool)` for free blocks); and `tychoc --copy-report`
  marks `copy`/`move`/`borrow`/`recycle`/`append-inplace` sites.

```tycho
package main

packed struct Group:
    pos: [4]f32
    frames: int

fn advance(g: inout Group, dt: f32):
    for i := 0; i < 4; i += 1:
        g.pos[i] = g.pos[i] + dt

fn main():
    g := Group([0.0, 0.0, 0.0, 1.0], 0)
    for i := 0; i < 3; i += 1:
        advance(&g, to_f32(1.0))
        g.frames += 1
    println(str(g.pos[0]) + " " + str(g.frames))
```

```output
3.0 3
```

## Speed

With the LLVM backend default, Tycho beats idiomatic C/Rust allocation on the
large tree rows: `binary/default` 774 ms vs C 3287 / Rust 5214 (the hand-written
expert C arena is faster on time, 289 ms vs Tycho 769, while Tycho is closer on
memory, 132 vs 98 MB); `maptree/default` 258 ms vs C 3077 / Rust 3210;
`json` 2290 ms vs C 3386 / Rust 3001; `interp` 721 vs C 1514 / Rust 1786;
`gcscan` 46 vs C 290 / Rust 371. It trails C/Rust on some rows: `iter` 849 vs
C 604 / Rust 820, `dispatch` 208 vs C 13 (expert 27 vs 13), `string` 5 vs 4,
`window/int` 6 vs Rust 1, `dijkstra` 149 vs C 100, `trie` 199 vs C 76 and
`json_tree` 235 vs C 47. A flat array pipeline (`arr`) is 63 ms vs C 77 /
Rust 64; bounds checks are not the reason for slower flat loops: with every
index site's check stripped from the C, those pipelines run no faster than with
every check kept (`TYCHOC_NO_BOUNDS_ELISION=1`), and the one check the default
build keeps on `window int` costs nothing measurable at 200M iterations.
`--bounds-report` lists the index sites a build keeps. Row-level winners and
losses against every managed port are in
[`bench/RESULTS.md`](../bench/RESULTS.md) and
[`bench/RESULTS-clang.md`](../bench/RESULTS-clang.md).

## Incremental builds (`--cache`)

`tychoc --cache DIR` splits emitted C into a shared header, one support/runtime
unit, one C unit per Tycho source file and cached shim objects, then compiles only
units whose content hash changed (in parallel) and skips the link when the
objects and link line are unchanged. Since the v2 manifest, a source edit that
only changes comments, trailing whitespace or horizontal spacing while keeping
the normalized token stream and token line numbers identical is a **semantic
hit**: parse, resolve, typecheck, emit and cc are all skipped and the cached
objects/binary are reused (`--cache-explain` reports `result=hit`,
`match=semantic`, `changed=<file>`, `reused-objects=N`, `built-objects=0`).
Line-shifting edits still rebuild because emitted C embeds `#line` and runtime
trap line numbers; warning builds rerun the frontend so warnings are
re-emitted. The v3 manifest adds per-file declaration `iface`/`content`
fingerprints and per-package interface hashes; `--cache-explain` reports
`interface=unchanged|changed`, per-declaration body/interface/added/removed
changes, `early-cutoff=body-only`, and optional JSON (`--json`). Interface-
unchanged body edits leave `hdr.h` and every unaffected file object cached
(only the edited source file is recompiled, not its sibling files in the same
package); `comptime` evaluation results used by
`const` initialisers also cache in-process and under `DIR/comptime`, with hits
and misses reported. See [debugging.md](debugging.md) for the full soundness
rules, manifest format and comptime-cache invalidation key.

Measured on a copy of `compiler/` (32 `.ty` files, the full compiler import
graph) built with `--fast` against `corelib/`, GCC on this host with a warm
page cache (cold n=3, others n=4–5; medians in seconds; ±0.02–0.1 s noise).
The table records the v2 semantic-cutoff change; v3 keeps those paths and adds
the declaration/interface pass described above:

| scenario | before v2 | after v2 |
|----------|-----------|----------|
| cold cache build | 7.21 | 7.27 |
| warm exact hit | 0.003 | 0.004 |
| comment-only edit (EOF comment) | 0.473 | 0.004 |
| whitespace-only edit (trailing spaces/blank EOF lines) | 0.478 | 0.004 |
| comment line shifting statement lines | 0.476 | 0.530 |
| token edit in `main.ty` (VERSION literal) | 0.608 | 0.634 |
| one-file body edit in `driver.ty` | 1.230 | 1.249 |

Cold and token/body rows are dominated by the host cc and stay within noise;
the semantic rows skip the whole frontend/emit (~0.47 s here) plus all C
compilation. The line-shifting row correctly still pays the frontend because
emitted C embeds `#line`/trap lines, and only the affected package object is
recompiled. The new manifest-write fingerprint pass adds ~0.06 s to a cold
build of this tree. Cold and warm totals are reported, not claimed as
language-level ratios.

### Comptime-heavy fixture (item 10)

A generated fixture with 24 top-level `const`s each calling a loop `comptime fn`
(24 distinct calls, ~170k of the 200k shared comptime step budget) was built
with `--fast`; output parity against a clean single-TU build was checked before
timing. With real cc (n=5 except stub rows, medians, host noise ±5 ms; one
comment-only outlier at 24.7 ms was host jitter):

| scenario | real cc ms | compiler-only (stub cc) ms |
|----------|-----------:|---------------------------:|
| cold cache build (frontend + eval + cc) | 1066 | 10.2 |
| warm exact hit (frontend skipped) | 1.0 | 1.5 |
| comment-only semantic hit (frontend skipped) | 1.0 | 1.3 |
| non-comptime body edit, frontend rerun, comptime store cleared | 43.2 | 8.6 |
| non-comptime body edit, frontend rerun, comptime store warm | 40.7 | 6.2 |

The body-edit rows are the persistent comptime cache comparison: clearing
`DIR/comptime` forces 24 re-evaluations (`comptime-cache-misses=24`), while the
warm store serves every call from the persistent cache
(`comptime-cache-misses=0`, `persistent-hits>0`) and saves ~2.4 ms of the
~40–43 ms frontend/cc path in this bounded fixture (~28% of the stub-cc
frontend path); the absolute saving is small because the 200k-step evaluator
bound caps evaluation work and process startup + frontend dominate. Cold and
warm/comment rows include the same cc cost in both configurations, and cold
with real cc is dominated by compiling the runtime support unit. Numbers are
reported as measurements of this fixture, not language-level ratios.

## Where it costs

Pointer-shaped data (graphs, doubly-linked lists) costs more unless you use the
flat-pool idiom: hold all nodes in one array and link them by integer index.
Arenas reclaim at *scope exit*, not incrementally, so a long-lived scope holds
its transients until it returns — scope them in an inner function. The full
loss column, with the idiom for each case, is in
[internals/value-semantics-limits.md](internals/value-semantics-limits.md).
