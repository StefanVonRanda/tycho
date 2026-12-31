#!/bin/sh
# The Phase 3 parse sweep, as a runnable lane. `make parse-check`.
#
# Four legs. The first three are counts; the fourth is the one that carries the
# wrong-tree class, and it is the reason this lane is not two `wc -l`s:
#
#   [1]  every tests/*.ty that ./tychoc accepts must parse
#   [0]  the classifier table's own citations: every src/tychoc.c line it names
#        must still hold the diagnostic it was classified by.
#   [1b] every corelib/**.ty must parse
#   [2]  tests/reject/, SPLIT by the committed classifier table:
#        a SYNTAX rejection must be rejected, a SEMANTIC one must be ACCEPTED.
#        "everything in tests/reject/ was rejected" is the failure this leg
#        exists to catch -- most of them are type errors a parser cannot see.
#   [1c] every tools/ examples/ server/ bench/ .ty must parse
#   [3]  the AST node-kind census, compared to a recorded golden. An accept/
#        reject verdict is blind to a parse that SUCCEEDS with the wrong tree:
#        dropping the ast.Named wrapper from a `name: value` call argument left
#        legs 1 and 2 fully green on every file in the corpus and only
#        moved the census.
#   [4]  the declaration rules that NO fixture in tests/reject/ covers, each
#        written here as a whole program. Every refusal is paired with an
#        accepting twin one token away -- a leg that only ever refuses is
#        satisfied by a parser that refuses everything.
#   [5]  every .ty in the tree, scored against ./tychoc's own
#        verdict -- the only leg that reaches tests/conc, tests/diag and
#        tests/reject/pkg, where three of Phase 4's four defects were.
#   [6]  the same files scored a SECOND time, against `--resolve`: the
#        SYNTAX and NAME files must be refused, everything else accepted, and a
#        file ./tychoc accepts must resolve with no unused local and no unused
#        import. Phase 5 split NAME out of SEMANTIC; Phase 5c added the three
#        rules it had left behind -- the NAME count is printed by
#        compiler/verdict_diff.py.
#   [2b] the reject corpus again, under `--resolve` rather than `--parse`.
#   [7]  the RESOLUTION census, the leg the two verdicts cannot carry: a name
#        that resolves to the WRONG declaration is accepted either way. Every
#        use is printed as the package-mangled name it resolved to, so
#        preferring a top-level const over a local -- which leaves legs 1..6
#        fully green -- moves a counted line.
#   [4b] the two package-member message FORMATS, which no verdict leg can see:
#        `pkg.Name` (no call) and `pkg.name(...)` are separate formats in
#        src/tychoc.c and tychoc1 answered both with the second one.
#   [8]  every NAME file's `file:line` compared against ./tychoc's for the same
#        input. Phase 5b put a line on every AST node, and a line that is
#        PRESENT BUT WRONG passes every leg above: the file is refused either
#        way. Printed by compiler/verdict_diff.py alongside legs 5 and 6.
#   [2c] the reject corpus a THIRD time, under `--typecheck`: the SYNTAX, NAME
#        and TYPE files must be refused and the SEMANTIC ones accepted. Phase 6a
#        split TYPE out of SEMANTIC by the same rule -- the die_at SITE.
#   [9]  the TYPE census: the type this pass INFERRED at every declaration,
#        parameter, return, loop variable, call, field, index and operator.
#        Making `str(x)` answer `?` instead of `string` left every verdict leg
#        on every file in the corpus green and moved 9,742 counted sites here.
#   [10] the whole tree under `--typecheck`, and [11] every TYPE file's
#        `file:line` against ./tychoc's -- leg8's argument, for the new class.
#   [12] how many accepted programs use a generic/newtype/handle/bounded, all of
#        which this pass answers `?`: the size of what Phase 6a defers.
#
# The split in compiler/reject_class.tsv is COMMITTED, not recomputed: it is
# grounded in the archived C compiler's diagnostic sites, frozen in
# compiler/reject_sites.json (see scripts/classify_rejects.py), costs a full
# ./tychoc run over every tests/reject/*.ty to rebuild, and is
# the half of
# this evidence that is expensive and auditable rather than cheap and derived.
#
# RECORD=1 re-records the census golden. It cannot bless a lost count: legs 1,
# 1b and 2 compare against literals below.
cd "$(dirname "$0")/.." || exit 1

TYCHOC1="${TYCHOC1:-./tychoc1}"
TSV=compiler/reject_class.tsv
GOLDEN=compiler/census.expected.out
RGOLDEN=compiler/rcensus.expected.out
TGOLDEN=compiler/tcensus.expected.out
EGOLDEN=compiler/effects.expected.out
LGOLDEN=compiler/effects-lint.expected.out
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
rc=0

[ -x "$TYCHOC1" ] || { echo "parse-check: no $TYCHOC1 -- run make tychoc1"; exit 1; }
[ -f "$TSV" ] || { echo "parse-check: no $TSV"; exit 1; }

