#!/usr/bin/env python3
"""Per-file verdict differential: ./tychoc vs ./tychoc1, over the WHOLE tree.

compiler/run.sh's legs 1..1c and 2 score the corpora a parser phase was written
against. This scores every .ty under tests/ corelib/ tools/ examples/ server/
bench/ -- 1,078 files, including the tests/conc, tests/diag and tests/reject/pkg
subtrees no other leg reaches. Three of the four defects it found in Phase 4
were in those subtrees.

tychoc's verdict is SPLIT the way compiler/reject_class.tsv is, by the site that
emitted the message, because a type error is an ACCEPT for a parser: a file
tychoc refuses for a SEMANTIC reason must PARSE, and one it refuses for a SYNTAX
reason must be REFUSED. An UNMATCHED message is a failure, not a skip -- it means
the classifier cannot name the rule, so the file was never really compared.

Phase 5 added the NAME class and a second tychoc1 mode. Each file is scored
twice against the SAME tychoc verdict:

  --parse    must reject exactly the SYNTAX files            (leg5)
  --resolve  must reject exactly the SYNTAX + NAME files     (leg6)

and every file tychoc ACCEPTS must resolve with `late=0` -- the unused-local and
unused-import diagnostics, which src/tychoc.c drains only after resolve succeeds
and which therefore only mean anything on a file it accepts.

Phase 5b added leg8, and it is the one leg here whose subject is not a VERDICT.
Every diagnostic now carries `file:line`, and a line that is present but WRONG
satisfies "the AST has a line field" while failing Phase 9, which pins message
text byte for byte -- legs 5 and 6 are green either way, because the file is
refused with or without the right number in it. So each NAME file's location is
compared against ./tychoc's for the same input. It found 7 on its first run: the
six parse-time declaration categories were being registered in ARRAY order, so
of two colliding declarations tychoc1 named the wrong one.

Phase 5d added leg8b beside it, one step further in: a line that agrees says
nothing about the WORDS, and a NAME file is refused either way.
"""
import os, re, subprocess, sys

sys.path.insert(0, "scripts")
import classify_rejects as C

