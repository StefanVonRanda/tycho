# Feature map

Every user-visible feature, where to reach it, and the committed check
that proves it. Corelib rows are generated from
[reference/corelib.md](reference/corelib.md) package bullets and
`corelib/test/`; `corelib/run.sh` has no per-package filter, so a single
package's proof is its test program run against its golden:
`./tychoc1 corelib/test/<pkg>/main.ty -o /tmp/fm && /tmp/fm` compared
with `corelib/test/<pkg>.out` (the whole lane is `make corelib`).

## Compiler and language

| Feature | Reach it | Proof |
|---|---|---|
| Lexing / parsing | `compiler/lex`, `compiler/parse` | `make parse-check` legs 1–2 |
| Name resolution | `compiler/types` (`--resolve`) | `make parse-check` legs 6, 7 |
| Type checking, generics, const sizes | `compiler/types` (`--typecheck`), `[$N]T` / `vector[$N]T` | `tests/const_generic_size.ty` |
| C emission, bounds-elision hoist | `compiler/emit` (`--emit-c`) | `make elision-diff` (toggle sanity + corpus) |
| UFCS-safe elision after `xs.push(9)` | `compiler/emit/emit_elide.ty` scans | `tests/arrrep_ufcs_elision.ty` |
| ArrRep `[v; N]` count cap | `compiler/types/tcheck.ty` | `tests/reject/arrrep_count_cap.ty` |
| Reject classification ledger | `scripts/classify_rejects.py` → `compiler/reject_class.tsv` | `make parse-check` reject-sites leg |
| Bootstrap / fixpoint | `bootstrap/tycho_compiler.c`, `make tychoc1` | `make bootstrap-check`, `make fixpoint-check` |
| Import boundaries (compiler packages) | `compiler/imports.expected` | `make import-check` |
| Borrow / move-on-last-use | `compiler/emit/emit_elide.ty` | `tests/ro_borrow.ty`, `tests/ro_borrow_push.sh` |
| Vectors / swizzles | `vector[N]T` in `compiler/types` | `tests/vector_type.ty`, `tests/swizzle.ty` |
| Turing-complete dogfoods (Scheme, raytrace) | `tools/`, `examples/` | `make test`, `make raytrace` |

## Corelib packages

