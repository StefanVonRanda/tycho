#!/bin/sh
# The checked-in bootstrap C is the cold-start seed: it builds the compiler,
# and that compiler must be able to build the current self-hosted compiler
# through the LLVM backend (the seed is frozen; it is never regenerated with
# the C emitter once the C backend is retired).
set -eu
cd "$(dirname "$0")/.."

CC="${CC:-cc}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT INT TERM
SRC=compiler/main.ty

shims="corelib/os/os_shim.c corelib/io/io_shim.c"
# ld64 rejects undefined weak_import references from a main executable unless
# allowed; see BOOTSTRAP_LDFLAGS in the Makefile.
ldflags=""
[ "$(uname -s)" = Darwin ] && ldflags="-Wl,-undefined,dynamic_lookup"
$CC -O2 -fwrapv -std=c11 -pthread -Icorelib $ldflags -o "$T/bootstrap" \
    bootstrap/tycho_compiler.c $shims -lm \
    || { echo "bootstrap-check: checked-in C does not build"; exit 1; }

TYCHO_CORELIB="$PWD/corelib" "$T/bootstrap" --version | grep -q '^tychoc ' \
    || { echo "bootstrap-check: bootstrap compiler does not report a version"; exit 1; }

# The seed must compile the current compiler through LLVM into a working
# compiler (cold-start path with no C emitter involvement).
TYCHO_CORELIB="$PWD/corelib" "$T/bootstrap" "$SRC" --backend=llvm --fast -o "$T/stage1" \
    >"$T/build.log" 2>&1 \
    || { echo "bootstrap-check: bootstrap compiler cannot build the compiler via LLVM"; tail -8 "$T/build.log"; exit 1; }

"$T/stage1" --version | grep -q '^tychoc ' \
    || { echo "bootstrap-check: bootstrap-built compiler does not report a version"; exit 1; }

printf 'fn main():\n    println("seed-ok")\n' > "$T/seed.ty"
TYCHO_CORELIB="$PWD/corelib" "$T/bootstrap" "$T/seed.ty" --backend=llvm --fast -o "$T/seed" \
    >"$T/seed.log" 2>&1 \
    || { echo "bootstrap-check: bootstrap compiler cannot build a fixture via LLVM"; tail -8 "$T/seed.log"; exit 1; }
[ "$("$T/seed")" = "seed-ok" ] \
    || { echo "bootstrap-check: bootstrap-built fixture printed the wrong output"; exit 1; }

echo "bootstrap-check: ok (checked-in C builds, compiles the compiler and a fixture via LLVM)"
