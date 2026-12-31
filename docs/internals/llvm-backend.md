# The LLVM IR backend

`compiler/llvm` is the first slice of blood-roadmap Phase 3: the default
backend that consumes the typed IR (`compiler/tir`) and its layout metadata and
emits strict textual LLVM IR. The C emitter remains the differential oracle as
an explicit legacy backend; `--emit-c` and `--backend=c` builds keep their
behaviour (element-wise expressions are emitted on one physical line so their
source-line traps agree with the TIR line; see Traps below). The LLVM runtime
implements `TYCHO_MEMFS` (exercised by the stub/twin parity fixtures
`tests/memfs_full.sh` and `tests/memfs_os.sh`) and emits `requires(...)` entry
checks matching the oracle's `tycho: precondition failed at
<file>:<line>: requires(<source>)` first line; tuple destructuring moves owned
fields rather than borrowing the hidden temporary. `--cache` uses the LLVM
split-object cache by default, and `make tychoc1` self-hosts the compiler
through this backend in two stages.

## CLI

- `tychoc --emit-llvm FILE` prints the LLVM IR to stdout; `-o NAME` writes
  `NAME.ll` and prints `wrote NAME.ll`.
- `tychoc --backend=llvm FILE [-o NAME]` builds and links a native binary with
  `clang` by default (`--cc` overrides it), linking `runtime/tycho_llvm_rt.c`.
  `--fast`, `-g`, `--native`, `--target` map onto clang flags; `-g` consumes the
  emitted debug type/variable/line metadata and builds at `-O0`. `--native` and
  `--target` also surface the cc1 target CPU/features as LLVM function
  attributes, and `--pgo-generate`/`--pgo-use` are validated by the same driver
  probe as the C path and passed to clang. `--shim FILE.c` and the other link
  flags reach this clang command exactly as they reach the C build, so extern
  fixtures and companions link the same way through both backends.
- `--backend=llvm` is the default; `--backend=c` selects the legacy C emitter.
  `--cache DIR` works with either backend, using per-source LLVM split objects
  by default. Any other `--backend=` value is refused; `--emit-c` combined with
  `--emit-llvm` is refused.

Unsupported constructs fail closed before writing anything, with
`llvm: ... is not in the LLVM backend subset (file:line)` (or a `tir: ... is not
in the script subset` diagnostic where the typed-IR lowering itself refuses the
construct, as it does for foreign types outside its extern surface). The C
build (`--backend=c`) of the same program still works. The compiler-storage
probe (`tests/fixtures/compiler_program_storage.src`) emits byte-identical C
through both backends. The LLVM backend is gated by `tests/llvm_backend.sh`,
`tests/llvm_own.sh`, and `tests/llvm_mem.sh`.

## Supported subset

Types: `int`, `char`, `i8..i64`, `u8..u64`, `bool`, `float`, `f32`,
`string`, `bytes`, `ptr`, `[T]`, `[N]T`, `bounded[N]T`, `vector[N]T` (lanes of `int`,
`float` or `f32`, widths 2..64), `soa [S]` over a struct element (including
generic struct instances and structs with heap fields), structs (`struct`,
`packed`, `align(N)`),
user enums (fieldless, scalar payloads, multi-payload and heap/string/tuple/
vector payloads, recursive and generic instances), `Option($T)` / `Result($T,$E)`
(including `Result(void, $E)` and `main() -> Result(void, string)`), tuples
(`tup(A, B, ...)`), function types (`fn(P...) -> R`), maps over `string` or
integer-like keys (`int`, `char`, `bool`, sized ints and newtypes over them),
fieldless enums, and hashable composite keys (structs, tuples, growable/fixed/
bounded arrays and vectors whose leaves are the checker's hashable key types,
plus newtypes over them), with any supported value type (scalars, strings/
bytes, arrays, fixed/bounded arrays, structs, tuples, enums/`Option`/`Result`,
vectors, SoA, function values, maps), `Channel(T)`/`chan(T)` bounded channels
and `Task(R)` handles, and newtypes over those.
Expressions: integer/float/bool/string/char literals, `null`, locals,
arithmetic, comparison, short-circuit `and`/`or`, unary operators (including
lane-wise vector `-`), bit ops and shifts, explicit `CONV` (including
scalar-to-vector broadcast), calls including recursion and `inout` parameters,
named-function
values, lambdas/closures, indirect calls through function values (including
captured function values, function-typed struct fields and array elements,
escaping closures and chained calls), field reads/writes, vector lane reads/writes by index or
`.x/.y/.z/.w` and `.r/.g/.b/.a`, named swizzles (`v.zyxw`, `v.xy`, `v.rgba`),
vector literal/arithmetic/equality, array/fixed-array/bounded-array literals and
indexing/stores, `len`/`push`/`pop` and element projection/scatter on `soa [S]`
(empty literal, `push` buffering, `len`, `xs[i]` gather, `xs[i].f`
projection read/write, whole-element `xs[i] = v` scatter, slices, equality),
`len`/`push` on bounded arrays with the C full-capacity trap,
arrays of equal length (element-wise `+ - * / %` over growable, fixed and
bounded arrays, with scalar broadcast in either operand position, fresh result
buffers and the C differing-length trap for two-array forms), tagged-char
arithmetic masked to `0..255`, struct/tuple/enum/Option/Result construction,
tuple construction, `.N` indexing and destructuring, enum
construction, `TAG`/`PAYLOAD` pattern tests (all `match` forms the checker
lowers: payload binds, nested patterns, wildcard and literal arms, `x is V`,
`or_return` / `or_else`), map literals, `len(m)`, `m[k]` reads/places,
`m.get(k[, d])`, `k in m`, `keys(m)`, `delete m[k]`, map equality and `str()` in
insertion order, structural equality on enums, structs, tuples,
vectors, arrays, fixed arrays and bounded arrays, string/bytes slices, and the
builtins `len`, `str` (scalars, vectors, arrays, fixed arrays and bounded
arrays), `print`, `println`, `eprint`, `eprintln`, `push`, `pop`, `to_bytes`,
`to_str`, `to_int`, `to_float`, `to_bool`, `to_f32`, `to_under`,
`to_u8..to_i64`, `to_ptr`, `chr`, `char_at`, `is_null`, `likely`, `unlikely`, `size_of$`,
`offset_of$`, `f32_to_bits`, `f64_to_bits`, `bits_to_f32`, `bits_to_f64`,
`pow`, `sqrt`, `floor`, `fabs`, `substr`, `split`, `find`, `die`, `exit`,
`reserve` (capacity hint; arrays allocate the requested capacity, maps check the bound and stay a no-op on the bump runtime),
`clock`, `now`, `read_file`, `write_file`, `getenv`, `list_dir`, `args`,
`input`, `read_all`, `to_bytes` for `string`/`bytes`/`[int]`/packed structs
and arrays of packed structs or sized numbers, `from_bytes$` for a packed
struct or such an array (exact-length / whole-record checks and little-endian
field packing matching C), `push(arr, bytes)` for `[int]` (each byte widens to
an element) and `[u8]` (raw bytes), and the deterministic `hash` builtin
(scalars, strings/bytes, fieldless enums, structs, tuples, arrays, vectors and
recursive field folds), plus concurrency builtins `channel(T, cap)`,
`send(ch, v)`, `recv(ch)` (yielding `Option(T)`), `close(ch)`, `ncpu()`, and
`wait(t)`. Unsupported shapes still fail closed clearly (for example map keys
outside the checker's hashable surface and non-POD extern aggregates; channel/
task/handle closure captures are refused by the checker before lowering).
Statements: blocks, `let`/assignment, expression statements, `if`/`elif`/`else`,
`for cond`, three-clause `for`, `for x in` over arrays, fixed/bounded arrays,
vectors, strings and bytes (all lowered as TIR `LOOP`), `break`, `continue`,
`return`, `select` (recv arms, `default:` and `closed:`) and `parallel for`
over a range, array, string/bytes or channel (see the concurrency rules below).
Generic function, struct and enum instances whose field/payload types
are in the subset pass through because the checker monomorphises them; the
`generic_builtin_breadth` and `corelib_builtin_breadth` differential cases
exercise instances over arrays, maps and structs plus `core:math`/`fmath`/
`result`/`strings` helpers. Lane-wise `math.min`/`max`/`clamp` at a vector lower
to TIR `vec_min`/`vec_max`/`vec_clamp` builtins (LLVM vector compare + select,
matching C's lane-wise bodies), and UFCS calls whose free function takes its
receiver as `inout` (e.g. `buf.write_u32_le(v)`) resolve in the checker/lowerer
and pass the receiver's address implicitly.

## ABI, layout and runtime

- `int`/`char`/`i64`/`u64` are `i64`; `bool` is `i32`; sized ints keep their
  width; `float` is `double`; `f32` is `float`. This matches the C layout in
  `compiler/types/zlayout.ty`.
- `string` and `bytes` are `ptr` to a byte buffer with an 8-byte length header at
  `ptr - 8`, the Tycho string layout. String literals are static constants with
  C's negative (`~len`) immortal marker in that header; the runtime length
  helper normalizes it. Concatenation, slicing and conversions allocate through
  the minimal runtime.
- Arrays, fixed arrays and bounded arrays use `{ ptr, i64, i64 }` (24 bytes,
  alignment 8), matching `TychoArr*`/`tycho_arr_*`. A bounded literal has
  capacity = its element count like C's `with_cap`; `push` checks against the
  type's `N` and calls the runtime's full-bounded trap before appending, while
  `len`/index/`for` read the header like an array.
- `soa [S]` is `%Soa_<si> = { ptr, ptr, ..., i64, i64 }`, one growable
  pointer per field of the element struct `S` followed by shared `len` and
  `cap`; size is `8 * (fields(S) + 2)`, alignment 8, matching C's stamped
  `SoaK` struct. The empty literal is `zeroinitializer`. `push` grows every
  buffer to `cap ? cap * 2 : 4` and shallow-copies old elements with the C
  full policy, then stores the evaluated struct's fields (raw field values,
  matching C `SoaK_push`, which does not deep-copy on append); bounds checks
  trap with `tycho: index %lld out of bounds (len %lld)` and no source line,
  matching `SoaK_bound`. `xs[i]` gathers a struct value from the field buffers
  (`xs[i].f` projects one buffer directly, so writes scatter one field);
  `xs[i] = v` scatters by deep-cloning each field like C `SoaK_set`, then
  stores; `pop` traps `tycho: pop from an empty array` with no line. A SoA
  copy (bind, argument, return, struct field) copies every field buffer
  shallowly into fresh storage with `cap = len`, matching C `SoaK_copy`;
  slices bounds-check like arrays (with source file/line on
  `tycho: slice [lo:hi] out of bounds (len N)`) and copy the subrange per
  field into fresh buffers. Equality compares `len` and every field of every
  element recursively through the same field-equality path as C `SoaK_eq`.
  Runtime helpers `@ty_ll_buf_copy`, `@ty_ll_buf_grow`, `@ty_ll_buf_slice`,
  `@ty_ll_soa_slice_bounds` and `@ty_ll_soa_pop_empty` are the malloc-without-
  free counterparts of the C arena helpers.
- Vectors use LLVM `<N x T>` with lane type `i64`/`double`/`float`; size is
  `align8(N * sizeof(lane))` and alignment 8, matching the packed/aligned-8 C
  `TychoVecV*` structs. Lane reads/writes use `extractelement` or a GEP into
  the memory-backed vector value, swizzles build the target cast from selected
  lanes, arithmetic is lane-wise LLVM vector/fp ops (integer `/` and `%`
  unrolled through the trapping runtime helpers), scalar operands broadcast with
  `insertelement`+`shufflevector`, and `==`/`!=` compare every lane.
- Array slices copy the `start..end` elements into a fresh descriptor
  (`@ty_ll_arr_slice`): bounds are checked against `len` and trap with
  `tycho: slice [lo:hi] out of bounds (len N)` at the TIR node line, matching
  the C emitter; omitted bounds are `0` / `len`. Elements that own heap
  storage are then deep-cloned in place through the per-type clone helper, so a
  slice of nested arrays or structs is independent of its source like C.
- Aggregate `str()` is lowered through per-type `@strH_<n>(ptr)` helpers (the
  same calling pattern as `@eqE_<n>`): structs print `Name(f, ...)`, tuples
  `(a, b, ...)`, arrays `[a, b, ...]`, and enums print the variant name
  (`pkg__Variant` for a package-mangled name) or `Variant(p, ...)` with payload
  values stringified recursively; invalid tags print `<?>`. This matches the C
  emitter's generated `tycho_str_S_*` / `tycho_str_T*` / `tycho_str_E_*`
  bodies, including `Option` (`None`/`Some`) and `Result` (`Ok`/`Err`).
- `extern fn` symbols are emitted as plain LLVM `declare`s with the C ABI the
  TIR `Extern` record names, matching the C emitter for the TIR-lowered extern
  surface. Scalars map as in the type table (`int`/`char`/`i64`/`u64` `i64`,
  `bool` `i32`, sized ints `i8`..`i64`, `float` `double`, `f32` `float`);
  `ptr` is `ptr` (`null` is `null`, `to_ptr` converts from `int`, `is_null`
  tests against null). `string` parameters pass `ty_ll_str_cstr` (NULL becomes
  `""`, a Tycho string is already NUL-terminated) and string returns pass
  through `ty_ll_str_from_c` (strlen-bounded copy; NULL stays NULL so an
  `err=null` adapter can observe it, and every string runtime helper treats
  NULL as the empty string). `bytes` parameters cross as two C arguments
  `(data ptr, i64 len)`; a `bytes` return is a `void` extern with trailing
  `(ptr *, i64 *)` out-parameters whose result `ty_ll_bytes_from_c` copies into
  a length-headered zero-byte-safe buffer and frees. Arrays `[T]` with scalar,
  string or POD element pass as `(data, len)`; `[int]`/`[float]` returns use the
  same trailing out-parameters and `ty_ll_arr_take` copies/frees the C buffer.
  `inout` scalars, pointers and POD structs pass the place address as `ptr`;
  `inout [T]` passes `(data, len)`; `inout bytes` passes `(slot ptr, len ptr)`
  after `ty_ll_bytes_mutable` copies an immortal literal into writable storage,
  then `ty_ll_bytes_commit` validates and commits the callee's shrink/move with
  the C runtime's exact trap messages (`tycho_llvm_rt.c`). Hidden `out=`
  pointers pass as `ptr`; `err=neg` and `err=null` are lowered by TIR, not by
  the backend.

  Flat POD structs (plain, natural layout, fields any C scalar except `string`,
  including `bool`, sized ints, `f32` and `ptr`) use the host cc's ABI. On
  x86_64 (the `-dumpmachine` default on Linux) that is SysV coercion: structs
  over 16 bytes cross as `sret` / `byval` pointers to a canonical `%C_<n>`
  type; smaller structs split into one or two eightbyte chunks whose LLVM types
  match clang (`i8`..`i64` integer chunks at their true byte width, `double` /
  `float` / `<N x float>` for pure floating chunks, mixed structs a literal
  `{ ... }`), packed/unpacked through a memory bounce over the `%S_<n>` layout.
  On Darwin arm64 (`-dumpmachine` names `arm64`/`aarch64` and `apple`/`darwin`)
  the emitted triple/datalayout are `arm64-apple-darwin` with AAPCS64
  coercion: homogeneous floating-point structs of 1-4 `double` (`float`) or
  `f32` fields pass and return as `double` / `[N x double]` or `float` /
  `[N x float]`; other structs up to 16 bytes pass as `i64` / `[2 x i64]` (an
  `i32` return for size <=4) through a memory bit bounce matching the C layout;
  structs over 16 bytes (and non-HFA structs beyond the register classes) cross
  as plain `ptr` / `sret`, never `byval`. Function entry allocas are hoisted to
  `entry:`, so a loop body never grows the stack on arm64.

  C callbacks (`fn(...)` extern parameters) are supported for a named Tycho
  function whose signature is C-ABI stable (int/char/sized ints/bool/float/
  f32/ptr params and result; no strings/arrays/structs/inout). The emitter
  passes `ptr @h_<target>` directly (its LLVM ABI matches the C wrapper
  signature) after validating the function's parameter/result types and
  rejecting closures, function variables (`FNVAL` required), mismatched
  signatures or non-C-ABI callback types with a clear `llvm:` diagnostic.
  Typed handles (`handle H: free: c_fn`, recorded in `tir.Module.handles`) are
  opaque `ptr` values: opener/handle extern params and returns cross as `ptr`,
  handle locals are tracked as owning scopes, explicit `close(h)` calls the
  destructor and clears the slot, and block/return/break/continue cleanup
  null-checks and calls the extern destructor once; `is_null`, borrowed handle
  parameters and branch-close paths match C. Destructor declarations must be a
  simple extern (no `err=`/`out=` adapter; scalar/ptr/void return), otherwise
  the LLVM path fails closed with a clear diagnostic. Structs/arrays that fail
  the POD/element layout check still fail closed with a `tir:` or `llvm:`
  diagnostic naming the shape, leaving the C backend as fallback. Direct
  `Option(string)` extern returns without `err=null` are lowered like the C
  path's nullable pointer (NULL -> `None`, empty string -> `Some("")`).
- Structs and tuples use packed LLVM structs with explicit
  padding fields placed from the TIR `offset`/`size` metadata (tuples use
  natural C struct alignment/tail padding), so layouts agree with the C struct
  even for `packed` and `align(N)` declarations.
- Enums follow the C emitter's two representations exactly. A fixed-size
  non-generic user enum whose payloads are all scalars is inline-packed:
  `{ i8 tag, union-payload }` with payload fields at the C variant-struct
  offsets and no inter-field padding, alignment 1. Every other enum (fieldless,
  heap payload, `Option`/`Result`, generic instance, recursive enum) is a `ptr`
  to a tagged cell: `i32` tag at offset 0, payload base at
  `align_up(4, max_payload_align)` (C `offsetof(E, u)`), each variant's payload
  laid out as its C payload struct; the cell size is the C struct's rounded
  size. Tags are variant declaration order; `opt` fixes `None = 0`,
  `Some = 1`; `res` fixes `Ok = 0`, `Err = 1`; `Ok()` for `T = void` carries no
  payload. `PAYLOAD` extracts by variant tag with the same payload order.
  Structural equality compares tags and the matching variant's payloads
  recursively through an `@eqE_<n>` helper emitted only for compared enums.
- Maps use `%tycho_map = type { ptr, i32 }` (16 bytes, alignment 8), matching
  the C `TychoMapM { d; int32_t len }`. The pointer names a bump-allocated
  `TyMapData` in `tycho_llvm_rt.c` holding raw key and value arrays at their
  own strides (`_sizeof(K)`, `_sizeof(V)`), a live length and capacity (and,
  for integer-like and string keys, open-addressed hash side indexes); a NULL
  data pointer is the zero/empty map. `string` keys use an 8-byte pointer slot
  and integer-like keys an 8-byte `i64` slot (widened/narrowed at the
  boundary, including `char`/`bool`/sized ints and newtypes);
  fieldless-enum keys store the enum value (`ptr` cell, 8 bytes, compared by
  tag) and composite keys store the key value at `_sizeof(K)` bytes (`%S_<i>`,
  tuple struct, `%tycho_arr` or vector layout) with `keys(m)` producing the
  key type's own array element width. The generated per-map helpers
  (`@map_<i>_find`, `_slot`, `_put`, `_get`, `_has`, `_del`, `_keys`, equality
  `_eq` and `_str`) keep entries in insertion order: first insertion fixes a
  key's position, updating a present key keeps it, and a delete tombstones the
  physical slot in O(1) so a re-insert appends at the tail. Entries live in
  physical slots with a per-slot `live` byte; `@ty_ll_map_ecount`/`@ty_ll_map_live`
  expose the scan ABI and `@ty_ll_map_mark_live` publishes appends. Appending
  compacts live entries in place when dead slots exceed cap/8, preserving
  insertion order and bounded memory without per-delete shifting. String-keyed
  maps look up through an FNV-1a open-addressed side index in `TyMapData`
  (`@ty_ll_map_find_s`, `@ty_ll_map_slot_s`, `@ty_ll_map_del_s`); integer-like
  keys use `@ty_ll_map_find_i`, `@ty_ll_map_slot_i`, `@ty_ll_map_del_i` with
  the odd-multiplier hash. Both indexes hold physical slot + 1, tombstone
  deletes and rehash after compaction, so the slot array owns order,
  delete+reinsert and equality semantics; delete releases an owned string key.
  String equality and ordering compare the length header and bytes with an
  inline <=8-byte path before falling back to `memcmp`. Composite/enum-keyed
  maps use a per-entry 64-bit structural hash and bucket chains of physical
  slots (`@ty_ll_map_hadd`, `@ty_ll_map_hfind`); the generated `@map_<i>_find`
  computes the key hash with `_hash_val` and walks only live hash-matching
  candidates in the bucket, verifying each with recursive `_eq_i1`, while
  `_slot` links a newly appended slot and compaction rebuilds the chains. A read
  misses to the value type's zero without inserting; a place (`m[k] = v`,
  `m[k].field = v`, `push(m[k], x)`, nested `m[k1][k2] = v`) uses `_slot`,
  inserting the zero value first and then storing the deep-cloned RHS, so
  array/struct/map values mutate in place inside the map slot. Entries own
  their values like every other backend value: literals, inserts, reads,
  `.get`, map copies, closure captures and by-value arguments/returns
  deep-clone owning `V` through `@clone_<n>`; string keys share immutable
  bytes and composite keys are deep-cloned on insertion (`@clone_<n>`) so
  later source mutation cannot alter a stored key. Equality compares lengths,
  finds each key in the other map and
  compares values deeply, independent of insertion order; `str()` prints
  `[k: v, ...]` in insertion order and empty as `[]`, matching C's
  `tycho_str_mapM`. Runtime helpers `@ty_ll_map_new`, `@ty_ll_map_len`,
  `@ty_ll_map_set_len`, `@ty_ll_map_ensure`, `@ty_ll_map_keyptr`,
  `@ty_ll_map_valptr`, `@ty_ll_map_del_at`, `@ty_ll_map_hadd`,
  `@ty_ll_map_hfind` and the integer/string-key index helpers
  are the bump-allocated counterparts of the C arena map helpers. Map keys
  outside the checker's hashable surface still fail closed with
  `llvm: map key type '...' is not in the LLVM backend subset`; array
  `reserve(n)` grows the zero-length buffer to exactly `n` (matching the C
  runtime's capacity hint) and map `reserve` checks the bound and stays a
  no-op on the bump runtime. Counted
  loops whose condition is `<`/`<=` against a local incremented once by 1
  (post step or last body statement), with an int/unmodified-local/`len()`
  bound and one direct `push` to an array local declared outside the loop and
  no break/continue/return/nested loop, reserve the exact trip count once via
  `@ty_ll_arr_reserve_between` and emit an unchecked direct append in the body,
  so the loop has no per-element capacity branch or grow slow path; an outer
  target under an active scratch region promotes the reserve allocation with
  `ty_ll_esc_begin`/`end` so the buffer outlives loop resets.
- Packed structs and arrays cross the bytes bridge through a generated
  little-endian field walk, not a raw `memcpy` of the LLVM struct: the LLVM
  `%S_` layout represents inline fixed-array fields as `%tycho_arr` handles
  while the TIR/C wire layout places their elements inline at the declared
  field offsets. `to_bytes(packed S)` allocates `_sizeof(S)` bytes
  (`@ty_ll_bytes_new`) and writes every scalar leaf (`int`/`char`/`bool`/
  sized ints/floats/vectors/fixed-array elements/nested packed structs)
  through `@ty_ll_put_le` at its TIR offset; `from_bytes$(S)` checks the exact
  length (`from_bytes$(<name>): expected N bytes, got M`), then reconstructs
  the LLVM value with `@ty_ll_get_le` and rebuilt fixed-array buffers
  (`@ty_ll_alloc`). Arrays of packed structs or sized numbers pack and unpack
  in a loop (`N*size` bytes, whole-record length check with `from_bytes$([T]):
  length N is not a multiple of K`), and empty inputs produce zero-length
  bytes/arrays; non-packed or heap-containing aggregates fail closed. The
  same layout rules cover nested packed structs, `vector[N]T` lanes, and
  `[N]T` fields (including `size_of$`/`offset_of$` from the TIR layout).
  The internal `%S_` representation size (`_struct_ll_size`, e.g. a packed
  struct's inline fixed arrays become `%tycho_arr` handles) is kept separate
  from the packed wire size `s.size`: array packing/unpacking uses the internal
  stride for the in-memory `%S_` buffer and the packed stride for the byte
  stream, and array/clone/push/map allocations use the internal size. Mixing
  the two corrupted arrays of packed structs with fixed-array fields (clone
  buffer overflow, then garbage lengths); `packed_fixed_arrays` locks the
  round trip.
- `push(xs, to_bytes(...))` on `[int]` widens each byte to one element and on
  `[u8]` appends raw bytes via `@ty_ll_arr_int_append_bytes` /
  `@ty_ll_arr_u8_append_bytes`: one geometric growth over the full byte run,
  preserving existing elements and the C overflow/length semantics (TIR marks
  this form with a `CONV` from `bytes` to the element type).
- `hash(x)` is deterministic across runs/hosts like the C `_hash_det`:
  SplitMix64 (`@ty_ll_hash_i64_det`) for integer-like scalars, enum tags and
  floats after bit canonicalization (including `-0.0 -> 0.0`), SipHash-1-3
  with the fixed reference key (`@ty_ll_hash_str_det`) for strings/bytes, and
  the C FNV-style fold (`* 1099511628211 ^ child`) for tuples, structs,
  vectors, fixed/ordinary arrays and nested aggregates (including the C
  runtime's `tycho_arr_int/float/str_hash_det` seed for primitive arrays and
  packed-struct fixed-array field semantics).
- The LLVM runtime also implements the C runtime's float formatting under a
  C numeric locale (`newlocale`/`uselocale`, with the decimal-point fallback)
  and the C-runtime test hooks `tycho_test_make_locale_hostile`,
  `tycho_test_float_roundtrip` and `tycho_test_float_roundtrip_prec`, so the
  locale/roundtrip corpus fixtures link and agree byte-for-byte with C.
- Function values use `%tycho_fn = { ptr, i64, i64 }` (24 bytes, align 8),
  matching the C emitter's `FnC` descriptor size/layout (`call`, `c0`, `c1`).
  The call pointer has the internal thunk signature `R (ptr env, P...)`:
  every named function taken as a value gets an `@fnref_<n>(ptr %env, ...)`
  adapter that ignores `env` and calls `@h_<name>`, and every lambda is emitted
  as `@h_<name>(ptr %env, ...)` with its `ncaps` leading TIR locals loaded from a
  per-lambda `%Env_<n>` capture struct. A descriptor carries its capture struct
  in `c0` (`ptrtoint`/`inttoptr`), allocated with `ty_ll_alloc`; a
  non-capturing lambda or named-function reference has `c0 = c1 = 0`. An
  indirect call evaluates the callee once, tests the call pointer against null
  before evaluating arguments, and traps via `ty_ll_fn_null_die` with the C
  runtime's exact `tycho: call of a null function value` message and exit 1.
  Captures are bound by value at closure construction through the same
  deep-clone helpers used for ordinary copies: scalars, strings (immutable in
  this runtime), pointers and function values copy by value; arrays, fixed
  arrays, bounded arrays, structs, tuples, heap enums and newtypes over them
  are cloned recursively (fresh buffers and cells, so later mutation of the
  original is invisible to the closure), including recursive aggregate types
  (structs/enums reaching themselves through fields, payloads, arrays or maps):
  clone-helper registration is one-per-type and the emitted helper recurses
  over the finite value, matching C's deep-copy semantics. Environments are
  malloc'ed
  and never freed like other prototype storage, so an escaping closure is safe
  without arena re-homing. A source-level null function value comes from a
  map miss / zero function value (`m["missing"]` of a `fn`-valued map): the
  emitted null guard traps through `ty_ll_fn_null_die` with the C message and
  exit 1, checked by the `map_null_fn` differential case and the runtime trap
  helper test.
- Concurrency uses the same runtime model as the C backend, without arenas.
  A `chan(T)`/`task(R)` local is an 8-byte `ptr` handle; its element/result type
  is registered for deep-clone helpers exactly when the type owns mutable
  storage. Channels are bounded Vyukov-style MPMC rings (minimum 2 cells, power
  of two capacity) in `runtime/tycho_llvm_rt.c` with per-cell value buffers and
  per-cell payload arenas;
  `channel(T, cap)` traps `tycho: channel capacity must be >= 1` for `cap < 1`
  and `tycho: channel capacity too large` on overflow, `send` on a closed
  channel traps `tycho: send on a closed channel`, `close` twice traps
  `tycho: channel already closed` with the C close call site (`at file:line`),
  `recv` drains buffered values after close and then returns `None`, and
  `try_recv` is used internally by `select`. For escape-supported element
  types (including raw `ptr` leaves), `send` claims the cell
  (`ty_ll_chan_send_begin`), resets/reuses its payload arena, deep-copies the
  payload into it, commits the element bytes (`ty_ll_chan_send_commit`) and
  publishes; `recv`/`select` claim the cell (`ty_ll_chan_recv_claim` /
  `ty_ll_chan_try_claim`), deep-copy the payload out of
  `ty_ll_chan_cell_val` into the receiver's current arena or scratch region
  with `_esc_val` (`@esc_clone` helpers: arrays/maps/structs/tuples/enums and
  inline fixed arrays get fresh storage; strings/bytes are copied to a durable
  header or retained when already durable), and release the cell
  (`ty_ll_chan_cell_done`) only after the copy-out. Receivers never adopt
  cell-arena pointers because the sender may reset and reuse that cell's arena
  for the next message as soon as the cell is dequeued; the copy-out is what
  keeps values read after `recv`/`select` (and their cleanup) independent of
  later sends. Channel-form parallel loops copy their loop variable out before
  releasing the cell so the body owns receiver-side storage. On send, non-scratch
  callers clone mutable storage into the cell arena and share durable
  strings/bytes from their own arena (fresh expressions keep the legacy move
  into the cell value); scratch-worker senders deep-copy arrays into the cell
  arena and allocate cloned strings/bytes durably (not cell-owned) so the
  receiver can share them after the cell is recycled. Unsupported element
  types keep the legacy fixed-cell byte copy and pointer sharing. Channel handles bound to an internal alias (the hidden `$c`
  of a `for x in ch` or `parallel for x in ch` lowering) are not finalized a
  second time; only the creating `LET` owns the channel.
- `spawn f(args)` allocates an `HTask` and a task-owned argument block (the
  first word is the task pointer, remaining fields laid out at natural size
  offsets), evaluates arguments left to right and deep-clones any owning value
  into the snapshot before starting the thread. Each spawn site gets one
  `define internal ptr @ty_spawn_<n>(ptr %arg0)` thunk that reads the block,
  calls `@h_<callee>` and stores the result into a task-owned result block
  (`_sizeof(result)` bytes); `wait(t)` joins the thread, deep-clones the result
  out, then releases the task's argument/result blocks. A named task keeps its
  handle until its scope's finalizer (`ty_ll_task_finish`, emitting the C
  implicit join on normal block exit, `return`, `break` and `continue`), while
  `wait(spawn f(...))` frees the anonymous handle directly; a second `wait` on
  the same handle traps `tycho: task already waited`. Concurrently-live tasks
  are capped at `TYCHO_MAX_TASKS` (default 1024) with the C message
  `tycho: too many concurrent tasks (max N); raise TYCHO_MAX_TASKS to override`.
  `select` evaluates each channel arm once, tries arms left to right via
  `ty_ll_chan_try_claim` (legacy types via `ty_ll_chan_try_recv`), takes the
  first status-1 arm, records any status-0
  (open-but-empty) arm, and repeats with the C `ty_ll_select_pause` ladder
  until a value arrives or all arms are closed/drained; `default:` and
  `closed:` follow the C emitter's precedence (with both present, closed wins
  when every arm is closed and drained). `parallel for` is supported over
  ranges, arrays, strings and bytes: the backend outlines the TIR body into a
  worker function (`@ty_parfor_<n>(ptr)`), partitions `[lo, hi)` into
  `min(width, hi-lo)` chunks clamped to 1..64 (evaluating the declared width or
  `ncpu()` once, with the same declared-width range check), starts one task per
  chunk through `ty_ll_task_*`, and joins tasks in chunk order. Read-only outer
  locals are passed as shallow snapshot fields in each task's argument block
  (valid because value semantics forbid mutating a read-only capture while the
  loop is running); an outer `int`/`float`/`f32` local assigned directly in the
  body is a per-worker reduction seeded at 0/1, accumulated with `+`/`*`, and
  stored into the task result block and combined into the outer local in chunk
  order. `break`/`continue` end/advance that worker's chunk; nested parallel
  loops emit nested workers. Bodies that mutate an outer local through a
  place/index/map/pointer (`ADDR`), mutate a captured array/map/SoA via
  `push`/`pop`/`reserve`/`delete`, return, or reduce a non-`int`/`float`/`f32`
  outer local keep the deterministic single-worker sequential schedule so
  existing semantics remain exact; `parallel for x in ch` still lowers in TIR
  to a sequential drain loop over `recv`. Runtime channel/task
  storage is malloc'ed; string/array/map bump storage uses a single global
  pair until the first task spawn sets a release flag, then every thread uses
  its own `__thread` pair, so spawned tasks allocate safely in parallel
  without locking while single-threaded programs avoid the Darwin
  `tlv_get_addr` call on every allocation. Loop scratch regions (below) are
  per-thread too and stay inside a thread; everything outside an eligible
  loop remains never-freed bump or malloc storage.
- `inout` parameters cross as `ptr`. Trapping helpers take the source file and
  line so array/string bounds, bounded `push` capacity, division/modulo by zero,
  empty `pop`, negative shifts, `chr` range and float-to-int range diagnostics
  match the C runtime byte-for-byte. Vector lane bounds traps (`@ty_ll_vec_oob`)
  print the same `tycho: index ... out of bounds (len N)` text with no source
  line, matching the C runtime's `TYCHO_EXIT()` path. Vector integer `/` and
  `%` lane traps use the TIR node line; the C emitter emits the element-wise
  expression on one physical line under its statement `#line`, so both backends
  report the same `at file:line` on x86-64 and arm64, including when the
  expression is nested inside another expression (checked by the
  `traps_vec_div`, `traps_vec_mod`, `traps_vec_div_overflow` and `traps_aw_div`
  differential cases).

