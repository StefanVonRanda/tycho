# The typed IR (`compiler/tir`)

What the checker knows about a program, written down for a back end that is not
the C emitter. `tychoc --emit-tir FILE` prints it. Urani's bytecode compiler is
the first consumer.

## Scope

TIR is the typed semantic model for back ends that are not the C emitter. The C
emitter walks the AST: it is **not** being migrated to TIR, and there is **no
plan to delete the AST→C paths**. Widening the subset is about representing
more of the language for other consumers, not about replacing emission.

## How it is made

`types.lower(p)` checks the program, then lowers every non-generic function
**through the checker itself**: each function is entered as `check_on2` enters it,
each local declared with `_vpush` as `_tstmt` declares it, each expression typed
by `_ex2` with the type its context expects. There is no second copy of the type
rules, so the IR cannot disagree with the checker. Re-typing a checked function
must raise nothing; if it does, lowering reports `tir: internal: ...` instead of
an IR.

A **generic function** is lowered once per instance the checker resolved, from
the template body at that instance's bindings (`cs.instd`'s keys are exactly the
bindings, `_inst_body`), and is entered the way `_inst_body` enters it. Nothing
is re-inferred: each call site names the instance the checker just resolved for
that node. A `[$N]T` or variadic template is not an instance: its calls stay
refused. A `$T` bound to void (FRICTION 253) is the empty placeholder: it is
never stored, so a `VARIANT` payload field of type void has no kid and
`return v` of a void value is a `RETURN` with no value.

## What it holds

- Every expression node carries its type, in the checker's encoding (`int`,
  `arr(int)`, `@Name` for a struct). Statements have none.
- Every local is a slot; `for x in xs` is the loop it means, with hidden `$c` and
  `$i` locals, the collection read once.
- A parameter carries how it crosses: `inout` is a by-reference local, `sink` is
  a flag on it — the callee owns the argument, and a place the caller cannot
  adopt is copied at the call.
- Every call names its callee's mangled symbol (`CALL`), or a builtin by name
  (`BUILTIN`); `s.split(",")` is `split(s, ",")`. A call to a generic names its
  **instance** (`fn id$int`, `fn first$arr(int)`), never the template.
- A generic function is one `funcs` entry per instance, appended after the
  declared functions; its `name` is the declaration's mangled name, `$`, and the
  type arguments in the checker's encoding, comma-separated (`id$int`,
  `pair$int,string`). A generic STRUCT is one `structs` entry per instance with
  the same spelling (`@Box$int` as a type, `Box$int` as the `NEW` symbol).
  Instances are appended in the order the checker stamped them: structs after
  the declared types, functions after the declared functions. A generic
  template itself is not emitted.
- Constants are inlined as their literals.
- Each implicit conversion the checker allowed is explicit: an int literal where a
  float is expected is a float literal; anything else is a `CONV` node.
- A three-clause `for` is `BLOCK { init; LOOP(cond, body, post) }`; `continue`
  runs the post block.
- `x or_return` and `x or_else b: h` are not nodes. The operand is read once into
  a hidden slot, `TAG` tests it, and the bad arm is an early `RETURN` — of the
  enclosing function's other variant carrying the payload, or of the handler —
  placed in front of the statement that holds the expression. The value is
  `PAYLOAD` of the tested slot.
- A named construction `S(y: 1, x: 2)` is in the declaration's field order by
  the time it is lowered, as the C emitter's `_reorder` puts it.
- A `structs` entry carries the C layout it will be emitted with: `packed`,
  `align`, `size`, and each field's byte `offset`. `types/zlayout.ty` computes
  it from the declaration (`int` 8, `bool` 4, `float` 8, a pointer 8, a
  fixed array the dynamic-array pointer, a packed struct alignment 1, `align(N)`
  at least N) and `tests/offset_of.sh` holds it equal to the C compiler's
  `sizeof`/`offsetof` on the same structs. A function value is the emitter's
  `FnC`: 8 bytes in a program with no extern and no lambda, the 24-byte
  call-plus-two-captures otherwise.

The node kinds and their fields are listed in `compiler/tir/tir.ty`.

## The subset

The subset is widened incrementally. `tests/tir_covered.txt`, pinned by
`make tir-check`, is the truth about which programs lower; what follows is the
shape it has today.

Scalars (`int`, `float`, `bool`, `string`, `char`, `bytes`, `f32`, `u8..u64` and
`i8..i64`); structs; enums with payloads; the `Option`/`Result` shapes; maps
(`map(K,V)`: `MAPLIT`, a read as `INDEX` (a miss yields the value type's zero and
never inserts), `m.get(k[, d])` as `MAPGET` (the omitted default written as that
zero), `delete m[k]` as `MAPDEL` on a map place, `k in m` as `BIN in`, and
`len`/`keys` as `BUILTIN`; iterating `keys(m)` is the array loop it means, and a
`SET` on a map `INDEX` inserts-or-overwrites); dynamic
arrays, fixed-size `[N]T` arrays (`ARRAY` at a `fix(N,T)` type, inline, `len` a
constant), and `SLICE` — `xs[a:b]`, `xs[a:]`, `xs[:b]`, `xs[:]` over an array, a
string or bytes (see the op's comment for bounds); tuples. `if`/`elif`/`else` and
`match` in statement and value position;
three-clause `for`, `for cond`, `for x in`, `break`, `continue`, `return`;
nested patterns, `_`, and `x is V`. `LET`/`SET`, tuple destructuring and
multi-assign. An f-string is the `str` concatenation it means. Calls to user
functions (including `inout` and `sink` parameters and named construction), and a
call to a generic at a type the checker instantiated (`id$int`), with generic
struct construction (`NEW Box$int`) and generic struct instances
(`@Box$int`). Calls to the builtins, and to an `extern fn` as `EXTERN` **with its
signature and adapter** — a record a host that is not C binds from.

`match` has no node of its own: it is the tests it means, on the scrutinee held in
a hidden `$m` local -- `TAG($m) == tag` for an enum arm (its bindings `PAYLOAD($m, k)`),
literals, ranges and named constants for a scalar arm, `_` as the final else. The
checker has already proven the arms exhaustive and disjoint. `x is V` is
`TAG(x) == tag`. A variant is `VARIANT` (enum, tag, payload).

Anything else is **refused by name** (`tir: `match` is not in the script subset`),
never lowered wrongly. A function's first refusal is its answer: past it the
scope is no longer the checker's, so later lines would be a cascade.

## Tests

Each fixture is a directory under tests/tir/ holding a main.ty whose dump is
compared with the matching `.tir` golden (for example `tests/tir/maps/main.ty`
against `tests/tir/maps.tir`); with a `# expect: TEXT` first line it pins a
refusal by its wording instead.
`tests/tir.sh` (in `make test`) runs those goldens and refusals, then sweeps
every accepting program in `tests/*.ty`: each must lower, be refused by name, or
raise no re-typing difference.

`make tir-check` is the standalone coverage ledger: the `tests/*.ty` programs
that lower today, pinned by name in `tests/tir_covered.txt`, compared both ways.
Widening the subset updates the pin in the same commit; the census it prints of
the remaining refusals is how the next increment picks its family.
