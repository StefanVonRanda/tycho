# Debugging Tycho programs

> `tychoc -g` emits source-level DWARF for both backends. The default LLVM
> backend writes debug metadata (`.ty` file/line, locals, struct fields) into
> the IR, so gdb/lldb see Tycho source directly; the C backend
> (`--backend=c`) emits `#line N "src.ty"` directives into the generated C and
> hands it to your system `cc`.

## `tychoc -g`

`-g` emits `.ty` source locations and unoptimized DWARF:

- **LLVM backend (default):** `!DIFile`/`!DILocation` records map statements
  to TIR lines, functions get the C-style `h_<sanitized name>` symbols
  (`h_main`, `h_lib__hi`), locals are `h_<name>`, and struct fields are
  `f_<field>`. The build uses `-O0 -g`-equivalent IR attributes so stepping is
  faithful and locals aren't optimized away.
- **C backend (`--backend=c`):** emits `#line N "src.ty"` directives into the
  generated C, one before each statement, and builds with `-O0 -g` instead of
  the default `-O3` so the C compiler's line table attributes code to your
  Tycho source.

```sh
tychoc program.ty -g -o program
```

Then debug the binary as if it were hand-written C, but stepping lands on
`.ty` lines:

**Linux (gdb)** — DWARF is embedded in the executable directly:

```sh
gdb ./program
(gdb) break program.ty:7      # break on a Tycho source line
(gdb) run
(gdb) next                    # stays on program.ty lines
(gdb) step                    # descends into called functions and the runtime
```

**macOS (lldb)** — the toolchain leaves DWARF in the intermediate objects, and
a one-step compile+link discards them, so generate a `.dSYM` first:

```sh
tychoc program.ty -g --emit-c -o program           # keep the .c
cc -O0 -g -fwrapv -pthread -c program.c -o program.o   # keep the .o
cc -O0 -g -pthread program.o -o program -lm
dsymutil program                                   # writes program.dSYM
lldb ./program
(lldb) breakpoint set -f program.ty -l 7
```

`-c` and a separate link step are the point: `dsymutil` reads the DWARF out of
the object files the executable names, so a one-step `cc program.c -o program`
leaves it nothing to find and the `.dSYM` comes out empty
(`dsymutil` says `no debug symbols in executable`, and the breakpoint above
resolves to no locations).

(`-g` alone still produces a runnable binary on macOS; the `.dSYM` step is only
needed for source-level stepping. `make docs-fences` runs the gdb block on Linux
and the lldb block on macOS.)

## `tycho debug` — the gdb adapter

`tycho debug` (the `tycho-debug` tool in `tools/tycho-debug/`) wraps the raw
gdb workflow: it compiles the program with `-g` itself (default LLVM backend,
or `--backend=c` via `TYCHOC`), starts gdb, and drives an interactive session
that breaks by **source line** and shows locals under their Tycho names (the
`h_` prefix is stripped; arena machinery is hidden):

```sh
tycho debug program.ty [args...]
tycho debug -b 7 -b 12 program.ty              # entry-file lines
tycho debug -b lib/parse.ty:42 program.ty      # a package file
```

```text
tycho-debug: debugging program.ty  (q quits, h for help)
tycho-debug> b 7
breakpoint 1 at program.ty:7
tycho-debug> r
[breakpoint 1 hit]
  at program.ty:7  (main)
tycho-debug> loc
  x = 41
  y = 42
tycho-debug> p x             # Tycho names/fields/indices (raw h_x works too)
41
tycho-debug> n
[stepped]
  at program.ty:8  (main)
```

Commands: `b <line>` break, `r` run, `n` next, `s` step, `c` continue,
`p <expr>` print a Tycho expression (`x`, `pt.x`, `xs[0]`, `inout` params
dereferenced; raw `h_`/`f_` spellings also work), `loc` locals formatted as
Tycho values (structs without `f_`, strings without pointer prefixes, arrays
as `[...]`, enums by variant name and payload, maps as `[k: v, ...]`, and
`inout` params dereferenced), `bt` a backtrace
with demangled `pkg.name` symbols and `.ty` file:line, `l` source around the
current line, `$ <gdb cmd>` raw gdb passthrough, `q` quit. Ctrl-C interrupts
the running program (the tool forwards SIGINT to the inferior); Ctrl-D quits.
Falls back to `lldb-mi` when `gdb` is absent on PATH.

```text
tycho-debug> bt
  #0  program.ty:7  (main)
  #1  runtime  (main)  [runtime]
```

Frames whose source is not a `.ty` file are tagged `[runtime]` for Tycho glue
or `[native]` for the C library underneath, so they cannot be mistaken for
user code.

It is a gdb adapter, not a re-implementation: expressions are the emitted
`h_`/`f_` names (`h_x`, and `*h_x` for an `inout` on the C backend), and `$`
hands anything gdb understands straight through. It needs `gdb` on `PATH`; `TYCHOC` selects the compiler and
`TYCHODEBUG` the debugger binary, same as `TYCHOFMT` does for the formatter.
The debugger is itself a Tycho program (`make tycho-debug`) over a small
spawn/pipe/signal shim (`debug_shim.c`), gated by `make debug-check`.

## Runtime traps

A bounds, division, shift, empty-pop or slice trap names its source line in
every build, and a failed `requires(cond)` precondition names both its source
location and the condition text:

```text
tycho: index 5 out of bounds (len 3)
  at examples/parse.ty:42
tycho: precondition failed at main.ty:8: requires(n >= 0)
  at main.ty:9
```

The emitted C has a `#line` before every statement, and a runtime helper that
can trap is called through a macro passing `__FILE__`/`__LINE__` to it
(`runtime/tycho_rt.c@TYCHO_EXIT`). The place is an argument read only on the
trapping path, so the path that does not trap pays nothing. A `-g` build also
records each statement as it runs, which covers the traps no helper owns (an
allocation failure, a channel misuse inside the runtime).