ROOTS = ("tests", "corelib", "tools", "examples", "server", "bench")
# leg12's residue, pinned in BOTH directions -- a rise is a regression and a
# fall must be recorded rather than absorbed. 25 -> 14 -> 7 (2026-09-05): the
# TName arm of `_unify` bound nothing for a user generic aggregate, and its TFn
# arm bound nothing for a function-typed parameter, so `$U` in
# `fn(xs: [$T], f: fn($T) -> $U) -> [$U]` was unrecoverable even from a NAMED
# function of fully known type. 7 -> 4 (2026-10-27): `_inst_named` treated a
# BOUND type parameter as a recursive template reference and returned `?`.
# The pulled tip measured 67 against that 7, and 67 -> 4 (2026-11-23):
# `_inst_body` left a DEEPER parameter pattern (`[$T]`) `?`, so a nested generic
# call in a generic body instantiated at `?` -- sort's asc/desc/by_key through
# `_order`/`_gather`. It now binds such a parameter from the call's own argument
# type. The 63 that left are every tool, server, example and corelib test that
# reaches that path (container, container_extra, container_treap,
# generic_nested, pkg/generic_nested, pkg/newtype_qual, io, sort, http, ...).
# The 3 left are template BODIES walked with `$T` genuinely unbound: linalg,
# vector_ergonomics and tests/warn/pkg/vec_width_corelib (2026-11-30). 4 -> 3
# measured 2026-12-01: generic_ctor_bare_arr and tycho-flow ground now, and
# vec_width_corelib joined.
# 3 -> 4 (2026-12-10): tests/const_generic_size.ty joined -- mv's
# vector[$N]int template body walks with $N genuinely unbound (its [$N]
# bodies grounded before this change).
SIXB = 4
EXPECT = 1838          # +1 (2026-12-31): bench/scanner_table/main.ty; +1 (2026-12-24): bench/simd_vec/main.ty; +1 (2026-12-24): corelib/test/thread_ws/main.ty; +1 (2026-12-24): bench/corelib_io/main.ty; +1: corelib/test/net_sim/main.ty (2026-12-24); +8 (2026-12-23..24): conc+sim+two tests (9dabbc77, 4), corelib/hash/crc_tables.ty + bench/corelib_fast/main.ty (26aa5074, 2), corelib/span/span.ty + corelib/test/span/main.ty (7d708142, 2); +2: tests/copy_lint/{clean,loop}/main.ty (copy-lint fixtures, 2026-12-23); +2/-1: tests/{packed_fixed_array,subscript_generic}.ty, -tests/reject/subscript_generic_recv.ty (2026-12-18); +1: corelib/xz/lzma2.ty (2026-12-10); +1: corelib/compress/bzip2.ty (2026-12-10); +1: tests/diag/const_fixed_array_elem.ty (FRICTION 97 re-pin, 2026-12-10); +2: corelib/compress/{ppmd7,ppmd8}.ty (2026-12-10); +6: corelib/{strings/float_conv,strings/float_tables,x509/verify,image/png,image/jpeg,compress/pkzip}.ty (2026-12-10); +1: corelib/compress/deflate.ty (2026-12-10); +1: corelib/hash/crc32_tab.ty (2026-12-10); +4: FRICTION 281 inout disjoint-field positive + 3 overlap rejects (2026-12-10); +1: tests/copy_report/main.ty (--copy-report fixture, 2026-12-09); +1: tests/tir/layout/main.ty (typed IR: struct layout metadata, 2026-12-08); +2: tests/par_string.ty and tests/tir/adapt_loop/main.ty (2026-12-08); +1: tests/tir/par_collections/main.ty (typed IR: `parallel for` over a collection and a channel, 2026-12-08); +1: tests/spawn_nested.ty (nested spawn thunk slots, 2026-12-08); +1: tests/par_nested.ty (nested parallel for worker-name reservation, 2026-12-08); +1: tests/tir/extern_adapters/main.ty (typed IR: adapted extern calls, 2026-12-08); +2: tests/method_channel.ty and tests/abort/null_fn_call.ty (2026-12-08); +3: the three `err=null` rejects (2026-12-07); +2: tests/tir/{fn_values,lambdas}/main.ty (typed IR: function values, lambdas, 2026-12-07); +7: tests/tir/{soa_ops,soa_value,soa_generic,chan_ops,select_ops,spawn_wait,parfor}/main.ty (typed IR: soa, Channel, select, spawn/task, parallel, 2026-12-07); +2: tests/tir/{vector_lanes,bounded_ops}/main.ty (typed IR: vectors and bounded arrays, 2026-12-07); +4: tests/tir/{type_args,variadic,size_template,subscript}/main.ty (typed IR: builtin type args, variadic, [$N]T, subscripts, 2026-12-07); +2: tests/tir/{newtype,generic_enum}/main.ty (typed IR: newtypes, generic enum instances, 2026-12-07); +1: tests/tir/generic_struct/main.ty (typed IR: generic instances, 2026-12-07); +3: tests/tir/{slices,fixed_array,bytes_io}/main.ty (typed IR: slices, [N]T, bytes, 2026-12-07); +1: tools/tycho-bindgen/main.ty (2026-12-07); +5: the five `out=` hidden out-parameter rejects (2026-12-07); +4: the four `err=` adapter rejects (2026-12-07); +2: tests/ffi/trap_neg.ty, trap_grow.ty (the two other reachable `inout bytes` commit traps, 2026-12-07); +1: tests/ffi/trap.ty (extern `inout bytes` outside-buffer trap, 2026-12-07); +6: FRICTION 267 (4 tests/diag fixtures, tests/pkg/struct_defaults/capture.ty and app/app.ty); +3: FRICTION 97 fixtures (2026-12-06); +3: tests/pkg/{arrays_truncate,arrays_truncate_scale,field_string_recycle}/main.ty (274/277 series); +20: tests added 2026-11-26..30 (diag, reject, pkg, warn fixtures), corelib font, tests/field_replace_scale.ty and tests/arena_stats_report.ty (2026-12-01); +1 tests/reject/inout_push_nested_pop.ty (2026-11-20); +1 tests/indexed_place_hoist.ty (2026-11-20); +1 tests/param_rebind_write.ty, +1 tests/reject/param_write_partial_rebind.ty (2026-11-20); +4 tests/reject/inout_*.ty nested-& rejects (2026-11-20); +1 tests/struct_field_realloc.ty (2026-11-20); +9 tests/reject/param_write_*.ty (2026-11-20); +1 tests/diag/comment_nul.ty (2026-11-20); +1 tests/if_expr_die.ty (2026-11-20); +1 tests/abort/inout_empty_in_flat_spine.ty (2026-11-18); +1 tests/bounds_report/main.ty, +1 tests/abort/inout_empty_in_len_loop.ty, +1 tests/split_view.ty (2026-11-17); +1 corelib/test/indexpool/main.ty and +1 tests/reject/pkg/pool_typed_id_wrong_type/main.ty (2026-11-17); +3 tests/packed_array_bytes.ty and the two array-capable bytes-bridge rejects, 2026-11-13; +4 flat-state benchmark (corpus.ty, flat/main.ty, nested/main.ty) and tests/push_bytes.ty, 2026-11-13; +2 bench/opt pushfresh/enumlayout; +2 bench/opt experiments; +1 examples/gfx/gpu/main.ty and +1 corelib/gfxgpu/gfxgpu.ty; +1 examples/gfx/rotor/main.ty; +1 corelib/gfx3d/gfx3d.ty and +1 corelib/test/gfx3d/main.ty, +1 examples/gfx/orbit/main.ty; +1 examples/gfx/3d/main.ty (software 3D over core:gfx); +2 corelib/test/gfx/main.ty + corelib/test/gfx_window/main.ty (core:gfx pure + windowed smoke tests); +1 corelib/gfx/gfx.ty + +1 examples/gfx/pong/main.ty (core:gfx and its second caller); +1 examples/gfx/main.ty (windowed gfx/FFI demo); +1 tests/presize_loop.ty and +1 bench/opt/smallmap/main.ty (O7); +1 tests/cow_maps.ty and +1 bench/trie/path/main.ty (O6, 2026-10-20); +1 tests/dest_pass.ty and +2 O5 bench fixtures (2026-10-20); +1 tests/pkg/slice_view/main.ty and +1 bench/opt/sliceparse/main.ty (2026-10-20); +1 tests/move_loop_local.ty and +1 bench/opt/movebuild/main.ty (2026-10-20); +1 tests/ptr_param_abi.ty (2026-10-20); +1 bench/opt/bigparam/main.ty (2026-10-20); +1 bench/litarr_build.ty (2026-10-19); +1 tests/eprintln.ty and -1 tests/diag/eprintln_wrong_stream.ty (the builtin it refused now exists, 2026-10-19); +1 tools/tycho-dupe/main.ty (2026-10-19); +1 bench/allocator/readers.ty; +1 existing tools/tycho-docs/main.ty reconciled, 2026-10-15; +14 compiler regressions (three positive, three abort, eight reject), 2026-09-26; +10 D06 coercion rejects plus place-store, tuple-adaptation, pow/SoA-iteration, D24 f-string, D22 sized-float, D29/D30 map-key, D37 shift, D26 temp-namespace, D28 enum-C-name, D36 double-underscore and D21 packed-inout regressions, 2026-09-27; +20 audit/corelib fixtures, excluding the staged tycho-db .src input, 2026-09-27; +1 D81 receive escape case, 2026-09-27; +1 map-missing-composite accept, 2026-10-18; +1 store-discipline accept, 2026-10-18; +4 subscript-place root-rule rejects, 2026-10-18; +5: tests/inline_enum_ref.ty, tests/dest_move_last_use.ty, bench/server/server.ty, bench/prongB/dispatch_expert.ty and bench/winagg/winagg_count.ty (2026-10-24); +1 tests/pkg/stdin_bytes/main.ty (2026-10-27); +47 corelib parity tranches: container/sync, encoding/text, xml/cbor, asn1/diff/terminal, lz4, RSA, bufio, bits/ease, linalg, fixed/complex/noise, glob/table, unicode and their twenty-five test trees (2026-11-11); +2 corelib i18n package and test (2026-11-11); +2 corelib tz package and test (2026-11-11); +2 corelib xz package and test (2026-11-11); +2 tests/warn read_file and unused_pattern (2026-11-11); +2 corelib textmatch package and test (2026-11-11); +1 corelib bzip2 test (2026-11-11); +1 corelib container_extra test (2026-11-11); +1 corelib net_dns test (2026-11-11); +1 corelib compress_filters test (2026-11-11); +1 corelib compress_legacy test (2026-11-11); +1 corelib shoco test (2026-11-11); +1 corelib bcj2 package file (2026-11-11); +1 corelib hxa package and +1 corelib hxa test (2026-11-12); +1 corelib bng package file (2026-11-12); +1 corelib textmatch lua matcher (2026-11-12); 0 of 0 is not green; +2: tests/arrrep_ufcs_elision.ty, tests/reject/arrrep_count_cap.ty (2026-12-10)
                       # 1501 -> 1502: tools/tycho-dupe/main.ty (2026-10-19)
                       # 1406 -> 1407: tests/reject/value_if_nested.ty (2026-09-24); -> 1410: three handle use-after-close fixtures; -> 1411: handle_close_param; -> 1413: tests/inline_arr_reassign_loop.ty and tools/tycho-grade/main.ty; -> 1414: tests/reject/slice_struct.ty; -> 1418: tests/reject/{fixarr,vector}_{pop,reserve}.ty; -> 1425: tests/or_else{,_frees}.ty and the five tests/reject/orelse_*.ty; -> 1429: tests/neg_literal_adapt.ty and tests/reject/sized_lit_binop_fit.ty, where the two compilers disagreed with no fixture; -> 1431: tests/reject/value_if_one_line.ty and fstr_hole_escaped_quote.ty
                       # 1405 -> 1406: tools/tycho-du/main.ty, the handle
                       # probe's program brought in tree (2026-09-22)
                       # 1401 -> 1403: the two unbound-opener reject fixtures
                       # (2026-09-21) -- an opener's result must be bound.
                       # 1362 -> 1365: L4 -- tests/lane_names.ty and the two
                       # reject/lane_* fixtures.
                       # 1361 -> 1362: tests/warn/vector_over_wide.ty, the
                       # over-wide-vector lint's fire leg (2026-09-06)
                       # 1348 -> 1352: tests/multi_assign.ty and the three
                       # multi-assign reject fixtures (L2, 2026-09-05)
                       # 1340 -> 1348: tests/align_struct.ty and the seven
                       # `align(N)`/`packed` reject fixtures (L1, 2026-09-05)
                       # 1308 -> 1311: the three V2 `packed` fixtures (2026-09-04)
                       # 1311 -> 1319: the eight V2b bytes-bridge fixtures
                       # 1330 -> 1331: tests/reject/fstring_hole_name.ty
                       # 1336 -> 1338: the two struct/enum `$Name` typaram fixtures

