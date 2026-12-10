set -eu
cd "$(dirname "$0")/.."
# `make ci` runs this inside a capped recipe scope; a direct `sh scripts/ci.sh`
# would not, so join one. run_lanes then gives every forked lane its own scope.
if [ -z "${MEMCAP_APPLIED:-}" ]; then
    exec sh scripts/memcap.sh sh "$0" "$@"
fi
N="${1:-200}"
LANE="${2:-main}"
[ "$#" -le 2 ] || { echo "ci.sh: usage: scripts/ci.sh [FUZZ_N]" >&2; exit 2; }
# Fail-closed: a non-numeric FUZZ_N must abort, not silently skip the fuzz.
case "$N" in
    *[!0-9]*|"") printf 'ci.sh: FUZZ_N must be a non-negative integer, got "%s"\n' "$N" >&2; exit 2 ;;
esac
# Release depth is a floor, not a label: `make ci-release` sets CI_RELEASE=1 and
# may raise N, never lower it. Nightly `make ci` stays at the default 200.
case "${CI_RELEASE:-0}" in
    0) ;;
    1) [ "$N" -ge 1000 ] || {
           printf 'ci.sh: release depth is >= 1000 seeds (got %s); nightly is 200\n' "$N" >&2
           exit 2
       } ;;
    *) printf 'ci.sh: CI_RELEASE must be 0 or 1\n' >&2; exit 2 ;;
esac
# Each forked lane is its own cgroup. MEMCAP_MB caps the main lane (the recipe
# scope) and is the default here; MEMCAP_LANE_MB caps every other lane.
CAP_LANE_MB=${MEMCAP_LANE_MB:-${MEMCAP_MB:-8192}}
# Shared machines can serialize lanes; callers may also lower priority/affinity.
case "${CI_SERIAL:-0}" in
    0) ;;
    1) DOCS_FENCES_JOBS=1; FUZZ_JOBS=1; export DOCS_FENCES_JOBS FUZZ_JOBS ;;
    *) printf 'ci.sh: CI_SERIAL must be 0 or 1\n' >&2; exit 2 ;;
esac
case "$LANE" in
    main|platform|corelib|apps|rest|fuzz-main|fuzz-reject|fuzz-leak) ;;
    *) printf 'ci.sh: unknown internal lane "%s"\n' "$LANE" >&2; exit 2 ;;
esac
case "$(uname -s)" in
    *MSYS*|*MINGW*|*CYGWIN*) IS_WINDOWS=1 ;;
    *) IS_WINDOWS=0 ;;
esac
case "$(uname -s):$(uname -m)" in
    Linux:x86_64|Linux:i?86) ILP32_HOST=1 ;;
    *) ILP32_HOST=0 ;;
esac

bar() { printf '================================================================\n'; }

# PER-STEP WALL CLOCK. This gate's cost was one number -- "CI GREEN (1920s)" --
# attributable to nothing, so "which lane should be split" had no answer that was
# not a guess. Every `step` closes the previous one and an EXIT trap closes the
# last, which covers the lanes too: they are separate processes (run_lanes forks
# `sh "$0"`), so each appends to its OWN file and the main lane concatenates them
# after the join. Costs two date(1) calls per step and changes nothing that is
# tested.
_step_t0=0
_step_name=""
_timing_flush() {
    if [ -n "${CI_TIMING:-}" ] && [ -n "$_step_name" ]; then
        printf '%s\t%s\t%s\n' "$(( $(date +%s) - _step_t0 ))" "$LANE" "$_step_name" \
            >> "$CI_TIMING/$LANE.t"
        _step_name=""
    fi
    return 0
}
trap _timing_flush EXIT
step() {
    _timing_flush
    # The label only, not the paragraph: `step` is called with the whole rationale
    # and two spaces before the opening paren separate the two.
    _step_name="${1%%  (*}"
    _step_t0=$(date +%s)
    printf '\n>>> %s\n' "$1"
}
run_lane() {
    # Clearing MEMCAP_APPLIED is what asks memcap.sh for a NEW scope: the lane
    # must not inherit the main lane's ceiling. It re-sets the guard inside the
    # scope, so the lane's own make recipes inherit it instead of nesting scopes.
    MEMCAP_APPLIED= MEMCAP_MB="$CAP_LANE_MB" \
        sh scripts/memcap.sh sh "$0" "$N" "$1"
}
run_lanes() {
    if [ "${CI_SERIAL:-0}" = 1 ]; then
        failed=0
        for child in "$@"; do
            if ! run_lane "$child"; then failed=1; fi
        done
        return "$failed"
    fi
    pids=""
    for child in "$@"; do
        run_lane "$child" &
        pids="$pids $!"
    done
    failed=0
    for pid in $pids; do
        if ! wait "$pid"; then failed=1; fi
    done
    return "$failed"
}

if [ "$LANE" = main ]; then
ci_started=$(date +%s)
# Fresh each run: a stale file would attribute a previous sweep's time to this one.
CI_TIMING="$PWD/build/ci-timing"; export CI_TIMING
rm -rf "$CI_TIMING"; mkdir -p "$CI_TIMING"
# Captured BEFORE the sweep, not after: a sha read fifteen minutes later names
# whatever the tree became, not what was tested. The fingerprint covers the
# uncommitted changes too, and is re-read at the end -- if it moved, nothing is
# recorded, because what was swept no longer exists.
ci_sha="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
ci_fp="$(sh scripts/status.sh --fingerprint)"
ci_skipped=""
bar
printf ' tycho local CI   (no GitHub Actions -- runs here, on this machine)\n'
printf ' fuzz seeds: %s\n' "$N"
printf ' lane caps: main %s MiB, others %s MiB (MEMCAP_MB / MEMCAP_LANE_MB)\n' \
    "${MEMCAP_MB:-8192}" "$CAP_LANE_MB"
bar

step "[1/13] build (make tychoc -- the checked-in bootstrap emits the self-hosted compiler, and the friction pins at [1d2] run tests under ./tychoc1)"
make -s tychoc

step "[1a/13] make check-links  (relative links + every path:line citation resolves)"
make -s check-links

step "[1b/13] make goldens-check  (every golden a run.sh names is tracked by git -- the fresh-clone check)"
make -s goldens-check

