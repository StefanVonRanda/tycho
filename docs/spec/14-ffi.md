# 24. `extern` and the C boundary · 25. Typed handles · 26. FFI and concurrency

Tycho calls C through `extern` functions. The boundary is deliberately narrow and
**fails closed**: only a fixed set of types may cross, and everything that
crosses is copied so that Tycho never holds a pointer into C-owned memory nor
exposes its own storage to C.


## 24. `extern` and the C boundary

An `extern` function is bodyless and binds to a C symbol
([§4.1.3](02-grammar.md#413-extern-functions-and-subscripts)); an optional
library name (`extern "m" fn cos(x: float) -> float`) adds a link flag. Its name
is emitted unmangled and it receives no arena argument.

### 24.1 Crossable types

Only these may appear in an `extern` signature; a **map, an array outside the
list below, or a non-POD struct** is rejected at the boundary.
**C unions are not crossable**: keep the union in C and expose a tagged POD
struct (the `examples/gfx` `Event` decodes `SDL_Event` this way).

- **Scalars** `int`, `float`, `bool`. `char` has no type keyword
  ([§5.2.4](03-types.md#524-char)), so it cannot be written in a signature; pass
  `to_int(c)`.
- **Sized integers.** The whole fixed-width integer family — `u8`/`u16`/`u32`/
  `u64` and `i8`/`i16`/`i32`/`i64` — and `f32` ([§5.2](03-types.md#52-scalar-types))
  are first-class types that cross as themselves: an `extern` parameter or return
  of one of these takes or produces a value of that exact type, emitted as the
  matching fixed-width C type so the call matches the C ABI. An argument of a
  different type is a type error — use the `to_uN` / `to_iN` / `to_f32` conversion
  to produce the sized value.
- **`string`** — passed as a C `char*`, with no length alongside it. A `string`
  **returned** from C is copied into the caller's storage at the call site, so
  Tycho never retains a pointer into C memory. A nullable C return is declared
  `-> Option(string)`. A `string` holding an interior `NUL` does **not** survive
  the round trip in either direction — see "Interior `NUL`s" below.
- **`bytes`** — crosses as a `(pointer, length)` pair, preserving interior `NUL`s;
  the C buffer of a `bytes`/array return is freed after the copy.
- **`[int]` and `[float]`** — a **scalar** array crosses as a `(const T*, int64_t)`
  pair (like `bytes`), in either direction. A dynamic `[POD struct]` parameter
  crosses the same way, borrowed for the call, and so does a parameter that is an
  array of a sized scalar (`[f32]`, `[u8]` … `[u64]`, `[i8]` … `[i64]`), which is
  stored flat as its C type: `[f32]` arrives as `const float *`, `[u32]` as
  `const uint32_t *`, with no conversion. An array of any other element
  type, and any map or non-POD struct, is rejected (no flat, self-describing C
  ABI).
- **`[string]` — parameter direction only.** It crosses as a
  `(const char *const *, int64_t)` pair, the same `(ptr, len)` convention as
  `[int]`/`[float]` and **not** a `NULL`-terminated `argv`; a callee wanting
  `execv` shape appends its own `NULL`. No marshalling happens: a Tycho string is
  NUL-terminated at its end, so the pointer handed over is the array's own
  element storage. The length counts *pointers*, not bytes, and no per-element
  length crosses — an element holding an interior `NUL` is therefore read short
  by the callee (see "Interior `NUL`s" below).
  The array is **borrowed for the duration of the call** — the
  callee may read the strings while it runs, and **must not retain the pointer, any
  element, or write through either** after returning. Nothing is copied, and nobody
  frees. This contract is **not enforceable by the implementation**; violating it is
  undefined behaviour. When the array is empty the pointer may be null and the
  length is `0`, so a callee must check the length before dereferencing.
  A `[string]` **return** is rejected: a `char**` out of C carries no length, the
  same reason an `inout string` out-parameter is rejected below.
- **`ptr`** — an opaque `void*` Tycho never dereferences; the `null` literal and
  `is_null(p)` apply.
- **C callback function pointers** — an `extern` parameter may be a function
  type `fn(T, ...) -> R` when every `T` and `R` is a scalar, `ptr`, or `void`.
  The argument must be a **named Tycho function**; the compiler emits a C-ABI
  trampoline that allocates a fresh arena for each invocation, calls the
  function, and releases the arena. The pointer is valid for the program's
  lifetime, so C may retain it and call it later or from another thread.
  **Closures and function variables are rejected**: a Tycho function value is a
  descriptor with an environment, and there is no C-side environment slot to
  carry. `string`, `bytes`, arrays, handles, maps and aggregates are also
  rejected as callback parameters or results because they need a length header
  or a Tycho descriptor, not a raw C value.
- **POD structs** — a non-packed, non-aligned struct of numeric scalar fields.
  It crosses by value, as a return, and as an `inout` pointer; a dynamic array of
  one (`[T]`) crosses as `(const T*, int64_t)` in the parameter direction,
  borrowed for the call. Use fixed-width fields (`i32`, `u8`, `f32`) to match the
  C header; Tycho `int` is 64-bit and `float` is C `double`. As an `inout` it
  crosses as `S_Name *`.
- **typed `handle`s** — §25.
- **`inout` out-parameters** — a numeric scalar, `ptr`, `bytes` (below), or a
  **plain scalar-field struct** (no `packed`/`align`, no string/array/map
  fields); a `string`, handle, map, array, or non-POD struct `inout` is
  **rejected** (no trivial out-param ABI).

Every value returned from C that carries storage (`string`, `bytes`, an array) is
**deep-copied into the caller's storage at the call site**; a program never holds
a live pointer into C-owned memory.

#### Interior `NUL`s: a `string` is truncated at the boundary, silently

A Tycho `string` carries an explicit length and **may hold an interior `0x00`** —
`to_bytes` on an `[int]` is the documented way to build one
([§16](16-builtins.md)), and `chr(0)` concatenates like any other byte. A C
`char*` carries no length: it ends at its first `NUL`. The two disagree, and the
ABI has nowhere to put the difference.

So wherever a `string` crosses the FFI **as a `char*`**, the bytes at and after
the first interior `NUL` are invisible to the other side. This is **not
diagnosed** — there is no error, no truncation warning, and no way to detect it
after the fact. It applies in every `char*` direction:

- a **scalar `string` parameter** — the callee's `strlen` reports the prefix
  length, not `len(s)`;
- **each element of a `[string]` parameter** — the length counts pointers, so no
  element length is available to the callee at all;
- a **`string` return from C** — the arena copy is `strlen`-bounded, so a C buffer holding `"h\0i"` becomes
  a Tycho `string` of length 1.

Given `s := "a" + chr(0) + "c"`, `len(s)` is `3` while a callee declared
`int64_t f(const char *)` returns `1` for `strlen`. The trailing bytes are still in
memory and still reachable by index through the borrowed pointer; what is lost is
the *length*, which is the only thing telling the callee they are there.

This follows from the borrow: passing `(ptr, len)` per element would copy, and
scanning for `NUL` before every call would turn an O(1) borrow into an O(total
bytes) one.

**Use `bytes` for any payload that may hold a `NUL`.** `bytes` crosses as a
`(pointer, length)` pair in both directions and preserves interior `NUL`s exactly
— that is what the explicit length is for. Convert with `to_bytes(s)` at the call
and `to_str(b)` on the way back, both zero-cost reinterprets
([§16](16-builtins.md)). Reserve a `string` parameter for what C means by a
string: text that ends at its first `NUL`.

A string *literal* cannot contain a `NUL` — `\0` is not a supported escape and is
rejected at compile time — so a truncating value always arrives from `chr(0)`,
from `to_str` over a constructed `bytes`, or from C.

**A package built on this boundary does not inherit the exemption.** "Documented,
not enforced" is a statement about the ABI, not about a library whose answer is a
yes/no about untrusted bytes: such a caller must cross as `bytes`, or refuse the
input by name. `core:regex` does the first — the subject crosses as
`(pointer, length)` and `REG_STARTEND` bounds the match by it. `core:io`, `core:net` and `core:os` do the
second, since a path, a host and a command line have no length-bearing syscall to
cross by: each checks the argument before anything is attempted
and refuses — `Err(BadPath)` / `Err(BadAddr)` where
there is an error channel, and each call's documented "this did not happen"
sentinel where there is not. `core:path` is mostly lexical, but `path.real` rejects an interior NUL before crossing its C-string boundary.

The sized-integer conversions truncate or extend by the C cast. `to_uN` / `to_iN` narrows a value to the type's low `N` bits; widening
back with `to_int` **sign-extends** the signed types (`i8`/`i16`/`i32`/`i64`) and
**zero-extends** the unsigned (`u8`/`u16`/`u32`/`u64`): e.g. `to_i32(-1)` → `-1`,
`to_i32(2^32)` → `0`, `to_u8(-1)` → `255`, `to_u8(256)` → `0`, `to_i8(200)` →
`-56`.

#### `inout bytes`: a borrowed buffer with a length

`extern fn f(b: inout bytes)` crosses as **`f(unsigned char **, tycho_int *)`**:
the caller's slot and its length, in written order, so the callee can write back
both. The buffer is **borrowed for the duration of the call**: the callee must not
retain the pointer or the slot, realloc, or free, and must return before the
caller reads the result. It must leave `0 <= n <= origlen` and either

- keep `*p` and shrink `n` — the block's length header is rewritten, no copy;
  `p == orig && n == origlen` is the zero-copy path; or
- hand back a pointer **inside** `[orig, orig + origlen]`, usually `orig + k`
  with `n = origlen - k` — the caller copies that span into its own arena, so
  the callee's pointer is never freed.

A value with no writable storage — an immortal literal, or a **view**, which
`to_bytes(s)` produces as an alias of `s` — is first copied into the call's
arena; that copy is what `orig` names, so the callee always gets writable
storage and the original is untouched. A `NULL` input means empty and stays
`NULL`; the caller traps if such a call returns a non-empty buffer. **`NULL`
cannot be built from Tycho source today** (`n: bytes = null`, `return null` and
struct literals all reject), so the empty case is reached as `to_bytes("")`,
which arrives non-`NULL` with length `0`; the `NULL` branch is code-path-only.

The commit traps before copying, with exit status `1`, when:

- `n < 0` — `extern inout bytes: callee set a negative length`
- the input was `NULL` and `n != 0` — `extern inout bytes: callee returned a non-empty buffer for an empty input`
- `p == orig` and `n > origlen` — `extern inout bytes: callee grew the buffer in place`
- `p` falls outside the caller's span — `extern inout bytes: callee returned a pointer outside the caller's buffer`

### 24.1.1 Returning a payload **and** a classification

An `extern` return is one value, and `-> Result(T, E)` is **not** a crossable
return shape: `Result` is a Tycho aggregate with no flat C ABI, and it is absent
from §24.1. So a C function whose failure has more
than one *cause* — `bytes` that came back empty because the peer closed, because
a timeout expired, or because the read failed — has one documented spelling:

**a numeric `inout` out-parameter carrying the classification, alongside the
payload return.** The classification is a plain `int` (a small enumerated code the
package maps onto its own error enum); the payload keeps whatever crossable return
type it already had.

```tycho
# corelib/net/net.ty: 0 EOF, 1 data, 2 timeout, 3 error
extern fn netx_read(fd: int, max: int, status: inout int) -> bytes
```

**Written parameters are passed in
written order**, an `inout` becoming a `T*` (§24.1); a `bytes` or array *return*
is a `void` function with **two trailing** out-params
(`unsigned char **out, int64_t *outlen`) appended after all of them. So the
classification pointer sits **ahead** of the payload out-params even though it is
written last, and the C definition must match that order exactly. Tycho `int`
is `int64_t`; the emitted C spells it `tycho_int`, and a corelib shim gets the
same typedef from `#include "../tycho.h"`:

```c
void netx_read(int64_t fd, int64_t max, int64_t *status,
               unsigned char **out, int64_t *outlen);
```

Emitted prototype, for a `bytes` return and for a `string` parameter respectively:

```c
extern void netx_read(tycho_int , tycho_int , tycho_int *, unsigned char **, tycho_int *);
extern void iox_read_file(char *, tycho_int *, unsigned char **, tycho_int *);
```

Rules that follow from §24.1 and are not optional:

- The classification parameter must be a **numeric scalar or `ptr`**. A plain
  scalar-field struct is also crossable as an `inout`, but it is a value, not a
  status code; an array or non-POD composite `inout` is rejected, so the
  classification cannot be a message; it is a code.
- **Set it on every path, first.** The shim writes a failure code before anything
  can fail (`*status = TY_RD_ERR;` in `corelib/net/net_shim.c`) so an early
  `return` fails closed rather than leaving the caller's variable untouched.
- **The payload must still be valid on the failure paths.** Leaving `*out = NULL`
  is correct: `tycho_bytes_from_c` builds an empty buffer and frees nothing.
- The Tycho-side wrapper is what turns the pair into a `Result` — the FFI never
  produces one. `net.read` reads `status` and returns `Ok(b)` / `Err(Eof)` /
  `Err(Timeout)` / `Err(Failed)`; `io.read_bytes` does the same over
  `iox_read_file`'s codes.

**The mirror arrangement.** Which slot each half takes is settled by what can
cross as an `inout`:

- **An array payload cannot be an `inout`** (no trivial out-param ABI), so it
  takes the return and the classification takes the `inout` — the shape above.
  A `bytes` payload *can* be an `inout` (below), but the two-slot shape stays
  for a payload the callee **produces**: it needs no writable input.
- **A scalar payload** could take either slot, but it must not share one
  integer's code space with the status (an epoch second or a byte count can take
  any value the codes use). So the classification keeps the return and the
  payload takes the `inout`:

```tycho
# corelib/io/io.ty: the same 0..3 codes, with `mtime` as the payload
extern fn iox_stat_mtime(path: string, mtime: inout int) -> int
```

Its C ABI is the ordinary one — written order, the `inout` as a `T*`, the
classification as the C return; the reordering only arises when a `bytes` return
appends its two out-params:

```c
int64_t iox_stat_mtime(const char *path, int64_t *mtime);
```

Every other rule above applies to both arrangements.

**When NOT to use it.** If the classification and the failure share one integer
and there is no separate payload, return the code directly and skip the out-param:
`extern fn iox_stat_kind(path: string) -> int` is the same four codes as
`iox_read_file`'s with no `inout`, because the *kind* is the whole answer.

### 24.1.2 `err=neg`: a Result synthesized at the call site

`err=neg` does **not** make `Result` crossable; §24.1.1 still holds. It is an
annotation after an `extern fn`'s parameters that lets the *declaration* state a
`Result(T, E)` while C sees one raw return:

```tycho
extern "c" fn demo_open(path: string, flags: int, err=neg) -> Result(int, int)
extern "c" fn demo_read(fd: int, buf: inout bytes, err=neg) -> Result(int, int)
```

The C prototype's return type is `T`, not a Result. The compiler emits the call
once into a temporary and builds the declared Result from a signed comparison:
`r < 0` is `Err(E(r))`, anything else is `Ok(T(r))`. `Err` therefore carries the
raw negative value cast to `E`.

Refused, all at the declaration: `err=` on a non-`extern` fn; an adapter name
other than `neg`; a return that is not `Result(T, E)`; and a `T` or `E` that is
not a signed integer type (an unsigned range has no negative value to mean
failure). Without the annotation an `extern` is unchanged and its return
crosses exactly as §24.1 says.

#### `out=T`: the Ok payload as a hidden C out-parameter

`out=T` sits at the C parameter's own position and declares a **hidden**
parameter: it has no name, callers never pass it, and the visible signature is
one parameter shorter than the C prototype. Paired with `err=neg` it moves the
Ok payload out of the raw return, which then carries the `Err` alone:

```tycho
struct Stat:
    size: int
    mode: int

struct Winsize:
    rows: int
    cols: int

extern "c" fn demo_stat(path: string, out=Stat, err=neg) -> Result(Stat, int)
extern "c" fn demo_ioctl(fd: int, req: int, out=Winsize, err=neg) -> Result(Winsize, int)
```

The prototype keeps the parameter where it is written, as `T *`; the emitted
call zero-initialises a temporary of type `T`, passes its address there, binds
the raw call once, and yields `_r < 0 ? Err(E(_r)) : Ok(temp)`. `T` is POD by
construction, so the Ok payload needs no ownership copy. A temporary is what
makes the hidden parameter unpassable rather than merely unnamed.

`T` must be a scalar or a plain scalar-field struct — the same shapes §24.1.1
lets an `inout` parameter cross as. Strings, arrays, `bytes`, handles and enums
are refused, as are `out=` on a non-`extern` fn, `out=` without `err=neg`, a
declared return whose Ok type is not `T`, an `E` that is not a signed integer,
and a second `out=` in one declaration.

#### `err=null`: a NULL return becomes `None`

`err=null` is the other adapter: the C function reports failure by returning
NULL, and the call site synthesizes the declared `Option(T)`.

```tycho
extern "c" fn demo_alloc(n: u64, err=null) -> Option(ptr)
extern "c" fn demo_env(name: string, err=null) -> Option(string)
```

`T` is a `ptr`, a `handle` type, or `string`, and the raw C return is `T` — the
prototype emits `void *` or `char *`, never the Option enum. The call is bound
once into a raw temporary; NULL is the `None` variant, anything else is `Some`
carrying that value. A `string` payload is copied with `tycho_str_from_c` into
the caller's arena on the `Some` arm, exactly as the already-crossable
`Option(string)` return does; `ptr` and handle payloads are the raw value, with
no copy. Declaring `Option(string)` with `err=null` is legal and behaves exactly
like declaring it without the annotation.

Refused, all at the declaration: `err=null` on a non-`extern` fn; a return that
is not `Option(T)`; `Option(bytes)` (a `char *` carries no length, so NULL has
no size to be an empty value); `Option` of a scalar (0 is not NULL) or of any
aggregate; and `out=`. `Option(handle)` is also refused today, by §25's
rule that a handle cannot be stored in an aggregate; `ptr` and `string` are the
reachable payloads.

### 24.2 Linking

An `extern "Lib"` adds `-lLib` to the link line; a package's `deps` file adds
`pkg-config` flags, and a co-located `<pkg>_shim.c` is compiled and linked
automatically ([§28](15-program.md)). `-lm` (a link flag) and `-fwrapv` (a
compile flag) are always on this single `cc` command line.

## 25. Typed handles

A `handle` declaration is a **header over an indented `free:` line** — a block,
not a one-liner. It declares a nominal, affine, opaque C resource: a `void*`
whose destructor runs automatically at scope exit (RAII).

```tycho
handle File:
    free: fh_close

extern fn fh_open(path: string) -> File   # the opener
extern fn fh_close(f: File) -> int        # the destructor, called at scope exit
```

A handle is typically produced by an `extern` "opener" (the only kind of function
permitted to *return* a handle) and released without explicit calls.

- **A handle name is a type name, and the collision rule is symmetric.** A
  handle shares the one type namespace with structs, enums and newtypes, so a
  `handle Name`
  MUST NOT repeat a struct, enum, newtype or handle name declared earlier in the
  file, and a `struct`, `enum` or `type` declaration MUST NOT repeat a **handle**
  name declared earlier in the file. Either order is a compile error, reported at
  the second declaration. Locked by `tests/reject/handle_dup_name.ty` (the
  handle-second order) and `tests/reject/handle_then_struct.ty`,
  `handle_then_enum.ty`, `handle_then_newtype.ty` (the handle-first order).
- **Neither borrow mode applies.** A `handle` parameter MUST NOT be `sink` or
  `inout`. It has one owner and a scope-bound destructor, so there is nothing to
  consume and nothing to copy back; passing it plainly is already the borrow.
  Both are refused at the declaration. The same rule covers `Task(T)` and
  `Channel(T)`.
- **Scope-exit free.** The owning variable's destructor runs at every exit from
  the **owning** scope — block end, early `return`, `break`, `continue`,
  `or_return`. A `break` or `continue` leaves only the scopes inside its loop, so
  it frees a handle declared in the loop body and not one owned outside the loop.
- **Borrow on pass.** Passing a handle passes the `void*`; the callee does **not**
  free it — only the owning scope does.
- **Affine, exactly one owner.** A handle MUST NOT be copied, and a handle
  variable MUST NOT be reassigned — both are compile errors. It cannot be stored
  in an array, map, struct, tuple, `Option`, or `Result`, captured by a closure
  or `parallel for`, or returned from a Tycho function.
- **An opener's result MUST be bound.** A handle-typed call is legal only as the
  direct right-hand side of a declaration (`d := open(p)`). As a bare statement,
  as an argument (`use(open(p))`), or in any other position it is a compile
  error: the scope-exit finalizer frees the owning *variable*, so a handle with
  no variable is never freed. `close(open(p))` is refused by the `close` rule
  below rather than by this one, because `close` does free it.
- **Early `close(h)`.** `close(h)` runs the destructor immediately and sets the
  handle to null; the scope-exit finalizer is null-guarded, so the destructor
  runs **exactly once**. `close` requires a handle **variable** (a call result has
  no owning scope); otherwise it is a compile error. A handle **parameter** cannot
  be closed either, and that is a compile error too: the callee holds a borrowed
  copy of the `void*`, so `close` would null only that copy and the caller's
  scope-exit free would run the destructor a second time. Close it in the
  owning scope.
- **Use after `close`.** A `close(h)` **statement** closes `h` for the rest of
  the block it is written in, including every block nested after it. Any later
  mention of `h` there is a compile error — a call that passes it, a second
  `close(h)`, and `is_null(h)`, which could only be a constant `true`. Each such
  mention is on every path through the close, and a handle cannot be
  reassigned, so nothing can reopen it. The rule is lexical and claims only
  certainties: a `close(h)` inside an `if`, a loop body or a `match` arm closes
  `h` only until the end of *that* block. A mention after the `if` is a maybe
  and compiles; so does the next loop iteration's use of a handle closed in the
  body. On such a path the handle may be null, and passing it to C is a logic
  bug, **not** memory corruption. There `is_null(h)` is true when the branch
  closed it *or* the opener failed, and nothing distinguishes the two — keep a
  `bool` beside it if the difference matters. Locked by
  `tests/reject/handle_use_after_close.ty`, `handle_close_twice.ty` and
  `handle_is_null_after_close.ty`; the branch case runs in `tests/ffi/main.ty`.

## 26. FFI and concurrency

The race-freedom guarantee of [§20](13-concurrency.md#20-the-concurrency-model)
covers **Tycho values only and does not cross the FFI boundary**. A C function
that reads or writes process-global or `static` state is invisible to the
compiler; two tasks calling it race exactly as the same C would. Code that calls
such a C function from multiple tasks MUST make the C side thread-safe itself —
the reference corelib shims do this with per-thread state (`static __thread …`).
A conforming implementation makes no thread-safety guarantee about foreign code.