Set `TYCHO_BACKTRACE=1` to add the C frames. They are addresses and symbols;
resolve them against the binary with `addr2line -e ./program <address>`.

## Incremental cache: `--cache` and `--cache-explain`

`tychoc --cache DIR file.ty -o out` caches emitted per-source-file C (functions
and their owned/generic instances are grouped by declaring `.ty` file), object
files, the runtime/support units and C shims under `DIR`. `DIR/build.manifest` is
schema `tycho-cache-manifest/v3`: per Tycho source file it stores the exact
content hash, a normalized token fingerprint (token kind, spelling and order;
structural `NEWLINE`/`INDENT`/`DEDENT` tokens; attached `# deprecated:` notes —
the only comments that reach diagnostics), a source-location digest (the line
of every non-structural token), and per-file `iface`/`content` hashes. The
declaration records are per source file and deterministic/sorted into manifest
lines:

```text
S|exact|tok|loc|iface|content|path
Q|kind|name|iface|content|file    # fn/struct/enum/type/handle/const/subscript
G|iface|content|pkg|dir           # package interface/content
```

`Q` `iface` hashes the signature or type layout and public interface (function
parameter/return types, attributes, requires/preconditions, struct fields and
defaults, enum variants/payloads, const type and value, imports via the file
hash); function bodies and `# deprecated:` notes are excluded from `iface` and
included in `content`. All lists are sorted, and entries are canonical over the
AST (source lines/comments excluded), so identical programs produce identical
entries. `G` rolls files up per package by directory; the package interface is
the hash of its files' interface hashes. The manifest also records exact-only
inputs (`runtime/tycho_rt.c`, `tycho_rt_split.h`, C shims, every package `deps`
file), directory listings of loaded package directories, cached artifact paths,
and whether the successful build printed warnings. Flags/target/PGO/env/cc are
in the flag key; failures never write the manifest. v2 manifests safely miss
with `manifest-version` and are rewritten as v3.

`--cache-explain` (or `TYCHO_CACHE_EXPLAIN=1`, `--cache` required) prints
deterministic lines with schema `tycho-cache-explain/v1`; new line kinds are
additive to the v1 text protocol:

```text
cache-explain: schema=tycho-cache-explain/v1
cache-explain: result=hit          # or miss
cache-explain: match=semantic      # exact | semantic | none
cache-explain: reason=token-and-location-equal
cache-explain: changed=/path/main.ty
cache-explain: reused-object=/cache/pkg_3_main_6.o
cache-explain: reused-objects=4
cache-explain: built-objects=0
cache-explain: interface=unchanged            # changed | unknown (cold/old)
cache-explain: interface-changed-pkg=/path/geom
cache-explain: decl-body-changed=/path/geom/a.ty:fn:sq
cache-explain: decl-interface-changed=/path/geom/a.ty:fn:mix
cache-explain: decl-added=/path/geom/a.ty:fn:extra
cache-explain: decl-removed=/path/geom/a.ty:fn:old
cache-explain: early-cutoff=body-only         # interface-unchanged/-changed/unknown
cache-explain: comptime-cache-hits=7
cache-explain: comptime-cache-misses=0
cache-explain: comptime-cache-persistent-hits=2
cache-explain: comptime-cache-inprocess-hits=1
```

Declaration lines are emitted only when a build compares a v3 manifest against
the freshly parsed AST; a cold/old/malformed manifest reports
`interface=unknown` and no declaration diff. `--cache-explain --json` emits one
JSON object instead (schema `tycho-cache-explain-json/v1`) with fields
`schema`, `result`, `match`, `reason`, `interface`, `earlyCutoff`, `changed`,
`reusedObjects`, `builtObjects`, `changedPackages`, `declChanges` (objects
`{file,kind,name,change}`; `change` is `added|removed|interface|body`) and
`comptimeCache` (`{hits,persistentHits,misses}`); the trailing `built <path>`
line is unchanged. The text schema remains v1 for compatibility; consumers
should ignore unknown `cache-explain:` keys, and JSON has its own schema tag.

An **exact hit** (`match=exact`, `reason=all-inputs-match`) skips the
frontend, emitter, C compiler and linker. A **semantic hit** (`match=semantic`)
also skips all four stages when every changed source file has the same token
fingerprint and the same token line numbers, and the previous build had no
warnings; the manifest then refreshes their exact hashes so the following
build is an exact hit. Comments, trailing whitespace, horizontal spacing and
trailing blank/comment-only lines therefore cost only the manifest read/hash.

**Early cutoff.** When only a function body changes, the declaration `iface`
hash and package interface stay equal (`interface=unchanged`,
`decl-body-changed=...`, `early-cutoff=body-only`). The frontend still parses,
resolves, typechecks and emits the whole program (iface unchanged does not
claim incremental typechecking), but the emitted shared header content hash is
unchanged, so only the changed source file's unit is recompiled: `--cache-explain`
lists its object under `built-object=` and every other source-file unit plus
support under `reused-object=`; the cached header (`hdr.h.hash`) and unchanged
file `.c`/`.o` keys stay intact, and the final binary matches a clean single-TU
build. An interface/const/type change changes `iface`, reports
`interface=changed` and the affected package(s), and rebuilds the `hdr.h`
dependents.

**Native comptime cache.** `comptime` function results used by top-level
`const` initialisers are cached in-process for the build and persistently under
`DIR/comptime/<key>.val` (format `tycho-comptime-cache/v1`, key plus strict
value record). The key is a hash of the function's full AST fingerprint, the
encoded argument values, and the unit's comptime+const source fingerprint
(every `comptime fn` body/signature and every `const` declaration in that
file, line/comment independent). Changing a comptime function body, a helper
comptime function it may call, a constant it reads, or an argument therefore
misses and re-evaluates; editing non-comptime bodies, comments or line numbers
still hits when the frontend reruns. Malformed/truncated value files fail
closed as misses and are rewritten; a failing comptime evaluation dies before
writing any entry, so errors are never cached. Only deterministic scalars and
arrays of them are stored (floats/voids are evaluated without persistent
storage); `len`/`str` builtins are not cached, and `derive(Table)` is a direct
O(members) AST rewrite from the already-parsed declaration rather than an
evaluated result, so it has no separate cache entry (its enum/struct input is
in the declaration fingerprints). Comptime cache counts in `--cache-explain`
are 0 on an exact/semantic hit because the frontend did not run.

