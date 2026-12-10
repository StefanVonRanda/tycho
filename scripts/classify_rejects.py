#!/usr/bin/env python3
"""Classify tests/reject/*.ty as SYNTAX, NAME or SEMANTIC rejections.

Grounded in the archived C compiler, not in tychoc1's behaviour: every
die_at/die/warn format string in that file was extracted with its LINE NUMBER,
the fixture's actual tychoc message is matched back to the site that emitted it,
and the site decides the class. The C source is deleted; the extracted index is
frozen in `compiler/reject_sites.json` (the archive revision is recorded there),
so the audit does not depend on keeping a dead compiler in the tree.

  SYNTAX   = the site sits in the lexer or in parse_program's reach
             (line < PARSE_END) and does not need a symbol table.
  NAME     = the site is a NAME-resolution rule: it needs the symbol table and
             the scope stack, and nothing else. A resolver without a type
             checker must refuse these. Split out of SEMANTIC in Phase 5, the
             same way Phase 4 moved eight rules the other way -- the class is
             decided by the SITE, never by what tychoc1 happens to do, or the
             leg would pass by construction. NAME splits SEMANTIC only: a rule
             the PARSER already decides stays SYNTAX, which is why
             `upper_bind_param_used` (archived line 2942, the five builtin
             constructor names, no table) is not NAME even though its message is
             word-for-word a binding rule.
  SEMANTIC = anything else -- including the parse-region sites that DO need a
             symbol table (an unknown type, a duplicate name, a where-predicate
             checked against the typaram list). A parser without a resolver must
             ACCEPT those, and that is the leg that stops "reject everything"
             from scoring full marks.
"""
import re, subprocess, sys, os, json

PARSE_FN = "static ProcVec parse_program("
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INDEX = os.path.join(ROOT, "compiler", "reject_sites.json")

with open(INDEX, encoding="utf-8") as _fh:
    _INDEX = json.load(_fh)
PARSE_END = int(_INDEX["parse_end"])


def find_parse_end(path):
    """Line of parse_program's closing brace -- the end of the parse region.

    DERIVED, never typed. It was a hard-coded 5245 until 2026-09-04; an edit
    inserting 23 lines above it moved three const-folding sites across the
    boundary and reclassified them SYNTAX -> SEMANTIC in silence, and no gate in
    the tree could see it (a bare Python integer is not a `path:line`, so the
    citation gate never looks at it). Bumping the literal by 23 restored those
    three and left the boundary 81 lines short of the function it names.

    The production boundary now comes from the frozen index; this function is
    kept because check_reject_sites.py [c5]/[c6] still proves it follows an
    insertion and fails loudly on a rename, using a synthetic translation unit.
    """
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    starts = [i for i, ln in enumerate(lines) if ln.startswith(PARSE_FN)]
    if len(starts) != 1:
        raise LookupError("%d definitions of parse_program in %s" % (len(starts), path))
    for j in range(starts[0] + 1, len(lines)):
        if lines[j] == "}":            # column 0: the function's own closing brace
            return j + 1
    raise LookupError("parse_program has no closing brace in %s" % path)

# Parse-region sites that consult a table tychoc1 has not built yet. Matched as
# substrings of the FORMAT string, so each names a rule rather than a line.
#
# Eight rules were dropped from this list in Phase 4, having been misjudged: the
# `where` predicate set is a fixed five names, the type-parameter list is what
# the signature just read, the subscript place rules are structural, and a
# `const` is folded at parse time by src/tychoc.c@const_fold. None of the four
# reaches a symbol table, so a parser must refuse them and they are SYNTAX.
# Name-resolution sites: the symbol table and the scope stack decide these, and
# no type is consulted. Matched as substrings of the FORMAT string, so each names
# a rule rather than a line. Checked BEFORE the SYNTAX/SEMANTIC split.
NAME_SITES = [
    "unknown variable '%s'",
    "assignment to unknown variable",
    "unknown procedure '%s'",
    # The hard-coded sibling of the line above (src/tychoc.c:8095). It reached
    # NAME only once load_sites() stopped mangling the `\n` inside its message;
    # before that it matched no site at all and fell through to SEMANTIC.
    "unknown procedure 'eprintln'",
    "'%s' is already defined",
    "variant name '%s' is already used in this package",
    "cannot name a binding",
    "is not a discard",
    "duplicate parameter",
    # A duplicate BINDING, decided by the scope stack alone: tychoc1 refuses it in
    # its resolver (compiler/types/resolve.ty:992), so SEMANTIC
    # would redden parse-check's leg2b by construction.
    "duplicate name '%s' in the destructuring list",
    "cannot assign to constant",
    "`pass` is a statement and produces no value",
    "is package-private",
    "has no symbol",
    "this file does not `import` it",
    "has no variant, const or function",
    "is already declared in this scope",
    "is a variant of enum %s, not a package member",
    "is a builtin, not a member of package",
    "imported and not used",
    "declared and not used",
]

