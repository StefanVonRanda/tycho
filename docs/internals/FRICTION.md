# FRICTION

The defect log: one entry per place the language, corelib or gates fought back
while writing a real program. A blocker earns a plan instead; this file holds
what did not block.

**Closed entries keep only their heading and their pins.** The narrative of how
each was found and fixed is in git; the last full text is
`git show ba952872:docs/internals/FRICTION.md`. Code comments cite entries by
number (`FRICTION 104`), so a number is never reused or removed.

**Every closed entry carries `> Pinned-by: <shell command>`.** `make
friction-check` (`scripts/friction_check.py`) runs every pin, deduped, and names
the entry whose fix stopped holding; `make friction-check-light` runs only the
grep/`test -f` pins. An entry counts as closed when its heading says FIXED,
CLOSED, GATED, PINNED or DOCUMENTED, or it carries a pin. Write
`> Pinned-by: none -- <reason>` when nothing can assert the claim; an entry with
no pin at all is reported, not failed.

**Anchor new citations.** Write `path@SYMBOL` for a definition or `path:N@token`
for a line; `scripts/check_citations.py` checks both. A bare `path:N` only gets a
bounds check, and it drifts as soon as anything is inserted above it.

## Open

## Closed

### 91. `make ci`'s wall clock moves ~2x between runs, so a speedup cannot be read off two totals — **CLOSED 2026-12-10**

> Pinned-by: python3 scripts/ci_timing_diff.py --selfcheck

The ~2x swing between back-to-back sweeps (`corelib` 379 s -> 168 s while
`fuzz-leak` stayed flat) is machine state; its cause was not investigated
(that needs pinned frequency, a dropped page cache and an idle box), and
was not required to close this. What changed is the measuring habit the
entry itself prescribed: on a fingerprint-valid run `scripts/ci.sh` now
appends the sweep's per-step timings to the durable local
`build/ci-timing-history.tsv` and prints `scripts/ci_timing_diff.py`'s
per-lane diff against the previous recorded snapshot, so two versions are
compared back to back in one session. A per-lane figure not measured that
way remains an observation, not a measurement.

### 281. Passing two disjoint struct fields to two `inout` parameters was rejected as overlapping mutable access — **FIXED 2026-12-10** (found in Urani)

> Pinned-by: test -f tests/inout_disjoint_fields.ty

`_alias_check` (`compiler/types/zsema.ty@_alias_check`) compared only `_place_root`, so passing `&pt.corners` and `&pt.morph` (two disjoint fields of one struct) to two `inout` parameters was rejected as overlapping mutable access. `_place_path` and `_path_overlaps` now compare the leading typed struct-field path from the root variable (stopping before any index or non-struct lane projection such as vector `.x`/`.r`), allowing disjoint fields while still rejecting whole/field, parent/child, same-array-field indexed, and vector/array lane overlaps.

### 280. Read-only borrows from `inout` structs copied whenever any unrelated field was mutated — **FIXED 2026-12-09** (found in Urani)

> Pinned-by: sh scripts/copy_report_check.sh

`_ro_borrow` (`compiler/emit/emit_elide.ty@_ro_borrow`) checked whether the
source's root variable was written anywhere later in the block, so mutating
`m.voices[i]`, `vm.sp`, or `ents.gaze_at[i]` forced deep copies of read-only
bindings from `m.sounds[si]`, `vm.p.code`, and `ents.pos[i]`. `_rb_fpath` and
`_rb_overlaps` now track the leading `.field` projection from the root (stopping
at any index), allowing borrows when later stores, deletes, `&` addresses, and
mutating builtins touch only disjoint fields while still copying on same-field,
parent, or whole-root mutations.

### 97. 34 of the compiler's 335 diagnostics have no pinned wording — **CLOSED 2026-12-06**

> Pinned-by: python3 scripts/diag_pins.py

Reject fixtures assert that a program fails, but an `# expect:` line pinning
*why* is optional. `tests/diag/` pins messages byte-exact. Measured 2026-09-19,
the two together covered 301 of the 335 distinct prose diagnostics the compiler
could build. The method: any 18-character run of the message found in the
pinned corpus. Prefix matching undercounts, because messages are built by
concatenation. The package-private refusal was the first gap closed.

Deleting the archived C compiler orphaned the measuring tool with it, so the
first act of closing was to re-base the method on the live sources.
`scripts/diag_pins.py` enumerates every `_bad`/`_cerr`/`_err` message and
every `die` whose text carries `: error: ` (a source diagnostic; a `tychoc: `
die is CLI or I/O, not one) under `compiler/`, and applies the same
18-character runs. The live tree has **386 distinct diagnostics; 319 are pinned
by the corpus**. Of the 67 that are not, 63 are `compiler/emit/` invariant
guards: `types/` refuses the program first with its own pinned wording,
measured for push, keys, `is`, `delete`, `soa`, `or_return`, `parallel` and
struct cycles. The other 4 are pinned by a shorter run or by
`tests/expression_scale.sh`. Both groups are excused in the script, which fails
on anything else and on a stale excuse.

The reachable gaps the re-measurement found are now pinned:

- eight flat rejects and eleven package rejects produced a diagnostic and
  carried no `# expect:` line at all; the eight plus `map_get_default_type`
  move `tests/run.sh`'s flat count 686 -> 695;
- `Some(1) == None` and `opt == None` pin "comparison needs concrete operand
  types" (three fixtures);
- `m.get(k, default)` with the wrong default type pins "map default must be...";
- a closure and a variadic function passed as C callbacks are pinned byte-exact
  in `tests/diag/` (`callback_closure`, `callback_variadic`) -- `types/` does
  not model the C ABI, so `--typecheck` accepts them and they cannot enter the
  reject corpus;
- the handle destructor returning bytes or a scalar array pins its refusal in
  the two `tests/reject/pkg/handle_free_*` fixtures.

A new user-facing diagnostic in `compiler/types/` without a fixture now fails
the pin; so does an excuse that no longer matches.

Re-pinned 2026-12-10: the fixed-array `const` element diagnostic arrived with
const fixed arrays and no fixture; `tests/diag/const_fixed_array_elem` pins it
byte-exact. Re-measured: 396 distinct diagnostics, 327 pinned, 4 excused, 65
emit-phase guards.

### 274. A long-lived arena grew without bound when a program kept replacing what it held — **CLOSED 2026-12-09** (found in Urani)

> Pinned-by: sh tests/field_replace_scale.sh
> Pinned-by: sh tests/arrays_truncate_scale.sh
> Pinned-by: sh tests/field_string_recycle_scale.sh

A game engine holds its session in one function's arena and mutates it through
`inout` every frame. Replacing a field (`s.args = []int`, `s.list = make()`),
copying a struct of arrays over another (`s.a = s.b`) and a VM refilling freed
slots with objects of other sizes grew that arena ~1 MB/s, freed only at exit.

Two causes, both fixed:

- **The emitter never recycled a field's displaced value.** A store through a
  plain place was `lc = tmp`; only element and subscript stores recycled.
  `emit_stmt.ty@_store_fresh` now recycles the old value into the place's owner
  when the RHS cannot share its buffers (it does not read the target's root, or
  is a disjoint place, which is deep-copied), and initially only for values with
  no string anywhere (`emit_stmt.ty@_plain_heap`): a local read from a string
  place shares its bytes, and recycling them corrupted the compiler itself
  (`sa := cs.arena; cs.arena = x; cs.arena = sa`). Swept under ASAN after: the
  self-compile, every `tests/*.ty`, every corelib test and Urani, no errors.
- **The runtime dropped recycled large chunks.** Chunks of 128 B and up went to
  one best-fit list capped at 32 nodes, and past the cap they were dropped. They
  now go to `lbkt`: four classes per power of two, uncapped, best fit in the
  request's own class over a bounded few, then the next classes up. Best fit,
  not first fit: with sizes cycling upward, first fit let small requests take
  the larger chunks, and the largest requests bumped every time.

The probe (an array field re-made, a struct of arrays re-made and copied, sizes
varying) went from 1 KB an iteration to flat: 361 against 1438 OS blocks for 20k
against 80k iterations before, the same count after.

**Closed 2026-12-06, both residuals.** A replaced field that holds strings now
recycles: `_plain_heap` admits `string`, `[string]` and composites of those.
Making that sound took three alias holes, each reachable only once a string
buffer was actually freed:

- **A same-arena string bind shared the bytes.** `x := y` retained `y`'s buffer,
  so a later store to `y` freed it under `x`. `emit_scope.ty@_shares` now retains
  only enums (immutable); the self-inflicted shape was
  `sa := cs.arena; cs.arena = x; cs.arena = sa`.
- **A move trusted a READ count.** `x := y`, `push(xs, y)` and a sink argument
  hand `y`'s buffer on, but `_creads_b` ignores an assignment's LHS, so
  `x := y; y = ...` recycled the buffer `x` had just been given. `_canmove`,
  `_canmove_sink` and `_canmove_push` now also require the body to write the
  moved-from name nowhere (`emit_elide.ty@_cwrites_b`).
- **A bare-name array store reclaimed only the spine.** A local `[string]`
  resliced onto itself kept every replaced element alive, and an `inout`
  parameter kept the whole window; the store now deep-recycles a fresh
  plain-heap array through its owner, and `_plain_heap` admits arrays of
  composites (`emit_stmt.ty`; pinned by `field_string_recycle_scale.sh`).
- **A value heap parameter is a borrow.** The caller may pass the very field the
  callee replaces -- the compiler calls `_veclit(cs, k, cs.want)`, which stores
  `cs.want` -- so recycling freed the buffer the `vt` parameter still read, and
  its reclaimed length header made the return type empty ("no C type for ''").
  A string-bearing store now recycles only through a caller-owned (`_ina_`)
  place and only in a function with no value heap parameter
  (`emit_stmt.ty@_val_heap_param`); non-string values keep their previous reach.
  That guard indexed `cs.fds` with `cs.cf`, which is the current FILE index, so
  a file whose `fds[file]` took a heap parameter disabled recycling for every
  store in it; it now reads `C.cfi` (measured in entry 277).

A slice RHS counts as fresh in `_store_fresh`, so `o.lines = o.lines[n:]`
recycles the displaced window; that path was also copying an array slice TWICE
and leaking the inner copy (`emit_elide.ty@_rhs3`). Two runtime defects sat
underneath: `arena_recycle`
compared the caller's logical size with the 16-byte free-list node before
rounding, so every string of six bytes or fewer (`8 + len + 1` = 9..15 in a
16-byte chunk) was dropped -- it now rounds first, still refusing an 8-byte
chunk; and a discarded `pop(xs)` deep-copied the element out before recycling
its slot -- it now releases a `[string]` slot in place
(`tycho_arr_str_pop_drop`) and recycles a heap composite. The language side has
`core:arrays.truncate(xs, n)` and `clear(xs)`, built on that discarded pop, so a
`[string]` window shrinks in place without the hand-written loop.

Measured: `arrays_truncate_scale.sh` and `field_string_recycle_scale.sh` each
hold 2 OS blocks at 20k and at 80k under both compilers. The field probe
replaces a `string` field twice, a `[string]` field, and reslices that field
every iteration, checking the aliased locals byte-for-byte;
`field_replace_scale.sh` still passes.