step "[1b3/27] make fstr-hole-file-check  (a lex error INSIDE an f-string hole names its file and the f-string's own line. A hole is re-tokenized as a FRAGMENT, which carries no name and numbers its lines from 0, so \`f\"{1 @ 2}\"\` died as \`tychoc1: line 1:\` -- no path, wrong line. Three sites re-tokenize hole text and the grep-based gate this replaces watched only two of them, missing the one that actually raised it)"
make -s fstr-hole-file-check

step "[1b2/13] make embed-check  (the runtime embed is awk-independent and lossless. Debian and Ubuntu ship mawk 1.3.4 20200120, which halves a backslash in a gsub replacement, so the old rule under-escaped all 89 backslashes in the runtime and every fresh clone on those two distros died at cc. Nothing here could see it: every lane runs against a header this host awk had already written correctly)"
make -s embed-check

step "[1c/13] make version-check  (every STATUS claim in a tracked doc names the version compiler/main.ty ships. The 0.6->0.7 bump grepped for \"Tycho 0.6\", missed \"Tycho is 0.6\", and left five files announcing the old release -- no lane here could see it, because the doc gates read links and citations and never a claim in a sentence. Scoped to status claims, not to the ~1080 version tokens in tracked Markdown, most of which are legitimate history)"
make -s version-check

step "[1c2/13] make docs-counts-check  (the line, file and package counts in the status docs are computed from the tree)"
make -s docs-counts-check

step "[1d/13] make surface-check  (the language surface is frozen: keywords and builtins hard, corelib additive. It was enforced only when somebody typed it -- the freeze that exists because 91 commits touched docs/spec/ and 69 touched src/tychoc.c in ten days had no lane in the sweep. Adding a keyword or a builtin is meant to be a two-part act, the code plus a visible surface.lock diff a reviewer can refuse; without this step the second part was optional)"
make -s surface-check

step "[1d2/13] make friction-check-light  (the closed entries in docs/internals/FRICTION.md are claims about the tree, and they rot -- #58 said the uuid entropy caveat was on \"both\" surfaces while the package carried no warning at all. Each closed entry carries a Pinned-by: line holding a shell command and this RUNS them, so a fix that stops holding names its own entry. It was enforced only when somebody typed it: the full target existed and NOTHING called it, which is the state surface-check above was rescued from, and eight pins added on 2026-09-19 would never have run unattended (FRICTION 104). This lane is the FACT pins only -- every grep, test -f and inline python3 -c -- and deliberately not the make/sh-scripts ones, which re-run suites this gate has just finished: the full run costs +113s against a ~290s ci for coverage ci largely has. The summary names how many entries and suite pins it DEFERRED, because a subset that does not say what it omitted reads exactly like the whole. NOTE: no backticks in this string -- it is double-quoted, so a backtick here is a COMMAND SUBSTITUTION that runs during the sweep)"
make -s friction-check-light

step "[1d3/13] make corpus-check  (the corpus COUNTS the suites assert -- compiler/run.sh n_acc and leg1/leg1c, verdict_diff EXPECT, the leg15 refused and accepted totals, the SYNTAX/NAME/TYPE/SEMANTIC split and the classified reject rows. Every one is a hand-written literal, and adding a fixture moves the tree out from under all of them at once. This is the sub-second predictor of make parse-check opening counts, by its own Makefile comment -- and parse-check is in NEITHER this sweep nor the pre-push hook, so on 2026-09-19 a single fixture added to close FRICTION 94 left it RED for a day while five commits each recorded a green sweep, truthfully (FRICTION 106). 0.04s. It cannot see what parse-check sees; it sees the one thing that broke it, for nothing)"
make -s corpus-check

step "[1d3b/13] make parse-check  (the parser/resolver/typechecker sweep: 1,540 corpus files, 670 reject fixtures, whole-tree verdicts and the AST/resolution/type censuses. It lived only in compiler/run.sh and no sweep called it -- parse-check was in neither this gate nor the pre-push hook, so reject-table and census drift could sit red for days. 13s, and the census it scores is the shape of the corpus, not a re-recordable opinion)"
make -s parse-check

step "[1d4/13] make builtin-qualified  (a QUALIFIED builtin -- strings.len(...) -- must name the builtin and the cure for every builtin the freeze records. The set is read out of surface.lock, so a builtin added without being listed reddens here. The control requires a NON-builtin to still get has-no-symbol, without which the script would pass by answering every input the same way)"
make -s builtin-qualified

step "[1d5/13] make parity-fuzz  (three DIFFERENTIAL fuzzers that generate cases, compile them with both compilers and compare accept/reject plus the emitted C against an oracle: eq-parity over composite and newtype equality, unary-parity over the unary operators, parfor-parity over the parallel-for gate. docs/spec/appendix-e-conformance.md cites all three as LANES -- they are the spec's stated evidence for sections 5.5, 9.3, 13.3 and 22 -- and until 2026-09-19 nothing ran them, so the normative conformance table pointed at files no gate executed (FRICTION 119). They pass: 512, 30 and 25 cases. Total 6s, which is why there was never a cost argument for their absence; there was simply never a target. typeparity (65s) and run_pkg.py (143s) stay out as a budget decision, recorded rather than taken)"
make -s parity-fuzz

step "[1d5b/13] make oracle-fuzz N=$N  (random int/float/string/array programs checked against a PYTHON oracle with Tycho's wrap, truncating-division and string rules, not against another build of the same compiler. fuzz/run.py compares native vs ASan and both compilers against each other, so a consistently wrong codegen passes both; this is the independent answer. 2000 seeds found 0)"
make -s oracle-fuzz N="$N"

step "[1d5c/13] make alloc-fail  (allocation-failure injection: FI_MALLOC_SIZE=1 and a short ordinal sweep over http/crypto/compress/os/io/sqlite. The one-byte case caught core:http doing r->body = malloc(1); r->body[0] = 0 with no NULL check; the C control proves the injector still fails a one-byte malloc. Run here, not in the parallel corelib lane: standalone 18s, 230s under contention)"
make -s alloc-fail

step "[1d5d/13] make descriptor-fail  (pipe, socket, connect, accept, poll, fsync, rename, remove, fopen and opendir failure injection, plus real fd exhaustion at ulimit -n 16. Each API must return Err/false and the descriptor count must not grow; run here for the same serial-cost reason as alloc-fail)"
make -s descriptor-fail