# NAME fixtures whose diagnostic carries no file:line in EITHER compiler, because
# merge_pkg (src/tychoc.c:2353@declaration, src/tychoc.c:1175@declares) names the offending FILE and exits. Both
# are scored as agreeing that there is no location; anything else unlocated is a
# skip and reddens the lane.
NO_LINE = {
    "tests/reject/pkg/pkg_header_missing/main.ty",
    "tests/reject/pkg/pkg_header_mismatch/main.ty",
}
SITES = C.load_sites()
# The fixtures `--typecheck` does not refuse -- compiler/run.sh carries the
# reject-table rows, and this whole-tree list also covers tests/diag files the
# reject table never reaches. Phase 6b turned `--typecheck` into the whole
# semantic check, so SEMANTIC is scored as a refusal here too.
#
# An entry that no longer misses is not merely untidy: line 166 below skips a
# KNOWN file when scoring leg11, so a stale name silently drops that file's
# `file:line` agreement with ./tychoc out of the score. Re-measured
# 2026-09-03 with `./tychoc1 <f> --typecheck` over every entry -- 17 of the 25
# were rejecting and were deleted. leg10b below is what stops that recurring:
# the set is compared against the entries that ACTUALLY missed this run, the way
# compiler/run.sh compares its own, so a fixed fixture reddens the lane.
KNOWN_TYPE_MISS = {
    # Emit-phase rules: types/ does not model the C ABI, so --typecheck accepts
    # these and only the full compile refuses them (FRICTION 97).
    "tests/diag/callback_closure.ty",
    "tests/diag/callback_variadic.ty",
}
# Was EMPTY 2026-09-05..2026-12-06, and it is a set(...) rather than {} so an
# empty one stays a set.
# GENERIC_RECUR_GROW left this list on 2026-09-05: `_inst_body`'s depth guard
# bailed silently, so a recursion at a growing type was never reported.
# THE PENDING-TYPE RULES left this list when src/tychoc.c's B-3 grounding
# walk (src/tychoc.c:123@use, src/tychoc.c:2895@inferred, src/tychoc.c:986@grounding) was ported to compiler/types/tcheck.ty as a
# `pend` LIST with a line, a done flag and a per-block mark -- the `pendarr`
# SET R21f-11 built could carry none of the three.
# THE CONCURRENCY RULES left this list under R21c, which ported the five
# spawn legs (src/tychoc.c:6898-6908) and wait's argument (src/tychoc.c:1151@wait) into
# compiler/types/tcheck.ty in the bootstrap's own order.
LIT = lambda f: len(re.sub(r"%[-0-9.*]*(?:ll)?[a-zA-Z]", "", f))