## Metadata and attributes

Emitted by this backend from TIR/layout information:

- stable `source_filename` from the source path passed to `tychoc` (escaped
  into the IR string), ahead of the host-selected target datalayout and triple
  (x86_64 Linux default, or `arm64-apple-darwin` on Darwin arm64 from
  `cc -dumpmachine`). Clang's IR PGO keys internal functions by
  `<source_filename>;<name>`, so this binds profile identities to the Tycho
  source rather than the transient `<output>.ll` path; profile generate/use
  builds with different `-o` outputs still match;
- `inline(always)`/`inline(never)`/`cold` declaration attributes on TIR
  functions reach the IR as `alwaysinline`/`noinline`/`cold` function
  attributes for non-generic and monomorphized generic instances (the default
  stays `inlinehint`), matching the C backend's attribute mapping;
- target function attributes: the driver emits a one-function C probe under
  the active target flags (`clang -S -emit-llvm`, falling back to `clang -###`
  token parsing when the C compiler is not clang or the probe fails) and copies
  the probe's complete `"target-cpu"` and `"target-features"` values onto user
  functions, `@main`, and synthetic helpers (clone/equality/`str`/map/fnref/
  spawn/parfor) (`attributes #0 = { "target-cpu"="..."
  "target-features"="+...,-..." }`). If the clang probe and `clang -###`
  fallback are unavailable, the driver parses `cc -###` (GCC) for `-march=`
  and emits the resulting `"target-cpu"` without a feature list. `--native` yields the host CPU and full
  feature list (e.g. `znver5` with `+avx512f`...`-xop` on the reference host);
  `--target x86-64-v3` yields `"target-cpu"="x86-64-v3"` with its full feature
  string. The default Linux host emits `"target-cpu"="x86-64"` with
  `+cmov,+cx8,+fxsr,+mmx,+sse,+sse2,+x87`; Darwin arm64 default emits
  `"target-cpu"="apple-m1"` and its full implied feature set. Copying clang's
  complete list, rather than only the driver's explicit `-###` feature flags,
  matters on arm64 Darwin: a partial list made Apple's LTO treat emitted
  functions as incompatible with the runtime C module and refuse to inline
  `ty_ll_*` helpers. The same `-march=` flag still reaches clang, so
  attributes and compiled runtime agree; `--target` levels the cc rejects are
  refused by the driver as in the C path. Triple/datalayout remain
  host-machine selected, and there is no per-function target cloning,
  multiversioning or `target(...)` attribute syntax;
- self-recursive TIR functions carry `align 32` on their definition (internal
  entry alignment for functions that cannot be inlined into their caller);
  non-recursive functions keep the default alignment so inlining them into
  `@main` does not shift unrelated hot-loop layout;
- `!range` metadata is emitted only on loads/calls (the LLVM verifier rejects
  `!range` on `store`); the engine build caught a bool store with range and
  all store sites now omit it while bool loads keep `!range !2`;
- the source `unroll(N)`/`unroll(never)` attribute is carried in the TIR `LOOP`
  node (`i`: 0 none, -1 never, 1..64 count) and emitted as a distinct
  `llvm.loop` metadata node with `llvm.loop.unroll.count N` or
  `llvm.loop.unroll.disable`, overriding the automatic hint; unattributed loops
  whose body and post block contain no nested `if`/loop/`break`/`continue`
  carry `!llvm.loop !0` (`llvm.loop.unroll.count` 4), mirroring the C emitter's
  clang unroll hint for straight-line bodies; other unattributed loops carry no
  loop metadata;
- debug metadata for user functions: `!llvm.dbg.cu`, `!llvm.module.flags`,
  `!DIFile`, a per-signature `!DISubroutineType` (return and visible parameter
  debug types), `!DISubprogram`, and `!DILocation` with the exact TIR node line
  attached via `!dbg` (parent-node line restored over nested expressions).
  Debug type DIEs are created lazily for supported TIR types: `!DIBasicType`
  for `int`/`char`/sized ints/`bool`/`float`/`f32`;
  `!DIDerivedType` pointer types for `string`/`bytes`/`ptr`, typedef wrappers
  for newtypes, and `DW_TAG_member` children; `!DICompositeType` structures for
  user structs (with exact field offsets), tuples, array/fixed/bounded
  descriptors (`data`/`len`/`cap`), maps, function values, vectors, SoA,
  channel/task handles, inline enums (`tag` + layout size) and pointer-cell
  enums/Option/Result (`cell` pointer). Every named local, parameter and
  capture gets a `!DILocalVariable` (parameters carry `arg: n`) anchored with a
  safe `llvm.dbg.declare` on its alloca or by-ref `%arg` slot, plus
  `llvm.dbg.value` updates after every local `LET`/`SET` store and at
  parameter/capture entry so the live value follows each assignment;
  declaration lines come from the TIR `LET` node for locals, the parameter's own
  source line for parameters (TIR `Local.line` carried from the parser through
  the signature table) and the function line for captures. Each nested TIR
  `BLOCK` opens a `!DILexicalBlock(scope: parent, file, line)` (cached by
  parent/file/line, with the function body itself staying in the subprogram
  scope); block-local `!DILocalVariable`s and the locations of statements and
  allocas inside the block use that block scope, restored when the block ends.
  The debug DIEs/locations are always emitted in the IR, ignored by clang
  unless `-g` is passed, and don't change program output. Synthetic helpers
  (clone/equality/`str`/map helpers, `@fnref_` adapters, spawn thunks,
  parallel-for workers and the `@main` wrapper) each get a cached
  `DISubprogram` scoped to a synthetic `<tycho-helper>` file whose
  `line`/`scopeLine` reuse the helper's trigger line (0 when none), attached to
  the `define` via `!dbg`; their instructions carry locations in that helper
  scope, while `dbg.declare`/`dbg.value` for captured source locals are
  suppressed inside synthetic worker bodies so debug scopes never mismatch.
  Clone, `str`, equality and map helpers reuse the trigger file/line recorded
  when the type was first needed; spawn thunks, fnref adapters and the `@main`
  wrapper use the spawn expression's or source function's line;
- sound value metadata: `!range !{i32 0, i32 2}` on every `bool` load; enum tag
  loads carry `!range !{i32 0, i32 nvariants}` for pointer-cell enums and
  `!range !{i8 0, i8 nvariants}` for inline enums up to 127 variants (TIR
  constructs only valid tags); no non-bool integer ranges are inferred because
  TIR does not retain value-range facts;
- alignment: allocas are `align 8`, local slot loads/stores use `align 8` (or
  `align 1` for an `inout` by-ref parameter whose caller address may be
  unaligned), and place alignment propagates through struct fields and tuple
  elements when the base alignment and exact field/element offset justify it;
  packed/unaligned offsets, array element buffers with unknown index stride,
  enum payloads and FFI/i8 byte accesses stay `align 1`;
- `noalias` and `nonnull` return attributes on allocating runtime helpers:
  `ty_ll_alloc`, the string concat/slice/format helpers, `ty_ll_chr` and
  `ty_ll_map_new` (the runtime aborts on OOM and always returns fresh non-null
  storage). `ty_ll_buf_copy/grow/slice` can return NULL for empty input, so
  they keep `noalias` without `nonnull`; user `by_ref` (`inout`) pointer
  parameters get `nonnull`, `noalias` when `_inout_noalias_ok` holds (no raw
  `ptr`/handle/channel/task or heap-owning by-value parameter, and the
  function is never referenced by `FNVAL`; the checker enforces disjoint
  mutable roots at every direct call),
  plus `readonly` when the module read-only inout fixed point proves the
  function never mutates through any inout parameter; plain `ptr` parameters
  keep no alias/nonnull claims (they may alias or be null);