| Feature | Reach it (import + entry points) | Proof |
|---|---|---|
| generic utilities over any element type `[T]`: `contains`, `index_of` | `core:arrays` — `contains`, `index_of`, `count` | `make corelib` → [corelib/test/arrays/](../corelib/test/arrays/main.ty) |
| DER/BER TLV for certificates, keys and protocol blobs | `core:asn1` — `universal`, `sequence`, `set` | `make corelib` → [corelib/test/asn1/](../corelib/test/asn1/main.ty) |
| RFC 4648 Base32 (`A-Z2-7`): `encode` (padded) and | `core:base32` — `encode`, `encode_no_pad`, `decode` | `make corelib` → [corelib/test/base32/](../corelib/test/base32/main.ty) |
| Base64 (RFC 4648) `encode`/`decode`, plus `encode_url` (URL-safe | `core:base64` — `encode`, `decode`, `encode_url` | `make corelib` → [corelib/test/base64/](../corelib/test/base64/main.ty) |
| arbitrary-precision integers in pure Tycho (sign + base-10⁹ limb array) | `core:bignum` — `from_int`, `from_str`, `to_str` | `make corelib` → [corelib/test/bignum/](../corelib/test/bignum/main.ty) |
| fixed-width bit operations: `rotl32`/`rotr32`/`rotl64`/`rotr64` | `core:bits` — `rotl32`, `rotr32`, `rotl64` | `make corelib` → [corelib/test/bits/](../corelib/test/bits/main.ty) |
| a mutable binary buffer: `new`, `size`, `write` (string) | `core:buffer` — `new`, `size`, `write` | `make corelib` → [corelib/test/buffer/](../corelib/test/buffer/main.ty) |
| an in-memory reader/writer for parsers and small protocols | `core:bufio` — `peek`, `read_byte`, `unread` | `make corelib` → [corelib/test/bufio/](../corelib/test/bufio/main.ty) |
| CBOR (RFC 8949) encode/decode | `core:cbor` — see catalogue | `make corelib` → [corelib/test/cbor/](../corelib/test/cbor/main.ty) |
| byte/char classification & conversion over int byte values (what | `core:char` — `chr`, `is_digit`, `is_alpha` | `make corelib` → [corelib/test/char/](../corelib/test/char/main.ty) |
| command-line argument parsing, pure string math | `core:cli` — `a`, `b`, `c` | `make corelib` → [corelib/test/cli/](../corelib/test/cli/main.ty) |
| a float `Complex{re, im}`: `make`, `add`, `sub`, `neg` | `core:complex` — `make`, `add`, `sub` | `make corelib` → [corelib/test/complex/](../corelib/test/complex/main.ty) |
| pure-Tycho RFC 1951 DEFLATE, RFC 1952 gzip, and RFC 1950 zlib | `core:compress` — `zlib`, `deflate_chunk`, `deflate_finish` | `make corelib` → [corelib/test/compress/](../corelib/test/compress/main.ty) |
| value-semantics data structures that arrays and maps do not cover | `core:container` — `deque_push_front`, `deque_push_back`, `deque_pop_front` | `make corelib` → [corelib/test/container/](../corelib/test/container/main.ty) |
| the security-grade module, a C-shim over OpenSSL `libcrypto` (see | `core:crypto` — `libcrypto`, `sha256`, `md5` | `make corelib` → [corelib/test/crypto/](../corelib/test/crypto/main.ty) |
| an RFC 4180 CSV parser + serializer | `core:csv` — `abcd`, `parse`, `stringify` | `make corelib` → [corelib/test/csv/](../corelib/test/csv/main.ty) |
| civil (proleptic Gregorian) calendar math over UNIX timestamps, all | `core:datetime` — `year`, `month`, `day` | `make corelib` → [corelib/test/datetime/](../corelib/test/datetime/main.ty) |
| diagnostics: `assert(cond, msg)` aborts with `debug: <msg>` | `core:debug` — see catalogue | `make corelib` → [corelib/test/debug/](../corelib/test/debug/main.ty) |
| arbitrary-precision base-10 fixed point, composed on `core:bignum` (a… | `core:decimal` — `from_int`, `from_str`, `to_str` | `make corelib` → [corelib/test/decimal/](../corelib/test/decimal/main.ty) |
| line diff: `lines(a, b) -> [Op]` where `Op` is `Same` | `core:diff` — see catalogue | `make corelib` → [corelib/test/diff/](../corelib/test/diff/main.ty) |
| shared-library loading and typed C function-pointer calls: | `core:dynlib` — `call_i32_0`, `call_i32_1`, `call_i32_2` | `make corelib` → [corelib/test/dynlib/](../corelib/test/dynlib/main.ty) |
| standard easing curves over `t` in `[0, 1]`: `linear`, quad | `core:ease` — `t`, `linear`, `in_quad` | `make corelib` → [corelib/test/ease/](../corelib/test/ease/main.ty) |
| byte-oriented edit distance: `levenshtein(a, b)` (two-row, O(min) | `core:edit` — see catalogue | `make corelib` → [corelib/test/edit/](../corelib/test/edit/main.ty) |
| width-checked reads and fresh writes for binary framing | `core:endian` — `get_u16_le`, `get_u16_be`, `get_u32_le` | `make corelib` → [corelib/test/endian/](../corelib/test/endian/main.ty) |
| HTML entity text: `decode(s)` handles the common HTML4 named | `core:entity` — see catalogue | `make corelib` → [corelib/test/entity/](../corelib/test/entity/main.ty) |
| the host's lexical paths, for paths that come from or go to | `core:filepath` — `is_abs`, `volume`, `split_volume` | `make corelib` → [corelib/test/filepath/](../corelib/test/filepath/main.ty) |
| signed Q16.16 fixed point (`Fixed`): `from_int`, `from_float` | `core:fixed` — `from_int`, `from_float`, `as_float` | `make corelib` → [corelib/test/fixed/](../corelib/test/fixed/main.ty) |
| pure-Tycho IEEE-754 float helpers (scalar `min`/`max`/`clamp`/`sign`… | `core:fmath` — `min`, `max`, `clamp` | `make corelib` → [corelib/test/fmath/](../corelib/test/fmath/main.ty) |
| width-aware formatting over `core:strings`: `format_int(n, width | `core:fmt` — `pad_left`, `pad_right` | `make corelib` → [corelib/test/fmt/](../corelib/test/fmt/main.ty) |
| pure-Tycho TrueType reader and scanline rasterizer for untrusted | `core:font` — `loca`, `units_per_em`, `ascender` | `make corelib` → [corelib/test/font/](../corelib/test/font/main.ty) |
| an SDL3-backed window, 2D renderer and stream-audio shim | `core:gfx` — `begin`, `draw_fb`, `draw_lines` | `make corelib` → [corelib/test/gfx/](../corelib/test/gfx/main.ty) |
| a pure software 3D camera, mesh and flat-shaded triangle | `core:gfx3d` — `look_at`, `project`, `draw_tri` | `make corelib` → [corelib/test/gfx3d/](../corelib/test/gfx3d/main.ty) |
| an SDL_GPU backend | `core:gfxgpu` — `gfxgpu_close` | `tests/gfxgpu_sim.sh` (headless `TYCHO_GPU_SIM=1`); `make shadercross` builds its translator |
| shell-style wildcard matching | `core:glob` — `matches_path` | `make corelib` → [corelib/test/glob/](../corelib/test/glob/main.ty) |
| non-cryptographic hashes for hash tables / checksums / dedup | `core:hash` — `fnv1a_32`, `djb2`, `sdbm` | `make corelib` → [corelib/test/hash/](../corelib/test/hash/main.ty) |
| hexadecimal `encode` (lowercase) / `encode_upper` / `decode`, two… | `core:hex` — `encode`, `encode_upper`, `decode` | `make corelib` → [corelib/test/hex/](../corelib/test/hex/main.ty) |
| a pure-Tycho HTTP/1.1 client over `core:net` and `core:tls` | `core:http` — `libcurl`, `post`, `post_bytes` | `make corelib` → [corelib/test/http/](../corelib/test/http/main.ty) |
| a minimal HTTP/1.1 server toolkit over `core:net` (no external | `core:httpd` — `read_request`, `read`, `have` | `make corelib` → [corelib/test/httpd/](../corelib/test/httpd/main.ty) |
| HxA 3D asset interchange, format v3 | `core:hxa` — `meta_text`, `meta_i64`, `meta_f64` | `make corelib` → [corelib/test/hxa/](../corelib/test/hxa/main.ty) |
| GNU gettext MO catalogs | `core:i18n` — `parse_qm_from_bytes`, `en`, `de` | `make corelib` → [corelib/test/i18n/](../corelib/test/i18n/main.ty) |
| pure-Tycho PNG, baseline JPEG, BNG, and resize codecs (no | `core:image` — `decode`, `decode_bng`, `encode_bng` | `make corelib` → [corelib/test/image/](../corelib/test/image/main.ty) |
| an INI reader/writer: `Document` holds ordered `Section`s of | `core:ini` — `has`, `section_names`, `render` | `make corelib` → [corelib/test/ini/](../corelib/test/ini/main.ty) |
| hash-consing / interning: canonical storage of values keyed by a… | `core:intern` — `k`, `v`, `string` | `make corelib` → [corelib/test/intern/](../corelib/test/intern/main.ty) |
| filesystem helpers over the `read_file`/`write_file`/`list_dir`… | `core:io` — `read_file`, `write_file`, `list_dir` | `make corelib` → [corelib/test/io/](../corelib/test/io/main.ty) |
| generic higher-order helpers over any `[T]`, each taking a `fn`/closure: | `core:iter` — `fn`, `map`, `filter` | `make corelib` → [corelib/test/iter/](../corelib/test/iter/main.ty) |
| a recursive-descent JSON parser + serializer | `core:json` — `err_reason`, `err_offset`, `err_str` | `make corelib` → [corelib/test/json/](../corelib/test/json/main.ty) |
| vectors and 4×4 matrices | `core:linalg` — `vec2f`, `vec3f`, `vec4f` | `make corelib` → [corelib/test/linalg/](../corelib/test/linalg/main.ty) |
| a leveled logger, state threaded like `core:rand`'s: | `core:log` — `to_stderr`, `debug` | `make corelib` → [corelib/test/log/](../corelib/test/log/main.ty) |
| a pure LZ4 block codec, no external library and no `deps` | `core:lz4` — see catalogue | `make corelib` → [corelib/test/lz4/](../corelib/test/lz4/main.ty) |
| a pragmatic Markdown → HTML renderer in pure Tycho | `core:markdown` — `code` | `make corelib` → [corelib/test/markdown/](../corelib/test/markdown/main.ty) |
| `min`/`max`/`clamp(x, lo, hi)` are generic over any comparable type | `core:math` — `min`, `max`, `abs` | `make corelib` → [corelib/test/math/](../corelib/test/math/main.ty) |
| the MD5 message-digest (RFC 1321): `hex(s)` (32-char lowercase digest)… | `core:md5` — see catalogue | `make corelib` → [corelib/test/md5/](../corelib/test/md5/main.ty) |
| readiness polling and completion loops | `core:nbio` — `loop_new`, `loop_free`, `loop_add` | `make corelib` → [corelib/test/nbio/](../corelib/test/nbio/main.ty) |
| TCP/UDP sockets over a libc-only FFI shim (POSIX sockets; no `deps` | `core:net` — `read`, `write`, `connect` | `make corelib` → [corelib/test/net/](../corelib/test/net/main.ty) |
| deterministic value noise: `value1(x, seed)` | `core:noise` — `fbm2`, `fbm3` | `make corelib` → [corelib/test/noise/](../corelib/test/noise/main.ty) |
| `exe_path() -> Option(string)` is the running program's own file… | `core:os` — `cmd`, `system`, `run` | `make corelib` → [corelib/test/os/](../corelib/test/os/main.ty) |
| POSIX path utilities (separator `/`) | `core:path` — `base`, `dir`, `ext` | `make corelib` → [corelib/test/path/](../corelib/test/path/main.ty) |
| RFC 7468-style PEM blocks | `core:pem` — see catalogue | `make corelib` → [corelib/test/pem/](../corelib/test/pem/main.ty) |
| a generational node pool for pointer-shaped data (graphs, trees | `core:pool` — `pool`, `get_typed`, `set_typed` | `make corelib` → [corelib/test/pool/](../corelib/test/pool/main.ty) |
| manual instrumentation plus deterministic sampling and trace | `core:prof` — `finished`, `elapsed_ns`, `total_ns` | `make corelib` → [corelib/test/prof/](../corelib/test/prof/main.ty) |
| deterministic xorshift32 (not cryptographic) | `core:rand` — `seed`, `next`, `below` | `make corelib` → [corelib/test/rand/](../corelib/test/rand/main.ty) |
| pure-Tycho raster image codecs, BMP, QOI and TGA, with no | `core:raster` — `bytes`, `encode_bmp`, `decode_bmp` | `make corelib` → [corelib/test/raster/](../corelib/test/raster/main.ty) |
| POSIX extended regular expressions (ERE) over libc | `core:regex` — `ok`, `is_null`, `is_match` | `make corelib` → [corelib/test/regex/](../corelib/test/regex/main.ty) |
| the `Result` / `Option` collapses, generic over `$T` and `$E`: | `core:result` — `expect`, `unwrap_or`, `or_return` | `make corelib` → [corelib/test/result/](../corelib/test/result/main.ty) |
| a positioned byte scanner for hand-written parsers | `core:scanner` — `pos`, `line`, `col` | `make corelib` → [corelib/test/scanner/](../corelib/test/scanner/main.ty) |
| the SHA-256 hash (FIPS 180-4): `hex(s)` (64-char lowercase digest) and | `core:sha256` — `hex`, `digest` | `make corelib` → [corelib/test/sha256/](../corelib/test/sha256/main.ty) |
| clean shutdown on SIGTERM/SIGINT, and nothing else: a libc-only shim | `core:signal` — `false`, `on_shutdown` | `make corelib` → [corelib/test/signal/](../corelib/test/signal/main.ty) |
| `argsort(keys)` / `argsort_desc(keys)`: return the index permutation… | `core:sort` — `asc`, `desc`, `argsort` | `make corelib` → [corelib/test/sort/](../corelib/test/sort/main.ty) |
| a thin wrapper over libsqlite3, bound directly (no | `core:sqlite` — `exec` | `make corelib` → [corelib/test/sqlite/](../corelib/test/sqlite/main.ty) |
| `to_upper`, `to_lower`, `starts_with`, `ends_with`, `contains` | `core:strings` — `to_upper`, `to_lower`, `starts_with` | `make corelib` → [corelib/test/strings/](../corelib/test/strings/main.ty) |
| pthreads/Win32 primitives and C11 atomics, for state shared by | `core:sync` — `spawn`, `ptr`, `atomic_int_free` | `make corelib` → [corelib/test/sync/](../corelib/test/sync/main.ty) |
| ASCII tables | `core:table` — see catalogue | `make corelib` → [corelib/test/table/](../corelib/test/table/main.ty) |
| ANSI output and terminal state | `core:terminal` — `reset`, `bold`, `dim` | `make corelib` → [corelib/test/terminal/](../corelib/test/terminal/main.ty) |
| a unit-test framework, state threaded like `core:rand`'s: | `core:testing` — see catalogue | `make corelib` → [corelib/test/testing/](../corelib/test/testing/main.ty) |
| Lua-style patterns translated to POSIX ERE over `core:regex` | `core:textmatch` — see catalogue | `make corelib` → [corelib/test/textmatch/](../corelib/test/textmatch/main.ty) |
| the OS-thread facts, thread-local storage and deterministic parallel helpers | `core:thread` — `spawn`, `wait`, `par_map_ws` | `make corelib` → [corelib/test/thread_ws/](../corelib/test/thread_ws/main.ty) |
| wraps the `clock()` (monotonic ns) and `now()` (UNIX seconds) builtins | `core:time` — `elapsed_us`, `elapsed_ms`, `ns_to_us` | `make corelib` → [corelib/test/time/](../corelib/test/time/main.ty) |
| a TLS 1.2/1.3 client over OpenSSL (`deps: openssl`) | `core:tls` — `write`, `read`, `close_conn` | `make corelib` → [corelib/test/tls/](../corelib/test/tls/main.ty) |
| a TOML v1.0-subset parser: `parse(s) -> Result(Value, string)` | `core:toml` — `get` | `make corelib` → [corelib/test/toml/](../corelib/test/toml/main.ty) |
| IANA TZif (RFC 8536) zones | `core:tz` — see catalogue | `make corelib` → [corelib/test/tz/](../corelib/test/tz/main.ty) |
| case mapping/folding, normalization, segmentation and UCD | `core:unicode` — `to_upper_char`, `to_lower_char`, `to_casefold_char` | `make corelib` → [corelib/test/unicode/](../corelib/test/unicode/main.ty) |
| URL percent-encoding (RFC 3986) | `core:url` — `encode`, `encodeURIComponent`, `encode_form` | `make corelib` → [corelib/test/url/](../corelib/test/url/main.ty) |
| UTF-16 with surrogate pairs and BOM handling: | `core:utf16` — see catalogue | `make corelib` → [corelib/test/utf16/](../corelib/test/utf16/main.ty) |
| Unicode validation and codepoint iteration over byte strings: | `core:utf8` — see catalogue | `make corelib` → [corelib/test/utf8/](../corelib/test/utf8/main.ty) |
| version-4 UUIDs (RFC 4122) plus the nil UUID and helpers | `core:uuid` — `new`, `is_valid`, `version` | `make corelib` → [corelib/test/uuid/](../corelib/test/uuid/main.ty) |
| LEB128: `put_u64` and `get_u64` (value plus bytes consumed) | `core:varint` — `put_u64`, `get_u64`, `put_i64` | `make corelib` → [corelib/test/varint/](../corelib/test/varint/main.ty) |
| pure-Tycho X.509 DER/PEM parser and RSA/ECDSA verifier (no | `core:x509` — `parse_pem`, `parse_der`, `subject` | `make corelib` → [corelib/test/x509/](../corelib/test/x509/main.ty) |
| a self-contained XML parser and serializer | `core:xml` — `tag`, `attrs`, `children` | `make corelib` → [corelib/test/xml/](../corelib/test/xml/main.ty) |
| pure-Tycho xz container compression (LZMA2, CRC32/CRC64/SHA-256 | `core:xz` — `compress`, `decompress` | `make corelib` → [corelib/test/xz/](../corelib/test/xz/main.ty) |
| a ZIP archive reader and writer over core:compress's raw | `core:zip` — see catalogue | `make corelib` → [corelib/test/zip/](../corelib/test/zip/main.ty) |
