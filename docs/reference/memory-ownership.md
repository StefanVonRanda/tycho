# Memory ownership

> **Memory:** a Tycho array owns its buffer. Assigning, storing or slicing
> copies it; a read-only parameter borrows it; an `inout` parameter mutates
> the caller's place. There is no sharing and no copy-on-write.

This page is the cost side of [arrays and slices](arrays-slices.md): what an
array owns, what each way of passing it costs, and which shapes mutate
without allocating a new array. The rules stated here are the ones that
page and [basics](basics.md) define; the shapes are collected here because
hot loops are where they matter.

## What an array owns

An array value owns its elements and, for a composite element type, their
buffers too. Assigning copies deeply: `b := a` gives `b` independent
storage, and later mutation of either leaves the other untouched. Two
variables never share mutable storage, and there is no copy-on-write
behind a copy — a copy is a copy.

A slice `xs[a:b]` is an ordinary array value, not a view. Stored, it owns a
deep copy of the ranged elements. Passed to a function, the ranged
elements are copied first, then read — even to a read-only parameter.
Mutating `xs` afterwards never affects the slice, and a slice cannot
dangle. Composing slices copies at each step (`xs[1:5][1:3]` copies twice).

The one exception is a string slice passed straight to a function: that is
a zero-copy view of the source string. Storing, returning, pushing or
binding it copies into a fresh substring. `TYCHOC_NO_SLICE_VIEW=1` and
`TYCHOC_NO_STR_VIEW=1` turn the two views off; neither changes results.

## What a copy costs

| Operation | Cost |
| --- | --- |
| `b := a` (array assignment) | Deep copy: every element, and every nested buffer |
| Storing a slice `_s := xs[a:b]` | Deep copy of the ranged elements |
| Passing a slice `f(xs[a:b])` | Copy of the ranged elements, then the borrow below |
| Passing a whole array to a read-only parameter | Descriptor only; no element copy, storage borrowed |
| `inout` parameter `f(&xs)` | Copy-in/copy-out of the descriptor, exclusive for the call; no element copy unless the callee grows or replaces storage |

A read-only parameter may only read: pushing to it or indexing into it for
writing is a compile error. To mutate, copy first (`b := a`) or take the
parameter `inout`. An `inout` argument must name a mutable place — a
variable or a field of one — the same variable may not fill two `inout`
parameters of one call, and a slice of `xs` may not be passed alongside
`&xs` in one call, since the `inout` could reallocate `xs`'s buffer.

## Three shapes that do not allocate on the hot path

### 1. Mutate through a place

An element of a composite array is a place, and a map value reached by
`m[k]` is a place. Write through the place instead of reading a copy out,
mutating it and writing it back:

```tycho
tags := [["a"], ["b"]]
push(tags[0], "extra")          # the element's array grows in place

index := ["tycho": [1]]
push(index["tycho"], 2)         # a map value grows in place
```

The copy-out form still compiles and still works — `ps := parents[c]`,
`push(ps, v)`, `parents[c] = ps` — but the read and the writeback each copy
the element. The place form above is the same mutation with neither. The
owning variable must be mutable: you cannot project through a read-only
borrowed parameter.

### 2. Mutate an `inout` container in place

`core:arrays` removals and insertions take the array `inout` and shift its
existing storage, where the load-time spelling builds a new array and
assigns it back:

```tycho
import "core:arrays"

free := [0, 8, 16, 4]
arrays.remove_at(&free, 1)      # delete one element, in place
arrays.insert_at(&free, 1, 12)  # insert one element, in place
arrays.truncate(&free, 2)       # keep the first two, in place
```

The set is `truncate`, `clear`, `extend`, `push_index`, `remove_at`,
`drop_front` and `insert_at`. Their bounds behaviour differs: `remove_at`
and `insert_at` abort out of range, like indexing; `truncate` and
`drop_front` clamp (`n <= 0` empties a truncation and is a no-op for a
drop, `n >= len` is a no-op for a truncation and empties a drop). The
`inout` pool and container removals (`pool.remove`, `container`'s LRU and
handle-map removes) are the same shape over indexed storage: they update
the container the caller named, they do not return a rebuilt one.

### 3. Read a whole array through a read-only borrow

Passing the whole array costs nothing; passing a slice of it costs the
slice:

```tycho
fn total(xs: [int]) -> int:
    s := 0
    for v in xs:
        s += v
    return s

xs := [10, 20, 30, 40]
_t := total(xs)        # whole array: borrowed, no copy
_u := total(xs[1:3])   # slice: [20, 30] copied, then borrowed
```

If a callee only reads, pass the whole array and let it index or range
over the part it needs. Reaching for `xs[a:b]` to narrow the view is the
copy this shape avoids.

## Worked example: the Urani streamer

The Urani texture streamer's free list is a `[int]` of `(start, size)`
pairs, updated on every pool allocation and release, from the per-frame
streaming pass. Its release path built the answer as new arrays: a slice
of the prefix, pushes onto it, then a second pass merging neighbours into
another fresh array, assigned back over the free list. Its cut helper did
the same for a middle removal — slice, push the tail, return. Every pool
operation therefore allocated replacement arrays and copied the list, in
the renderer's hottest loop, for a mutation shape 2 above now expresses
with `remove_at`/`insert_at` on the list the caller already owns:

```tycho
import "core:arrays"

free := [0, 8, 16, 4]
arrays.remove_at(&free, 1)      # remove a pair: two slots, in place
arrays.remove_at(&free, 1)
arrays.insert_at(&free, 1, 12)  # insert the freed (12, 4) pair in place
arrays.insert_at(&free, 2, 4)
```

Same for a mesh loader's node stack: popping by slicing
(`stack = stack[0:k]`) copies the prefix on every step; `truncate` keeps
the first `k` in place.

## The VSM code is not an example of the problem

Urani's VSM controls are scalar setters on the GPU device — feedback on
or off, an expansion cap, a far-shadow threshold. No array or slice crosses
into Tycho there; the traversal state lives GPU-side in C. There is no
ownership hazard to document, and nothing for the three shapes to fix.
If a Tycho-side VSM structure ever carries an array on a frame path, it is
a new instance of the rules above, not a current one.