Soundness conditions that still rebuild:

- **Token changes:** identifiers, literals, operators, indentation or line
  breaks that change the token stream (`reason=source-token-changed`);
  interface and import changes are token changes.
- **Moved lines:** emitted C carries `#line` and runtime traps name
  `file:line` in every build, so a blank/comment line that shifts a statement
  changes the location digest (`source-location-changed`). Columns affect only
  error carets; errors are never cached.
- **Debug/warnings/errors:** `-g` builds are keyed by flags and same-line edits
  behave like release builds; a line shift rebuilds and updates debug info.
  A build that printed warnings records `warned` and reruns the frontend on
  the next invocation (`reason=warnings-recorded`) so warnings and their line
  numbers are always re-emitted. A failed parse/typecheck/cc build writes no
  manifest; the last successful cache entry stays valid.
- **Inputs and files:** flag/target/PGO/`TYCHO_*` changes (`flags-changed`), a
  changed runtime/shim/`deps` file (`input-changed`), added/removed package
  files or shims (`dir-changed`), a missing/replaced output binary
  (`base-missing`/`base-changed`), missing cached objects (`artifact-missing`)
  and a removed cache directory (`no-manifest`) all force a rebuild. Old or
  malformed manifests fail safely (`manifest-version`/`manifest-malformed`).

Limits of this slice: declaration fingerprints are used for reporting and
early-cutoff evidence, not for skipping frontend phases; any token or location
change still reruns parse, resolve, typecheck and emit for the whole program
before per-package object caching cuts in. The comptime store covers evaluated
`comptime` function calls and grows by content key (no background pruning);
`derive(Table)` generation is not separately cached; the `--emit-c` inspection
path does not use the cache; there is no persistent daemon/query mode.

## Which bounds checks survive: `--bounds-report`

`tychoc --bounds-report file.ty` type-checks and emits the program exactly as a
build does, then prints every array index site instead of building: `kept get`
or `kept set` where the runtime check stays, `elided monotone` where the index
is a loop counter proven inside `len(xs)`. Sites are grouped per function, each
with a count:

```text
fn gather:
  tests/bounds_report/main.ty:13: elided monotone
  tests/bounds_report/main.ty:14: kept get
  gather: 1 kept, 1 elided
```

`TYCHOC_NO_BOUNDS_ELISION=1` turns every `elided` into `kept`. A fixture can pin
the verdicts with `# bounds: keep` / `# bounds: elide` on its lines;
`scripts/bounds_report_check.sh [compiler] [fixture]` fails if the report
disagrees with them or reports an unannotated line (default fixture:
`tests/bounds_report/main.ty`). Maps, string/bytes reads and constant vector
lanes are not listed; dynamic `vector[N]T` and `soa` checked reads/projections
are listed and can be elided by a range proof (sources `guard-range`,
`monotone-loop`, `static-range`, `precondition`).

**Safe fixed-width loads:** a dominating guard `if pos >= 0 and pos + N <=
len(data):` proves `data[pos + k]` for `0 <= k < N` (and the equivalent
overflow-free `pos <= len(data) - N` form) on `[int]`/`[u8]` arrays; each
access is reported `elided monotone`. The same proof applies to a three-clause
loop `for pos := 0; pos + N <= len(data); pos += step:` and a conditional loop
`pos := 0; for pos + N <= len(data): ...; pos += step:` (the guard bounds the
body to offsets `0..N-1`; `pos + N < len(data)` allows offset `N`). A guard
missing `pos >= 0` is refused (`kept`), because a negative `pos` satisfies the
upper bound and would read before the array, and an access past the margin
(e.g. `data[pos + N]` under `<=`) or a loop body that reassigns the array stays
checked. `tests/bounds_safe_load.sh` pins the elided/kept verdicts and verifies
that the refused loads still trap. `core:simd`'s `U8x16`/`U8x32` loads use this
pattern where array indexing is emitted; a `bytes` slice clamps rather than
trapping, so `load16`/`load32` return `None` and `load16_into`/`load32_into`
return false explicitly outside the bound.

## What the prover discharged: `--prove`

`tychoc --prove file.ty` runs the same check and emit pass as a build, then
prints the proof-obligation outcomes instead of C. `--prove --json` emits schema
`tycho-prove/v1`. It changes no lowering and writes no artifact; the default
build/emit path is byte-for-byte unchanged. `--prove` cannot be combined with
another inspection mode.

The text report starts with totals and a category/source breakdown, followed by
sites grouped per function in sorted function/file/line order:

```text
prove: 18 obligations (10 proved, 8 kept) [tycho-prove/v1]
category bounds: 1 proved, 1 kept
category field-path: 1 proved, 0 kept
category safe-load: 1 proved, 0 kept
category slice: 0 proved, 1 kept
category div: 1 proved, 2 kept
category mod: 1 proved, 1 kept
category shift: 2 proved, 1 kept
category nonzero: 3 proved, 2 kept
source div/guard-range: 1 proved, 0 kept
...
fn div_pos:
  tests/prove/main.ty:31: div proved (guard-range): direct C /
  tests/prove/main.ty:31: nonzero proved (guard-range): denominator proven nonzero
  div_pos: 2 proved, 0 kept
```

Categories:

- **`bounds`**, **`field-path`**, **`safe-load`**: array index bounds checks
  (plain name, structured field/nested path, fixed-width guarded load). Proved
  means the runtime check was elided. These three partition every site
  `--bounds-report` reports, so per-function `(proved, kept)` equals
  `--bounds-report`'s `(elided, kept)`.