# Corpus sizes, asserted first: a leg that scores 0 of 0 is green by accident,
# and a new tests/reject/ fixture must force a reclassification rather than
# being silently absent from the split.
# `tr -d ' '` on every one: BSD wc pads its count with leading spaces, so on a
# macOS host these string compares read "     287" != "287" and set rc=1 while
# printing "tests/*.ty is      287, expected 287" -- a failure whose own message
# says the two numbers agree. parse-check was red here before any change in this
# tree, and the three census legs below hid it.
n_acc=$(ls tests/*.ty | wc -l | tr -d ' ')
n_lib=$(find corelib -name '*.ty' | wc -l | tr -d ' ')
n_rej=$(ls tests/reject/*.ty | wc -l | tr -d ' ')
n_tsv=$(wc -l < "$TSV" | tr -d ' ')
n_new=$(find tools examples server bench -name '*.ty' | wc -l | tr -d ' ')
[ "$n_acc" = 355 ] || { echo "parse-check: tests/*.ty is $n_acc, expected 355"; rc=1; }   # +2: tests/packed_fixed_array.ty, tests/subscript_generic.ty (2026-12-18); +1: tests/inout_disjoint_fields.ty (FRICTION 281, 2026-12-10); +1: tests/par_string.ty (parallel for over a string, 2026-12-08); +1: tests/spawn_nested.ty (nested spawn thunk slots, 2026-12-08); +1: tests/par_nested.ty (nested parallel for, 2026-12-08); +1: tests/method_channel.ty (channel/task builtins called method-style, 2026-12-08); +2: tests/str_u_escape.ty, tests/struct_defaults.ty (2026-11-27); +2: tests/field_replace_scale.ty, tests/arena_stats_report.ty (FRICTION 274/275, 2026-12-01); +1: tests/indexed_place_hoist.ty (2026-11-20); +1: tests/param_rebind_write.ty (2026-11-20); +1: tests/struct_field_realloc.ty (struct table moved under a field push, 2026-11-20); +1: tests/if_expr_die.ty (2026-11-20); +1: tests/split_view.ty (2026-11-17); +1: tests/packed_array_bytes.ty ([packed T] over the bytes bridge, V2b), 2026-11-13. +1: tests/push_bytes.ty (bulk push [int] <- bytes), 2026-11-13. +1: tests/presize_loop.ty (O7). +1: tests/cow_maps.ty (O6, 2026-10-20). +1: tests/dest_pass.ty (O5, 2026-10-20). +1: tests/move_loop_local.ty, tests/ptr_param_abi.ty (2026-10-20). +1: tests/eprintln.ty (2026-10-19). +1 each: tests/packed_struct.ty (V2), tests/vector_type.ty (V3), tests/fixarr_iter.ty (V3a), tests/generic_recur_same.ty, tests/align_struct.ty (L1), tests/multi_assign.ty (L2), tests/swizzle.ty (L3), tests/vector_map_key.ty (composite map keys), tests/lane_names.ty (L4), tests/bounded_local_cap.ty (G9), tests/float_floor.ty (FRICTION 94, 0b385a24 -- the commit that turned this leg RED for a day because nothing runs parse-check; FRICTION 106), tests/inline_arr_reassign_loop.ty (tychoc emitted .data on an inline array reassigned in a loop, found by tools/tycho-grade, 2026-09-24), tests/or_else.ty and tests/or_else_frees.ty (2026-09-25), tests/or_else_escape.ty (tychoc1 returned an or_else payload from a freed arena, 2026-09-25), tests/to_bytes_escape.ty (tychoc1 read to_bytes(local) as fresh, 2026-09-25), tests/neg_literal_adapt.ty (the two compilers disagreed on a negative literal at an adapting type), tests/emit_many_inferred_arrays.ty (emitter placeholder-prefix collision, 2026-09-26), tests/generic_ctor_realloc.ty (generic type-table realloc, 2026-09-26), tests/const_sized_arrays.ty (const fixed-array/vector sizes, 2026-09-26); +1 place-store sequencing, tuple adaptation, pow/SoA iteration, D24 f-string, D22 sized-float, D29/D30 map-key, D26 temp-namespace, D28 enum-C-name, D36 double-underscore and D21 packed-inout regressions; +4 accumulator/loop/map/receive lifetime probes and +1 D81 receive escape case (2026-09-27); +1 tests/map_missing_composite.ty (missing composite map read segfault, FRICTION 204, 2026-10-18); +1 tests/store_discipline.ty (store-owner discipline matrix, 2026-10-18); +2: tests/inline_enum_ref.ty (inline-enum gate) and tests/dest_move_last_use.ty (destination move, 2026-10-24); +1: tests/offset_of.ty (offset_of$, 2026-12-07); +1: tests/arrrep_ufcs_elision.ty (ArrRep UFCS elision, 2026-12-10)
[ "$n_lib" = 227 ] || { echo "parse-check: corelib/**.ty is $n_lib, expected 227"; rc=1; }   # +1: corelib/test/thread_ws/main.ty (2026-12-24); +1: corelib/test/net_sim/main.ty (2026-12-24); +13 (2026-12-23..24): corelib simd/test (5bc6c28b, 2), prop/test (8da9b74e, 2), verify/test (6dc54723, 2), conc+sim+their tests (9dabbc77, 4), hash/crc_tables (26aa5074, 1), span/test (7d708142, 2); +1: corelib/xz/lzma2.ty (2026-12-10); +1: corelib/compress/bzip2.ty (2026-12-10); +2: corelib/compress/{ppmd7,ppmd8}.ty (2026-12-10); +6: corelib/{strings/float_conv,strings/float_tables,x509/verify,image/png,image/jpeg,compress/pkzip}.ty (2026-12-10); +1: corelib/compress/deflate.ty (2026-12-10); +1: corelib/hash/crc32_tab.ty (2026-12-10); +2: corelib font package and test (2026-11-26); +1: corelib indexpool test (2026-11-17); +76: the interface test is the latest (2026-11-11); +2: corelib i18n package and test; +2: corelib tz package and test; +2: corelib xz package and test; +2: corelib textmatch package and test; +1: corelib bzip2 test; +1: corelib container_extra test; +1: corelib net_dns test; +1: corelib compress_filters test (2026-11-11); +1: corelib compress_legacy test (2026-11-11); +1: corelib shoco test (2026-11-11); +1: corelib shoco package file (2026-11-11); +1: corelib bcj2 package file (2026-11-11); +1: corelib hxa package and +1: corelib hxa test (2026-11-12); +1: corelib bng package file (2026-11-12); +1: corelib textmatch lua matcher (2026-11-12)
[ "$n_new" = 212 ] || { echo "parse-check: tools+examples+server+bench .ty is $n_new, expected 212"; rc=1; }   # +1 (2026-12-31): bench/scanner_table/main.ty; +1 (2026-12-24): bench/simd_vec/main.ty; +1 (2026-12-24): bench/corelib_io/main.ty (fast CSV/JSON/scanner workloads); +1 (2026-12-24): bench/corelib_fast/main.ty (26aa5074); +1: tools/tycho-bindgen/main.ty (2026-12-07). +3: bench/flat-state corpus.ty, flat/main.ty, nested/main.ty (2026-11-13). +1: examples/gfx/pong/main.ty, the second caller (corelib/gfx/gfx.ty moved to corelib). +1: examples/gfx/3d/main.ty, the software-3D demo. +1: examples/gfx/orbit/main.ty, the core:gfx3d second caller. +1: examples/gfx/rotor/main.ty, the core:gfx3d third caller. +1: examples/gfx/gpu/main.ty, the SDL_GPU probe. +2: bench/opt/entityids/main.ty and bench/opt/layouts/main.ty, the entity/layout experiments. +1: bench/opt/pushfresh/main.ty, the fresh-push benchmark. +1: bench/opt/enumlayout/main.ty, the fixed-enum layout benchmark. +1: examples/gfx/main.ty, the windowed gfx/FFI demo. +1: bench/opt/smallmap/main.ty, the O7 fixture. +1: bench/trie/path/main.ty, the O6 fixture. +2: bench/opt/treeupdate/main.ty and bench/opt/editorupdate/main.ty, the O5 fixtures. +1: bench/opt/sliceparse/main.ty, the O4 fixture. +1: bench/opt/movebuild/main.ty, the O3 optimization fixture (2026-10-20). +1: bench/opt/bigparam/main.ty, the O2 optimization fixture (2026-10-20). +1: bench/litarr_build.ty, the O1 optimization fixture (2026-10-19). +1: tools/tycho-dupe/main.ty, the duplicate-finder probe (2026-10-19). +1: tools/tycho-grade/main.ty, the worked vector/swizzle user FRICTION 128 layout 4 asked for (2026-09-24). +1: tools/tycho-du/main.ty, the handle probe's program brought in tree (2026-09-22). +3: bench/server/server.ty, bench/prongB/dispatch_expert.ty and bench/winagg/winagg_count.ty (2026-10-24). -1 before that: tools/tycho-rsa/ removed in 0888bf28, which left this literal at 179 and the lane red
[ "$n_rej" = "$n_tsv" ] || { echo "parse-check: $n_rej reject fixtures but $n_tsv classified rows -- rerun scripts/classify_rejects.py"; rc=1; }

# The same literals, read back out of this file and compared to the tree by
# scripts/check_corpus_counts.py -- sub-second, so a commit that adds or deletes
# a .ty can run it alone. It is here as well so the lane and its predictor cannot
# drift apart: if it ever passes where the block above fails, one of them is
# reading the wrong corpus. `make corpus-check`.
python3 scripts/check_corpus_counts.py || rc=1
python3 scripts/check_corpus_counts.py --selfcheck >/dev/null || { echo "parse-check: corpus-counts selfcheck failed -- run it directly"; rc=1; }

# [0] -- the classifier table's own evidence. Column 3 is an archived C line,
# frozen in compiler/reject_sites.json, and nothing gated it, so it rotted
# silently: 310 of 337 rows cited a line that had moved (2026-09-03) while every
# class was still right. Cheap -- it reads the frozen index, it does not run
# ./tychoc.
# Column 2, the CLASS, is checked alongside it since 2026-09-04: the SYNTAX
# boundary was a typed line and its drift reclassified three fixtures in silence.
# The selfcheck is the proof both legs can still fail; it runs no ./tychoc either.
python3 scripts/check_reject_sites.py || rc=1
python3 scripts/check_reject_sites.py --selfcheck || rc=1

# [1] and [1b] -- the accept corpora
leg_accept() {
    ok=0; bad=0
    for f in $2; do
        if "$TYCHOC1" "$f" --parse >/dev/null 2>"$T/e"; then ok=$((ok+1))
        else bad=$((bad+1)); echo "  PARSE-FAIL $f :: $(head -1 "$T/e")"; fi
    done
    echo "$1: files=$((ok+bad)) parse-ok=$ok fail=$bad"
    [ "$ok" = "$3" ] && [ "$bad" = 0 ] || { echo "parse-check: $1 expected $3 ok, 0 fail"; rc=1; }
}
# leg1 289 -> 290: tests/inline_arr_reassign_loop.ty; -> 292: tests/or_else{,_frees}.ty (2026-09-25); -> 293: tests/or_else_escape.ty; -> 294: tests/to_bytes_escape.ty; -> 295: tests/neg_literal_adapt.ty; -> 296: tests/emit_many_inferred_arrays.ty (emitter placeholder-prefix collision, 2026-09-26); -> 297: tests/generic_ctor_realloc.ty (generic type-table realloc, 2026-09-26); -> 298: tests/const_sized_arrays.ty (const fixed-array/vector sizes, 2026-09-26); -> 317: tests/eprintln.ty (2026-10-19); -> 318: tests/ptr_param_abi.ty (2026-10-20); -> 319: tests/move_loop_local.ty (2026-10-20); -> 320: tests/dest_pass.ty (O5, 2026-10-20); leg1c 179 -> 180: tools/tycho-grade/main.ty (2026-09-24); -> 181: existing tools/tycho-docs/main.ty reconciled (2026-10-15); -> 182: bench/allocator/readers.ty, actual HTTP/DB lifetime fixture (2026-10-15); -> 183: tools/tycho-dupe/main.ty (2026-10-19); -> 184: bench/litarr_build.ty (2026-10-19); -> 185: bench/opt/bigparam/main.ty (2026-10-20); -> 186: bench/opt/movebuild/main.ty (2026-10-20); -> 187: bench/opt/sliceparse/main.ty (2026-10-20); -> 189: bench/opt/treeupdate/main.ty and bench/opt/editorupdate/main.ty (O5, 2026-10-20); -> 210: bench/corelib_io/main.ty (2026-12-24)
# -> 355: tests/packed_fixed_array.ty, tests/subscript_generic.ty (2026-12-18)
leg_accept "leg1  tests/*.ty" "$(ls tests/*.ty)" 355
# -> 350: tests/spawn_nested.ty (nested spawn thunk slots, 2026-12-08)
# -> 349: tests/par_nested.ty (nested parallel for, 2026-12-08)
# -> 348: tests/method_channel.ty (method-style channel/task builtins, 2026-12-08)
# -> 348: tools/tycho-bindgen/main.ty (2026-12-07)
# -> 347: tests/offset_of.ty (offset_of$, 2026-12-07)
# -> 225 (2026-12-24): corelib simd/prop/verify/conc/sim/span packages and tests, hash/crc_tables
# -> 226 (2026-12-24): + corelib/test/net_sim/main.ty
leg_accept "leg1b corelib/**.ty" "$(find corelib -name '*.ty' | sort)" 227
# -> 209 (2026-12-24): bench/corelib_fast/main.ty
# -> 211 (2026-12-24): bench/corelib_io/main.ty, bench/simd_vec/main.ty
# -> 212 (2026-12-31): bench/scanner_table/main.ty
leg_accept "leg1c tools+examples+server+bench" "$(find tools examples server bench -name '*.ty' | sort)" 212

# [2] -- the reject corpus, split. There is no exemption list: Phase 2b closed
# the three literal-range misses this leg used to name, so every SYNTAX fixture
# must be rejected and `missed` must be 0. The split moved 47/290 -> 57/280 when
# eight rules were re-read off their sites (2026-08): each had been misjudged as
# needing a symbol table when it is decided by the signature, the five-name
# predicate set, or a parse-time const fold. scripts/classify_rejects.py carries the reasoning; rerun it to rebuild.
sr=0; sa=0; ma=0; mr=0
nsyn=0; nname=0; nsem=0; ntype=0
rr=0; rm_=0; ra=0; rw=0
tr=0; tm=0; ta=0; tw=0
# Phase 6b made `--typecheck` the WHOLE semantic check: SEMANTIC is no longer an
# accept bucket, so every reject fixture must be refused except the one named
# here. It is compared as a SET, so a new miss reddens the lane and so does a
# fixed one.
#   generic_recur_grow  needs the template BODY instantiated, not just its
#                       signature
# infer_use_before_ground and void_grounds_pending_push LEFT this list when the
# B-3 grounding analysis was ported into compiler/types/tcheck.ty@_pend_ground:
# both are refused by their OWN rule now, byte for byte with ./tychoc.
# infer_bare_empty LEFT it earlier, when `declared and not used` became fatal --
# by THAT rule, not by grounding; it is the B-3 audit (src/tychoc.c:986@grounding) that refuses it today.
# len_scalar LEFT it too, when the f-string interpolation holes became real
# expressions: the `len` rule was always here, the hole was simply never walked.
KNOWN_TYPE_MISS=""
# (the whole-tree list in compiler/verdict_diff.py carries five more, all under
# tests/diag and tests/reject/pkg, which this leg does not reach)
seen_miss=""
while IFS='	' read -r f cls line msg; do
    case "$cls" in SYNTAX) nsyn=$((nsyn+1)) ;; NAME) nname=$((nname+1)) ;; TYPE) ntype=$((ntype+1)) ;; SEMANTIC) nsem=$((nsem+1)) ;; esac
    if "$TYCHOC1" "$f" --parse >/dev/null 2>&1; then v=accept; else v=reject; fi
    case "$cls$v" in
        SYNTAXreject)   sr=$((sr+1)) ;;
        SYNTAXaccept)   sa=$((sa+1)); echo "  SYNTAX-NOT-REJECTED $f :: $msg" ;;
        *accept)        ma=$((ma+1)) ;;
        *reject)        mr=$((mr+1)); echo "  NON-SYNTAX-WRONGLY-REJECTED $f :: $msg" ;;
    esac
    if "$TYCHOC1" "$f" --resolve >/dev/null 2>&1; then w=accept; else w=reject; fi
    case "$cls$w" in
        SYNTAXreject|NAMEreject) rr=$((rr+1)) ;;
        SYNTAXaccept|NAMEaccept) rm_=$((rm_+1)); echo "  NAME-NOT-REJECTED $f :: $msg" ;;
        *accept)                 ra=$((ra+1)) ;;
        *reject)                 rw=$((rw+1)); echo "  NON-NAME-WRONGLY-REJECTED $f :: $msg :: $("$TYCHOC1" "$f" --resolve 2>&1 | head -1)" ;;
    esac
    if "$TYCHOC1" "$f" --typecheck >/dev/null 2>&1; then x=accept; else x=reject; fi
    case "$x" in
        reject) tr=$((tr+1)) ;;
        accept) tm=$((tm+1)); seen_miss="$seen_miss $f"; echo "  NOT-REJECTED $f :: $msg" ;;
    esac
done < "$TSV"
echo "leg2  tests/reject/*.ty --parse: SYNTAX=$((sr+sa)) rejected=$sr missed=$sa | NAME+SEMANTIC=$((ma+mr)) accepted=$ma wrongly-rejected=$mr"
echo "leg2b tests/reject/*.ty --resolve: SYNTAX+NAME=$((rr+rm_)) rejected=$rr missed=$rm_ | TYPE+SEMANTIC=$((ra+rw)) accepted=$ra wrongly-rejected=$rw"
echo "leg2c tests/reject/*.ty --typecheck: all=$((tr+tm)) rejected=$tr missed=$tm (KNOWN $(echo $KNOWN_TYPE_MISS | wc -w))"
# SYNTAX 93 -> 95: the two `packed struct` fixtures (V2, 2026-09-04), both
# raised inside parse_struct and so both the parser's to refuse.
# SYNTAX 95 -> 98 and SEMANTIC 264 -> 267: `vector[N]T` (V3) -- three parser
# rules (both power-of-two refusals and the absent count) and three that need a
# symbol table (the non-const count, the element set, the vector/array mix).
# SEMANTIC 256 -> 264: the bytes bridge (V2b) -- seven new rules for
# from_bytes$(T)/size_of$(T) plus to_bytes over a packed struct, all raised
# after the parse region and so none of them the parser's.
# SEMANTIC 267 -> 271: V3a -- slice and push refused on a [N]T and on a vector[N]T.
# SEMANTIC 271 -> 273: L4 -- lane_past_end and lane_too_many, the two lane-name
# refusals. Both need the element type, so a parser alone must ACCEPT them.
# NAME 33 -> 34: tests/reject/fstring_hole_name.ty -- the NAME rule reached
# only from inside an f-string interpolation hole.
# NAME 34 -> 35: tests/reject/destructure_dup_name.ty -- a duplicate BINDING in a
# destructuring list, which tychoc1 refuses in its resolver.
# SYNTAX 98 -> 101: the three malformed f-string bodies, which tychoc1 refused
# only in emit until 2026-09-05 and now refuses in compiler/parse/parse.ty@_fholes.
# SYNTAX 101 -> 103: a struct/enum type parameter that is not a `$Name`, ported
# into compiler/parse/parse.ty@_is_typaram_ty -- tychoc1 accepted both outright.
# SYNTAX 104 -> 108: the four `align(N) struct` fixtures (L1, 2026-09-05), all
# four raised inside parse_struct and so all four the parser's to refuse.
# SYNTAX 108 -> 111: the three refusals the archived diag_coverage.py found unfixtured --
# a repeated `align`, a repeated `packed`, and an empty `align()`.
# SEMANTIC 288 -> 290: the two unbound-opener fixtures (2026-09-21). The rule
# needs the symbol table AND the callee's return type, so both are SEMANTIC.
# SEMANTIC 290 -> 292: the two handle-destructor fixtures (2026-09-21).
[ "$nsyn" = 125 ] && [ "$nname" = 36 ] && [ "$ntype" = 201 ] && [ "$nsem" = 353 ] || { echo "parse-check: the split moved -- expected SYNTAX=125 NAME=36 TYPE=201 SEMANTIC=353"; rc=1; }   # -1 SEMANTIC: tests/reject/subscript_generic_recv.ty lifted (2026-12-18); SYNTAX 119 -> 120: tests/reject/value_if_nested.ty (2026-09-24); SEMANTIC 292 -> 295: the three handle use-after-close fixtures (2026-09-24); -> 296: handle_close_param (2026-09-24); -> 297: slice_struct (2026-09-25); -> 301: fixarr/vector pop and reserve (2026-09-25); NAME 35 -> 36 and SEMANTIC -> 305: the five or_else rejects (2026-09-25); -> 306: sized_lit_binop_fit; -> 307: array_div_lit_zero (2026-09-26); TYPE 175 -> 182: empty fixed/vector literals, const arity/size/parameter rules, and nonpositive lengths; SEMANTIC -> 308: const push; -> 318: D06 numeric-literal coercion paths (2026-09-27); SYNTAX 122 -> 121 as nonpositive fixed-array lengths move to TYPE; -> 123: f-string format/trailing-token rejects (D24, 2026-09-27); TYPE 182 -> 184: sized-int/f32 composite map-key leaves (D30, 2026-09-27); SYNTAX 123 -> 124: reserved compiler-temp namespace (D26, 2026-09-27); TYPE 184 -> 187: grounded Option/Result comparison rejects (D86, 2026-09-27); TYPE 187 -> 189 and SEMANTIC 318 -> 320: the four subscript-place root-rule rejects (2026-10-18); TYPE 189 -> 190: tests/reject/generic_explicit_newtype.ty (2026-10-27); SEMANTIC 320 -> 322: the two array-capable bytes-bridge rejects (V2b, 2026-11-13); SEMANTIC 322 -> 331: the nine param_write_* read-only parameter rejects (2026-11-20); -> 335: the four inout_* nested-&-in-a-mutated-place rejects (2026-11-20); TYPE 190 -> 192 and SEMANTIC 335 -> 339: the f32 widen and neg/swizzle fixtures, SYNTAX 124 -> 123: dotlt_sequential removed (2fc0b7e2, 2026-11-23); TYPE 194 -> 195: map_get_default_type (FRICTION 97, 2026-12-06); TYPE 195 -> 200: the five offset_of$ rejects (2026-12-07); SEMANTIC 341 -> 345: the four `err=` adapter rejects (2026-12-07); SYNTAX 123 -> 125 and SEMANTIC 345 -> 348: the five `out=` rejects (two parser rules, three declaration rules); SEMANTIC 348 -> 351: the three `err=null` rejects (2026-12-07); TYPE 200 -> 201: tests/reject/arrrep_count_cap.ty (ArrRep count cap, 2026-12-10)
[ "$mr" = 0 ] || { echo "parse-check: a NAME or SEMANTIC fixture was rejected by --parse; a parser has no symbol table"; rc=1; }
[ "$sa" = 0 ] || { echo "parse-check: a SYNTAX fixture was accepted; the parser must refuse it"; rc=1; }
[ "$rm_" = 0 ] || { echo "parse-check: a NAME fixture resolved; the resolver must refuse it"; rc=1; }
[ "$rw" = 0 ] || { echo "parse-check: a TYPE or SEMANTIC fixture was rejected by --resolve; a resolver cannot see a type error"; rc=1; }
# The misses are compared as a SET, not as a count: a new one reddens the lane
# and so does a fixed one, which is what stops this exemption from widening.
got=$(echo $seen_miss | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')
want=$(echo $KNOWN_TYPE_MISS | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')
[ "$got" = "$want" ] || { echo "parse-check: the TYPE misses moved"; echo "    now:  $got"; echo "    was:  $want"; rc=1; }
[ "$tr" = 715 ] || { echo "parse-check: --typecheck refused $tr of 715, expected 715"; rc=1; }   # -1: subscript_generic_recv lifted (2026-12-18); +3: FRICTION 281 inout overlap rejects (2026-12-10); +3: the three `err=null` rejects (2026-12-07); +5: the five `out=` rejects (2026-12-07); +4: reject_class.tsv rows added without this pin (struct_named_partial 2026-11-27, void_bind_in_void_generic and value_match_mixed_types 2026-11-25, one earlier) -- the SYNTAX/NAME/TYPE/SEMANTIC split above already counts 694; +2 each: the unbound-opener and handle-destructor fixtures (2026-09-21); +1: value_if_nested (2026-09-24); +3: handle use-after-close (2026-09-24); +1: handle_close_param (2026-09-25); +1: slice_struct (2026-09-25); +4: fixarr/vector pop and reserve (2026-09-25); +5: the or_else rejects (2026-09-25); +1: sized_lit_binop_fit; +2: value_if_one_line, fstr_hole_escaped_quote; +1: array_div_lit_zero; +7: fixed/vector empty and const-sized array cases (2026-09-26); +10: D06 numeric-literal coercion paths (2026-09-27); +2 D24 malformed f-string hole rejects; +2 D30 invalid composite map-key leaf rejects; +1 D26 reserved temporary namespace reject; +3 D86 Option/Result comparison rejects (2026-09-27); +4 subscript-place root-rule rejects (2026-10-18); +1 generic_explicit_newtype (2026-10-27); +2: the array-capable bytes-bridge rejects (V2b, 2026-11-13); +9 the param_write_* read-only parameter rejects (2026-11-20); +4 the four inout_* nested-&-in-a-mutated-place rejects (2026-11-20); +4 -1: the f32 widen/neg/swizzle fixtures and dotlt_sequential's removal (2fc0b7e2, 2026-11-23); +1: map_get_default_type (FRICTION 97, 2026-12-06); +5: the offset_of$ rejects (2026-12-07); SEMANTIC 341 -> 345: the four `err=` adapter rejects (2026-12-07); SYNTAX 123 -> 125 and SEMANTIC 345 -> 348: the five `out=` rejects (two parser rules, three declaration rules); SEMANTIC 348 -> 351: the three `err=null` rejects (2026-12-07); +1: arrrep_count_cap (2026-12-10)

# [3] -- the census, against a recorded golden
for f in $(ls tests/*.ty) $(find corelib -name '*.ty' | sort) $(find tools examples server bench -name '*.ty' | sort); do
    "$TYCHOC1" "$f" --parse-census 2>/dev/null || true
done | awk '{c[$1]+=$2} END{for (k in c) printf "%s=%d\n", k, c[k]}' | LC_ALL=C sort > "$T/census.out"
kinds=$(wc -l < "$T/census.out")
nodes=$(awk -F= '{s+=$2} END{print s}' "$T/census.out")
echo "leg3  census: $kinds kinds, $nodes nodes over $((n_acc+n_lib+n_new)) files"
if [ -n "$RECORD" ]; then
    cp "$T/census.out" "$GOLDEN"; echo "parse-check: recorded $GOLDEN"
elif ! cmp -s "$T/census.out" "$GOLDEN"; then
    echo "parse-check: the AST census moved -- the tree changed shape, not just the verdict"
    diff "$GOLDEN" "$T/census.out" | head -20
    rc=1
fi

# [7] -- the RESOLUTION census. Same corpus as [3], and the same argument: an
# accept/reject verdict is blind to a name that resolves to the WRONG
# declaration. Each line is `<class>:<mangled name> <count>`, so preferring a
# top-level const over a local, or the bare name over the package-local one,
# moves a line while every verdict leg stays green.
for f in $(ls tests/*.ty) $(find corelib -name '*.ty' | sort) $(find tools examples server bench -name '*.ty' | sort); do
    "$TYCHOC1" "$f" --resolve-census 2>/dev/null || true
done | awk '{c[$1]+=$2} END{for (k in c) printf "%s=%d\n", k, c[k]}' | LC_ALL=C sort > "$T/rcensus.out"
rkinds=$(wc -l < "$T/rcensus.out")
ruses=$(awk -F= '{s+=$2} END{print s}' "$T/rcensus.out")
echo "leg7  resolution census: $rkinds distinct targets, $ruses resolved uses"
if [ -n "$RECORD" ]; then
    cp "$T/rcensus.out" "$RGOLDEN"; echo "parse-check: recorded $RGOLDEN"
elif ! cmp -s "$T/rcensus.out" "$RGOLDEN"; then
    echo "parse-check: the RESOLUTION census moved -- a name resolves to a different declaration"
    diff "$RGOLDEN" "$T/rcensus.out" | head -20
    rc=1
fi

# [9] -- the TYPE census: every declaration, parameter, return, loop variable,
# call result, field access, index and operator, printed as the type this pass
# INFERRED for it. The verdict legs cannot see a wrong inference on a program
# that is accepted either way -- reading `f * 2` at an unknown `f` as `int` left
# every one of legs 1..8 and 2c green while the type was simply wrong.
for f in $(ls tests/*.ty) $(find corelib -name '*.ty' | sort) $(find tools examples server bench -name '*.ty' | sort); do
    "$TYCHOC1" "$f" --type-census 2>/dev/null || true
done | awk '{c[$1]+=$2} END{for (k in c) printf "%s=%d\n", k, c[k]}' | LC_ALL=C sort > "$T/tcensus.out"
tkinds=$(wc -l < "$T/tcensus.out")
tnodes=$(awk -F= '{s+=$2} END{print s}' "$T/tcensus.out")
tunk=$(awk -F= '/^[a-z]:\?=/{s+=$2} END{print s+0}' "$T/tcensus.out")
echo "leg9  type census: $tkinds distinct types, $tnodes inference sites, $tunk deferred to Phase 6b"
if [ -n "$RECORD" ]; then
    cp "$T/tcensus.out" "$TGOLDEN"; echo "parse-check: recorded $TGOLDEN"
elif ! cmp -s "$T/tcensus.out" "$TGOLDEN"; then
    echo "parse-check: the TYPE census moved -- an expression infers a different type"
    diff "$TGOLDEN" "$T/tcensus.out" | head -20
    rc=1
fi

# [4] -- the declaration rules with no fixture in tests/reject/. Each probe is a
# whole program in its own directory, because sibling .ty files share a package.
# The REFUSE and ACCEPT halves are both required: refusals alone are satisfied by
# a parser that refuses everything, acceptances alone by one that refuses nothing.
mkdir -p "$T/p"
pr() { mkdir -p "$T/p/$1"; cat > "$T/p/$1/main.ty"; }

pr var_sink <<'EOF'
package main
fn f(xs: sink ...int) -> int:
    return len(xs)
fn main():
    print(str(f(1, 2)))
EOF
pr var_inout <<'EOF'
package main
fn f(xs: inout ...int) -> int:
    return len(xs)
fn main():
    print(str(f(1, 2)))
EOF
pr extern_sink <<'EOF'
package main
extern fn strlen(s: sink string) -> int
fn main():
    print(str(strlen("hi")))
EOF
pr extern_variadic <<'EOF'
package main
extern fn strlen(s: ...string) -> int
fn main():
    print(str(strlen("hi")))
EOF
pr sub_inout_param <<'EOF'
package main
struct G:
    xs: [int]
subscript at(g: inout G, i: int) -> inout int:
    yield &g.xs[i]
fn main():
    g := G([1, 2])
    g.at(0) = 5
    print(str(g.xs[0]))
EOF

pr ok_variadic <<'EOF'
package main
fn f(xs: ...int) -> int:
    return len(xs)
fn main():
    print(str(f(1, 2)))
EOF
pr ok_sink <<'EOF'
package main
fn f(s: sink string) -> int:
    return len(s)
fn main():
    print(str(f("hi")))
EOF
pr ok_inout <<'EOF'
package main
fn f(x: inout int):
    x = x + 1
fn main():
    v := 1
    f(&v)
    print(str(v))
EOF
pr ok_extern_inout <<'EOF'
package main
extern fn frexp(x: float, e: inout int) -> float
fn main():
    n := 0
    print(str(frexp(8.0, &n)))
EOF
# The accepting subscript twin is also the only place either corpus writes
# THROUGH a subscript, which is the `g.at(0) = 5` place form (src/tychoc.c:4848).
pr ok_subscript <<'EOF'
package main
struct G:
    xs: [int]
subscript at(g: G, i: int) -> inout int:
    yield &g.xs[i]
fn main():
    g := G([1, 2])
    g.at(0) = 5
    print(str(g.xs[0]))
EOF

nref=0; nacc=0; l4=0
for d in var_sink var_inout extern_sink extern_variadic sub_inout_param; do
    if "$TYCHOC1" "$T/p/$d/main.ty" --parse >/dev/null 2>&1; then
        echo "  DECL-NOT-REFUSED $d"; l4=1
    else nref=$((nref+1)); fi
done
for d in ok_variadic ok_sink ok_inout ok_extern_inout ok_subscript; do
    if "$TYCHOC1" "$T/p/$d/main.ty" --parse >/dev/null 2>&1; then nacc=$((nacc+1))
    else echo "  DECL-WRONGLY-REFUSED $d :: $("$TYCHOC1" "$T/p/$d/main.ty" --parse 2>&1 | head -1)"; l4=1; fi
done
echo "leg4  declaration rules: refused=$nref/5 accepted=$nacc/5"
[ "$l4" = 0 ] || { echo "parse-check: a declaration rule moved"; rc=1; }

# [4b] -- the two package-member formats, which NO verdict leg can see: both
# spellings are a refusal, so leg2b/5/6/8 are green either way and the wording
# is decoration until Phase 9 pins message text. src/tychoc.c:7212 answers
# `pkg.Name` written with NO call; src/tychoc.c:7571 answers `pkg.name(...)`.
# Both measured against ./tychoc 2026-08-23. The accepting twin is required for
# the usual reason: two refusals alone are satisfied by refusing everything.
pr r3_field <<'EOF'
package main
import "core:strings"
fn main():
    v := strings.NoSuchThingHere
    print(str(v))
EOF
pr r3_call <<'EOF'
package main
import "core:strings"
fn main():
    print(strings.no_such_thing_here("x"))
EOF
pr r3_ok <<'EOF'
package main
import "core:strings"
fn main():
    print(strings.trim(" x "))
EOF
l4b=0; n4b=0
mf=$("$TYCHOC1" "$T/p/r3_field/main.ty" --resolve 2>&1 | head -1)
mc=$("$TYCHOC1" "$T/p/r3_call/main.ty" --resolve 2>&1 | head -1)
case "$mf" in *"has no variant, const or function 'NoSuchThingHere'"*) n4b=$((n4b+1)) ;;
    *) echo "  R3-FIELD-WRONG :: $mf"; l4b=1 ;; esac
case "$mc" in *"has no symbol 'no_such_thing_here'"*) n4b=$((n4b+1)) ;;
    *) echo "  R3-CALL-WRONG :: $mc"; l4b=1 ;; esac
if "$TYCHOC1" "$T/p/r3_ok/main.ty" --resolve >/dev/null 2>&1; then n4b=$((n4b+1))
else echo "  R3-OK-REFUSED :: $("$TYCHOC1" "$T/p/r3_ok/main.ty" --resolve 2>&1 | head -1)"; l4b=1; fi
echo "leg4b package-member wording: passed=$n4b/3 (field format, call format, accepting twin)"
[ "$l4b" = 0 ] || { echo "parse-check: the two package-member formats collapsed into one"; rc=1; }

# [4c] -- MULTI-ERROR RECOVERY. A file with two malformed declarations must
# report BOTH errors. Before the recovery extension, only the first error was
# reported because all other parse errors called die() immediately. Recovery
# now covers: where-on-non-generic, missing ':', missing newline after ':'.
mkdir -p "$T/r"
cat > "$T/r/multi_err.ty" <<'EOF'
fn bad_where() where numeric(T):
    pass
fn bad_missing_colon() -> int
    pass
fn main():
    pass
EOF
multi_out=$("$TYCHOC1" "$T/r/multi_err.ty" --parse 2>&1 || true)
n_multi=$(echo "$multi_out" | grep -c 'error:')
if [ "$n_multi" -lt 2 ]; then
    echo "  MULTI-ERROR-RECOVERY $n_multi errors (expected >=2)"
    echo "$multi_out" | head -5
    l4c=1
else
    l4c=0
fi
echo "leg4c multi-error recovery: errors=$n_multi (expected >=2)"
[ "$l4c" = 0 ] || { echo "parse-check: multi-error recovery broken"; rc=1; }

# [4d] -- PARSE-ONLY DIAGNOSTIC FILE PATH. The --parse path must include the
# source file in error diagnostics (not the bare `tychoc: line N:` form).
# Before the fix, driver.ty used tokenize_all (no file) instead of tokenize_file.
cat > "$T/r/filepath_err.ty" <<'EOF'
fn f() -> :
    pass
EOF
fp_out=$("$TYCHOC1" "$T/r/filepath_err.ty" --parse 2>&1 || true)
if echo "$fp_out" | grep -q "$T/r/filepath_err.ty:"; then
    l4d=0
else
    echo "  FILEPATH-DIAG-NOT-SHOWN :: $fp_out"
    l4d=1
fi
echo "leg4d parse-only file path in diagnostics: shown=$( [ $l4d = 0 ] && echo yes || echo no )"
[ "$l4d" = 0 ] || { echo "parse-check: parse-only path lost file info in diagnostics"; rc=1; }

# [4e] -- THE DRIVER'S OWN SURFACE, against ./tychoc. tychoc1 ships as `tychoc`,
# and until 2026-09-25 it answered a missing source with "no 'main' procedure"
# (read_file's "" parsed as an empty program), called itself tychoc1 in every
# driver message, printed its internal flag list as the help, and ended
# `--emit-c`'s "wrote" line with no newline. A probe's setup found all four in
# the 0.8.6 archive; no leg ran the binary without a program.
l4e=0
e1=$("$TYCHOC1" "$T/r/no_such_file.ty" 2>&1); x1=$?
e0=$(./tychoc "$T/r/no_such_file.ty" 2>&1)
[ "$x1" = 1 ] && [ "$e1" = "$e0" ] || { echo "  MISSING-SOURCE :: exit=$x1 tychoc1: $e1 | tychoc: $e0"; l4e=1; }
b_out=$("$TYCHOC1" 2>/dev/null); b_err=$("$TYCHOC1" 2>&1 >/dev/null); bx=$?
[ "$bx" = 1 ] && [ -z "$b_out" ] && echo "$b_err" | grep -q '^usage: tychoc <file.ty>' \
    || { echo "  BARE-RUN :: exit=$bx stdout=$(echo "$b_out" | head -1) stderr=$(echo "$b_err" | head -1)"; l4e=1; }
"$TYCHOC1" --help > "$T/h1" 2>&1; hx=$?; ./tychoc --help > "$T/h0" 2>&1
cmp -s "$T/h0" "$T/h1" && [ "$hx" = 0 ] || { echo "  HELP :: exit=$hx differs: $(diff "$T/h0" "$T/h1" | grep '^[<>]' | head -3)"; l4e=1; }
printf 'fn main():\n    pass\n' > "$T/r/wrote.ty"
"$TYCHOC1" "$T/r/wrote.ty" --emit-c -o "$T/r/wrote" > "$T/wrote.out" 2>&1
[ "$(tail -c 1 "$T/wrote.out" | od -An -c | tr -d ' ')" = '\n' ] || { echo "  WROTE-NO-NEWLINE"; l4e=1; }
# --emit-c with no -o is the same C on stdout, byte for byte, with no "wrote".
"$TYCHOC1" "$T/r/wrote.ty" --emit-c > "$T/stdout.c" 2>/dev/null
cmp -s "$T/stdout.c" "$T/r/wrote.c" || { echo "  EMIT-C-STDOUT differs from the -o file ($(wc -c < "$T/stdout.c") vs $(wc -c < "$T/r/wrote.c") bytes)"; l4e=1; }
"$TYCHOC1" --nope 2>&1 | grep -q '^tychoc1' && { echo "  SELF-NAMED-TYCHOC1 on an unknown flag"; l4e=1; }
echo "leg4e driver surface vs ./tychoc (missing source, bare run, --help, wrote, --emit-c stdout, self-name): $( [ $l4e = 0 ] && echo ok || echo FAILED )"
[ "$l4e" = 0 ] || { echo "parse-check: tychoc1's driver surface moved away from ./tychoc"; rc=1; }

# [13] -- THE AFFINE RULES, ONE PROBE EACH, EVERY REFUSAL PAIRED WITH AN
# ACCEPTING TWIN. This leg is written this way because a checker that refuses
# EVERYTHING scores identically to a correct one on tests/reject/: leg2c cannot
# tell the two apart, and neither can leg10. Each pair below differs by ONE
# token, and the twin is the half that fails when a rule is too wide --
# tools/tycho-fh/run.sh's borrow leg makes the same argument about a handle
# passed as an argument, which must stay a BORROW and not become a consume.
mkdir -p "$T/a"
ap() { mkdir -p "$T/a/$1"; cat > "$T/a/$1/main.ty"; }

ap chan_copy <<'EOF'
package main
fn main():
    c := channel(int, 2)
    e := c
    send(e, 41)
EOF
ap ok_chan_copy <<'EOF'
package main
fn main():
    c := channel(int, 2)
    e := channel(int, 2)
    send(e, 41)
    send(c, 41)
EOF
ap chan_arr <<'EOF'
package main
fn f(v: [Channel(int)]) -> int:
    return len(v)
fn main():
    print(str(1))
EOF
ap ok_chan_param <<'EOF'
package main
fn f(v: Channel(int)) -> int:
    return 1
fn main():
    c := channel(int, 2)
    print(str(f(c)))
EOF
ap chan_field <<'EOF'
package main
struct S:
    c: Channel(int)
fn main():
    print("x")
EOF
ap ok_chan_field <<'EOF'
package main
struct S:
    c: int
fn main():
    print("x")
EOF
ap chan_inout <<'EOF'
package main
fn f(c: inout Channel(int)) -> int:
    return 1
fn main():
    print("x")
EOF
ap ok_chan_plain <<'EOF'
package main
fn f(c: Channel(int)) -> int:
    return 1
fn main():
    print("x")
EOF
ap chan_capture <<'EOF'
package main
fn main():
    c := channel(int, 2)
    g := fn(x: int) -> int: x + len(str(c))
    print(str(g(1)))
EOF
ap ok_no_capture <<'EOF'
package main
fn main():
    c := channel(int, 2)
    g := fn(x: int) -> int: x + 1
    send(c, 1)
    print(str(g(1)))
EOF
ap task_copy <<'EOF'
package main
fn w(n: int) -> int:
    return n
fn main():
    t := spawn w(1)
    u := t
    print(str(wait(u)))
EOF
ap ok_task <<'EOF'
package main
fn w(n: int) -> int:
    return n
fn main():
    t := spawn w(1)
    print(str(wait(t)))
EOF
ap task_arr <<'EOF'
package main
fn w(n: int) -> int:
    return n
fn main():
    ts := [spawn w(1)]
    print(str(len(ts)))
EOF
ap handle_copy <<'EOF'
package main
handle H:
    free: hclose
extern "x" fn hopen(id: int) -> H
extern "x" fn hclose(h: H) -> int
fn main():
    f := hopen(1)
    g := f
    close(g)
EOF
# The BORROW twin, and the reason this pair exists: passing a handle to a
# function is a borrow, not a consume, and a rule wide enough to catch `g := f`
# must not catch `use(f)`. tools/tycho-fh/run.sh guards the same boundary.
ap ok_handle_borrow <<'EOF'
package main
handle H:
    free: hclose
extern "x" fn hopen(id: int) -> H
extern "x" fn hclose(h: H) -> int
fn use1(h: H) -> int:
    return 1
fn main():
    f := hopen(1)
    print(str(use1(f) + use1(f)))
    close(f)
EOF
ap handle_field <<'EOF'
package main
handle H:
    free: hclose
extern "x" fn hopen(id: int) -> H
extern "x" fn hclose(h: H) -> int
struct Bag:
    h: H
fn main():
    print("x")
EOF
ap handle_nonvar_close <<'EOF'
package main
handle H:
    free: hclose
extern "x" fn hopen(id: int) -> H
extern "x" fn hclose(h: H) -> int
fn main():
    close(hopen(1))
EOF
ap chan_generic_field <<'EOF'
package main
struct Box($T):
    v: $T
fn main():
    c := channel(int, 2)
    b := Box(c)
    send(b.v, 1)
EOF
# ... and the SAME generic at a type that is not affine, which is what proves
# the refusal is about the INSTANCE and not about `Box` being generic at all.
ap ok_generic_field <<'EOF'
package main
struct Box($T):
    v: $T
fn main():
    b := Box(7)
    print(str(b.v))
EOF

l13=0; n13r=0; n13a=0
for d in chan_copy chan_arr chan_field chan_inout chan_capture task_copy task_arr \
         handle_copy handle_field handle_nonvar_close chan_generic_field; do
    if "$TYCHOC1" "$T/a/$d/main.ty" --typecheck >/dev/null 2>&1; then
        echo "  AFFINE-NOT-REFUSED $d"; l13=1
    else n13r=$((n13r+1)); fi
done
for d in ok_chan_copy ok_chan_param ok_chan_field ok_chan_plain ok_no_capture ok_task ok_handle_borrow ok_generic_field; do
    if "$TYCHOC1" "$T/a/$d/main.ty" --typecheck >/dev/null 2>&1; then n13a=$((n13a+1))
    else echo "  AFFINE-WRONGLY-REFUSED $d :: $("$TYCHOC1" "$T/a/$d/main.ty" --typecheck 2>&1 | head -1)"; l13=1; fi
done
echo "leg13 affine shapes, one probe each: refused=$n13r/11 accepted=$n13a/8 (each refusal has an accepting twin)"
[ "$l13" = 0 ] || { echo "parse-check: an affine rule moved"; rc=1; }

# [14] -- NEWTYPE DISTINCTNESS, the same argument in the form tools/tycho-ledger
# makes it: a newtype is ERASED in lowering (spec 5.4), so `money.Cents` is
# represented exactly as an `int` and NO transcript, golden or type census can
# see whether the three domain types are distinct. The only instrument is a
# probe that must FAIL to compile -- and each refusal must name the UNMANGLED
# type, never `coin__Cents`, which is what ledger-check greps for.
mkdir -p "$T/n/coin"
cat > "$T/n/coin/coin.ty" <<'EOF'
package coin
type Cents = int
type Rate = float
type Account = string
fn cents(n: int) -> Cents:
    return Cents(n)
EOF
np() { mkdir -p "$T/n/$1"; cp -r "$T/n/coin" "$T/n/$1/coin"; cat > "$T/n/$1/main.ty"; }

np mix_newtypes <<'EOF'
package main
import "coin"
fn main():
    println(str(to_int(coin.cents(1) + coin.Rate(2.0))))
EOF
np under_enum <<'EOF'
package main
import "coin"
enum E:
    X
type Bad = E
fn main():
    println("x")
EOF
np under_newtype <<'EOF'
package main
import "coin"
type Bad = coin.Cents
fn main():
    println("x")
EOF
np under_tuple <<'EOF'
package main
import "coin"
type Bad = (int, int)
fn main():
    println("x")
EOF
np ok_same_newtype <<'EOF'
package main
import "coin"
fn main():
    println(str(to_int(coin.cents(1) + coin.cents(2))))
EOF
np ok_under_struct <<'EOF'
package main
struct P:
    x: int
type Good = P
fn main():
    g := Good(P(1))
    println(str(to_under(g).x))
EOF

l14=0; n14r=0; n14a=0
for d in mix_newtypes under_enum under_newtype under_tuple; do
    m14=$("$TYCHOC1" "$T/n/$d/main.ty" --typecheck 2>&1 | head -1)
    if "$TYCHOC1" "$T/n/$d/main.ty" --typecheck >/dev/null 2>&1; then
        echo "  NEWTYPE-NOT-REFUSED $d"; l14=1
    else
        case "$m14" in *__*) echo "  NEWTYPE-MANGLED-IN-MESSAGE $d :: $m14"; l14=1 ;;
            *) n14r=$((n14r+1)) ;; esac
    fi
done
for d in ok_same_newtype ok_under_struct; do
    if "$TYCHOC1" "$T/n/$d/main.ty" --typecheck >/dev/null 2>&1; then n14a=$((n14a+1))
    else echo "  NEWTYPE-WRONGLY-REFUSED $d :: $("$TYCHOC1" "$T/n/$d/main.ty" --typecheck 2>&1 | head -1)"; l14=1; fi
done
echo "leg14 newtype distinctness: refused=$n14r/4 accepted=$n14a/2 (no message names a mangled type)"
[ "$l14" = 0 ] || { echo "parse-check: a newtype rule moved"; rc=1; }

# [15] -- THE CONCURRENCY AND MATCH-ARM FAMILIES, BY MESSAGE. leg [5] below
# reaches tests/conc/reject and tests/reject/pkg, but it scores a VERDICT: a
# fixture refused for the WRONG reason is a refusal either way, and every one of
# these rules is a statement SHAPE with a sibling shape next to it, so refusing
# by a neighbour's rule is the likely regression rather than accepting. So each
# fixture's first diagnostic MESSAGE is compared against ./tychoc's, and the
# legal programs beside them must still typecheck -- the accepting twin, without
# which "refuses everything" scores full marks on a corpus of rejections.
l15=0; n15r=0; n15a=0; n15d=0
# The first diagnostic MESSAGE, location and driver prefix stripped, so the
# two are comparable. merge_pkg's two package-header refusals carry NO
# `error:` and name the FILE -- an unlocated `tychoc: <msg>` is a message
# like any other, and matching only the located form scored those two as an
# empty string, i.e. as not refused at all (observed while writing this).
m1() { sed -n -e 's/^.*: error: //p' -e 's/^tychoc1\{0,1\}: \([^ ].*\)$/\1/p' \
           | grep -v ': error: ' | head -1; }
for f in tests/conc/reject/*.ty tests/reject/pkg/*/main.ty; do
    a=$("./tychoc" "$f" --emit-c -o "$T/_l15.c" 2>&1 | m1)
    b=$("$TYCHOC1" "$f" --typecheck 2>&1 | m1)
    if [ -z "$b" ]; then echo "  CONC-NOT-REFUSED $f"; l15=1; continue; fi
    n15r=$((n15r+1))
    if [ "$a" != "$b" ]; then
        n15d=$((n15d+1)); l15=1
        echo "  CONC-RULE-MOVED $f"; echo "    tychoc : $a"; echo "    tychoc1: $b"
    fi
done
for f in tests/conc/*.ty tests/pkg/*/main.ty; do
    [ -f "$f" ] || continue
    if "$TYCHOC1" "$f" --typecheck >/dev/null 2>&1; then n15a=$((n15a+1))
    else echo "  CONC-WRONGLY-REFUSED $f :: $("$TYCHOC1" "$f" --typecheck 2>&1 | head -1)"; l15=1; fi
done
echo "leg15 conc + pkg rules by MESSAGE: refused=$n15r/57 disagree=$n15d accepted=$n15a/49"
[ "$n15r" = 57 ] && [ "$n15a" = 49 ] || { echo "parse-check: leg15 corpus moved -- update the literals"; l15=1; }   # +3 accepted: the three 274/277 scale pkg mains (2026-12-06); +1 refused: tests/reject/pkg/dym_unreachable; +1 accepted: tests/pkg/struct_defaults (2026-11-27)
[ "$l15" = 0 ] || { echo "parse-check: a concurrency or match-arm rule moved"; rc=1; }

# [16] -- THE EFFECT CENSUS (blood-roadmap item 1, step 1). An inventory, not
# a verdict: --effect-census lists per-capability counts and one file:line per
# use site for the closed prefix map in driver.ty (fs/clock/net/os/gpu). The
# fixture carries one site of each shape that must be seen -- a bare fs
# builtin, a bare clock builtin, a qualified time.* call, a qualified gpu.*
# call and the vgpu_* shim name that call reaches, a qualified gfxgpu.* call
# (corelib's real GPU package) and its gfxgpu_* shim name, and
# platform.ticks_ns over its platformx_ticks_ns shim -- and the
# capability-free twin must print nothing. Paths are $T-relative so the
# golden is stable.
mkdir -p "$T/eff/app" "$T/eff/gpu" "$T/eff/gfxgpu" "$T/eff/platform" "$T/eff/none"
cat > "$T/eff/gpu/gpu.ty" <<'EOF'
package gpu
extern "x" fn vgpu_ping(v: int) -> int
fn ping(v: int) -> int:
    return vgpu_ping(v)
EOF
cat > "$T/eff/gfxgpu/gfxgpu.ty" <<'EOF'
package gfxgpu
extern "x" fn gfxgpu_ping(v: int) -> int
fn ping(v: int) -> int:
    return gfxgpu_ping(v)
EOF
cat > "$T/eff/platform/platform.ty" <<'EOF'
package platform
extern "x" fn platformx_ticks_ns() -> int
fn ticks_ns() -> int:
    return platformx_ticks_ns()
EOF
cat > "$T/eff/app/main.ty" <<'EOF'
package main
import "core:time"
import "../gpu"
import "../gfxgpu"
import "../platform"
fn main():
    b := read_file("x.txt")
    n := clock()
    t := time.start()
    print(str(len(b) + n + time.elapsed_ms(t) + gpu.ping(1) + gfxgpu.ping(1) + platform.ticks_ns()))
EOF
cat > "$T/eff/none/main.ty" <<'EOF'
package main
fn main():
    print(str(1 + len("hi")))
EOF
"$TYCHOC1" "$T/eff/app/main.ty" --effect-census 2>/dev/null | sed "s|$T/||g" > "$T/effects.out"
l16=0
if [ -n "$RECORD" ]; then
    cp "$T/effects.out" "$EGOLDEN"; echo "parse-check: recorded $EGOLDEN"
elif ! cmp -s "$T/effects.out" "$EGOLDEN"; then
    echo "parse-check: the EFFECT census moved -- a capability site was gained, lost or reclassified"
    diff "$EGOLDEN" "$T/effects.out" | head -20
    l16=1
fi
none_out=$("$TYCHOC1" "$T/eff/none/main.ty" --effect-census 2>/dev/null)
[ -z "$none_out" ] || { echo "  EFFECT-NONE-NONEMPTY :: $none_out"; l16=1; }
echo "leg16 effect census: fixture matches $EGOLDEN, capability-free program prints nothing: $( [ $l16 = 0 ] && echo ok || echo FAILED )"
[ "$l16" = 0 ] || { echo "parse-check: the effect census moved"; rc=1; }

# [17] -- THE EFFECT LINT (blood-roadmap item 1, step 2). --effect-lint checks
# each package's sites against its `const NEEDS = "..."` declaration (no
# declaration = default-deny). Each refusal is paired with an accepting twin;
# exit codes are asserted, and the error text is golden-checked.
mkdir -p "$T/efflint/okfs" "$T/efflint/badclock" "$T/efflint/nodecl" "$T/efflint/badgpu" "$T/efflint/okgpu" "$T/efflint/okall" "$T/efflint/none" "$T/efflint/multi/app" "$T/efflint/multi/lib"
cat > "$T/efflint/okfs/main.ty" <<'EOF'
package main
const NEEDS = "fs"
fn main():
    b := read_file("x.txt")
    print(str(len(b)))
EOF
cat > "$T/efflint/badclock/main.ty" <<'EOF'
package main
const NEEDS = "fs"
fn main():
    n := clock()
    print(str(n))
EOF
cat > "$T/efflint/nodecl/main.ty" <<'EOF'
package main
fn main():
    b := read_file("x.txt")
    print(str(len(b)))
EOF
cat > "$T/efflint/badgpu/main.ty" <<'EOF'
package main
const NEEDS = "fs"
extern "x" fn gfxgpu_ping(v: int) -> int
fn main():
    print(str(gfxgpu_ping(1)))
EOF
cat > "$T/efflint/okgpu/main.ty" <<'EOF'
package main
const NEEDS = "gpu"
extern "x" fn gfxgpu_ping(v: int) -> int
fn main():
    print(str(gfxgpu_ping(1)))
EOF
cat > "$T/efflint/okall/main.ty" <<'EOF'
package main
const NEEDS = "fs clock gpu"
extern "x" fn vgpu_ping(v: int) -> int
fn main():
    b := read_file("x.txt")
    n := clock() + vgpu_ping(1)
    print(str(len(b) + n))
EOF
cat > "$T/efflint/none/main.ty" <<'EOF'
package main
fn main():
    print(str(1 + len("hi")))
EOF
cat > "$T/efflint/multi/app/main.ty" <<'EOF'
package main
const NEEDS = "fs"
import "../lib"
fn main():
    b := read_file("x.txt")
    print(str(len(b) + lib.touch()))
EOF
cat > "$T/efflint/multi/lib/lib.ty" <<'EOF'
package lib
fn touch() -> int:
    return len(read_file("y.txt"))
EOF
l17=0; : > "$T/efflint.out"
lint_ok() { o17=$("$TYCHOC1" "$1" --effect-lint 2>&1); c17=$?; if [ $c17 -ne 0 ] || [ -n "$o17" ]; then echo "  EFFLINT $2: exit=$c17 out=$o17"; l17=1; fi; }
lint_bad() { o17=$("$TYCHOC1" "$1" --effect-lint 2>&1); c17=$?; if [ $c17 -eq 0 ]; then echo "  EFFLINT $2: exit=0, want an undeclared-effect error"; l17=1; else echo "$o17" | sed "s|$T/||g" >> "$T/efflint.out"; fi; }
lint_ok "$T/efflint/okfs/main.ty" declares-fs-uses-fs
lint_bad "$T/efflint/badclock/main.ty" declares-fs-uses-clock
lint_bad "$T/efflint/nodecl/main.ty" no-declaration-uses-fs
lint_bad "$T/efflint/badgpu/main.ty" declares-fs-uses-gfxgpu-shim
lint_ok "$T/efflint/okgpu/main.ty" declares-gpu-uses-gfxgpu-shim
lint_ok "$T/efflint/okall/main.ty" declares-all-uses-all
lint_ok "$T/efflint/none/main.ty" capability-free-undeclared
lint_bad "$T/efflint/multi/app/main.ty" per-package-lib-undeclared
if [ -n "$RECORD" ]; then
    cp "$T/efflint.out" "$LGOLDEN"; echo "parse-check: recorded $LGOLDEN"
elif ! cmp -s "$T/efflint.out" "$LGOLDEN"; then
    echo "parse-check: the EFFECT lint verdict moved"
    diff "$LGOLDEN" "$T/efflint.out" | head -20
    l17=1
fi
echo "leg17 effect lint: declarations honoured per package, refusals golden-matched: $( [ $l17 = 0 ] && echo ok || echo FAILED )"
[ "$l17" = 0 ] || { echo "parse-check: the effect lint moved"; rc=1; }

# [18] -- The compiler's own packages carry NEEDS. A program importing them
# (Urani imports compiler/{tir,types}) must have no undeclared sites in their
# files; the importing package is still checked, and its own refusal must not
# name a compiler path.
mkdir -p "$T/effimp/app" "$T/effimp/neg"
relimp=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$PWD/compiler" "$T/effimp/app")
relneg=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$PWD/compiler" "$T/effimp/neg")
{
    echo 'package main'
    echo 'const NEEDS = "fs"'
    for p in ast lex parse tir types comptime emit driver; do
        echo "import \"$relimp/$p\""
    done
    echo 'fn main():'
    echo '    print(str(len(read_file("x.txt"))))'
} > "$T/effimp/app/main.ty"
{
    echo 'package main'
    echo "import \"$relneg/types\""
    echo 'fn main():'
    echo '    print(str(len(read_file("x.txt"))))'
} > "$T/effimp/neg/main.ty"
l18=0
o18=$("$TYCHOC1" "$T/effimp/app/main.ty" --effect-lint 2>&1); c18=$?
if [ $c18 -ne 0 ] || [ -n "$o18" ]; then
    echo "  EFFIMP imports-compiler-packages: exit=$c18 out=$o18"; l18=1
fi
o18b=$("$TYCHOC1" "$T/effimp/neg/main.ty" --effect-lint 2>&1); c18b=$?
if [ $c18b -eq 0 ]; then
    echo "  EFFIMP no-declaration-imports-compiler: exit=0, want an undeclared-effect error"; l18=1
fi
echo "$o18b" | grep -q 'effimp/neg/main.ty:.*undeclared effect' || {
    echo "  EFFIMP no-declaration-imports-compiler: own-package error missing: $o18b"; l18=1
}
if echo "$o18b" | grep -q 'compiler/'; then
    echo "  EFFIMP no-declaration-imports-compiler: compiler-path error leaked: $o18b"; l18=1
fi
echo "leg18 compiler NEEDS: imports lint clean and own NEEDS still enforced: $( [ $l18 = 0 ] && echo ok || echo FAILED )"
[ "$l18" = 0 ] || { echo "parse-check: the compiler package NEEDS moved"; rc=1; }

# [5] -- the whole tree, both verdicts, split by the same site table. See the
# header of compiler/verdict_diff.py; it is the only leg that reaches
# tests/conc, tests/diag and tests/reject/pkg.
python3 compiler/verdict_diff.py || rc=1

[ "$rc" = 0 ] && echo "parse-check: all green" || echo "parse-check: FAILED"
exit $rc
