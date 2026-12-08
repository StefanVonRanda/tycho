# tycho-bindgen

Generates Tycho `struct`, `const` and `extern "lib" fn` declarations from a C
header, so a C API is callable without hand-copied signatures.

    tycho-bindgen --lib NAME [-I dir]... [-o out.ty] [--adapters|--apply-adapters] HEADER

`--lib` becomes the library named by every `extern`. Output goes to stdout
unless `-o` is given, and it is deterministic: clang's declaration order, no
timestamps, and the header path exactly as written.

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
  `ptr`.
- `void` return is omitted; `double` -> `float`, since Tycho's `float` is 64-bit.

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
  `int *` in the AST, so it becomes `ptr` with no length. The declaration
  cannot enforce the C signature's own length convention: the caller must
  follow it, and must not pass a Tycho array where the ABI expects `T *`.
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
