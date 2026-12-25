# Appendix B — Keywords and contextual identifiers

See [§3.6](01-lexical.md#36-keywords) and [§3.7](01-lexical.md#37-contextual-identifiers)
for the normative definitions.

## B.1 Reserved words

These 43 words are reserved; none may be used as an identifier.

```text
and     bool    break   bytes   continue elif    else    enum
f32     false   float   fn      for      handle  i8      i16
i32     i64     if      in      inout    int     is      match
not     null    or      or_else  or_return parallel ptr  return
select  soa     spawn   string  struct   true    type    u8
u16     u32     u64
```

42 of the 43 are **lexer** keywords, never handed back as an identifier token.
`soa` is the exception: it lexes as an identifier and is reserved by the
**parser**, which requires a `[` after it in every expression position. So
`soa := 5` is accepted at its declaration and the next mention of the name is
rejected (`expected '['`): the binding is declarable and permanently unusable,
which is why it is listed here and not under B.2.

`is` is the variant test, for an enum, an `Option` or a `Result`
([§19.8](12-aggregates.md#198-is--the-variant-test)). It is reserved, not
contextual, because an operator keyword shares its position with an ordinary
name (`x is y`) in a way that `pass`, a whole statement, does not.

Of these, the **type keywords** are `int`, `float`, `bool`, `string`, `ptr`,
`bytes`, the fixed-width integers `u8`, `u16`, `u32`, `u64`, `i8`, `i16`, `i32`,
`i64`, and `f32`. There is no `while`, `char`, or `void` keyword.

## B.2 Contextual identifiers

Significant only in a specific position; ordinary identifiers elsewhere (a
variable of the same name is unaffected).

| Word | Significant position |
|---|---|
| `package`, `import`, `extern`, `const`, `subscript` | top-level declaration leader |
| `const`, `delete` | statement leader (when followed by an identifier) |
| `where`, `channel` | type / expression position. Both are unaffected as names: `where := 5` and `channel := 5` are ordinary declarations |
| `Option`, `Result`, `Channel` | type / expression position. These are not reserved either, but §3.5.1 bars **every** uppercase name from a run-time binding position, so `Option := 5` is refused for the same reason `Foo := 5` is; they remain legal as a user's own type name, which shadows the builtin |
| `void` | a `Result`'s ok payload, and nowhere else ([§5.3.6](03-types.md#536-enums-option-result)). Not a primitive type keyword: `int`/`float`/`bool`/`string`/… are lexed as keywords, `void` is an ordinary identifier the type parser recognises in that one slot, so a variable named `void` is still legal |
| `pass` | a whole statement, and only then — the no-op ([§14.1](10-statements.md#141-blocks)). `pass := 0` and `pass = pass + 1` stay ordinary code |
| `packed`, `align` | immediately before `struct` in a top-level declaration (`align` as `align(N)`; [§17.1a](12-aggregates.md#171a-packed-layout)). Ordinary everywhere else, including as a field or variable name |
| `inline`, `cold`, `comptime`, `requires` | declaration attributes immediately before a top-level `fn` (`inline` as `inline(always)` or `inline(never)`; `requires(cond)` takes a boolean condition in parameter scope; [§15.1](11-functions.md#151-declarations), [§15.7](11-functions.md#157-compile-time-function-evaluation)). Ordinary everywhere else, including as a field, variable, or function name |
| `derive` | `derive(Table)` immediately before a top-level `enum` or `struct` declaration, or `derive(SoA)` before a top-level `struct` ([§15.8](11-functions.md#158-derivetable-hooks)). Ordinary everywhere else |
| `unroll` | loop attribute immediately before a sequential `for` (`unroll(N)` or `unroll(never)`; [§14.4](10-statements.md#144-loops)). Ordinary everywhere else, including as a field, variable, or function name; a call `unroll(x)` not followed by `for` remains an ordinary call |
| `bounded`, `vector` | type position, immediately before `[` ([§4.2](02-grammar.md#42-types)) |
| `sink` | parameter modifier |
| `yield` | `subscript` body |
| `free` | `handle` body |
| `range` | `for … in` head — recognised **only to refuse it** (§14.4) |
| `None`, `Some`, `Ok`, `Err` | value constructors |
| `_` | `match` wildcard pattern |
| all builtin names (`len`, `push`, `str`, `wait`, …) | resolved as calls; never reserved ([§29](16-builtins.md)) |