# leg6b -- compiler/run.sh sets no TYCHO_CORELIB, so every other leg here runs
# tychoc1 with the argv0-relative `./corelib` fallback. `corelib/run.sh:5`
# exports an ABSOLUTE root, and that is the one configuration in which the
# under_corelib divergence R7d fixed could fire: tychoc1 compared the package
# dir to the root LEXICALLY, so an absolute root against a relative entry path
# said "not under corelib", the unused-local exemption was lost, and the whole
# compiler lane was blind to it for four commits. So resolution is scored a
# SECOND time under an absolute root and the two must agree, verdict and late
# count alike.
#
# R7f: "anything else keyed on the corelib root is covered by the same
# differential" was an ASSUMPTION, and the wrong one -- resolve is not the only
# pass that can read the root. leg6c and leg10c score --parse and --typecheck
# under the same absolute root, on the VERDICT and on the first diagnostic line,
# so a root-keyed rule firing at either of those passes reddens too.
# Measured while adding them: `--parse` today CANNOT diverge -- driver.ty@parse_only
# takes no argv0, builds no Loader and reads no root, it lexes and parses one file.
# leg6c is therefore insurance against that changing, at one extra run per file.
# `--typecheck` is the opposite: driver.ty@typecheck_only calls load_into + resolve
# before types.check, so it reads the root on every file, and leg10c is a real leg.
ABS_ENV = dict(os.environ, TYCHO_CORELIB=os.path.abspath("corelib"))
late_of = lambda r: next((w for w in r.stdout.split() if w.startswith("late=")), "late=?")
# First diagnostic line, so a root-keyed rule that changed the MESSAGE without
# changing the verdict still reddens leg6c/leg10c.
err1 = lambda r: next((l.strip() for l in r.stderr.split("\n") if ": error: " in l), "")


