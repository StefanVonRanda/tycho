# The LLVM IR prototype backend

`compiler/llvm` is the first slice of blood-roadmap Phase 3: an alternate
backend that consumes the typed IR (`compiler/tir`) and its layout metadata and
emits strict textual LLVM IR. The C backend stays the default, the oracle and
the fallback; `--emit-c` and default builds are unchanged.

## CLI

- `tychoc --emit-llvm FILE` prints the LLVM IR to stdout; `-o NAME` writes
  `NAME.ll` and prints `wrote NAME.ll`.
- `tychoc --backend=llvm FILE [-o NAME]` builds and links a native binary with
  `clang` by default (`--cc` overrides it), linking `runtime/tycho_llvm_rt.c`.
  `--fast`, `-g`, `--native`, `--target` map onto clang flags (`-g` does not
  yet add TIR line tables).
- `--backend=c` is the default. Any other `--backend=` value is refused;
  `--emit-c` combined with `--emit-llvm` is refused.

Unsupported constructs fail closed before writing anything, with
`llvm: ... is not in the LLVM backend subset (file:line)`. The default C build
of the same program still works.

## Supported subset

Types: `int`, `char`, `i8..i64`, `u8..u64`, `bool`, `float`, `f32`,
`string`, `bytes`, `[T]`, `[N]T`, structs (`struct`, `packed`, `align(N)`) and
newtypes over those. Expressions: integer/float/bool/string/char literals,
locals, arithmetic, comparison, short-circuit `and`/`or`, unary operators, bit
ops and shifts, explicit `CONV`, calls including recursion and `inout`
parameters, field reads/writes, array/fixed-array literals, indexing and
stores, struct construction, string/bytes slices, and the builtins `len`,
`str`, `print`, `println`, `eprint`, `eprintln`, `push`, `pop`, `to_bytes`,
`to_str`, `to_int`, `to_float`, `to_bool`, `to_f32`, `to_under`,
`to_u8..to_i64`, `chr`, `char_at`, `is_null`, `likely`, `unlikely`,
`size_of$`, `offset_of$`, `f32_to_bits`, `f64_to_bits`, `bits_to_f32`,
`bits_to_f64`. Statements: blocks, `let`/assignment, expression statements,
`if`/`elif`/`else`, `for cond`, three-clause `for`, `for x in` over arrays,
strings and bytes (all lowered as TIR `LOOP`), `break`, `continue`, `return`.
Simple generic function/struct instances whose field types are in the subset
also pass through because the checker monomorphises them.

## ABI, layout and runtime

- `int`/`char`/`i64`/`u64` are `i64`; `bool` is `i32`; sized ints keep their
  width; `float` is `double`; `f32` is `float`. This matches the C layout in
  `compiler/types/zlayout.ty`.
- `string` and `bytes` are `ptr` to a byte buffer with an 8-byte length header at
  `ptr - 8`, the Tycho string layout. String literals are static constants with
  the same header; concatenation, slicing and conversions allocate through the
  minimal runtime.
- Arrays and fixed arrays use `{ ptr, i64, i64 }` (24 bytes, alignment 8),
  matching `TychoArr*`. Structs use packed LLVM structs with explicit padding
  fields placed from the TIR `offset`/`size` metadata, so layouts agree with
  the C struct even for `packed` and `align(N)` declarations.
- `inout` parameters cross as `ptr`. Trapping helpers take the source file and
  line so array/string bounds, division/modulo by zero, empty `pop`, negative
  shifts, `chr` range and float-to-int range diagnostics match the C runtime
  byte-for-byte.
- Emitted metadata today: target datalayout and triple, `align 8` globals and
  allocas, `align 1` packed field and array-element accesses, and LLVM loop
  metadata (`!llvm.loop` with `llvm.loop.unroll.disable`). `@main` is a thin
  wrapper returning `i32`.

The runtime is deliberately minimal and malloc-based: prototype strings and
array buffers are not arena-managed or freed, and aggregate assignment copies
only the descriptor/struct value (shallow array aliasing where the C emitter
would deep-copy). Traps and conversions are matched; memory ownership is not
yet the full Tycho value model.

## Tests

`tests/llvm_backend.sh` (wired into `make test`) generates its fixtures in a
temp directory so the compiler corpora and pinned counts stay fixed. It builds
each supported program through both backends and compares stdout, stderr and
exit status byte-for-byte (13 differential cases including traps and stderr),
then checks fail-closed diagnostics, the C fallback, `--emit-llvm`/`-o`,
invalid `--backend`, and emitted IR metadata. It skips loudly if `clang` is
absent.

## Remaining Phase 3 work

Full language coverage (maps, enums/match, tuples, `opt`/`res`, closures,
`bounded`/`vec`/`soa`, channels/tasks/parallel, `extern` FFI, array slices,
generic breadth), deep value semantics and arena/ownership parity, debug line
tables, distinction between noalias/range metadata and packed layout
assumptions, target/PGO/LTO hooks beyond clang pass-through, differential
runs over the whole corpus/fuzz/Urani, bootstrapping the compiler with this
backend, and only then switching the default and retiring the C emitter.
