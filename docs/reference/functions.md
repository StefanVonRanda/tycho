# Functions and closures

> **Memory:** a closure keeps its own copy of what it captures, so it still works after the original is gone.

A function in Tycho can be a first-class value — bound, passed, stored, returned, and called
indirectly. A closure captures by value, like every other value in the language, which is what
lets a returned closure work with no extra annotations. And any function can be called in method
position with `x.f(a)`, without classes.

## Parameter passing modes

A parameter is passed in one of three modes ([spec §15.2](../spec/11-functions.md#152-parameter-passing-modes)):

- **Default (read-only).** A scalar is copied. A heap-bearing value (a `string`, `bytes`, a
  dynamic array `[T]`, a map or a heap-bearing struct) is a **read-only borrow** — the
  descriptor is copied, the backing storage is shared, and mutating the parameter is a
  compile error. A fixed array `[N]T`, a `vector[N]T`, or a struct that inlines one has no
  heap descriptor: the whole value is copied. The caller's value is unchanged either way,
  so this is value semantics with the copy elided where nobody can tell.
- **`inout`** — an exclusive, call-scoped mutable borrow, written `&x` at the call site and
  equivalent to `x = f(x)`. The same variable may not be passed to two `inout` parameters of
  one call.
- **`sink`** — the callee **owns and consumes** the argument. After passing a variable to a
  `sink` parameter the caller MUST NOT use it again; that is a compile error, not a silent
  copy. A fresh literal or a call's result is adopted with no copy.

So a plain argument costs a few words for `string`, `bytes`, `[T]` or a map, but all N
elements for a `[N]T` or a struct that inlines one; `inout` and `sink` avoid that copy.

An `inout` parameter is forwarded to another `inout` parameter with `&` again at the nested
call site:

```tycho
fn bump(n: inout int):
    n += 1

fn twice(n: inout int):
    bump(&n)
    bump(&n)

fn main():
    x := 0
    twice(&x)
    println(str(x))
```
```output
2
```

A sink argument must be the variable's **only** mention in the function, and no named variable can be
adopted inside a loop. So a consuming chain is written as nested calls —
each call's result handed straight to the next — rather than as `d = add(d, x)` in a loop
([spec §15.2](../spec/11-functions.md#152-parameter-passing-modes)).

`sink` and `inout` are mutually exclusive, and neither may combine with a variadic parameter.

## Variadic parameters

A final parameter written `xs: ...T` is **variadic**: it takes any number of trailing
arguments. Inside the body `xs` is a `[T]`, and a call packs its trailing arguments into that
array. It is shorthand for an array parameter — the packed `[T]` is a value, copied at the
boundary like any array.

```tycho
fn sum(xs: ...int) -> int:
    acc := 0
    for x in xs:
        acc = acc + x
    return acc

sum(1, 2, 3)          # packs [1, 2, 3] -> 6
sum()                 # []int -> 0
nums := [4, 5, 6]
sum(nums...)          # spread: pass an existing array -> 15
```

- Only the **last** parameter may be variadic, and it may follow fixed parameters
  (`fn tagged(tag: string, xs: ...int)`).
- `f(a, b, c)` **packs**; `f(arr...)` **spreads** an existing `[T]` (so a variadic function
  can forward its own args: `sum(xs...)`). A spread argument must be the sole variadic
  argument; a spread is only valid into a variadic parameter.
- The **generic form** `xs: ...$T` infers `T` from the arguments — `count(1, 2, 3)` binds
  `T = int`, `count("a", "b")` binds `T = string`. An empty call has nothing to infer from, so
  `count()` is a compile error — but you can name the type instead: `count$(int)()` supplies
  the empty `[]int`.
- Packing is a property of the **call**, not of how the callee was named: `vp.sum(1, 2, 3)`
  through a package qualifier packs identically, and so does a call carrying explicit type
  arguments.

## First-class function values

A top-level function used as a value has type `fn(P1, ..., Pn) -> R` (drop the `-> R` for a
`void` return):

```tycho
fn dbl(x: int) -> int:
    return x * 2

fn apply(g: fn(int) -> int, x: int) -> int:   # higher-order: takes a function
    return g(x)

fn main():
    f := dbl                       # f : fn(int) -> int
    print(str(f(5)))               # 10  (indirect call)
    print(str(apply(dbl, 21)))     # 42
```

A function value is either a **reference** to a named function — a plain code pointer — or a
**closure** (below). Two things cannot become values: builtins (`len`, `push`, …) and functions with `inout` parameters.
Everything else is first-class — storable in a struct field, array, map value, or tuple.

## Closures (lambdas)

A **lambda** is an anonymous function written inline; its body is a single expression (an
implicit return). Parameter and return types are elidable wherever an expected `fn` type
supplies them — `apply(fn(x): x * 2, 21)`:

```tycho
fn apply(f: fn(int) -> int, x: int) -> int:
    return f(x)

fn main():
    n := 10
    addn := fn(x: int) -> int: x + n     # a closure: captures n
    print(str(apply(addn, 5)))           # 15
```

Closures **capture by value**: the captured variable is copied into the closure when it is
created, so the closure is independent of any later change to the original. A closure is a
plain value, with no shared references.

```tycho
a := [10, 20]
get_len := fn() -> int: len(a)
push(a, 30)                  # mutate the original after capture
print(str(get_len()))        # 2 -- the closure kept its own copy, not 3
```

A closure can also **escape** — be returned from the function that created it:

```tycho
fn make_adder(n: int) -> fn(int) -> int:
    return fn(x: int) -> int: x + n      # captures n, then escapes

fn main():
    add5 := make_adder(5)
    print(str(add5(100)))                # 105
```

This needs **no lifetime annotations**: a returned closure carries its captured values with
it, like any other returned value. Function values are full members of the data model — a closure can live in a container and be
called once stored, and a returned closure can be applied inline:

```tycho
ops := [make_adder(1), make_adder(100)]   # an array of closures
print(str(ops[1](5)))                     # 105
print(str(make_adder(7)(3)))              # 10  (apply a returned closure inline)
```

When a container of closures outlives its scope, each closure's captured values travel with
it.

## Methods (UFCS)

`x.foo(a)` is sugar for `foo(x, a)` — a "method" is just a free function whose first parameter
is the receiver (UFCS, uniform function call syntax). There are no classes, no inheritance,
and no `self`: calls resolve on the receiver's compile-time type, the receiver is passed by value like any argument, and any
type can be a receiver — a struct, an `int`, anything. Calls chain, including on call results:

```tycho
struct Vec:
    x: int
    y: int

fn add(p: Vec, q: Vec) -> Vec:
    return Vec(p.x + q.x, p.y + q.y)

fn norm1(p: Vec) -> int:
    return p.x + p.y

fn doubled(k: int) -> int:
    return k * 2

a := Vec(1, 2)
b := Vec(3, 4)

_m := a.add(b).norm1()   # == norm1(add(a, b))
n := 21
_d := n.doubled()        # == doubled(n) -- an int receiver
```

This extends to the built-ins that take a receiver-shaped first argument, so the operations you
reach for most read the same way your own functions do:

```tycho
s := "a,b"
xs := [1, 2]

_parts := s.split(",")   # == split(s, ",")
xs.push(9)              # == push(xs, 9)
_k := xs.len()           # == len(xs)
_f := n.to_float()       # == to_float(n)
```

`recv.name(args)` on a built-in rewrites to `name(recv, args)` and is checked by the exact same
argument rules as the plain call — a wrong receiver type is rejected, not silently coerced. The
receiver-first built-ins include `split`, `find`, `len`, `push`, `pop`, `reserve`, `keys`, `str`,
`substr`, `chr`, the `to_*` conversions, `is_null` and `sqrt`/`pow`/`floor`/`fabs`. Constructors (`Some`/`Ok`/`Err`/`None`) and built-ins taking no arguments (`args`, `now`, `ncpu`, …)
have no receiver and stay plain calls.

One disambiguation rule: if the receiver's struct has a *fn-typed field* with the same name as
a free function, the field wins — `h.cb(5)` calls the stored function value, not a free `cb`.

## Preconditions (`requires`)

A function declaration may carry one or more `requires(cond)` attributes before `fn`;
each condition must type-check as `bool` in the parameter scope
([spec §15.1](../spec/11-functions.md#151-declarations)).

```tycho
requires(n >= 0) fn half_base(x: int, n: int) -> int:
    return x / 2 + n
```

Every call checks each condition at entry and aborts with the source location and
condition text when false, unless every emitted direct call site proves the
condition from caller facts under parameter-to-argument substitution. In that case
the compiler omits the callee's entry check; unproved calls, calls through a
function value, recursive functions, spawned calls, owned variants, and
`main`/entry functions keep the check. `TYCHOC_NO_BOUNDS_ELISION=1` (or
`TYCHO_NO_BOUNDS_ELISION=1`) disables the proof-based omission and keeps every
entry check. The optimizer may also use the condition as a fact inside the body
(for example to elide an array index, slice, divisor-zero or shift-count check),
until the parameter or array involved is mutated, aliased, or escaped.

## Explicit wrapping and runtime budgets

`overflow(wrap)` before `fn` states the arithmetic policy explicitly: signed
`int` arithmetic wraps two's-complement. `wrap` is the only accepted policy;
the attribute is refused on `main` and an `extern fn`, and does not change
emitted code ([spec §15.1](../spec/11-functions.md#151-declarations)).

`budget(max_steps=N, max_heap_allocs=M, max_buffer_copies=K)` before `fn`
enforces invocation-scoped limits at run time. Any non-empty subset of the
three positive-integer options may be given, in any order; duplicates, unknown
options, non-positive/non-literal values, `main`, `extern fn`, and `comptime fn`
are refused. The frame is thread-local and nesting-safe; early returns pop it
through a C cleanup attribute, and a counted event while nested annotated calls
are active is charged to every active frame. On overflow the program prints
`tycho: budget exceeded at <file>:<line>: function '<name>' exceeded <metric> limit <N>`
to stderr and exits nonzero.

- `max_steps`: function entry plus one per sequential loop-body iteration in
  the annotated function (callee steps count when the callee is annotated).
- `max_heap_allocs`: each Tycho arena allocation request while active.
- `max_buffer_copies`: each Tycho value-copy helper call while active (string
  materialization, array/map, generated struct/enum/tuple/`soa`/closure copies;
  nested deep copies count each helper). Concatenation, slicing, and plain
  inline/POD copies are not copy-helper events.

Unannotated functions emit unchanged C; unannotated runs pay only an inactive
thread-local branch on allocation and copy-helper hot paths.

---

How this is implemented — capture copies, how escaping closures carry their environment,
and why `sink` adoption is restricted — is in [design-functions](../internals/design-functions.md),
for maintainers.
