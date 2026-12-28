# Tycho performance claim

This page is the reviewed claim behind the benchmark suite. The generated data
is in [`RESULTS.md`](RESULTS.md) and [`RESULTS-clang.md`](RESULTS-clang.md);
[`gen/results.json`](gen/results.json) and
[`gen/results-clang.json`](gen/results-clang.json) are the saved measurements.

## Comparison class

Tycho is a memory-managed language. Its release criterion is therefore:

- **must remain competitive with the best of Go, Java and Swift**, and
- **reports C and Rust as native-performance diagnostics, not blockers**.

The suite covers 18 workloads, three sizes per workload, six language ports
where the workload is meaningful, and whole-process time plus peak RSS.
Specialized rows (`trie`, `dijkstra`, `lru`, `interp`, `json_tree`) now have
Java and Swift ports. `binary/arena`, `dispatch/expert`, and `maptree/arena`
are explicit control variants without managed ports.

## Headline results

Tycho now uses the LLVM backend by default (`--backend=llvm`, clang
23.1.8 on the recorded host); the C emitter remains the differential oracle
and the `--backend=c` A/B path. Using large-size, tier-matched geometric means,
Tycho is faster on aggregate than every managed implementation tested, but it
is not faster on every row:

| backend | vs C | vs Rust | vs Go | vs Java | vs Swift |
|---|---:|---:|---:|---:|---:|
| GCC idiomatic time | 0.90x | 0.77x | 0.56x | 0.58x | 0.25x |
| clang idiomatic time | 0.90x | 0.77x | 0.57x | 0.59x | 0.25x |

Relative peak RSS is reported against the three native/managed baselines the
generator includes in that table (Java/Swift RSS includes their runtime
baseline and is listed per row instead):

| backend | vs C | vs Rust | vs Go |
|---|---:|---:|---:|
| GCC memory | 1.31x | 1.34x | 0.72x |
| clang memory | 1.33x | 1.34x | 0.69x |

Service-category aggregates are in the generated reports; on GCC time they are
0.69x C, 0.82x Rust, 0.48x Go, 0.47x Java, 0.34x Swift, and service memory is
1.05x C, 1.00x Rust, 0.51x Go.

Ratios are Tycho / competitor. Values below 1.00 are better for Tycho; above
1.00 is slower or larger.

## Enforced gate

`make bench-suite-gate` fails on:

- checksum mismatches or failed benchmark rows;
- missing managed coverage, except the explicit control variants above;
- any row outside **1.10x** of the best Go/Java/Swift time or memory on at
  least one backend;
- aggregate self-regression above **1.15x** against
  [`gen/baseline.json`](gen/baseline.json);
- repetition spread above **2.5x** on long rows.

C and Rust ratios are printed but are advisory. Refresh a reviewed baseline
only with:

```sh
make bench-suite-baseline
```

## Remaining managed losses

The LLVM-default run leaves these explicit managed-row losses (GCC / clang):

- `window/string`: 1.50x / 1.56x time versus Java (Tycho beats C, Rust, Go
  and Swift there);
- `dispatch/default`: 2.19x / 2.35x time versus Java (closure-producing loop);
- `trie/default`: 1.34x time and 3.62x memory versus Go/Java; per-node child
  maps dominate the value-shaped node cost;
- `dijkstra/default`: 1.16x / 1.14x time and 1.39x / 1.38x memory versus Go;
- `json_tree/default`: 1.79x / 1.80x time and 4.21x / 4.22x memory versus Go
  (enum cells and their cloned scalar payloads dominate this value-tree row).

`make bench-suite-gate` currently fails on those five managed rows; the
baseline was refreshed for the LLVM backend with `make bench-suite-baseline`,
so the self-regression part of the gate is measured against the new default.

## Known native gaps

C and Rust are still faster on some pointer-heavy, allocation-heavy or
recursive rows, most visibly `json_tree`, `trie`, `dijkstra`, expert
`binary/arena` time, `iter` time, `dispatch` time and `string` time; memory is
also higher than C/Rust on `trie`, `json_tree` and `dijkstra`. Tycho is not
positioned as a replacement for C/Rust when a kernel has a hard native latency
or RSS ceiling; use an FFI/native component for that kernel instead.

## Real programs

Concurrency, SQLite, JSON and external-tool checks are tracked separately in
[`REALWORLD.md`](REALWORLD.md). Server load comparison is tracked there too;
the minimal single-loop server shape remains the scaling gap.

These numbers measure selected idiomatic and expert implementations, not
ecosystem size, compile time, tooling maturity, tail latency, or library
availability. They support a managed-language performance claim, not universal
superiority over every language or program.
