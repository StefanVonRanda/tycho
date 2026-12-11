#!/usr/bin/env python3
"""The type-agreement gate: the checker and the C emitter each type every
expression -- the checker in compiler/types, the emitter again on its own in
compiler/emit -- and nothing compared them. FRICTION 243 and 244 were cases
where they differed in silence.

With TYCHO_TYPEAGREE=<file>, tychoc records each expression's type from both
sides (file, line, the expression's shape, the type in a shared spelling).
This compiles every accepting program in the tree to C with it on and
compares: an expression disagrees when the emitter gives it a type the checker
never did. The checker may type one expression several ways (a literal adapts
to its context; a generic body is checked per instance), so its types form a
set.

  python3 scripts/type_agreement.py            # the report
  python3 scripts/type_agreement.py --gate     # exit 1 on any disagreement, or
                                               # on a checker gap not in the baseline
  python3 scripts/type_agreement.py --record   # write the checker gaps as the baseline
"""
import collections, concurrent.futures, glob, os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINE = os.path.join(ROOT, "compiler", "type_agreement.baseline")


def programs():
    out = []
    for f in sorted(glob.glob(os.path.join(ROOT, "tests", "*.ty"))):
        if os.path.exists(f[:-3] + ".out"):
            out.append(f)
    out += sorted(glob.glob(os.path.join(ROOT, "examples", "*.ty")))
    out += sorted(glob.glob(os.path.join(ROOT, "corelib", "test", "*", "main.ty")))
    out += sorted(glob.glob(os.path.join(ROOT, "tools", "*", "main.ty")))
    out += sorted(glob.glob(os.path.join(ROOT, "tests", "pkg", "*", "main.ty")))
    return out


def record(prog):
    # Temp files live in build/ (disk), not /tmp: on hosts where /tmp is tmpfs
    # its pages charge the memcap cgroup and cannot be reclaimed, and the
    # largest TSVs reach 1.9 GiB on top of a ~6 GiB tychoc peak.
    tmp = os.path.join(ROOT, "build")
    os.makedirs(tmp, exist_ok=True)
    fd, tsv = tempfile.mkstemp(suffix=".tsv", dir=tmp)
    os.close(fd)
    os.unlink(tsv)
    c = tempfile.mktemp(dir=tmp)
    env = dict(os.environ, TYCHO_TYPEAGREE=tsv, TYCHO_CORELIB=os.path.join(ROOT, "corelib"))
    r = subprocess.run([os.path.join(ROOT, "tychoc"), prog, "--emit-c", "-o", c],
                       env=env, capture_output=True, text=True, cwd=ROOT)
    for x in (c + ".c",):
        if os.path.exists(x):
            os.unlink(x)

    # Stream the TSV instead of materializing it: the largest are 1.9 GiB, and
    # holding every row live at once inflates the parent by gigabytes that
    # then sit alongside the next compile under the cap.
    def rows():
        try:
            if os.path.exists(tsv):
                with open(tsv) as f:
                    for line in f:
                        yield line.rstrip("\n")
        finally:
            if os.path.exists(tsv):
                os.unlink(tsv)

    return prog, r.returncode, rows()


def line_of(path, n):
    try:
        with open(path if os.path.isabs(path) else os.path.join(ROOT, path)) as f:
            ls = f.read().split("\n")
        return ls[n - 1].strip() if 0 < n <= len(ls) else ""
    except OSError:
        return ""


def shape_head(fp):
    m = re.match(r"[a-z]+", fp)
    return m.group(0) if m else fp


def general(t):
    # the pattern, with declared names folded: [S:*] not [S:Body]
    return re.sub(r"([SE]):[A-Za-z0-9_]+", r"\1:*", t)


def _parse(t, i=0):
    """A type string as (head, [args]); returns it and where parsing stopped."""
    j = i
    while j < len(t) and t[j] not in "(),":
        j += 1
    head = t[i:j]
    args = []
    if j < len(t) and t[j] == "(":
        j += 1
        while j < len(t) and t[j] != ")":
            a, j = _parse(t, j)
            args.append(a)
            if j < len(t) and t[j] == ",":
                j += 1
        j += 1
    return (head, args), j