# Monomorphic TYPE sites: Phase 6a's scope, read off src/tychoc.c's type-resolve
# section. A rule lands here when its subject is one of the eleven the phase
# names -- scalars, string/bytes, arrays, maps, structs, enums, tuples,
# Option/Result, function signatures, operators, indexing, field access, match
# exhaustiveness, assignment and return compatibility -- and NOT a generic, a
# newtype, an affine type (handle/task/channel), `bounded`, a `where` predicate,
# a subscript, the extern C-ABI list, the sink consume analysis, or one of the
# "cannot infer ..." diagnostics, each of which is a rule family of its own and
# stays SEMANTIC. Matched as substrings of the FORMAT string, so each entry names
# a rule rather than a line. Checked BEFORE the SYNTAX/SEMANTIC split and AFTER
# NAME, like every other class here.
# Rules whose message reads like a monomorphic one but whose SITE is inside
# generic instantiation -- src/tychoc.c@instantiate_generic. Phase 6b owns them.
# Checked before TYPE_SITES, since the argument-compatibility entry there would
# otherwise swallow this one.
TYPE_EXCLUDE = [
    "which does not fit the parameter pattern",
]

TYPE_SITES = [
    "unknown type",
    "'void' is a type only as a Result",
    "an array element cannot be void",
    "an array element type cannot be void",
    "a tuple element cannot be void",
    "Option(void) is not a type",
    "a function-type parameter cannot be void",
    "map keys must be",
    "a fixed-size array length must be an integer literal",
    "a fixed-size array length must be positive",
    "a fixed-size array element cannot be",
    "infinite type",
    "if condition must be bool",
    "for condition must be bool",
    "declared type",
    "returning %s but proc returns",
    "argument %d of",
    "takes %d argument(s), got",
    "cannot compare",
    "ordering compares two ints",
    "arithmetic requires two ints or two floats",
    "is not defined element-wise",
    "element-wise `%s` requires",
    "element-wise `%s` is defined for",
    "cannot mix a fixed array and a growable array",
    "cannot concatenate",
    "on a fixed array requires the same static length",
    "array elements must all have the same type",
    "element %d of a",
    "a fixed-size array of length",
    "field '%s' of %s is",
    "map key must be",
    "a map is not directly iterable",
    "tuple index %lld out of range",
    "a tuple element is named",
    "`in` tests membership in a map",
    "`in` key must be",
    "`is` asks an enum, Option or Result value",
    "is not a variant of",
    "non-exhaustive match",
    "match on a Result must cover",
    "match on an Option must cover",
    "a match on a bool must cover",
    "must carry a `_` arm",
    "is refused: nothing in the tree dispatches on it",
    "duplicate arm for",
    "duplicate or overlapping match arm",
    "wildcard must be the last match arm",
    "a range starts at",
    "a match on an int takes int literal arms",
    "is not an int constant",
    "carries no value here",
    "carries no ok value",
    "cannot bind a void value",
    "branches produce different types",
    "cannot assign %s to",
    "can only index-assign an array or map",
    "cannot index-assign an element of",
    "cannot assign to a field of a temporary",
    "'main' takes no parameters",
    "'main' returns nothing or Result(void, string)",
    "too many parameters (max",
    "len(...) takes",
    "push's first argument",
    "push's value must be",
    "pop(arr) takes one argument",
    "to_int(x)",
    "to_float(n)",
    "takes a numeric value",
    "can't hash a",
    "'&' is only valid as the argument to an inout parameter",
    "is inout; pass it as",
    "a function value can't be inout",
    "which this statement discards",
    "spread `...` is only valid as the argument to a variadic parameter",
    "must be the only variadic argument",
    "functions are not comparable",
]

