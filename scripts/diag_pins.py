#!/usr/bin/env python3
"""FRICTION 97: every user-facing diagnostic has pinned wording.

The metric is the one entry 97 recorded: a diagnostic counts as pinned when an
18-character run of one of its literal pieces appears in the pinned corpus
(`# expect:` lines under tests/, plus the tests/diag, tests/warn and tests/abort
`.err` goldens). A literal piece under 18 characters cannot be matched in
principle, so it is not a rule here.

`compiler/emit/` runs only on a program `compiler/types/` accepted, so its
`_bad` calls are invariant guards, not user contracts: every rule a program can
actually reach has its refusal in the types layer with its own pinned wording
(push, keys, `is`, `delete`, soa, or_return, parallel and struct cycles were
each measured that way). The C-callback ABI rules are the exception -- types/
does not model the C ABI -- and tests/diag/ pins those. So an uncovered emit
message is reported, not failed; an uncovered message anywhere else fails.

`die` is a second refusal channel: compiler/types/ runs before a checker state
exists, so its source rules use `die(path + "...: error: ...")`. Those count. A
`die` whose text never carries `: error: ` is the compiler talking about itself
-- CLI usage, a file it cannot read, the corelib it cannot find -- and is not a
diagnostic a well-formed program can build, so it is skipped rather than
excused by name.
"""
import glob
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CALLS = ("_bad", "_cerr", "_err", "die")
LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')
MIN_RUN = 18

# Pinned by a shorter run, or by a generated-program lane rather than a fixture.
EXCUSED = {
    "(x) to convert with wraparound":
        "pinned by `does not fit u8` in tests/reject/sized_lit_variadic.ty",
    "expression too deeply nested to type-check (max 1024)":
        "pinned by tests/expression_scale.sh",
    "expression too deeply nested to type-check (max 2000)":
        "pinned by tests/expression_scale.sh",
    "duplicate arm for ":
        "pinned by `duplicate arm for` in tests/reject/match_duplicate_enum_arm.ty",
}


def _calls(path):
    src = open(path, encoding="utf-8", errors="replace").read()
    out = []
    for m in re.finditer(r"\b(?:" + "|".join(CALLS) + r")\s*\(", src):
        i = m.end() - 1
        depth = 0
        j = i
        while j < len(src):
            c = src[j]
            if c == '"':
                j += 1
                while j < len(src) and src[j] != '"':
                    j += 2 if src[j] == "\\" else 1
            elif c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        lits = [s for s in LIT.findall(src[i:j + 1]) if len(s) >= MIN_RUN]
        if m.group(0).startswith("die") and not any(": error: " in s for s in lits):
            continue
        if lits:
            out.append((path, src.count("\n", 0, m.start()) + 1, lits))
    return out


def _corpus():
    parts = []
    for p in glob.glob(os.path.join(ROOT, "tests", "**", "*.ty"), recursive=True):
        for ln in open(p, encoding="utf-8", errors="replace"):
            if ln.startswith("# expect: "):
                parts.append(ln[len("# expect: "):].rstrip("\n"))
    for pat in ("diag", "warn", "abort"):
        for p in glob.glob(os.path.join(ROOT, "tests", pat, "*.err")):
            parts.append(open(p, encoding="utf-8", errors="replace").read())
    return "\n".join(parts)


def _covered(lits, blob):
    return any(piece[i:i + MIN_RUN] in blob
               for piece in lits
               for i in range(len(piece) - MIN_RUN + 1))


def main():
    blob = _corpus()
    seen = {}
    for p in glob.glob(os.path.join(ROOT, "compiler", "**", "*.ty"), recursive=True):
        for path, line, lits in _calls(p):
            seen.setdefault("\u2026".join(lits), []).append((path, line))
    uncovered = {k: v for k, v in seen.items() if not _covered(k.split("\u2026"), blob)}
    fail = []
    guards = []
    for key, sites in sorted(uncovered.items()):
        rel = os.path.relpath(sites[0][0], ROOT)
        if key in EXCUSED:
            continue
        if rel.startswith("compiler/emit/"):
            guards.append((rel, sites[0][1], key))
            continue
        fail.append((rel, sites[0][1], key))
    stale = [k for k in EXCUSED if k not in uncovered]
    for rel, line, key in fail:
        print("diag-pins: UNPINNED %s:%d  %s" % (rel, line, key))
    for key in stale:
        print("diag-pins: STALE EXCUSE  %s" % key)
    print("diag-pins: %d distinct diagnostics, %d pinned, %d excused, "
          "%d emit-phase invariant guards" %
          (len(seen), len(seen) - len(uncovered), len(EXCUSED), len(guards)))
    return 1 if fail or stale else 0


if __name__ == "__main__":
    raise SystemExit(main())
