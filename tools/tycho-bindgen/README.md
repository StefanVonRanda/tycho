# tycho-bindgen

Generates Tycho `struct`, `const` and `extern fn` declarations from a C
header, so a C API is callable without hand-copied signatures.

    tycho-bindgen (--lib NAME | --no-lib) [--package NAME] [-I dir]... [-o out.ty] [--adapters|--apply-adapters] HEADER

`--lib` becomes the library named by every `extern`. `--no-lib` emits the
plain `extern fn` instead, for a boundary the compiler attaches itself
(`<pkg>_shim.c`). `--package NAME` leads the file with `package NAME`, so the
output is a package member rather than a fragment to concatenate. Output goes
to stdout unless `-o` is given, and it is deterministic: clang's declaration
order, no timestamps, and the header path exactly as written.

## Supported subset

- struct definitions whose fields are all C scalars (`_Bool`, integer types,
  `float`, `double`, and enums by their underlying integer), in declaration
  order. A definition written inline in a `typedef` is emitted once under the
  typedef's name -- that is the name a C user writes.
- typedefs, resolved transitively before anything is mapped: the header's
  `TypedefDecl`s decide that `color2_t` is `color_t` is `enum Color`. Typedefs
  from included headers are used for resolution too (SDL's `Uint64` lives in
  `SDL_stdinc.h`) but emit nothing of their own.
- enums: every enumerator becomes a Tycho `const NAME = value` in declaration
  order, and implicit enumerators are numbered by C's rule (previous + 1). An
  enum parameter or return crosses as its underlying integer -- the fixed
  underlying type when the enum has one, otherwise `i32` for C's `int`. An
  enum whose underlying type has no width in the table below is skipped, and
  the functions that take it are skipped with it.
- functions whose parameters and return are scalars, plus `const char *` /
  `char *` -> `string`, `void *` -> `ptr`, and a `struct S *` parameter ->
  `inout S` when `S` was emitted. `const struct S *` also maps to `inout S`:
  Tycho has no const borrow, and the callee promises not to write, so this is
  what makes read-only APIs callable (a `ptr` cannot take a Tycho local's
  address). Every other object pointer, and every function pointer, becomes
  `ptr`. A POD struct as a parameter or return crosses **by value** under its
  emitted Tycho name, and a pointer typedef annotated `tycho: handle` crosses
  as that handle instead of `ptr` (both below).
- `void` return is omitted; `double` -> `float`, since Tycho's `float` is 64-bit.

## Boundary integers: `int64_t` and `intptr_t`

A C `int64_t` crosses as Tycho `int` in a **parameter** and `i64` in a
**return**. Both are 64-bit (`tycho_int` is `int64_t`), so the ABI is the same;
the Tycho side is not, and a declaration must match its callers. Parameters are
passed lengths and counts, which Tycho spells `int`, and a caller holding an
`int` cannot pass it to an `i64` parameter without a conversion. A return is
stored in an `i64` (a handle, a size), and returning `int` would force the
conversion onto every caller instead. `intptr_t` -- a pointer round-tripped
through an integer -- maps by width to `i64` in both slots.

## Array parameters

A `const T *p` parameter whose **next** parameter is a 64-bit signed integer
count (`int64_t` / `i64`) named `n`, `count`, `len` or `length` crosses as
`[T]` with the count parameter folded away, provided `T` is a crossable scalar
(`int`, `i8`, `u8`, `i16`, `u16`, `i32`, `u32`, `i64`, `u64`, `f32`, `float`;
plain `const char *` stays `string`), an emitted POD struct (`[S]`), or
`const char *const *` (`[string]`). Tycho expands `[T]` to `(const T *,
tycho_int)` at the C ABI, so the folded signature matches the C header without
shifting trailing arguments. A pointer without a 64-bit count, a non-const
pointer, a multi-level pointer (other than `const char *const *`), and an array
parameter with no count all stay `ptr`.

## `/* tycho: err=null */`

The escape hatch for semantics no C type carries. A `const char *` return of
NULL means "no value", but the type cannot say so; writing the comment on the
declaration

    /* tycho: err=null */
    const char *driver(void);

makes it `-> Option(string)` instead of `-> string`. The tool reads the
declaration's own comment through clang's `FullComment`, which is why it dumps
with `-fparse-all-comments`. The annotation applies only to a `string` return;
on anything else it is ignored.

## `/* tycho: handle free=FN */`

An opaque pointer with an owner is written once, on the typedef:

    /* tycho: handle free=platformx_close */
    typedef void *Window;

That emits

    handle Window:
        free: platformx_close

and every parameter or return that uses `Window` (through any chain of
typedefs) crosses as `Window` instead of `ptr`, including an opener's return:
`extern fn platformx_open(...) -> Window`. The free function runs at the
owner's scope exit, as it does for a hand-written handle. For a handle owned by
another Tycho package, `/* tycho: handle type=pkg.Type */` maps uses of the
typedef to `pkg.Type` without emitting a duplicate `handle` block. Without the
annotation a pointer typedef stays `ptr`.

## POD structs by value, and `/* tycho: name=T */`

A struct whose fields are all scalars crosses **by value** when it is a
parameter or a return, under the name it was emitted as. `return e;` and
`take(e)` are then ordinary Tycho code, no `ptr` and no `inout`. A struct
field still cannot hold a struct: only a scalar-field struct is POD.

