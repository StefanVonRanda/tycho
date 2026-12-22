# Strings

> **Memory:** Strings are values: assigning or slicing a string copies its bytes,
> so two variables never share storage.

A `string` is a **byte** string with a known length, not a sequence of
characters: every indexing operation on it is a byte operation.

## `len`, indexing and slicing are all bytes

```tycho
fn main():
    s := "hello"
    println(str(len(s)))        # 5
    println(str(s[0]))          # 104 -- a byte VALUE, an int, not a 1-char string
    println(s[1:3])             # el -- a slice IS a string
```

`s[i]` is the byte at `i` as an `int`, O(1) and bounds-checked. `s[a:b]` is the
half-open byte range as a new string, O(slice length); out-of-range bounds
**clamp** rather than abort (`strings.slice_str` is the checked form).

## The trap: `len` is not the character count

Non-ASCII text has more bytes than characters, so the natural program is the
wrong one. (The examples below `import`, so each is a `package main` in its own
directory.)

```tycho
package main
import "core:utf8"

fn main():
    s := "héllo"
    println(str(len(s)))            # 6 -- BYTES
    println(str(utf8.count(s)))     # 5 -- characters
    println(s[0:2])                 # h? -- a slice through the middle of `é`
```

The third line is the failure: `s[0:2]` cuts `é` in half and yields a stray
continuation byte — mojibake, not an error, because the slice is a valid byte range.

**`utf8.count(s)` returns `-1` on invalid input** rather than a count, so a
negative answer is your signal that the bytes are not UTF-8 at all.

## Stepping by character

`utf8.decode(s, at)` returns the codepoint at a byte offset and how many bytes it
occupied.

```tycho
package main
import "core:utf8"

fn main():
    s := "héllo"
    i := 0
    n := 0
    for i < len(s):
        cp, nb := utf8.decode(s, i)
        if nb <= 0:
            nb = 1          # REQUIRED -- see below
        i = i + nb
        n = n + 1
    println(str(n))         # 5
```

**The `nb <= 0` guard is not optional.** On invalid input `decode` returns a
non-positive width, and a loop that adds it never advances — so a caller who
trusts the return spins forever on exactly the input an attacker controls.
`utf8.valid(s)` checks a whole string up front, but a streaming caller cannot
afford the second pass, which is why the guard belongs in the loop.

## Validating before you trust

```tycho
package main
import "core:utf8"

fn main():
    println(str(utf8.valid("héllo")))               # true
    println(str(utf8.valid("a" + chr(0xC0) + "b"))) # false -- 0xC0 starts nothing
```

Validate anything that arrives from a file, a socket or a user before you treat
it as text. A validator that accepts an overlong encoding is a filter bypass: the
same character arrives by a spelling the filter above it did not recognise, which
is why `core:utf8` rejects overlongs, surrogates and anything above U+10FFFF
rather than decoding them leniently.

## Building strings

`+` produces a new string value (on a uniquely owned accumulator, `string + char`
is lowered to an in-place append). Interpolation is `f"..."` with `{}` holes.

```tycho
fn main():
    who := "world"
    n := 3
    println("hello " + who)         # hello world
    println(f"{who} x{n}")          # world x3
```

## Building long strings

`s = s + x` on a uniquely owned local accumulator is lowered to an in-place
append: amortized O(len(`x`)), growing geometrically and recycling the old
buffer. That inference is narrow, though: a general `+` expression, an
accumulator kept alive elsewhere, or a builder stored through another binding
copies the whole accumulated string on every step. A loop that appends N
pieces that way costs O(N²) copied bytes and leaves the discarded intermediates
in the enclosing arena until it exits.

For a long or hot builder, keep the bytes in `core:buffer.Buffer`, reserve the
expected final size once with `reserve_cap`, append each piece with `write` or
`write_byte`, and convert once at the end with `as_string`. `clear` keeps the
capacity for the next rebuild; `arrays.join(xs, sep)` is the shortcut when you
already have the pieces as `[string]`.

```tycho
package main
import "core:buffer"

fn main():
    b := buffer.new()
    buffer.reserve_cap(&b, 64)
    buffer.write(&b, "cache:")
    for i := 0; i < 3; i = i + 1:
        buffer.write_byte(&b, 47)          # '/'
        buffer.write(&b, "key-")
        buffer.write(&b, str(i))
    key := buffer.as_string(b)
    println(key + " len=" + str(len(key)))
```

```output
cache:/key-0/key-1/key-2 len=24
```

## Where the rest lives

| You want | Look in |
| --- | --- |
| case, trim, split, find, replace, padding, parsing | [`core:strings`](corelib.md) |
| character counts, decoding, validation, encoding | [`core:utf8`](corelib.md) |
| the byte-level type with no text semantics at all | [`bytes`](types.md) |
| building a long string from many pieces | `core:buffer` (`Buffer`) — see above |
| `len`, `chr`, `char_at`, `find` and the other builtins | [Builtins](builtins.md) |

The rule that ties them together: **the language gives you bytes, and `core:utf8`
gives you characters.** Use `core:utf8` for any text that arrives from outside your program.