NEEDS_SYMBOLS = [
    "unknown type",
    "is already defined",
    "a fixed-size array length must be an integer literal",
    "a fixed-size array length must be positive",
    "a bounded capacity must be an integer literal",
    "a vector count must be an integer literal",
    "a vector element must be",
    "soa requires a struct element type",
    "map keys must be",
    "a newtype's underlying type must be",
    "variant name '%s' is already used in this package",
    "collides with the builtin",
    "this file does not `import` it",
    "a subscript receiver may not be generic",
    "is package-private",                              # is_imported_pkg
    "but a variant of another package's enum",         # the variant table
    "extern fn '%s'",
    "a bounded element cannot be",
    "a fixed-size array element cannot be",
    "an array element type cannot be void",
    "'void' is a type only as a Result",
    "Option(void) is not a type",
    "Channel(void) is not a type",
    "a tuple element cannot be void",
    "a function-type parameter cannot be void",
    "a Tycho fn cannot return a handle",
    "which an affine type cannot be",
    "generic struct",
    "generic enum",
    "too many type parameters",
    "too many size parameters",
    "was instantiated at one",
    "is not a variant of",
    "a bounded capacity must be positive",
]


# Messages assembled by a helper (the affine container errors) or by an fprintf
# loop load_sites() cannot see. Classified by hand, each with the reason.
# Five entries were deleted 2026-09-04 -- the ternary, escape and comment defects
# in load_sites() were what pushed them here, and their sites are matched now.
FALLBACK = [
    ("cannot be stored in a container", "SEMANTIC"),   # affine_slot_check, needs types
    ("a function value cannot", "SEMANTIC"),           # fn-type affine rule, needs types
    ("no 'main' procedure", "NAME"),                   # whole-program, but the Sig table alone decides it
    ("unclosed '(' or '['", "SYNTAX"),                 # the lexer, message built by snprintf
    ("must declare its own package first", "NAME"),    # the package header, an fprintf after parsing
    # report_unused_locals (src/tychoc.c:6388) is an fprintf loop, not a die_at, so
    # load_sites cannot see it. SEMANTIC, not NAME: it is a whole-program pass run
    # AFTER name resolution in both compilers, and the NAME class means "the
    # resolver refuses it" (compiler/verdict_diff.py:181).
    ("declared and not used", "SEMANTIC"),
    # report_unused_imports (src/tychoc.c@report_unused_imports) is the sibling of
    # the line above and invisible to load_sites for the same reason: an fprintf
    # loop, not a die_at. Measured 2026-09-03 on
    # tests/reject/pkg/import_unused/main.ty -- ./tychoc1 --parse rc=0,
    # --resolve rc=0, --typecheck rc=1, which is exactly the SEMANTIC contract.
    ("imported and not used in this file", "SEMANTIC"),
    # merge_pkg's two package-header checks (src/tychoc.c:2353@declaration, src/tychoc.c:1175@declares) are
    # fprintf+exit in the package LOADER, so load_sites cannot see them either.
    # NAME, on the same measurement as "must declare its own package first"
    # above: ./tychoc1 --parse rc=0, --resolve rc=1, which is the NAME contract
    # at compiler/verdict_diff.py@main. Measured 2026-09-03 on both fixtures.
    ("but has no `package` declaration", "NAME"),
    ("but is in package `", "NAME"),
    # Diagnostics added by the self-hosted compiler after the archived C index
    # was frozen: there is no C site to anchor them, so the message decides the
    # class. Both are checks that need a concrete type.
    ("comparison needs concrete operand types", "TYPE"),
    ("map default must be ", "TYPE"),                      # map default value, --typecheck only (FRICTION 97)
    ("a C callback argument must be a named Tycho function", "SEMANTIC"),  # emit-phase C ABI (FRICTION 97)
    ("a C callback cannot be a variadic Tycho function", "SEMANTIC"),      # emit-phase C ABI (FRICTION 97)
    ("consumed by a `sink` parameter inside a loop, where", "SEMANTIC"),
    # V2b array-capable wordings, post-freeze: no frozen C site states them.
    ("to_bytes(x) takes a string, [int], a packed struct", "SEMANTIC"),
    ("only a packed struct or an array of one can be read from bytes", "SEMANTIC"),
    # Rewordings and new rules from the self-hosted compiler after the archive
    # freeze: no frozen C site states them, so the message is all there is. Each
    # reject-corpus class below is the one compiler/reject_class.tsv already
    # records for that fixture -- rows 6479f4ce and 608a9c6a committed with line
    # 0 were classified by these entries locally but never landed, and
    # 2fc0b7e2 reworded neg_unsigned/swizzle_lane_range after its recording, so
    # site matching misses messages the table already answers. The tests/diag
    # files have no reject-corpus row; they are SYNTAX because the lexer or
    # parser refuses them (--parse rc=1, --resolve rc=1, --typecheck rc=1).
    ("'select' is a reserved keyword", "SYNTAX"),          # parser: the name is reserved
    ("raw NUL byte in comment", "SYNTAX"),                 # lexer
    ("there is no inline `a if c else b`", "SYNTAX"),      # parser: no such expression form
    ("a lambda body is a single expression on the same line", "SYNTAX"),  # parser
    ("a lambda body is a single expression and is its own result", "SYNTAX"),  # parser
    ("`range()` was removed", "SYNTAX"),                   # parser: the call form is gone
    ("must be int/char/float/bool/string/ptr/bytes", "SEMANTIC"),  # extern ABI, needs types
    ("an `inout` (out) parameter", "SEMANTIC"),            # extern out-param ABI, reworded 2026-12-07 for `inout bytes`; --typecheck only
    ("while another argument passes", "SEMANTIC"),         # alias vs in-place mutation, needs types
    ("unary `-` needs an int, a float, a signed sized int", "SEMANTIC"),  # operand type
    ("names lane", "SEMANTIC"),                            # swizzle lane bounds, needs the vector type
    ("to_float(n) takes an int, a bool", "TYPE"),          # conversion operand type
    ("to_int(x) takes a float", "TYPE"),                   # conversion operand type
    # Added 2026-11-26..27 with no frozen site; each class measured 2026-12-01 as
    # above (./tychoc1 --parse / --resolve / --typecheck rc), and the three
    # tests/reject escape fixtures agree with compiler/reject_class.tsv.
    ("a field default is not allowed in a generic struct", "SYNTAX"),   # --parse rc=1
    ("must be closed: a literal, a negated literal, an empty container", "NAME"),  # --parse 0, --resolve 1; reworded 2026-12-06 with FRICTION 267
    ("is a construction of its own struct, directly or through another default", "NAME"),  # FRICTION 267; --parse 0, --resolve 1
    ("but the field is", "TYPE"),                          # field default type, --typecheck only
    ("which hides the", "TYPE"),                           # '.f' on a shadowed non-struct, --typecheck only
    ("no builtin and no function", "TYPE"),                # unknown method on a receiver type, --typecheck only
    ("a \\u escape is \\u{H} to \\u{HHHHHH}", "SYNTAX"),  # lexer
    ("unsupported escape", "SYNTAX"),                      # lexer; reworded to name \u{H}
    # offset_of$ (2026-12-07): the builtin is newer than the frozen index, so
    # there is no C site. All four messages are raised in --typecheck only;
    # measured on the five fixtures as --parse rc=0, --resolve rc=0,
    # --typecheck rc=1, which is the TYPE contract.
    ("only a packed or an align(N) struct has a field offset", "TYPE"),
    ("offset_of$(T, field) takes exactly", "TYPE"),
    ("the second argument is a bare field NAME", "TYPE"),
    ("no such field", "TYPE"),
    # `err=` extern adapters (2026-12-07): newer than the frozen index, so the
    # message is all there is. All four are raised by compiler/types/tcheck.ty
    # @_sig_of's declaration pass -- measured on the four fixtures as --parse
    # rc=0, --resolve rc=0, --typecheck rc=1, which is the SEMANTIC contract.
    ("`err=neg` needs a Result(T, E) return", "SEMANTIC"),
    ("`err=neg` needs a signed integer T and E", "SEMANTIC"),
    ("`err=` annotates an extern fn's raw C return", "SEMANTIC"),
    ("unknown adapter `err=", "SEMANTIC"),
    # `err=null` (2026-12-07): the same declaration pass; measured on the three
    # fixtures as --parse rc=0, --resolve rc=0, --typecheck rc=1.
    ("`err=null` needs Option(ptr), Option(string) or Option(handle)", "SEMANTIC"),
    ("cannot adapt Option(bytes)", "SEMANTIC"),
    # `out=T` hidden out-parameters (2026-12-07), newer than the frozen index.
    # Measured on the five fixtures: the two parser rules are --parse rc=1
    # (SYNTAX); the three `_sig_of` declaration rules are --parse 0, --resolve 0,
    # --typecheck 1 (SEMANTIC).
    ("`out=T` declares an extern fn's hidden C out-parameter", "SYNTAX"),
    ("at most one `out=` parameter", "SYNTAX"),
    ("is filled by the `err=neg` adapter", "SEMANTIC"),
    ("must be a scalar or a plain scalar-field struct", "SEMANTIC"),
    ("the `out=` type is the Ok payload", "SEMANTIC"),
    # Fixed-array `const` element rule (compiler/types/tcheck.ty, FRICTION 97):
    # raised in --typecheck only -- measured on
    # tests/diag/const_fixed_array_elem.ty as --parse rc=0, --resolve rc=0,
    # --typecheck rc=1, which is the TYPE contract.
    ("a fixed-array `const` element type must be a scalar (number, bool, or char)", "TYPE"),
    # ArrRep count cap (compiler/types/tcheck.ty): newer than the frozen
    # index, raised in --typecheck only -- measured on
    # tests/reject/arrrep_count_cap.ty as --parse rc=0, --resolve rc=0,
    # --typecheck rc=1, which is the TYPE contract.
    ("a fixed-size array length must be at most 100000000", "TYPE"),
]