step "[1d6/13] make probe-selfcheck  (the probe runner's two controls: a WEDGED process must be detected as quiet and a WORKING one must be left alone. ROADMAP.md 1 -- a real program by someone who is not the author -- is served by scripts/probe_run.sh, and both of its quiescence signals were spelled for Linux only: /proc for CPU time and GNU find -printf for the last write. On macOS neither errors, both go CONSTANT, and a constant is a zero delta -- so the watchdog satisfied both halves on its first window, killed the agent after QUIET seconds and reported a clean exit. Every probe run on a Mac would have been truncated at five minutes (FRICTION 122). --selfcheck failed on the parent commit here and was attached to no verdict, which is the shape of 104 and 106 a third time. 9.2s, so the cost argument that kept it out does not survive being measured)"
make -s probe-selfcheck

step "[1e/13] make fixpoint-check  (the self-hosted compiler reproduces its own output: gen2.c == gen3.c. tychoc1 is built in two stages and is the compiler EVERY suite below defaults to, so the property that makes it trustworthy is that one more generation changes nothing. It was measured by hand twice, a month apart, and asserted by nothing -- the worst shape for an invariant, because a bootstrap that stopped converging would leave every other lane green and show no symptom anyone was looking for. Compares the emitted C, not binaries, so it is free of link-time noise and costs ~2.3s)"
make -s fixpoint-check

step "[1e2/13] make bootstrap-check  (the checked-in generated C is the only cold-start path: it builds the self-hosted compiler and emits the same C it was generated from. This is the gate that replaces the C compiler as an independent implementation)"
make -s bootstrap-check

step "[1e3/13] make single-compiler-check  (no build lane compiles the archived src/tychoc.c)"
make -s single-compiler-check

# These two were reached only from the platform and apps lanes, which run after
# every heavy step; both fit in a second and neither can redden for `make test`.
step "[1e4/13] make rtparity  (emitted runtime surface vs the oracle; 0.05s, and make test cannot redden for it)"
make -s rtparity

step "[1e5/13] make entrypoints  (every entry point still compiles; 0.8s)"
make -s entrypoints

step "[2/13] make test  (golden output + ASan/UBSan/LeakSanitizer)"
make -s test

step "[2b/13] make prunner-check  (tools/prunner, the parallel fixture runner behind make test-fast, runs the hello fixtures to all green. It is not otherwise in the sweep -- test-fast repeats make test -- and its sanitizer leg hardcoded detect_leaks=1, which aborts every binary on macOS, for weeks with nothing watching)"
make -s prunner-check

step "[2a/13] lanes join: platform | corelib | apps | rest (CI_SERIAL=${CI_SERIAL:-0}; default parallel)"
run_lanes platform corelib apps rest
if [ "$N" -gt 0 ]; then
    if [ "$IS_WINDOWS" = 1 ]; then
        step "[6/13] fuzz lanes skipped (Windows: the differential builds ASan binaries; mingw has no -lasan/-lubsan -- docs/internals/windows-port.md phase 2)"
        ci_skipped="fuzz(windows)"
    else
        step "[6/13] fuzz join: fuzz-main | fuzz-reject | fuzz-leak (CI_SERIAL=${CI_SERIAL:-0}; default parallel)"
        run_lanes fuzz-main fuzz-reject fuzz-leak
    fi
else
    step "[6/13] fuzz lanes skipped (N=0)"
    ci_skipped="fuzz(N=0)"
fi

_timing_flush          # close the main lane's own last step before reading the files

