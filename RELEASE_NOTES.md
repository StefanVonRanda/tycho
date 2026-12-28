Tycho 0.10.0 — pre-1.0, no stability guarantees.

0.10.0 makes the **direct LLVM IR backend (`--backend=llvm`)** the default
code generator (keeping `--backend=c` as the C emitter / oracle), and lands a
major runtime, ownership, and codegen overhaul across both speed and memory.

## Direct LLVM IR backend & performance

- **New default backend (`--backend=llvm`)** — compiles Tycho's typed IR
  directly to LLVM IR (`-O3 -flto`), passing 145/145 backend parity cases,
  298/298 ownership tests, bounded RSS checks, and self-hosted bootstrap
  fixpoint on Linux x86-64 and macOS arm64.
- **Memory footprint overhaul** — halved `TyBufHdr` from 32 B to 16 B, added an
  80 B slab class, geometric 64 KiB → 256 KiB arena blocks with per-region
  free-list recycling, and automatic 2 MiB huge-page graduation for large arenas.
- **Codegen wins** — inlined typed `arr_push`/`arr_pop`, pointer-borrowed large
  structs (`> 32 B`), zero-copy `map.get` local borrowing, non-allocating
  wrapper region elision, loop bounds-check elimination on `0..<len(a)`, and
  compact tombstone-free maps.
- **Benchmarks (`bench/RESULTS-clang.md`, clang 23.1.8, large size, Tycho / peer,
  lower is better)**:
  - Idiomatic time geomean: **0.73×** vs C, **0.61×** vs Rust, **0.44×** vs Go,
    **0.47×** vs Java, **0.20×** vs Swift.
  - Expert time geomean: **0.88×** vs C, **0.71×** vs Rust, **0.62×** vs Go.
  - Peak RSS geomean: **0.91×** vs C, **0.94×** vs Rust, **0.50×** vs Go.

## Core library & language

- **`core:simd`** — portable byte scan (`find_byte`, `count_byte`,
  `equals_bytes`, `find_seq`) and packed `U8x16` / `U8x32` vectors with
  SSE2/AVX2/NEON acceleration and scalar fallback.
- **Prover safe-load elision** — `pos + N <= len(data)` guards elide per-load
  bounds checks without `unsafe`.
- **Bounded readers & effects** — `bufio.Cursor`, `varint.get_i64_range`,
  capability `needs` linting, and deterministic `TYCHO_FIXED_CLOCK_NS` /
  `TYCHO_MEMFS` substitution.
- **Work-stealing `parallel for`** — multi-worker range, collection, and
  channel-form execution.

## Platforms

Prebuilt archives bundle both `runtime/tycho_rt.c` and `runtime/tycho_llvm_rt.c`
beside `tychoc`, `tychofmt`, `tycho-lsp`, `tycho-debug`, and `corelib/`.

- **Linux x86-64** — built and verified with `make release-check` and
  `make release-content`.
- **Windows x86-64 (mingw-w64)** and **macOS arm64** — supported via
  `scripts/release.sh` (macOS builds natively on Apple Silicon, including
  Objective-C `.m` / C++ shim linking).
- **Wasm (`wasm32-wasip1`)** — currently blocked on host WASI sysroot
  availability (`stdio.h`).

## Known limitations

- `--cache` incremental builds still use the C backend (`--backend=llvm --cache`
  is refused).
- C-to-Tycho callbacks accept named functions only (scalars, `ptr`, `void`).
- Tycho is pre-1.0. The language surface and corelib API may change before 1.0.

Prebuilt archives and checksums are attached to this release.