def msg1(r):
    """tychoc1's first diagnostic MESSAGE, stripped of location and driver prefix
    exactly as tychoc_verdict strips tychoc's -- so the two are comparable. The
    `tychoc: <msg>` form with no `error:` is merge_pkg's, and it is a message
    like any other; matching only the located form scored those two as an empty
    string and made a byte-identical pair look like a divergence."""
    for ln in r.stderr.split("\n"):
        m = re.match(r"^(?:tychoc: )?(?:(?:\S+?(?::\d+)?): )?error: (.*)$", ln)
        if m:
            return m.group(1).strip()
        if ln.startswith("tychoc: ") and ": error:" not in ln:
            return ln[8:].strip()
    return ""


def tychoc_verdict(path):
    r = subprocess.run(["./tychoc", path, "--emit-c", "-o", "/tmp/_vd_out"],
                       capture_output=True, text=True)
    if r.returncode == 0:
        return "ACCEPT", "", ""
    msg = loc = ""
    for ln in r.stderr.split("\n"):
        m = re.match(r"^(?:tychoc: )?(?:(\S+?(?::\d+)?): )?error: (.*)$", ln)
        if m:
            loc = m.group(1) or ""
            msg = m.group(2).strip()
            break
        if ln.startswith("tychoc: ") and ": error:" not in ln:
            msg = ln[8:].strip()
            break
    hits = [s for s in SITES if s[2].match(msg) and LIT(s[1]) >= 8]
    if not hits:
        return (C.fallback(msg) or "UNMATCHED"), msg, loc
    best = max(hits, key=lambda h: LIT(h[1]))
    return C.classify_site(best[0], best[1]), msg, loc