**Cost model documented** in [memory-model.md](../memory-model.md#assignment-and-overwrite-cost-model),
with `tychoc --copy-report` exposing copy/move/borrow/recycle decisions per site.
Inline temporaries in a push, including composite elements, are closed in entry 277.
The one-element 8-byte array class is gone:
a compact array block is a 16-byte header plus the payload, so `arena_recycle`
never sees an 8-byte array request (plan 3.1, commit `24004f50`).

**Reproduced 2026-12-06, in Urani's frame loop.** Its console scrollback is one
`[string]` field trimmed with `o.lines = o.lines[n:]` once the 512-line cap
fills; the 16-NPC scene logs a skin line almost every frame, and the frame arena
went 221 -> 602 MB over a 600 s soak. Sliding the same window with element
writes (`o.lines[k] = o.lines[k + n]` -- recycled element overwrite) and popping
the tail holds it flat at 221.8 -> 223.1 MB. The reslice store no longer grows
the arena (the displaced array is recycled, pinned above), though it still
copies the window: element writes plus `arrays.truncate` avoid that copy and
remain the preferred shape.

### 277. An inline temporary in a push leaks its intermediate allocation — **CLOSED 2026-12-06** (found pinning 274)

> Pinned-by: sh tests/field_string_recycle_scale.sh

`push(xs, "line " + str(k))` evaluated the whole value in the array's OWN
arena (the push emitter moved it there so the value cannot dangle), and the
final string was adopted by `push_move`. The intermediates that expression
allocates -- the `str(k)` string and the concat input -- are dead the moment
the concat returns, but nothing recycled them: a `[string]` field pushed once
per iteration and resliced to a bounded window grew 6 OS blocks at 20k steps
and 21 at 80k. Binding the line first (`line := "line " + str(k)`;
`push(xs, line)`) builds it in the loop's reset-per-iteration scratch and is
flat, which was the workaround this entry used to prescribe.

A pushed value is often COPIED by the callee, so evaluating it in the owner
buys no elision at all: `tycho_arr_str_push` copies the bytes, the emitter
deep-copies a heap element it cannot move, and the SoA helper stores each field
by pointer. The push emitter now classifies such a value (`elscr` in
`emit_call.ty@_builtin`): a fresh (non-place) heap element whose owner is not
the innermost scratch is built -- intermediates and all -- in that scratch, the
move is refused, and the finished value is copied into the array's owner
(`_copy`, or the helper's own copy for `[string]`). That covers strings,
composites, tuples, nested arrays, maps, closures and SoA elements. Three
string shapes hold 2 OS blocks at 20k and at 80k under both compilers:
`"line " + str(k)` (6/21 before), `f"line {k}"` (6/21) and `tag(str(k))`
returning a concat (50/197). A composite `push(rs, R("a" + str(k)))` into a
`[R]` field or through an `inout [R]` parameter went 36/138 -> 2/2.

Closing the composite shape needed two leaks underneath it:

- **A generated array's growth dropped its old spine.**
  `tycho_arr_str_push` recycles the displaced buffer, but the generated
  `_push`, `_grow` and `_reserve` copied the elements into the new spine and
  overwrote `xs->data` without recycling the old one. A two-element array
  growing to four every iteration lost 16 bytes a step for as long as it ran;
  all three now `arena_recycle` the old spine after the element copy
  (`emit_support.ty`).
- **A bare-name array store reclaimed only the spine.** A local `[string]`
  resliced onto itself (`s = s[len(s) - 2:]`) recycled the descriptor's buffer
  but left every replaced element charged to the arena; a caller-owned `inout`
  parameter got no recycling at all. The store now applies the field rules to
  names too: a plain-heap array whose RHS is fresh (`_store_fresh`) deep-recycles
  the displaced value through its owner (`_recycle_call`), and `_plain_heap`
  admits arrays of composites so `[R]` qualifies (`emit_stmt.ty`).

Isolating the `[string]` leak also exposed a defect in the committed 274 guard,
recorded there: `_val_heap_param` read `cs.fds[cs.cf]`, but `cs.cf` is the
current FILE index, so it inspected whatever function sat at that slot.
`C.cfi` now carries the fds index of the function being emitted (commit
`9d5d8086`).

### 279. An extern `bytes`/array argument was evaluated twice — **FIXED 2026-12-06** (found in the Talos probe)

Passing a `bytes` or a `[T]` to an `extern` crossed the ABI's two halves as two
separate statement expressions, each binding the argument expression: one
`({ TychoArrInt _xa1 = mk(); ...TY_ADATA(...); })` and one
`({ TychoArrInt _xa1b = mk(); TY_ALEN(...); })`. A side-effecting producer ran
twice, so the pointer and length could describe different buffers.
`emit_call.ty@_call_with_types` binds the value once in the call's prologue and
reads both halves from that binding. The FFI fixture passes a counting producer
through the real C shim and asserts exactly one call, so the test fails on the
old compiler with `once=2/60`.

> Pinned-by: sh tests/ffi/run.sh

### 275. ~~`TYCHO_ARENA_STATS` could not say who holds memory now, and its arena counts did not add up without a leak~~ — **CLOSED 2026-12-01**

> Pinned-by: sh tests/arena_stats_report.sh

### 276. ~~A runtime edit did not rebuild the compiler that embeds it~~ — **CLOSED 2026-12-01**

> Pinned-by: grep -qF 'tychoc1: bootstrap-tychoc $(TYCHOC1_SRC) $(RUNTIME)' Makefile

### 1. ~~The one-shot digest is what the language makes natural~~ — **DOWNGRADED 2026-08-18: `core:sha256` streams now**

### 2. ~~The wrong `string` compiles silently, and there is no wrong-looking output~~ — **the mechanism did not reproduce, 2026-08-10**

### 3. ~~`compress.decompress` cannot distinguish empty from corrupt~~ — **CLOSED 2026-08-10**

> Pinned-by: test -f corelib/test/compress/main.ty
> Pinned-by: make corelib

### 3. ~~`compress.decompress` cannot distinguish empty from corrupt~~ — **CLOSED 2026-08-18, by probe**

> Pinned-by: test -f corelib/compress/deflate.ty
> Pinned-by: make corelib

### 4. ~~`strings.parse_int` fails open, so no format parser can use it~~ — **ALREADY FIXED; the last duplicate is gone 2026-08-10**

> Pinned-by: test -f corelib/test/strings/main.ty
> Pinned-by: make corelib

### ~~4. `strings.parse_int` fails open, so no format parser can use it~~ — **the strict counterpart EXISTS and the ask is paid; one caller was still fail-open and is fixed. Verdict 2026-08-14**

> Pinned-by: test -f corelib/strings/strings.ty
> Pinned-by: make corelib

### ~~5. `bytes` slices clamp, so a slice is not a bounds check~~ — **REPRODUCES, and the clamp is DELIBERATE; the entry's own residual ask was already paid. Verdict recorded 2026-08-13**

### 5. ~~`bytes` slices clamp, so a slice is not a bounds check~~ — **CLOSED 2026-08-18: deliberate, and PINNED**

> Pinned-by: test -f tests/bytes_slice_clamp.ty
> Pinned-by: make test

### ~~6. There is no `eprintln`, and the missing channel removed a feature~~ — **the channel was never missing; `eprint` has shipped since 2026-06-14, 2026-08-11**

> Pinned-by: grep -q '"eprintln"' surface.lock

### ~~7. gzip byte-determinism is real, undocumented, and load-bearing~~ — **entry was right; the guarantee is now written down, 2026-08-11**

> Pinned-by: test -f corelib/compress/deflate.ty
> Pinned-by: make corelib

### 8. ~~mtime is captured faithfully and cannot be restored~~ — CLOSED 2026-08-11 in `core:io`

> Pinned-by: test -f corelib/io/io_shim.c
> Pinned-by: make corelib

### 1. ~~`core:json` accepts input it cannot represent, three ways, and cannot report any of them~~ — **FIXED 2026-08-01, re-probed 2026-08-11**

> Pinned-by: test -f corelib/json/json.ty
> Pinned-by: make corelib

### 2. ~~`core:decimal` has no `div`, so the ordinary averaging query has no answer~~ — **CLOSED 2026-08-11 (fixed 2026-08-02)**

> Pinned-by: test -f corelib/decimal/decimal.ty
> Pinned-by: make corelib

### 3. ~~`core:sort` has no comparator-taking sort at all~~ — **CLOSED 2026-08-10**

> Pinned-by: test -f corelib/sort/sort.ty
> Pinned-by: make corelib

### 4. ~~`Result(void, E)` is not expressible, and a bare `or_return` is not a statement — one defect, three sightings~~ — **CLOSED 2026-08-09**

> Pinned-by: make test

### 5. ~~An enum cannot be asked which variant it is without binding a payload~~ — **FIXED 2026-08-11: the `is` operator**

> Pinned-by: test -f tests/enum_is.ty
> Pinned-by: make test

### 6. ~~Two error types cannot share an `or_return` chain~~ — **WRONG MECHANISM, corrected 2026-08-11; CLOSED by `result.map_err_with` the same day**

> Pinned-by: make test

### 7. ~~`core:iter` is unusable for a fallible pipeline stage~~ — **FIXED 2026-08-11**, both halves

> Pinned-by: test -f corelib/iter/iter.ty
> Pinned-by: make corelib

### 8. ~~`iter.try_map` has no `Result(void, E)` shape, and says so from inside corelib~~ — **CLOSED 2026-08-12: deliberate; re-probed 2026-08-13**

> Pinned-by: test -f corelib/iter/iter.ty
> Pinned-by: make corelib

### 9. ~~A `string` across the FFI truncates at its first NUL, silently~~ — **verdict upheld and gated 2026-08-12, re-probed 2026-08-13**

> Pinned-by: test -f tests/ffi/main.ty
> Pinned-by: make test

### 10. ~~A two-key comparator cannot be written inline, and the composition that replaces it is invisible~~ — **WITHDRAWN 2026-08-13**

### 10 (original, 2026-08-12). A two-key comparator cannot be written inline, and the composition that replaces it is invisible

### 11. ~~A first `--shim` C file must hand-declare `tycho_int`, because there is no header to include~~ — **WITHDRAWN 2026-08-13**

### 11. ~~A first `--shim` C file must hand-declare `tycho_int`, because there is no header to include~~ — **CLOSED 2026-08-18**

> Pinned-by: test -f corelib/os/os_shim.c
> Pinned-by: make corelib

### 12. ~~A `for` binding does not destructure a tuple, and a tuple is not indexable~~ — **all three halves reproduce; the rule stays and the MESSAGE was the defect, fixed 2026-08-13**

> Pinned-by: test -f tests/reject/for_two_binders.ty
> Pinned-by: make test

### 12. ~~A `for` binding does not destructure a tuple, and a tuple is not indexable~~ — **CLOSED 2026-08-18: deliberate, and both halves PINNED**

> Pinned-by: test -f tests/reject/for_two_binders.ty
> Pinned-by: make test

### 13. A package-qualified function was not a value, and the message said the name did not exist — FIXED

> Pinned-by: test -f tests/pkg/fnval/main.ty
> Pinned-by: make test

### 14. ~~`pass` exists and nobody reaches for it~~ — **CLOSED 2026-08-12 by placement**

> Pinned-by: make test

### 15. ~~`or_return` on a `Result(bool, E)` is a three-time papercut~~ — **CLOSED 2026-08-12; the entry's own reasoning was wrong**

> Pinned-by: test -f corelib/test/io/main.ty
> Pinned-by: make corelib

### 16. ~~`parallel for` did not capture a function value — the error escaped to `cc`~~ — **CLOSED 2026-08-12**

> Pinned-by: test -f tests/conc/parfor.ty
> Pinned-by: make test

### 17. `Item($A)` is rejected where `Item($T)` is accepted — **verdict: deliberate and permanent, now documented**

> Pinned-by: make test

### 18. ~~`(int, $T)` does not match a `(int, int)` argument~~ — **CLOSED 2026-08-12**

> Pinned-by: test -f tests/generic_channel.ty
> Pinned-by: make test

### 19. A generic struct's `[fn($T) -> $T]` field escaped to cc — **fixed**

> Pinned-by: test -f tests/generic_fn_array_field.ty
> Pinned-by: make test

### 20. `soa [S($T)]` escaped to cc — **fixed**

> Pinned-by: test -f tests/generic_soa_param.ty
> Pinned-by: make test

### 21. A lambda did not capture a method-call receiver — **fixed**

> Pinned-by: test -f tests/lambda_capture_qual.ty
> Pinned-by: make test

### 22. `str(float)` emitted text the program could not read back — **fixed**

> Pinned-by: test -f tests/float_roundtrip.ty
> Pinned-by: make test

### 23. `strings.parse_float` refused every subnormal — **fixed**

> Pinned-by: make format-diff

### 24. the `sink` consume diagnostic described a rule the compiler does not implement — **fixed**

> Pinned-by: test -f tests/reject/sink_consume_mentions.ty
> Pinned-by: make test

### 25. ~~a keyword used as a field or a variable does not say it is a keyword~~ — **CLOSED 2026-08-13**

> Pinned-by: test -f tests/reject/kw_as_field_name.ty
> Pinned-by: make test

### 26. ~~a foreign enum's variant in a `match` arm is refused as if it did not exist~~ — **FIXED 2026-08-13**

> Pinned-by: test -f tests/enum_bare_variant_local.ty
> Pinned-by: make test

### 27. ~~bounded parallelism over a graph read at runtime has exactly one expressible shape~~ — **WRONG, WITHDRAWN 2026-08-13**

### 28. ~~a struct field cannot name a type declared later in the same file~~ — **FIXED 2026-08-13**

> Pinned-by: test -f tests/reject/struct_mutual_by_value.ty
> Pinned-by: make test

### 29. ~~`cli.parse_spec`'s schema names must be UNDASHED, and getting it wrong is silent~~ — **FIXED 2026-08-13 (`c46952de`); the advisory `unknown()` residue closed 2026-08-14 by `cli.parse_checked`**

> Pinned-by: test -f corelib/cli/cli.ty
> Pinned-by: make corelib

### 30. ~~`[string] + [string]` is refused with a reason that is false~~ — **FIXED 2026-08-13 (`c46952de`), both sites**

> Pinned-by: make test

### 31. ~~A generic struct is constructed from its FIELDS, in field order, not from its type parameters~~ — **RECORDED, not proposed: this is the ordinary struct-literal rule applied to a generic**

### 32. ~~Mangled instantiation names reach the user~~ — **RECORDED, cosmetic; one pass over `type_name`/callee spelling, not a phase**

### 33. ~~`_` is an ordinary variable, not a discard — and it reads like one~~ — **the DIAGNOSTIC is fixed 2026-08-13; the language is unchanged and deliberately so**

> Pinned-by: test -f tests/reject/underscore_not_discard.ty
> Pinned-by: make test

### 34. ~~The obvious `parse_int` is the fail-open one, and the safe one is longer~~ — **RENAMED 2026-10-19: `parse_int` is strict; `parse_int_prefix` is the explicit lax form**

> Pinned-by: test -f corelib/test/strings/main.ty
> Pinned-by: make corelib
> Pinned-by: grep -q 'fn parse_int_prefix(s: string) -> int' corelib/strings/strings.ty
> Pinned-by: grep -q 'fn parse_int(s: string) -> Result(int, IntErr)' corelib/strings/strings.ty

### 35. ~~A `where hashable(K)` constraint does not admit `K` as a map key~~ — **FIXED 2026-08-13: it does now, and the constraint is enforced at instantiation instead**

> Pinned-by: test -f tests/generic_map_key.ty
> Pinned-by: make test

### 36. ~~Two spellings a generic cannot use, and one it cannot infer~~ — **all three resolved 2026-08-13: two spellings fixed, and the third was a FALSE CLAIM — the explicit type-argument form always existed; its diagnostic is what was missing**

> Pinned-by: test -f tests/generic_explicit_typearg.ty
> Pinned-by: make test

### 37. ~~`sink` cannot express a builder~~ — **CLOSED 2026-08-18: deliberate, and PINNED**

> Pinned-by: test -f tests/reject/sink_builder_two_mentions.ty
> Pinned-by: make test

### 38. ~~A variadic called through a package qualifier did not pack~~ — **FIXED 2026-08-14**

> Pinned-by: make test

### 39. ~~Explicit type arguments did not parse on a qualified name~~ — **FIXED 2026-08-14**

> Pinned-by: make test

### 40. ~~An empty generic variadic refused the type it was handed~~ — **FIXED 2026-08-14**

> Pinned-by: make stat-check

### 41. ~~Every imported type and callee printed its MANGLED name~~ — **FIXED 2026-08-14**

> Pinned-by: make test

### 42. ~~`for k in m` reported an index the user never wrote~~ — **FIXED 2026-08-14**

> Pinned-by: make test

### 43. ~~A handle could be COPIED, and the copy double-freed~~ — **FIXED 2026-08-14**

> Pinned-by: make fh-check

### 44. ~~A BARE handle as a struct field was accepted~~ — **FIXED 2026-08-14**

> Pinned-by: test -f tests/reject/affine_handle_container_type.ty
> Pinned-by: make test

### 45. ~~A channel can be copied too, and it makes the compiler's own warning lie~~ — **FIXED 2026-08-14**

> Pinned-by: test -f tests/reject/affine_chan_copy.ty
> Pinned-by: make test

### 49. ~~`sink` and `inout` on an affine type were accepted and silently ignored~~ — **FIXED 2026-08-14**

> Pinned-by: make test

### 50. ~~The spec claimed the `sink` consume rule applied to every type~~ — **SPEC CORRECTED 2026-08-14**

### 46. ~~Prose that merely mentioned the marker deprecated the function below it~~ — **FIXED 2026-08-14**

> Pinned-by: test -f tests/warn/deprecated.ty
> Pinned-by: make test

### 47. ~~A deprecated function taken as a VALUE warned nowhere~~ — **FIXED 2026-08-14**

> Pinned-by: make grid-check

### 48. A subscript cannot read two fields of its receiver, so 2-D indexing on a flat array is inexpressible — **RECORDED, not open**

> Pinned-by: make grid-check

### 51. A generic struct with a `[K: fn($T)->$T]` field emitted an undefined `FnC0` — **FIXED**

> Pinned-by: make test

### 52. `bounded[N]T` in a generic struct silently became `[N]T` — **FIXED**

> Pinned-by: make test

### 53. A generic field or payload bound at an affine type escaped the ban — **FIXED**

> Pinned-by: make test

### 54. `sink $T` bound to an affine type escaped the rule the parse site names — **FIXED**

> Pinned-by: make test

### 55. A generic returning `$T` at a handle DOUBLE FREED — **FIXED**

> Pinned-by: make test

### 56. ~~`decimal.from_str` fails open to a WRONG NUMBER, not to zero~~ — **CLOSED 2026-08-18: the lax name is deprecated**

> Pinned-by: test -f corelib/test/decimal/main.ty
> Pinned-by: make corelib

### 57. `core:http` cannot be pointed at a private CA — **FIXED 2026-08-15**

> Pinned-by: make http-verify

### 58. `uuid.v4` looks like 122 random bits and carries at most 32 — **documented 2026-08-15**

> Pinned-by: grep -q 'NOT unguessable' corelib/uuid/uuid.ty && grep -q 'not unguessable' docs/reference/corelib.md

### 59. A strict check downstream of a lenient parse never runs — **FIXED 2026-08-15**

> Pinned-by: test -f corelib/httpd/httpd.ty
> Pinned-by: make corelib

### 60. `markdown.render` escaped the text and not the SCHEME — **FIXED 2026-08-15**

> Pinned-by: test -f corelib/test/markdown/main.ty
> Pinned-by: make corelib

### 61. `parse(stringify(rows)) == rows` was false for one shape — **FIXED 2026-08-15**

> Pinned-by: make format-diff

### 62. `core:toml` guessed, in both directions — **FIXED 2026-08-15**

> Pinned-by: test -f corelib/test/toml/main.ty
> Pinned-by: make corelib

### `core:markdown` attribute break-out: probed, clean, and now pinned — 2026-08-15

> Pinned-by: test -f corelib/test/markdown/main.ty
> Pinned-by: make corelib

### 71. `core:zip` told the caller there was no traversal hazard — **FIXED 2026-08-15**

> Pinned-by: make ar-check

### 63. A test lane that leaks a server degrades every other lane — **FIXED 2026-08-15**

> Pinned-by: grep -q 'kill -KILL' tools/tycho-kvsrv/run.sh

### 64. `gcd` returned a NEGATIVE gcd where the answer fits — **FIXED 2026-08-15**

> Pinned-by: make math-diff

### 65. `sign()` returned 0 for both infinities — **FIXED 2026-08-15**

> Pinned-by: make math-diff

### 66. `fmath.round` was `floor(x + 0.5)`, which is not rounding — **FIXED 2026-08-15**

> Pinned-by: make math-diff

### 67. `fmath.lerp` did not return its endpoints — **FIXED 2026-08-15**

> Pinned-by: make math-diff

### 68. `pad_left`/`pad_right` overshot on any pad wider than a byte — **FIXED 2026-08-15**

> Pinned-by: test -f corelib/test/strings/main.ty
> Pinned-by: make corelib

### 69. `core:sqlite`'s two halves disagree about a multi-statement string — **exec FIXED, `_params` PINNED, 2026-08-15**

> Pinned-by: make corelib

### 70. A bound parameter was truncated at its first NUL — **FIXED 2026-08-15**

> Pinned-by: test -f corelib/test/sqlite/main.ty
> Pinned-by: make corelib

### 72. The server's traversal defence is two layers and nothing could tell — **GATED 2026-08-15**

> Pinned-by: make traversal-check

### 73. `core:io` holds its contract, including the one nobody wrote down — 2026-08-15

### 74. `core:net` really does distinguish its four cases — 2026-08-15

### 75. A password was truncated at its first NUL, so two credentials derived one key — **FIXED 2026-08-15**

> Pinned-by: sh scripts/crypto_hygiene.sh

### 76. `ct_equal` compared two hex strings by their prefixes — **FIXED 2026-08-15**

> Pinned-by: sh scripts/crypto_hygiene.sh

### 77. The interior-NUL rule was normative, swept once, and still missed the two worst sites — 2026-08-15

> Pinned-by: make corelib

### 78. The last two of the NUL sweep: a URL and a TZ string — **FIXED 2026-08-15**

> Pinned-by: make corelib

### 79. `json.parse_checked`'s error channel had a hole where the attacker is — **FIXED 2026-08-15**

> Pinned-by: make format-diff

### 80. `core:decimal` holds every claim in its header — 2026-08-15

### 81. `csv.stringify` writes a spreadsheet formula verbatim — **DOCUMENTED, not "fixed", 2026-08-15**

> Pinned-by: make format-diff

### 82. `decimal`'s scale is a size SQUARED, and nothing said so — **DOCUMENTED 2026-08-15**

> Pinned-by: sh scripts/bignum_diff.sh

### 83. `bignum`'s division identity holds on every sign combination — 2026-08-15

> Pinned-by: sh scripts/bignum_diff.sh

### 84. `make ci N=0` silently cut a differential to 4.8% of its corpus — **FIXED 2026-08-15**

> Pinned-by: sh scripts/format_diff.sh

### 85. Two things a third party would have hit first — **FIXED 2026-08-15**

> Pinned-by: grep -q 'no private reporting channel configured' SECURITY.md

### 86. A gated timer nobody ran cost 1.7x, and the gate that caught it went unread — **FIXED 2026-08-18**

> Pinned-by: none -- a timing claim, and a gate asserting a timing is a coin toss (the entry says so itself)

### 87. ~~`tychoc` and `tychoc1` report a different number of instantiation frames~~ — **FIXED 2026-09-11: tychoc now walks the chain (the owner's call)**

> Pinned-by: make test

### 88. ~~`make server-check` fails inside `make ci` and passes alone~~ — **FIXED 2026-09-11: the watchdog inherits the cleanup trap and is cancelled with TERM**

> Pinned-by: make server-check

### 89. ~~`make ci` is gcc-only: vector-check's control does not discriminate under clang~~ — **FIXED 2026-09-18: leg [3] picks its form from the measured control (the owner's call)**

> Pinned-by: grep -q 'the vector form does not exceed its control' scripts/vector_check.sh
> Pinned-by: make vector-check

### 90. ~~`shim-warn`'s locked baseline is gcc's: a gcc `-Wunused-function` dodge trips clang's `-Wunused-variable`~~ — **FIXED 2026-09-18: the dodge is now an attribute, and `make ci` runs under clang**

> Pinned-by: grep -q '__attribute__((unused))' corelib/os/os_shim.c
> Pinned-by: make shim-warn
> Pinned-by: make shim-check

### 92. ~~`crypto_hygiene`'s ctgrind control is gcc-shaped: clang if-converts the branch it exists to have~~ — **FIXED 2026-09-18: the control builds at `-O0`, the subject stays at `-O1`**

> Pinned-by: grep -q 'ct_run "$T/ctl" -O0' scripts/crypto_hygiene.sh
> Pinned-by: sh scripts/crypto_hygiene.sh

### 93. ~~Five tool gates advertise a `TYCHOC` override, discard it, and test the BOOTSTRAP compiler~~ — **FIXED 2026-09-18: absolutise the value instead of replacing it**

> Pinned-by: test -z "$(grep -lE "^TYCHOC=.\\$PWD/tychoc." tools/*/run.sh)"
> Pinned-by: make sim-check
> Pinned-by: make sheet-check

### 94. ~~`floor` is a shipped builtin that no fixture exercised~~ — **FIXED 2026-09-19: `tests/float_floor`**

> Pinned-by: test -f tests/float_floor.ty
> Pinned-by: test -f tests/float_floor.out

### 95. ~~Appendix E maps two concurrency clauses to the wrong section numbers~~ — **FIXED 2026-09-19**

> Pinned-by: grep -q "^| §21 | spawn / Task / wait" docs/spec/appendix-e-conformance.md
> Pinned-by: grep -q "^| §22 | parallel-for" docs/spec/appendix-e-conformance.md

### 96. The corelib does not use the visibility control the language already has, so 127 internal helpers are frozen public API — **FIXED 2026-09-19**

> Pinned-by: grep -q '^fn _mag_cmp' corelib/bignum/bignum.ty
> Pinned-by: python3 -c "import json;d=json.load(open('surface.lock'));assert not [k for k in d['corelib'] if '._' in k], 'a package-private name is back in the freeze'"
> Pinned-by: make surface-check

### 98. 34 error-forwarding blocks predate `or_return`; the other 42 want a form that does not exist — **FIXED 2026-09-25: `or_else`**

> Pinned-by: grep -q '"or_else"' surface.lock
> Pinned-by: test -f tests/or_else.ty

### 99. The corelib reference told readers `core:net` cannot poll, and it can — **FIXED 2026-09-19**

> Pinned-by: grep -q "wait_readable(fds, ms)" docs/reference/corelib.md
> Pinned-by: sh -c '! grep -q "no .poll., .select., .epoll. or .O_NONBLOCK. anywhere" docs/reference/corelib.md'
> Pinned-by: make net-poll-check
> Pinned-by: python3 scripts/corelib_doc_check.py

### 100. `docs-fences`' verdict depended on whether some OTHER lane had built `./tycho` — **FIXED 2026-09-19**

> Pinned-by: grep -qE '^docs-fences: tychoc1 tycho$' Makefile

### 101. Every Tycho server refuses connections under a burst on macOS, because the listen backlog is a literal 16 — **FIXED 2026-09-19**

> Pinned-by: grep -q 'listen((int)fd, SOMAXCONN)' corelib/net/net_shim.c

### 102. The loopback-split fix was applied to one of the two sites that needed it, and the other one ABORTS — **FIXED 2026-09-19**

> Pinned-by: sh -c 'grep -q "chunk2 := to_str(data_of(net.read(cli2, 4096)))" corelib/test/httpd/main.ty'

### 103. Two claims about this project's own state that no gate can read — **FIXED 2026-09-19**

> Pinned-by: sh -c '! grep -q "There is no Darwin or ARM machine here and no qemu" ROADMAP.md'
> Pinned-by: sh -c '! grep -q "102 entries; 93 closed" STATUS.md'

### 104. The executable defect log is executed by nobody — `make ci` has never called `friction-check` — **FIXED 2026-09-19: option (1), the fact pins, as lane `[1d2/13]`**

> Pinned-by: grep -q 'make -s friction-check-light' scripts/ci.sh
> Pinned-by: grep -q '^friction-check-light:' Makefile
> Pinned-by: python3 scripts/friction_check.py --selfcheck

### 105. A backtick in a `ci.sh` step banner is a COMMAND SUBSTITUTION, and two of them were live — **FIXED 2026-09-19**

> Pinned-by: python3 scripts/check_scripts.py
> Pinned-by: python3 scripts/check_scripts.py --selfcheck

### 106. `parse-check` is RED, has been all day, and is in neither `make ci` nor the hook — **DRIFT CLEARED and `corpus-check` GATED 2026-09-19; the divergence CLOSED 2026-09-22; the lane's absence from the sweep is still the owner's call**

> Pinned-by: grep -q 'make -s corpus-check' scripts/ci.sh
> Pinned-by: make corpus-check

### 107. `strings.len(...)` sent the reader looking for a symbol that was never going to exist — **FIXED 2026-09-19**

> Pinned-by: sh scripts/builtin_qualified.sh

### 108. A retry that never waited: 50 iterations in 0 ms — **FIXED 2026-09-19**

> Pinned-by: grep -q 'time.elapsed_ms(sw) >= 5000' corelib/test/net/main.ty
> Pinned-by: sh -c '! grep -qE "^ +for t := 0; t < 50; t \\+= 1:" corelib/test/net/main.ty'

### 109. The macOS artifact would have shipped unexamined — **FIXED 2026-09-19: `darwin-arm64` built, reproducible, and content-gated**

> Pinned-by: grep -q 'check_native_darwin' scripts/release_content.sh
> Pinned-by: sh -c 'grep -q "mingw_skip=" scripts/release_content.sh'
> Pinned-by: sh scripts/release_content.sh --selfcheck

### 110. aarch64 Linux was compile-only for a month; a VM on the Mac closed it in an hour, and caught me repeating 100 — **FIXED 2026-09-19**

> Pinned-by: grep -q '^builtin-qualified: tychoc tychoc1' Makefile
> Pinned-by: make builtin-qualified

### 111. `make test` has an undocumented OS prerequisite, and fails loudly without it — 2026-09-19

> Pinned-by: grep -q 'locale-gen' README.md

### 112. The C compiler decided how many times to round, and the answer changed with the architecture — **FIXED 2026-09-19**

> Pinned-by: grep -q 'ffp-contract=off' compiler/driver/driver.ty

### 113. `x86_64-macos` was the last compile-only target — 2026-09-19

> Pinned-by: none -- the claim is that binaries RAN on a host; a lane cannot
> assert an architecture this repo's gate does not run on. Recorded with its
> method so it can be repeated.

### 114. Four conc fixtures SIGILL under TSan on aarch64 — **ROOT-CAUSED 2026-09-19: TSan's shadow layout, not Tycho**

> Pinned-by: none -- the subject is a sanitizer's behaviour on one host, which no
> lane in this tree can assert. Recorded with its reproduction and its evidence.

### 115. The fail-open audit reached three parsers and missed a fourth, on the untrusted side — **FIXED 2026-09-19**

> Pinned-by: make weblog
> Pinned-by: grep -q 'strings.parse_int(bytes_s)' examples/weblog/main.ty
> Pinned-by: sh -c '! grep -q "strings.parse_int_prefix(bytes_s)" examples/weblog/main.ty'

### 116. A plausible typo in a post's date rendered as 1970 and sorted first — **FIXED 2026-09-19**

> Pinned-by: make site
> Pinned-by: grep -q 'strings.parse_int(draw)' examples/site/main.ty

### 117. The NUL sweep reached six packages and missed the one where the string is a security decision — **FIXED 2026-09-19**

> Pinned-by: make tls-verify
> Pinned-by: grep -q '_has_nul(host)' corelib/tls/tls.ty

### 118. The catalogue gate reported 431/431 by matching substrings; 11 were never named — **FIXED 2026-09-19**

> Pinned-by: python3 scripts/corelib_doc_check.py --selfcheck
> Pinned-by: grep -q 'def named(name, cat)' scripts/corelib_doc_check.py
> Pinned-by: python3 scripts/corelib_doc_check.py

### 119. The normative conformance table cites five "lanes" that nothing ran — **FIXED for three, MEASURED for two**

> Pinned-by: grep -q 'make -s parity-fuzz' scripts/ci.sh
> Pinned-by: make parity-fuzz

### 120. Appendix E's sub-case citations were unchecked — **GATED 2026-09-19, and no defect found**

> Pinned-by: make spec-fast
> Pinned-by: grep -q 'Appendix E sub-case citation' scripts/spec_check.sh

### 121. A wavefront proved by a stopwatch: `make-check`'s race leg flaked a second time — **FIXED 2026-09-19**

> Pinned-by: make make-check
> Pinned-by: grep -q '_race_attempts=3' tools/tycho-make/run.sh

### 122. The probe watchdog scored every macOS probe as finished — **FIXED 2026-09-21**

> Pinned-by: grep -q 'ps -o time=' scripts/probe_run.sh
> Pinned-by: sh scripts/probe_run.sh --selfcheck

### 123. An opener's result that is never bound was never freed — **FIXED 2026-09-21**

> Pinned-by: test -f tests/reject/handle_unbound_stmt.ty
> Pinned-by: test -f tests/reject/handle_unbound_arg.ty
> Pinned-by: grep -q 'hdl_decl' compiler/types/tcheck.ty
> Pinned-by: make test

### 124. The over-wide vector lint named an ISA the host is not, and prescribed a flag `cc` rejects — **FIXED 2026-09-21**

> Pinned-by: grep -q 'use a narrower vector, or on x86-64 build' compiler/types/zsema.ty
> Pinned-by: make vector-check

### 125. Three things the handle documentation said that are not true — **FIXED 2026-09-21**

> Pinned-by: grep -q 'header over an indented' docs/spec/14-ffi.md
> Pinned-by: grep -q 'handle -> bool' docs/reference/builtins.md
> Pinned-by: grep -q 'tycho-fh' docs/reference/ffi.md
> Pinned-by: make docs-fences

### 126. Nothing ever checked that a handle's `free:` names its destructor — **FIXED 2026-09-21**

> Pinned-by: test -f tests/reject/handle_free_undeclared.ty
> Pinned-by: test -f tests/reject/handle_free_wrong_type.ty
> Pinned-by: make test

### 127. A probe measured its own transcription error and filed it as a layout defect — **CLOSED 2026-09-22: refuted by measurement**

> Pinned-by: grep -q '__attribute__((packed))' compiler/emit/*.ty
> Pinned-by: make test

### 128. The residue: fourteen findings from 2026-09-21 that nothing has acted on — **FIXED 2026-09-24**

> Pinned-by: grep -q 'The strip also guarantees one class of false finding' docs/internals/probe-procedure.md
> Pinned-by: grep -q 'Write down which model ran' docs/internals/probe-procedure.md

### 129. Every user's build drew two `-Wunused-value` warnings out of `core:strings` — **FIXED 2026-09-24**

> Pinned-by: ! ( ./tychoc --emit-c tests/pkg/vendor_deps/main.ty | grep '= h_strings___slice_ok(' | grep -qv '((void)0); })' )

### 130. A use after `close(h)` compiled, and `is_null` could not tell closed from never opened — **FIXED 2026-09-24**

> Pinned-by: ./tychoc --emit-c -o /dev/null tests/reject/handle_use_after_close.ty 2>&1 | grep -q 'is used after'
> Pinned-by: ./tychoc1 --typecheck tests/reject/handle_close_twice.ty 2>&1 | grep -q 'is used after'
> Pinned-by: sh tests/ffi/run.sh
> Pinned-by: ./tychoc1 --typecheck tests/reject/handle_close_param.ty 2>&1 | grep -q 'is a handle parameter'

### 131. `tychoc` could not build an inline array reassigned from a call inside a loop — **FIXED 2026-09-24**

> Pinned-by: make -s grade-check

### 132. `math.clamp` refused a vector, so a grading kernel's clamp left the vector unit — **FIXED 2026-09-24**

> Pinned-by: make -s vector-check
> Pinned-by: make -s grade-check

### 133. Inferred-local placeholders collided at a decimal prefix — **FIXED 2026-09-26**

> Pinned-by: make -s test

### 134. Generic constructor resolution retained pointers across type-table growth — **FIXED 2026-09-26**

> Pinned-by: make -s test

### 135. `tychoc1` left sized and element-wise integer division unguarded — **FIXED 2026-09-26**

> Pinned-by: make -s test

### 136. Empty literals slipped through fixed-array arity checks — **FIXED 2026-09-26**

> Pinned-by: make -s test

### 137. Const-sized arrays lost their capacity in the self-hosted checker and emitter — **FIXED 2026-09-26**

> Pinned-by: make -s test

### 138. If/elif chains were nested and quadratically emitted — **FIXED 2026-09-27**

> Pinned-by: sh tests/elif_chain.sh

### 139. Native C emission nested every elif arm — **FIXED 2026-09-27**

> Pinned-by: sh tests/elif_chain.sh

### 140. Builtin shadowing and self-named initializers miscompiled — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 141. Native source loading assumed seekable files — **FIXED 2026-09-27**

> Pinned-by: sh tests/stream_source.sh

### 142. Literal fit checks were skipped by several coercion paths — **FIXED 2026-09-27**

> Pinned-by: make parse-check; TYCHO_THREADS=8 make -s test

### 143. Place stores formed stale addresses before an inout RHS could grow the container — **FIXED 2026-09-27**

> Pinned-by: sh tests/place_store_order.sh

### 144. `tychoc1 -g` emitted unescaped source paths in `#line` directives — **FIXED 2026-09-27**

> Pinned-by: sh tests/debug_path.sh

### 145. `program_in` retained every growing struct-definition prefix — **FIXED 2026-09-27**

> Pinned-by: sh tests/struct_defs_scale.sh

### 146. Deep integer sums and interpolated strings overflowed compiler/C nesting — **FIXED 2026-09-27**

> Pinned-by: sh tests/expression_scale.sh

### 147. Typed tuple literals used synthesized element types in C — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 148. The self-hosted emitter accepted `pow` and SoA loops in typechecking but had no lowering — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 149. F-string holes ignored trailing syntax and rejected surrounding whitespace — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 150. Sized float conversions differed from the total wrapping contract — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 151. Equal float leaves in composite map keys hashed differently — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 152. Self-hosted composite map-key validation admitted un-emittable leaves — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 153. Large unsigned shift counts were misread as negative — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 154. Synthesized locals could shadow user bindings — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 155. Resolver recursion depth leaked across recovered diagnostics — **FIXED 2026-09-27**

> Pinned-by: sh tests/depth_recovery.sh

### 156. Enum variant spellings leaked into generated C identifiers — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 157. Deep non-addition binary spines could exhaust the self-hosted typechecker — **FIXED 2026-09-27**

> Pinned-by: sh tests/expression_scale.sh

### 158. Double underscores in source type names were mistaken for compiler mangling — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 159. Large constant array literals gave gcc one store per element to optimize — **FIXED 2026-09-27**

> Pinned-by: sh tests/array_literal_scale.sh

### 160. F-string C joins and lambda scope snapshots grew quadratically — **FIXED 2026-09-27**

> Pinned-by: sh tests/emitter_memory_scale.sh

### 161. Packed fields passed to `inout` were dereferenced at natural alignment — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/packed_inout_ffi.sh

### 162. The debug gate accepted only one GDB spelling for a missing line — **FIXED 2026-09-27**

> Pinned-by: make -s debug-check

### 163. Native generic mismatch diagnostics exposed package-mangled names — **FIXED 2026-09-27**

> Pinned-by: sh tests/package_diagnostic_name.sh

### 164. C-string shims silently discarded bytes after an embedded NUL — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 165. Compression truncated zlib lengths and under-enforced its output ceiling — **FIXED 2026-09-27**

> Pinned-by: make -s corelib
> Pinned-by: sh tests/compress_limits.sh

### 166. POSIX timezone offsets accumulated unbounded decimal fields — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 167. Handle destructors could return aggregate values that require hidden out-parameters — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 168. A checkpoint could truncate the only committed store before its replacement was durable — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 169. A mutation remained visible after its WAL append was refused — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 170. Separate tycho-db processes could overwrite one another's commits — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 171. Store decoding trusted row shape and integer encodings — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 172. A corrupt store plus an empty WAL could be rebuilt and overwritten — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 173. A silent tycho-db client could monopolize the serial server — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 174. An indexed cross-type comparison returned no rows instead of an error — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 175. Sorted-array KEY index maintenance copied every shifted entry — **FIXED 2026-09-27**

> Pinned-by: make -s db-check

### 176. `recv(ch)` returned a payload allocated in the callee's freed scope — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/recv_loop_scale.sh

### 177. `bytes` and scoped string accumulators bypassed self-hosted in-place append — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/accumulator_scope.sh

### 178. Several untrusted sizes reached allocation or narrowing operations unchecked — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/audit_runtime_guards.sh
> Pinned-by: sh tests/http_header_guard.sh

### 179. TLS timeout wrappers existed only as package-private helpers — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 180. HTTP parsing conflated absent fields, malformed framing and malformed request grammar — **FIXED 2026-09-27**

> Pinned-by: make -s server-check

### 181. The FFI integer table and SQLite example contradicted the compiler — **FIXED 2026-09-27**

> Pinned-by: make -s docs-fences
> Pinned-by: make -s corelib-doc-check

### 182. TOML table placement discarded implicit parents and array-of-table children — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 183. TOML parsing had unbounded recursion and quadratic table reconstruction — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 184. ZIP creation truncated names and counts into classic-format fields — **FIXED 2026-09-27**

> Pinned-by: make -s corelib
> Pinned-by: make -s snap-check

### 185. TOML dotted keys split inside quotes and malformed strings became valid values — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 186. JSON object parsing rescanned all prior keys for every member — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 187. Markdown rescanned the same found `]` for every unmatched `[` — **FIXED 2026-09-27**

> Pinned-by: make -s corelib

### 188. ZIP extraction rescanned the central directory and unbounded file suffix — **FIXED 2026-09-27**

> Pinned-by: make -s corelib
> Pinned-by: make -s snap-check

### 189. Option reference claimed a bare `None` comparison was valid — **FIXED 2026-09-27**

> Pinned-by: make -s parse-check
> Pinned-by: make -s docs-fences

### 190. Self-hosted builtin-collision advice mislabeled subpackages as `main` — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 191. Self-hosted emitter could not construct generic enum variants through a package qualifier — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 192. Self-hosted loops retained overwritten strings and variadic packs in `_scope` — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/loop_temp_recycle.sh

### 193. Replacing a heap value in a long-lived map abandoned its owned graph — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/map_overwrite_scale.sh

### 194. HTTP request-budget overflow mapped a declared oversized body to 431 — **FIXED 2026-09-27**

> Pinned-by: make -s corelib
> Pinned-by: make -s server-check

### 195. `resolve_under` treated a dangling symlink as an ordinary missing leaf — **FIXED 2026-09-27**

> Pinned-by: make -s server-check

### 196. Package suggestions exposed names that the next compile rejects as private — **FIXED 2026-09-27**

> Pinned-by: make -s test

### 197. Compiler CLIs accepted empty output names, swallowed linker paths and indexed invalid programs — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/cli_flags.sh

### 198. Native procedure-signature lookup scaled quadratically — **FIXED 2026-09-29**

> Pinned-by: sh tests/proc_signature_scale.sh
> Pinned-by: sh tests/name_registry_scale.sh

### 199. Same-arena copies from replaceable string slots aliased recycled buffers — **FIXED 2026-09-27**

> Pinned-by: make -s test
> Pinned-by: sh tests/run.sh --one tests/elem_recycle.ty

### 200. Nested generic calls and constructor payloads repeated subtree work — **FIXED 2026-09-29**

> Pinned-by: sh tests/emitter_nested_calls.sh

### 201. Native constant, variant, generic and warning-location scans scaled with all prior input — **FIXED 2026-09-29**

> Pinned-by: sh tests/name_registry_scale.sh
> Pinned-by: sh tests/proc_signature_scale.sh

### 202. Native codegen refused deeply nested loops that the self-hosted compiler accepted — **FIXED 2026-09-30**

> Pinned-by: sh tests/nested_blocks_scale.sh

### 203. Package-local builtin names disagreed between compilers and produced false collision advice — **FIXED 2026-09-30**

> Pinned-by: sh tests/package_builtin_shadow.sh

### 204. A missing composite map read segfaulted instead of returning the zero — **FIXED 2026-10-18**

> Pinned-by: sh tests/run.sh --one tests/map_missing_composite.ty

### 205. Self-hosted inout through an array-typed subscript grew into a freed scope, and subscript writeback neither copied nor recycled — **FIXED 2026-10-18**

> Pinned-by: sh tests/run.sh --one tests/subscript.ty

### 206. Self-hosted push/pop/reserve/index-assign through a subscript accepted what the reference refuses — **FIXED 2026-10-18**

> Pinned-by: test -f tests/reject/push_subscript_place.ty
> Pinned-by: test -f tests/reject/pop_subscript_place.ty
> Pinned-by: test -f tests/reject/reserve_subscript_place.ty
> Pinned-by: test -f tests/reject/index_subscript_place.ty

### 207. Every `core:sort` sort except `sort_by`, and `arrays.sort`, was insertion sort, with nothing at the call site saying so — **FIXED 2026-11-23**

> Pinned-by: sh -c '! grep -q "for j >= 0 and" corelib/sort/sort.ty corelib/arrays/arrays.ty'
> Pinned-by: grep -q "^ref=0$" corelib/test/sort.out

### 208. A call spelled with a keyword (`select(x)`) said only "expected an expression" — **FIXED 2026-11-23**

> Pinned-by: test -f tests/diag/call_reserved_keyword.err

### 209. `return` in a lambda body, or a lambda body on the next line, said only "expected an expression" — **FIXED 2026-11-23**

> Pinned-by: test -f tests/diag/lambda_return.err
> Pinned-by: test -f tests/diag/lambda_block_body.err

### 210. Python's `a if c else b` said "expected newline, found kw 'if'" and never pointed at the value `if` — **FIXED 2026-11-23**

> Pinned-by: test -f tests/diag/inline_ternary.err

### 211. No public float <-> bit-pattern conversion; binary formats decoded IEEE-754 by hand — **FIXED 2026-11-23**

> Pinned-by: grep -q "^roundtrip=0$" corelib/test/bits.out

### 212. `core:gfx` folded mouse press and release, logical and pixel resize, and WASD with the arrows into the same events — **FIXED 2026-11-23**

> Pinned-by: sh tests/gfx_events.sh

### 213. An extern could not take `[f32]` or `[u32]`, so GPU and audio data went through `[float]` and a per-element conversion — **FIXED 2026-11-23**

> Pinned-by: grep -q "^sized f32sum=1.75 u32last=4000000000 u8sum=300 empty=-1$" tests/ffi/expected.out

### 214. `arrays.fill` grew by `push` from empty, peaking at 4x its result (1.3 GiB for a 305 MiB fill) — **FIXED 2026-11-23**

> Pinned-by: grep -q "reserve(out, n)" corelib/arrays/arrays.ty

### 215. `core:gfx` windows could not be resized, though every gfx program handles resize events — **FIXED 2026-11-23**

> Pinned-by: grep -q "SDL_CreateWindow(title, g->w, g->h, SDL_WINDOW_RESIZABLE)" corelib/gfx/gfx_shim.c

### 216. `core:gfx` had no mouse-wheel event, so scroll-to-zoom could not be written — **FIXED 2026-11-23**

> Pinned-by: sh tests/gfx_events.sh

### 217. `to_float` refused a `float` argument even inside a generic body, where `$T` is float in one instance and not in another — **FIXED 2026-11-23**

> Pinned-by: grep -q "already := a0 == \"float\" and cs.instdepth > 0" compiler/types/tcheck.ty
> Pinned-by: grep -q "^vdotf=true vlenf=true$" corelib/test/linalg.out

### 218. `core:linalg` modelled vectors as structs with per-width functions, steering programs away from the built-in `vector[N]T` — **FIXED 2026-11-23**

> Pinned-by: grep -q "^vcross=true$" corelib/test/linalg.out

### 219. A generic could not take `vector[$N]$T`, so vector code could not be written once for every width and lane type — **FIXED 2026-11-23**

> Pinned-by: grep -q "^fn dot(a: vector\[\$N\]\$T, b: vector\[\$N\]\$T) -> \$T:" corelib/linalg/linalg.ty
> Pinned-by: grep -q "^vdotf=true vlenf=true$" corelib/test/linalg.out

### 220. A swizzle read was only a tuple, so a vector cross product had to be written lane by lane — **FIXED 2026-11-23**

> Pinned-by: grep -q "^swizzle \[0.0, 0.0, 1.0, 0.0\]" tests/vector_ergonomics.out
> Pinned-by: test -f tests/reject/swizzle_lane_range.ty

### 221. Unary `-` was refused on vectors, `f32` and the signed sized ints — **FIXED 2026-11-23**

> Pinned-by: grep -q "^neg \[-1.0, 2.0, -3.0, -0.0\]" tests/vector_ergonomics.out
> Pinned-by: test -f tests/reject/neg_unsigned.ty

### 222. A `float` scalar variable could not scale an `f32` vector without `to_f32` at every use — **FIXED 2026-11-23**

> Pinned-by: grep -q "^adapt \[0.5, 1.0, 1.5, 0.0\]" tests/vector_ergonomics.out

### 223. `f32` never widened to `float`, so every lane read into `float` maths needed `to_float` — **FIXED 2026-11-23**

> Pinned-by: grep -q "^widen 3.0 0.0 true 3.0 0.75" tests/vector_ergonomics.out
> Pinned-by: test -f tests/reject/f32_widen_inout.ty
> Pinned-by: test -f tests/reject/f32_widen_array.ty

### 224. A vector could not be filled from a scalar or built from `float` variables without a conversion per lane — **FIXED 2026-11-23**

> Pinned-by: grep -q "^fill \[1.5, 2.0, 3.0, 0.0\] \[0.0, 0.0, 0.0, 0.0\]" tests/vector_ergonomics.out

### 225. There was no sequential counting loop: every count was `for i := 0; i < n; i += 1:` — **FIXED 2026-11-23**

> Pinned-by: grep -q "^80 9 0$" tests/for_range.out

### 226. A bool could not become a number, so every flag handed to a shader took three lines — **FIXED 2026-11-23**

> Pinned-by: grep -q "^bool=1.0 0$" tests/floats.out

### 227. A packed struct could not hold a vector, so a file record spelled every lane as its own field — **FIXED 2026-11-24**

> Pinned-by: grep -q "^33 66 true$" tests/packed_array_bytes.out

### 228. Only `[int]` (as bytes) and arrays of packed structs crossed the bytes bridge, so a `[f32]` needed a one-field wrapper struct and a copy loop each way — **FIXED 2026-11-24**

> Pinned-by: grep -q "^8 0 0 192 63$" tests/packed_array_bytes.out

### 229. `core:buffer` kept one byte per `int`, and `push([int], bytes)` in a loop silently kept nothing — **FIXED 2026-11-24**

> Pinned-by: grep -q "^3000 122 400 1 122$" tests/push_bytes.out
> Pinned-by: grep -q "^1008 65 0 254 113 1008$" tests/push_bytes.out
> Pinned-by: grep -q "data: \[u8\]" corelib/buffer/buffer.ty

### 230. There was no in-place append of one array to another, so building an array from parts was element loops or a quadratic `concat` — **FIXED 2026-11-24**

> Pinned-by: grep -q "^extend=1,2,3,4 big=2000 999 names=a,b,c$" corelib/test/arrays.out
> Pinned-by: grep -q "^\[7, 0, 1, 2, 3, 4\] \[7, 0, 1, 2, 99\] \[0, 1, 10, 11, 20, 21\] three \[7, 0, 1, 2, 3\]$" tests/push_bytes.out

### 231. `sort.asc` was 1.5x slower than `sort_by` with a closure, and every sort copied its buffer back after each pass — **FIXED 2026-11-24**

The meshlet viewer's Morton sort (7.2M packed ints) used `sort_by(xs, fn(a, b) -> int: a - b)`
rather than the obvious `sort.asc(xs)`, because `asc` was the slower one: it sorted an index
permutation and gathered through it (21.7M random ints: `asc` 2.9 s, `sort_by` 1.9 s, C `qsort`
1.7 s). `asc`/`desc` now merge the values directly, making the same comparisons in the same
order (so the result is unchanged, NaN and `-0.0` placement included), and every merge pass
alternates buffers instead of copying back: `asc` 1.46 s, `sort_by` 1.75 s.

> Pinned-by: grep -q "^zeros=\[-1.0, 0.0, -0.0, -0.0, 0.0, 0.0, 1.0\]" corelib/test/sort.out

### 232. f32 widened to float in arithmetic but not in an array literal or at a generic `$T` — **FIXED 2026-11-24**

FRICTION 223 widened `f32` to `float` in operations, declarations and by-value `float`
parameters. Two places it stopped short: `[x, v.y]` with `x: float` was "array elements must
all have the same type", and `math.min(x, v.y)` was "argument 2 of 'min' is f32, which does
not fit the parameter pattern". Both now widen (`[float]`, `T = float`). The emitter had to
agree: it took a literal's element type from element 0 and bound `$T` from the first
argument, so `[v.y, x]` and `min(v.y, x)` would have narrowed `x` to `f32`.

> Pinned-by: grep -q "^\[0.1, 2.5\] \[2.5, 0.1\] true$" tests/f32_widen_mixed.out
> Pinned-by: test -f tests/reject/f32_widen_generic_inout.ty

### 233. The spec said `parallel for` deep-copies every capture into each chunk; the implementation shares them — **FIXED 2026-11-24** (spec)

The meshlet viewer captured a 300 MB quadric array and a 170 MB index array into a `parallel
for` and paid nothing per chunk: each chunk receives the capture's handle, as it always had.
Sharing is unobservable -- the body cannot write an outer variable, a function parameter is
read-only, the enclosing scope waits for every chunk, and a copy the body makes is its own --
so the spec (13 §22) and the concurrency reference now say shared, which is the guarantee a
program that captures large data relies on.

> Pinned-by: grep -q "Captured values are \*\*shared, not copied\*\*" docs/spec/13-concurrency.md
> Pinned-by: grep -q " 4320 64$" tests/conc/parfor.out

### 234. `TYCHO_ARENA_STATS` made a `parallel for` up to 80x slower, so any timing taken with it was wrong — **FIXED 2026-11-24**

Every allocation incremented shared atomics (a compare-and-swap loop for the peak, a per-label
block), and every scope exit read the clock twice, even for an empty scratch arena. From 15
threads the shared cache lines serialised the program: a small-allocation `parallel for` ran
25 ms with stats off and 2029 ms with them on, and the meshlet viewer's DAG build read 10.7 s
instead of 4.2 s. Each thread now counts into its own block and publishes at task end; live
bytes are published at once when a thread's own live bytes reach a new high and otherwise
every 4 KiB of change; an empty arena's teardown is counted but not timed. 2029 ms -> 65 ms,
the DAG build 2.29 s against 2.14 s off. Totals and per-function counts stay exact; a peak is
exact in one thread and off by under 4 KiB per other thread across several.

> Pinned-by: sh tests/arena_stats_threads.sh
> Pinned-by: grep -q "static __thread StTl st_tl;" runtime/tycho_rt.c

### 235. `comparable(T)` admitted `int`, `char`, `float` and `string` only, so an `f32` or `u8` could not be sorted or passed to `math.max` — **FIXED 2026-11-24**

Found while fixing 232: `math.max(b, b)` with `b: f32` was "'max' instantiated with T = f32,
which does not satisfy `comparable(T)`", and so was `sort.asc` over a `[f32]` of depths or a
`[u8]` of bytes -- although `<` on two f32s or two u8s was always legal. `comparable` now also
admits the sized numerics `u8`…`u64`, `i8`…`i64`, `f32`.

> Pinned-by: grep -q "^sized=\[-1.0, -0.0, 0.0, 2.25, 3.5\] \[255, 200, 17, 3, 0\] 0,2,1,3$" corelib/test/sort.out

### 236. A loop calling a closure reset its scratch arena through four reloaded fields per iteration — **FIXED 2026-11-24**

`sort_by`'s merge loop passes its scratch arena to the compare closure, so after every call the
reset's early-out reloaded `head`, `bkt`, `freelist` and the stats flag: 16% of the loop in a
hand-edited measurement. `arena_recycle` now refuses an arena with no block (it cannot own the
buffer), which makes `head == NULL` imply no table and no free list, and the reset's early-out
is that one load. `sort_by` on 21.7M ints: ~2.06 s -> ~1.94 s.

> Pinned-by: grep -q "|| !a->head) return;" runtime/tycho_rt.c

### 237. `hash.crc32` ran bit by bit at 160 MB/s, took only a `string`, and `core:zip` had a second copy — **FIXED 2026-11-24**

Urani checks a pack file's CRC on every read, as Pandora did. Tycho's CRC-32 processed one bit
per step (64 MB in 398 ms; zlib does it in 2 ms), accepted only a `string` (so `bytes` paid a
copy through `to_str`), had no way to continue a CRC across chunks, and `core:zip` carried its own
identical bit-by-bit copy over `bytes`. Tycho has no global tables, so a fast table cannot live
in Tycho; `core:hash` now has a C shim: slicing-by-8 with tables built before `main`, or the
ARMv8 CRC32 instructions where the compiler targets them (same polynomial, same result).
`crc32_bytes(b)` and `crc32_update(crc, b)` are new; `zip.crc32` delegates. 64 MB: 5 ms.

> Pinned-by: grep -q "^crc update = cbf43926$" corelib/test/hash.out
> Pinned-by: test -f corelib/hash/crc32_tab.ty

### 238. A program could not find its own file, so data kept beside the binary was found only from its own directory — **FIXED 2026-11-24**

Urani boots from a base pack that sits beside its binary. The only handle was `args()[0]`, the
name the program was started by: run as `./urani` it worked, run as `urani` from `PATH` the
directory was `.` and the pack was not found. `os.exe_path()` returns the program's own file,
absolute, links resolved (`_NSGetExecutablePath` + `realpath`, `/proc/self/exe`,
`GetModuleFileNameA`), or `None` where the platform cannot say.

> Pinned-by: grep -q "^exe_path_absolute_and_ours=true$" corelib/test/os.out

### 239. `core:cli` kept every value of a repeated option but offered only the last — **FIXED 2026-11-24**

`--pak a.pak --pak b.pak` stacks layers in Urani, in order. `cli.get` returns the last value
("last one wins"), so the caller had to walk the `Cli` struct's parallel `keys`/`vals` fields by
hand. `cli.get_all(c, key)` returns them all, in order.

> Pinned-by: grep -q "^get_all    = \[a.pak, b.pak\] \[d\] 0 b.pak$" corelib/test/cli.out

### 240. A `const` did not adapt like its literal, so every constant describing a sized field needed a conversion per use — **FIXED 2026-11-24**

Urani's platform events are a packed struct of `i32` fields returned over the FFI, with the
event kinds as constants. `ev.kind == 1` compiled; `ev.kind == EV_QUIT` was "cannot compare i32
with int", as were `x: i32 = QUIT` and `take_u8(FLAG)`. There is no typed `const`
(`const X: i32 = 1` is a syntax error), so each use needed `to_int(ev.kind)` or a `to_i32`. The
name of an int or float `const` now adapts exactly as the literal it names: to a sized int (range
checked), to `f32`, to `float`, plain or qualified (`pkg.NAME`). A variable of the same name
still shadows it.

> Pinned-by: grep -q "^true true true true$" tests/const_adapt.out
> Pinned-by: test -f tests/reject/const_adapt_range.ty
> Pinned-by: grep -q "^const qualified = 128 true$" corelib/test/cbor.out

### 241. A program could not ask how much memory it holds — **FIXED 2026-11-24**

Urani's memory accountant puts one counter over CPU and GPU bytes. The GPU side the engine
counts itself; the CPU side had no source: `TYCHO_ARENA_STATS` prints arena use at exit for a
person, not to the program, and the arenas are not all the process holds (SDL, the shader
translator and the driver allocate too). `os.memory_bytes() -> Option(int)` returns the
footprint the OS reports: macOS's phys_footprint (what Activity Monitor shows), the Linux
resident set, Windows private bytes; None where the platform cannot say.

> Pinned-by: grep -q "^memory_bytes_grows=true$" corelib/test/os.out

### 242. No package handled the host's paths, so a path from the OS broke on Windows — **FIXED 2026-11-24**

`core:path` is POSIX on every host and `core:filepath` was Windows on every host. A program
taking the directory of `os.exe_path()` had to pick one: Urani used `core:path`, so on Windows
`path.dir("C:\Games\Urani\urani.exe")` gave `.` and the engine looked for `./urani.pak`. And
`filepath` borrowed Go's name without Go's meaning, so the reflex picked it on macOS and got
backslashes. `core:filepath` now follows the host, as Go's does: Windows rules on Windows,
`core:path`'s elsewhere; the always-Windows functions are `win_join`, `win_dir`, ...

> Pinned-by: grep -q "^host=true$" corelib/test/filepath.out

### 243. A method-style call to a builtin was typed `?`, so nothing after it was checked — **FIXED 2026-11-24**

Found by the typed IR (docs/internals/tir.md), whose sweep asks the checker for every
expression's type. `s.split(",")` resolved only through UFCS over user functions, which
skips builtins, so the checker typed the call `?`. A `?` is compatible with everything:
`n: string = s.split(",")` compiled, and `parts := s.split(",")` left `parts` unchecked for the
rest of the function. The C emitter resolved the call on its own, so the program ran. A builtin
with a signature now takes the receiver as its first argument, as the shape builtins already did.

> Pinned-by: grep -q "builtin split :arr(string)" tests/tir/ufcs_builtin.tir

### 244. `for x in` over bytes died in the emitter, and over a string it bound a char, not the int the spec says — **FIXED 2026-11-25**

Urani's script-image fuzz test looped `for x in img` over the bytes of a compiled script. The
checker accepted it (each element an `int`, as spec §10 says for a string) and the C emitter
refused it with an internal message, "for-in over 'bytes' -- only arrays here, maps are Phase 8".
Making bytes take the string path showed the second defect: that path bound each element as a
`char`, not an `int`, so `str(c)` printed the glyph and `t * 1000 + c` wrapped to a byte -- the
checker, the spec and the emitter disagreed, silently. Both now bind an `int`.

> Pinned-by: grep -q "^65122$" tests/forin_bytes.out
> Pinned-by: grep -q "^0,255,128,$" tests/forin_bytes.out

### 245. "The value, or stop" had no spelling in a function that returns nothing — **FIXED 2026-11-25**

Building Urani, the line `x := f() or_else e: fail(e)` was written about eight times in `main`
and in test programs, and refused each time: `or_else` returns its value from the enclosing
function, and `main` returns nothing. `unwrap_or` needs a default, and a loaded VM or a parsed
config has none, so each became a five-line `match` with a dead `return` after `exit`. The
checker also did not know `exit()` ends a path, so a function ending in it warned "not all paths
return". `result.expect(r, msg)` / `result.expect_some(o, msg)` give the value or print
`msg: error` and exit 1; a body ending in `exit(...)` counts as returning.

> Pinned-by: test -f tests/result_expect/main.ty
> Pinned-by: grep -q "^half of 7: odd$" tests/result_expect/expected.err

### 246. The C emitter typed four builtins and operators differently from the checker — **FIXED 2026-11-25**

Found by the type-agreement gate (`make type-agreement`, scripts/type_agreement.py), which compares
the type the checker and the emitter each give every expression across the tree. Its first run
listed 427 disagreements in 32 patterns; four were emitter bugs, the rest spellings it now folds.
- `write_file(...)` was an `int` to the emitter, a `bool` to the spec and the checker:
  `str(write_file(p, s))` printed `1`, and so did a bool variable holding it.
- An f32 beside a numeric literal (`x * 3.0`) was computed in double precision: the literal was
  a double and the f32 widened to it, so writing a value as a literal changed the result
  (`0.30000000447034836` against `0.30000001192092896` for `x * y`).
- `to_str(b)` was typed as its argument, `bytes`, and every variable assigned from it with it.
- `bytes + bytes` was typed `string`.
The last two share string's C form and showed no output difference yet; any emitter decision
on the type would have been made on the wrong one.

> Pinned-by: grep -q "^true true$" tests/emitter_types.out
> Pinned-by: grep -q "^0.30000001192092896 0.30000001192092896 true$" tests/emitter_types.out

### 247. Eight constructs were typed `?` by the checker, so nothing after them was checked — **FIXED 2026-11-25**

The type-agreement gate (FRICTION 246) lists every expression the checker typed `?` and the C
emitter typed: places no type rule reaches, since `?` is compatible with everything. It found
309 such expressions; eight causes accounted for 294 of them, each now typed:
- a nested pattern's bindings (`Err(cli.Unknown(tok))`: `tok` was `?`) -- from the nested
  variant's payload;
- a call through a subscript (`w.px(d)`, `c.member(i).name`) -- the type it yields;
- a call through a function-typed field (`t.less(k, t.keys[n])`) -- its arguments now checked
  against the field's parameters, its result the field's;
- `.get` on a map-valued expression (`st.counts.get(k, 0)`);
- `[]` under a map annotation (`m: [K: V] = []`), which the emitter makes the empty map;
- a `select` arm's `recv(ch, v)` binding -- the channel's element;
- a `$N` size parameter in a size-generic body -- an int;
- a value `match` (`name := match s: ...`), whose arms were typed as statements: each arm's
  tail is now its value. This one hid a real defect: a value match whose arms gave a string
  and an int was accepted, and the C compiler refused the C it produced (`h_x = 5LL` into a
  `char *`). It is now "if/match branches produce different types (string and int)".
- an explicit generic variant (`Leaf$(int)`, `box.Nothing$(int)`), left `?` as "6c" work --
  now its instance, its payload checked against that instance's variant.
The 15 expressions left (8 lines: a generic constructor of a bare `[]`, a pending Option, two
method-style builtins on a literal or a chain, a spread argument, a `[$N]T` parameter in a
size-generic body) are the gate's baseline, compiler/type_agreement.baseline.

> Pinned-by: test -f tests/reject/value_match_mixed_types.ty
> Pinned-by: test "$(grep -vc '^#' compiler/type_agreement.baseline)" -le 15
> Superseded-by: 248 (the baseline is empty)

### 248. The last five constructs the checker answered `?`, and a size-generic body checked only at `?` — **FIXED 2026-11-25**

The rest of FRICTION 247's list, closed:
- a builtin called method-style on a literal or a chain (`"hello".len()`,
  `n.to_float().to_int()`) -- typed as the builtin, in both call paths;
- a generic struct built from a bare `[]` (`a: Stack(int) = Stack([])`) -- the expected instance
  types its fields when every value fits it (otherwise the old "declared type Stack(int) but
  value is Stack(string)" stands);
- `o := None` then `o = Some(n)` -- the assignment grounds the declaration's open type, as a first
  push grounds a bare `[]`, so `match o: Some(v)` types `v`;
- a spread filling a generic variadic (`count(xs...)`) -- one argument of the array's element type;
- a size-generic function's body (`fn op_named(t: [$N]Meta, ...)`) was memoised by its name
  alone: the first instance, checked from a caller that could not type its argument, stood for
  all of them, so the body was only ever checked with `t` as `?`. It is now checked per argument
  type, and not from an argument that is `?`.
The type-agreement baseline is empty: every expression the C emitter types, the checker types,
and the same.

> Pinned-by: test "$(grep -vc '^#' compiler/type_agreement.baseline)" -eq 0

### 249. The type-agreement gate left two classes unproven; closing them found two line-attribution defects — **FIXED 2026-11-25**

After FRICTION 248 the gate still accepted two classes on argument alone: 151 literals the
checker adapted to their context (an f32, a u8) that the emitter records unadapted, and 3,143
expressions only the emitter typed. Both are now proven per expression. The emitter records each
expression's ancestors, and:
- an adapted literal is proven when C converts it at a boundary (a declaration, a return: no
  parent expression) or its enclosing expression has the same type on both sides -- a literal
  operated on in a wider type shows in its parent's type, as FRICTION 246's f32 arithmetic did;
  a literal inside a proven literal (`-0.0`) is proven with it;
- an emitter-only expression is one of the emitter's own temporaries (`_mk59`, `_po68`), the
  literal inside a negation the checker typed whole, or part of an expression both sides type
  the same (its nearest ancestor the checker typed agrees). Anything else fails the gate.
Proving them found two defects in the emitter's source positions:
- an f-string hole was re-tokenized with lines counted from 1, so every expression in a hole
  sat on line 1 of its file (about 1,200 expressions the gate could not pair); its tokens now
  carry the f-string's line;
- a subscript's body, inlined at each call, was emitted with the CALLER's file current, so its
  expressions named the caller's file at the subscript's line numbers; the subscript's own file
  is now current while its body is emitted, as for a function body.
Neither changed a program's behaviour in the tree. Result: 224,119 expressions typed by both
sides, all agreeing; 151 of 151 adapted literals proven; 2,062 emitter-only expressions all
explained.

> Pinned-by: grep -q "unexplained" scripts/type_agreement.py

### 250. `has_str(T)` refused types `str` formats, so `result.expect` refused every enum error — **FIXED 2026-11-25**

Urani's `urani cook` called `result.expect(io.read_text(p), "...")` and got "'expect' instantiated
with E = io.IoErr, which does not satisfy `has_str(E)`". `str` formats an enum (`Missing`,
`Bad(4)`), a struct, a char, bytes and every container, but the predicate admitted only int,
bool, float and string -- so the generic helper FRICTION 245 added for "the value or stop"
refused the error types most of corelib returns. `has_str(T)` now admits exactly what `str`
accepts (the checker asks the same function), and spec 05's table says so.

> Pinned-by: grep -q "^Bad(4) | Bad(4)$" tests/has_str_all.out

### 251. A binding that only reads deep-copied its source, and `xs = xs[0:n]` copied twice — **FIXED 2026-11-25**

Profiling Urani's script VM found the same trap twice: `d := vm.p.descs[i]` and
`fn_ := vm.p.funcs[f]`, each only read, deep-copied a struct -- its strings and arrays -- on
every call; together they were most of the VM's time on struct-heavy and call-heavy scripts.
And `xs = xs[0:n]`, to shrink an array, copied the kept prefix twice. Both compile without a
word, and value semantics make the copies unobservable, so the compiler may drop them:
- a read-only borrow: `f := <place>` shares the source when neither can change while f is in
  scope -- f and the source's root variable each appear afterwards only as the base of a field
  or index read; a bare use, an assignment, a store, `&`, a method call, a mutating builtin on a
  chain rooted there, a re-declaration or a mention in a lambda keeps the copy, as does any
  spawn or parallel in the function (`TYCHOC_NO_RO_BORROW=1` turns it off). A mutating builtin
  writes only its container, the first argument: `push(out, src.x)` reads the source and still
  borrows; `push(src.x, v)` writes it and copies;
- `xs = xs[0:n]` (or `xs[:n]`) on an array is a length change where xs stands, trapping as the
  slice does when n is outside 0..len.
Urani's VM written the natural way (`d := vm.p.descs[...]`) now runs as fast as the hand-made
workaround (0.106 s against 0.176 s without the borrow).

> Pinned-by: grep -q "^source written: 1 99$" tests/ro_borrow.out
> Pinned-by: grep -q "^10,20,99, 3$" tests/self_truncate.out
> Pinned-by: test -f tests/abort/self_truncate_oob.ty

### 252. A script host could not take a record across an extern — **FIXED 2026-11-25**

Urani's entities keep their typed fields in the engine, declared by the game script as a
record (`struct Fields` of int, float and bool fields) that the script reads and writes whole:
`extern fn ent_fields(e: int) -> Fields`. The C checker already lets a POD struct cross an
extern, but the typed IR's script subset refused anything but scalars and strings ("the
extern 'ent_fields' returning Fields is not in the script subset"), so the only way to give a
script typed entity fields was one engine call per field, by a name string checked at run time.
TIR lowering now lets a struct cross when all its fields are int, float or bool (a record the
host copies cell by cell); one with a string, array, enum, sized-scalar or nested-struct field
is still refused by name. The host still verifies the record's shape when it loads the bytecode.

> Pinned-by: grep -q "extern ent_fields(int) -> @Fields" tests/tir/extern_record.tir
> Pinned-by: grep -q "taking Packed is not in the script subset" tests/tir/refuse_extern_record/main.ty

### 253. `result.map_err` and `result.expect` refuse `Result(void, E)` — **FIXED 2026-11-25**

Urani's saves wanted `result.map_err(io.write_bytes(p, b), "cannot write " + p) or_return`
to turn an `io.IoErr` into its own `string` error, and its tests wanted
`result.expect(entity.remove(&s, e), "remove")`. Both fail to instantiate for an ok type
of `void`: the generic bodies bind the ok value (`v := r or_else ...`, `Ok(v): return v`)
and a void value cannot be bound ("cannot bind a void value", "Result(void, string)
carries no ok value -- write Ok(), not Ok(x)", "Ok carries no value here"). Every caller
with a `Result(void, E)` writes its own match: Urani has `_io` in src/main/save.ty and
`must` in tests/entity. Two fixes: treat `void` as a unit type when a generic is
instantiated (`v := <void>` binds nothing, `Ok(v)` at a void ok type is `Ok()`, `return v`
of a void value returns), which fixes every generic of this shape; or add void siblings
to corelib/result. The first is a language decision.

**Fixed: a generic's `$T` bound to `void` is an empty placeholder in its instance.** Why
`void` had no values: on 2026-08-09 the old C compiler's `T_VOID` meant both "returns
nothing" and "type parameter not yet bound", so `Result(void, E)` was made spellable by
re-marking the sentinel, as a type with no values -- the cheap route; a real unit type was
rated "cleanest, most work" and not taken. The self-hosted compiler marks an unbound `$T` as
`?`, and the C already stores the void ok payload in a `char okv`, so nothing stands in the
way now. Inside an instance whose `$T` is `void`, a `$T` value may be bound (`v := r
or_else ...`, an `Ok(v)` arm), passed to `Ok(v)` (emitted as `Ok()` after evaluating `v`),
returned from a `$T`-returning function (emitted as `return;`), and be an `or_else`
clause's value there. Code that names void itself keeps today's rules: a direct call to a
non-generic function returning nothing still cannot be bound, in an instance or not
(`die`/`exit` excepted). `result.map_err`, `map_err_with` and `expect` now work at
`Result(void, E)`; Urani's two stand-ins go.

> Pinned-by: grep -q "^void_expect = passed$" corelib/test/result.out
> Pinned-by: grep -q "^retry: true true true$" tests/result_void_generic.out
> Pinned-by: test -f tests/reject/void_bind_in_void_generic.ty
> Pinned-by: test -f tests/abort/result_void_generic_die.err

### 254. `str()` of a NaN printed its sign bit, which is the platform's — **FIXED 2026-11-25**

Urani's determinism work: `str(0.0 / 0.0)` printed `-nan` on x86-64 (whose 0/0 sets the
sign bit) and `nan` on arm64 (whose does not), and `str(-n)` printed `-nan` everywhere, so
the same computation printed differently on two machines. The runtime formatted a NaN with
`%.17g`, which shows the sign. A NaN now prints as `nan` whatever its bits: the sign of a
NaN carries no meaning a program can rely on, and printing it made output platform-dependent.

> Pinned-by: test "$(cat tests/nan_str.out)" = "$(printf 'nan\nnan\nnan\nnan nan')"

### 255. A read-only local copy of a `bytes` field was deep-copied once it was passed to a function — **FIXED 2026-11-26**

Found porting Pandora's TrueType reader: `d := f.data; rd(d, 0)` copied 1 MB a call
(24 ms a 1000 calls, now 0). The read-only borrow (FRICTION 251) now lets the binding
appear bare as an argument of `len` or of a function's plain by-value parameter
(emit_elide.ty@_rb_byval_arg): arguments pass without a copy and a callee that keeps
one copies it, so that is the same as passing the place it borrows. `inout`, `sink`
and variadic parameters still refuse it.

> Pinned-by: grep -q "^passed by value: 5$" tests/ro_borrow.out
> Pinned-by: grep -q "^sink: 3 2$" tests/ro_borrow.out

### 256. The surface-lock gate listed only tracked packages — **FIXED 2026-11-26**

A new, untracked corelib package passed `make surface-check` and failed once staged.
surface_lock.py now lists untracked, unignored files too; the catalogue check reads the
lock, so it follows.

> Pinned-by: grep -q '"--others", "--exclude-standard", "corelib/\*/\*.ty"' scripts/surface_lock.py

### 257. `.field` on a variable that hides an outer one named only the symptom — **FIXED 2026-11-26**

Urani's main loop: a later `sc := sun.color` hid the outer `sc` (the script), and
`sc.ui_cursor` failed with `'.ui_cursor' on a non-struct value`, far from the cause. The
error now names both declarations: `'sc' here is the [float] declared at line 11, which
hides the Script declared at line 9`.

> Pinned-by: test -f tests/diag/field_on_shadow.err

### 258. An unknown method on a builtin type passed the checker and failed in the C emitter — **FIXED 2026-11-26**

Urani's UI wrote `c.scrolls.remove_key(k)` (a map's form is `delete m[k]`). The checker
typed the call `?` and moved on, and the emitter refused it with no line: `tychoc:
unsupported call 'remove_key' with 2 argument(s)`. `xs.nope()`, `s.zap()` and the field
form all did the same. Now a method that no builtin and no function answers on an array,
map, string, bytes, int, float or bool is an error at its line: `no method 'remove_key'
on [int: float] -- no builtin and no function remove_key([int: float], ...) is in scope`.

> Pinned-by: test -f tests/diag/method_unknown_on_field.err
> Pinned-by: test -f tests/diag/method_unknown.err


### 259. "Did you mean" offers a function the call cannot reach, over the hint that would help — **FIXED 2026-11-27**

Urani, four times in one day. A package `other` defines `fn fmax(a: float, b: float)`;
`main` imports it and calls `imax(1, 2)`:

    main.ty:5: error: unknown procedure 'imax'; did you mean 'fmax'?

`fmax` is `other`'s, not callable unqualified from `main`. The same call in a file with no
near-miss gets the useful answer: `core:math has max -- add import "core:math" and call
math.max(...)`. The fuzzy suggestion won and hid it, so each package grew its own
`fmax`/`imax`/`fmin` duplicating `math.max`/`math.min`. The suggestion now draws only on
the functions a bare call can reach -- the calling package's own -- so the `core:math`
hint shows (resolve.ty@_bare_fn_cands).

Two corelib candidates can still tie on spelling: `imax` is one edit from both
`arrays.max` and `math.max`, and the tie fell to directory scan order -- so the hint
named `arrays.max`, whose one parameter cannot take `imax(1, 2)`. An equal-distance
tie now prefers the candidate whose parameter count matches the call
(`resolve.ty@_call_bare` passes the count into `zzchan.ty@corelib_hint`).

> Pinned-by: test -f tests/reject/pkg/dym_unreachable/main.ty

### 260. The "a map's type is not a value" hint misses a nested value type — **FIXED 2026-11-27**

`m := [string: int]` got `[string: int] is the TYPE, not a value -- for an empty map write
[]string: int`; `m := [string: [int]]` or `[string: [[f32]]]` got only `expected an
expression -- 'string' is a reserved keyword`. `[K: V]` with a primitive K now gets the
hint for any value type V, spelled back from its tokens: `` `[string: [[f32]]]` is the
TYPE, not a value -- for an empty map write `[]string: [[f32]]` ``.

> Pinned-by: test -f tests/diag/map_type_as_value_nested.err

### 261. Long positional struct constructors: every new field edits every call — **FIXED 2026-11-27**

Urani's `GpuScene` has 25 fields, the page streamer's `Stream` 22, the entity `Store` 16.
Each field added meant editing every `T(...)` by position, and nothing guards two
same-typed neighbours swapped (`[]int, []int` reads either way).

Construction by field name already existed -- `Stream(vbase: v, ibase: i, ...)`, checked
field by field, in any order -- and ends the swapped-neighbour risk. The other half was
that it had to give every field. Fields take defaults now: `width: int = 640`, and
`Cfg(name: "x")` gets the rest; `P()` takes every default when every field has one;
positional construction still gives every field. A default is closed -- a literal, a
negated literal, an empty container, an array or tuple of those, or a construction whose
arguments and omitted defaults are closed (FRICTION 267) -- because it is filled into
each construction before checking (types/defaults.ty), where a name would resolve in the
wrong scope; it is typed at its field. A missing field without a default
is named: `P: named construction must give all 2 field(s), got 1 -- 'y' has no
default`.

> Pinned-by: test -f tests/struct_defaults.out
> Pinned-by: test -f tests/pkg/struct_defaults.out
> Pinned-by: test -f tests/diag/field_default_not_closed.err

### 262. A trap names no file or line without `-g` — **FIXED 2026-11-27**

`tycho: index 49 out of bounds (len 45)` from a fuzzed cooked file: the fix needed a `-g`
rebuild to find `skin.ty:190`. A normal build now prints `at skin.ty:190` too. The emitted
C has a `#line` before every statement in every build, and each runtime helper that can
trap (indexing, division, shifts, `f2i`, pop, string reads, `chr`, channel close) is
called through a macro that passes `__FILE__`/`__LINE__` as two trailing arguments, read
only on the trapping path; the compiler's own inline checks (slices, non-exhaustive
match, a full bounded array) use their `__FILE__`/`__LINE__` directly. Measured on a loop
of checked int/float/string reads, divisions and modulos (1M x 40) and on
bench/dijkstra: the same time as before. Outside `-g` a corelib file is named
`core:strings/strings.ty`, so the C is the same wherever TYCHO_CORELIB points and no
home directory lands in a binary. `die()` is a deliberate exit and names no line.