The C tag and that Tycho name need not match. The annotation on the typedef
chooses the Tycho name, so the C side keeps its own:

    /* tycho: name=Event */
    typedef struct { int32_t kind; float x, y; } PlatEvent;

emits `struct Event:` and `extern fn platformx_poll(...) -> Event`. Without
it the typedef's own name is used. A pointer to the same struct still crosses
as `inout Event` (a parameter) or `ptr` (a return).

Typedef annotations are read from the header's own text: clang's C AST gives a
`TypedefDecl` no `FullComment`, so the tool reads the comment block directly
above the declaration and requires the declaration itself to begin at
`typedef` (a comment left over from an earlier declaration is not reused).

## `/* tycho: ret=int */`, `bytes=...`, and slice/`bytes` returns

An `int64_t` return crosses as `i64` (above). Where the Tycho callers already
hold an `int` -- a boundary whose hand-written declarations were `-> int` --
the annotation on the declaration keeps that spelling:

    /* tycho: ret=int */
    int64_t platformx_close(Window w);

emits `extern fn platformx_close(w: Window) -> int`. The ABI is unchanged
(`int` and `i64` are both 64-bit); only the Tycho type at the call site is.

For `bytes` parameters (`const uint8_t *` or `const char *` followed by a
64-bit count parameter of any name), `/* tycho: bytes=p1,p2 */` maps each named
parameter to `bytes` and folds its length parameter away.

For writable scalar out-parameters (`int64_t *`, `double *`, `int32_t *`,
`float *`, `_Bool *`, `void **`), `/* tycho: inout=p1,p2 */` maps each named
parameter to `inout T` instead of `ptr`.

For C functions returning a heap-allocated slice or buffer via trailing
out-parameters (`void f(..., T **out, int64_t *outlen)`), `/* tycho: ret=[int] */`,
`/* tycho: ret=[float] */`, or `/* tycho: ret=bytes */` folds those two trailing
parameters into the matching Tycho return type (opt-in because Tycho `free()`s
`*out` after copying). Annotations are ignored when the C types do not match.

## What the widened subset means at the call site

- **Enums.** The enumerators are plain Tycho `const`s, so
  `wit_take_color(COLOR_BLUE)` type-checks at the `i32` parameter and C sees
  the enumerator's integer.
- **Pointers.** `ptr` is opaque: Tycho can carry a pointer another extern
  returned, pass `to_ptr(n)` as a sentinel, or pass `null`, but it cannot
  dereference one or form one from a Tycho array. A `const T *` that points at
  an emitted POD struct is the exception: it crosses as `inout T`, so a local
  can be passed with `&local`.
- **Array parameters.** A C parameter `int a[4]` has already decayed to
  `int *` in the AST and has no count beside it, so it stays `ptr`: the
  declaration cannot enforce a length the signature does not carry. The
  `const T *p, n` shape crosses as `[T]` (above) because there the count is
  part of the signature.
- **Callbacks.** A function-pointer parameter is `ptr` plus a
  `# bindgen: callback ...` comment. Tycho can pass an existing pointer or
  `NULL`, never form a function to point at. A function that *returns* a
  function pointer is skipped: no Tycho value can hold one.

Everything else is skipped rather than guessed, with a
`# bindgen: skipped ... (reason)` line: unions, bitfields, arrays of arrays,
pointer and function-pointer struct fields (a struct with one is no longer
POD), variadic functions, `long double`, and declarations that belong to a
header the requested one includes.

## Attribution

The header is compiled through a generated wrapper that `#include`s it, so a
declaration is kept only when its `loc.file` is the header or its
`loc.includedFrom.file` is the wrapper. Declarations from a library header the
requested one includes name that library header in `includedFrom`; libc
declarations can carry neither field. Both are out.

## `long double` is refused, not narrowed

It is not mapped to `float`: on x86-64 it is 80-bit with its own calling
convention and 16-byte stack slots, so a 64-bit Tycho `float` would corrupt
the call silently while still compiling. The skip line states that reason.

## Host widths

Widths come from `clang -dM -E -` on the generating machine
(`__SIZEOF_LONG__`, `__SIZEOF_SIZE_T__`, `__SIZEOF_POINTER__`), never from an
assumed LP64: a wrong width compiles and corrupts the call silently.

## --adapters and --apply-adapters

For a function shaped like `int f(struct S *out)` -- an integer return and
exactly one non-const pointer to an emitted struct, i.e. the POSIX `stat`
shape -- the tool recognises an adapter opportunity.

- `--adapters` stays comment-only and is the safe default. It adds
  `# suggest: out=S, err=neg -> Result(S, i32)` next to the declaration and
  rewrites nothing. The heuristic is a suggestion, not a guarantee: it assumes
  a negative return means failure and that the struct is pure output, so check
  the C API's contract first.
- `--apply-adapters` applies exactly that rewrite in place:
  `extern "fx" fn wit_stat(out=Pair, err=neg) -> Result(Pair, i32)`, the
  declaration a caller can use as written. Same heuristic, no human in the
  loop.

`make bindgen-check` runs the harness and needs `clang` and `cc`; that is why it
is not part of `make ci`. `make bindgen-sdl` additionally needs SDL3 headers
and `libSDL3` and proves the generated SDL rectangle/timer declarations call and
link, so it is also not in `ci`.