def _show(n):
    head, args = n
    if head == "bnd" and len(args) == 2:
        return "[" + _show(args[1]) + "]"       # bounded[N]T is a dynamic array to the emitter
    if head == "fun":
        return "FN"                             # the emitter interns function types (F~N)
    if head == "soa":
        return "SOA"                            # ... and soa types (O~N)
    if head.startswith("S:") or head.startswith("E:"):
        # an instance: its base name; the emitter mangles nested arguments its own way
        head = head.replace("@", "")
        for c in "$(":
            k = head.find(c, 2)
            if k > 0:
                head = head[:k]
        return head + "<>" if args or True else head
    if head.startswith("S:") or head.startswith("E:"):
        head = head.replace("@", "")            # an instance's argument, as the emitter mangles it
    if not args and head.startswith("[") and head.endswith("]"):
        return "[" + _norm(head[1:-1]) + "]"
    return head + ("(" + ",".join(_show(a) for a in args) + ")" if args else "")


def _norm(t):
    if "[" in t:
        # [T] spellings: normalize the element
        if t.startswith("[") and t.endswith("]"):
            return "[" + _norm(t[1:-1]) + "]"
    try:
        n, _ = _parse(t)
        return _show(n)
    except Exception:
        return t


def _pattern(ct):
    # a checker type with `?` parts (Ok(x) before its error type is known)
    # matches any emitter type in those places; F~ and O~ are the emitter's
    # function and soa tables
    out, i = "", 0
    while i < len(ct):
        if ct[i] == "?":
            out += ".+"
        else:
            out += re.escape(ct[i])
        i += 1
    return "^" + out + "$"


def _norm_e(t):
    t = re.sub(r"F~\d+", "FN", t)
    t = re.sub(r"O~\d+", "SOA", t)
    return re.sub(r"([SE]:[A-Za-z0-9_]+)", r"\1<>", t)


def _base_eq(c, e):
    # S:pool__Slot<> (checker, arguments dropped) against S:pool__Slot__Node<> (emitter)
    ca = re.findall(r"[SE]:([A-Za-z0-9_]+)<>", c)
    ea = re.findall(r"[SE]:([A-Za-z0-9_]+)<>", e)
    if len(ca) != len(ea) or re.sub(r"[SE]:[A-Za-z0-9_]+<>", "N", c) != re.sub(r"[SE]:[A-Za-z0-9_]+<>", "N", e):
        return False
    return all(y == x or y.startswith(x + "__") for x, y in zip(ca, ea))


def matches(ct, et):
    if ct == et:
        return True
    if _base_eq(_norm(ct), _norm_e(et)):
        return True
    if ct == et:
        return True
    if et.startswith("F~") and ct.startswith("fun("):
        return True
    if et.startswith("O~") and ct.startswith("soa("):
        return True
    if et.startswith("H~") and ct.startswith("@") and (ct.endswith("__" + et[2:]) or ct == "@" + et[2:]):
        return True                       # a handle: the emitter drops its package
    if _norm(ct) == et:
        return True
    if "?" in ct and ct != "?":
        nc, ne = _norm(ct), _norm_e(et)
        pat = ""
        i = 0
        for m in re.finditer(r"([SE]):([A-Za-z0-9_]+)<>", nc):
            pat += _pattern(nc[i:m.start()])[1:-1]
            pat += m.group(1) + ":" + re.escape(m.group(2)) + r"(__[A-Za-z0-9_]+)?<>"
            i = m.end()
        pat += _pattern(nc[i:])[1:-1]
        return re.match("^" + pat + "$", ne) is not None or re.match(_pattern(ct), et) is not None
    return False


def is_literal(fp):
    # a literal, a negated one, or a named const (FRICTION 240: it adapts like one)
    return re.match(r"^(i-?\d|f-?\d|c\d|un\(-,i|un\(-,f|n:[A-Z][A-Z0-9_]*$|fld\(n:\w+\.[A-Z][A-Z0-9_]*\)$)", fp) is not None