# WHERE THE TIME WENT. Printed every run, because the answer moves: the four
# lanes are wildly uneven (corelib is one step, apps is ~50 run serially inside
# it), so the join waits on whichever lane holds the critical path and the total
# alone cannot say which that is.
if [ -d "${CI_TIMING:-/nonexistent}" ]; then
    bar
    printf ' per-lane total (s) -- the join waits on the largest\n'
    cat "$CI_TIMING"/*.t 2>/dev/null \
        | awk -F'\t' '{t[$2]+=$1; n[$2]++} END {for (l in t) printf "   %6d  %-10s %d step(s)\n", t[l], l, n[l]}' \
        | sort -rn
    printf '\n slowest steps (s)\n'
    cat "$CI_TIMING"/*.t 2>/dev/null | sort -rn | head -12 \
        | awk -F'\t' '{printf "   %6d  %-10s %s\n", $1, $2, $3}'
fi

bar
printf ' CI GREEN -- tree is good (%ss)\n' "$(( $(date +%s) - ci_started ))"
# Record WHAT was verified, so `make status` can say whether this tree still is
# it. A green sweep whose content nobody wrote down answers "was the tree ever
# good", never "is it good now" -- and that gap is most of why the state of this
# project became unreadable. The record also carries the SCOPE: `make ci N=0`
# runs no fuzz lane, and a record that does not say so is a full sweep as far as
# any reader can tell.
if [ "$(sh scripts/status.sh --fingerprint)" != "$ci_fp" ]; then
    printf ' NOT RECORDED -- the tree changed while the sweep ran, so what was\n'
    printf ' tested no longer exists. Re-run on a settled tree.\n'
else
    mkdir -p build
    { printf 'tycho-ci-record v2\n'
      printf 'sha %s\n' "$ci_sha"
      printf 'fingerprint %s\n' "$ci_fp"
      printf 'date %s\n' "$(date '+%Y-%m-%d')"
      printf 'dur %s\n' "$(( $(date +%s) - ci_started ))"
      printf 'fuzz %s\n' "$N"
      printf 'skipped %s\n' "${ci_skipped:-none}"
    } > build/ci-status
    # FRICTION 91: $CI_TIMING is rm -rf'd every run, so a speedup could never
    # be read off two totals -- the wall clock moves ~2x on machine state
    # alone. Append this sweep's per-step rows (run/date/sha/lane/seconds/
    # step) to a durable local history and diff per-lane totals against the
    # previous recorded snapshot, back to back. Inside this guard for the
    # same reason ci-status is: if the tree moved, nothing is recorded.
    ci_rec_date="$(date '+%Y-%m-%dT%H:%M:%S')"
    awk -F'\t' -v run="$ci_started" -v date="$ci_rec_date" -v sha="$ci_sha" \
        '{printf "%s\t%s\t%s\t%s\t%s\t%s\n", run, date, sha, $2, $1, $3}' \
        "$CI_TIMING"/*.t >> build/ci-timing-history.tsv 2>/dev/null || true
    printf '\n per-lane change vs previous recorded run (FRICTION 91)\n'
    python3 scripts/ci_timing_diff.py || true
fi
bar
exit 0
fi

if [ "$LANE" = platform ]; then
step "[2b/13] make ilp32  (fixture suite rebuilt under -m32: Tycho int stays 64-bit off LP64)"
if [ "$ILP32_HOST" = 0 ]; then
    echo "SKIP ilp32 (host is not Linux x86; int64 width is asserted by tests/int64_width.ty in step 2)"
else
    make -s ilp32
fi

step "[2c/13] make asan-self  (the COMPILER built with ASan+UBSan, compiling the whole corpus)"
if [ "$IS_WINDOWS" = 1 ]; then
    echo "SKIP asan-self (Windows: mingw ASan is experimental -- no -lasan/-lubsan; the compiler's own memory safety is the CI's job)"
else
    make -s asan-self
fi

step "[2e/13] make locale-check  (both locale fixtures compiled AND run under a comma-decimal LC_ALL forced by an LD_PRELOAD constructor)"
make -s locale-check

step "[2e2/13] make glibc-check  (the libc FLOOR of a program this tree builds. The driver sets no -std, so on a C23-default host glibc redirects strtol to __isoc23_strtol@GLIBC_2.38 and every Tycho binary stops starting on Rocky 9, Ubuntu 22.04 and Debian 12 -- while building, running and matching its golden here. Third shipped artifact in this tree to carry a floor nobody checked)"
make -s glibc-check

step "[2f/13] make release-content  (what is INSIDE the release archives, not whether release.sh exited 0. make release-check compares two builds byte for byte and asserts nothing about their contents, which is why an archive shipping the BOOTSTRAP compiler, four .exe files that could not start -- -pthread with no -static, importing a libwinpthread-1.dll nothing carried, wine exit 53 -- and no runtime/ directory was invisible to every lane here. Each archive is extracted and read: layout, runtime/tycho_rt.c cmp-identical to the repo's, the version the packaged compiler reports, every imported DLL either a Windows system one or a file in the archive, every .exe actually starting under wine, the emitted C byte-identical to ./tychoc1's for a program the two compilers DISAGREE on -- the disagreement asserted first, or the identity leg is decoration -- and a core:strings program emitted, linked and RUN with corelib found beside the binary and no TYCHO_CORELIB. Its selfcheck rebuilds all three historical defects for real and requires each to redden the leg that names it) EACH LEG NOW STATES ITS OWN PREREQUISITES: until 2026-09-19 this script exited at the first missing Windows tool BEFORE it checked the native archive, so on every Mac and most Linux boxes the native tarball got zero content checks while the lane printed a tidy SKIP -- which is the shape the first macOS artifact would have shipped in (FRICTION 109). The native leg needs nothing a build host lacks and now always runs; the mingw leg skips by name. On Darwin the glibc-floor leg is replaced rather than skipped, because a Mach-O binary has no versioned glibc symbol and the old leg congratulated it for being statically linked -- macOS has no static libc. Its three legs check the architecture the archive name promises, that nothing outside /usr/lib and /System is linked (the Homebrew trap: works everywhere except off the build box), and the minimum macOS the binary reports. AT THE MERGE GATE THIS STEP CHECKS THE NATIVE ARCHIVE ONLY: the Windows legs cross-build the tools and then start every .exe under wine, which costs more than everything else here; make ci-release runs them, and this lane prints the archive it did not check instead of reporting a Windows check it did not do"
# RELEASE_CONTENT_MINGW is the script's own switch; ci-release leaves it unset.
if [ "${CI_RELEASE:-0}" = 1 ]; then make -s release-content; else RELEASE_CONTENT_MINGW=0 make -s release-content; fi

# MOVED HERE FROM apps AND rest, 2026-09-18, to even the four lanes out. The
# join waits on the LARGEST lane, not the sum, and the split was badly uneven:
# rest 651s, apps 516s, corelib 379s, platform 169s, so the gate sat waiting on
# rest while platform had been idle for eight minutes. corelib is one
# indivisible step at 379s and sets the floor, so the other three are packed
# toward it. Nothing about what these four steps assert changes -- only which
# process runs them. asan-self above builds build/tychoc-asan, NOT ./tychoc, so
# the compiler these four read is not the one it rebuilds.
step "[3d3/13] make vector-check  (vector[N]T: the emitted GCC vector, its alignment against the arena, and the packed instruction at -O0 where the auto-vectoriser is off)"
make -s vector-check
step "[3j/16] make chess-check  (tycho-chess: perft totals vs published values on start/kiwipete/pos3 + ep/promo/castling vs oracle; search deterministic + TT-invariant with exact tactical probes)"
make -s chess-check
step "[9/13] make tools-check  (formatter idempotence + semantic preservation + LSP smoke)"
sh scripts/tools_check.sh

step "[9b/13] make editors-check  (zed grammar: src/ still generated from grammar.js, corpus still parses; vscode JSON is JSON)"
make -s editors-check

step "[3c/13] make server-check  (tycho-httpd started for real: status codes, binary bodies, traversal, keep-alive, abuse suite, access log, SIGTERM)"
make -s server-check
fi

if [ "$LANE" = corelib ]; then
step "[3/13] make corelib  (corelib packages + examples + the site/raytrace/mandelbrot/fetch/weblog/webserver dogfoods vs goldens)"
make -s corelib
make -s fault-inject
make -s mutation-check
make -s corelib-examples
make -s site
make -s raytrace
make -s mandelbrot
make -s fetch
make -s weblog
make -s webserver

step "[3s/25] make sheet-check  (tycho-sheet: demo transcript byte-identical over 2 runs, 98411 generated floats rendered and read back bit-equal with 0.1+0.2, 2^53, DBL_MAX and the min subnormal each asserted separately and none falling back to #NUM!, str(0.1+0.2) round-trips, a cycle NAMED F1 -> F2 -> F3 -> F1 and a self-reference G1 -> G1, 10000- and 100000-deep chains exact and four depth limits past them failing closed by name, 13 of 14 CellErr/ParseErr variants each exiting non-zero with their own whole message and the 14th proved unconstructible)"
make -s sheet-check
fi

if [ "$LANE" = apps ]; then
step "[3d/13] make shim-check  (every corelib <pkg>_shim.c compiles standalone under -std=c11)"
make -s shim-check

step "[3d2/13] make packed-check  (packed struct layout, both compilers, with the attribute-stripped control)"
make -s packed-check
step "[3d4/13] make align-probe  (align(N) struct: the REAL address of an arena value modulo N, both compilers, with the attribute-stripped control)"
make -s align-probe

step "[3d2/13] make shim-warn  (the shims' warnings, against a locked baseline)"
make -s shim-warn

step "[3d2b/13] make emit-warn  (the warnings EMITTED C raises in a user's build -- both compilers over every corelib test and positive fixture, -fsyntax-only under named -Werror= flags probed against the host cc. core:strings put two -Wunused-value warnings into every tychoc build on clang and no lane saw them, because every suite discards cc's stderr unless the build fails; gcc keeps -Wunused-value out of its defaults, so the flag is named rather than inherited -- FRICTION 128)"
make -s emit-warn

step "[3d2/13] make source-bytes  (CRLF line endings and a NUL byte, both compilers, no fixture can carry them)"
make -s source-bytes

step "[3d4/13] make net-poll-check  (core:net readiness: exactly the ready fds named, the timeout elapses, and a descriptor above 1024 works)"
make -s net-poll-check

step "[3e0/13] make image-ceiling  (core:image: a 3.6 GB header from 69 bytes is refused, a real image still decodes)"
make -s image-ceiling

step "[3e/13] make ar-check  (tycho-ar: create twice byte-identical, t vs golden, diff -r round trip, damage and path traversal refused)"
make -s ar-check

step "[3f/13] make q-check  (tycho-q: 31-query transcript vs golden, select * byte-identical to the input, CSV == JSON, ten failure legs refused with empty stdout)"
make -s q-check

step "[3g/13] make vm-check  (tycho-vm: asm deterministic, dis round-trips byte-identically, listings + fib/gcd/sort output vs golden, trace deterministic, 7 runtime traps + 4 malformed sources refused with empty stdout)"
make -s vm-check
step "[3h/14] make scheme-check  (tycho-scheme: fib/closures/ho/sort vs golden byte-identically on two runs; 5 error cases die non-zero with empty stdout)"
make -s scheme-check
step "[3i/15] make kv-check  (tycho-kv: 3 command scripts byte-identical B+ tree vs map backend; reloads reproduce; golden locked)"
make -s kv-check
step "[3l/18] make kvsrv-check  (tycho-kvsrv: HTTP KV round-trips + 405/404 + keep-alive + 4-way concurrent PUT/GET intact through the actor store)"
make -s kvsrv-check
step "[3m/19] make sat-check  (tycho-sat: PHP(2..9) all UNSAT; planted instances SAT with runner-verified models; deterministic; learning comparison recorded)"
make -s sat-check
step "[3n/20] make build-check  (tycho-build: first-build dispatch golden, second-build no-op differential, touch-rebuilds-only-dependents, failed recipe skips dependents, determinism, exit-2 errors)"
make -s build-check

step "[3o/21] make debug-check  (tycho-debug: scripted sessions -- breakpoint set + hit on the right source line, stripped-C-name locals, print, step, clean quit, run-to-completion with program output, Ctrl-C interrupt of a running inferior, fail-closed refusals, tycho debug wrapper)"
make -s debug-check

# 3p for the same reason 3e-3o are: a tool under tools/ that nothing else runs.
# tycho-db is the first program in the tree with its own internal packages, and
# a database has two ways to betray a caller -- return the wrong rows, or lose
# rows a process already acknowledged. The lane splits along that line: a golden
# carrying the ROWS plus a two-run determinism cmp of the transcript AND the
# store file, then a four-process persistence leg whose expected rows are
# literals in the runner rather than a slice of the golden. All eleven named
# error variants of store.StoreErr and exec.ExecErr must exit non-zero with
# their own whole message; the variant list is read out of the enums, so a new
# one cannot arrive ungated.
step "[3p/22] make db-check  (tycho-db: demo transcript + store file + log reproducible over two runs, rows survive a process exit and a reopened store takes writes, a real kill -9 mid-script replays idempotently and discards a torn record, the index and scan paths return identical rows while examining 1 against 6, a real server answers over TCP and survives rude clients, 25 error variants each refused with their own message)"
make -s db-check

# 3q for the same reason 3e-3p are: a tool under tools/ that nothing else runs.
# What makes it different from its neighbours is that its claims are about
# SCHEDULING, and a golden cannot see any of them -- a pipeline that lost its
# ordering, stopped being bounded, or races on the ring can all print the
# expected bytes on a kind run. So the lane varies the pool width and demands
# the same bytes, then proves the pool really does deliver out of order (a
# determinism claim over a pipeline that never raced is vacuous), then asserts
# the bounded ring against literals rather than the golden, then runs the whole
# thing under TSan -- because a capture bug here is a data race, which is right
# on this machine and wrong on the next.
step "[3q/23] make flow-check  (tycho-flow: transcript byte-identical over 8 runs and at TYCHO_THREADS=1 and 2, the pool proved to drain out of source order on 200 runs and not at all on one thread, a 4-slot ring that parks send 5, a cancelled pipeline that stops its source under 64 of 256 while the never-fails control runs to 256, 5 FlowErr variants and graph's cross-package collect each refused with their own message, TSan silent over the demo and 15 more pipelines)"
make -s flow-check

# 3r for the same reason 3e-3q are: a tool under tools/ that nothing else runs.
# What makes it different from its neighbours is that its subject is UTF-8, and
# a golden is structurally blind to a UTF-8 bug: a backspace that removes one
# BYTE of a 2-byte codepoint leaves a lone lead byte that renders as plausible
# text, and a golden re-recorded from that build diffs clean against it. So the
# byte and codepoint counts are asserted against literals in the runner, where
# RECORD=1 cannot bless them, and the undo journal is closed into a loop --
# undone to an empty buffer and redone back to a byte-identical dump -- which
# demo.ed does not do.
step "[3r/24] make ed-check  (tycho-ed: demo transcript byte-identical over 2 runs, a backspace over a 2-byte codepoint asserted at 13->11 bytes and 11->10 codepoints and a forward delete of a 3-byte one at 19->16 and 13->12 against literals, no dump reporting INVALID UTF-8, 6 edits undone to an empty buffer and redone to a byte-identical dump, 7 BufErr variants each refused with their own message)"
make -s ed-check


step "[3t/26] make sim-check  (tycho-sim: demo, sweep and stale transcripts each byte-identical over 2 runs, 12 of 24 entities surviving a scripted despawn sweep with the count computed in the runner and every survivor resolved through its id to the hp it was spawned with, a despawned id refused as dead and the same id refused as stale once its slot is handed on with the generation moved, 3 SimErr variants each refused with their own whole message)"
make -s sim-check

step "[3u/27] make make-check  (tycho-make: demo report byte-identical over 2 runs, 8 nodes ordered by DECLARATION order where alphabetical would disagree, every printed edge respected with each node listed exactly once, one edge removed from a 4-node chain moving the order, 3 cycles NAMED including a self-edge and one with innocent nodes stuck behind it, 8 MakeErr variants each exiting non-zero with their own whole message and an empty stdout; then the executor: a cold build runs all 4 rules with zeta.o and alpha.o really running before app in the recipes' own trace, a no-op rebuild runs ZERO, changing one input reruns exactly its 2 dependents, moving a file's mtime with its bytes intact reruns NOTHING and calls it touched, a chain node starting before the wide level beside it finishes -- the leg the wavefront this replaced cannot pass -- the log is byte-identical over 6 runs at TYCHO_THREADS 1/2/8, and 6 BuildErr variants are accounted for)"
make -s make-check

step "[3u2/27] make diff-check  (tycho-diff: unified output == golden and the diff(1) 0/1/2 exit contract held on a differing pair, an identical pair and 5 error paths each with an empty stdout; over 206 generated pairs -- including two empty files, one empty, identical and a reversal -- every edit script rebuilt BOTH files exactly and matched GNU diff's edit distance, which is what a transcript cannot see)"
make -s diff-check

step "[3u3/27] make hash-check  (tycho-hash: the report byte-identical at 1/2/3/5/8 workers AND the pool proven to share -- all 8 take a file at width 8 while at width 1 the first takes all 12 and the rest none, which is the negative control for --workers; every hash equals sha256sum's; the per-worker counts sum to exactly the file count at every width; 7 error paths exit 2 with an empty stdout)"
make -s hash-check

step "[3u4/27] sh scripts/fuzz_shims.sh  (fuzz the corelib paths that take UNTRUSTED BYTES -- compress.decompress and regex.compile/is_match -- under ASan+UBSan. fuzz/run.py targets the COMPILER; nothing fuzzed the shims a running program feeds attacker data to. A deliberate heap overflow must be caught FIRST, because a fuzzer reporting zero findings is indistinguishable from one that is not running)"
sh scripts/fuzz_shims.sh

step "[3u4b/27] sh scripts/fuzz_newcomers.sh  (the codecs added during the parity push -- HXA parse, BNG decode, shoco, PPMd7/PPMd8, PKZIP Shrink/Reduce/Implode, Deflate64 and BCJ2 -- fed mutated valid fixtures and random bytes under ASan+UBSan. Each decoder has a valid seed that reaches its output, so a clean run is not a run over headers only; the control overflow must still fire first)"
sh scripts/fuzz_newcomers.sh

step "[3u5/27] make fold-check  (tycho-fold: over 200 generated lines mixing ASCII/Latin-1/CJK/emoji at widths 3..30, nothing is lost, no line exceeds the width in CODEPOINTS and every line stays valid UTF-8 -- and the byte-counting mode agrees on pure ASCII while differing on non-ASCII, which is what makes those three mean anything)"
make -s fold-check

step "[3u6/27] sh scripts/bignum_diff.sh  (differential core:bignum AND core:decimal against Python's integers and Decimal -- an INDEPENDENT arbitrary-precision implementation. make corelib checks it against a golden, which proves it has not CHANGED, not that it was ever right. A control scores division by the WRONG (floor) model first and must find mismatches, because a clean differential with a dead comparison is indistinguishable from a correct one)"
sh scripts/bignum_diff.sh

step "[3u7/27] sh scripts/crypto_hygiene.sh  (does core:crypto leave secret material in memory it has RELEASED? make corelib checks the ANSWERS -- that a ciphertext decrypts, that a signature verifies -- and every one of those passes whether or not the plaintext is still sitting in a freed heap block, because hygiene has no output. --wrap=free interposes only the shim's own frees, so a hit names that file; two controls run first, a dirty block that must be FOUND and a cleansed one that must NOT be)"
sh scripts/crypto_hygiene.sh

step "[3u7b/27] sh scripts/handle_guard.sh  (a double free of a core:crypto / core:tls / core:http / core:image handle was a SIGSEGV and a use-after-free returned freed memory: those handles are a bare ptr, which is not affine, so the compiler cannot see either. Nothing else here can redden for it -- make corelib runs only CORRECT programs and a golden is byte-identical with the guard gone. Three legs per package from one probe: the legitimate open/use/free must still work, a second free must die naming the handle, and a use after the free must too. Two more per package build the same probe against a COPY of corelib with the guard condition replaced by an unconditional return, which must lose the diagnosis, and against a pristine copy, which must get it back)"
sh scripts/handle_guard.sh

step "[3u8/27] sh scripts/tls_verify.sh  (does core:tls actually VERIFY the certificate? corelib/test/tls connects to a CLOSED PORT, so it cannot tell a refused CERTIFICATE from a refused CONNECTION -- both give a null handle, and SSL_VERIFY_NONE passed every gate here. A real TLS server on a kernel-chosen loopback port with an untrusted cert: the untrusted chain must be refused, the SAME server accepted once its CA is trusted and reached by the name in the cert, and refused again by a name the cert does not carry. The middle leg is what stops the other two passing on a dead connection)"
sh scripts/tls_verify.sh

step "[3u8b/27] sh scripts/http_verify.sh  (the same question for core:http, which is the HTTPS client every Tycho program actually reaches for -- and it could not be asked until now. The three-way check was built for it on 2026-08-15 and REMOVED, because its positive control was unreachable: CURL_CA_BUNDLE is read by the curl TOOL not by libcurl, SSL_CERT_FILE was pre-empted by libcurl's compiled-in CAINFO, and the shim exposed neither, so no leg could be made to SUCCEED and a CURLOPT_SSL_VERIFYPEER 0L added while debugging would have passed every lane here. The shim honours SSL_CERT_FILE/SSL_CERT_DIR now, so the untrusted chain must be refused, the SAME server accepted once its CA is trusted by EITHER variable and reached by the cert's name, refused again by a name it does not carry, and a control built against a COPY with verification off must ACCEPT what leg 1 refused)"
sh scripts/http_verify.sh

step "[3u9/27] sh scripts/format_diff.sh  (core:csv against Python's csv module and core:json against Python's json. make corelib checks both against goldens THIS REPO RECORDED, which proves they have not changed and not that they were ever right -- and for a format whose whole point is that somebody else reads it back, agreeing with its own earlier self is the wrong property. It found one: csv.stringify's stated parse(stringify(rows)) == rows was false for a row of ONE EMPTY FIELD, 413 of 414 row-sets being fine is why no golden noticed)"
sh scripts/format_diff.sh

step "[3u9b/27] sh scripts/math_diff.sh  (core:math against Python's arithmetic. Both defects this 75-line package has had were found by READING a claim -- gcd's documented non-negative (FRICTION #64) and sign's documented -1/0/1 (FRICTION #65) -- and both were invisible here, because make corelib compares core:math to a golden THIS REPO RECORDED, which agrees with whatever the code did the day it was written. Where the semantics genuinely differ the oracle encodes the DOCUMENTED tycho answer and says so: gcd(min,0) is 2^63 and does not fit, so it follows abs() in returning min, and an ipow whose true answer leaves int64 is SKIPPED by design with the skip count printed. The float arm is the load-bearing one: the int-only first version scored 1197 clean answers while the sign-of-infinity defect sat in front of it, because min/max/clamp/sign are generic and their int instantiation says nothing about their float one. NaN is scored for sign alone -- min/max on a NaN is a branch order artefact, not a documented answer)"
sh scripts/math_diff.sh

step "[3u9c/27] sh scripts/traversal_depth.sh  (server/run.sh proves a path traversal is REFUSED; it cannot say by WHICH guard. server/main.ty@resolve has two independent ones -- hidden_segment(path.clean(rel)) and path.safe_join(root, rel) -- and either alone refuses every payload, so DELETING ONE CHANGES NO OBSERVABLE BEHAVIOUR and every gate here stays green while the defence halves. Two commits neither of which looks wrong take it to zero. This defeats them one at a time in a COPY of the server and requires the refusal to hold; the control defeats BOTH and must see the canary leak, without which legs 1-3 all pass on a probe that never reached the server -- the same blindness that made core:http ungatable until FRICTION #57)"
sh scripts/traversal_depth.sh

# tycho-snap: the newest tool lane, and the only one whose subject is an archive
# read back by SOMEBODY ELSE'S implementation -- our own CRC over our own bytes
# proves nothing about interoperability.
step "[3v/28] make snap-check  (tycho-snap: transcript AND archive bytes identical over 2 runs, the 4-member entry set and its sorted ORDER exact against literals with sub/ descended, .txt filtered and skipme/ never entered, python3 zipfile testzip() None and a member's sha256 out of the archive equal to the file on disk, an empty selection a 22-byte EOCD read as 0 entries, a missing manifest exit 1 naming the file and an unknown option exit 2 naming it)"
make -s snap-check

# tycho-tally: the SQLite ledger, and the only lane whose subject is a TEST
# FRAMEWORK -- its control breaks an assertion in a copy and requires the suite
# to notice.
step "[3w/29] make tally-check  (tycho-tally: a 15-check core:testing suite passing twice byte-identically AND proven able to fail -- a copy with one expected total changed exits 1 naming the check and counting 1 of 15; three processes write the ledger and a fourth reads it back against literals, SQL doing the sort and the SUM; a non-numeric amount exits 2 and books nothing)"
make -s tally-check

step "[3x/30] make agg-check  (tycho-agg: report identical over 2 runs and equal to the golden; north 3 / south 2 / east 1 against literals with an empty-key row dropped by the generic filter; --min filters the display without moving distinct=3; the emitted C carries pipe__keep__, pipe__to__ and pipe__group_into__ instantiated at the program's own Row type; missing file, absent column and unknown option each exit non-zero naming the thing)"
make -s agg-check

# tycho-tmpl: the only program using `sink`, and the only lane asserting that a
# consume rule still REFUSES four shapes.
step "[3y/31] make tmpl-check  (tycho-tmpl: render identical over 2 runs and equal to the golden; substitution against literals with a repeated key; all four sink shapes -- accumulate in a loop, collect then consume, create-grow-consume, count before consuming -- still refused with a sink diagnostic; a missing key exits 1 naming the placeholder; an unknown option refused by name)"
make -s tmpl-check

# tycho-stat: the only consumer of variadics and `zero$(T)` outside tests/, and
# the lane that checks the ANSWERS rather than reproducing them.
step "[3z/32] make stat-check  (tycho-stat: run identical over 2 runs and equal to the golden; count/sum/min/max/mean over a 201-number corpus each equal to the runner's own arithmetic; both empty identities exactly 0 from zero\$(T); negatives survive parsing and min; a non-numeric field refused by name rather than read as its leading digits; an empty generic variadic naming no type still refused with a message naming the cure; an unknown option refused by name)"
make -s stat-check

# tycho-ledger: the only program using newtypes ACROSS a package boundary, and
# the lane whose load-bearing leg is five refusals no transcript can show.
step "[4a/33] make ledger-check  (tycho-ledger: run identical over 2 runs and equal to the golden; totals and the --rate doubling against literals; all five distinctness violations still refused, each naming an UNMANGLED type; keys() hands back wrapped keys that index the map with no unwrap; a non-numeric amount and an unknown option each refused by name)"
make -s ledger-check

step "[4b/34] make fh-check  (tycho-fh: run identical over 2 runs and equal to the golden; counts and balance against literals; live=0 and opens==closes after 64 scope exits and again after 20000 with a re-read checksum; all six affine shapes -- decl copy, bare handle struct field, returned, in an array, in an Option, close() on a call result -- refused; a double borrow still leaves one live owner; an unknown option refused by name)"
make -s fh-check

# tycho-du: the first handle program built the way the FFI docs tell you to
# build one, and the only leak proof that runs through an error unwind.
step "[4c/35] make du-check  (tycho-du: a disk-usage walker over POSIX opendir/readdir/lstat whose open directory stream is a typed handle. The BUILD is a leg -- it is the only program in the tree combining a handle with --shim, the pair docs/reference/ffi.md recommends, while tools/tycho-fh hand-builds a static library instead, so that spelling was demonstrated nowhere until this landed (the 2026-09-21 probe filed it as finding 12). Two runs identical and equal to the golden; 351 B in 4 files over 3 directories against literals rather than against the host; 200 strict walks of a clean tree open and close 600 streams and end live=0; 200 more over a chmod 000 directory error 200 times, each unwinding through or_return out of a frame that STILL OWNS its handle, and still end live=0 with opens==closes -- which is the claim the feature exists to make and the one no golden can show. The unreadable directory is counted as skipped rather than dropped, which is the distinction list_dir cannot make and the reason the shim earns its place. An unbound opener, a free: naming an undeclared function and a destructor declared at the wrong type are all refused with a real shim behind them, pinning FRICTION 123 and 126 against the program that would leak if they stopped holding. Both root-only legs state their skip)"
make -s du-check

# tycho-dupe: a content-addressed duplicate finder with no shim, and the
# probe program kept from the 2026-10-19 friction round.
step "[4c2/37] make dupe-check  (tycho-dupe: content-addressed duplicate finder, no C shim. Builds under both compilers and emits the same JSON; two runs identical and equal to the golden; the gate's own 13-file tree orders 2 MiB / 1 MiB / 6 B / 5 B groups by reclaimable bytes, every digest against Python hashlib; --min-size=0 adds the empty group; --top=1 limits text and JSON; -- accepts a dash-leading root; 5 error paths exit 2 with stderr and empty stdout; a symlink file and a symlink cycle are skipped; unreadable duplicate candidates are counted as 2 skipped)"
make -s dupe-check

# tycho-grid: the second consumer of subscript, bounded[N]T and the deprecation
# marker -- the three features that had one real user each.
step "[4d/36] make grid-check  (tycho-grid: run identical over 2 runs and equal to the golden; the subscript as a place and an rvalue against literals with two independently-computed totals agreeing; the deprecation warning emitted with its text, NOT emitted for prose that merely mentions the marker, and emitted for a fn taken as a value; a fifth mark past bounded[4] exits non-zero naming the limit; all five subscript rules plus the flat 2-D once-per-parameter limit still refused; a bounded struct field still copies by value)"
make -s grid-check

# tycho-grade: the worked user of vector[N]T and swizzling that FRICTION 128's
# layout 4 found nowhere in the tree.
step "[4e/37] make grade-check  (tycho-grade: a gain/lift colour grade for TGA/BMP/QOI whose per-pixel multiply-add is one vector[4]f32 operation and whose BGRA<->RGBA reorder is a swizzle in the same register, with a packed TgaHeader read and written through from_bytes\$/to_bytes. Built under the substituted compiler and under ./tychoc; two runs identical in stdout and in the file written, stdout equal to the golden; two pixels worked out by hand in run.sh (a high clip, a low clip, a half-up rounding) read back from the output bytes; every output byte, header included, against a python3 oracle for a 32bpp bottom-left and a 24bpp top-left input; a tga->bmp->tga and tga->qoi->tga round trip through core:raster, which only matches if both swizzle directions agree; a truncated TGA and a non-numeric gain refused by name, writing nothing)"
make -s grade-check
fi

if [ "$LANE" = rest ]; then
step "[4/13] make conc  (spawn/parallel-for/channels: native + ASan + TSan vs goldens)"
make -s conc

step "[5/13] make ffi  (extern fn vs golden, ASan-clean, handle/injection bans)"
make -s ffi
fi

if [ "$LANE" = fuzz-main ]; then
    step "[6/13] make fuzz N=$N  (random programs: tychoc native -O2 vs tychoc ASan/UBSan)"
    python3 fuzz/run.py "$N"
    step "[6b/13] make fuzz-tsan N=$N  (the generated spawn/channel/parallel-for shapes under ThreadSanitizer; run.py only sees ASan)"
    make -s fuzz-tsan N="$N"
fi
if [ "$LANE" = fuzz-reject ]; then
    step "[7/13] make fuzz-reject N=$N  (malformed input: tychoc must fail closed)"
    python3 fuzz/run_reject.py "$N"
fi
if [ "$LANE" = fuzz-leak ]; then
    # Leak bugs surface fast, so cap this sequential lane at the nightly depth;
    # the release depth lifts the cap so `make ci-release` really runs >= 1000.
    LN="$N"
    if [ "${CI_RELEASE:-0}" != 1 ] && [ "$LN" -gt 150 ]; then LN=150; fi
    step "[8/13] make fuzz-leak N=$LN  (LeakSanitizer: arena / owner-0 leaks)"
    python3 fuzz/run_leak.py "$LN"
fi

if [ "$LANE" = rest ]; then
step "[10/13] bench-guard  (tree-alloc wall: tycho must beat C -- perf regression gate)"
sh bench/guard.sh

step "[10a/13] make bench-ab  (interleaved A/B vs BASE, default HEAD~1 or HEAD if dirty: no bench >5% slower beyond its own noise)"
make -s bench-ab

step "[11/13] make recursion  (deep input fails closed -- no stack-overflow DoS)"
make -s recursion

step "[12/13] make spec-check  (spec: Appendix A grammar == §3/§4 · Appendix E fixtures exist · runnable examples match their documented output)"
make -s spec-check

step "[12b/13] make docs-fences  (every fenced tycho block in docs/ that claims to be a whole program still compiles)"
make -s docs-fences
fi

step "[13/13] make check-links  (every relative Markdown link resolves to a real file; every provenance citation still resolves)"
make -s check-links