- **`slice`**: array/`soa` slice bounds checks (`0 <= lo`, `lo <= hi`,
  `hi <= len(base)`). `proved` means the runtime guard was elided when those
  three facts follow from branch guards, monotone loops, fixed/minimum-length
  facts, or `requires` preconditions (sources `guard-branch`, `slice-guard`,
  `monotone-loop`, `safe-load`, `dominated-len`, `fixed-array`, `const-array`,
  `precondition`, `slice-of-slice` for nested `base[a:b][c:d]`, or `whole-slice`
  for `xs[:]`); `kept` keeps the runtime guard
  (`runtime-check`). String/bytes slices clamp instead of trapping, so their
  bounds are reported `proved` when the clamp is provably a no-op and `kept`
  (`clamp-helper`) otherwise; their lowering always clamps.
- **`div`**, **`mod`**: integer `/` and `%` operations. `proved` means direct C
  lowering; `kept` means the runtime helper (`tycho_idiv`/`tycho_imod`/unsigned
  variants) still checks zero and `LONG_MIN / -1`.
- **`shift`**: `<<` / `>>` operations. `proved` means direct C shift with a
  compile-time count (`const-count`) or a range-guarded count (`range-guard`);
  `kept` means the runtime shift helper remains.
- **`nonzero`**: the divisor's `!= 0` obligation, reported separately from the
  signed-overflow guard so a guard that proves `d != 0` but not `d != -1`
  (`div_only_nz`) shows `nonzero proved`, `div kept`.

Proof sources name the fact that discharged a site: `monotone-loop`,
`strided-loop`, `versioned-loop`, `guard-branch`, `guard-strided`, `safe-load`,
`const-array`, `dominated-len`, `fixed-array`, `hoisted`, `guard-range`,
`guard-nonzero`, `const-divisor`, `const-count`, `range-guard`,
`slice-guard`, `slice-of-slice`, `whole-slice`, `precondition`, `linear-guard`,
`clamp-helper`, `runtime-check`, `runtime-helper`, `call-site`, `entry-check`.
`linear-guard` is a scalar linear relation recorded from a branch/loop guard
(or `len(...)`); `precondition` is used when the linear relation came from a
`requires(cond)` entry fact. A site discharged by a `requires(cond)`
precondition is attributed to source `precondition` in every category
(bounds/slice/div/mod/shift/nonzero). `requires` entry checks are reported in
their own category with source `call-site` when every direct call site proved
the condition (detail names callers and proof sources) and `entry-check` when
the check is kept. The JSON schema is:

```json
{"schema":"tycho-prove/v1",
 "totals":{"proved":10,"kept":8,"obligations":18},
 "categories":{"bounds":{"proved":1,"kept":1}, ...},
 "sources":[{"category":"div","source":"guard-range","proved":1,"kept":0}, ...],
 "functions":[{"name":"div_pos","proved":2,"kept":0,
               "categories":{"div":{"proved":1,"kept":0}, "nonzero":{"proved":1,"kept":0}},
               "sites":[{"file":"...","line":31,"category":"div",
                         "verdict":"proved","source":"guard-range",
                         "detail":"direct C /"}]}]}
```

`TYCHOC_NO_BOUNDS_ELISION=1` (or `TYCHO_NO_BOUNDS_ELISION=1`) turns every
bounds/field-path/safe-load, slice and vector/SoA `proved` site into `kept`,
and disables `requires` call-site omission so every entry check stays emitted;
`--prove` and `--bounds-report` stay in agreement. `tests/prove_report.sh` and
`tests/requires.sh` pin slice/requires elision (nested/assigned slices,
generics, function values), vector/SoA obligations, counts, JSON/text
determinism and runtime trap parity.

The deterministic fact set also covers: scalar lower/upper/nonzero bounds on
field and element places (`b.n`, nested `o.b.n`, `a[i]`) for div/mod and array
index proofs; local array-literal minimum lengths; `n := len(A)` aliases kept
while `n` and `A` stay unchanged (feeding monotone loops and `A[0:n]` slices;
a constant clamp `if n > K: n = K` with `0 <= K` keeps the `len(A)` relation),
including `len(A) == K`, `len(A) / S` and `len(A) * S + c` forms; package
integer constants (`pkg.K`) in divisors, loop bounds, steps, offsets
and index ranges; additive range terms (`c + 12 + j`) over monotone-loop
margins; and the true condition of a `for cond:` loop inside its body,
including monotone counter loops whose counter declaration is not immediately
adjacent. Loop conditions are decomposed through top-level `and` conjuncts,
so `for i := 0; i < len(xs) and ...` still proves the loop range. Signed
constant comparisons produce negative/positive scalar ranges
(`x >= -5 and x < 3`), negated comparisons (`not (x < 0)`) use the flipped
operator, and a disjunction proves when either disjunct proves. Every fact
follows the invalidation rules above: mutation, rebind or shadow of the root or
an index variable, passing `&place`, a mutating builtin (`push`/`pop`/`reserve`),
a function-value call, lambda/spawn, or a length-changing array operation keeps
the runtime check; `push`/`pop`/`reserve` mention the array as a first-level
argument now also refuses a length alias on plain arrays. A plain by-value
argument to a direct call is read-only and does not invalidate length/content
facts, and reading the exact scalar field path does not invalidate a scalar
bound on that field.

**Linear scalar relations** (`lin_k` / `lin_hi`) are recorded for comparisons
between int places, `len(A)`, and small linear combinations (`<= 6` terms,
bounded coefficients/constants). Each operand is first checked *exact*: the
form's interval under the current bounds must not wrap in 64-bit arithmetic,
so `a + b <= n` is not recorded without bounds keeping `a + b` in range. The
recorded inequality is `terms <= bound`; queries can chain one stored fact with
scalar bounds (e.g. `i + j <= n` and `j >= 0` proves `i <= n`). These facts
discharge: nested upper-only guard combinations for `div`/`mod`/`shift`
(`if k >= 0` in one branch and `if k < 64` nested), compound divisor and shift
counts (`x / (n - i)`, `x << (i + n)` under a loop relation), array indexes
whose index and length relation cross loop steps, and symbolic slice endpoints
across guards (`c + a <= d` proves `c <= d - a`, and `d <= len(xs)` with
`a >= 0` proves `d - a <= len(xs)`). Loop ranges are never faked from an
upper-only bound: a variable with only an upper bound contributes an upper
limit (and leaves the lower side unknown) and is merged with existing loop
ranges rather than replacing them.