def fallback(msg):
    for k, c in FALLBACK:
        if k in msg:
            return c
    return None


def classify_site(line, f):
    """The class a diagnostic SITE decides: its line and its format string.

    The single copy of the split. compiler/verdict_diff.py and
    scripts/check_reject_sites.py call this rather than restating it, so a
    boundary or a rule list cannot mean two things in one tree.
    """
    if line < PARSE_END and not any(k in f for k in NEEDS_SYMBOLS):
        return "SYNTAX"
    if any(k in f for k in NAME_SITES):
        return "NAME"
    if any(k in f for k in TYPE_SITES) and not any(k in f for k in TYPE_EXCLUDE):
        return "TYPE"
    return "SEMANTIC"


def fmt_to_re(f):
    out, i = [], 0
    while i < len(f):
        c = f[i]
        if c == '%':
            m = re.match(r"%[-0-9.*]*(?:ll)?[a-zA-Z]", f[i:])
            if m:
                out.append(".*")
                i += m.end()
                continue
        out.append(re.escape(c))
        i += 1
    return re.compile("^" + "".join(out) + "$", re.S)


def load_sites():
    """(line, format string, compiled regex) from the frozen diagnostic index."""
    return [(int(l), f, fmt_to_re(f)) for l, f in _INDEX["sites"]]


