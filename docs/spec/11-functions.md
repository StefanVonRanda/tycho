# 15. Functions

The grammar of function declarations, parameters, and the `where` clause is in
[§4.1.1](02-grammar.md#411-functions). This chapter defines parameter passing,
variadics, first-class function values, method-call syntax, and subscripts.


## 15.1 Declarations

A function has a name, a parameter list, an optional `-> R` return type (absent
means `void`), an optional `where` clause (for a generic function,
[§7.2](05-generics.md#72-constraints-where)), and a block body. A function that
mentions a `$T` or `$N` in its signature is generic (§7). A function MUST NOT
return a `handle` ([§25](14-ffi.md)), and MUST NOT declare more than **16**
parameters (the same cap for an `extern fn`; a *function type*, which is a
distinct construct, allows up to 8 — [§5.3.8](03-types.md#538-function-types)).
The 16-parameter cap applies to a generic template as well.
Exactly one function named `main`, with no parameters and `void` return, is the
program entry point ([§27](15-program.md)).

A `fn` declaration MAY carry declaration attributes immediately before `fn`, in
any order: `inline(always)`, `inline(never)`, `cold`, and `comptime`. These
words are contextual identifiers (§3.7): a variable, parameter, field or
function may still be named `inline`, `cold`, or `comptime`. The first three
are compiler hints and do not change a program's meaning; `comptime` marks a
function for compile-time evaluation (§15.7). A repeated attribute, both
`inline` policies, `cold` with `inline(always)`, an unknown `inline(...)`
argument, or an attribute anywhere other than a `fn` (including an `extern fn`)
is refused at the declaration. They are refused on `main`, and
`inline(always)` is refused on a directly self-recursive function. A generic
function's attribute applies to each monomorphized instance. In the C backend
they emit `always_inline` (alongside `inline`), `noinline` and `cold` function
attributes before the return type on both prototype and definition; `comptime`
does not alter the run-time signature or body, so a `comptime fn` remains
callable at run time like any other function.

A `fn` MAY also carry the `overflow(wrap)` attribute immediately before `fn`,
in any order with the other attributes. `overflow(wrap)` is an explicit policy
assertion: signed integer arithmetic in the function wraps as two's-complement
(exactly as the language requires for `int`). `wrap` is the only accepted
policy; missing parentheses or another policy, a repeated `overflow`, and
`overflow` on `main` are refused at the declaration. The attribute does not
change emitted code (the C backend already compiles with the wrapping
contract); it is a forward-compatible declaration of the arithmetic policy.

A `fn` MAY carry one `budget(...)` attribute immediately before `fn`, in any
order with the other attributes. It takes a non-empty comma-separated subset of
`max_steps=N`, `max_heap_allocs=N`, and `max_buffer_copies=N`, where each `N`
is a positive integer literal. Options may be written in any order and are
stored in the canonical order `(max_steps, max_heap_allocs, max_buffer_copies)`.
An unknown option, duplicate option, repeated `budget` attribute, zero,
negative, or non-literal value, an empty list, `budget` on an `extern fn` or
non-`fn` declaration, `budget` on `main`, and `budget` on a `comptime fn`
(which evaluates under the compile-time evaluator's own limits, §15.7) are
refused at the declaration.

A `budget(...)` attribute adds runtime enforcement to each invocation of the
annotated function, without changing its type or calling syntax. Each entry
pushes a thread-local frame; every normal exit (including early returns from
nested blocks or loops) pops it, and each thread's stack is isolated. Counted
events during an active invocation are charged to every active frame, so nested
annotated calls count against both their own and enclosing budgets. Exceeding a
limit writes `tycho: budget exceeded at <file>:<line>: function '<name>'
exceeded <metric> limit <N>` to standard error and exits nonzero. The metrics
are deterministic and independent of thread timing:

- `max_steps`: one step on annotated-function entry plus one for every
  iteration of a sequential loop body inside the annotated function (`while`,
  three-clause `for`, `for`-`in` over a collection, and `for`-`in` over a split
  view, including the desugared range loop). Loop-condition evaluation, post
  clauses, and returns are not separate steps; a zero-iteration loop adds none.
  Steps of an annotated callee are charged to the active frames. Work run on
  spawned or `parallel for` worker threads has no inherited frame and is outside
  the spawning thread's budget.
- `max_heap_allocs`: one for every Tycho arena allocation request while the
  invocation is active — both bump and recycled-buffer paths, including
  allocations made by unannotated callees. Runtime `malloc`/`calloc` for
  internal tables, task/channel control blocks, and OS block headers is not an
  arena allocation and is not counted.
- `max_buffer_copies`: one for every Tycho value-copy helper invocation while
  active: a `tycho_str_copy` that materializes bytes (not a NULL/interned/empty
  shared return), runtime array/map copy helpers, generated array/map/`soa`/
  struct/enum/tuple/closure-environment copy helpers. Deep copies count each
  nested helper invocation (for example an array of `n` owned strings counts the
  array copy plus each string copy). C-level aggregate/scalar copies that need
  no helper (inline fixed arrays, POD structs), string concatenation/slicing/
  appending, element insertion, and other allocating constructions are not
  buffer-copy events (they are counted by `max_heap_allocs`, not here).

Unannotated function declarations emit identical C; the runtime and generated
helpers carry only a predicted-not-taken thread-local check when no budget is
active. Budget enforcement is independent of optimization and of
`TYCHOC_NO_BOUNDS_ELISION`.

A `fn` MAY also carry one or more `requires(cond)` attributes immediately
before `fn`, in any order with the other attributes. `cond` is an expression
type-checked as `bool` in the function's parameter scope (parameters are in
scope; locals and the body are not). An empty condition, a duplicate condition
spelling, a non-`bool` condition, an unknown name, or `requires` anywhere other
than on a top-level `fn` (including an `extern fn`) is refused at the
declaration. A generic function's `requires` conditions are part of its
signature and are checked once per monomorphized instance, against that
instance's parameter types and body. Each condition is a **precondition**: the
compiler emits a deterministic entry check that evaluates it before the body
and, when false, aborts with the source location and the condition text (a
`tycho: precondition failed ...` diagnostic and a nonzero exit). The compiler
MAY omit a function's entry check only when every emitted direct call site
proves every condition from caller facts with pure actual arguments under
parameter substitution; unproved call sites, indirect calls through function
values, recursive functions, spawned calls, unknown/entry calls, and owned
variants MUST keep the check. The bounds-elision escape hatch
(`TYCHOC_NO_BOUNDS_ELISION`/`TYCHO_NO_BOUNDS_ELISION`) disables that omission,
so every precondition check is emitted. Preconditions do not change return
types or calling syntax.

The bounds/division/shift/nonzero prover MAY use facts established by a
precondition inside the function body — for example `requires(n >= 0)`,
`requires(i >= 0 and i < len(xs))`, `requires(d != 0)`, or
`requires(lo >= 0 and lo <= hi and hi <= len(xs))` — to elide a checked array
index, array/`soa` slice guard, divisor check, shift-count check, or to emit a
direct operation. Such facts hold only while the existing invalidation rules
allow: a write to a parameter or array root, taking an address of a parameter,
passing it through a function value/lambda/spawn, a mutating builtin, or
escaping it invalidates the corresponding fact, so the runtime check stays.
A plain by-value argument to a direct call is read-only and does not invalidate
the caller's length/content fact. The prover MAY also treat the substituted
conditions of a direct callee's `requires` as holding after that call returns
normally, provided the condition's actual arguments are pure by-value places
whose roots are not passed `inout`/`sink`; the same invalidation rules apply to
later statements. It MAY use a callee's minimum array-length summary for a
direct helper that returns an array literal or `arrays.fill(...)` result
(transitively through such wrappers) at the result binding, invalidated like a
local array literal. Linear scalar relations over int places and `len(A)` may
be used only when every operand's 64-bit evaluation is provably free of
wrapping under current bounds; an upper-only bound may narrow a loop range's
upper side without inventing a lower bound. In the C backend the precondition is emitted
as an entry `if` calling the same trap path as other checked failures
(`TYCHO_EXIT_HERE`); it is not a C function attribute, so every call that is not
proved at all direct call sites (including recursive, indirect and
generic-instance calls without a proof) checks it. Prover annotations for facts
derived from `requires` are reported with source `precondition` in `--prove`;
entry-check obligations are reported in the `requires` category with source
`call-site` when omitted and `entry-check` when kept.

## 15.2 Parameter passing modes

A parameter is passed in one of three modes:

- **Default (read-only).** A scalar is copied. A heap-bearing value — a
  `string`, `bytes`, a dynamic array `[T]`, a map, or a struct containing one —
  is passed as a **read-only descriptor**: the descriptor is copied, the backing
  storage is shared, and any write that reaches that shared storage — an index,
  field or subscript assignment through a `[T]`, map or soa, `delete`, `push`,
  `pop`, `reserve`, or passing such a place as `inout` — is a compile error. A
  write that touches only the callee's own copy (a scalar field of a by-value
  struct, an element of an inline `[N]T`, reassigning a heap field, rebinding
  the parameter) is permitted. A whole rebind `p = e` makes `p` the callee's
  own copy, so every write above is permitted after it in the same block; a
  rebind on only some paths (an `if` or `match` arm, a loop body) permits none
  after that block. A fixed
  array `[N]T`, a `vector[N]T`, or a struct that inlines one has no heap
  descriptor to share: the whole value is copied. The caller's value is
  unchanged either way. A value produced or returned by the callee is copied
  into the appropriate storage as usual.

  The call-site cost is the size of the emitted value: a descriptor is a fixed
  few words, while `[N]T` and inline-array structs copy all N elements. Use
  `inout` for a mutable borrow and `sink` to move ownership when that copy is
  the cost to avoid. There is no separate "large value" rule:

  | shape | what crosses the call | backing storage |
  |---|---|---|
  | `int`, `float`, `bool`, `char` | the value | — |
  | `string`, `bytes`, `[T]`, map | descriptor | shared, read-only |
  | struct/enum/newtype with heap fields | value with descriptors | shared, read-only |
  | `[N]T`, `vector[N]T`, struct with an inline array | the whole value | copied |
  | `inout T` | the caller's place | mutated in place |
  | `sink T` | ownership | moved, no copy |
- **`inout` (copy-in/copy-out borrow).** Specified in [§11](07-memory-model.md#11-inout):
  an exclusive, call-scoped mutable borrow written `&x` at the call site,
  equivalent to `x = f(x)`, with the exclusivity rule of §11.2. An `inout`
  parameter is forwarded to another `inout` parameter with `&` again at the
  nested call site (`bump(&n)`); the exclusivity rule applies at each call.
- **`sink` (owned, consuming).** The callee **owns and consumes** the argument
  and may mutate it in place. **On a heap-bearing type** the caller's argument is
  consumed: after passing a variable to a `sink` parameter, the caller MUST NOT
  use that variable again (doing so is a compile error, not a silent copy).

  **The consume rule applies exactly to the heap-bearing types.** A value
  with nothing on the heap has nothing to move; `sink` on it is accepted
  but not enforced.

  | parameter type | consume rule |
  |---|---|
  | `string`, `[T]`, a struct with any heap field, a newtype over one | enforced |
  | `int`, `float`, `bool`, a struct of scalars only, a newtype over a scalar | **not enforced** — the variable stays usable |

  **The meaning of a signature can change when a type gains a field**: `fn take(p: sink Point)` over
  `Point{int, int}` enforces nothing, and starts enforcing consumption on
  every caller if `Point` gains a `string` field. A fresh literal or a local on
  its last use is adopted with **no copy**; a copy is made only where value
  semantics require independence (the variable is read again after the call, or
  is captured by a closure). **Inside a loop a named variable is neither adopted
  nor silently copied — the call is REFUSED**, because a copy hidden in a loop is
  the one place the move-vs-copy cost is invisible and unbounded; pass a fresh
  value (a literal, or a call's result) or lift the call out. A value that then escapes
  (is returned or stored past the call) is still copied to the longer-lived
  storage.

`sink` and `inout` are mutually exclusive on one parameter, and neither may
combine with a variadic parameter.

## 15.3 Variadic parameters

A final parameter written `...T` has type `[T]`; a call packs its trailing
positional arguments into that array. `f()` supplies an empty `[]T`; an existing
`[T]` is forwarded with the spread form `f(xs...)`. Fixed parameters may precede
the variadic one, which MUST be last. The generic form `...$T` infers `T` from
the arguments; an EMPTY call to one has nothing to infer from, so it is an error
unless the type is named explicitly — `f$(int)()` supplies the empty `[]int` and
is the cure the diagnostic points at (§7.5). A variadic parameter cannot be
`inout` or `sink`. Variadics are pure sugar: the call folds the trailing
arguments into one array argument, after which it is an ordinary call.

The packing is a property of the CALL, not of how the callee was named: a
package-qualified call packs identically (`vp.sum(1, 2, 3)`), and so does one
carrying explicit type arguments.

## 15.4 First-class function values

A function name and a lambda both denote a **function value** of a function type
([§5.3.8](03-types.md#538-function-types)), which may be bound, passed, stored,
and called. A lambda's body is a single expression. Closures capture their free
variables by **deep copy at creation**, and an escaping closure's environment is
re-homed into the caller's storage on return
([§13.6](09-expressions.md#136-closures-and-function-values)). Two things cannot
be taken as function values: a **builtin** name (`len`, `push`, `str`, …), and a
function with an **`inout`** parameter (an `inout` borrow is call-scoped and
cannot be deferred through an indirect call). Function values are **not
comparable** (§5.5).

## 15.5 Methods (UFCS)

Any free function may be called in **method position**: `x.f(a, b)` means
`f(x, a, b)` — **unless** the receiver's struct has a function-typed field named
`f`, in which case that stored function value is called instead (the field wins).
Method-call syntax is uniform function-call syntax — Tycho has
no separately-declared methods. For a generic function, the receiver is matched
against the template's first-parameter pattern and the function is then
instantiated ([§7.6](05-generics.md#76-ufcs-and-generic-method-style-calls)).
Method-call chaining (`x.f().g()`) follows from the left-associative postfix
grammar.

## 15.6 Subscripts

A `subscript` ([§4.1.3](02-grammar.md#413-extern-functions-and-subscripts),
[§18](12-aggregates.md)) declares a user-defined projection — a compile-time
place-macro that yields a place rooted in one of its parameters, generalizing the
built-in `&m[k]`. It is called in method position, usable as a place or an
rvalue, and introduces no run-time object and no new aliasing. Its rules (the
yielded place rooted in a parameter, each parameter used at most once) are
specified in §18.

## 15.7 Compile-time function evaluation

The contextual attribute `comptime` before `fn` marks a pure function that may
be evaluated by the compiler. A `comptime fn` is a normal run-time function as
well; the attribute adds a compile-time evaluation hook rather than removing
the run-time body.

A compile-time expression is legal in a top-level `const` initialiser — either
the whole scalar value, or each element of a typed fixed-array `const`
([§12.2](08-declarations.md#122-constants)). The RHS of such a `const` MUST
either fold to a single literal by the ordinary constant rules, or be a call
reachable in the comptime pure subset below; any other RHS keeps the ordinary
"a `const` must be a single scalar literal" diagnostic. The compiler evaluates
the expression before resolution, replaces it with its literal result, and every
later pass (`--typecheck`, `--emit-c`, code generation) sees only the literal.

**Pure subset.** A `comptime fn` MUST take only plain by-value parameters and
MUST NOT be generic or `extern`. Its body (and every `comptime fn` it calls)
MUST be drawn from:

- expressions: `int`, `float`, `bool`, `string` and `char` literals; names
  bound by locals, parameters or top-level `const`; array literals and empty
  arrays; array indexing; arithmetic (`+ - * / %`), bitwise (`& | ^ << >>`),
  comparison (`== != < <= > >=`), logical (`and or not`), unary `-`/`~`, and
  string concatenation (`+`) and equality (`==`, `!=`); calls to other
  `comptime fn`s and the pure builtins `len` (string/array) and `str`
  (int/bool/string);
- statements: local declarations and assignments, `const` bindings, `if`/`elif`/
  `else`, `while`/condition `for`, three-clause `for`, `for x in COLL` over an
  array or string, `break`, `continue`, `return`, and `pass`.

Everything else is refused at parse time with a diagnostic naming the construct:
struct/map/tuple/enum values, field access, slices, pointers/`&`, f-strings,
lambdas, `match`, `select`, `spawn`, channels, `parallel for`, externs a
non-`comptime` callee, qualified calls and named arguments. No ambient I/O,
clock, randomness, FFI, threads or mutable global state is reachable.

**Limits and determinism.** Evaluation is deterministic and bounded by hard
limits that fail closed with a compile error: 200000 expression/statement/loop
steps, 32 nested comptime calls, 8192 allocations (array literals and string
concatenations), and 65536 cumulative string bytes. Evaluation also fails
closed on division/modulo by zero, the smallest-int `/ -1` overflow, a shift by
a negative count, an out-of-bounds array index, an unknown name, a wrong
argument count, or a function that returns no value from a typed return. There
is no runtime reflection and no runtime fallback: the result is a literal in the
AST, or the compile fails.

## 15.8 `derive(Table)` hooks

`derive(Table)` and `derive(SoA)` are contextual declaration attributes,
written before a top-level declaration
([§4.1](02-grammar.md#41-program-and-top-level-declarations)):
`derive(Table) enum Command:`, `derive(Table) struct Point:`, or
`derive(SoA) struct Point:`. Generic declarations and unknown hooks (any name
other than `Table` or `SoA`) are refused; `derive(SoA)` applies to a `struct`
only.

For a declaration `Name` with variants or fields `m0 … m(n-1)` in declaration
order, `derive(Table)` generates two ordinary run-time functions in the same
package:

```text
Name_table_len() -> int                  # returns n
Name_table_name(i: int) -> string        # returns "m{i}" for 0 <= i < n, else ""
```

The generated body is exactly an `if i == 0: return "m0" elif … return ""`
table with `Name_table_len` returning the literal count; it is emitted through
the same parser/typechecker/emitter path as hand-written code and is
inspectable in `--emit-c`. After removing `#line` source-location directives,
the emitted C is byte-identical to the equivalent hand-written functions, and
the run-time behaviour is identical. The hook introduces no runtime reflection
and no new language value; it is a compile-time generator over declaration
metadata.

For a struct `Name` with fields `f0: T0 … f(n-1): T(n-1)`, `derive(SoA)`
generates a companion struct-of-arrays layout and ordinary helpers in the same
package:

```text
struct NameSoa: f0: [T0], ..., f(n-1): [T(n-1)]
NameSoa_push(s: inout NameSoa, v: Name)
NameSoa_len(s: NameSoa) -> int
NameSoa_get(s: NameSoa, i: int) -> Name
NameSoa_set(s: inout NameSoa, i: int, v: Name)
```

`push` appends each field to its array, `len` returns the length of the first
field array, `get` gathers one element into `Name`, and `set` scatters a
`Name` into element `i`. The generated struct and functions are ordinary Tycho
declarations whose emitted C is byte-identical to the hand-written equivalent
after `#line` removal; native `soa[Name]` remains the built-in SoA
representation.