**Cross-function lengths.** A direct helper whose body returns a fixed array
literal (or an `arrays.fill` result, including through simple wrappers) gets a
minimum-return-length summary (`p:<arg>` or `c:<N>`). At a call result
declaration `x := helper(n)`, the prover records `len(x) >= n` (or the constant
minimum) and the existing `el_bn`/`el_min` loop bounds, invalidated by the same
root/index/escape checks as local array literals. A direct call to a function
with `requires(cond)` also makes the substituted condition available after the
call returns normally when the arguments are pure by-value places whose roots
are not also passed `inout`/`sink`; the scope invalidation rules still apply to
the remaining statements, and the callee's own entry check is kept when the
call site cannot prove its precondition.

Limits: this is a report over the emitter's existing proof sites, not an SMT
solver; maps, negation wrap and array element-wise/lane arithmetic are not
tracked as individual scalar obligations (maps have no bounds trap, so none is
invented), and `requires` facts only feed bounds, slice, divisor/nonzero and
shift proofs. Slice guards are elided for arrays and `soa`; string/bytes slices
always clamp by language semantics. Nested slice expressions and assigned
slices whose endpoints/static length are known are proved; symbolic endpoint
inequalities are proved when the linear operands are exact under 64-bit wrap
(bounded terms/constants and `<= 6` terms): `c <= d - a` across guards follows
from `c + a <= d` with `a >= 0` and the length relation. Multi-variable
products (`i * j`), nonlinear/floating relations, unbounded arithmetic that
could wrap, more than six linear terms, and return-length summaries for
arbitrary loops or field mutation still fall back to kept checks. The
return-length summary is a minimum length only for direct literal/`arrays.fill`
returning helpers, not an alias analysis.

## Invocation budgets (`budget(...)`)