- conservative TBAA: a `!{!"Tycho TBAA"}` root with one child node per scalar
  access type (`int`, `char`, `bool`, `float`, `f32`, sized ints; all pointer
  spellings share one `ptr` node), attached only to scalar local/parameter/
  field/tuple/array-element loads and stores emitted from typed source places.
  Enum tag reads/writes (inline `i8` tags and pointer-cell `i32` tags) also
  carry scalar TBAA tags (`u8`/`i32`), and generated map helpers tag scalar
  key/value loads/stores in `_find`/`_slot`/`_put`/`_get`/`_keys`/equality/
  `str`/clone with the key/value type's tag; generated array equality (`str`/
  hash) helpers tag their typed scalar element loads, and clone helpers tag
  scalar element and enum-payload loads/stores with the element/payload type's
  tag (aggregate elements/payloads and whole-buffer/whole-aggregate copies
  stay untagged). Capture env loads/stores, spawn-thunk argument loads, spawn
  argument/result stores, wait task-result loads, parfor capture/reduction
  loads/stores, select-local stores, array literal/repeat element stores,
  packed fixed-array element loads/stores, array arithmetic element
  loads/stores, `Option` payload stores, enum equality/str payload loads, and
  `str` helper struct/tuple field scalar loads also carry scalar/path tags
  when the value is scalar (`tbaa_helper_extra`); slice element copy loops,
  array `pop` temp loads, channel send/receive/select temp slots, PARFOR
  channel loop-variable stores, map slot zero-value temps and `%tycho_map`
  i32 length-field stores now carry scalar tags too (`tbaa_helper_more`;
  whole array/map copies stay untagged). SoA/vector descriptor length and
  capacity i64 header fields also carry scalar i64 tags across index/push/pop/
  slice, and descriptor buffer-pointer fields carry scalar ptr tags
  (`tbaa_soa` assertions); `%tycho_map` field-0 pointer loads/stores,
  `_push_builtin` temporary element stores, string-index i8 loads, and
  `_pin_emit` array-element/i64 loop-counter accesses are scalar-tagged too
  (`tbaa_helper_more`); internal i64 loop-index/temp slots in array/map/clone/
  hash/parfor/extern-helper loops also carry scalar i64 tags; remaining
  pointer temp/task-header/bytes-mutable scalar stores and task-header pointer
  loads carry scalar ptr tags (`tbaa_helper_more` store assertion); handle and
  heap-enum pointer values (`chan`/`task`/declared handles/`opt`/`res`/
  non-inline enums) use the scalar ptr tag via `_tbaa_ptr_ty`, as do
  zero-initialized pointer local slots, receive/select/task-array/channel
  cleanup pointer temp loads, and bytes-mutable pointer loads/stores
  (`tbaa_helper_scalar`/`tbaa_helper_more` align-8 ptr assertions); aggregate
  copies remain untagged; SoA field-buffer scalar
  loads/stores (gather/scatter, push/pop, equality, field stores) carry the
  field type's tag; scalar enum payload loads/stores carry their payload
  type's tag (aggregate payloads stay untagged). Aggregate copies, byte/string
  data, aggregate payload accesses and extern/runtime calls are left untagged
  so they remain may-alias with everything. Struct field stores now also use
  hierarchical struct-path TBAA (`_tbaa_field`): a `"S:<ty>"` struct node
  lists scalar member type nodes at their byte offsets (e.g. `int` at 0/8,
  `float` at 16) and each field store attaches an access tag
  `!{!struct_node, !field_type_node, i64 offset}`; whole-struct copies stay
  untagged so they remain may-alias. Tuple field loads/stores use matching
  tuple-path tags (`_tbaa_tup`): a `"T:<ty>"` tuple node lists scalar member
  type nodes at their offsets and each `.n` access attaches
  `!{!tuple_node, !member_type_node, i64 offset}`. SoA field-buffer scalar
  loads/stores (push/pop/index/equality/scatter) use the same struct-path
  access tags via `_tbaa_spath`, so `s[i].a` and SoA gathers share the
  `"S:<ty>"` field offsets. Reading a scalar field from a local or parameter
  struct place now emits a direct field-address load with the same path tag
  instead of loading the whole struct and extracting (`tbaa_struct_load`);
  nested `FIELD`/`TUPIDX` chains rooted at a local also take the direct path
  (`tbaa_struct_nested_load`), as do struct-field reads through local array
  indexing (`xs[0].a`, `tbaa_array_struct_load`). Scalar struct-field reads
  from map values (`m[k].a`) now emit a direct `map_<n>_find` +
  `ty_ll_map_valptr` field address load with the struct-path tag (missing keys
  phi the scalar zero) instead of `map_<n>_get` returning the whole untagged
  struct (`map_struct_field`); tuple fields from map tuple values (`m[k].0`) use
  the same direct `map_<n>_find` + `ty_ll_map_valptr` path with tuple-path tags
  (`map_tuple_field`), while whole-struct copies and non-scalar map/aggregate
  bases stay untagged.

`likely(cond)`/`unlikely(cond)` attach cached `!prof !{!"branch_weights", i32
2000, i32 1}` / `!{!"branch_weights", i32 1, i32 2000}` metadata to the
conditional branch of `if` and loop headers (matching the C backend's
`__builtin_expect` hint; no profile data is required).

PGO and LTO: `--backend=llvm` validates `--pgo-generate`/`--pgo-use` with the
same driver probe and refusal messages as the C path before lowering or writing
IR, then appends the resulting flags to the clang command (`-fprofile-generate=<dir>`
for clang, which emits `.profraw` files when the binary runs;
`-fprofile-use=<path>` plus `-Werror=profile-instr-missing` for clang, expecting
a merged `.profdata` path; GCC profile directories are not accepted because
the IR path uses clang). Tycho emits the static source-hint profile metadata
itself (`!prof !{!"branch_weights", ...}` for `likely`/`unlikely`, cold trap
branches and `inline`/`cold` function attributes) plus the stable
`source_filename` above, so clang's IR instrumentation records internal
function profiles under stable names. Clang's own `PGOInstrumentationGen`/
`PGOInstrumentationUse` passes then emit and consume the profile-derived
function-entry-count and branch-weight metadata (`!prof` nodes on functions,
branches and selects) in optimized IR; Tycho does not parse binary `.profdata`
or invent counts. LTO stays the probed `-flto`/`-flto=auto` clang flag alongside
PGO; `--cache` selects the C build path (the cache manifest applies to that
path, and explicit `--backend=llvm --cache` is refused).
Refusals for missing directories/paths, combined generate+use, cc-rejected
profile paths, stable profile keys, function-attribute metadata and the full
generate/merge/use cycle (when an `llvm-profdata` binary is available) are
tested.

Still open: target multiversioning; Tycho-side profile-data parsing (clang
consumes `.profdata`); non-enum integer value ranges and further user-pointer
alias facts (by-ref `noalias`/`nonnull`/`readonly` params landed); further TBAA
for aggregate enum payload/map storage and aggregate copies (struct-, tuple-,
SoA-field and scalar array/enum-payload helper tags landed).

Wasm target (blocked, not implemented): host clang 23 has the `wasm32`
targets and `wasm-ld`, and it can compile/link a freestanding object, but there
is no WASI sysroot (`clang --target=wasm32-wasip1 -v` has an empty sysroot and
`/include/wasm32-wasi` does not exist). `clang --target=wasm32-wasip1 -c
runtime/tycho_llvm_rt.c` fails immediately with `fatal error: 'stdio.h' file
not found`; the runtime also needs pthreads, mmap, dirent, locale, stdio and
malloc, none of which are available in the sysroot-less target. The backend's
hardcoded x86_64/arm64 datalayout/triple and 64-bit `ptr`-size assumptions
would also need a wasm32 data layout and runtime port. A real Wasm target
therefore requires a wasi-libc sysroot plus a runtime port (or a freestanding
runtime subset); it is not faked here.

Value semantics match the C emitter's deep value model. A value copy clones
everything that owns heap storage: `let`/assignment, by-value call arguments
(borrowed read-only parameters; sink parameters deep-copied into the callee
frame at entry unless every direct call site passes a fresh expression and the
function is never taken as a value, in which case ownership moves without a
clone), returns of parameters/captures (returning a function-local
value or a fresh construction/call result moves it, since the source dies or
is uniquely owned and bump storage is never reused), array/tuple/struct/enum
and Option/Result construction, `push`, slice elements and closure captures all
go through per-type `@clone_<n>` helpers emitted on demand, except that
uniquely owned fresh expressions (`NEW`/`VARIANT`/`ARRAY`/`MAPLIT`/`TUPLE`/
`SLICE`/`MAPGET`/`CALL` results) are moved into their destination without a
second deep clone. A `LET` binding of a place (or a `match` payload of a place) whose root and
binding are never mutated, address-taken, returned or captured (notably
`for x in xs` loop variables, hidden loop snapshots and match payloads)
borrows the source storage instead of deep-cloning each element. Array/fixed/bounded
helpers allocate a fresh buffer of `len` elements through `ty_ll_arr_new` (or
`ty_ll_arr_clone` when the element type is plain) and clone nested elements;
struct/tuple helpers rebuild the value cloning heap-bearing fields; heap-enum
helpers allocate a new cell and clone the active variant's payloads (fieldless
and inline enums copy by value); SoA helpers copy each field buffer shallowly
through `ty_ll_buf_copy` (C `SoaK_copy` semantics, also used for SoA closure
captures). `inout` and place writes still address the
original storage; reads/binds clone, so mutating a `match` payload binding,
struct/tuple field or `inout` parameter cannot alias another value. Strings
and bytes are shared because they are immutable in this runtime, and closure
environments are shared after their captures were cloned (the lambda body
borrows its frame). Trap and conversion semantics are matched.

Plain by-value parameters are read-only borrows in Tycho (the checker refuses
mutating a parameter; a callee that wants to mutate copies it with `y := x`),
so the emitter stores the incoming argument into the parameter slot without
cloning; `sink` parameters clone at entry only when `_sink_can_move` fails
(any call site passes an argument that is neither fresh nor a single-use
loop-free local, the function is referenced by `FNVAL`, or there are no direct
calls); otherwise a fresh expression or a loop-free single-use local (one
`LET`, one `LOCAL` mention which is the sink argument, no address taken, no
`SET`) is moved into the sink slot. The checker already enforces that a sink
argument is the variable's only mention. This matches the C emitter's
borrow-on-read elision and removes the quadratic token-array copies that made
the engine's embedded script compiler exhaust memory under the LLVM backend
(now `urani script` on the base scripts matches the C engine byte-for-byte).

