# tycho-bindgen

Generates Tycho `struct` and `extern "lib" fn` declarations from a C header, so
a C API is callable without hand-copied signatures.

    tycho-bindgen --lib NAME [-I dir]... [-o out.ty] [--adapters] HEADER

`--lib` becomes the library named by every `extern`. Output goes to stdout
unless `-o` is given, and it is deterministic: clang's declaration order, no
timestamps, and the header path exactly as written.

## Supported subset

- `struct` definitions whose fields are all C scalars (`_Bool`, integer types,
  `float`, `double`), in declaration order.
- functions whose parameters and return are all scalars, plus `const char *` /
  `char *` -> `string`, `void *` -> `ptr`, and `struct S *` -> `inout S` when
  `S` was emitted (otherwise `ptr`, which cannot receive `&s`).
- `void` return is omitted; `double` -> `float`, since Tycho's `float` is 64-bit.

Everything else is skipped rather than guessed, with a
`# bindgen: skipped ... (reason)` line: unions, enums, bitfields, arrays,
pointers to anything else, function pointers, `long double`, variadic functions,
and every declaration from an included header.

## Host widths

Widths come from `clang -dM -E -` on the generating machine
(`__SIZEOF_LONG__`, `__SIZEOF_SIZE_T__`, `__SIZEOF_POINTER__`), never from an
assumed LP64: a wrong width compiles and corrupts the call silently.

## --adapters

For a function shaped like `int f(struct S *out)` the tool adds a comment
suggesting `out=S, err=neg -> Result(S, i32)`. It never rewrites the
declaration -- a human applies it, because it changes who owns the buffer.

`make bindgen-check` runs the harness and needs `clang` and `cc`; that is why it
is not part of `make ci`.
