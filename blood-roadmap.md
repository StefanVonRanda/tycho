# Blood → Tycho: what to take, what to refuse

Written 2026-12-12. Scope: the subset of Blood (<https://blood-lang.org/>) worth
implementing in Tycho, ordered by value for Tycho's actual failure surface. Each
item is sized to the smallest verifiable step. Tycho's surface is locked
(`surface.lock`, pre-1.0); each item below is a deliberate lock break on the
terms in [ROADMAP.md](ROADMAP.md).

## Source

Blood is a native/wasm language: zero unsafe, no GC, refinement types (bounds
proved at compile time), and typed effects (a function declares the services it
may use). Its compiler ships with the language reference; today its five tools
(bgrep, bfd, bdu, bjq, bawk) are the evidence. The ideas are older than the
site — algebraic effects (Koka/Eff) and refinements (Liquid Types/F*) — which
is to their credit: they are settled research now, not speculation.

## The three items worth taking

### 1. Typed effects: capability as a declared, checked contract (first)

Blood's `needs { Fs, Clock }` makes ambient capability explicit: calling an
undeclared `Net` is a compile error, and tests substitute the FS/clock at
compile time. Tycho/Urani is ambient capability by convention everywhere —
`io.*`, the clock, the home directory, the GPU shim — and the substitution
(`--home`, `--dev`, `.tmp` trees, `tests/run.sh`) is hand-built per program.

Smallest verifiable steps:

- [x] **Effect inventory.** A compiler pass that lists, for one existing
  Tycho program (the Urani engine), every capability the linked program uses,
  with file:line evidence. No enforcement yet.
- [x] **`needs` declaration, lint-only.** A module-level effect list declared
  in source; a test/lint mode reports any use of an undeclared capability as
  an error (no codegen change). Start with `fs`, `clock`, `gpu`.
- [x] **Handlers / substitution.** `needs` resolves against the declared
  service; tests bind an in-memory filesystem and a fixed clock while
  production binds the real ones. `tests/run.sh` stops creating temp trees
  for this. Fixed clock binds via the `TYCHO_CORELIB` stub lane (3a) and
  the `TYCHO_FIXED_CLOCK_NS` builtin gate; memfs via `TYCHO_MEMFS` (3b).
  Clock half landed (3a) via a `TYCHO_CORELIB` stub-`core:time` lane in
  `tests/run.sh`, plus (3b) `TYCHO_FIXED_CLOCK_NS` fixing the `clock()`/
  `now()` builtins; internal runtime timers read `clock_gettime` directly
  and are unaffected. Memfs landed (3b) at the C runtime, Tycho having no
  package-level mutable state for a pure-Tycho `io` stub to hold
  (docs/spec/08-declarations.md:34-42): `TYCHO_MEMFS=1` swaps whole-file
  read/write in the builtins and the `core:io` shim to one in-memory table.
  Not covered (3b): append, stat, list, remove, make_dir, read_at, rename
  and the other entry points still hit the real filesystem under the gate.
- [x] **Game-script sandbox.** An Urani script's named calls — its verified
  Ext table, inferrable at load — are checked against the host grant in
  `prepare` (`vm.needs_violation` + `script.cap_of`/`host_grant` on Urani
  branch `blood-sandbox`): default grant is every capability class except
  debug, which `r_debug_lines` grants; PRINT counts as `log`. No per-call
  dispatch check is needed: verify bounds SYSCALL immediates to the Ext
  table, bind bounds the table to the engine's, and the needs check bounds
  it to the grant, so dispatch can only reach granted calls. The prior
  sandbox was verify + binding + a 10M instruction budget (the memory
  budget was never set outside vmcheck); the grant check joins it.

Deliberately refused: general algebraic effects with handlers as a language
feature. Algebraic effect inference (row polymorphism, resumable handlers) is
a type-system research problem. Tycho needs closed, declared capabilities and
checked substitution, not inference.

### 2. Refinement-like bounds for the untrusted readers (second)

The pack/umesh/pak readers are long sequences of hand-proof: every count
capped, every varint checked, every slice bounded. Full refinement types
(`pos + 32 <= len` as a compiler fact) are a large type-system project and are
not proposed here. The borrowable 80%:

- [x] **Bounded reader in corelib.** `bufio` gains a checked `Cursor` over
  bytes: `take(n)`, `byte`, and `words(n)` return `Option` only when the
  remaining length proves the read, and a failed read never advances. The
  UMSH/UMS9/UMS11 readers' caps collapse to the calls; the validation stays,
  in the library. (The readers themselves migrate as Urani next touches
  them; this change lands the primitive and its tests.)
- [x] **Varint/index contracts.** `varint.get_i64` keeps its signature
  (locked) but gains `get_i64_range(b, at, lo, hi)`, a bounded companion
  erring `Overflow` outside `lo..hi`, so the overflow/cap arithmetic lives
  once in corelib with its own tests. (The readers themselves migrate as
  Urani next touches them; this change lands the primitive and its tests.)

Deliberately refused: general refinements over integers. The readers' real
requirement is "this read cannot run off the end", which a checked-slice API
expresses with no type-system extension.

### 3. Compile-time memory discipline for hot paths (third)

Blood's no-GC claim is about allocation being compile-time visible.
Tycho's slice semantics (value/COW) bit the Urani streamer twice this week:
`parents[cgrp]; push(ps, …)` silently wrote to a copy, and `_release`/
`arrays_cut` rebuild scratch arrays on every pool operation — per-frame
allocation in the renderer's hottest loop.

- [x] **Non-copying mutator as the default.** A corelib/container audit for
  the append/removal shapes used on frame paths (`push` into a nested
  element, remove-from-middle), replaced with `inout`-shaped operations that
  cannot alias a copy. Rule first, rewrite second.
  (Rule: place-mutating `inout` ops are the frame-path default; array-returning ops are load-time only. Urani callsites migrate as hot-path work touches them.)
- [x] **Documented ownership page.** `docs/` gains one page: what a Tycho
  slice owns, what a copy costs, and the three container shapes that do not
  allocate on the hot path. The streamer and the VSM code are the worked
  example.

Deliberately refused: a borrow checker. That is Rust at a different scale.
Tycho's need is for the mistake to be impossible in the operation, not
proved away after the fact.

## What not to take

- **The benchmark table.** bgrep beating ripgrep measures a hand-tuned tool.
  Tycho makes no such claim and should not borrow the framing.
- **"Zero unsafe" absolutism.** Tycho's unsafe surface is already small and
  auditable (the two C shims: `gpu_shim.c`, `platform_shim.c`). The effect
  list (item 1) formalizes that boundary rather than pretending it doesn't
  exist.
- **Effects with inference, general refinements, a borrow checker.** Each is
  a research project; none is the bottleneck Tycho actually has.

## Sequencing

1. starts now (inventory + lint-only `needs`), on a dedicated branch;
2. next, demand-gated like the rest of corelib — the Urani readers are the
   demand;
3. third, container audit folded into Urani's hot-path work as it comes up.

Each step is a commit with the lock recorded in the same commit, gated by
`make surface-check`, the fast gate, and the fuzz lane for the new surface.
