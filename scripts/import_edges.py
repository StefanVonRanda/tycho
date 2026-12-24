#!/usr/bin/env python3
"""Compiler import-boundary lint: importer package -> imported package edges.

Parses the `import` lines of compiler/main.ty and compiler/*/*.ty, keeps
only edges between compiler-internal packages (main, lex, parse, ast, tir,
types, emit, llvm, driver), prints them sorted as `a -> b`, and compares the set
against the recorded golden compiler/imports.expected. Import spellings in
the tree are relative (`../ast`) for sibling packages and bare (`driver`)
for main.ty's driver import; `core:*` imports are not compiler-internal and
are dropped. `--record` rewrites the golden; `--selftest` proves the
checker catches a synthetic extra edge (and that a clean tree is clean).
"""
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GOLDEN = os.path.join(ROOT, "compiler", "imports.expected")
INTERNAL = {"main", "lex", "parse", "ast", "comptime", "tir", "types", "emit", "driver", "llvm"}
IMPORT_RE = re.compile(r'^\s*import\s+"([^"]+)"')
PACKAGE_RE = re.compile(r"^package\s+(\w+)")


def normalize(spec):
    """Import spec -> compiler-internal package name, or None."""
    if spec.startswith("core:"):
        return None
    name = spec.rsplit("/", 1)[-1]          # "../ast" -> "ast", "driver" -> "driver"
    return name if name in INTERNAL else None


def scan(root):
    """{(importer_pkg, imported_pkg)} over compiler/main.ty + compiler/*/*.ty."""
    files = [os.path.join(root, "compiler", "main.ty")]
    sub = os.path.join(root, "compiler")
    for d in sorted(os.listdir(sub)):
        dp = os.path.join(sub, d)
        if os.path.isdir(dp):
            files += [os.path.join(dp, f) for f in sorted(os.listdir(dp)) if f.endswith(".ty")]
    edges = set()
    for path in files:
        pkg = None
        for line in open(path, encoding="utf-8", errors="replace"):
            m = PACKAGE_RE.match(line)
            if m and pkg is None:
                pkg = m.group(1)
            m = IMPORT_RE.match(line)
            if m:
                tgt = normalize(m.group(1))
                if tgt is not None and pkg is not None:
                    edges.add((pkg, tgt))
    return edges


def fmt(edges):
    return sorted("%s -> %s" % e for e in edges)


def diff_lines(current, golden):
    """Lines describing current-vs-golden drift; empty iff identical."""
    cur, gold = set(fmt(current)), set(fmt(golden))
    out = ["+ " + e for e in sorted(cur - gold)]
    out += ["- " + e for e in sorted(gold - cur)]
    return out


def read_golden():
    edges = set()
    for line in open(GOLDEN, encoding="utf-8"):
        line = line.strip()
        if line and " -> " in line:
            a, b = line.split(" -> ", 1)
            edges.add((a.strip(), b.strip()))
    return edges


def selftest():
    rc = 0
    current = scan(ROOT)
    if diff_lines(current, current):
        print("import-check selftest: FAILED [c1] identical sets diff")
        rc = 1
    else:
        print("import-check selftest: [c1] identical edge sets compare clean")
    synthetic = ("emit", "parse") if ("emit", "parse") not in current else ("emit", "tir")
    mutated = current | {synthetic}
    caught = diff_lines(mutated, current)
    want = "+ %s -> %s" % synthetic
    if want in caught:
        print("import-check selftest: [c2] synthetic extra edge %r caught" % want)
    else:
        print("import-check selftest: FAILED [c2] synthetic edge %r not caught (got %r)" % (want, caught))
        rc = 1
    dropped = current - {next(iter(current))} if current else set()
    if dropped != current and diff_lines(dropped, current):
        print("import-check selftest: [c3] a removed edge is caught")
    else:
        print("import-check selftest: FAILED [c3] a removed edge scored clean")
        rc = 1
    return rc


def main():
    if "--selftest" in sys.argv:
        return selftest()
    current = scan(ROOT)
    if "--record" in sys.argv:
        with open(GOLDEN, "w", encoding="utf-8") as fh:
            fh.write("".join(e + "\n" for e in fmt(current)))
        print("import-check: recorded %d edges in compiler/imports.expected" % len(current))
        return 0
    golden = read_golden()
    drift = diff_lines(current, golden)
    if drift:
        print("import-check: FAILED -- compiler import edges drifted from compiler/imports.expected:")
        for line in drift[:40]:
            print("  " + line)
        print("import-check: if the new edge is intended, re-record with: python3 scripts/import_edges.py --record")
        return 1
    pkgs = sorted({p for e in current for p in e})
    print("import-check: ok (%d edges among %d packages: %s)" % (len(current), len(pkgs), ", ".join(pkgs)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