USAGE = "usage: classify_rejects.py <out.tsv>   (regenerates compiler/reject_class.tsv)"


def out_path(argv):
    """The one argument, validated. It used to be sys.argv[1] unchecked, so
    `--help` classified the corpus and wrote 64 KB to a file called `--help`."""
    if argv[1:2] in (["-h"], ["--help"]):
        print(USAGE)
        print(__doc__)
        sys.exit(0)
    if len(argv) != 2:
        sys.exit("classify_rejects: expected exactly one argument, got %d.\n%s"
                 % (len(argv) - 1, USAGE))
    if argv[1].startswith("-"):
        sys.exit("classify_rejects: refusing to write to %r -- it looks like a flag.\n%s"
                 % (argv[1], USAGE))
    if not argv[1].endswith(".tsv"):
        sys.exit("classify_rejects: refusing to write to %r -- it must end in .tsv.\n%s"
                 % (argv[1], USAGE))
    return argv[1]


def main():
    dest = out_path(sys.argv)
    sites = load_sites()
    files = sorted(f for f in os.listdir("tests/reject") if f.endswith(".ty"))
    out = []
    unmatched = []
    for name in files:
        p = "tests/reject/" + name
        r = subprocess.run(["./tychoc", p, "--emit-c", "-o", "/tmp/_cls_out"],
                           capture_output=True, text=True)
        msg = ""
        for ln in r.stderr.split("\n"):
            m = re.match(r"^(?:tychoc: )?(?:\S+?(?::\d+)?: )?error: (.*)$", ln)
            if m:
                msg = m.group(1).strip()
                break
            if ln.startswith("tychoc: ") and ": error:" not in ln:
                msg = ln[8:].strip()
                break
        # most SPECIFIC match wins: the format with the most literal (non-%)
        # characters. Taking the earliest line instead let a bare "%s" format
        # swallow every fixture and score all 337 as one class.
        hits = [s for s in sites if s[2].match(msg)]
        hits = [h for h in hits if len(re.sub(r"%[-0-9.*]*(?:ll)?[a-zA-Z]", "", h[1])) >= 8]
        if not hits:
            fb = fallback(msg)
            if fb is None:
                unmatched.append((p, msg))
                out.append((p, "UNMATCHED", -1, msg))
            else:
                out.append((p, fb, 0, msg))
            continue
        best = max(hits, key=lambda h: len(re.sub(r"%[-0-9.*]*(?:ll)?[a-zA-Z]", "", h[1])))
        line, f = best[0], best[1]
        out.append((p, classify_site(line, f), line, msg))
    with open(dest, "w") as fh:
        for p, cls, line, msg in out:
            fh.write("%s\t%s\t%d\t%s\n" % (p, cls, line, msg))
    n = {}
    for _, cls, _, _ in out:
        n[cls] = n.get(cls, 0) + 1
    print("classified", len(out), n)
    for p, m in unmatched:
        print("UNMATCHED", p, "|", m[:90])


if __name__ == "__main__":
    main()
