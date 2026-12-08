# Compact array representation

Status: **part 1 was reverted** (see §12). The representation in the tree is the
24-byte `{data,len,cap}` value; this note stays as the design and the record of
the measurement that failed the "same or better" bar. It was a design for plan
phase 3.1 ([plan-goose-transfers.md](plan-goose-transfers.md)),
written against `main` at `12cfdc85`. This note decides the representation,
the parameter ABI, the conversion rule, the accessor centralization and the
migration; the measurement probe is
[probe-compact-array-2026-11-17.md](probe-compact-array-2026-11-17.md).

## 1. Erratum: array slices copy today

The probe says a slice passed to a read-only parameter is a zero-copy view
today (`probe-compact-array-2026-11-17.md`, "Zero-copy slice views are the
blocker"), and the reference docs say the same. That is false for array
slices. It was verified on this tree by emitting C for a program that calls
`first(xs)` and `first(xs[1:4])`:

```c
/* whole array: the handle, no copy */
h_first(_parent, h_xs)

/* slice: a fresh buffer is built, then deep-copied */
h_first(_parent, tycho_arr_int_copy(&_t, ({
    TychoArrInt _sv1 = h_xs; tycho_int _lo1 = 1LL, _hi1 = 4LL;
    if (_lo1 < 0 || _hi1 > _sv1.len || _lo1 > _hi1) { ... }
    (TychoArrInt){ _sv1.data + _lo1, _hi1 - _lo1, 0 };
})))
```

The slice expression builds the zero-copy `{data + lo, hi - lo, 0}` shape at
`compiler/emit/emit_expr.ty:459-463`, and the very next line copies it:
`compiler/emit/emit_expr.ty:464` returns `_copy(...)`. `_copy` on an array
dispatches to the per-kind copier (`compiler/emit/emit_copy.ty:39-40`), so the
call site allocates and memcpys the elements. `[string]` does the same through
`tycho_arr_str_copy`.

Consequences, and they decide this phase:

- **The 16-byte view type is not needed to land compact arrays.** Compact
  arrays preserve the behaviour that actually exists: a slice argument is an
  owning copy. There is no zero-copy slice guarantee to regress.
- **A slice argument gets cheaper, not more expensive.** Today it costs a
  24-byte header value plus a `len * sizeof(T)` buffer (LP64). After the
  change it costs an 8-byte handle plus one `16 + len * sizeof(T)` buffer.
  The element bytes are the same.
- **The reference claim is corrected, not quietly kept.** See
  [arrays-slices.md](../reference/arrays-slices.md) and
  [design-aggregates.md](design-aggregates.md), both updated with this note.
- **Condition 1 of the probe is discharged by erratum plus a follow-up.** The
  view ABI is a separate feature that would implement the documented promise;
  it is Appendix A, not a prerequisite for phase 3.1.

## 2. Representation

An owned array is one pointer to a buffer that begins with a 16-byte header
followed by the elements. `NULL` is the empty array.

```c
typedef int64_t tycho_int;                       /* corelib/tycho.h@tycho_int */

typedef struct { tycho_int len, cap; } TychoArrHdr;

/* one typedef per array kind; the element type is what makes the per-kind
 * accessors and the _grow/_copy/_eq helpers type-check */
typedef TychoArrHdr *TychoArrInt;
typedef TychoArrHdr *TychoArrFloat;
typedef TychoArrHdr *TychoArrStr;                /* elements are char * */
typedef TychoArrHdr *TychoArrK<N>;               /* struct/tuple/array elements */
```

The buffer is allocated as `sizeof(TychoArrHdr) + cap * sizeof(E)` and the
elements start at `(char *)h + sizeof(TychoArrHdr)`, which is offset 16 on both
targets. The per-kind accessors are the only code that knows this:

```c
static inline tycho_int tycho_arr_K_len(TychoArrK xs) {
    return xs ? xs->len : 0;
}
static inline tycho_int tycho_arr_K_cap(TychoArrK xs) {
    return xs ? xs->cap : 0;
}
static inline E *tycho_arr_K_data(TychoArrK xs) {
    return xs ? (E *)(xs + 1) : NULL;
}
```

`xs + 1` on a `TychoArrHdr *` advances by `sizeof(TychoArrHdr)`, not by
`sizeof(E)`. These three functions are the `TY_ALEN`/`TY_ACAP`/`TY_ADATA`
family the probe asks for; they are emitted per kind because a C macro cannot
return a typed element pointer safely.

**Empty.** `NULL` means length 0 and capacity 0, and `with_cap(0)` returns
`NULL`. The invariant is one-way: `NULL` is always empty, but an array with
`len == 0` need not be `NULL` — `reserve(xs, n)` followed by a truncation
leaves a header with capacity and length 0. Every accessor handles both.

**Alignment and measured sizes.** The arena rounds every allocation to 8 bytes
and states the 8-byte guarantee at `runtime/tycho_rt.c:1059`. The header is
16 bytes on both targets, so element data is 8-aligned whenever the header is,
which is always: 16 is a multiple of 8 and the allocator returns 8-aligned
blocks. On ILP32 the header's own alignment is 4, but the *value* is 8-aligned.

Measured with a `_Static_assert` program, `gcc -std=c11 -m64` and
`gcc -m32 -msse2` (both compiled and ran, exit 0):

| type | LP64 size / align | ILP32 size / align |
|---|---:|---:|
| wide `{T *data; int64 len, cap;}` | 24 / 8 | 20 / 4 |
| `TychoArrHdr {int64 len, cap;}` | 16 / 8 | 16 / 4 |
| owned handle `TychoArrHdr *` | 8 / 8 | 4 / 4 |
| `{Hdr h; T e[1];}` offset of `e` | 16 | 16 |
| view `{T *ptr; int64 n;}` (Appendix A) | 16 / 8 | 12 / 4 |

The assertions pinned exactly these numbers:
`sizeof(TychoArrInt) == 8` / `4`, `sizeof(TychoArrHdr) == 16`,
`_Alignof(TychoArrHdr) == 8` / `4`, `offsetof(struct { Hdr h; int64 e[1]; }, e)
== 16`, and the same for a `double` element. The probe's ILP32 figures — wide
20, compact 4, header 16 — are confirmed.

**Growth.** `0 -> 4 -> 2x`, as today. A grow allocates a new
`16 + nc * sizeof(E)` buffer, copies `len` elements, recycles the old buffer
with its header size, and publishes the new handle. The header moves with the
buffer; every cached element pointer must be reloaded after a grow (section 5).

## 3. Parameter and return ABI

The source-level modes do not change. The C shapes do:

```c
/* default: read-only borrow, handle by value */
tycho_int h_sum(Arena *_parent, TychoArrInt a);

/* inout: pointer to the 8-byte (LP64) handle; callee may grow and publish */
void h_append(Arena *_parent, TychoArrInt *a, tycho_int v);

/* sink: owned handle by value; ownership transfers to the callee */
TychoArrInt h_take(Arena *_parent, TychoArrInt a);

/* return: owned handle by value, allocated in the caller's arena */
TychoArrInt h_make(Arena *_parent);
```

- **Default (read-only) is a borrow, not a copy.** The callee's arena is a
  child of the caller's and the caller is suspended, so the viewed buffer
  outlives the call — the same argument the aggregates note makes for every
  by-value heap parameter. The callee may read, `len`, index, slice (which
  copies), pass the handle on to another read-only parameter, and copy it on
  any retention. It may not push or index-assign.
- **`inout` is a pointer to the handle** because growth replaces the header.
  The callee updates `*a`; a by-value handle would leave the caller pointing
  at the recycled old buffer.
- **`sink` is an owned handle by value.** The caller moves its local when it
  is a last use (`compiler/emit/emit_call.ty:538-540`) and copies otherwise.
  The callee may mutate and return it.
- **Returns are owned by value** and are built directly in the caller's
  (`_parent`) arena, so an empty return is `NULL`.
- **Structs and tuples containing arrays** are passed and returned by value
  with each array field an 8-byte handle. A read-only struct parameter is a
  borrow of the caller's fields; copying the struct deep-copies the fields via
  the generated `tycho_copy_S_*`/`tycho_copy_T*`, exactly as today.
- **Nested arrays** (`[[int]]`) store handles as elements. An empty inner
  array is a `NULL` element in the outer buffer, and `len(grid[0])` is 0.
- **Closures** capture by value. A captured array is deep-copied into the
  closure environment at creation (`compiler/emit/emit_fnval.ty:498`), so the
  closure owns its handle. Closures have no special array parameter ABI: a
  closure parameter follows the same rules as a function parameter.
- **Generators** do not exist in the language. `for x in` over an array is
  lowered to an index loop (section 4), and `for part in split(...)` has its
  own string-view path. There is no generator ABI to change.

## 4. Conversion table

"Borrow" means the callee reads the caller's buffer; "copy" means a fresh
compact array is allocated and the elements are copied. Bounds checks happen
where the access is generated, never in the runtime push path.

| context | today | after compact | where bounds are checked |
|---|---|---|---|
| whole array -> read-only parameter | borrow, 24-byte value | borrow, 8-byte handle | at each index in the callee |
| slice -> read-only parameter | **copy** (measured, section 1) | copy into a compact array | slice bounds at construction (`emit_expr.ty:461-462`); index at access |
| whole array -> `inout` | pointer to 24-byte struct | pointer to 8-byte handle | at each index in the callee |
| slice -> `inout` | rejected: an `inout` argument is `&place`, a slice is not a place | unchanged rejection | n/a |
| whole array -> `sink` | by value; move or copy | by value; move or copy | at each index in the callee |
| slice -> `sink` | copy | copy | slice construction |
| assignment / store `b := a`, `b = a` | deep copy | deep copy | n/a |
| return | copy/promote into the caller's arena | same | n/a |
| `push(dst, v)` / channel send | copy the element into the owner | same | destination capacity check only |
| map put / map key | deep copy of key and value | same | n/a |
| closure capture | deep copy at closure creation | same | n/a |
| `for x in xs` | no copy of `xs`; snapshot only if the body mutates `xs` | same | once per iteration, via the loop bound |
| field read `p.tags` | borrow of the field handle | borrow of the 8-byte handle | only if indexed later |
| element read `xs[i]`, `xs[i].f` | bounds-checked read | same, through `_get`/`_data` | at the index (`emit_expr.ty:394-396`) |
| literal `[a, b]` | fresh owning array | fresh owning compact array | no index check; the length is known |
| empty `[]` | `{0,0,0}` value | `NULL` handle | none |
| `xs[1:5][1:3]` | composes; two copies | composes; two copies | both slice constructions |

**Why a stored slice still copies.** A slice names a sub-range of a buffer it
does not own. Storing it in a variable, a field, an array, a map, a closure or
a return value would let it outlive the source buffer or survive a `push` that
reallocates the source — and Tycho has no borrow type to prevent either. The
value model therefore materialises the slice at every retention point. This is
not a regression: the current compiler already materialises it, including at
read-only call arguments (section 1). The only contexts that avoid a copy are
the ones with a live borrow: a whole-array argument to a read-only parameter,
`len`, an index read, a for-in walk, and a read-only field projection.

**The slice builder.** `xs[a:b]` evaluates the subject once, checks
`0 <= a <= b <= len` and builds `{data + a, b - a, 0}`
(`compiler/emit/emit_expr.ty:459-463`). Under compact this becomes a temporary
owned array built by `_copy` (`compiler/emit/emit_expr.ty:464`), with
`cap == len` and one allocation of `16 + len * sizeof(E)`. `xs[1:5][1:3]`
copies the inner slice, then copies the outer range of that copy; it composes,
and it is two owning arrays, not a view of a view.

## 5. Accessor centralization

Condition 2 of the probe is **not met today**. Every `.data`, `.len` and
`.cap` occurrence in `compiler/emit/*.ty` was counted with a word-boundary
regex (`\.(data|len|cap)\b`), occurrences not lines:

| file | `.data` | `.len` | `.cap` | total |
|---|---:|---:|---:|---:|
| `emit_support.ty` | 12 | 33 | 6 | 51 |
| `emit_expr.ty` | 10 | 20 | 1 | 31 |
| `emit_stmt.ty` | 10 | 6 | 1 | 17 |
| `emit_call.ty` | 4 | 7 | 1 | 12 |
| `emit_scope.ty` | 4 | 4 | 4 | 12 |
| `emit_elide.ty` | 2 | 0 | 0 | 2 |
| `emit_conc.ty` | 0 | 1 | 0 | 1 |
| `emit_loop.ty` | 0 | 1 | 0 | 1 |
| `emit_unit.ty` | 0 | 1 | 0 | 1 |
| all other `compiler/emit/*.ty` | 0 | 0 | 0 | 0 |
| **total** | **42** | **73** | **13** | **128** |

Classified by what the occurrence is doing:

| class | count | sites |
|---|---:|---|
| owned reads and stores | 34 | index read `emit_expr.ty:396`; elementwise array op `emit_expr.ty:1684-1704`; index assign `emit_stmt.ty:64`; displaced-value recycle `emit_stmt.ty:545-551`; `len()` `emit_call.ty:993`; parallel bound `emit_conc.ty:490`; presize `emit_loop.ty:523`; for-in `emit_stmt.ty:996-997` |
| generated array helpers | 29 | `emit_support.ty:121` type body; `_with_cap` `:125-126`; `_push` `:131-137`; `_grow` `:139-143`; `_reserve` `:150-154`; `_pop` `:158-159`; `_get` `:163-164`; `_copy` `:184-186`; `_eq` `:190-192`; `_str` `:197-199`; `_hash` `:206-207`, `:212-213`; `_recycle` `:566-568` |
| push-loop fusion | 12 | `emit_scope.ty:331-332`, `:688-703` |
| array literals and construction | 10 | `emit_call.ty:901-902`; `emit_expr.ty:509`, `:1315-1316`, `:1328-1329`; `emit_call.ty:275-276` (`from_bytes` rebuild) |
| slice construction (`[T]`) | 4 | `emit_expr.ty:456`, `:461-463` |
| FFI / marshal | 4 | `emit_call.ty:513-514`; `emit_call.ty:1257` (`to_bytes`) |
| SoA (unchanged) | 17 | `emit_support.ty:61-94`, `:663-665`; `emit_stmt.ty:942`; SoA slice `emit_expr.ty:436`, `:447`, `:449` |
| maps (unchanged) | 10 | `emit_support.ty:360`, `:408`, `:495`, `:512`, `:519`, `:524`; `emit_call.ty:1168` |
| `bounded[N]` (unchanged) | 1 | `emit_call.ty:1175` |
| `$N` over an array (dynamic at the C level) | 1 | `emit_unit.ty:363` |
| self-truncate store | 3 | `emit_stmt.ty:1494-1495` |
| comments | 3 | `emit_elide.ty:31`, `:33`; `emit_stmt.ty:1468` |

**Helper forms to emit.** For each array kind `K` with element `E`, emit the
three accessors from section 2 plus one bounds-checked body. The owned and
(future) view entry points share the bounds test, so there is exactly one
check per kind:

```c
static tycho_int tycho_arr_K_bound(tycho_int i, tycho_int n) {
    if (i < 0 || i >= n) { fprintf(stderr, "tycho: index %" TY_PRId
        " out of bounds (len %" TY_PRId ")\n", i, n); TYCHO_EXIT(); }
    return i;
}
static E tycho_arr_K_get(TychoArrK xs, tycho_int i) {
    return tycho_arr_K_data(xs)[tycho_arr_K_bound(i, tycho_arr_K_len(xs))];
}
static E *tycho_arr_K_ptr(TychoArrK *xs, tycho_int i) {
    return &tycho_arr_K_data(*xs)[tycho_arr_K_bound(i, tycho_arr_K_len(*xs))];
}
static void tycho_arr_K_set(Arena *a, TychoArrK *xs, tycho_int i, E v) { ... }
```

The runtime push/grow family takes the handle pointer, not a `data`/`cap`
pair:

```c
static void tycho_arr_K_grow(Arena *a, TychoArrK *xs, tycho_int len);
```

It allocates `16 + 2 * cap * sizeof(E)`, copies `len` elements, recycles the old
block with `16 + cap * sizeof(E)`, sets `*xs`, and the caller reloads
`tycho_arr_K_data(*xs)` and `tycho_arr_K_cap(*xs)` after the call. That reload
is the one new cost of compact growth; it is outside the per-element path.

**Push-loop fusion.** `emit_scope.ty:688-703` caches `data`, `len` and `cap`
in C locals for the loop. Under compact it caches the handle as well:

```c
TychoArrK _h = arr;
E *_d = tycho_arr_K_data(_h);
tycho_int _l = tycho_arr_K_len(_h), _c = tycho_arr_K_cap(_h);
/* hot path: _d[_l++] = v; */
/* full: _grow(a, &_h, _l); _d = data(_h); _c = cap(_h); */
/* close: arr = _h; */
```

`_fuse_sync` (`emit_scope.ty:331-332`) writes back the handle instead of three
fields. `_fuse_close` (`emit_scope.ty:702-703`) likewise. A bulk operation that
goes through the struct mid-loop (`_fuse_sync`) must write the handle, call the
helper, then reload — never keep `_d` across a helper that can grow.

**Self-truncate.** `xs = xs[0:n]` currently writes `xs.len` directly
(`emit_stmt.ty:1494-1495`). Under compact it writes `if (xs) xs->len = n;` and
keeps the buffer. Truncating to 0 does not free; a later `push` reuses the
capacity. `len(xs)` is 0 either way.

**Migration.** Replace every dynamic-array occurrence with the per-kind
accessor, then enforce:

```sh
grep -n '\.\(data\|len\|cap\)\b' compiler/emit/*.ty
```

After the migration the only remaining *code* matches are the SoA sites, the
map sites and the `bounded` site listed above: 17 + 10 + 1 = 28 occurrences.
The three comment matches are rewritten to name the accessors. A gate that
allows those three classes by line and rejects anything else is the mechanical
form of condition 2. The other 97 occurrences (128 - 28 - 3) must disappear.
The `$N` site at `emit_unit.ty:363` is *not* an exception: a `[$N]T` parameter
is lowered as a dynamic `TychoArrInt` (measured signature), so it migrates to
`tycho_arr_K_len` like the rest.

## 6. Slices, lifetime and aliasing

There is no view type in phase 3.1. `xs[a:b]` is an owning array; a slice of a
slice is an owning array. A slice cannot dangle because it never aliases.
`xs[1:5][1:3]` composes and costs two copies; it is not a view of a view.

The existing alias rule still holds and is still enforced: passing a slice of
`xs` and an `inout` of `xs` in one call is rejected
(`compiler/types/zsema.ty:1215`, inside `_alias_check`). With copies the rule
is stricter than the representation requires, and it is preserved deliberately:
it is one line, it is already tested by `tests/reject/slice_and_inout_same_var.ty`
and `tests/reject/slice_inout_alias.ty`, and removing it would be a separate
language decision. An `inout` argument remains `&place`; a slice is not a
place, so `mutate(xs[1:2])` stays rejected with "pass it as '&variable'".

Compact preserves the properties the aggregates design relies on: an owned
value has exactly one owner, assignment deep-copies, a returned value is built
in the parent arena, and a read-only parameter is a suspended borrow. The new
hazard is internal to codegen, not the language: a cached element pointer
across a grow. Section 5 closes it by making every grow return a new handle and
requiring a reload. The second hazard is a `NULL` header: every accessor tests
it, and `len(NULL)` is 0.

## 7. Runtime and corelib ABI

The three built-in array types are `TychoArrInt`, `TychoArrFloat` and
`TychoArrStr` (`runtime/tycho_rt.c:2448`, `:2664`, `:2792`). About forty
functions take or return them. The changes:

- **Typedefs** become `typedef TychoArrHdr *TychoArrX;`, with `TychoArrHdr`
  defined once near `tycho_int` (before the built-in arrays).
- **`_with_cap`** allocates `16 + cap * sizeof(E)`, returns `NULL` for
  `cap == 0`, and sets `len = 0`, `cap = cap`. Same for the integer, double and
  `char *` families.
- **`_push`, `_push_slow`, `_reserve`, `_grow`, `_append_bytes`** take
  `TychoArrX *xs`, update `*xs` after a reallocation, and recycle with the
  header size included. `_push`'s fast path is `if (xs->len < xs->cap)
  data(xs)[len++] = v;` and stays inline.
- **`_get`, `_pop`, `_set`, `_ptr`, `_eq`, `_str`, `_hash`, `_copy`** read
  through the accessors. `_copy` allocates `len` capacity and copies `len`
  elements; a `NULL` source yields `NULL`.
- **`_recycle`** returns early when `xs == NULL`; otherwise recycles the
  element buffers (for `TychoArrStr`), then the block with
  `16 + cap * sizeof(E)`. A non-`NULL` array with `cap == 0` frees nothing.
- **`tycho_arr_int_from_c`** (`runtime/tycho_rt.c:2559`) builds a compact
  array of `n` elements, copies the C buffer, and frees it; `NULL` p with
  `n == 0` yields `NULL`.
- **`tycho_unpack_arr`** (`runtime/tycho_rt.c@tycho_unpack_arr`) currently
  returns a raw element pointer. It allocates a header plus the records and
  returns the handle, so the `from_bytes` site (`emit_call.ty:275-276`) no
  longer writes `.data/.len/.cap` by hand.
- **Hand-built descriptors.** `tycho_dir_build_finish`
  (`runtime/tycho_rt.c:3010`) builds `{NULL, len, len}` over a packed block;
  it must allocate a `16 + len * sizeof(char *)` buffer and copy the reversed
  index into `data(header)`. `tycho_list_dir`
  (`runtime/tycho_rt.c:3031`) compares `r.len == r.cap`; it becomes
  `len(r) == cap(r)` and grows through `_reserve`. `tycho_args`
  (`runtime/tycho_rt.c:3064`) only needs the new `_with_cap`/`_push`.
- **Derived producers** — `tycho_str_split`/`_split_at`, `tycho_map_*_keys`,
  `tycho_bytes_from_intarr`, `tycho_arr_int_append_bytes` — use the accessors
  and the new signatures; their element-level behaviour does not change.

**Hand-written C outside the emitted program does touch the typedefs.** Five
real consumers must change in the same commit:

- `tests/dir_packing.c` includes `runtime/tycho_rt.c` and reads `TychoArrStr`
  fields directly (`:17-22`, `:34-35`, `:41-42`, `:57-59`, `:62`, `:74-76`,
  `:85-86`, `:102-104`); it moves to the accessors and `_push`/`_reserve`, and
  `bench/allocator/callers.py:147` / `directory.py:43` splice this file into
  their generated harness, so it must keep compiling.
- `tests/return_projection.sh` embeds C that asserts `value.len` and
  `saved[n].data[i]` (`:89`, `:94-96`) and the exact arena occupancy
  (`:139`, `:180`); the fields move to accessors and the constant becomes
  `64 * (2048 * sizeof(tycho_int) + sizeof(TychoArrHdr))`.
- `bench/guard.sh:44` greps emitted C for `.data[h_i]` to prove bounds-check
  elision; the pattern moves to the compact form.
- `bench/allocator/callers.py:167` and `bench/allocator/peaks.py:235` generate C
  that reads `.len`/`.data[j]`; they move to the accessors and the typed
  `_get` (the element is a struct, not an index expression).
- `scripts/align_probe.sh:167` scans emitted typedefs; it gains the
  `typedef ... *NAME;` form, since owned arrays are pointer typedefs.

`tests/ffi/demo.c` mentions the typedefs only in a comment; shims never see the
structs (section 8), so `corelib/tycho.h` gains no array type.
`bench/compact_array/probe.c` is the layout model and is not a consumer.
`tycho_pack_arr` already takes `(data, len)` and needs no signature change;
only the call site's accessors change.

## 8. FFI

The FFI array ABI is already a `(pointer, length)` pair, not the array struct:

- the shim prototype is `const T *` plus `tycho_int` for a `[T]` parameter
  (`compiler/emit/emit_unit.ty:904-912`), with
  `const char *const *` for `[string]`;
- the call site currently reads the pair from the struct:
  `xa.data` and `xa.len` (`compiler/emit/emit_call.ty:513-514`) and the
  prototype generation does the same (`emit_unit.ty:904-912`);
- an array return crosses as `void` plus `(T **, tycho_int *)` out-parameters
  and is rebuilt by `tycho_arr_int_from_c`
  (`compiler/emit/emit_unit.ty:924-929`).

Under compact the marshal is exactly the probe's form:

```c
(xs ? (T *)(xs + 1) : NULL, xs ? xs->len : 0)
```

for `[T]`, and the analogous `(char **)` for `[string]`. `NULL` with length 0
is already the empty-array convention at the boundary, so C callers do not
change. `to_bytes([packed T])` (`emit_call.ty@to_bytes`, call at `:1257`) and
`from_bytes$([T])` (`:275-276`) are internal runtime bridges, not FFI, but use
the same pair shape and are converted with the same accessors.

The rejections do not move: arrays of non-POD elements, non-POD structs, maps,
tuples, `[string]` returns, and every array `inout` or `sink` remain rejected
([ffi.md](../reference/ffi.md)). Passing a `[POD struct]` or `[string]`
parameter is still borrowed for the call; it is a view of the caller's compact
buffer, which is exactly what the pair ABI already promises.

## 9. Bootstrap and the development strategy

`bootstrap/tycho_compiler.c` is generated C, and the runtime is embedded in
every generated file (`Makefile:37-44`). The checked-in bootstrap mentions
`TychoArr` on **5,974 lines** (measured with `grep -c`; the probe's "over
1,400" undercounts), and the identifiers occur 2,024 times as `TychoArrK0`
and 1,784 times as `TychoArrStr` (measured with `grep -o | wc -l`). The
bootstrap's own arrays use the old ABI until it is
regenerated.

`TYCHOC_NO_COMPACT_ARRAY` is not practical, for the reason the probe gives:
the layout is fixed in `runtime/tycho_rt.c`, which is compiled once and linked
by every program and every corelib shim (`make shim-check`), and a dual-mode
emitter would need both layouts at all 128 sites. **The port lands atomically.**
The alternative — a short-lived build-time experimental mode that builds a
second runtime and a second emitter, removed before merge — is permitted only
as a local branch aid; it is not a shipped control and does not change the
gate.

The regeneration sequence. The checked-in bootstrap carries its own old-ABI
array body, and it copies `runtime/tycho_rt.c` from disk into what it emits
(`compiler/driver/driver.ty:26-31`, generated at
`bootstrap/tycho_compiler.c:90939`). It therefore cannot emit a stage 1
against the new runtime: the stage-1 compiler body would use the old field
accesses and the new header type at once. The working sequence is:

1. Save the pre-change runtime before editing:
   `cp runtime/tycho_rt.c /tmp/compact/old_rt.c`.
2. Land the runtime, the emitter, the five consumers of section 7 and the
   regenerated bootstrap in one commit.
3. Build `bootstrap-tychoc`, then build stage 1 against the saved old runtime:
   `make bootstrap-tychoc`, then
   `./bootstrap-tychoc compiler/main.ty --runtime /tmp/compact/old_rt.c
   -o /tmp/compact/stage1`. Stage 1 is the new emitter with an old-ABI body,
   which is consistent.
4. Stage 1 compiles stage 2 against the new runtime:
   `/tmp/compact/stage1 compiler/main.ty --runtime runtime/tycho_rt.c
   -o /tmp/compact/stage2`. Stage 2 is the first fully new compiler.
5. Stage 2 runs the hand fixture, then regenerates the bootstrap:
   `/tmp/compact/stage2 compiler/main.ty --runtime runtime/tycho_rt.c
   --emit-c -o bootstrap/tycho_compiler` (the driver appends `.c`; naming the
   output `bootstrap/tycho_compiler.c` writes `tycho_compiler.c.c` and leaves
   the checked-in file untouched).
6. `make bootstrap-check` (the checked-in C builds and emits itself
   byte-for-byte, `scripts/bootstrap_check.sh`) and `make fixpoint-check`
   (`scripts/fixpoint_check.sh`), then `make tychoc1` and the full gate in
   section 10.

The bootstrap is a generated artifact: never hand-edit it. Regenerate it in the
same commit as every emitter change — `make bootstrap-check` compares the
checked-in C against what the checked-in bootstrap emits, so a stale bootstrap
turns that lane red.

## 10. Migration order and gates

Each commit is independently reviewable and carries the single quickest check
the plan allows; the full gate is deferred to the batch-end sweep. Files are
disjoint enough that a commit can be reverted alone, except the runtime and the
emitter, which must land together. Any commit here that changes emitted C
regenerates the bootstrap in the same commit (section 9); the steps are
review-sized, not red-build checkpoints.

1. **Docs** — this note, the probe erratum, the plan sub-bullet, the two
   reference corrections. Check: `make check-links`. (This commit.)
2. **Runtime + emitter + consumers + bootstrap, one commit** — `TychoArrHdr`,
   the three accessors, the built-in array functions, the generated helper
   bodies, the `_grow` signature, the type definition at `emit_support.ty:121`,
   the accessors at every owned site, the five hand-written consumers in
   section 7, and the regenerated bootstrap (section 9). Check: `make tychoc1`,
   then a hand fixture with a push loop, a slice argument and a return. This is
   the atomic step; it cannot be split without a dual ABI, and it cannot build
   with the old bootstrap.
3. **Fusion and stores** — `emit_scope.ty:688-703`, `_fuse_sync`, the
   self-truncate at `emit_stmt.ty:1494-1495`, the displaced-value recycle at
   `emit_stmt.ty:545-551`. Check: the fusion fixture (`bench/loops` or the
   existing push-loop test) compiled and run by hand.
4. **FFI and bytes bridges** — `emit_call.ty:513-514`, `emit_unit.ty:904-920`,
   `tycho_arr_int_from_c`, `tycho_unpack_arr`, `to_bytes`/`from_bytes`. Check:
   `make ffi`.
5. **Hand-built runtime descriptors** — `tycho_dir_build_finish`,
   `tycho_list_dir`, `tycho_args`, `tycho_str_split*`, `tycho_map_*_keys`.
   Check: `make corelib`, or the `core:os` fixture that lists a directory.
6. **Bootstrap and fixpoint verification** — if steps 3–5 changed emitted C
   after step 2, regenerate once more with section 9's recipe. Check:
   `make bootstrap-check && make fixpoint-check`.
7. **Performance record** — the RSS/time table in `docs/performance.md`, then
   tick phase 3.1. Check: the final gate.

Final gate, in this order: `make test`, `make corelib`, `make ffi`,
`make conc`, `make ilp32`, `make bench-guard`, `make fixpoint-check`,
`make bootstrap-check`, and
the before/after RSS and time table (bench suite memory rows, the three probe
workloads, and `struct3`) in `docs/performance.md`.

## 11. Risks and limits

- **`struct3` time.** The probe measured 10-30% slower on `struct3`, a NULL test
  plus one extra load per `len()`. Condition 3 is not discharged until the real
  emitter is measured with `len`/`data` hoisted out of the read loop. Method:
  build the pre-change and post-change compilers on the same host, run
  `bench/compact_array/run.sh` and the bench suite time rows, median of five,
  byte-identical output. If `struct3` stays above 10% on the bench suite time
  rows, stop and revert; the doc remains the deliverable.
- **Aliasing across growth.** The header moves. Every cached element pointer in
  a fused loop, a bulk helper or an `inout` call must be reloaded after a grow.
  This is the main codegen bug class the migration must test.
- **SoA and `bounded[N]` are unchanged in the first cut.** SoA is a struct of
  parallel field pointers plus `len`/`cap`; `bounded[N]` is inline storage with
  a count. Neither has a header to compact, and neither is a `[T]`. Their 14 +
  1 direct-field sites stay, and the accessor gate allows them by line.
- **Maps are unchanged.** A map's own `len`/`ecount` is not an array length; a
  map whose key or value is an array stores 8-byte handles and copies through
  the array helpers. The 10 map sites stay.
- **What the representation cannot express.** A pointer into the middle of a
  compact buffer has no header in front of it, so a borrowed slice with no
  allocation is inexpressible. Phase 3.1 accepts the copy; Appendix A defines
  the view type that would remove it.
- **One extra indirection.** `len(xs)` is a load of the handle then a load of
  `len`, with a NULL branch, against a direct field load today. The probe
  measured that cost. The emitter's read-only cursor pass hoists `TY_ADATA` and
  `TY_ALEN` for a plain array name, and for a `base[i].field` projection whose
  root already has a cursor, inside a three-clause `for` when neither the root
  nor the index is written and the array is not grown. The `while` sugar passes
  no post, so its projections keep the checked get. The pass changes no program
  output and is pinned by `tests/projection_cursor.sh`. The residual `invindex`
  cost is in the map/string passes, not the posting-list read. `perf stat`
  against `ab525d27` shows the branch retiring 1.1% fewer instructions but 16.7%
  more cycles and taking 18% more L1 load misses on `winagg_count`: the extra
  dependent load behind the handle, not added work. Buying it back means
  inlining `len`/`cap` into the value, which is the representation this phase
  replaces, so the cost is recorded and not waived; `docs/performance.md`
  carries the table and the trade.

## Appendix A: the 16-byte view ABI (follow-up, not phase 3.1)

This appendix is complete enough to implement later. It is **not** part of
phase 3.1, it is **not** a blocker for compact arrays, and it does not improve
RSS: the header and the elements are unchanged, only the call-site argument
shape. It exists because the reference docs promise zero-copy slices; the
implementation currently copies them (section 1).

**Typedefs.**

```c
typedef struct { E *ptr; tycho_int n; } TychoArrKView;
```

Field names `ptr` and `n`, deliberately not `data`/`len`: the accessor gate in
section 5 greps for `.data|.len|.cap`, and a view field spelled `data` would
weaken it. Measured layout: 16 bytes / align 8 on LP64, 12 bytes / align 4 on
ILP32, `n` at offset 8 / 4. **No padding**: the ILP32 view stays 12 bytes. The
probe's "16-byte" is an LP64 figure; padding to 16 would buy nothing and would
make the two targets differ from the measured layouts above.

**Parameter ABI.** A read-only array parameter takes `TychoArrKView` by value.
`inout` still takes `TychoArrK *`; `sink` and returns still take or return
`TychoArrK` by value. A struct containing arrays is still passed by value with
handle fields; only a top-level array parameter becomes a view. Nested arrays
are handles inside the view's elements.

**Conversion.** Owned to view is one helper per kind, evaluating the handle
once:

```c
static inline TychoArrKView tycho_arr_K_view(TychoArrK xs) {
    return (TychoArrKView){ tycho_arr_K_data(xs), tycho_arr_K_len(xs) };
}
```

A read-only parameter forwarded to another read-only parameter is the view
itself (identity). A view stored, returned, pushed, sent, captured or used as a
map key/value is materialised by the owned copier over `(ptr, n)`, which is the
same deep copy as section 4. A view is never mutated.

**Conversion-table deltas.** Only four rows change:

| context | phase 3.1 | with the view |
|---|---|---|
| whole array -> read-only | handle borrow | `view(xs)`, zero-copy |
| slice -> read-only | copy | `{data + a, b - a}`, zero-copy; bounds at construction |
| `len`, index read, for-in over a read-only parameter | handle + accessor | view fields, no handle reload |
| `xs[1:5][1:3]` to a read-only parameter | two copies | one view of a view; zero copies |

Every other row is unchanged: storing, returning, pushing, sending, capturing
and map insertion still copy, because a view has no header and cannot own.

**Alias rule.** The slice-plus-`inout` rejection at
`compiler/types/zsema.ty:1215` stays. It becomes more important, not less: a
view passed to a callee that also receives `inout` of the same source would
observe a reallocated buffer. A view can never be the argument of an `inout`
parameter because it is not a place.

**Accessor matrix.** The owned accessors stay. Each read helper gains a view
twin (`_vget`, `_vptr`, `_veq`, `_vstr`, `_vhash`), or takes an explicit
`(ptr, n)` pair, while `_copy`, `_push`, `_grow`, `_set` remain owned-only.
That roughly doubles the read half of the 128-site table: the emitter must
know, per expression, whether it carries an owned handle or a view, which is a
representation tag on `_ex` and is the main reason this is a one-month change
rather than a one-week one. The memory-density phase does not need it.

**Implementation order if taken.** (1) runtime typedef and the `(ptr, n)`
read helpers, no runtime functions; (2) emitter representation tracking and the
owned-to-view conversion; (3) view overloads for `len`, index, slice, for-in;
(4) `_veq`/`_vstr`/`_vhash` and the materialisation points; (5) a slice-view
fixture that asserts no allocation on a read-only slice argument, plus a
`TYCHOC_NO_ARR_VIEW=1` control; (6) the full gate. The control is cheap here
because the view is a call-site ABI, not a storage layout — unlike
`TYCHOC_NO_COMPACT_ARRAY`.

## 12. Part 1 was reverted (2026-12-08)

The Urani engine costs 20–25% more frame time under the one-pointer descriptor:
4.8 → 6.0 ms at 640×400, bisected. Hoisting the generated copy helpers back to
`memcpy`/locals recovered 83% (6.0 → 5.0 ms), but a diffuse ~4% at 640×400 and
~8–10% at 1920×1080 remained, so part 1 was reverted and the 24-byte
`{data,len,cap}` value restored. The read-only and projection cursor passes
(`e89c008e`, `03fc1d09`) stay: they are independent of the descriptor and the
restored emission is `TychoArrX ` + `.data`/`.len`(`/`.cap`) locals.

The restored copy path is already the efficient one and needed no change:
`tycho_arr_int_copy`/`tycho_arr_float_copy` are a single `memcpy`, and
`tycho_arr_str_copy`'s per-element loop is register-hoisted by the C compiler
(`len` and `data` live in callee-saved registers, no reload), so a
representation without `TY_ALEN`/`TY_ADATA` has no reload pattern to fix.

Measured on the reverted tree against `/tmp/opencode/u-6c7b89a` (`24004f50^`)
and a compact build carrying the helper fix, interleaved, same pack:

| resolution | pre-compact | reverted | compact + helper fix |
| --- | ---: | ---: | ---: |
| 640×400 | 4.8 ms, 207–209 fps | 4.7–4.8 ms, 208–213 fps | 5.0–5.1 ms, 195–201 fps |
| 1920×1080 | 6.4–6.5 ms | 6.2–6.5 ms (6.6–6.7 when run after the baseline) | 6.7–6.8 ms |

The 1080p gap tracks run order, not the binary: reversing the order puts the
reverted build at or below the baseline in every pair. A `--layout` fix was
needed with the revert: `compiler/types/zlayout.ty` had hard-coded the dynamic
array at 8 bytes, which `tests/offset_of.sh` and the TIR `layout` goldens pin.