def main():
    files = sorted(os.path.join(d, n)
                   for root in ROOTS for d, _, ns in os.walk(root)
                   for n in ns if n.endswith(".ty"))
    n = {"ACCEPT": 0, "SEMANTIC": 0, "NAME": 0, "TYPE": 0, "SYNTAX": 0, "UNMATCHED": 0}
    bad = rbad = lbad = tbad = abad = pabad = tabad = 0
    known_hit = set()
    lok = lbad2 = lskip = 0
    mok = mbad = 0
    nolinehit = set()
    tok = tbad2 = tskip = 0
    sixb = 0
    ntype_scored = 0
    for f in files:
        cls, msg, loc = tychoc_verdict(f)
        n[cls] += 1
        p = subprocess.run(["./tychoc1", f, "--parse"], capture_output=True, text=True)
        parsed = p.returncode == 0
        pa = subprocess.run(["./tychoc1", f, "--parse"], capture_output=True,
                            text=True, env=ABS_ENV)
        if (pa.returncode == 0) != parsed or err1(pa) != err1(p):
            pabad += 1
            print("  ABS-ROOT-PARSE-DISAGREE %s relative=(rc=%d %s) absolute=(rc=%d %s)"
                  % (f, p.returncode, err1(p)[:60], pa.returncode, err1(pa)[:60]))
        if cls == "UNMATCHED":
            print("  UNMATCHED %s :: %s" % (f, msg[:100]))
            bad += 1
            continue
        if parsed != (cls != "SYNTAX"):
            bad += 1
            print("  DISAGREE %s tychoc=%s tychoc1=%s :: %s"
                  % (f, cls, "accept" if parsed else "reject",
                     (msg or p.stderr.split("\n")[0]).strip()[:90]))
        q = subprocess.run(["./tychoc1", f, "--resolve"], capture_output=True, text=True)
        resolved = q.returncode == 0
        if resolved != (cls not in ("SYNTAX", "NAME")):
            rbad += 1
            print("  RESOLVE-DISAGREE %s tychoc=%s tychoc1=%s :: %s"
                  % (f, cls, "accept" if resolved else "reject",
                     (msg or q.stderr.split("\n")[0]).strip()[:90]))
        qa = subprocess.run(["./tychoc1", f, "--resolve"], capture_output=True,
                            text=True, env=ABS_ENV)
        if (qa.returncode == 0) != resolved or late_of(qa) != late_of(q):
            abad += 1
            print("  ABS-ROOT-DISAGREE %s relative=(rc=%d %s) absolute=(rc=%d %s) :: %s"
                  % (f, q.returncode, late_of(q), qa.returncode, late_of(qa),
                     qa.stderr.split("\n")[0].strip()[:90]))
        if cls == "NAME":
            m = re.search(r"^(\S+?(?::\d+)?): error: ", q.stderr, re.M)
            mine = m.group(1) if m else ""
            if not loc and not mine and f in NO_LINE:
                # merge_pkg's two package-header diagnostics report on a FILE, not
                # on a line, in BOTH compilers -- there is no location to compare,
                # and agreeing that there is none is the whole verdict here. Named
                # rather than blanket, so a NEW unlocated NAME file still reddens;
                # NO_LINE_UNUSED below reddens when one of these gains a line.
                lok += 1
                nolinehit.add(f)
            elif not loc or not mine:
                lskip += 1
                print("  LINE-UNLOCATED %s tychoc=%r tychoc1=%r" % (f, loc, mine))
            elif mine != loc:
                lbad2 += 1
                print("  LINE-DISAGREE %s tychoc=%s tychoc1=%s" % (f, loc, mine))
            else:
                lok += 1
            # Phase 5d: the LINE agreeing says nothing about the words. Both
            # compilers refuse a NAME file with or without the right sentence in
            # it, so legs 5, 6 and 8 stay green while the text drifts -- which is
            # how `(<kind> in <file>)` sat on seven resolve.ty sites unseen.
            his = msg1(q)
            if his == msg:
                mok += 1
            else:
                mbad += 1
                print("  MSG-DISAGREE %s\n    tychoc : %s\n    tychoc1: %s" % (f, msg, his))
        t = subprocess.run(["./tychoc1", f, "--typecheck"], capture_output=True, text=True)
        typed = t.returncode == 0
        ta = subprocess.run(["./tychoc1", f, "--typecheck"], capture_output=True,
                            text=True, env=ABS_ENV)
        if (ta.returncode == 0) != typed or err1(ta) != err1(t):
            tabad += 1
            print("  ABS-ROOT-TYPECHECK-DISAGREE %s relative=(rc=%d %s) absolute=(rc=%d %s)"
                  % (f, t.returncode, err1(t)[:60], ta.returncode, err1(ta)[:60]))
        if typed != (cls == "ACCEPT"):
            if f in KNOWN_TYPE_MISS:
                known_hit.add(f)          # the entry is still earning its exemption
            else:
                tbad += 1
                print("  TYPE-DISAGREE %s tychoc=%s tychoc1=%s :: %s"
                      % (f, cls, "accept" if typed else "reject",
                         (msg or t.stderr.split("\n")[0]).strip()[:90]))
        if cls == "ACCEPT" and typed and " sixb=1" in t.stdout:
            sixb += 1
        if cls == "TYPE" and f not in KNOWN_TYPE_MISS:
            ntype_scored += 1
            m = re.search(r"^(\S+?(?::\d+)?): error: ", t.stderr, re.M)
            mine = m.group(1) if m else ""
            if not loc or not mine:
                tskip += 1
                print("  TYPE-LINE-UNLOCATED %s tychoc=%r tychoc1=%r" % (f, loc, mine))
            elif mine != loc:
                tbad2 += 1
                print("  TYPE-LINE-DISAGREE %s tychoc=%s tychoc1=%s" % (f, loc, mine))
            else:
                tok += 1
        if cls == "ACCEPT" and resolved:
            late = [w for w in q.stdout.split() if w.startswith("late=")]
            if late and late[0] != "late=0":
                lbad += 1
                print("  LATE %s %s :: %s" % (f, late[0], q.stderr.split("\n")[0][:90]))
    print("leg5  whole-tree verdicts: files=%d tychoc(accept=%d semantic=%d name=%d type=%d syntax=%d) disagreements=%d"
          % (len(files), n["ACCEPT"], n["SEMANTIC"], n["NAME"], n["TYPE"], n["SYNTAX"], bad))
    print("leg6  whole-tree resolution: disagreements=%d unused-local/import on an accepted file=%d"
          % (rbad, lbad))
    print("leg6b whole-tree resolution under an ABSOLUTE TYCHO_CORELIB (%s): disagreements=%d"
          % (ABS_ENV["TYCHO_CORELIB"], abad))
    print("leg6c whole-tree PARSE under the same absolute root: disagreements=%d" % pabad)
    print("leg8  NAME diagnostic file:line vs ./tychoc: scored=%d agree=%d disagree=%d unlocated=%d"
          % (lok + lbad2 + lskip, lok, lbad2, lskip))
    print("leg8b NAME diagnostic MESSAGE vs ./tychoc: scored=%d agree=%d disagree=%d"
          % (mok + mbad, mok, mbad))
    print("leg10 whole-tree typecheck: disagreements=%d (%d files known-missed)"
          % (tbad, len(KNOWN_TYPE_MISS)))
    print("leg10c whole-tree TYPECHECK under the same absolute root: disagreements=%d" % tabad)
    print("leg11 TYPE diagnostic file:line vs ./tychoc: scored=%d agree=%d disagree=%d unlocated=%d"
          % (tok + tbad2 + tskip, tok, tbad2, tskip))
    print("leg12 accepted programs with a generic/newtype/handle/bounded construct this pass "
          "could NOT ground: %d of %d -- Phase 6a counted every program that DECLARED one "
          "(202), which no amount of work could drive down; the flag now marks an "
          "instantiation, a generic return or a bounded capacity actually left `?`"
          % (sixb, n["ACCEPT"]))
    stale = sorted(KNOWN_TYPE_MISS - known_hit)
    print("leg10b KNOWN_TYPE_MISS entries still missing: %d of %d"
          % (len(known_hit), len(KNOWN_TYPE_MISS)))
    for f in stale:
        print("  STALE-EXEMPTION %s :: --typecheck no longer misses it (or the file is gone)" % f)
    if stale:
        print("parse-check: %d KNOWN_TYPE_MISS entries are stale -- delete them" % len(stale))
        return 1
    if tok + tbad2 + tskip != ntype_scored:
        print("parse-check: leg11 scored %d of %d TYPE files"
              % (tok + tbad2 + tskip, ntype_scored))
        return 1
    if nolinehit != NO_LINE:
        print("parse-check: NO_LINE entries that are now located -- delete them: %s"
              % " ".join(sorted(NO_LINE - nolinehit)))
        return 1
    if lok + lbad2 + lskip != n["NAME"]:
        print("parse-check: leg8 scored %d of %d NAME files" % (lok + lbad2 + lskip, n["NAME"]))
        return 1
    if mok + mbad != n["NAME"]:
        print("parse-check: leg8b scored %d of %d NAME files" % (mok + mbad, n["NAME"]))
        return 1
    if len(files) != EXPECT:
        print("parse-check: the tree is %d .ty files, expected %d" % (len(files), EXPECT))
        return 1
    if sixb != SIXB:
        print("parse-check: leg12 is %d, pinned at %d -- %s"
              % (sixb, SIXB,
                 "a grounding regression" if sixb > SIXB
                 else "grounding IMPROVED; lower SIXB and say which files left the list"))
        return 1
    return 1 if (bad or rbad or lbad or lbad2 or lskip or mbad or tbad or tbad2
                  or tskip or abad or pabad or tabad) else 0


if __name__ == "__main__":
    sys.exit(main())
