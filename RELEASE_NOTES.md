Tycho 0.9.3 — pre-1.0, no stability guarantees.

0.9.3 is the pure-Tycho checkpoint. The remaining vendored C codecs are
replaced by Tycho implementations, DEFLATE/gzip are decoded with dynamic
Huffman in pure Tycho, and the language gains the `[v; n]` ArrRep literal and
generic `vector[$N]` widths. This is capability parity, not API parity: Tycho
keeps its value semantics, implicit arenas and `Result` model, so Odin code
does not compile unchanged.

## Core library

- **Compression, in pure Tycho** — XZ/LZMA2 and bzip2, and DEFLATE/gzip with
  dynamic Huffman. The vendored PPMd and PKZIP C codecs are removed in favour
  of pure-Tycho replacements, so no new codec needs a C shim.
- **Images and encoding** — PNG, JPEG and BNG handling in pure Tycho, plus
  `core:image.resize` to resample RGBA to any size.
- **Network and text** — x509 support, HTTP, and a native regex engine, with
  additions to `core:math` and `core:strings`.
- **Faster CRC32** — `hash.crc32` runs at memory speed (64 MB: 398 ms -> 5 ms;
  arm64 CRC32 instructions, slicing-by-8 elsewhere), also over `bytes` and in
  chunks via `crc32_update`.

## Language and compiler

- **ArrRep literal** — `[v; n]` builds an array of `n` copies of `v`, and
  generic `vector[$N]` now counts widths beyond the fixed forms.
- **Bounds and copy elision** — the compiler elides more redundant bounds
  checks and copies, cutting both compile time and the generated code for
  array-heavy programs.

## Platforms

Prebuilt archives are attached for **Linux x86-64** and **Windows x86-64**
(mingw-w64). The **macOS arm64** archive is built natively on Apple Silicon
and is **not attached yet** (pending); it will be uploaded separately once
built there. It is not a cross-compiled binary.

**Android** and **iOS** remain compiler target gates, not end-user platforms
in 0.9.3: `make android-check` and `make ios-check` build and run
dependency-free corelib tests for those targets; no app archive, APK, Xcode
project, JNI binding or signed-device run is shipped.

## Known limitations

- C-to-Tycho callbacks accept named functions only. Callback parameters and
  results are limited to scalars, `ptr` and `void`; closures and function
  values are rejected.
- `mem`, `relative`, runtime `reflect`, raw `sys`, `c`, `odin`, `rexcode`, SIMD
  intrinsics and `slice` remain explicit non-goals.
- Tycho is pre-1.0. The language surface and corelib API may change before 1.0.

Prebuilt archives and checksums are attached to this release.