A `budget(max_steps=N, max_heap_allocs=M, max_buffer_copies=K)` attribute on a
function aborts the program when an invocation exceeds an active limit. The
diagnostic is deterministic: `tycho: budget exceeded at <file>:<line>: function
'<name>' exceeded <metric> limit <N>`. The frame stack is thread-local; nested
annotated calls charge all active frames, and a normal early return pops the
frame. `max_steps` counts function entry plus each sequential loop-body
iteration in the annotated function; `max_heap_allocs` counts Tycho arena
allocation requests; `max_buffer_copies` counts Tycho value-copy helper
invocations (string materialization, array/map and generated aggregate/closure
copy helpers). Work on spawned or `parallel for` worker threads has its own
empty stack and is not charged to the spawning thread. Limits and exact counted
operations are specified in [§15.1](spec/11-functions.md#151-declarations).

In emitted C the prologue calls `tycho_budget_enter(...)` and declares a
`TychoBudget` frame cleaned up by `tycho_budget_leave`; loop bodies in a
`budget(max_steps=...)` function call `tycho_budget_step()`. The runtime and
generated copy helpers guard the other two counters with
`tycho_budget_top != NULL`, so unannotated programs pay only that inactive
branch. `TYCHOC_NO_BOUNDS_ELISION=1` changes bounds-elision decisions only and
never removes budget instrumentation.

## Where copies, moves and recycles happen: `--copy-report`

`tychoc --copy-report file.ty` emits the program and prints every heap-value
ownership decision per function instead of building: `copy` (deep copy), `move`
(return-slot, last-use, push or sink move), `borrow` (read-only borrow),
`recycle` (reclaimed overwrite), and `append-inplace` (`acc = acc + x`).

```text
fn copy_vs_move:
  tests/copy_report/main.ty:14: copy [int]
  tests/copy_report/main.ty:17: move [int]
  copy_vs_move: 1 copy, 1 move, 0 borrow, 0 recycle, 0 append-inplace
```

A fixture can pin verdicts with `# copy: copy|move|borrow|recycle|append-inplace`;
`scripts/copy_report_check.sh [compiler] [fixture]` checks them (default fixture:
`tests/copy_report/main.ty`).

### Copy/retention lint: `--copy-lint`

`tychoc --copy-lint file.ty` runs the same emission pass and records the same
sites, with loop depth and a static aggregate weight, then prints sorted
diagnostics instead of the raw report. The human form groups by function (an
excerpt from the loop fixture):

```text
fn main:
  tests/copy_lint/loop/main.ty:31: warning: copy-in-loop: copy Quad (loop depth 1): copy of Quad executes each iteration of a loop (depth 1); suggestion: borrow or mutate in place (inout/push), pass a sink/move where the source is dead, or hoist the copy out of the loop
  tests/copy_lint/loop/main.ty:42: info: loop-recycle: recycle [int] (loop depth 1): recycle of [int] inside a loop (depth 1) rebuilds the value each iteration; suggestion: old buffer is recycled, but prefer in-place mutation (field/element assign, push, truncate) to avoid the rebuild copy
copy-lint: <N> findings in <M> functions [tycho-copy-lint/v1]
```

`--copy-lint --json` emits schema `tycho-copy-lint/v1`:
`{"schema":"tycho-copy-lint/v1","findings":N,"diagnostics":[...],"functions":[...]}`.
Each diagnostic carries `file`, `line`, `function`, `kind`, `type`,
`loop_depth`, `weight`, `rule`, `severity`, `message` and `suggestion`;
`functions` is a sorted per-function summary with rule counts. Ordering is
deterministic (function, file, line, kind, type, rule, message). Findings are
advisory: the command exits 0 with diagnostics and nonzero only on a CLI or
compile error.

Rules, all derived from the recorded emission sites rather than a separate AST
guess:

- **`copy-in-loop`** (`copy`, `loop_depth > 0`): a heap copy executes each
  iteration. Prefer a borrow/`inout`/in-place mutation, a `sink`/move where the
  source is dead, or hoisting the copy out of the loop.
- **`large-copy`** (`copy`, `weight >= 4`): a copy of a statically large
  aggregate. Weight is 1 for scalars, strings, arrays, maps, `soa`, functions
  and heap references, and sums struct fields, tuple elements and enum payload
  fields recursively (depth-capped at 8, clamped at 64). Arrays/maps/strings
  count as 1 because their payload size is runtime-variable.
- **`loop-recycle`** (`recycle`, `loop_depth > 0`): a loop-carried value is
  rebuilt each iteration and its old buffer is recycled. Recycling bounds arena
  growth, but in-place mutation avoids the rebuild copy.
- **`repeated-loop-copy`** (`copy`, `loop_depth > 0`): two or more distinct
  loop copy sites of the same type in one function; factor or reuse a buffer.
- **`redundant-copy`** (emitter-elided self-assignment): `x = x` is an identity
  assignment; the emitter skips it entirely (no copy, recycle or C statement)
  and the lint still reports the no-op so the source can drop it.

Suppress diagnostics on a line with a same-line comment:

```ty
r := q    # copy-lint: ignore large-copy
z := arr  # copy-lint: ignore
```

`ignore` with no rule names suppresses every rule on that line; named rules
suppress only those. Limits: only emission-recorded sites are considered (a
borrow or move that already avoided a copy produces no site), loop depth is
lexical nesting, `repeated-loop-copy` counts sites per function and displayed
type, and the lint does not claim a specific rewrite is legal. A suppression
hides a diagnostic, not the site: a suppressed copy of the same type still
counts toward `repeated-loop-copy` on the other sites.

## What the frames look like

The LLVM backend's debug info uses the same `h_`/`f_` naming for functions,
locals and struct fields, so `tycho debug` and raw `p h_x` spellings work there
too; LLVM frames have no hidden `Arena *_parent`, and `inout` parameters are
shown as their value (no `*h_x` dereference needed in raw gdb).

The emitted C is faithful but not idiomatic, so a few things read differently
in a debugger with the C backend:

- **Every function takes a hidden first argument `Arena *_parent`** — the arena
  that owns its return value. You'll see it on every frame; ignore it unless
  you're debugging allocation.
- **`inout` parameters are passed by pointer.** A `inout int x` is a `long *h_x` in
  C; print `*h_x`, not `h_x`. A heap `inout` also carries an `Arena *_ina_x`
  just before it.
- **Locals are prefixed `h_`** (`h_x` for Tycho `x`) to avoid clashing with C
  keywords and runtime symbols.
- **Statement temporaries live in per-statement `_t` arenas** freed at the end
  of each statement; block/loop bodies get their own `_b`/`_scope` arenas. These
  are the arena-management lines you'll step over between your statements.

## Where the memory lives: `TYCHO_ARENA_STATS`

Set the env var on any Tycho binary (no rebuild, no
flag) and a residency summary prints to stderr at exit:

```text
[tycho arena stats]
  peak live:   75.9 MiB   (working-set high-water)
  bump-alloc:  315.6 MiB over 11177285 allocations
  OS reserved: 79.1 MiB over 902 blocks
  block reuse: 777462 of 778364 requests from pool (99.9%)
  arenas:      8790511 created, 8790511 freed

  by function (20 of 139 shown, by peak):
    main                       75.6 MiB peak    75.8 MiB bump  1646059 allocs
    parse_program               7.3 MiB peak    10.9 MiB bump  455484 allocs
    gfix_program                4.0 MiB peak    12.2 MiB bump  518127 allocs
    ...
    ... 119 more (TYCHO_ARENA_STATS=full lists every function)
```

Reading it:

- **peak live** is the working-set high-water — the number that decides whether
  the program fits in memory. **live now** is what is still live when the report
  prints (the sample above predates that row). **bump-alloc** is everything ever handed out;
  a large gap between the two is arenas doing their job.
- **A function's row counts the memory its arena OWNS**, which is the correct
  attribution: a value returned up into the caller's arena is the *caller's*
  residency, not the callee's. So a `main` that holds the whole program value
  dominates, and per-pass rows show each pass's transient working set.
- `(unlabeled)` collects allocations from arenas with no owning proc — task
  roots, channel cells, and per-statement `_t` temporaries (~1% of bump on the
  self-compile).
- Counters are only touched when the variable is set; a normal run pays one
  never-taken branch per allocation. With it set, each thread counts on its own
  and publishes when its task ends, so a `parallel for` keeps its speed (stats
  on costs ~2x in one thread, about the same across many). Totals and
  per-function counts are exact; with several threads a **peak** can be off by
  under 4 KiB per other thread. In one thread it is exact.

## Compile-time evaluation and derive output

`comptime fn` and `derive(Table)` are compile-time front-end transforms; what
they produce is ordinary Tycho AST, so the C emitter shows it directly:

```sh
tychoc program.ty --emit-c -o program
grep -n 'h_Command_table_name' program.c     # generated table function
grep -n '120LL' program.c                    # a folded `const = fact(5)`
```

A folded scalar `const` is inlined as its literal at each use site; a folded
fixed-array `const` is emitted as the usual `static const` data plus array
descriptor. `derive(Table)` emits normal `<Name>_table_len` /
`<Name>_table_name` functions (an `if`/`elif` chain returning variant or field
name literals) with no runtime reflection or metadata object. The generated C
is byte-identical to the equivalent hand-written functions after stripping
`#line` source-location directives (`grep -v '^#line '`), which is how
`tests/comptime.sh` checks parity. The evaluator's limits (200000 steps, 32
calls deep, 8192 allocations, 65536 string bytes) and pure subset are specified
in [§15.7](spec/11-functions.md#157-compile-time-function-evaluation); a
compile that exceeds a limit or leaves the subset stops with a
`comptime: ...` diagnostic naming the limit or construct.

## Deterministic test substitutions: `TYCHO_MEMFS`, `TYCHO_FIXED_CLOCK_NS`, `TYCHO_NET_SIM`, `TYCHO_GPU_SIM`

A compiled Tycho program can be made hermetic for a test without changing its
source or rebuilding it, through process-local env gates:

- **`TYCHO_MEMFS=1`** replaces the `core:io`/builtin file layer and the
  `core:os` filesystem/process-location surface with one process-local
  in-memory filesystem (`runtime/tycho_rt.c`; coverage in
  `tests/memfs_full.sh` and `tests/memfs_os.sh`). Paths are resolved against a
  virtual cwd (initially `/`) and lexically normalised (`.`, `..`, repeated
  `/` collapsed); nothing touches a real path and nothing persists across
  processes. The substituted `core:os` calls:
  - **`chmod`** updates permission bits stored on the virtual entry (defaults
    files `0644`, dirs `0755`, symlinks `0777`; temp files `0600`, dirs
    `0700`). Symlinks are followed; a missing or dangling path returns
    `NotFound` and the real/error mapping is otherwise unchanged. The mode is
    metadata only: reads and writes are not permission-checked.
  - **`create_temp_file`/`create_temp_dir`** create virtual entries under the
    virtual `TMPDIR` (or `/tmp` when unset), making missing base directories
    virtually, with deterministic names `<prefix><6-digit sequence>` starting
    at `000001` per process. No host temp directory is written. The returned
    path is usable by `core:io`/builtin calls and follows the virtual cwd.
  - **`cwd`/`chdir`** use the virtual cwd: `cwd()` initially returns `/`,
    relative paths in `core:io`, builtins and `core:os` resolve against it,
    and `chdir` checks the virtual directory (missing `NotFound`, non-dir
    `Failed`, invalid name `BadName`). The host process cwd never changes.
  - **`env`/`set_env`/`unset_env`** read the host environment until a name is
    overridden, then use a process-local overlay (including unset tombstones).
    Mutations never call `setenv`/`unsetenv` and are not inherited by spawned
    child processes; default non-memfs mode still uses the host environment.
  - Limits: mode bits, inode/mtime/size and symlink targets are stored, but
    ownership/permission enforcement, hard links, special files and real
    directory fsync are not modelled; virtual cwd paths are bounded to 4096
    bytes and temp names to 1,000,000 attempts.
- **`TYCHO_FIXED_CLOCK_NS=<int64>`** makes `clock()`/`now()` return a fixed
  instant. Internal runtime timers read `clock_gettime` directly, so sleeping
  and deadlines are unaffected.
- **`TYCHO_FIXED_PID`, `TYCHO_FIXED_PPID`, `TYCHO_FIXED_UID`, `TYCHO_FIXED_EUID`,
  `TYCHO_FIXED_GID`, `TYCHO_FIXED_EGID`** (all optional integers) override the
  matching `core:os` identity calls without changing default host answers.
  Invalid values are ignored and fall back to the host.
- **`TYCHO_NET_SIM=1`** replaces every `core:net` socket operation with an
  in-process deterministic network service (`corelib/net/net_shim.c`). The C
  shim reads the env once, lazily; any non-empty value other than `0` enables
  it. When unset, the default real-socket path is the original code, guarded by
  one cached atomic branch per shim entry point.
- **`TYCHO_GPU_SIM=1`** replaces every `core:gfxgpu` device, pipeline,
  swapchain, texture, upload and readback operation with a process-local
  deterministic no-op (`corelib/gfxgpu/gfxgpu_shim.c`; coverage in
  `tests/gfxgpu_sim.sh`). The C shim reads the env on each entry point; any
  non-empty value other than `0` enables it, while unset, empty and `0` leave
  the real SDL_GPU path byte-for-byte unchanged. Sim handles own no SDL device,
  shadercross session, window, pipeline, texture or transfer buffer.

### `TYCHO_NET_SIM=1`: supported operations

All `core:net` calls keep their signatures and error mapping; only the backing
implementation changes.

- **TCP**: `listen`/`connect`/`accept`/`accept_wait`, `port_of`, `peer_addr`,
  `write`/`read`, `close_fd`, `set_read_timeout_ms`/`set_write_timeout_ms`,
  `wait_readable` and socket-option setters. IPv4 binds use a numeric address
  (or `localhost`, mapped to `127.0.0.1`); `port 0` picks a deterministic
  ephemeral port starting at 49152 and incrementing. Listeners have an ordered
  accept queue (backlog cap 128); a connect to an unbound address/port fails
  immediately, and a full queue fails closed. Each connected pair has two
  ordered byte queues; reads return FIFO prefixes, peer `close_fd` becomes EOF
  once queued bytes drain, and both send and receive deadlines are honoured
  with `Err(Timeout)`. A blocked write wakes when the reader drains space or the
  deadline expires; a non-blocking read/write with no progress returns the
  non-blocking `Timeout`/failure answer instead of waiting.
- **UDP**: `udp_bind`/`udp_send`/`udp_read`/`udp_read_status`/`udp_recv_from`.
  Sockets are keyed by IPv4 host/port (with `0.0.0.0` wildcard receive), keep a
  FIFO datagram queue including legal zero-length datagrams, preserve the
  sender's address/port for `recv_from`, and honour receive deadlines and
  non-blocking mode. Sending to an unbound destination succeeds and drops the
  datagram, matching UDP semantics; a full receiver queue fails the send.
  Datagrams are capped at 65507 bytes.
- **Unix-domain stream sockets**: `unix_listen`/`unix_connect` use a virtual
  path table in the process, not the filesystem. Existing `net_unix` test
  behaviour matches except that no filesystem entry exists; `peer_addr` is
  empty and `port_of` is unsupported for these sockets, matching the real
  shim's IPv4-only address rendering.
- **Resolver and interfaces**: `resolve` canonicalises numeric IPv4/IPv6
  literals locally and maps `localhost` to `127.0.0.1`; every other hostname
  fails (`Err(Failed)`) without a system resolver or DNS. `interfaces()`
  returns one fixed deterministic record, `lo|127.0.0.1`.
- **Socket options**: reuse/nodelay/keepalive/broadcast/non-blocking setters
  succeed for a valid simulated socket and store the flag where it affects
  blocking behaviour (non-blocking). `set_read_timeout_ms` also bounds a
  blocking `accept` on a listener.

### Limits and fail-closed rules

The service is bounded and process-local. Virtual fds start at 1000 and
increase monotonically; closed fds are never reused, so a stale fd fails rather
than aliasing a new socket. At most 4096 sockets can be created per process.
Each TCP direction queues at most 1 MiB and all queued stream/UDP bytes share a
32 MiB process cap. Each UDP socket queues at most 1024 datagrams / 4 MiB. A
blocked TCP write waits for space or its send timeout; UDP sends fail when the
receiver queue or global cap is full. Invalid/closed fds, wrong socket kinds,
non-numeric hosts other than `localhost`, IPv6 TCP/UDP endpoints (the real shim
is IPv4-only), ports outside 0..65535, negative lengths and oversized UDP
datagrams fail closed with the normal `-1`/`NetErr` answer; nothing hangs. Unix
path names are capped at 107 bytes.

The hook is a test substitution, not a sandbox or a cross-process network:
processes cannot connect to each other through it, and it performs no OS socket,
DNS, interface-enumeration or Unix-path syscalls. Given the same operation and
thread-synchronisation sequence it produces the same fd numbers, ports, byte
order and results on every run; timeout waits still consume real elapsed time,
so tests can assert that a deadline actually elapsed. Output that races two
unsynchronised threads is of course still scheduling-dependent, exactly as on
real sockets.

Measured on the development host (2026-12-24): `sh tests/net_sim.sh` (new
fixture default + three sim runs + network-namespace run + the four existing
`corelib/test/net*` goldens under sim) takes ~9.3 s. The default-mode cost of
the gate is one cached atomic load/branch per shim call: 100M no-op
`netx_write(fd, "", 0)` calls took 103–107 ms before the hook and 142–153 ms
after it, i.e. roughly 0.4 ns per call, negligible beside any real socket call.

### `TYCHO_GPU_SIM=1`: simulated operations and limits

The substitution covers the existing C exports of `core:gfxgpu`:

- **Open/close.** `gfxgpu_open(window)` returns NULL for a NULL window handle
  and otherwise a lightweight simulated window handle without consulting
  `gfx_native_window`, SDL video, a display or a GPU device. Dimensions are not
  read from a window. `gfxgpu_open_offscreen(w, h)` keeps the real
  `1..16384` dimension bounds and returns a simulated offscreen handle. Both
  `gfxgpu_close` and `gfxgpu_close_offscreen` free the handle and return 0;
  closing a NULL handle returns 0 on either entry point.
- **Window frame.** `gfxgpu_frame(handle, angle)` returns 0 for a simulated
  window handle (a deterministic repeated-frame result) and `-1` for a NULL or
  offscreen handle. `gfxgpu_frame_scene(handle, verts, mvp, overlay, w, h)`
  returns 0 for a simulated window handle when `verts` has a non-negative
  length that is a multiple of 6 and `w, h` are in `1..16384` and
  `overlay_len >= 0`; a NULL/offscreen handle, bad length, bad dimension or
  negative overlay length returns `-1`, and a NULL `verts` with non-zero length
  returns `-2`. Under sim the overlay bytes are validated only for length and
  are not uploaded; `mvp` is not applied.
- **Offscreen render.** `gfxgpu_render_mesh(handle, verts, mvp, out, outlen)`
  sets `*out = NULL` and `*outlen = 0` before any validation and returns
  without writing pixels; NULL `out`/`outlen` are ignored. A simulated
  offscreen handle with valid arguments is a successful no-op, while a NULL or
  window handle, negative/unaligned vertex length or NULL non-empty `verts`
  also leaves an empty result. No buffer is allocated, so there is nothing for
  the caller to free.

The substitution is deliberately **not** a renderer or shader validator: it
does not compile SPIR-V, create or validate pipelines, acquire a swapchain
texture, update resize state, upload meshes or overlays, download pixels, or
emit logs or a pixel digest. It cannot catch GPU-only failures (driver init,
unsupported shader formats, resource limits, synchronization or present
errors), and no image output is produced. It is determined solely by the
arguments and entry point: the same call sequence returns the same codes on
every process with no persistent state and no files written. The env read is
an uncached `getenv` per API call; real GPU calls dominate that cost by orders
of magnitude.

Measured on the development host (2026-12-24): `sh tests/gfxgpu_sim.sh`
(compile fixture, three isolated `env -i` sim runs, and two default-path
controls) takes ~1.1 s. The fixture runs with no `DISPLAY`, no Xvfb, no SDL
video/audio driver, and no GPU device initialization.

## Limits

- **Package builds.** Both backends attribute each statement to the file that
  owns it (LLVM debug locations; `#line` directives in C). `tycho debug`
  accepts package builds; break with `b lib/parse.ty:42`, and `l` follows
  whichever file the stop is in.
- **Synthesized glue is unmapped.** The program entry point, arena bootstrap,
  and other compiler-generated scaffolding have no `.ty` line; LLVM maps them
  to `<tycho-helper>` and the C backend only anchors real statements with
  `#line`, so stepping through the glue shows the nearest preceding source
  line. This is cosmetic.
- **Relative paths resolve against the compile directory.** If you compiled with
  a relative path (`tychoc src/program.ty -g`), debug from the same working
  directory so the debugger finds the source.