Array slices passed directly to a non-sink by-value call argument, or bound to a
local that is never mutated/address-taken/returned/captured while the source root
is likewise unmutated, use `@ty_ll_arr_view` (a shallow `{data+lo*esz, len, cap}`
descriptor) instead of copying elements; read-only callees cannot retain or
mutate the view, and any retained/mutated destination takes the copying slice
path. Read-only operations avoid unnecessary copies without changing semantics:
inline-enum `TAG`/`PAYLOAD` extraction reads the operand's storage in place
through `_base_addr` when it is a place (local, field, index, tuple element),
so `match` arms do not copy the enum value to a temporary stack slot or reload
it; only non-place operands (calls, constructions) use a stack copy. String and
bytes concatenation chains (`a + b + c + ...`) flatten up to six evaluated
operands into one `@ty_ll_str_concat3..6` call instead of allocating each
intermediate string; overflow chains fold pairwise through `@ty_ll_str_concat`.
Within `lhs = rhs` where `lhs` is a local, the one value-consuming use of that
local in `rhs` (`S(out, ...)`, `[out, ...]`, `out = C(out)`) is moved instead
of deep-cloned, because the assignment overwrites the binding; a second use
still clones. A `return` context similarly moves each distinct function-local
slot embedded in a tuple/array/struct/enum/slice return value (checked against
the callee's parameter/capture boundary) so returning `(out, i)` moves the
array rather than copying every element. A single-use local (one
`LET`, one `LOCAL` mention, no `SET`/`ADDR`) whose `LET` and use have the same
loop nesting path is also moved without cloning when consumed by `push`
(non-promoted targets), a `SET` place write, array/struct/tuple/enum
constructors or map-literal values, via `_last_use_local`; locals declared
outside a loop still copy inside it. Closure captures also move without cloning
when the capture is a fresh expression or a last-use owned local whose LET is
owned (`_slot_fresh_let`); the source slot is zeroed after the env store so
scope cleanup cannot double-destroy it, while borrowed/non-owned captures
still deep-clone (`own_closure_capture_lastuse_move`). Read-only match payload bindings that
only flow into scalar expressions or borrowed call arguments remain borrowed
from the subject (`_ret_mentions` distinguishes a returned value from a local
read inside a returned expression); mutating, address-taking, capturing or
returning the binding itself still forces a copy. Mutation and escape blocking
are tracked separately (`blocked` vs `escaped`): a returned local embedding a
slot blocks borrowing that slot's value, while a source root that is itself
returned or captured only blocks borrowing when it is also mutated. The
backend computes a whole-module fixed point (`_build_fnmut`) marking functions
that may mutate through any `inout` parameter (directly or transitively via
calls passing `&param`); passing `&x` to a read-only helper such as `_base_ty`
or `_targs` no longer blocks borrowing from `x`, removing deep clone chains
across the type/LLVM emitters. Scalar metadata lookups (`_sizeof`, `_tyalign`,
`_ty_ll`, enum variant/payload lookup, inline/align/maxpay/base/size) are
memoized in `G` keyed by type string so repeated IR queries reuse cached
results instead of rebuilding arrays and substrings per instruction.
A read-only string/bytes local whose only assignment shape is `s = s + piece`
(with no other aliasing uses) is compiled as a geometric in-place accumulator
through `@ty_ll_str_append`/`@ty_ll_str_append_char` and a per-local
`%LLStrAppend` state; the first append copies the initial string into a fresh
buffer, so shared literals/aliases are never mutated. Because LLVM strings are
shared immutably, direct-local reads that could alias a later in-place append
(`t := s`, `push(xs, s)`) snapshot through `@ty_ll_str_clone`, and container
literals propagate the surrounding retain context (a tuple/struct/array
returned as the function's exit value may keep its accumulator eligible, while
a stored/assigned container still disqualifies it); calls, field/place stores,
map inserts and channel sends remain disqualifying.
Both are unobservable to programs (enum reads, string immutability) and keep
the C backend's evaluation order. Emitted user functions get `internal`
linkage and `inlinehint` (matching the C emitter's `static inline`) so small
helpers like `apply` inline into hot loop bodies as they do on the C side.

## Ownership and memory

Value semantics and copy rules are the C emitter's deep value model (above):
every owning copy clones recursively, strings/bytes and closure environments
are immutable/shared after construction, and `inout`/place writes address the
original storage. Region reclamation is layered under that model and never
changes observable behavior.

The allocator keeps the single-thread fast path: all storage bumps through
zero-page blocks (`mmap` + `MADV_HUGEPAGE` on Linux, `malloc` elsewhere) with
a 32-byte header; blocks are recycled through a per-thread pool. Large
owner buffers (arrays and map key/value storage >= 1 MiB) allocated outside
scratch/escape regions carry a hidden header (`TyBufHdr`, 32 bytes with
16-byte aligned data) and are
malloc-backed, so geometric growth `realloc`s in place and releases the dead
generation instead of abandoning every doubling in bump blocks; small buffers
and scratch-region buffers stay pure bump, and interior/slice views (missing
magic) always take the fresh-copy path. When a bump/escape/cell buffer is the
most recent allocation of the current arena, `ty_buf_grow` extends it in place
by advancing the arena cursor (`ty_buf_extend_raw`) instead of copying and
abandoning the old generation; escape-block header buffers update the header
size on extension. Root-context (no active region/escape/cell arena) small
`ty_buf_alloc` buffers also use malloc-backed `TyBufHdr` headers, so
`ty_buf_grow` reallocs map key/value buffers and root arrays and frees the old
generation; root map side-index tables use calloc/free on rehash. Region-context
map key/value buffers, side-index tables and SoA field buffers use the same
malloc-header path through `ty_buf_alloc_region_h` and are attached to the
owning region frame (`TyReg.own`, `TyOwnRec`): growth reallocs and replaces the
dead generation, explicit destroy detaches the record, and region reset/pop
frees the final header. New `llvm-mem` regmap (3 calls building 1M-entry int
maps) holds 55.6 MiB vs 110.4 MiB before (C 51.9 MiB, limit C+32 MiB); regsoa
(3 calls building 8-field 500k-entry SoA) holds 41.7 MiB vs 94.0 MiB before
(C 66.0 MiB, limit C+16 MiB).
String map keys are owned by the map: `ty_ll_map_slot_s` clones/refs the key
on insert, `ty_ll_map_del_s` releases it on delete, the generated map destroy
helper releases every stored key, and `map_<n>_keys()` refs string keys put
into the returned array so key arrays never free a live map key. This keeps
string-keyed compiler tables (`cs.used`, type maps) intact under LLVM runtime
ownership; `own_map_string_key_ownership` and the LLVM-built compiler-storage
probe vs C reference lock it.
`ty_ll_map_destroy` frees malloc-header key/value buffers (tracked in
`keys_heap`/`vals_heap`) and calloc side indexes; emitted for a `SET` that
overwrites a function-local map slot when not in loop scratch (`slot in
reg_locals` skipped), not promoted/escape mode, and the RHS does not mention
the slot. Function-local map slots are zero-initialized in the prologue. A
`LET` that redeclares a map slot inside a loop (after the first iteration)
also destroys the prior iteration's storage when the slot is not in loop
scratch, not escape mode, and every use of the slot is through map
index/mapget/mapdel/`len` (no moves, calls, captures or returns). New
`llvm-mem` mapdestroy fixture (40 overwrites of a 60k-entry root map) holds
7.6 MiB vs ~83 MiB before and C 129 MiB (absolute 64 MiB bound); new
`maploop` fixture (40 loop-local 60k-entry maps) holds 7.4 MiB vs ~85 MiB
before (C 5.3 MiB, limit 70.8 MiB). `own_map_destroy` and
`own_map_loop_destroy` check one destroy call each plus `own` output parity.
Each map type also gets a generated `@map_<n>_destroy` helper that recursively
destroys map-valued entries before freeing the outer key/value buffers and
side index; `ty_ll_map_destroy` remains the leaf runtime helper. `LET`
destroy eligibility additionally accepts map-slot mentions in `SET` LHS/RHS,
constructor and `push` operands when they are clone paths (not last-use moves).
New `llvm-mem` nestedmap fixture (40 outer maps x 10 inner 8k-entry maps with
loop scratch disabled) holds 16.5 MiB vs ~216 MiB before (C 5.8 MiB, limit
71.4 MiB); `own_nested_map_destroy` checks the outer destroy call and the
recursive inner destroy call in IR plus parity. Slot destruction zeroes the
`%tycho_map` slot after calling the destroy helper. For non-scratch loops,
map locals declared directly in the loop body (nested loops excluded) are
also destroyed at the loop post and done blocks, releasing the final
iteration's map on normal exit, `continue` and `break`; early `return`
still leaves that iteration's map live (function-exit map cleanup remains
open). New `llvm-mem` loopexit fixture (`work(z: inout int)`
builds 10 loop-local 60k-entry maps and is called 40 times; inout disables
function scratch, so the final loop map would leak per call) holds 7.1 MiB
vs ~83.3 MiB before (C 5.2 MiB, limit 69.2 MiB); `own_map_loop_destroy`
now also checks the three slot-destroy calls (LET, post, done). At function
exit, top-level block map locals (LET directly in the function body block)
passing `_map_let_destroy_ok` are destroyed before scope/arena pop on both
final fall-through and early void/value returns; return expressions may read
the map through `len`/index/mapget but direct returns and constructors
containing the map are excluded (move/copy-out paths), and nested-block or
loop-declared locals are excluded here (loop cleanup/regions handle those).
New `llvm-mem` fnexit fixture (`work(z: inout int)` fills a top-level
60k-entry map in a loop and returns `len(m)`; inout disables function scratch
so each call would leak the root map) holds 7.0 MiB vs ~83.1 MiB before (C
5.3 MiB, limit 69.3 MiB); `own_fn_map_exit` checks two early-return destroy
calls and that a returned map local is not destroyed. Recursive map value
destruction goes beyond direct map values: `_destroy_needed`/`_destroy_val`
walk struct and tuple values and recursively destroy map fields through
`extractvalue` before the outer buffers are freed (strings/arrays/Option/
Option/Result/enum payloads were initially untouched). Non-inline enum
cells (`Option`/`Result`/named enums with map-containing payloads) are now
tag-checked and each map-containing payload recursively destroyed after load
from the variant field pointer, with a null-cell guard. New `llvm-mem` structmap fixture
(40 outer maps holding `Box(m: [int:int], tag)` values with 10 inner
8k-entry maps each) holds 6.9 MiB vs ~104 MiB before (C 5.7 MiB, limit
70.7 MiB); `own_struct_map_destroy` checks the struct-field extract and
nested destroy call in IR plus parity. New `llvm-mem` enummap fixture (40
outer maps holding `Option([int:int])` values with 10 inner 8k-entry maps
each) holds 6.7 MiB vs ~103.7 MiB before (C 6.0 MiB, limit 69.6 MiB);
`own_enum_map_destroy` checks the tag compare and nested destroy call in IR
plus parity. Array map values (`arr` slices) with direct map elements are walked to
destroy those map entries, and every array map value then passes its data
pointer to the new runtime `ty_ll_buf_release`, which frees malloc-header
(`TY_BUF_MAGIC_M`) buffers, detaches any function-scope ownership record,
and leaves bump/escape/cell-arena buffers untouched. Array elements of
composite types (structs/tuples/enums with `_destroy_needed`) are also
walked and recursively destroyed before the buffer release. Composite
destruction is emitted as per-type helper functions (`@destroy_<n>`, chosen
by `_destroy_reg` and emitted in the module helper fixpoint) so recursive
element/enum types call back into their helper rather than inlining
infinitely; maps remain the separate `@map_<n>_destroy` helper boundary. New `llvm-mem` arraymap fixture (40
outer `map<int, [[int:int]]>` loops with 10 inner 8k-entry map elements)
holds 6.6 MiB vs ~104 MiB before (C 6.0 MiB, limit 69.6 MiB);
`own_array_map_destroy` checks array extraction, nested destroy and buffer
release in IR plus parity. New `llvm-mem` arrmapcomp fixture (40 outer
`map<int, [Box]>` loops with 10 inner 8k-entry maps inside `Box.m`) holds
6.7 MiB vs ~103.8 MiB before (C 5.7 MiB, limit 69.7 MiB);
`own_array_composite_map_destroy` checks the element struct load, nested map
destroy and buffer release in IR plus parity. New `llvm-mem` recarraymap
fixture (40 outer `map<int, Node{m, kids:[Node]}>` loops with parent/child
8k-entry maps) holds 9.4 MiB vs ~106.8 MiB before (C 9.7 MiB, limit 74.4
MiB); `own_recursive_array_map_destroy` checks the recursive
`@destroy_0` call and nested map destroy in IR plus parity. `len()` on a
map-valued mapget/map-index reads the raw map value via `_map_len_read`
instead of materializing a deep clone that would be discarded (and leaked);
new `llvm-mem` maplen fixture (40 outer loops x 10 inner 8k-entry maps read
via `len(m[j])` and `len(m.get(...))`) holds 6.9 MiB vs ~206 MiB before (C
5.9 MiB, limit 71.4 MiB); `own_map_len_read` checks the raw map length
reads and absence of clone calls in IR plus parity. Array locals get the
same lifecycle treatment: prologue zero-initializes `arr` slots, and
`_collect_loop_map_lets`/`_collect_fn_map_exits` now use
`_owned_let_eligible` to include eligible `arr` locals (`_arr_let_uses_ok`:
push/pop/reserve/len targets, index reads, clone-path SET/constructor/push
operands, no slice-view LET, no overwrite SET, no last-use moves or direct
calls). `_owned_destroy_slot` dispatches to `_arr_destroy_slot_addr`, which
loads `%tycho_arr`, runs `_destroy_val` (buffer release) and zeroes the
slot, at loop post/done and function exit/early returns. Array locals whose
element type has nested owned heap resources (`_destroy_needed`) are
excluded for now because array element reads return shallow descriptors;
only scalar/string/POD-element array buffers are released. Array cleanup
also requires the declaring LET RHS to be a fresh `ARRAY` or `CALL`
expression, excluding borrow-aliased `b := a` and slice views. New `llvm-mem` arrloop (loop-local 60k-int arrays) and arrfnexit
(`work(z: inout int)` 300k-int array called 40 times) fixtures hold 4.0 MiB
vs ~96.4 MiB and 5.9 MiB vs ~95.4 MiB before (C 2.5 / 4.6 MiB);
`own_array_exit_destroy` checks buffer release and slot zeroing in IR plus
parity. Maps now use copy-on-write sharing: `TyMapData` carries a refcount;
normal map clone helpers (`@clone_<n>`) retain the descriptor and return
the same `%tycho_map` value, escape clones (`@esc_<n>`) still deep-copy,
generated `@map_<n>_ensure` detaches shared maps through
`@map_<n>_detach` on the first mutation (slot/put/del helpers), destroy
helpers call `ty_ll_map_begin_destroy` to decrement shared refs or free
when unique, and struct/tuple/array/map value cloning/destruction retains
or releases nested maps accordingly. New `llvm-mem` cowmap fixture (40
`id(m)` snapshots of a 60k-entry map plus one mutation) holds 8.9 MiB vs
~83.8 MiB deep-copy snapshots before (absolute limit 64 MiB; C deep-copies
at ~64.5 MiB); `own_map_cow_snapshot` checks retain/ensure/detach in IR
plus parity. Further pointer alias facts: by-value `string`/`bytes`/`ptr`
parameters get `readonly` when `_param_ro_ok` proves the function only reads
through them (direct `len`/`str`/print builtins, string index reads and
BIN operands allowed; SET on the param, ADDR, CALL/EXTERN/CLOSURE/SPAWN/
PARFOR mentions and value copies rejected). `own_param_readonly` checks
`ptr readonly` on pure read functions and no `readonly` on a param passed
to another call, plus parity. Closure environments use new runtime
`ty_ll_alloc_env`: raw bump in scratch/regional contexts, untracked
malloc-header block in root contexts so cleanup can release it via
`ty_ll_buf_release`. Closure locals eligible via `_clos_let_uses_ok` /
`_clos_let_destroy_ok` (LET RHS `CLOSURE` with scalar/string/bytes/ptr
captures, used only as `CALLVAL` callee, no copies/escapes) are zeroed and
released by `_clos_destroy_slot_addr` at loop post/done and function
exit/early returns. New `llvm-mem` closenv fixture (3M loop iterations
creating a 4-capture closure with loop scratch disabled by inout bump)
holds 4.0 MiB vs ~94.1 MiB before (C 1.9 MiB, limit 66.0 MiB);
`own_closure_env` checks env allocation and release calls in IR plus
parity. `_clos_let_uses_ok` also accepts a closure local copied via LET to
another slot when the copy's uses are likewise only `CALLVAL` callee
(recursive slot check); only the creator CLOSURE slot owns and releases
the env, covering `g := f` copies without double free. New `llvm-mem`
closcopy fixture (600k loops with a 16-capture complex lambda and `g := f`
copies) holds 3.7 MiB vs ~104.7 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_closure_copy_env` checks release calls in IR plus parity. Closure
environments are refcounted (`TyBufHdr.pad` for root M-header env blocks):
`ty_ll_env_retain`/`dec`/`free`/`release`; `_clone_val` on `fun` retains
the env and `_borrow_safe` returns false for `fun` so LET copies retain;
local cleanup calls `env_dec` and only on last ref destroys captures and
frees; `_destroy_val` on `fun` calls `ty_ll_env_release` so containers
(maps/arrays/structs/tuples) holding closure values release envs on
destroy; `_destroy_needed` treats `fun` as needing destruction. New
`llvm-mem` envmap fixture (20k loops x 100 closures stored in a map and
map destroyed each loop) holds 5.8 MiB vs ~131.0 MiB before (C 1.9 MiB,
limit 65.9 MiB); `own_closure_map_env` checks env release in IR plus parity. `_owned_let_eligible`
also treats a `fun` LET whose RHS is a `CALL` (returned closure) or any
`LOCAL` copy as owning an env reference (LET fun copies retain via
`_clone_val`), so returned/copied closures are released by the caller's
loop/function cleanup without needing the lambda finder. New `llvm-mem`
closret fixture (`f := mk(i)` factory returning a complex 16-capture
lambda called twice, 600k iterations) holds 4.1 MiB vs ~104.4 MiB before
(C 2.0 MiB, limit 66.1 MiB); `own_closure_return_env` checks finalizer and
release calls in IR plus parity. Array locals whose element type is `fun`
are also cleanup-eligible: `_owned_let_eligible` allows arr LETs with fun
elements (closure values retain refcounted envs; array destroy loops
elements via `_destroy_val` releasing envs/finalizers, then releases the
data buffer). New `llvm-mem` arrenv fixture (20k loops x 100 closure
elements) holds 3.7 MiB vs ~189.1 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_array_closure_env` checks env/buffer release IR plus parity. Local
struct/tuple holders whose fields (recursively) are only `fun`/scalar/
string/ptr and contain at least one `fun`, with LET RHS `NEW`/`TUPLE`/`CALL`
and uses restricted to field/tuple reads (plus direct field calls), are
included in `_owned_let_eligible` (`_holder_ok`/`_holder_has_fun`/
`_holder_let_uses_ok`/`_holder_let_destroy_ok`); prologue zero-initializes
struct/tuple locals needing destruction and `_holder_destroy_slot_addr`
loads the aggregate, runs `_destroy_val` (releasing closure envs/finalizers
in fields), and zeroes the slot. New `llvm-mem` holder fixture (factory
returning `Holder(f: fn, tag)` with a complex 16-capture lambda called
twice, 600k iterations) holds 3.7 MiB vs ~104.8 MiB before (C 2.2 MiB,
limit 66.2 MiB); `own_holder_closure_env` checks finalizer/release IR plus
parity. Local `Option`/`Result`/enum closure payloads are cleanup-eligible
when the LET RHS is `VARIANT`/`CALL` and every payload is
`fun`/scalar/string/ptr (at least one `fun`); `_holder_ok`/`_holder_has_fun`
walk enum payloads, `_holder_let_uses_ok` accepts tag/payload reads and
follows match-lowered local copies, fun LETs with RHS `PAYLOAD` are cleanup-
eligible (payload bindings retain via `_clone_val`), and prologue zeroes
shells needing destruction; `_destroy_val` runs the generated `destroy_<n>`
enum helper releasing payload envs/finalizers. New `llvm-mem` enumenv
fixture (Option(fn) factory, complex 16-capture lambda matched and called
twice, 600k iterations) holds ~3.7 MiB with closure-bearing enum cells
allocated by `ty_ll_alloc_env` and released by `ty_ll_buf_release` in
`destroy_<n>` (~21.8 MiB with bump cells, ~121.9 MiB before payload cleanup;
C 1.9 MiB, limit C+8 MiB); `own_option_closure_env` checks
finalizer/destroy/release IR plus parity. Function-exit cleanup (`_collect_fn_map_exits`) now
recurses through nested function-body blocks via `_collect_fn_map_exits_rec`
(including loop bodies, whose own post/done cleanup remains), so eligible
closure/holder/enum LETs declared inside `if`/match/nested/loop blocks are
destroyed at every return and function exit as well. New `llvm-mem` blkenv fixture (closure
factory called inside an `if` block in `work(n)`, called 600k times) holds
3.6 MiB vs ~104.4 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_block_closure_env` checks finalizer/release IR plus parity.
Arrays of closures now retain envs on copy: `arr` LETs accept `LOCAL` alias
copies, `_arr_let_uses_ok` follows copied-local uses (like closure LET
aliases), `_borrow_safe` is false for arrays with `fun` elements
(`_arr_fun_elt`), and the array clone helper/slice-copy element loop clones
`fun` elements via `_clone_val` so `ty_ll_env_retain` balances the later
array element destroy. New `llvm-mem` arrcopy fixture (loop with
`a := [] + push(mk(i))`, `b := a`, calling both arrays' closure elements,
600k iterations) holds 3.7 MiB vs ~223.5 MiB before (C 2.0 MiB, limit
66.0 MiB); `own_array_copy_closure_env` checks finalizer/retain/release/
buffer-release IR plus parity. Arrays whose element type is a closure
holder accepted by `_holder_ok`/`_holder_has_fun` (struct/tuple/enum
containing `fun`) are also cleanup-eligible in `_owned_let_eligible`;
`_arr_destroy_slot_addr` runs `_destroy_val` over elements (generated
`destroy_<n>` releases closure envs/finalizers) before `ty_ll_buf_release`.
New `llvm-mem` arrholder fixture (loop building `arr := [Holder] +
push(mk(i))` with a complex 16-capture lambda, reading `arr[0].f` twice,
600k iterations) holds 3.7 MiB vs ~205.0 MiB before (C 1.9 MiB, limit
65.9 MiB); `own_array_holder_closure_env` checks finalizer/destroy/release/
buffer-release IR plus parity. Indirect calls whose callee expression is
fresh (`_fresh_expr`: CALL/CLOSURE/MAPGET etc) own the evaluated closure
env ref; `_callval` emits `ty_ll_env_release` after the indirect call (for
void and value returns), so temporary closures like `mk(i)(1)` run the env
finalizer/free instead of leaking. New `llvm-mem` calltmp fixture (direct
`mk(i)(1)+mk(i)(2)` calls, complex 16-capture lambda, 600k iterations)
holds 3.7 MiB vs ~205.0 MiB before (C 2.0 MiB, limit 66.0 MiB);
`own_callval_temp_closure_env` checks finalizer/release IR plus parity.
Root-context map descriptors (`TyMapData`) are now malloc-header owned
(`TY_BUF_MAGIC_M`) by `ty_ll_map_new` when `ty_buf_root_ctx()` is true and
freed by `ty_ll_map_destroy` after its key/value buffers and side indexes;
scratch/region descriptors remain bump-owned and reclaimed with their
region. New `llvm-mem` mapdesc fixture (loop recreating `m := []int: int`
and writing `m[0]`, 600k iterations) holds 3.7 MiB vs ~93.8 MiB before (C
2.0 MiB, limit 66.0 MiB); `own_map_recreate_desc` checks map destroy IR
plus parity. Map index assignment (`INDEX` with map subject) whose value
type needs destruction and whose RHS is fresh (`_fresh_expr`) now loads the
existing slot value and destroys it via `_destroy_val` (`destroy_<n>`
releases closure-holder envs/finalizers) before storing the new value;
non-fresh RHS assignments keep the prior conservative path. New `llvm-mem`
mapover fixture (map outside loop overwritten 600k times with fresh
`mk(i)`) holds 4.0 MiB vs ~104.4 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_map_holder_overwrite` checks destroy/env-release IR plus parity.
Map index reads of `fun` values return the loaded function value without
the extra `_clone_val` env retain (`_expr_index` map branch); consuming
contexts (LET/return/sink) clone once and own that ref, while direct
indirect calls borrow the map's env while the map is alive, balancing
mapover old-slot destruction. New `llvm-mem` mapfun fixture (loop
overwriting `m[0] := mk(i)` and calling `m[0](1)+m[0](2)`, complex
16-capture lambda, 600k iterations) holds 3.7 MiB vs ~104.8 MiB before (C
1.9 MiB, limit 65.9 MiB); `own_map_fun_read_call` checks finalizer/release
IR plus parity. Fun LETs whose RHS is an `INDEX` expression are also
cleanup-eligible: the LET clones the loaded fun value once via `_clone_val`
(owning that env ref) and `_clos_let_uses_ok` permits direct callval uses,
so local bindings from indexed containers release their env at loop/function
cleanup. New `llvm-mem` indexfun fixture (loop overwriting `m[0] := mk(i)`,
binding `f := m[0]`, calling `f(1)+f(2)`, complex 16-capture lambda, 600k
iterations) holds 3.7 MiB vs ~104.1 MiB before (C 2.0 MiB, limit 66.0 MiB);
`own_fun_index_local` checks finalizer/retain/release IR plus parity.
Map overwrite destruction also covers a last-use `LOCAL` RHS whose LET
initializer is fresh (`_slot_fresh_let` scans the function body): such a
binding moves ownership into the map slot, and the old slot value is
destroyed via `_destroy_val` before the store (aliasing/borrowed RHS still
keeps the conservative path). New `llvm-mem` maprhs fixture (loop with
`h := mk(i); m[0] = h`, 600k iterations) holds 3.7 MiB vs ~104.5 MiB before
(C 1.9 MiB, limit 65.9 MiB); `own_map_holder_local_assign` checks destroy/
env-release IR plus parity. Struct/tuple holder field types may include
`arr`/`fix`/`bnd` whose element type is itself a holder: `_holder_ok` and
`_holder_has_fun` recurse through array element types, so local holders with
array-of-closure fields are cleanup-eligible; `_destroy_val` walks the
struct via `destroy_<n>`, destroys array elements (envs/finalizers) and
releases the buffer. New `llvm-mem` fieldarr fixture (factory returns
`Holder([complex 16-capture closure], n)` read via `h.a[0]`, 600k
iterations) holds 3.6 MiB vs ~104.8 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_struct_array_field_closure_env` checks finalizer/destroy/env-release/
buffer-release IR plus parity. Struct/tuple holder field types also include
`map` (`_holder_ok`/`_holder_has_fun` recurse through map key/value arg
types): local holders with map-of-closure fields are cleanup-eligible, and
`_destroy_val` destroys the map field (map destroy releases fun value envs/
finalizers and frees descriptor/buffers). New `llvm-mem` fieldmap fixture
(factory returns `Holder([0: complex 16-capture closure], n)` read via
`h.m[0]`, 600k iterations) holds 3.6 MiB vs ~369.5 MiB before (C 2.2 MiB,
limit 66.2 MiB); `own_struct_map_field_closure_env` checks finalizer/
destroy/map-destroy/env-release IR plus parity. Fun LETs whose RHS is a
struct/tuple field read (`FIELD`/`TUPIDX`) are also cleanup-eligible: the
LET clones once via `_clone_val` (owning that env ref) and direct callval
uses are allowed, so locals bound from holder fields release their env at
loop/function cleanup. New `llvm-mem` fieldfun fixture (loop with
`h := mk(i); f := h.f; f(1)+f(2)`, complex 16-capture lambda, 600k
iterations) holds 3.7 MiB vs ~102.1 MiB before (C 1.9 MiB, limit 65.9
MiB); `own_fun_field_local` checks finalizer/retain/release IR plus parity. Fun
LETs whose RHS is `MAPGET` are cleanup-eligible too: `MAPGET` is fresh
(`_fresh_expr`) and `_expr` already returns a cloned fun value owning its env
ref, so loop/function cleanup releases it. New `llvm-mem` mapgetfun fixture
(loop overwriting `m[0] := mk(i)`, `f := m.get(0, d)`, `f(1)+f(2)`, complex
16-capture lambda, 600k iterations) holds 3.7 MiB vs ~103.9 MiB before (C
1.9 MiB, limit 65.9 MiB); `own_fun_mapget_local` checks finalizer/retain/
release IR plus parity. Array element assignment (`INDEX` with `arr`
subject) whose value type needs destruction and whose RHS is fresh (or a
last-use fresh local) also destroys the previous element via `_destroy_val`
before the store, matching map overwrite. New `llvm-mem` arrover fixture
(loop overwriting `a[0] := mk(i)` on a seeded `[Holder]` array, 600k
iterations) holds 4.1 MiB vs ~104.3 MiB before (C 2.2 MiB, limit 66.2 MiB);
`own_array_holder_overwrite` checks destroy/env-release IR plus parity.
Local variable assignment (`LOCAL` lhs) with a fresh or last-use fresh-local
RHS whose value type needs destruction likewise destroys the previous local
value via `_destroy_val` before storing (self-mentioning RHS keeps the prior
path). New `llvm-mem` localset fixture (loop `f = mk(i)` 600k times) holds
3.7 MiB vs ~104.4 MiB before; C also leaks overwritten locals (86 MiB), so
the fixture uses an absolute 64 MiB limit; `own_local_closure_overwrite`
checks finalizer/release IR plus parity. `FIELD`/`TUPIDX` assignment
likewise destroys a needed previous field/fun value via `_destroy_val`
before storing when the RHS is fresh or a last-use fresh local. New
`llvm-mem` fieldset fixture (loop `h.f = mkf(i)` 600k times) holds 3.7 MiB
vs ~104.2 MiB before; C also leaks overwritten field closures (84 MiB), so
the fixture uses an absolute 64 MiB limit; `own_field_closure_overwrite`
checks finalizer/release IR plus parity. `fix`/`bnd` fixed/bounded array
locals use the `%tycho_arr` layout: `_destroy_needed`/`_destroy_val` treat
them like `arr`, `_owned_let_eligible` accepts `fix`/`bnd` LET arrays, and
`_owned_destroy_slot` dispatches them to `_arr_destroy_slot_addr`, so fixed
arrays of closures destroy element envs/finalizers then release the buffer.
New `llvm-mem` fixfun fixture (loop `a: [1]fn = [mk(i)]` read via `a[0]`,
complex 16-capture lambda, 600k iterations) holds 4.0 MiB vs ~104.2 MiB
before (C 1.9 MiB, limit 65.9 MiB); `own_fixed_array_closure_env` checks
finalizer/release/buffer-release IR plus parity. Function-exit collection
(`_collect_fn_map_exits_rec`) also recurses into non-scratch loop bodies
(skipping `_loop_scratch` loops, whose bump env is region-owned), so
eligible locals declared inside a non-scratch loop are destroyed when a
function returns from inside the loop; loop post/done cleanup and
function-exit cleanup are idempotent because slot destruction zeroes the
slot. New `llvm-mem` retloop
fixture (`work()` creates `f := mk(n+i)` in a loop and returns inside it,
called 600k times) holds 3.7 MiB vs ~103.8 MiB before (C 2.0 MiB, limit
66.0 MiB); `own_loop_local_return_cleanup` checks finalizer/release IR plus
parity. `_callval` also handles a `FIELD` callee over a fresh
struct/tuple-typed base expression (`_fresh_expr`: CALL/NEW/TUPLE/...):
it evaluates the base once, extracts the field fun, runs the indirect call,
then destroys the temporary base via `_destroy_val` after the call,
releasing holder closure envs. New `llvm-mem` tmpfield fixture (loop
`mk(i).f(1)+mk(i).f(2)`, complex 16-capture lambda, 600k iterations) holds
3.7 MiB vs ~205.1 MiB before (C 2.0 MiB, limit 66.0 MiB);
`own_temp_holder_field_call` checks destroy/env-release IR plus parity.
`_callval` likewise handles a fresh `INDEX` base of `arr`/`fix`/`bnd`
type: it evaluates the base array once, bounds-checks/loads the element
fun, invokes it, then destroys the temporary array via `_destroy_val`
(releasing element closure envs and the buffer) after the call. New
`llvm-mem` tmparr fixture (loop `[mk(i)][0](1)+[mk(i)][0](2)`, complex
16-capture lambda, 600k iterations) holds 3.7 MiB vs ~204.9 MiB before (C
2.0 MiB, limit 66.0 MiB); `own_temp_array_index_call` checks finalizer/
release/buffer-release IR plus parity. The generated `map_<n>_del` helper
loads and destroys the removed value via `_destroy_val` before deleting
the slot when the value type needs destruction, so `delete m[k]` releases
holder closure envs/finalizers. New `llvm-mem` mapdel fixture (loop
`m[0] := mk(i)`, use `m[0].f`, `delete m[0]`, 600k iterations) holds 3.7
MiB vs ~104.4 MiB before (C 1.9 MiB, limit 65.9 MiB);
`own_map_delete_holder_value` checks destroy/env-release IR plus parity.
Builtin `pop` transfers removed-element ownership: it is fresh in
`_fresh_expr`, and fun LETs with `BUILTIN pop` RHS are cleanup-eligible, so
`f := pop(a)` skips the clone and owns the removed closure env, releasing
it at loop/function cleanup. New `llvm-mem` popfun fixture (loop
`a := []; push(a, mk(i)); f := pop(a)`, 600k iterations) holds 3.7 MiB vs
~104.2 MiB before (C 1.9 MiB, limit 65.9 MiB); `own_pop_closure_local`
checks finalizer/release/buffer-release IR plus parity. Holder and
enum/opt/res LETs with BUILTIN pop RHS are also cleanup-eligible, so
`h := pop(a)` owns and destroys a removed closure-holder value. New
`llvm-mem` poph fixture (loop `a := [Holder]; push(a, mk(i)); h := pop(a)`,
600k iterations) holds 1.6 MiB vs ~104.2 MiB before (C 2.0 MiB, limit
66.0 MiB); `own_pop_holder_local` checks destroy/env-release IR plus parity.
`_callval` also handles a fresh `INDEX` base of map type: it evaluates the
base map once, fetches the value fun via `map_<n>_get`, invokes it, then
destroys the temporary map via `_destroy_val` (map destroy releases value
closure envs/finalizers and frees descriptor/buffers) after the call. New
`llvm-mem` tmpmap fixture (loop `[0: mk(i)][0](1)+[0: mk(i)][0](2)`,
complex 16-capture lambda, 600k iterations) holds 3.7 MiB vs ~732.7 MiB
before (C 1.9 MiB, limit 65.9 MiB); `own_temp_map_index_call` checks
finalizer/release/map-destroy IR plus parity. `_call` destroys a fresh
destroy-needed argument after the call when the parameter is non-sink
(borrowed), the return type is not destroy-needed, and the callee only
reads fields of the parameter (`_param_holder_read_ok`). New `llvm-mem`
tmpcall2 fixture (loop `use(mk(i))` with a complex 16-capture closure,
600k iterations) holds 3.7 MiB vs ~104.4 MiB before (C 2.0 MiB, limit
66.0 MiB); `own_temp_holder_arg` checks destroy/env-release IR plus parity.
`_param_holder_read_ok` also permits a direct `callval` on the `LOCAL`
parameter, so a borrowed `fn` parameter called inside the callee is accepted
for temporary fresh-argument destruction (e.g. `use2(mk(i))`). New
`llvm-mem` tmpcall3 fixture (loop `use2(mk(i))`, complex 16-capture lambda,
600k iterations) holds 3.7 MiB vs ~102.1 MiB before (C 2.0 MiB, limit 66.0
MiB); `own_temp_fun_arg` checks finalizer/release IR plus parity. When `_stmt
SET` clones a non-fresh RHS (`_needs_clone` or `fun`), the new value owns a
distinct reference, so previous local/field/container values are also
destroyed via `_destroy_val` before the store (`ov_clone`). New `llvm-mem`
localset2 fixture (loop `m[0] := mk(i); f = m[0]`, 600k iterations) holds
4.1 MiB vs ~104.1 MiB before; C also leaks overwritten locals (165 MiB), so
the fixture uses an absolute 64 MiB limit;
`own_set_cloned_closure_local` checks retain/release IR plus parity.
`_expr` MAPGET clones the result and, when the default expression is fresh
and v is `fun` or `_needs_clone`, destroys the default value after cloning
so the returned value owns its own ref. New `llvm-mem` mapgetdef fixture
(empty map loop `m.get(0, mk(i))(1)+(2)`, 600k iterations) holds 4.1 MiB
vs ~201.9 MiB before (C 1.9 MiB, limit 65.9 MiB); `own_map_get_default_closure`
checks finalizer/retain/release IR plus parity. `_needs_clone` now treats
`fun` fields in structs/tuples as clone-bearing so holder values (`Holder`
structs containing closure fields) use generated clone helpers that clone
the fun field via `_clone_val` and retain its env; `_expr MAPGET` therefore
clones a fresh holder default and destroys the default, and holder LETs from
MAPGET are cleanup-eligible. New `llvm-mem` holddef fixture (loop
`h := m.get(0, mk(i))`, 16-capture holder closure, 600k iterations) holds
**3.7 MiB** vs **~107.2 MiB** before (C 2.0 MiB, limit 66.0 MiB);
`own_map_get_default_holder` checks clone/destroy/finalizer/release IR plus
parity. `_fun_env_ty`/`_arr_fun_elt` and `_borrow_safe` treat arrays of
closure holders like arrays of closures so copies deep-clone/retain envs and
eligible array locals are destroyed; new `llvm-mem` holdarrcopy fixture
(loop `arr: [Holder] = []; push(arr, mk(i)); cp := arr`, 600k iterations)
holds **3.8 MiB** vs **~255.8 MiB** before (C 1.9 MiB, limit 66.0 MiB);
`own_array_copy_holder_closure_env` checks destroy/retain/release IR plus
parity. Map index reads of closure-holder values return the loaded holder
without a clone (like fun values), so field calls borrow the map's env while
the map is alive; holder LETs from INDEX/FIELD/TUPIDX/LOCAL are cleanup-eligible
since `_borrow_safe` rejects holder copies, and the map index binding clones
once. New `own_map_holder_index_local` checks clone/destroy/retain/release IR
plus parity. Holder LETs from enum `PAYLOAD` are also cleanup-eligible so
match-lowered payload bindings own and release clone env refs; new `llvm-mem`
enumhold fixture (loop enum `Box.H(Holder)` match binding, 16-capture holder
closure, 600k iterations) holds **~3.7 MiB** vs **~30.1 MiB** with bump enum
cells and **~132.7 MiB** before payload cleanup (C 1.9 MiB, limit C+8 MiB);
`own_enum_payload_holder_local` checks clone/destroy/finalizer/release plus
`ty_ll_buf_release` IR and parity. Closure-local cleanup now accepts direct
call arguments to a non-sink fun parameter whose callee body only calls the
param (`_param_holder_read_ok`), so `f := mk(i); use(f)` releases the local
env ref after the call, and accepts inner `CLOSURE` captures (the capture
env clones/retains values, so outer local and inner finalizer refs balance).
New `llvm-mem` passfun fixture holds **3.7 MiB** vs **~103.8 MiB** before
and capfun fixture holds **3.7 MiB** vs **~103.5 MiB** before (C 1.9 MiB,
limit C+64 MiB); `own_closure_passed_to_readonly_param` and
`own_closure_captured_by_closure` check finalizer/retain/release IR plus
parity. Closure locals stored into a map (`m[0] = f`), pushed into an array,
or placed in constructor/array-literal operands while still used later are
also cleanup-eligible: those non-last-use stores clone/retain the closure
env, so the outer local can release its own ref. New `llvm-mem` mapfunset
fixture holds **3.7 MiB** vs **~104.4 MiB** before and arrlitfun fixture
holds **3.7 MiB** vs **~104.1 MiB** before (C 2.0/1.9 MiB, limit C+64 MiB);
`own_closure_stored_in_container` checks finalizer/retain/release IR plus
parity. A closure local assigned through `SET` is cleanup-eligible when each
assignment to the slot stores a fresh or non-last-use cloned/retained
closure (so per-assignment old-slot destruction and final slot cleanup own
distinct refs); last-use local copies stay non-eligible. New `llvm-mem`
setfunloop fixture (loop `f := mk(0); f = mk(i)`, 600k iterations) holds
**3.7 MiB** vs **~104.1 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_closure_local_assign_cleanup` checks finalizer/release IR plus parity.
Fun/holder-element array locals whose LET RHS is `MAPGET`/`FIELD`/`TUPIDX`/
`INDEX` are also cleanup-eligible when `_arr_fun_elt` holds (so copies clone
and retain element envs; enum/Option element arrays stay on the prior path); new `llvm-mem` maparrfun fixture (loop
`a := m.get(0, [mk(i)])`, 600k iterations) holds **3.7 MiB** vs **~104.0 MiB**
before (C 2.2 MiB, limit C+64 MiB); `own_closure_array_from_container` checks
finalizer/retain/release IR plus parity for `Box.xs` field and map.get array
sources. Fun-element array locals assigned via `SET` are cleanup-eligible when
the slot type satisfies `_arr_fun_elt` and each assignment stores a fresh or
non-last-use cloned copy (old array destroyed per assignment and final array
released at scope exit); last-use copies stay non-eligible. New `llvm-mem`
setarrloop fixture (loop `arr := [mk(0)]; arr = [mk(i)]`, 600k iterations)
holds **3.7 MiB** vs **~104.4 MiB** before (C 1.9 MiB, limit C+64 MiB);
`own_closure_array_assign_cleanup` checks finalizer/release/buffer-release
IR plus parity. Closure-holder (struct/tuple) locals assigned via `SET` are
also cleanup-eligible when the slot type satisfies
`_holder_ok`/`_holder_has_fun` and each assignment stores a fresh or
non-last-use cloned holder; field updates like `h.f = ...` keep the prior
recursion. New `llvm-mem` setholder fixture (loop `h := mk(0); h = mk(i)`,
600k iterations) holds **3.7 MiB** vs **~103.7 MiB** before (C 1.9 MiB,
limit C+64 MiB); `own_holder_local_assign_cleanup` checks finalizer/destroy/
release IR plus parity. Sink parameters (by-value, non-by_ref) own their
argument (moved when possible or cloned at entry), so function-exit/return
cleanup now destroys sink params of owning types alongside eligible locals.
New `llvm-mem` sinkfun fixture (loop `consume(mk(i))` with a sink `fn`
parameter, complex 16-capture lambda, 600k iterations) holds **3.7 MiB** vs
**~103.6 MiB** before (C 1.9 MiB, limit C+64 MiB);
`own_sink_fun_param_cleanup` checks finalizer/release IR plus parity.
Closure-holder locals passed by value to a non-by_ref, non-sink callee
parameter are cleanup-eligible when the callee only reads fields/calls the
param (`_param_holder_read_ok`), so `h := mk(i); use(h)` releases the
caller's env ref after the use. New `llvm-mem` passholder fixture (loop
`h := mk(i); use(h)`, complex 16-capture holder closure, 600k iterations)
holds **4.1 MiB** vs **~104.3 MiB** before (C 2.2 MiB, limit C+64 MiB);
`own_holder_passed_to_readonly_param` checks finalizer/release IR plus
parity. Closure-holder locals captured by an inner closure are also
cleanup-eligible: `_holder_let_uses_ok` splits `CLOSURE` from
`EXTERN`/`SPAWN`/`PARFOR` and allows a direct `LOCAL` capture child (the inner
closure clones/retains captures via `_clone_val`, so the outer local and inner
env refs balance), matching the closure-local rule. New `llvm-mem` capholder
fixture (loop `h := mk(i); g := fn ... h.f(1)+h.f(2)`, complex 16-capture
holder, 600k iterations) holds **3.7 MiB** vs **~104.3 MiB** before (C 2.0 MiB,
limit C+64 MiB); `own_holder_captured_by_closure` checks finalizer/retain/
release/destroy IR plus parity. Non-last-use closure-holder locals stored into
containers while still used later are cleanup-eligible too:
`_holder_let_uses_ok` accepts a direct SET RHS, builtin `push` value and
`ARRAY`/`NEW`/`TUPLE`/`VARIANT`/`MAPLIT` constructor children when
`_sink_last_use_arg` is false (those stores clone/retain the holder); field
updates like `h.f = ...` and the direct `h = ...` safe branch keep their prior
behavior. New `llvm-mem` maphstore fixture (loop `h := mk(i); m[0] = h`,
complex 16-capture holder, 600k iterations) holds **3.7 MiB** vs **~104.3 MiB**
before (C 2.0 MiB, limit C+64 MiB); `own_holder_stored_in_container` checks
finalizer/retain/release/destroy/buffer-release/map-destroy IR plus parity.
Locals used as a `map.get` default argument keep their own ref (`_expr MAPGET`
clones the result and only destroys fresh defaults), so closure, holder, array
and map use scanners accept a direct `LOCAL` default; new `llvm-mem`
mapgetlocal fixture (loop `f := mk(i); m.get(0, f)(1)+(2)`, 600k iterations)
holds **3.7 MiB** vs **~104.4 MiB** before (C 1.9 MiB, limit C+64 MiB);
`own_map_get_local_default` covers closure/holder/array/map defaults with
finalizer/retain/release IR plus parity. Fun/holder-element arrays passed by
value to a non-by_ref, non-sink array parameter are cleanup-eligible when the
callee only indexes, reads fields, and calls element values
(`_param_arr_read_ok`); new `llvm-mem` passarr fixture (loop
`arr := [mk(i)]; use(arr)`, 16-capture holder, 600k iterations) holds
**3.7 MiB** vs **~104.1 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_holder_array_passed_to_readonly_param` checks finalizer/release/destroy/
buffer-release IR plus parity. Maps passed by value to a non-by_ref, non-sink
map parameter are cleanup-eligible when `_param_map_read_ok` proves the callee
only indexes/reads keys/values/calls element values; new `llvm-mem` passmap
fixture (loop `m := [0: mk(i)]; use(m)`, 16-capture closure, 600k iterations)
holds **3.7 MiB** vs **~369.8 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_map_passed_to_readonly_param` checks finalizer/release/map-destroy IR plus
parity. Maps/arrays captured by a returned closure are cloned into the env, so
the enclosing local still owns its copy and is cleanup-eligible: `_map_ret_bad`
no longer treats a `CLOSURE` capture as an escaping move and `_map_let_uses_ok`
accepts direct `LOCAL` captures; new `llvm-mem` capmap/caparr fixtures (600k
calls to `outer(n)` returning `fn(x): x + m[0](1)` / `x + a[0](1)`, 16-capture
closure) hold **4.2 MiB** / **3.8 MiB** vs **~369.7 MiB** / **~141.0 MiB**
before (C 2.0 MiB, limit C+64 MiB); `own_map_captured_by_returned_closure` and
`own_array_captured_by_returned_closure` check clone/env/destroy/
buffer-release IR plus parity. Spawn argument/result ownership now balances:
`_spawn_expr` moves fresh argument expressions into the task arg buffer and
clones non-fresh locals, caller scanners accept direct `LOCAL` spawn args
(`_spawn_args_ok`), and the generated `ty_spawn_<n>` thunk destroys every
owned argument value after the callee returns except sink parameters moved
into the callee (`_sink_can_move`); `wait` adopts the task result value
instead of cloning it (`_fresh_expr` includes `wait`), and loop/function
cleanup admits closure/map/array/holder/enum locals bound from `wait`. New
`llvm-mem` spawnown/spawnret fixtures (200k closure+map spawn args, 500k
spawn-returned closure calls) hold **~4.2 MiB** / **~4.0 MiB** vs **~155.5
MiB** / **~84.5 MiB** before (C 2.0/2.2 MiB, limit C+64 MiB);
`own_spawn_arg_cleanup` and `own_spawn_result_cleanup` check the thunk
release, wait adoption and local cleanup IR plus parity. Channel element
ownership balances: send moves fresh expressions or clones local values into
the channel cell (cleanup scanners admit local closure/holder/map/array
`send` arguments via `_fresh_expr`/scanner branches), while `recv`, `select`
and `_chan_copy_out` deep-copy the channel-held value out before releasing the
cell (the sender may recycle its payload arena immediately; adopting
cell-arena pointers let a later send overwrite a held receiver value); Option
values bound from `recv` are fresh and cleanup-eligible, so match/Option
destruction releases receiver-owned closure/holder payloads. New `llvm-own`
`own_chan_cell_reuse` holds a received string/array/fixed-array value while
reusing the same channel cell and checks parity. New `llvm-mem`
chanclo fixture (200k iterations of fresh closure, local closure and local
holder send/recv) holds **~4.1 MiB** vs **>84 MiB** before (C 2.0 MiB, limit
C+64 MiB); `own_chan_closure_send_recv` checks send/recv/finalizer/destroy/
retain/release IR plus parity and `chan_own` covers the differential.
Select-bound channel values are cleanup-eligible too: the scanners skip the
`SELECT` declaration slot and check arm bodies, `_select_slot_destroy_ok`
dispatches by bound type, and `_collect_select_slots` adds eligible select
slots to loop and function-exit cleanup (idempotent zeroing makes loop/exit
cleanup safe across break/return). New `llvm-mem` selclo fixture (400k
iterations of closure and holder select recvs) holds **~4.0 MiB** vs **~76
MiB** closure select alone before (C 2.0 MiB, limit C+64 MiB);
`own_select_closure_cleanup` checks try_recv/finalizer/destroy/release IR plus
parity and `select_own` covers the differential including break cleanup.
Channel handle cleanup drains any unconsumed cells with `try_recv` and calls
`_destroy_val` on payloads whose element type needs destruction before
`ty_ll_chan_free`, so abandoned/closed-sender channels do not leak closure or
holder elements. New `llvm-mem` chanaband fixture (200k abandoned closure and
holder channels) holds **~4.1 MiB** vs **~76 MiB** combined before (C 2.0 MiB,
limit C+64 MiB); `own_chan_abandon_cleanup` checks try_recv/free/release/
destroy IR plus parity and `chan_abandon` covers the differential. Nested map indexing now drops intermediate fresh map clones:
`_fresh_expr` treats map-typed `INDEX` results as fresh, `_expr_index`
destroys a fresh base map after cloning the lookup result (cloning closure
results before destroying the base, and `_callval`'s fresh-base lookup path
destroys the intermediate map after the call). New `llvm-mem` mapmap fixture
(200k nested closure map reads) holds **~3.6 MiB** vs **~125 MiB** before
(C 2.0 MiB, limit C+64 MiB); `own_nested_map_index_cleanup` checks
map get/destroy/release IR plus parity and `mapmap_own` covers the
differential. Map-typed `INDEX` results of any non-`fun`/non-closure-holder
type (arrays, maps, scalars) are fresh clones too, so the callval fresh-base
array path destroys an intermediate map-of-array copy after calling its
element closure. New `llvm-mem` maparr fixture (400k map-of-array closure
calls) holds **~4.0 MiB** vs **~96 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_map_array_index_cleanup` checks map get/clone/buffer-release/env-release
IR plus parity and `maparr_own` covers the differential. A map-typed INDEX
result from a fresh base is fresh even for `fun`/closure-holder values, since
`_expr_index` clones the closure payload before destroying the base map and
the binding moves that owned result instead of cloning twice. New `llvm-mem`
mapbind fixture (400k nested map closure bindings) holds **3.7 MiB** vs **~76
MiB** before (C 2.0 MiB, limit C+64 MiB); `own_map_index_fresh_fun_binding`
checks map get/destroy/release IR plus parity and `mapbind_own` covers the
differential. Array-index results from fresh base arrays are fresh too
(`_fresh_expr`), and `_expr_index` clones heap-bearing elements before
destroying the fresh base array; new `llvm-mem` arrbind fixture (200k closure
and map bindings from fresh array literals) holds **~4.0 MiB** vs **~175 MiB**
combined before (C 2.0 MiB, limit C+64 MiB); `own_fresh_array_index_cleanup`
checks buffer/env release and map destroy IR plus parity and `arrbind_own`
covers the differential. A struct `FIELD` read from a fresh base is fresh too:
`_expr0 FIELD` clones the selected field and destroys the temporary struct
(covering its map/array/closure fields and other fields), so chained field
accesses and bindings do not leak the temporary aggregate. New `llvm-mem`
freshfield fixture (200k fresh `Box` map/array field bindings and chained
field calls) holds **~3.7 MiB** vs **~339 MiB** before (C 2.0 MiB, limit
C+64 MiB); `own_fresh_struct_field_cleanup` checks destroy/buffer/env
release/map destroy IR plus parity and `freshfield_own` covers the
differential. Tuple `TUPIDX` reads from fresh base tuples behave the same:
`_fresh_expr` marks them fresh and `_expr0 TUPIDX` clones the field before
destroying the temporary tuple. New `llvm-mem` freshtup fixture (200k fresh
tuple map/array field bindings and chained field calls) holds **~4.1 MiB** vs
**~339 MiB** before (C 1.9 MiB, limit C+64 MiB);
`own_fresh_tuple_field_cleanup` checks destroy/buffer/env release/map destroy
IR plus parity and `freshtup_own` covers the differential. Read-only
borrowed-parameter verification (`_param_holder_read_ok`) now recurses through
INDEX/MAPGET container reads, `len`/`keys`, and arbitrary CALLVAL callees, so
`_call` destroys fresh map/array/closure-holder temporaries passed to such
parameters. New `llvm-mem` temparg fixture (200k `usem(mkbox(i).m)`,
`usea(mkbox(i).a)`, `useb(mkbox(i))`) holds **~3.7 MiB** vs **~339 MiB**
before (C 30 MiB, limit C+64 MiB); `own_temp_fresh_arg_cleanup` checks
destroy/buffer/env release/map destroy IR plus parity and `temparg_own` covers
the differential. Non-view slices of fresh source arrays now destroy the
source array after building the copied result (`_slice`); new `llvm-mem`
freshslice fixture (200k closure slices of fresh array literals) holds
**~4.1 MiB** vs **~89 MiB** before (C 1.9 MiB, limit C+64 MiB);
`own_fresh_slice_source_cleanup` checks arr_slice/buffer/env release IR plus
parity and `freshslice_own` covers the differential. Slice arguments to
read-only borrowed parameters now materialize as owned copied slices when the
source is fresh (avoiding a view temporary and destroying the source), keep
view borrowing for non-fresh sources without temp-destroying the view, and
`_call` temp cleanup destroys any fresh `_destroy_needed` argument type
(map/array/closure-holder), not only closure holders. New `llvm-mem`
sliceview fixture (400k fresh closure-slice and scalar array/map args) holds
**~4.1 MiB** vs **>64 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_slice_view_arg_cleanup` checks arr_slice/no-view/buffer-release/env
release/map destroy IR plus parity and `sliceview_own` covers the differential.
Array locals bound from enum `PAYLOAD` extracts are now cleanup-eligible like
`ARRAY`/`CALL` (`_owned_let_eligible` admits `PAYLOAD`), so match-bound
Option/Result payload arrays release the payload clone's buffer and element
closures. New `llvm-mem` optarr fixture (400k `Some([mk(i)])` matches into an
array local) holds **~4.1 MiB** vs **~76 MiB** before (C 2.0 MiB, limit
C+64 MiB); `own_option_payload_array_cleanup` checks destroy/buffer/env
release/finalizer IR plus parity and `optarr_own` covers the differential.
Value `if`/`match` declaration locals (synthetic zero LETs, closure zero FNVAL
included) are now overwrite-destroyed and cleanup-eligible when assigned from a
moved last-use local; `_let_owned_value` treats cloned non-borrowed LETs such
as enum `PAYLOAD` bindings as owned values, so assigning them into a
destination destroys the old destination instead of leaking it. New `llvm-mem`
matchval fixture (300k loop iterations binding match-expression closure and
array locals from `Some(mk(...))` payloads) holds **~3.8 MiB** vs >64 MiB
before (C 2.0 MiB, limit C+64 MiB); `own_match_expr_value_cleanup` checks
destroy/buffer/env release/finalizer IR plus parity and `matchval_own` covers
the differential. Struct/tuple/enum holder locals containing maps or arrays
(no captured closure) are now cleanup-eligible: `_owned_let_eligible` requires
`_holder_ok` and `_destroy_needed` rather than `_holder_has_fun`, so ineligible
functions destroy holder map fields at scope exit; borrowed holders
(`_borrow_safe`) and holders moved out by a `return` constructor
(`_map_ret_bad` on `RETURN` for holder/closure scanners) stay un-cleaned so
shallow return moves never destroy the moved value, and function-exit cleanup
collection skips block scratch regions (`_block_scratch_ok`) whose bump storage
is reclaimed at block pop. New `llvm-mem` holdermap
fixture (30k inout-param calls each building a 100-entry map inside a Box,
tuple and enum) holds **~3.7 MiB** vs **~130 MiB** before (C 2.0 MiB, limit
C+64 MiB); `own_holder_nofun_map_cleanup` checks struct/tuple/enum destroy and
map-destroy IR plus parity and `own_holder_return_move` covers returned Box/
tuple Result payloads. SoA locals are destroy-needed (`_destroy_needed` includes
`soa`) and cleanup-eligible when `_arr_let_uses_ok` validates their uses
(borrowed RHS skipped), releasing every per-field buffer through
`ty_ll_buf_release` at scope exit (`_destroy_val`/`_destroy_body` soa paths).
New `llvm-mem` soapush fixture (5000 inout calls each pushing 1000 `P` entries
into a local SoA) holds **~4.1 MiB** vs **~84 MiB** before (C 1.9 MiB, limit
C+64 MiB); `own_soa_local_cleanup` checks zero-store and buffer-release IR plus
parity. Holder coverage treats SoA fields as release-safe leaves (`_holder_ok`)
and allows `push` into a holder-rooted SoA/container place to stay holder-local
when the pushed value does not mention the holder, so `Box{xs: soa [P]}` locals
are cleanup-eligible and release their SoA buffers at scope exit. New
`llvm-mem` soaholder fixture (5000 inout calls pushing 1000 `P` entries through
a `Box.xs` SoA) holds **~3.7 MiB** vs **~84 MiB** before (C 2.0 MiB, limit
C+64 MiB); `own_soa_holder_cleanup` checks destroy/buffer-release IR plus
parity. Arrays of non-closure holder elements (maps, arrays, SoA, structs,
tuples, enums) no longer need a captured closure for element cleanup
(`_owned_let_eligible` accepts any `_holder_ok` + destroy-needed element), so
array cleanup destroys every element map/buffer and releases the array buffer.
New `llvm-mem` arrmap fixture (20000 inout calls each building a 20-map array
literal) holds **~3.8 MiB** vs **~176 MiB** before (C 1.7 MiB, limit C+64 MiB);
`own_array_holder_map_cleanup` checks map-destroy/buffer-release/zero-store IR
plus parity.
Parallel-for channel workers now own each received channel element and destroy
the channel loop variable at iteration end (`lcln` block, plus idempotent
cleanup at loop exit for break paths), in both worker and sequential channel
parfor paths. New `llvm-mem` parchan fixture (a spawned producer sending 500k
closure messages consumed by `parallel for f in ch`) holds **~4.0 MiB** vs
**~90 MiB** before (C 2.0 MiB, limit C+64 MiB);
`own_parfor_channel_closure_cleanup` checks chan_recv/finalizer/release/chan
free IR plus parity and `parchan_own` covers the differential. Closure locals
captured read-only by a `parallel for` worker (called via `CALLVAL` or passed
to a read-only fun parameter whose callee is verified by
`_param_holder_read_ok`; header bounds must not mention the slot, and the body
may not assign it or otherwise pass it as a bare value) are cleanup-eligible
after the synchronous worker join (`_parfor_clos_uses_ok`/`_parfor_clos_body_ok`);
new `llvm-mem` parcap fixture (600k iterations, 16-capture closure called
directly and through `apply()` in parallel) holds **~4.0 MiB** vs **~105 MiB**
before (C 2.2 MiB, limit C+64 MiB); `own_closure_captured_by_parfor` and
`own_closure_passed_readonly_in_parfor` check finalizer/release/`ty_parfor_`
IR plus parity and `parfor_own` covers closure/map parallel-for captures.
Holder/tuple locals captured read-only by a `parallel for` worker are likewise
cleanup-eligible after the synchronous join (`_parfor_holder_uses_ok` keeps
header bounds/width free of the slot and reuses the holder read-only scanner
on the body); new `llvm-mem` parhold fixture (400k iterations, 16-capture
holder fields/calls read in parallel) holds **~4.0 MiB** vs **~72 MiB**
before (C 2.2 MiB, limit C+64 MiB); `own_holder_captured_by_parfor` checks
finalizer/release/`ty_parfor_` IR plus parity and `parfor_hold` covers
parallel-for holder captures. `keys(m)` results are fresh key arrays
(`_fresh_expr` includes `keys`) so a `for k in keys(m)` local is moved without
a second clone, and key-array locals are cleanup-eligible (`_owned_let_eligible`
admits `keys`); new `llvm-mem` keysloop fixture (200k iterations, 2-entry map
of 16-capture closures iterated with `keys(m)`) holds **~4.1 MiB** vs **~191
MiB** before (C 2.0 MiB, limit C+64 MiB); `own_map_keys_loop_cleanup` checks
`map_0_keys`/`map_0_get`/`map_0_destroy`/buffer-release IR plus parity and
`keys_own` covers the differential.
Closure-bearing pointer enum cells
(`_enum_cell_owned`) allocate via `ty_ll_alloc_env` in root contexts (bump in
scratch/cell arenas) and `_destroy_body` releases them via
`ty_ll_buf_release`, so Option/Result/enum payload closures no longer leak the
cell after payload destruction. Closure envs
carry a finalizer pointer (`ty_ll_env_set_finalizer`, stored in the env
header's `own` slot) naming a generated `@env_destroy_<lambda>(ptr)` helper
that destroys each captured field via `_destroy_val`; the last
`ty_ll_env_release` (local cleanup or container destroy) runs the finalizer
before freeing the env, so closures released through maps/arrays/structs
also destroy composite captures. New `llvm-mem` envmapcomp fixture (30
outer maps x 10 closures each capturing a 60k-int array) holds 7.1 MiB vs
~141.6 MiB before (C 9.5 MiB, limit 74.6 MiB); `own_closure_env_finalizer`
checks finalizer/helper/release IR plus parity. Closure cleanup now handles composite captures too: `_clos_find_lambda`
finds the unique `CLOSURE` LET for the slot, `_clos_destroy_slot_addr`
destroys each env capture field via `_destroy_val` before releasing the
env (array/map/struct captures released or ref-dropped; scalars/strings
no-op), and `_arr_let_uses_ok` allows a local captured directly by
`CLOSURE` since `_closure` clones captures (so the original local remains
owned and loop-cleanable). New `llvm-mem` closcomp fixture (100 loops
capturing a 60k-int array) holds 3.8 MiB vs ~95.2 MiB before (C 3.5 MiB,
limit 65.9 MiB); `own_closure_comp_capture` checks Env capture GEP and
release calls in IR plus parity. Pure runtime helpers (`str_len`, `str_eq`,
`str_cmp`, `hash_str_det`, `get_le`, `map_len`, `map_shared`, `map_find_i/s`,
`map_hfind`) now declare `nounwind readonly` so LLVM knows they neither
unwind nor write memory; `own_runtime_attrs` checks those declarations in
IR plus parity. New `llvm-mem` grow fixture (80 rounds of an inout-helper built
60k-int array) holds 41 MiB (57 MiB before root malloc); new `mapgrow` fixture
(26 root maps of 60k entries with loop scratch disabled) held 57 MiB vs
~161 MiB before root recycling; with loop-local map destruction it now
holds 7.4 MiB (C 5.3 MiB, limit 70.8 MiB). Root-context SoA field buffers
also use the malloc header path (`ty_buf_alloc_soa`/`ty_ll_buf_grow` realloc),
while region/escape/cell SoA buffers stay raw bump with in-place extension;
new `soagrow` fixture (25 root SoAs of 60k 4-field rows) holds 51 MiB vs
~123 MiB before (C 7.9 MiB, limit 73.4 MiB). The runtime constructor sets glibc
`M_ARENA_MAX` to 2 to stop per-thread malloc arenas from reserving gigabytes
of unused virtual address space alongside the bump blocks. Before the
first task spawn the allocator state and pool are plain globals, so the common
one-thread path has no TLS lookup; the first spawn flips a release flag and
every thread (including the spawner) uses its own `__thread` state and pool
thereafter, preserving lock-free concurrent allocation. Thread pools retain at
most the blocks they have used for the process lifetime. The block reservation
floor is 1 MiB (rounded to the 2 MiB hugepage alignment on Linux), so transient
worker blocks no longer reserve 10 MiB each.

### Loop scratch regions

`compiler/llvm/llvm.ty` runs a conservative TIR escape check on each `tir.LOOP`
(`_loop_safe_node`, `_loop_alloc_node`, `_loop_scratch`). An eligible loop
emits `@ty_ll_reg_push` before the loop, `@ty_ll_reg_reset` at the top of every
body iteration, and `@ty_ll_reg_pop` on the normal exit and on `break`. The
runtime records the marked block and bump offset at push, restores them on
reset, and returns every block allocated since the push to the thread pool;
repeated iterations of the same loop reuse that pool instead of growing RSS.
`continue` branches through the post block back to the condition and the next
body reset; `break` emits its pop before its exit branch. `return`, calls and
the other effects listed below are rejected, so no return path can bypass an
active region.

Parallel-for worker iterations (range and channel forms, plus the sequential
fallback) use a conservative body check: when the body allocates and has no
top-level `break`/`continue` or any `return` (nested-loop break/continue are
fine) and no `EXTERN`/`CALLVAL`/`SPAWN`/`PARFOR`/`SELECT`/`ADDR`, outer heap
writes or map inserts, the worker pushes one region before its loop, resets at
each iteration body and pops at loop exit, reclaiming per-iteration
temporaries instead of retaining them until the worker thread exits. Calls
are allowed unless the callee transitively sends directly outside a
parallel-for. A `send` inside such a worker must have an escape-supported
payload type (scalars, strings/bytes, arrays/fixed/bounded arrays,
structs/tuples/enums/Option/Result, maps, vectors; no pointers, SoA,
functions, channels or tasks): the send deep-copies the payload into a durable
per-thread escape arena (`ty_ll_esc_begin`/`end`, generated `@esc_<n>` helpers
and `ty_ll_str_clone`) before the iteration reset, so receiver-visible data
never points into reclaimed scratch storage. The escape mode is a nest depth
counter, so a promoted outer write whose expression calls another function
that itself promotes a write keeps the durable arena active for the outer
scope after the inner `ty_ll_esc_end`.

A loop is eligible only when its condition, body and post satisfy all of:

- no `SPAWN`, `PARFOR`, `SELECT` or `ADDR` node, and no channel/task
  builtins (`channel`, `send`, `recv`, `try_recv`, `close`, `wait`);
  `CLOSURE` bodies must pass `_region_lambda_ok` and `CALLVAL` must target a
  direct closure or a closure-only local slot (`_closure_val_ok`, the same
  scan used for closure fnreg); a synchronous `EXTERN` call is allowed (its
  converted return value
  is allocated in the caller's current region and C must not retain borrowed
  pointers past the call), and a Tycho `CALL` is allowed only when its callee
  (transitively) has the same restriction and no closure captures, so helpers
  can allocate inside the reset scope without leaking across iterations (only
  callees that may allocate trigger a reset region); a scalar/void `RETURN` is
  allowed and emits the active region pops before returning (heap returns stay
  rejected). Because the
  backend represents fixed and bounded arrays as `%tycho_arr` handles with
  bump-allocated storage (`_lty`/`_expr_array`), they count as heap-bearing
  even when their elements are scalars, and so do structs/tuples with a
  fixed/bounded-array field (`_owns_heap`); a function returning one is never
  treated as scratch-safe, and a loop write of one to an outer place disables
  the reset. Calls to a scratch-safe function returning a non-heap value with
  no `inout` parameters also push/pop a call-scope region around the call
  itself, reclaiming the callee's internal temporaries even inside loops that
  cannot use a loop region, but only when the callee body may actually
  allocate heap storage (`_fn_alloc_ok`; pure scalar/recursive helpers emit no
  region calls);
- every `SET`, `MAPDEL`, `push`, `pop` and `reserve` whose place is rooted in a
  local declared outside the loop targets a local whose type carries no heap
  storage, or a scalar field/element of an outer heap-bearing value (a scalar
  store allocates nothing and cannot leak scratch storage). Heap-typed outer
  stores, map inserts and outer `push`es are allowed when every stored type
  (including map key/value types and push element types, but never SoA) is
  escape-supported: codegen evaluates them in scratch, then promotes the value
  (and any key) with `ty_ll_esc_begin`/`end` plus `@esc_<n>`/`ty_ll_str_clone`
  into the durable per-thread escape arena, and runs array push/map slot
  allocation under the same escape scope, so nothing reachable from an outer
  place points into reclaimed scratch storage. Outer `push` targets are
  allowed under the same rule when the target is an array/fixed/bounded array
  reachable through map slots too: index/key expressions are evaluated in
  scratch first, then the map slot lookup/insertion and array push run under
  one escape scope, so map buffers, cloned string keys and grown array data
  escape while lookup temporaries stay reclaimable. Outer string
  accumulator
  appends evaluate each piece in scratch and escape only the
  `ty_ll_str_append` buffer growth. `pop`, `reserve`, `MAPDEL`, SoA pushes and
  writes through deletes or channels still disable the reset; local
  non-escaping closures and their calls are allowed under the closure-safe
  scan and their environments are reclaimed with the reset;
- the loop may actually allocate (string concatenation/slice, array/map/SoA
  construction, heap enum/Option/Result cells, closure environments, heap
  clones); scalar-only hot loops pay no reset call at all.

Nested loops are analyzed independently; outer-loop local slots are included
in the collected declaration set, and an inner loop that writes a heap-bearing
outer loop-local variable fails the inner check, so the value is not freed by
the inner reset and the outer region owns it until the outer iteration ends.
Loops failing any rule fall back to the original never-freed bump path, which
is always safe. A reset region only frees allocations made inside its loop;
the runtime's region stack is per-thread and ignores stale regions if a spawn
changes allocation mode inside one (leaking that loop at worst, never freeing
a live value).

### Function scopes

Eligible functions push a scope at entry (`@ty_ll_scope_begin`), pin the return
value (`@ty_ll_scope_pin`) and end the scope on every return
(`@ty_ll_scope_end`). A function is eligible when it is not `main`, has no
closure captures or `by_ref` (`inout`) parameters, has no `ADDR` of a
parameter, has no `SPAWN`/`PARFOR`/`SELECT`/`CLOSURE`/`CALLVAL` or channel/task
builtins directly or transitively through calls, its body (transitively) may
allocate heap storage (`_fn_alloc_ok`; pure scalar/recursive helpers emit no
scope calls), and its return type is recursively pin-supported
(strings/bytes, arrays/fixed/bounded arrays, tuples and structs built from
those; maps, SoA, pointers, closures, channels, tasks, Option/Result and
pointer-cell enums reject the scope).

While a scope is active outside scratch/escape regions, large (>= 1 MiB)
string/bytes allocations and `ty_buf_alloc` owner buffers (arrays, fixed and
bounded arrays, map key/value storage) are malloc-backed and registered in the
innermost scope. Pinning walks strings/bytes directly and array buffers by
`data` pointer (range-matched so an interior slice view pins its owner),
recursing through array elements and struct/tuple fields. At scope end pinned
records move to the parent scope and unpinned records free their malloc block;
a record escaping to the root (no enclosing scope) keeps its allocation alive
and clears the owner header back-pointer so later growth cannot touch the
freed record. Owner buffers grown with `ty_buf_grow` update the record's
`data`/`base`/`ownslot`/`bytes` after `realloc`, so the pinned range follows a
moved buffer. Allocations outside a scope, inside scratch/escape regions, or
from ineligible functions keep the original bump/recycled-buffer lifetime.

### Function scratch regions

A scope-eligible function whose return type owns no heap storage (`_owns_heap`
is false: scalar, void, scalar-only struct/tuple/newtype/inline scalar enum) is
also wrapped in a bump region: `@ty_ll_fnreg_push` on entry and
`@ty_ll_fnreg_pop` on every return (including implicit void/value fallthrough),
after any active loop regions and the function scope are ended. The region
reclaims every small bump allocation made during the call (including arrays
returned from helper calls such as a local `make(...)` whose result is
consumed before the scalar return) and returns the blocks to the per-thread
pool, while large malloc-backed scope records are still freed by the scope;
`main`, heap-returning, `by_ref` parameters whose type owns heap storage
(`_owns_heap`: scalars and scalar-only structs/tuples/`int`/`bool`/`float`/
`f32` by-ref params stay eligible because they cannot carry heap escapes), and
functions that use externs, channels/tasks, spawn/parallel/select or unsafe
closures keep the previous lifetime. New `llvm-mem` arrmap_push fixture (1000
calls to a scalar-inout `work(100)` pushing 100 maps into a local array) holds
**~6 MiB** vs **~755 MiB** before (C 2.5 MiB, limit C+64 MiB);
`own_fnreg_scalar_inout` checks `ty_ll_fnreg_push`/`pop` IR plus parity. New
`llvm-mem` soamaprow fixture (1000 calls to a heap-free `Sink` by-ref function
building a SoA of 100 map-bearing Rows) holds **~3.9 MiB** vs **~135 MiB**
before (C 2.2 MiB, limit C+64 MiB); `own_fnreg_heapfree_struct_inout` checks
fnreg push/pop IR plus parity. A separate closure-aware scan admits scalar-returning functions whose
only closures are local non-escaping lambdas: no `fun`-typed parameters or
captures are called, each `CALLVAL` targets a direct `CLOSURE` or a local slot
whose every assignment is a closure or another such local, called functions
are `_fn_tame` and contain no `EXTERN`, and every lambda body passes the same
scan (nested closures allowed). Such a function's closure environments,
captured clones and escaped loop blocks are all reclaimed by its fnreg; the
same closure-safe check lets loop and block scratch regions reclaim local
closure environments and their calls inside loops/blocks.
Escape blocks allocated by
promoted outer writes inside the function are chained from `ty_esc_blk`
(`next`) and the fnreg frame saves the escape block/cursor; `ty_ll_fnreg_pop`
returns escape blocks created since entry to the pool and restores the saved
cursor, so promoted outer maps/strings local to a scalar-returning function
are reclaimed even though loop resets must preserve them (escape blocks from
main or heap-returning/ineligible functions stay in the permanent arena). The
function region only resets to its entry mark, so caller allocations and
values passed by value/inout (made before entry) stay live; deep recursion
beyond `TY_MAX_REG` falls back to the overflow counter exactly like nested loop
regions. Void `return` paths now
pop any active loop regions before ending the scope/function region so returns
from inside a scratch loop keep the runtime region stack balanced.

### Heap-returning function regions

A scope-eligible function whose return type owns heap storage (`use_sstr` and
`_owns_heap(ret)`, i.e. strings/bytes, arrays/fixed/bounded arrays, tuples and
structs built from those) also gets `@ty_ll_fnreg_push` and
`@ty_ll_fnreg_pop_keep`. On each heap return the value is deep-copied into the
durable escape arena (`ty_ll_esc_begin` + `_esc_val` with the `@esc_<n>` /
`ty_ll_str_clone` helpers), then `_handle_cleanup`/loop pops, `ty_ll_scope_end`
frees the original unpinned malloc records, and `ty_ll_fnreg_pop_keep` resets
the bump region while leaving the escape blocks intact for an enclosing fnreg
to reclaim on its own return (or process lifetime at the root). This reclaims
small bump temporaries inside heap-returning functions; the scope-pin path is
kept as a runtime helper but heap-returning scopes now use copy-out (all
pin-supported heap returns take this path, scalar returns use normal fnreg).
Implicit zero-value fallthrough uses `pop_keep` without a copy. The extra copy
is proportional to the returned value; the old original is freed by scope/region
end. Tame functions returning any `_esc_supported` heap value rejected by
`_str_scope_ok` (maps, Option/Result, pointer-cell enums, recursive aggregates,
or functions with safe local closures or heap-free `by_ref` parameters) also
enter this path via `_fn_heapreg_ok`: they get `fnreg_push`/`pop_keep` copy-out
without a malloc scope.

### Owned runtime strings, escaped buffers and replacement reclamation

Root/escape string allocations in `ty_ll_str_alloc` stay bump-backed only in
scratch/cell contexts; escaping/root-owned copies use a 16-byte-aligned
malloc-header layout (`ty_ll_str_mh`, pad=1) and are reference-counted in the
header (`ty_ll_str_ref` / `ty_ll_str_clone_or_ref` / `ty_ll_str_release`);
literals (negative length header) and raw 8-mod-16 bump strings are shared
without refcounts and release as no-ops. `_clone_val` emits `ty_ll_str_ref`
in normal copies and `ty_ll_str_clone_or_ref` under escape promotion (retains
an owned M string, copies a raw one); aggregate/tuple/struct clone helpers
treat nested `string`/`bytes` fields as cloneable; `_destroy_val` emits
`ty_ll_str_release`, and `_rel_needed` drives recursive destruction of
holders/enums/arrays/maps containing strings. Under `ty_esc_on` (except
task-scrub worker threads, which keep raw tracked bump blocks freed at worker
exit), small owner buffers, side indexes, map descriptors and SoA buffers also
use the owned malloc-header path (`ty_buf_alloc_is_heap` returns true;
`ty_ll_map_destroy` releases keys/vals/side indexes/descriptor), so overwriting a map/field/array
value in `main` or an ineligible function frees the displaced value. The old
value is destroyed on promoted `SET` too (`ov_destroy`/`orig_v`), a promoted
`SET`/`push` of a fresh or last-use owned RHS destroys the temporary after
cloning it into the escaping copy, and a discarded `EXPR` `pop(...)` destroys
the removed element. Scalars/strings/arrays/structs/maps all follow the same
path; returned values copied out with `ty_ll_ret_begin/end` prefer the parent
region ret block when the outer now also uses the ret block for arrays/maps/
strings (`ty_ret_target_active` also bypasses the M-header path while the
parent target is active; `clone_or_ref` checks that parent target before the
M-header retain path), and `RETURN` destroys the original owned local/fresh
source after copy-out to avoid leaking its displaced buffers. String
accumulators also release a builder buffer on growth (copy-on-write when the
M-header refcount is shared) and emit `ty_ll_acc_release` on heap-returning or
void function exits when the slot still points at the builder state's buffer,
so promoted loop-local string builders do not leak M copies after return
copy-out. `_late_addr` does not pre-clone string map keys under promotion:
`ty_ll_map_slot_s` clones or retains the key only on actual insertion and
leaves lookup temporaries owned by their region/local.

Loop scratch eligibility (`_loop_safe_node`) now allows `ADDR` call arguments
to a tame callee's `by_ref` parameters; a mutating callee needs areg-eligibility
only when it has a by-ref parameter whose type owns heap storage (scalar inout
params cannot carry escapes), so main's step loops get a reset region even when
calling `step(&s)` helpers while per-iteration owned replacements stay bounded.
Nested scratches are independent: an inner loop that writes a heap-bearing
outer loop-local is removed from scratch (the outer region owns it until the
outer iteration ends). The allocation detector no longer treats place RHS
bindings (`LET` of local/payload/etc.) or `PAYLOAD` extraction as allocations,
so pure recursive checksum helpers get no function region/scope or per-call
region pushes; the six affected `llvm_own` IR checks now assert the region
reclaim path (`ty_ll_reg_push`/`reset`/`pop`) plus map/env destroy-definition
codegen instead of eager per-iteration release calls.

Measured Linux x86-64: `tests/map_overwrite_scale.ty` (C-built default compiler
vs LLVM user backend) under `ulimit -v 98304` was OOM at ~96 MiB before; now
LLVM peak RSS is ~4.2 MiB and output matches `tests/map_overwrite_scale.out`.
`tests/field_replace_scale.ty` N=20k/80k is 6.2/5.8 MiB (was 29.5/105 MiB),
`arrays_truncate_scale` is 4.2/3.9 MiB (was 11.6/34.8 MiB), and
`field_string_recycle` is 3.8/3.8 MiB (was 12.9/42.1 MiB). New `llvm-mem`
maprep_scale and repl_scale fixtures hold ~1.1 MiB vs >96 MiB OOM / 18.4 MiB
before (limit C+8 MiB). Rebinding a borrowed by-value parameter copies the RHS
before any nested write (old-value destruction is skipped for non-by-ref,
non-sink parameters and move-slot elision is disabled for them, so
`param_rebind_write` and `args = _reorder(...)` do not free caller-owned AST);
self-referential constructor rebinds (`x = B(..., [x])`) mark the moved old
value (`self_moved`) and skip destroying it after the store, preventing the
`ast.Expr` recursive-destroy cycle in the parser/emitter. New `llvm-own`
own_selfref_enum, own_borrowed_param_reassign and own_param_rebind_write lock
those regressions, and the compiler-storage fixture was synced to the 5-arg
`check_into` API for `tests/compiler_storage.sh`. `llvm-own` also builds
`tests/fixtures/compiler_program_storage.src` with both `--backend=llvm` and
`--backend=c`, runs both probes, and requires byte-identical high-level C
emission plus the immutable-Program marker.

### By-ref heap function regions and return copy-out

Functions rejected by the fnreg/heapreg gates because they take an
`inout` parameter whose type owns heap storage, or pass `&param` to such
helpers, can still get a plain function region (`@ty_ll_reg_push`/
`@ty_ll_reg_pop`) through `_fn_areg_ok`: the body may not use concurrency,
externs or closures; every call is tame; writes through a by-ref heap root
must be promotable (`_place_esc_ok` / `_push_esc_ok`) so codegen evaluates
them under `ty_ll_esc_begin/end` and clones the stored value into a durable
escape block; writes rooted in function locals stay in the region; heap
returns use the normal copy-out path (the redundant pre-clone before
`_esc_val` is skipped). Region-local map/SoA buffers use the region-owned
malloc-header path above. The compiler repro (`compiler/main.ty` compiled by
an LLVM-built compiler emitting `--emit-llvm` for the compress probe with the
65536 limit) dropped from **13.6 GiB** to **1.34 GiB** after this and the
return-copy-out fix below.

Heap-returning callee copy-out now calls `ty_ll_ret_begin/end` around the
`esc_val` copy: if the caller has an active region and the callee is not
already inside an outer escape promotion, `ty_bump` allocates the returned
value into a reusable block owned by the parent region (`TyReg.ret_blk`,
chained through the parent's `extra` list and freed on parent reset/pop)
instead of the permanent escape arena; otherwise it falls back to the
durable escape arena. This reclaims temporary returned recursive-aggregate
values in loops and areg functions. New `llvm-mem` areg_fn fixture (20k calls
to an `inout Box` worker cloning a 64-child recursive Tree and calling a
heap-returning `mk`) holds **5.9 MiB** vs **46.6 MiB** before (C 1.97 MiB,
limit C+16 MiB); new `llvm-own` own_areg_inout_heap checks reg_push/pop and
ret_begin/ret_end in IR plus parity.

### Block scratch regions

A nested `BLOCK` statement inside a function gets an additional bump region
(`@ty_ll_reg_push`/`@ty_ll_reg_pop`, skipped when already inside a loop scratch
region) when it actually allocates and its body is provably self-contained:
no `SPAWN`/`PARFOR`/`SELECT`/`EXTERN`/`ADDR`/`RETURN`/`BREAK`/`CONTINUE`/
`LOOP`, no channel/task builtins, `CLOSURE`/`CALLVAL` only under the same
closure-safe scan, calls only to `_fn_scratch_ok` user functions with no
`EXTERN`, `MAPDEL` only on block-local maps, and no
`SET`/`push`/`pop`/`reserve` whose root is an outer place that owns heap
storage (scalar outer places stay writable). Locals declared anywhere in the
block are considered block-local; nested blocks are analyzed with their own
local set, so a write to an outer block's heap local rejects only the inner
region. This reclaims temporary strings/arrays/structs created in branches and
match arms of heap-returning or otherwise non-fnreg functions. A standalone
expression statement with the same self-contained shape (for example a
`println(...make(...))` call) gets the same `ty_ll_reg_push`/`pop` around the
statement, so discarded temporary trees do not raise peak RSS in `main`.

### What still uses durable never-freed storage

Allocations outside eligible loops, function scopes and scalar-returning
function regions remain on the never-freed path: small strings/bytes and small
array/map buffers below 1 MiB in heap-returning or ineligible functions;
values in loops that fail the escape gate (escaping pushes/slices/maps/fields/
closures, returns, calls/externs, channels/tasks, spawn/parallel); closure
environments outside eligible cleanup, SoA buffers/map descriptors in escape or
root contexts without a scope, and strings in root contexts (region map/SoA
buffers and side-index tables now realloc and are freed with their region
frame; scratch/escape side-index tables stay bump while root tables use
calloc/free). Spawn tasks whose callee is tame
(no externs, channels, closures, spawns or parallel loops), takes scalar
arguments and returns a scalar or void cannot publish pointers into their
thread arena; they are launched via `ty_ll_task_start_reclaim` (`scrub=2`),
track every owned block (`TyBlk.owned`/`ty_own_t`), and hand the active list
to the task handle at trampoline exit, where `ty_ll_task_release` frees it
after `wait` read the scalar result (a nested task or channel send marks
`ty_task_keep_current` and preserves the old leaked lifetime). Other spawn
tasks keep their final active blocks in TLS until process exit (returned
heap data may point into them). Parallel-for workers track every owned block
and at trampoline exit free all of them (`ty_ll_worker_free_all`), with the
free-list pool flushed by `ty_ll_pool_flush` (matching the C runtime's
`tycho_pool_flush`). A worker that sends a non-cell payload
(`ty_ll_chan_send`), spawns a nested task, or sends a strict-unsupported
payload calls `ty_ll_task_keep_current` and keeps its blocks alive instead;
parallel-for workers always deep-copy channel payloads through the cell
arena (including string/bytes durable copies) and are launched via
`ty_ll_task_start_worker` (`scrub=1`). Channel messages with
escape-supported element types copy into the receiving cell's recycled payload
arena instead of a worker escape block, and the arena is freed with the
channel; receiver copies still live in the receiver's arena/scope. Small map
side-index tables (`idx`, string `sidx`, composite `hbucket`, up to 1 MiB) are
always zeroed bump allocations (`ty_map_idx_alloc`); tables over 1 MiB also use
the bump path when the map is mutated inside a region, escape arena or cell
arena (`ty_map_in_region`), and fall back to calloc/free only in root context.
Per-map `idx_bump`/`sidx_bump`/`hb_bump` flags record whether the current table
is bump-backed so rehash never frees a bump pointer; `ty_map_idx_free` frees
only calloc-backed tables. Region-allocated tables are reclaimed with their
loop/function/call/block region or channel cell arena and reused by the block
pool. Map lookups never allocate or rehash (`ty_ll_map_ifind`/`sfind` use the
index when `cap >= len * 2`, otherwise scan keys linearly), so side-index
allocations only happen on the insertion/slot path whose context already
matches the map's keys/values lifetime (a lookup-time rehash could allocate in
a loop/function scratch region that resets before the outer map dies). New
`own_map_lookup` fixture exercises an 8-entry outer map built in loops, then
looked up in a scratch loop with large overwrites (the pre-fix lookup rehash
crashed; now byte-identical to C). Fresh-argument and loop-free last-use
local sink moves, loop-local last-use push/SET moves and constructor move
elision landed (the checker rejects named sink variables inside loop callers).
Alias and field/tuple last-use moves also land: a `LET` whose RHS is a
last-use owned local/field (`b := a`, `v := t.0`) skips the clone and clears
the source slot/field, and FIELD/TUPIDX last-use sources in LET/SET/push/
constructors/sink-call arguments move after zeroing the source place once the
root holder is a fresh local whose only mentions are that field (or other
fields); the moved LET target counts as owned for later moves. New `llvm-own`
own_alias_field_lastuse_move checks no `@clone_`/`ty_ll_arr_clone` and zeroed
source stores plus parity; own_fun_field_local keeps its clone/retain path
when the holder is mutated. Remaining per-arena CoW and root map destructors on
scope/function exit or nested map elements remain open (overwrite destroy and
in-place/root/region growth recycling landed); copying
every value is observably identical to C's sound elisions.

Measured Linux x86-64 peak RSS (`/usr/bin/time -v`, after this slice):
`strings` 1.99 MiB (C) vs 4.13 MiB (LLVM), down from 308.9 MiB before the
loop region (previously ~302 MiB in the table below); `arrays_vectors`
9.62 vs 12.32 MiB; `map_string` 1.91 vs 3.82 MiB; the other workloads sit at
~1.9 MiB C vs ~3.8-4.1 MiB LLVM (the block reservation floor, now 1 MiB). The
Zorah crop5 LLVM engine parity lane passes the 8 GiB guard at 9.32 s and
6.09 GB peak RSS with the pinned hashes. On macOS
arm64 (`time -l`), `strings` measured 1.87 MiB C vs 1.76 MiB LLVM, and the
`tests/llvm_mem.sh` bound holds. `tests/llvm_own.sh`
and `tests/llvm_mem.sh` lock the differential behavior and the bounded-RSS
result (limit C + 64 MiB; the old path leaked ~300 MiB).

## Tests

`tests/llvm_backend.sh` (wired into `make test`) generates its fixtures in a
temp directory so the compiler corpora and pinned counts stay fixed. It builds
each supported program through both backends and compares stdout, stderr and
exit status byte-for-byte (113 differential cases: basics, control flow,
recursion, formats, logic, aggregates, scalar/enum/tuple/Option/Result/generic
enums/tuples, `main() -> Result(void, string)` success and error exit, stderr,
three closure/function-value suites (named references, indirect/void/string/
multi-arg calls, callbacks, value-if function selection, generic wrapper
instances, capture-by-value scalars/strings/arrays/fixed/bounded arrays/structs,
container/escaped/chained closures and captured function values), bounded
arrays, two vector suites, aggregate edges, aggregate `str()` over
structs/tuples/enums/Option/Result/recursion, array slicing, three array-slice
trap cases, two shim-linked `extern fn` FFI suites covering scalars, strings,
bool, small/mixed/large POD structs, `out=`, `err=neg` and `err=null`, plus an
ABI-breadth fixture (sized ints/f32, bytes params/returns, array params and
returns, string/sized/POD arrays, inout scalar/f32/array/bytes/ptr, sized-field
POD structs and arrays, pointer returns, direct `Option(string)` extern returns
without `err=null` and `err=` adapters) with a commit-trap case, a package-
prefixed enum `str()` case, and a `core:os` package fixture proving the LLVM
driver links corelib include roots/shims/weak-memfs fallback like the C path, plus deep value-semantics cases covering
`match` payload mutation on arrays for user enums/Option/Result, copy
independence for arrays/fixed/bounded arrays/nested arrays/structs/tuples and
closures over those captures, assignment versus `inout`, swaps, returns and
nested slices, plus trap cases including full bounded push, slice
bounds, vector lane bounds and the three vector `/`/`%` source-line trap cases
(`traps_vec_div`, `traps_vec_mod`, `traps_vec_div_overflow`) and the array
element-wise `traps_aw_div`; and four SoA suites (basic construction/push/
len/projection/scatter/gather/pop/equality/for-in, heap-field scatter/copy
semantics, nested struct fields/generic element/`inout`/closure-capture copies,
slices with omitted/full/empty bounds) plus five SoA trap cases (index
projection, gather, slice bounds, scatter set and empty pop), and six map
suites (`map_basic` string-key literals/get/set/delete/reinsert/in/len/keys/
equality/str/copy/inout; `map_int` int-key/float/string values, key 0, nested
maps, array-of-maps places, map of arrays, newtype keys; `map_closure_edges`
map params/returns, closure captures, array-of-map copy and map of closures;
`map_value_enum` enum payload map `str()` and equality; `map_soa_field` SoA
struct field map; `map_null_fn` map-miss null function trap; `map_int_hash`
200-key growth, collision-heavy/strided keys, update-in-place order, deletes,
repeated delete, delete+reinsert at tail, negative and extreme keys, copy
independence and owning-array values; `map_composite_keys` struct/enum/tuple/
array/fixed-array/vector keys, insertion order, deep key cloning, map
equality/copy and reserve), `hash_builtin` (deterministic hashes over ints,
strings, enums, structs, tuples, arrays, vectors, fixed arrays and float-zero
normalization), `packed_bytes` (packed struct/array/nested layouts,
little-endian bytes, sized-number arrays, `vector`/fixed-array fields, empty
inputs, `push([int]/[u8], bytes)` growth and bulk loops), two
`traps_from_bytes_len`/`traps_from_bytes_arr_len` byte-length trap cases and
`float_hooks` (locale-hostile float formatting and round-trip hooks), plus
`enum_payload_place` (inline-enum
`match` payload reads through a struct field, array element and tuple element;
payload bind mutation isolated from the original; non-exhaustive wildcard
arms) and `string_bytes_nul` (concat chains, aliasing reads, slices of
temporaries, embedded NUL, UTF-8 bytes, bytes round-trip, comparison edges),
`str_escapes` (decoded `\n`/`\t`/`\r`/`\\`/`\"`/`\u{...}` literals, raw
backtick literals, f-string braces, tagged-char masking), `array_ops`
(element-wise growable/fixed arrays over int/float/u8/i8/char, scalar
broadcast both directions, size/width wrapping, fresh-result independence),
`traps_aw_len` (the differing-length element-wise trap, stderr and exit
parity), `place_order` (place index captured before the RHS while the container
address and map slot are formed after, covering array grow and map rehash),
`builtins_ext` (`pow`/`floor`/`fabs`/`sqrt`, `substr`/`split`/`find`,
`reserve`, generic struct `str()` collision naming `Box__int_2`, `args`,
`getenv`, `clock`, untaken `die`/`exit`), `closure_capture_recursive`
(deep-cloned captures of recursive struct/enum/list values, mutation
independence for the original struct/tree/list/tuple/map, nested captures and
a captured map of recursive enums), `str_aggregate_ptr` (aggregate `str()` over
`ptr` struct fields, tuple elements, map values, enum payloads, arrays and
vectors plus recursive-enum maps), `vectors_divmod` (signed vector and
array element-wise `/` and `%` over valid lanes and scalar broadcast),
`generic_builtin_breadth` (generic array/map/struct functions, scalar
`mymin`/`mymax`/`myabs`, Option/Result matches, `pow`/`floor`/`fabs`/`sqrt`,
bytes comparison and string/chr/char_at builtins), `unroll_attrs`
(`unroll(7)`/`unroll(never)`/`unroll(2)`/`unroll(3)` loops with IR contract
checks for the distinct count/disable loop metadata), `vector_math`
(`math.min`/`max`/`clamp` over float/int/f32 vectors), `ufcs_inout`
(`core:buffer` methods whose free function takes an `inout` receiver),
`repeat_arrays` (large repeated scalar constant fixed arrays), `packed_fixed_arrays`
(arrays of packed structs with fixed-array fields), `param_lines` (multiline
parameter declaration line metadata), `fmath_collision`
(package `core:fmath` sin/cos with an unrelated `extern "m" fn sin` in scope),
and
`corelib_builtin_breadth` (a package importing `core:math` min/max/clamp/abs/
gcd/ipow/sign, `core:fmath` round/trunc/lerp/ceil_f32/sqrt_f32, `core:result`
helpers and `core:strings.trim`), plus twelve concurrency cases: `conc_chan` (bounded FIFO, close/drain/None,
string and array payload deep copies), `conc_stream` (spawned producer/consumer
over a cap-3 string channel and a cap-1 int channel), `conc_spawn` (spawn/wait
results and argument snapshots, anonymous wait, heap Box result copy, out-of-
order waits, implicit join at an if-block exit), `conc_select` (multi-arm
select, default/closed precedence, recv-only closed fallthrough, spawned
producer retry loop, payload bind), `conc_parfor` (range/array/string/array
capture/closure reductions, declared and computed widths, nested parallel),
`conc_parfor_live` (two workers on one range where one blocks in `recv` until
the other sends, plus a float `+` reduction — a hang under the old
single-worker schedule, now byte-identical to C), `conc_parfor_chan` (spawned
producer draining a channel form with two reductions), `conc_parfor_chan_multi`
(multi-worker channel drain with sum/product reductions), `conc_parfor_chan_out`
(workers forwarding into a shared output channel), `conc_parfor_chan_bad_width`
(dynamic `parallel(w) for x in ch` width trap), and six trap cases (`conc_chan_zero`,
`conc_chan_send_closed`, `conc_chan_close_twice`, `conc_double_wait`,
`conc_parfor_bad_width`, `conc_parfor_bad_width65`). It then checks
a shim-linked `ffi_callback` fixture (named callbacks over int/float/f32/bool/
ptr, multi-arg callback and repeated calls), a shim-linked `ffi_handle` fixture
(auto scope-exit free, explicit `close`, branch close, borrowed parameter,
`is_null`, destructor live-count), fail-closed diagnostics for a function-
variable callback, plus a `TYCHO_MAX_TASKS=1`
deferred-join
trapping case and concurrency IR contract checks (`ty_ll_chan_*`, `ty_ll_task_*`,
`@ty_spawn_` thunks, select pause and width check/NCPU calls),
`--emit-llvm`/`-o`, invalid `--backend`, `--emit-c`/`--emit-llvm` exclusion,
`--backend=llvm -g` plus C/LLVM/LLVM-`-g`/C-`-g` output parity, emitted IR
metadata (`!llvm.loop`, `!range`, `noalias nonnull` attributes, `!tbaa`,
debug line/file nodes, `DIBasicType`/`DIDerivedType`/`DICompositeType`
struct/tuple/array/newtype/enum DIEs, `DISubroutineType`, `DILocalVariable`,
`llvm.dbg.declare`, local declaration line metadata, and enum tag range
nodes), target-feature/target-cpu checks for `--native`/`--target` and bad
`--target` refusal, PGO generate/refusal/combined/cc-rejection checks, stable
`source_filename`/profile-key and full PGO generate/merge/use checks, function
`inline`/`cold` attribute metadata checks,
closure IR contracts (`%tycho_fn`, `%Env_` allocation, `@fnref_` adapters,
capture clone and null-call guard), the null-function runtime trap helper, and
new IR contracts (`%Soa_<si>` layout, `ty_ll_buf_copy`/`ty_ll_buf_grow`, `strH`
helpers, `ty_ll_arr_slice` calls, canonical `sret`/`byval` extern
declarations, the FFI ABI declarations and bytes/array runtime calls,
`%tycho_map` layout and map runtime/helper calls). It skips loudly if `clang`
is absent.

`tests/llvm_own.sh` (`make llvm-own`, wired into `make test`) is the focused
ownership/region differential lane: 22 fixtures covering non-escaping loop
string/slice/container temporaries with break/continue, escaping outer
string/array pushes, slice/array escapes, outer map/struct/closure assignment,
returns from loops, nested loops (both reset and outer-local escape), spawn
loops, escaping return containers, the large temp loop, borrowed read-only
parameters, worker scratch/channel-sent values, return-local move and fresh
expression moves, read-only loop/place/payload borrows, pure-call loop scratch
and early scalar return from scratch, plus two IR contracts (eligible loop emits `@ty_ll_reg_push/reset/pop`; an escaping push
loop emits none). `tests/llvm_mem.sh` (`make llvm-mem`) runs the large temp
loop under `/usr/bin/time -v` on Linux or `time -l` on macOS, requires output
parity and fails if LLVM peak RSS exceeds C's by more than 64 MiB.

## Corpus differential lane

`tests/llvm_corpus.sh` (also `make llvm-corpus`, standalone, ~93 s on the
reference host) is the bounded curated differential lane over real corpus
programs: it reads the manifest `tests/llvm_corpus.list` (111 of the 355 flat
`tests/*.ty` files), builds each selected program with the C backend and
`--backend=llvm` using the same clang flags (`--fast`, i.e. `-O1` without LTO
on both sides), runs both with a 10 s timeout and compares stdout, stderr and
exit status byte-for-byte. Per-program status is `pass`, `fallback` (LLVM
refuses with a subset diagnostic and C remains the reference; not a failure),
`skip` (unselected, named with its category: stdin fixture, C-runtime test
hooks, concurrency/time/io/env, fixture/scale/env, or curated subset) and
`fail` (any supported-program divergence, non-subset LLVM build failure or
timeout).

Selection excludes stdin fixtures (`io_builtins`), concurrency/spawn/channel/
select/parallel programs (covered by `tests/llvm_backend.sh`), `clock`/`now`/
env/file/list_dir programs, locale/float-roundtrip hook fixtures, and
scale/performance fixtures; coverage is a bounded curated slice, not the whole
corpus. Measured 2026-12-24: 111 pass, 0 fallback, 244 skip, 0 fail, wall 93 s.

`tests/llvm_corpus.sh --all` runs the entire 355-file flat sweep with bounded
per-program timeouts and classifies every file as `pass`, `refused` (LLVM
subset diagnostic; C stays the reference), `special-input` (has a
`tests/*.in` fixture), `hooks` (links the C-runtime `tycho_test_*` fixtures;
built, run and compared, shown separately), `skip` (C run timeout) or `fail`.
Measured 2026-12-24: 351 pass, 0 refused, 1 special-input (`io_builtins`),
3 hooks (all three locale/roundtrip fixtures agree byte-for-byte with C), 0
skip, 0 fail, wall 290 s. High-value gaps fixed across this and the previous
slice: Tycho string literals are decoded; high-value parity fixes included
generic struct `str()` instance names (`Box__int_2` collision suffix),
tagged-char masking to `0..255`, element-wise array arithmetic and scalar
broadcast, unsigned shifts clamped above `INT64_MAX`, place-index/RHS
evaluation order, the builtins `pow`/`sqrt`/`floor`/`fabs`/`substr`/`split`/
`find`/`die`/`exit`/`reserve`/`clock`/`now`/`read_file`/`write_file`/`getenv`/
`list_dir`/`args`/`input`/`read_all`, `to_bytes` for `[int]`, composite/enum/
vector map keys, packed-struct/array `to_bytes`/`from_bytes$`, `push(bytes)`,
the `hash` builtin, and the C-runtime locale/roundtrip hooks. The checked-in
`bootstrap/tycho_compiler.c` is regenerated from the updated compiler for
`bootstrap-check`, and `docs/architecture.md` tracks the compiler line count.

## Urani differential lane

`Urani/tests/llvm_diff.sh` is the first Urani-level differential lane. The
default manifest `Urani/tests/llvm_diff.list` covers 51 deterministic standalone
Urani Tycho fixtures (`tests/vm` VM conformance, `tests/vm_trap` trap stderr/
exit cases, `tests/vmgc` and the no-import `probehold/game` script); both
backends build with `--fast --cc clang`, run under a bounded process-group
timeout, and compare stdout, stderr and exit status byte-for-byte. Measured
2026-12-25 on Linux x86_64: **51 pass, 0 fallback, 0 skip, 0 fail**, 46 s.

`Urani/tests/llvm_diff.sh --packages` reads `Urani/tests/llvm_diff_packages.list` and
builds corelib/Urani package-importing fixtures (`conc_services`,
`level_props`, `verify_model`, `memfs_effects`, `sim_services`) with `--fast
--cc clang -Lbuild --link stdc++` in isolated cwd/HOME/TMPDIR per backend under
the default environment. Measured: **5 pass, 0 fallback, 0 skip, 0 fail**, 33 s
(twice byte-identical). `conc_services` exercises real core:conc cancellation
tokens, `all`/`try_all`/`race`/`with_timeout` over snapshot encode/decode and
now runs its cooperative waiters on real `parallel for` workers instead of
hanging. This required the LLVM driver to add the package set's corelib include
root, C shim sources, extern link libraries and pkg-config flags the same way
the C path does; the LLVM runtime supplies weak memfs fallbacks so corelib
shims link, and fails closed if `TYCHO_MEMFS=1` is enabled. Excluded package
fixtures and why: `byte_scan_bench` prints wall-clock timings;
`substitution_effects` uses memfs/net/clock substitution. The full Urani
engine/test/cook/Zorah differential remains open; `--all` discovery lists
non-curated standalone fixtures and their skip reasons.

## Performance benchmark

`tests/llvm_perf.sh` (`make bench-llvm`, standalone, ~30 s on the reference
x86-64 host) is an exploratory apples-to-apples benchmark over nine programs
that both backends support: integer/bit loop arithmetic, recursion, dynamic
array + fixed array + `vector[4]f32`, structs/tuples/enum `match`, int-keyed
maps, string-keyed maps, named/indirect calls and scalar closure captures, SoA
field updates/gathers, and string concatenation/slicing. It is not a full
language or Urani measurement: concurrency, FFI, composite map keys, packed
bytes, `hash`, maps outside the supported key subset and the rest of the LLVM
subset exclusions are absent. Each fixture prints a deterministic digest; both binaries must agree on
stdout, stderr and exit status byte-for-byte before any timing. The script then
warms each binary once and runs 8 ABBA-interleaved whole-process reps, reporting
medians and min/p95/max (nearest-rank p95; with 8 samples p95 is the maximum).

Both sides use the same clang toolchain, target and default optimized flags.
The driver's LLVM build originally passed only `-O2` while the C backend used
`-O3` plus LTO and `-fwrapv -ffp-contract=off`; `driver.build_llvm` now matches
the C path: `-O3 -fwrapv -ffp-contract=off -flto` (LTO probed with
`cc_has_flto_auto`, no `--native`/`--target`). Commands:

```text
./tychoc --cc clang FILE.ty -o OUT          # C backend, default arena runtime
./tychoc --backend=llvm --cc clang FILE.ty -o OUT  # LLVM IR + minimal runtime
```

The comparison is of the whole backend pipelines, not isolated codegen: the C
backend emits C and uses the arena/CoW runtime, while the prototype LLVM
backend emits IR directly and links the loop-region bump runtime
(`runtime/tycho_llvm_rt.c`; see Ownership and memory).

Measured 2026-12-24 on Linux x86_64, clang 23.1.6 (x86_64-redhat-linux-gnu).
The table is `LLVM_PERF_REPS=12 taskset -c 20 sh tests/llvm_perf.sh` (12 ABBA
reps on a fixed core after one warmup, process wall time in ms including
~1-2 ms startup; pinning removes shared-host migration/outlier noise). The
unpinned default 8-rep `sh tests/llvm_perf.sh` had the same minima/ordering
for every row; its medians swung by a few ms from p95 host-load outliers, so
a row showing a median above 1.0x there is host noise, not LLVM loss.

| workload | C median | LLVM median | LLVM/C | delta | C min | LLVM min |
|---|---:|---:|---:|---:|---:|---:|
| arith | 59.48 ms | 59.52 ms | 1.00x | +0.1% | 59.03 | 59.02 |
| recursion | 66.04 ms | 66.72 ms | 1.01x | +1.0% | 65.63 | 65.69 |
| arrays_vectors | 71.23 ms | 69.28 ms | 0.97x | -2.7% | 70.61 | 68.96 |
| enums_match | 47.60 ms | 45.31 ms | 0.95x | -4.8% | 47.22 | 44.84 |
| map_int | 52.74 ms | 43.83 ms | 0.83x | -16.9% | 52.20 | 42.92 |
| map_string | 113.78 ms | 55.78 ms | 0.49x | -51.0% | 111.23 | 55.48 |
| closures | 55.57 ms | 51.03 ms | 0.92x | -8.2% | 55.46 | 50.72 |
| soa | 52.00 ms | 52.01 ms | 1.00x | +0.0% | 51.92 | 51.91 |
| strings | 48.06 ms | 42.52 ms | 0.88x | -11.5% | 47.98 | 42.45 |

Measured 2026-12-24 on macOS arm64, Apple clang 21.0.0
(arm64-apple-darwin27.2.0, M4 Pro), `LLVM_PERF_REPS=12 sh tests/llvm_perf.sh`
(12 ABBA reps after one warmup, process wall time in ms; the host is quieter
than the x86-64 box, so the default run is clean):

| workload | C median | LLVM median | LLVM/C | delta | C min | LLVM min |
|---|---:|---:|---:|---:|---:|---:|
| arith | 102.44 ms | 102.23 ms | 1.00x | -0.2% | 102.24 | 102.06 |
| recursion | 68.46 ms | 63.74 ms | 0.93x | -6.9% | 66.62 | 62.84 |
| arrays_vectors | 68.32 ms | 68.05 ms | 1.00x | -0.4% | 67.73 | 67.76 |
| enums_match | 61.86 ms | 54.88 ms | 0.89x | -11.3% | 56.31 | 52.00 |
| map_int | 48.47 ms | 39.61 ms | 0.82x | -18.3% | 47.93 | 39.31 |
| map_string | 85.53 ms | 46.95 ms | 0.55x | -45.1% | 78.15 | 46.30 |
| closures | 59.22 ms | 55.35 ms | 0.93x | -6.5% | 57.16 | 54.79 |
| soa | 56.42 ms | 56.31 ms | 1.00x | -0.2% | 56.21 | 56.19 |
| strings | 39.81 ms | 33.32 ms | 0.84x | -16.3% | 39.02 | 31.62 |

Parity passed 9/9 on both platforms (stdout, stderr and exit status identical
before timing). Before this slice the x86-64 table was near parity but the
macOS arm64 run measured large losses — `arrays_vectors 2.79x`,
`enums_match 1.95x`, `map_string 2.00x`, `strings 1.45x`, `map_int 1.34x` —
and x86-64 had `recursion 1.03x`. Root causes found by inspecting emitted IR,
LTO-linked disassembly and both runtimes, and the general fixes applied:

1. **Darwin LTO inlining was blocked by a target-features mismatch.** The
   driver emitted only the explicit `clang -###` feature list, while clang's
   own C functions on arm64 carry the CPU-implied features too (`+bti`,
   `+ccidx`, `+dit`, `+v8a`, ...). Apple's LTO therefore considered the
   emitted function target-incompatible with `runtime/tycho_llvm_rt.c` and
   left `ty_ll_arr_oob`, `ty_ll_imod`, `ty_ll_f2i`, string builders and map
   helpers out of line; x86-64 happened to inline because its default feature
   sets were compatible. The driver now probes clang by lowering a trivial C
   function to IR under the same target flags and copies its complete
   `target-cpu`/`target-features` attributes, so emitted functions and runtime
   share one target on both platforms.
2. **String equality/maps.** `ty_ll_str_eq` and `ty_ll_str_cmp` now compare
   byte 0 and the length header first, inline the <=8-byte loop and call
   `memcmp` only for longer strings, matching the C runtime. String-keyed maps
   gained an FNV-1a open-addressed side index in `TyMapData` (entry number + 1
   with deletes/renumbering, same contract as the integer index) instead of
   scanning the insertion-ordered entry array.
3. **Per-allocation TLS overhead on Darwin.** Every `ty_ll_*` string/array
   allocation loaded two `__thread` bump pointers; on arm64 Darwin each TLS
   access is an out-of-line `tlv_get_addr` call, costing ~19 ms on `strings`.
   Bump storage now uses a global cut/end pair while the process is
   single-threaded and switches every thread to its `__thread` pair before the
   first task spawn (release flag), keeping concurrent tasks lock-free.
4. **String builder copies.** The runtime's concat/slice/itostr paths now use
   the C runtime's inline short-copy helper (overlapping 8/4-byte moves for
   <=16-byte pieces, `memcpy` only beyond) instead of calling libc `memcpy` for
   every few-byte piece; `ty_ll_int_to_str`/`ty_ll_uint_to_str` are
   `always_inline` so Apple's LTO inliner emits the digit conversion into the
   hot loop like the C backend.
5. **Counted push-loop fusion.** A `for` loop whose body is one direct
   `push(xs, v)` to an array local now reserves the exact trip count once
   (`ty_ll_arr_reserve_add`) and emits a direct unchecked append in the loop,
   removing the capacity test and grow slow path per element; the loop becomes
   a plain sequential store the optimizer can vectorize, matching the C
   emitter's push-loop fusion on `arrays_vectors`.
6. **Recursive function entry alignment.** Directly self-recursive functions
   cannot be inlined and are called repeatedly; they carry `align 32` on their
   definition, which removed the remaining ~3-4% x86-64 recursion loss.
   Non-recursive functions keep default alignment so inlining into `@main`
   does not shift unrelated loop layout.

`tests/llvm_fuzz.sh` (wired into `make test` and `make llvm-fuzz`) generates
deterministic `fuzz/gen.py` programs, builds each through the C backend (with
`fuzz/ffi_shim.c`) and `--backend=llvm --shim fuzz/ffi_shim.c`, and compares
stdout/stderr/exit status; LLVM subset refusals count as fallbacks and any
other build/run failure or divergence fails. Default 20 seeds (22 s) currently
report 20 pass / 0 fallback / 0 skip / 0 fail.

No workload-specific shortcuts: the fixes apply to the general constructs
(copy semantics, maps, string ops, allocation fast path, counted push loops,
recursive entry alignment, target attribute probing). All 145 differential
cases stay byte-identical on Linux and macOS (Linux verified on the current
145 cases; the last macOS arm64 recheck was 106/106 at commit 49206f70
(before the dbg.value and channel-parallel slices), with own 18/18, mem PASS;
Urani 51 standalone + 5 package fixtures also pass). The loop-region slice (see
Ownership and memory) reclaims the `strings` temp loop: peak RSS fell from
308.9 MiB to 4.13 MiB on Linux (C 1.99 MiB), while `arrays_vectors` (9.62 vs
12.32 MiB), `map_string` (1.91 vs 3.82 MiB) and the other rows stay within a
few MiB of C; `tests/llvm_own.sh` and `tests/llvm_mem.sh` lock the parity and
bounded-RSS contract.

## Compiler memory safety

IR text is accumulated as arrays of string parts and joined once (`_join_parts`)
instead of appending `g.code = g.code + line` on every emitted instruction;
`g.pre`, `g.defs`, global declarations, metadata and the final module assembly
use the same buffered join. The old quadratic string growth reached ~106 GB RSS
on large modules and triggered global OOM (including the Urani engine
`--emit-llvm` attempt); after the fix, Urani engine `--emit-llvm` under a 2 GB
cap completes with `maxrss=938348` KiB, and the 104-case `tests/llvm_backend.sh`
suite peaks at `maxrss=152468` KiB. Per-expression helpers also stopped copying
whole `tir.Func` values (`f := g.m.funcs[fi]`); on the corelib `compress` probe the
LLVM-built compiler's `--emit-llvm` peak RSS fell from 13,593,244 KiB to
970,920 KiB (C-built compiler: 145,832 KiB), with byte-identical IR, and the
shipped compiler binary is built with `--backend=c` so it keeps the mature C
runtime and `TYCHOC1_CFLAGS`. Large repeated scalar constant fixed
arrays now lower to a compact constant-fill loop with `llvm.loop.unroll.disable`
instead of unrolling every element; Urani engine IR dropped from 118 MB/2.13M
lines to 77 MB/1.39M lines (the 394k-line `compress___raw_deflate_impl` fell to
normal size). Direct indexing of a constant fixed array literal of integers or
bools (`_const_array_index`) emits one private module constant global
(`@.carrN`) and an indexed load instead of allocating and filling a fresh
array at each access; package constant tables (e.g. `core:hash` CRC tables
indexed inside byte-wise loops) stay compact module data. A guarded `--backend=llvm --fast` engine build under 8 GiB/300 s
now succeeds and produces a 59 MB `urani` binary; guarded smoke tests pass
(`--version` prints `urani 0.0.1`, `help` prints the usage and exits 2). Two
link blockers were fixed on the way: TIR lowering now recognizes an extern call
by its resolved symbol (`sg.name in cs.extfn`) so package functions like
`fmath.sin`/`detmath.sin` are not misclassified when another package declares
`extern "m" fn sin`, and the LLVM runtime provides a weak `tycho_arena_owners`
stub for `prof_shim.c`. The Urani engine differential lane (11 checks) and the Zorah crop5 LLVM parity lane pass on Linux; the full engine
test/cook differential across every Urani test and cook remains open.

The LLVM test scripts re-exec under `tools/llvm-guard.sh` (`TYCHO_LLVM_GUARDED`
prevents recursion; `TYCHO_LLVM_MEM_MB`, default 4096; `TYCHO_LLVM_TIMEOUT`,
default 900; `TYCHO_LLVM_UNCAPPED=1` override). `tools/llvm-guard.sh --mem-mb N
--timeout S -- command` uses `tools/llvm_guard.py` (process-group RSS watchdog
plus process-group kill on timeout; no `RLIMIT_AS`, which broke AddressSanitizer
shadow reservations in `tests/allocator_contract.sh`) with a `ulimit
-v`/`timeout` shell fallback. `TYCHO_ARENA_STATS` reporting (per-function rows,
`live now`, `blocks held now`, and `OS reserved` counters) is implemented in the
LLVM runtime as well as the C runtime. `tests/llvm_compiler_mem.sh` (wired into
`make test`) compiles large repeated-array fixtures under a 1 GiB/30 s guard and
fails if IR grows past 5,000 lines or loses the fill-loop metadata.

## Remaining Phase 3 work

The TIR/LLVM FFI surface now covers callbacks and typed handles; remaining
gaps are generic breadth beyond the exercised instances (user generic
functions are lowered when the checker records the instance; exotic generic/
builtin combinations outside the exercised corpus still fail closed in TIR).
`reserve` stays a
capacity hint with no capacity introspection; negative or overflowing capacities
trap through `ty_ll_reserve_guard` / `ty_ll_map_cap_guard`, matching the C
runtime's diagnostics.
Concurrency supports bounded channels, spawn/wait, `select` and a true
multi-worker `parallel for` over range/array/string/bytes bodies and channel
bodies (outlined worker tasks, read-only capture snapshots, per-worker
`int`/`float`/`f32` reductions joined in chunk order, nested parallel loops
and break/continue per chunk; the concurrency differential cases and
`conc_services` match C byte-for-byte). Channel form lowers to a TIR `PARFOR`
marked `chan` whose workers drain with `ty_ll_chan_recv` until closed+drained
and honor the declared `parallel(n)` width check (1..64); unsupported
parallel-for body shapes (outer writes through places/pointers, container
mutations of captures, non-scalar reductions or returns) deliberately fall
back to the sequential scheduler (including a sequential channel drain);
still open are finer select fairness/blocking (the C retry ladder is
mirrored).
Differential coverage has landed on Linux x86_64 and macOS arm64: flat corpus
`--all` sweep (351 pass/0 fail plus special-input/hook classifications), fuzz
20 seeds, Urani 51 standalone + 5 package fixtures and the 11-check engine
differential, Zorah crop5 cook parity and the full Zorah gate/4K lane; the
compiler bootstraps through this backend with a byte-identical stage-2/stage-3
fixpoint and runs AddressSanitizer-clean under self-host. Composite map-key
destruction, `hhash`/`hnext` heap reclamation, fresh/last-use composite map-key
and closure-capture moves, atomic MT refcounts (with a single-threaded fast
path), and generalized `_fn_heapreg_ok` copy-out regions for all tame
`_esc_supported` heap-returning functions, alias/field last-use moves,
region-context map/SoA growth recycling, by-ref heap function regions,
parent-region return copy-out, owned/refcounted escaped strings, and
displaced map/field/array reclamation have landed. Still open:
escaping-loop allocation into an owning parent arena for functions failing
the scratch gate (extern/channel/unsafe-closure loops), closure
environment freeing for escaping closures, per-function target
multiversioning, Tycho-side `.profdata` parsing (clang consumes profile
flags; source-hint metadata and stable profile keys landed), and a Wasm
target after native parity plus a WASI sysroot/runtime port. The default
`--backend` is now `llvm`, while the Makefile's stage-2 compiler binary
is built with explicit `--backend=c` so `TYCHOC1_CFLAGS` and the C runtime
still build the compiler itself; the C emitter remains the differential
oracle and all C-specific tests pin `--backend=c`.

Recent LLVM-runtime parity fixes: `requires(...)` entry checks matching the C
oracle, full `TYCHO_MEMFS` support, tuple-destructure ownership, Option
payload / closure-call / scratch-worker leak cleanup (work-stealing fixture
clean under ASan+UBSan+LSan), slab-allocator UBSan cleanup, compiler-storage
probe parity, and `ty_ll_str_clone_or_ref` reserving its NUL terminator byte
(regression `own_walk_cstr/main`).

LLVM runtime/backend corelib parity fixes: `_enum_epfx` takes the enum
display head (generic enums keep their `Box__` prefix while `Result` stays
unprefixed), `_enc` lets a declared type shadow a same-named generic parameter
(the testing package's `eq` helper), `_fn_scratch_node` admits tame/no-extern
inout calls so the font fuzz loop gets per-iteration region reset, the
`corelib/sha256/sha256_shim.c` shim provides the whole-file fast path for both
backends, and arena label tracking / block owners are kept even without
`TYCHO_ARENA_STATS` so `prof.arena_held` reports holders.