def worker_count():
    n = os.cpu_count() or 1
    try:
        cap = int(os.environ.get("MEMCAP_MB") or 0)
    except ValueError:
        cap = 0
    if cap <= 0:
        return n
    # Under a cap (make exports MEMCAP_MB=8192) fanning out to every core
    # OOMs the scope: tychoc recording peaks at 6066 MiB on
    # corelib/test/textmatch and corelib/test/unicode (next largest 56 MiB).
    # 9100 MiB per worker is that peak x1.5; capped runs also stop at 8.
    return max(1, min(8, n, cap // 9100))


def main():
    gate = "--gate" in sys.argv
    rec = "--record" in sys.argv
    progs = programs()
    cs = collections.defaultdict(set)
    es = collections.defaultdict(set)
    eparent = collections.defaultdict(set)   # the emitter's record of each expression's parent shape
    chains = {}
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=worker_count()) as ex:
        for prog, rc, rows in ex.map(record, progs):
            if rc != 0:
                failed.append(prog)
            for row in rows:
                p = row.split("\t")
                if len(p) < 5:
                    continue
                side, f, ln, fp, t = p[:5]
                f = os.path.relpath(os.path.join(ROOT, f)) if not os.path.isabs(f) else os.path.relpath(f, ROOT)
                key = (f, int(ln), fp)
                (cs if side == "C" else es)[key].add(t)
                if side == "E" and len(p) > 5:
                    # Parent chains repeat verbatim and can be ~256 KiB each
                    # (1.9 GiB over 88k rows, 7.6k distinct, in textmatch):
                    # keep one shared copy per distinct chain, not one per key.
                    eparent[key].add(chains.setdefault(p[5], p[5]))
    both = [k for k in es if k in cs]
    agree = 0
    unknown = []      # the checker could not type it; the emitter did
    differ = []       # both typed it, differently
    literal = []      # a literal the checker adapted to its context (an f32, a u8); the emitter records it unadapted
    for k in both:
        extra = [e for e in es[k] if not any(matches(c, e) for c in cs[k])]
        if not extra:
            agree += 1
            continue
        known = cs[k] - {"?"}
        if not known or "?" in cs[k]:
            unknown.append((k, sorted(cs[k]), sorted(es[k])))
        elif is_literal(k[2]):
            literal.append((k, sorted(cs[k]), sorted(es[k])))
        else:
            differ.append((k, sorted(cs[k]), sorted(es[k])))
    def agrees(k):
        return k in cs and k in es and all(any(matches(c, e) for c in cs[k]) for e in es[k])

    # A literal the checker adapted is proven when the emitter converts it at a
    # boundary -- a declaration, a return (no parent expression) -- or when the
    # expression it is part of agrees on both sides: a literal operated on in a
    # wider type shows in its parent's type (FRICTION 246's f32 arithmetic did).
    def parents(k):
        # the nearest ancestor of each recorded occurrence ("" at statement level)
        return set(p.split(" > ")[0] for p in eparent.get(k, set()))

    def nearest_checked(k):
        # each occurrence's nearest ancestor the checker typed, or None
        out = set()
        for chain in eparent.get(k, set()):
            anc = [a for a in chain.split(" > ") if a]
            hit = None
            for a in anc:
                if (k[0], k[1], a) in cs:
                    hit = a
                    break
            out.add(hit)
        return out

    lit_keys = set(k for k, _, _ in literal)
    proven = set()
    changed = True
    while changed:                     # a literal inside a proven literal (`-0.0`) is proven too
        changed = False
        for k, c, e in literal:
            if k in proven:
                continue
            ps = parents(k)
            if not ps or all(p == "" or agrees((k[0], k[1], p)) or (k[0], k[1], p) in proven for p in ps):
                proven.add(k)
                changed = True
    unproven = [(k, c, e) for k, c, e in literal if k not in proven]
    # An expression only the emitter typed: one of its own temporaries, the
    # literal inside a negation the checker typed whole, or a part of an
    # expression both sides typed the same. Anything else is unexplained.
    temps = negs = derived = 0
    unexplained = []
    for k in es:
        if k in cs:
            continue
        if re.search(r"n:_[a-z]+\d+", k[2]):
            temps += 1
            continue
        ps = parents(k)
        if ps and all(p.startswith("un(-,") and (k[0], k[1], p) in cs for p in ps):
            negs += 1
            continue
        nc = nearest_checked(k)
        if nc and None not in nc and all(agrees((k[0], k[1], a)) or (k[0], k[1], a) in proven for a in nc):
            derived += 1
            continue
        unexplained.append((k, [], sorted(es[k])))
    only_e = len([k for k in es if k not in cs])
    print("type agreement over %d programs (%d did not compile)" % (len(progs), len(failed)))
    print("  expressions both sides typed: %d -- agree %d, checker unknown %d, adapted literals %d, differ %d" %
          (len(both), agree, len(unknown), len(literal), len(differ)))
    print("  adapted literals proven safe: %d of %d" % (len(literal) - len(unproven), len(literal)))
    print("  typed by the emitter only: %d -- its temporaries %d, inner literals of a negation %d, parts of an agreeing expression %d, unexplained %d" %
          (only_e, temps, negs, derived, len(unexplained)))
    lines = []
    for title, rows in (("THE CHECKER COULD NOT TYPE IT, THE EMITTER DID", unknown),
                        ("BOTH TYPED IT, DIFFERENTLY", differ),
                        ("AN ADAPTED LITERAL NOT PROVEN SAFE", unproven),
                        ("TYPED BY THE EMITTER ONLY, UNEXPLAINED", unexplained)):
        groups = collections.defaultdict(list)
        for k, c, e in rows:
            groups[(shape_head(k[2]), general(" | ".join(c)), general(" | ".join(e)))].append((k, c, e))
        lines.append("")
        lines.append("== %s: %d expressions in %d patterns" % (title, len(rows), len(groups)))
        for (head, c, e), items in sorted(groups.items(), key=lambda x: -len(x[1])):
            files = sorted(set(k[0] for k, _, _ in items))
            lines.append("  %4d  %-8s checker %-28s emitter %-24s in %d file(s)" % (len(items), head, c, e, len(files)))
            for k, c1, e1 in items[:2]:
                lines.append("          %s:%d  %s   [%s]" % (k[0], k[1], line_of(k[0], k[1])[:80], k[2][:60]))
    print("\n".join(lines))
    if rec:
        with open(BASELINE, "w") as f:
            f.write("# The checker gaps scripts/type_agreement.py --gate tolerates: expressions the\n")
            f.write("# checker typed `?` and the emitter typed. Each is a place nothing type-checks;\n")
            f.write("# closing one removes its line (--record). A disagreement is never tolerated.\n")
            for k, c, e in sorted(unknown):
                f.write("%s:%d\t%s\t%s\t%s\n" % (k[0], k[1], k[2], "|".join(c), "|".join(e)))
        print("\ntype-agreement: recorded %d checker gaps in %s" % (len(unknown), os.path.relpath(BASELINE, ROOT)))
    if gate:
        if differ or unproven or unexplained:
            print("\ntype-agreement: %d typed differently, %d adapted literal(s) not proven, %d emitter-only expression(s) unexplained" %
                  (len(differ), len(unproven), len(unexplained)))
            sys.exit(1)
        cur = sorted("%s:%d\t%s\t%s\t%s" % (k[0], k[1], k[2], "|".join(c), "|".join(e)) for k, c, e in unknown)
        base = []
        if os.path.exists(BASELINE):
            with open(BASELINE) as f:
                base = [l for l in f.read().splitlines() if l and not l.startswith("#")]
        new = sorted(set(cur) - set(base))
        if new:
            print("\ntype-agreement: %d disagreement(s) not in %s:" % (len(new), os.path.relpath(BASELINE, ROOT)))
            for n in new[:20]:
                print("  " + n)
            sys.exit(1)
        print("\ntype-agreement: no disagreement beyond the baseline (%d recorded)" % len(base))


if __name__ == "__main__":
    main()