> Pinned-by: test -f tests/abort/shift_negative.err
> Pinned-by: test -f tests/abort/slice_hi_oob.err

### 263. Nothing warns that an early return can leave a spawned task waiting forever — **FIXED 2026-11-27**

A task is joined when its scope ends. Urani's page loader waits on `recv(jobs)` until
`jobs` is closed; the 400-line frame loop beside it has dozens of `or_return`s, and any of
them leaving the scope before `close(jobs)` would hang the join. Urani wraps the loop in a
function and closes, drains and joins after it whatever it returns. Now each `return` or
`or_return` between `t := spawn worker(jobs)` -- a worker that blocks receiving on `jobs`
-- and a later `close(jobs)` in the same block warns: `this return leaves while task 't'
waits on channel 'jobs', closed only at line 22 -- the task is joined as its scope exits,
so the return waits forever`. Narrow like the channel lint: only when the close is there,
at the spawn's own level, and the worker is one the scan can follow (zzchan.ty@_sblock).

> Pinned-by: test -f tests/warn/spawn_return_strands.err

### 264. A UDP read threw away the sender, so no UDP server could be written — **FIXED 2026-11-27**

Urani's netcode: the server answers each client at the address its packets come from,
and `udp_read` / `udp_read_checked` passed `NULL` to `recvfrom` ("the sender address is
discarded in v1"). `udp_recv_from(fd, max)` returns `Datagram(data, host, port)` with the
checked read's outcomes (a timeout is `Err(Timeout)`).

> Pinned-by: grep -q "udp_from=\[from-a\] host=127.0.0.1 port_is_a=true" corelib/test/net.out

### 265. A font with one glyph past 4096 points did not open at all — **FIXED 2026-11-27**

Urani loaded the Nerd Fonts symbol font (10,413 icons, TrueType outlines) as its UI's
icon fallback, and `font.open` refused it: `glyph 992: truncated or more than 4096
points`. One icon has 4,668 points; `open` validates every glyph, so one heavy glyph
lost the whole font. The cap was core:font's own, not the format's: TrueType counts a
glyph's points in u16 contour ends. MAX_POINTS is 65535 now -- every read is still
bounds-checked against the glyph's bytes, and the rasterizer's work stays bounded by
the bitmap side.

> Pinned-by: grep -q '^const MAX_POINTS = 65535' corelib/font/font.ty

### 266. A defaulted field still edits every positional construction — **FIXED 2026-11-27**

Urani, the day field defaults landed (FRICTION 261). Its `Script` has over 50 fields and
one positional construction (`no_script()`); four fields added with defaults (`f_save`,
`me`, `rw`, `no_input`...) each still meant editing that call, once in the wrong order
(`field 'no_input' of Script is bool, got float`), because positional construction gives
every field. Defaults end the edit only for named construction. Letting a positional
construction leave out trailing defaulted fields would end it for both; the cost is that a
forgotten trailing argument reads as the default.

Fixed: a positional construction may leave out the fields at the end that have defaults;
the defaults pass (types/defaults.ty) appends them, so `Script(..., last_given)` keeps
compiling as defaulted fields are added after it. A field left out that has no default is
refused as before.

> Pinned-by: grep -q "^pos 640 1 pos2 800 1.5 0$" tests/struct_defaults.out

### 267. A struct value cannot be a field default — **FIXED 2026-12-06**

`rw: netcode.Rewind = netcode.Rewind()` was refused: a default had to be closed (a literal,
a negated literal, an empty container, or an array or tuple of those), since it is copied
to each construction site. `Rewind()` is itself every-field-defaulted, so it is as closed
as `[]`.

Fixed: a construction of a struct counts as closed when every given argument is closed and
every omitted field has a closed default. The call is resolved in the file that DECLARED
the default, through the same `_dkey` mapping the fill uses, and its target must be a
struct -- a function, generic or enum call is still not closed, and a non-closed argument
or an omitted field with no default still refuses the declaration. A construction that
expands forever (`struct A: a: A = A()`, or A/B mutual) is refused by name instead of
hanging. When the default is copied into another package's file, each call's qualifier is
rewritten for that file: unqualified inside the callee's package, through the target file's
own alias when it has one, and with an `import` added to that file when it has none. That
last step is what keeps the rule sound: an unqualified copied `Inner()` would capture the
target package's own `Inner` and silently read a different struct's fields. Literal and
empty-container defaults keep their meaning exactly.

> Pinned-by: grep -q "^friction267 1 2 3 5 2$" tests/struct_defaults.out
> Pinned-by: grep -q "^267 1$" tests/pkg/struct_defaults.out
> Pinned-by: test -f tests/diag/field_default_not_closed.err
> Pinned-by: test -f tests/diag/field_default_call_arg_not_closed.err
> Pinned-by: test -f tests/diag/field_default_call_omits_nodefault.err
> Pinned-by: test -f tests/diag/field_default_recursive.err
> Pinned-by: test -f tests/diag/field_default_mutual.err

### 268. An incompatible pointer in a shim was a warning lost in the build log — **FIXED 2026-11-27**

Urani's `gpu_shim.c` passed `const int64_t *draws` to a function taking `const double *`.
clang said `-Wincompatible-pointer-types`, a warning, among ~70 lines of other build output;
the shadow maps then read every draw as 0 indices and cluster 0, and the bug was found from
the picture, not the log. tychoc compiles a package's shims: making the warnings that are
always bugs in C (`incompatible-pointer-types`, `int-conversion`,
`implicit-function-declaration`) errors there would have stopped it at the build.

Fixed: tychoc passes `-Werror=incompatible-pointer-types -Werror=int-conversion
-Werror=implicit-function-declaration` to every build, shims included (gcc 14 already
refuses all three); tests/shim_werror.sh builds a package whose shim passes an `int64_t*`
for a `double*` and expects the build refused, then the right shim built and run.

> Pinned-by: test -f tests/shim_werror.sh

### 269. Unused-function warnings from another repo's sources drown a build — **FIXED 2026-11-30**

Urani's script VM imports Tycho's compiler (`../../../tycho/compiler/...`), so every Urani
build prints "'dump' is never called", "'census' is never called", "'check_syms' is never
called" and a dozen more about the compiler's functions -- nothing Urani can act on, and the
noise FRICTION 268's warning hid in. Unused-function warnings could be limited to the
packages under the entry's own root, or to packages that are not imported read-only.

Fixed: `is never called` is reported only for functions in the entry's project -- the
nearest directory at or above the entry that holds `.git` (`types/load.ty@project_root`);
with none, every file counts, as before. Urani's build went from twenty-odd such
warnings, most of them the compiler's, to its own ten. tests/dead_foreign.sh: a project's
dead function reported, an imported other project's not, both with no `.git`.

> Pinned-by: test -f tests/dead_foreign.sh


### 270. No Unicode escape in a string literal — **FIXED 2026-11-27**

A Nerd Font icon is a private-use code point (U+F0150, nf-md-clock_outline). A string
literal takes `\n \t \r \\ \"` only, so Urani writes `utf8.encode(0xF0150)` through an
`icon(cp)` helper; the alternative, the raw UTF-8 bytes in the source, is an invisible
character an editor may not show. A `\u{F0150}` escape (any scalar value, encoded as UTF-8)
would say what it is.

Fixed: `\u{H}` to `\u{HHHHHH}` in a string literal (and an f-string's text) is that
Unicode scalar value in UTF-8. The lexer writes the bytes into the token, so nothing after
it meets the escape; 0, a surrogate or past 10FFFF is refused.

> Pinned-by: test -f tests/str_u_escape.out
> Pinned-by: test -f tests/diag/str_u_escape_bad.err

### 271. `core:image` could not resize, so a material's maps had to match by hand — **FIXED 2026-11-30**

Urani, Bistro's materials: a material's maps share one texture-array layer, so one size,
but Bistro ships a 16 x 16 flat Specular beside a 2048 base colour, and the arrays take
power-of-two squares. There was no resample in `core:image`; the engine refused the material
(it drew white). `image.resize(img, w, h)` resamples any RGBA image: a box filter shrinking
(each pixel the mean of the area it covers, partial edges weighted), linear growing,
separable, channels as stored.

> Pinned-by: grep -q "^resize_down=2x1 50,50 100,100,255$" corelib/test/image.out

### 272. core:linalg's own vector-width warning reached every program that used it — **FIXED 2026-11-30**

Urani's build: `corelib/linalg/linalg.ty:51: warning: vector[4]? is 32 bytes ...` -- `cross`
instantiated at `vector[4]float` by the caller, reported inside corelib, where the caller
can do nothing. The resolver's warnings already skip files under corelib unless the entry is
there (resolve.ty@_warn); the type checker's (`_cwarn`, the vector-width lint among them)
did not. Now they do, and the vector-width lint is muted there BEFORE it marks the type as
reported, so the caller's own `vector[4]float` is still told.

> Pinned-by: grep -q "vec_width_corelib/main.ty:9: warning" tests/warn/pkg/vec_width_corelib.err

### 273. `core:io` could not make a symbolic link — **FIXED 2026-11-30**

Urani's `import`: a scene's dev layer names its maps under its own folder, and Bistro's
textures are gigabytes of PNG beside the converted glTF -- a link, not a copy. `core:io` had
`rename`, `copy` and `lstat` (which reports links) but no way to make one; the alternatives
were copying or shelling out to `ln -s`. `io.symlink(target, link)`: symlink(2), and
CreateSymbolicLinkA on Windows (unprivileged in developer mode).

> Pinned-by: grep -q "^symlink_read=through$" corelib/test/io.out

### 278. A discarded `pop(xs)` was `void` to the emitter and the element to the checker — **FIXED 2026-12-06**

The type-agreement gate (`make type-agreement`, scripts/type_agreement.py)
reported 11 disagreements on `main`, all bare `pop(x)` statement calls in
corelib/arrays, corelib/path, corelib/filepath and tools/tycho-scheme: the
checker typed the call as the element, the emitter as `void`, because the
discard lowering returned the drop/recycle helper. Found by `make test` while
shipping the compact descriptor; the same 11 reproduce on `main`. The emitter
now reports the element type and still emits that helper; the statement value
is unused, and `_discard` casts the heap form's statement expression to
`void`.

> Pinned-by: python3 scripts/type_agreement.py --gate

### 279. Emitted Clang unroll hints spammed `-Wpass-failed=transform-warning` on early-exit loops — **FIXED 2026-12-18**

`emit_scope.ty@_unroll_hint` emitted `#pragma clang loop unroll_count(4)` even on loops with early returns or `or_return`, causing Clang to emit repeated `loop not unrolled` warnings on user builds (including Urani's `vm/interp.ty` and `renderer.ty`). `_unroll_hint` now skips Clang unroll hints on loops where `_exits_b` is true, and the generated header disables `-Wpass-failed` under `__clang__` so advisory compiler hints stay quiet while GCC keeps `#pragma GCC unroll 4`.

> Pinned-by: grep -q 'Wpass-failed' compiler/emit/emit_unit.ty

### 280. `core:io` lacked a persistent read-only file descriptor and read-only `mmap` for streaming positional reads — **FIXED 2026-12-18**

`io.read_at(path, off, n)` calls `open`/`fstat`/`malloc`/`pread`/`close` per call, making high-frequency virtual-mesh page streaming (50–1,000 reads/frame from a 34 GiB world file) impractical in Tycho. `core:io` now exposes `io.File` (`open_read`, `file_size`, `file_read_at`, `file_read_at_into`, `file_read_at_ptr`, `file_close`) and read-only `io.Mmap` (`mmap_open`, `mmap_size`, `mmap_ptr`, `mmap_read_at`, `mmap_close`) using the same opaque-handle model as `io.LineReader`, supporting reusable `[u8]` buffers, zero-copy FFI staging pointers, and zero-syscall mapped reads.

> Pinned-by: grep -q "^file_stream size=16 a=456789 b=cdef into=4,50,53$" corelib/test/io.out
> Pinned-by: grep -q "^mmap size=16 ptr=1 s=abcdef$" corelib/test/io.out

### 281. Binary packing allocated per word and FFI `ptr` staging buffers had no corelib bulk copy — **FIXED 2026-12-18**

Packing GPU/mesh binary streams with `endian.put_u32_le` allocated a fresh `bytes` per scalar, and uploading `[f32]`/`[u32]`/`Buffer`/`bytes` into mapped Vulkan/Metal `ptr` buffers required per-type C shims. `core:buffer` now appends fixed-width LE/BE integers and IEEE-754 floats in place (`write_u16_le`..`write_f64_le`) and provides null/bounds-checked FFI `ptr` transfers (`copy_to_ptr`, `copy_buf_to_ptr`, `copy_f32s_to_ptr`, `copy_u32s_to_ptr`, `copy_from_ptr`) without adding reference types to safe Tycho.

> Pinned-by: grep -q "^pack_len=44 u16=52,18,18,52 i32=255 f32_hi=63$" corelib/test/buffer.out

### 282. `core:fmath` and `core:linalg` lacked `f32` math and a 64-byte SIMD `Mat4f` — **FIXED 2026-12-18**

Graphics and physics hot paths use 32-bit floats and 64-byte column-major matrices (`[0, 1]` clip depth), while `core:fmath` was `float`-only (`f64`) and `linalg.Mat4` stored `[16]float` (128 B). Added `f32` companions in `core:fmath` (`abs_f32`..`atan2_f32`) and SIMD `Mat4f` (four `vector[4]f32` columns) with `mat4f_mul`, `mat4f_transform`, `mat4f_perspective_zo`, `mat4f_look_at` and `mat4f_to_f32s` in `core:linalg`.

> Pinned-by: grep -q "^mat4f_extra=true$" corelib/test/linalg.out

### 283. No order-preserving parallel map, no `extern fn` `inout [T]` slice ABI, and bindgen skipped nested POD structs — **FIXED 2026-12-18**

Added `thread.par_range` / `thread.par_map` (pure-Tycho chunked `parallel` + buffered channel, copy-in/copy-out task arenas preserving element order), added `extern fn` `inout [T]` for scalar/sized-scalar/POD arrays lowering to `(T *, tycho_int)` in place, and enabled nested known POD struct fields in `tycho-bindgen`.

> Pinned-by: sh tests/extern_inout_slice.sh

### 284. Large multi-package programs rebuilt a single 12 MB C unit on every edit — **FIXED 2026-12-18**

Front-end + C emission for Urani (~30k LOC) takes ~1.1 s, while single-TU `-O3 -flto=auto` took 50–68 s per edit. Added `tychoc --cache <dir>` (and `--fast`), which splits emitted C into a shared header, one support/runtime unit, and one `.c` per Tycho package (plus cached `.o` files for shims), compiles only changed units in parallel by FNV-1a content hash, and links without touching `runtime/tycho_rt.c` or single-TU output (Urani cold ~16.5 s, warm ~1.4 s).

> Pinned-by: sh tests/split_cache_build.sh

### 285. `packed struct` rejected inline `[N]T` arrays and FFI POD structs rejected nested POD / `ptr` fields — **FIXED 2026-12-18**

GPU/ABI structs (such as Vulkan/WebGPU descriptors and 4×4 `f32` matrices inside packed UBO records) require inline fixed-size `[N]T` fields without heap slice headers, nested POD structs, and opaque `ptr` fields. `packed struct` now supports inline `[N]T` fields (emitted as `__attribute__((packed))` fixed-size C arrays with bounds-checked indexing, `for-in`, `len()`, `size_of$`/`offset_of$`/`to_bytes`, and zero `-Waddress-of-packed-member` warnings), `_ffi_pod_struct` accepts nested POD structs and `ptr` fields, and `tycho-bindgen` adds opt-in `--ptr-fields`.

> Pinned-by: test -f tests/packed_fixed_array.out
> Pinned-by: grep -q -- '--ptr-fields' tools/tycho-bindgen/run.sh

### 286. `subscript` refused generic receivers (`Slot($T)`, `Pool($T)`) — **FIXED 2026-12-18**

Container and optional-slot wrappers (`Slot($T)`, `Pool($T)`) could not define an in-place `subscript` projection without duplicating the declaration per concrete type, forcing workarounds like single-element boxes (`[VmState]`). Generic receivers are now supported on `subscript` declarations using the same type-parameter unification as generic functions, preserving value semantics with no reference types.

> Pinned-by: test -f tests/subscript_generic.out

### 287. Persistent `io.File` lacked write operations and `io.file_read_at_ptr` lacked a destination byte offset — **FIXED 2026-12-18**

Streaming into sub-ranges of a mapped GPU staging ring buffer requires a byte offset on `io.file_read_at_ptr`, and streaming asset exporters writing multi-gigabyte binary worlds require persistent writable file descriptors without whole-file buffering. Added `dst_off` to `io.file_read_at_ptr` and added `io.open_write`, `io.open_rw`, `io.file_write`, `io.file_write_at`, `io.file_write_u8`, `io.file_write_at_ptr`, and `io.file_flush` on `io.File`.

> Pinned-by: grep -q "^file_rw w=2 sz=10 s=01234567AB$" corelib/test/io.out
> Pinned-by: sh tests/extern_inout_slice.sh

### 288. Guarded/strided/`debug.assert` bounds elision, `--json` compiler reports, and sub-100ms `--cache` no-op rebuilds — **FIXED 2026-12-18**

Extended `emit_elide.ty` to propagate dominating guard conditions (`if i >= 0 and i < len(xs):`), early-exit guards (`if i < 0 or i + 2 >= len(xs): return`), runtime-checked `debug.assert(...)` boundary invariants, and overflow-free strided/symbolic loop bounds (`i * S + K < len(A)`, `i < len(A) / S`, and `n <= len(A) / S` feeding `for i := 0; i < n:`). Added `--json` output for `--bounds-report`, `--copy-report`, and `--effect-census`, and optimized `tychoc --cache` with a content-hashed input manifest short-circuit, cached fast-linker detection (`mold`/`lld`), cached `pkg-config` flags, and no-op link skipping.

> Pinned-by: sh tests/bounds_rattle.sh

### 289. Repeated `thread.par_map` / task cycles grew the joining thread's block pool without bound — **FIXED 2026-12-21** (found in Urani)

Task roots and channel-cell arenas are allocated on worker threads and freed by `tycho_task_free`, `wait` or channel teardown on the joining thread. `block_put` pooled those blocks in the joining thread's `g_block_pool`, which fresh workers cannot see and the joining thread rarely reused, so every cycle grew it (Urani: `cpu.(pool)` 16.9 -> 60.8 MB over 7 relights). Each `HBlock` now records its allocating thread; `block_put` returns a block freed on another thread to the OS instead of pooling it, keeping same-thread pooling unchanged.

> Pinned-by: sh tests/cross_thread_pool_scale.sh

### 290. Repeated `+` in a loop built a long string quadratically and slowed warm load — **DOCUMENTED 2026-12-22** (found in Urani)

Building a long cache key by repeated `+` in a loop caused a 15.6 s warm-load regression; an incremental CRC avoided the repeated concatenation. The in-place `s = s + x` append is only inferred for a uniquely owned accumulator, and general `+`/shared accumulators copy the whole prefix each time. `core:buffer.Buffer` is the documented long-string builder (`reserve_cap`, `write`/`write_byte`, `as_string`; `docs/reference/strings.md` "Building long strings"), with `core:buffer` as the parity entry; no duplicate `strings` builder was added. A large-build case is pinned in `corelib/test/buffer`.

> Pinned-by: grep -q "^## Building long strings$" docs/reference/strings.md
> Pinned-by: grep -q "^build_len=3000 head=abcde tail=hijkl$" corelib/test/buffer.out
> Pinned-by: grep -q "build_len=" corelib/test/buffer/main.ty

### 291. Per-frame `bytes` conversions leaked temporaries into the long-lived session arena — **DOCUMENTED 2026-12-22** (found in Urani)

`from_bytes$(...)(w_zero_bytes(112))` allocated 112 B × 2 per visible group per frame on cache-miss frames; because the conversion temporaries landed in the session arena, they accumulated until exit. Fixed in Urani by returning a POD struct from fixed `[4]` fields and removing the per-frame bytes. Tycho's guidance now lives in `docs/performance.md` "Per-frame temporaries in a long-lived arena" (hoist constants, inline fixed arrays/POD fields, reuse scratch buffers, measure with `TYCHO_ARENA_STATS`/`prof.arena_held()`/`--copy-report`), with a fixed-array example and a memory-model note.

> Pinned-by: grep -q "^## Per-frame temporaries in a long-lived arena$" docs/performance.md
> Pinned-by: grep -q "advance(&g, to_f32(1.0))" docs/performance.md
