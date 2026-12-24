#!/bin/sh
# Conservative changed-path -> Tycho test/check selector.
# Schema: tycho-affected-tests/v1. Usage: --help.
set -u
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
SCHEMA='tycho-affected-tests/v1'

usage() {
    cat <<'EOF'
Usage: tools/affected-tests.sh [MODE] [--base REF] [--range A..B] [--] PATH...

Select the Tycho tests and checks affected by changed paths. Paths are
repo-relative; git modes add paths from git diff --no-renames, so both sides of
a rename are considered. With no path or git range this exits nonzero.

Modes (default: human-readable selections plus reasons):
  --list       print selected test/check ids, sorted and deduplicated
  --commands   print runnable shell commands, sorted and deduplicated
  --json       print a tycho-affected-tests/v1 JSON object
  --help       show this help

Git inputs:
  --base REF     union paths from `git diff REF` (working tree vs REF)
  --range A..B   union paths from `git diff A B`

Mapping (conservative; any unmapped or cross-cutting path selects full):
  compiler/, runtime/, bootstrap*, Makefile, surface.lock, corelib/tycho.h
                 -> full compiler/core/test fallback
  corelib/<pkg>/ or corelib/test/<pkg>* -> corelib runner + shared checks
  tests/<fixture> -> owning script/lane (or tests/run.sh --one for a fixture)
  tests/fixtures/* -> explicit owning test script; unknown fixture -> full
  docs/, *.md     -> link/citation, doc-count and version checks
  scripts/        -> script parse, link/citation, corpus and golden checks
  bench/          -> bench runner/entrypoint compile lane
  examples/       -> owning example runner or top-level tests/run.sh --one
  tools/          -> owning tool runner, test-fast, or entrypoint compile
  other/unknown   -> full compiler/core/test fallback

JSON schema tycho-affected-tests/v1:
  {schema, fallback, changed[], selections[{id, reason, paths[], tests[],
   commands[]}], commands[]}
EOF
}

die() { printf 'affected-tests: %s\n' "$*" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/tycho-affected.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

RAW="$TMP/raw"
: > "$RAW"
MODE=default
HAVE_INPUT=0
END_OPTS=0

while [ "$#" -gt 0 ]; do
    if [ "$END_OPTS" = 0 ]; then
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --list)
                [ "$MODE" = default ] || die "conflicting output modes"
                MODE=list
                shift
                continue
                ;;
            --commands)
                [ "$MODE" = default ] || die "conflicting output modes"
                MODE=commands
                shift
                continue
                ;;
            --json)
                [ "$MODE" = default ] || die "conflicting output modes"
                MODE=json
                shift
                continue
                ;;
            --base)
                [ "$#" -ge 2 ] || die "--base requires a git ref"
                ref=$2
                shift 2
                git rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1 \
                    || die "bad --base ref: $ref"
                diff_out=$(git diff --name-only --no-renames "$ref" --) \
                    || die "git diff failed for --base $ref"
                [ -n "$diff_out" ] && printf '%s\n' "$diff_out" >> "$RAW"
                HAVE_INPUT=1
                continue
                ;;
            --range)
                [ "$#" -ge 2 ] || die "--range requires A..B"
                rng=$2
                shift 2
                case "$rng" in *...*) die "bad --range (expected A..B): $rng" ;; esac
                case "$rng" in
                    *..*) a=${rng%%..*}; b=${rng#*..} ;;
                    *) die "bad --range (expected A..B): $rng" ;;
                esac
                [ -n "$a" ] && [ -n "$b" ] || die "bad --range (expected A..B): $rng"
                git rev-parse --verify --quiet "$a^{commit}" >/dev/null 2>&1 \
                    || die "bad --range start ref: $a"
                git rev-parse --verify --quiet "$b^{commit}" >/dev/null 2>&1 \
                    || die "bad --range end ref: $b"
                diff_out=$(git diff --name-only --no-renames "$a" "$b" --) \
                    || die "git diff failed for --range $rng"
                [ -n "$diff_out" ] && printf '%s\n' "$diff_out" >> "$RAW"
                HAVE_INPUT=1
                continue
                ;;
            --)
                END_OPTS=1
                shift
                continue
                ;;
            -?*)
                die "unknown option: $1 (try --help)"
                ;;
        esac
    fi
    printf '%s\n' "$1" >> "$RAW"
    HAVE_INPUT=1
    shift
done
[ "$HAVE_INPUT" = 1 ] || die "no changed paths or git range given (try --help)"

NORM="$TMP/norm"
: > "$NORM"
while IFS= read -r p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    while :; do case "$p" in ./*) p=${p#./} ;; *) break ;; esac; done
    while :; do case "$p" in */) p=${p%/} ;; *) break ;; esac; done
    [ -n "$p" ] || die "bad path: empty or root"
    case "$p" in /*) die "bad path (absolute): $p" ;; esac
    case "$p" in
        '..'|'../'*|*'/..'|*'/../'*|*'//'*) die "bad path (non-canonical): $p" ;;
    esac
    case "$p" in
        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/+@,-]*)
            die "bad path (unsupported character): $p"
            ;;
    esac
    printf '%s\n' "$p" >> "$NORM"
done < "$RAW"
LC_ALL=C sort -u "$NORM" > "$TMP/paths"

ROWS="$TMP/rows"
: > "$ROWS"
RID=''; RREASON=''; RTESTS=''; RCOMMANDS=''

set_row() { RID=$1; RREASON=$2; RTESTS=$3; RCOMMANDS=$4; }
emit_row() {
    printf '%s\t%s\t%s\t%s\t%s\n' "$RID" "$RREASON" "$1" "$RTESTS" "$RCOMMANDS" >> "$ROWS"
}
is_word() {
    case "$1" in
        ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*) return 1 ;;
    esac
    return 0
}

full_row() {
    set_row full "$1" \
        'compiler/run.sh|corelib/run.sh|scripts/check_corpus_counts.py|scripts/check_goldens.py|tests/run.sh|make:test' \
        'python3 scripts/check_corpus_counts.py|python3 scripts/check_goldens.py|sh compiler/run.sh|sh corelib/run.sh|make -s test'
    emit_row "$2"
}
docs_row() {
    set_row docs "$1" \
        'scripts/check_links.sh|scripts/check_doc_counts.py|scripts/check_version_status.py' \
        'make -s check-links|make -s docs-counts-check|make -s version-check'
    emit_row "$2"
}
scripts_row() {
    set_row scripts "$1" \
        'scripts/check_scripts.py|scripts/check_links.sh|scripts/check_corpus_counts.py|scripts/check_goldens.py' \
        'make -s script-check|make -s check-links|python3 scripts/check_corpus_counts.py|python3 scripts/check_goldens.py'
    emit_row "$2"
}
corelib_pkg_row() {
    pkg=$1; path=$2
    if [ -f "corelib/test/$pkg/main.ty" ]; then
        test_id="corelib/test/$pkg"
    else
        test_id="corelib/run.sh"
    fi
    set_row "corelib:$pkg" "corelib package $pkg -> corelib runner and shared checks" \
        "$test_id|scripts/check_corpus_counts.py|scripts/check_goldens.py|compiler/run.sh" \
        'sh corelib/run.sh|python3 scripts/check_corpus_counts.py|python3 scripts/check_goldens.py|sh compiler/run.sh'
    emit_row "$path"
}
fixture_row() {
    owner=$1; path=$2
    if [ -f "$owner" ]; then
        set_row "fixture:$owner" "fixture $path is owned by $owner" "$owner" "sh $owner"
        emit_row "$path"
    else
        full_row "fixture owner $owner is missing for $path" "$path"
    fi
}
one_fixture_row() {
    path=$1; stem=$2
    ty="tests/$stem.ty"
    if [ -f "$ty" ]; then
        cmd="sh tests/run.sh --one $ty"
        test_id="$ty"
    else
        cmd="sh tests/run.sh"
        test_id="tests/run.sh"
    fi
    case "$path" in
        *.ty)
            cmd="$cmd|sh compiler/run.sh"
            test_id="$test_id|compiler/run.sh"
            ;;
    esac
    set_row "tests-fixture:$stem" "fixture $path is owned by the tests/run.sh lane" \
        "$test_id" "$cmd"
    emit_row "$path"
}
pkg_test_row() {
    pkg=$1; path=$2
    entry="tests/pkg/$pkg/main.ty"
    if [ -f "$entry" ] && [ -f "tests/pkg/$pkg.out" ]; then
        stdin=/dev/null
        [ -f "tests/pkg/$pkg.in" ] && stdin="tests/pkg/$pkg.in"
        cmd="sh tests/run.sh --one $entry pkg_$pkg tests/pkg/$pkg.out $stdin"
        test_id="tests/pkg/$pkg"
    else
        cmd="sh tests/run.sh"
        test_id="tests/run.sh"
    fi
    set_row "tests-pkg:$pkg" "package fixture $pkg is owned by the tests/run.sh lane" \
        "$test_id|compiler/run.sh" "$cmd|sh compiler/run.sh"
    emit_row "$path"
}
compiler_fixture_row() {
    id=$1; reason=$2; path=$3
    set_row "$id" "$reason" 'tests/run.sh|compiler/run.sh' \
        'sh tests/run.sh|sh compiler/run.sh'
    emit_row "$path"
}

map_path() {
    p=$1
    case "$p" in
        *.md)
            docs_row "Markdown documentation change $p requires doc checks" "$p"
            return
            ;;
        docs/*)
            docs_row "documentation change $p requires doc checks" "$p"
            return
            ;;
        tools/affected-tests.sh)
            set_row 'tests/affected-tests.sh' 'affected-test selector and its test' \
                'tests/affected_tests.sh|scripts/check_scripts.py' \
                'sh tests/affected_tests.sh|python3 scripts/check_scripts.py'
            emit_row "$p"
            return
            ;;
        compiler/*|runtime/*|bootstrap/*|bootstrap-tychoc|tychoc|tychoc1|Makefile|surface.lock|corelib/tycho.h)
            full_row "compiler, runtime, build or cross-cutting change requires full fallback: $p" "$p"
            return
            ;;
        corelib/run.sh)
            set_row 'corelib-suite' 'corelib runner and shared checks' \
                'corelib/run.sh|scripts/check_corpus_counts.py|scripts/check_goldens.py|compiler/run.sh' \
                'sh corelib/run.sh|python3 scripts/check_corpus_counts.py|python3 scripts/check_goldens.py|sh compiler/run.sh'
            emit_row "$p"
            return
            ;;
        corelib/*)
            rel=${p#corelib/}
            case "$rel" in
                test/*)
                    r2=${rel#test/}
                    case "$r2" in
                        */*) pkg=${r2%%/*} ;;
                        *.out.win) pkg=${r2%.out.win} ;;
                        *.out) pkg=${r2%.out} ;;
                        *) pkg=$r2 ;;
                    esac
                    if is_word "$pkg"; then
                        corelib_pkg_row "$pkg" "$p"
                    else
                        full_row "unmapped corelib test path: $p" "$p"
                    fi
                    return
                    ;;
                *)
                    pkg=${rel%%/*}
                    if is_word "$pkg"; then
                        corelib_pkg_row "$pkg" "$p"
                    else
                        full_row "unmapped corelib path: $p" "$p"
                    fi
                    return
                    ;;
            esac
            ;;
        tests/fixtures/*)
            case "$p" in
                tests/fixtures/audit_http_header_guard/*)
                    fixture_row tests/http_header_guard.sh "$p"; return ;;
                tests/fixtures/audit_regex_group_large/*|tests/fixtures/audit_regex_subject_limit/*)
                    fixture_row tests/audit_runtime_guards.sh "$p"; return ;;
                tests/fixtures/compiler_program_storage.src)
                    fixture_row tests/compiler_storage.sh "$p"; return ;;
                tests/fixtures/enum_recycle_size.src)
                    fixture_row tests/enum_recycle_size.sh "$p"; return ;;
                tests/fixtures/field_rebuild.src)
                    fixture_row tests/field_rebuild.sh "$p"; return ;;
                tests/fixtures/return_projection.src)
                    fixture_row tests/return_projection.sh "$p"; return ;;
                tests/fixtures/scheme_globals_ready.src|tests/fixtures/scheme_layout_owner.src)
                    fixture_row tools/tycho-scheme/run.sh "$p"; return ;;
                tests/fixtures/tycho_db_index_scale.src)
                    fixture_row tools/tycho-db/run.sh "$p"; return ;;
                *)
                    full_row "unmapped fixture $p requires full fallback" "$p"; return ;;
            esac
            ;;
        tests/pkg/*)
            rel=${p#tests/pkg/}
            case "$rel" in
                */*) pkg=${rel%%/*} ;;
                *.out.win) pkg=${rel%.out.win} ;;
                *.out) pkg=${rel%.out} ;;
                *.in) pkg=${rel%.in} ;;
                *) pkg=$rel ;;
            esac
            if is_word "$pkg"; then
                pkg_test_row "$pkg" "$p"
            else
                full_row "unmapped tests/pkg path: $p" "$p"
            fi
            return
            ;;
        tests/reject/*)
            compiler_fixture_row tests-reject "compiler-owned reject fixture $p" "$p"; return ;;
        tests/diag/*)
            compiler_fixture_row tests-diag "compiler-owned diagnostic fixture $p" "$p"; return ;;
        tests/abort/*)
            compiler_fixture_row tests-abort "compiler-owned abort fixture $p" "$p"; return ;;
        tests/warn/*)
            compiler_fixture_row tests-warn "compiler-owned warning fixture $p" "$p"; return ;;
        tests/conc/*)
            set_row tests-conc "conc fixtures $p are owned by tests/conc/run.sh and compiler verdicts" \
                'tests/conc/run.sh|compiler/run.sh' \
                'sh tests/conc/run.sh|sh compiler/run.sh'
            emit_row "$p"; return ;;
        tests/ffi/*)
            set_row tests-ffi "FFI fixtures $p are owned by tests/ffi/run.sh and compiler verdicts" \
                'tests/ffi/run.sh|compiler/run.sh' \
                'sh tests/ffi/run.sh|sh compiler/run.sh'
            emit_row "$p"; return ;;
        tests/tir/*)
            set_row tests-tir "typed-IR fixture $p is owned by tests/tir.sh" \
                'tests/tir.sh' 'sh tests/tir.sh'
            emit_row "$p"; return ;;
        tests/rtparity/*)
            set_row tests-rtparity "runtime parity fixture $p is owned by tests/rtparity/run.py" \
                'tests/rtparity/run.py|scripts/check_corpus_counts.py' \
                'python3 tests/rtparity/run.py|python3 scripts/check_corpus_counts.py'
            emit_row "$p"; return ;;
        tests/copy_lint/*)
            set_row tests-copy-lint "copy-lint fixture $p is owned by tests/copy_lint.sh" \
                'tests/copy_lint.sh' 'sh tests/copy_lint.sh'
            emit_row "$p"; return ;;
        tests/copy_report/*)
            set_row tests-copy-report "copy-report fixture $p is owned by tests/copy_lint.sh and scripts/copy_report_check.sh" \
                'tests/copy_lint.sh|scripts/copy_report_check.sh' \
                'sh tests/copy_lint.sh|sh scripts/copy_report_check.sh'
            emit_row "$p"; return ;;
        tests/bounds_report/*)
            set_row tests-bounds-report "bounds-report fixture $p is owned by scripts/bounds_report_check.sh" \
                'scripts/bounds_report_check.sh' 'sh scripts/bounds_report_check.sh'
            emit_row "$p"; return ;;
        tests/result_expect/*)
            set_row tests-result-expect "result-expect fixture $p is owned by tests/result_expect.sh" \
                'tests/result_expect.sh' 'sh tests/result_expect.sh'
            emit_row "$p"; return ;;
        tests/recursion/*)
            set_row tests-recursion "recursion fixture $p is owned by tests/recursion/run.sh" \
                'tests/recursion/run.sh' 'sh tests/recursion/run.sh'
            emit_row "$p"; return ;;
        tests/freestanding/*)
            set_row tests-freestanding "freestanding fixture $p is owned by tests/freestanding/run.sh" \
                'tests/freestanding/run.sh' 'sh tests/freestanding/run.sh'
            emit_row "$p"; return ;;
        tests/data/strbytes.bin)
            one_fixture_row "$p" strbytes; return ;;
        tests/data/*)
            full_row "unmapped tests/data path: $p" "$p"; return ;;
        tests/iobuiltins.dir/*)
            one_fixture_row "$p" iobuiltins; return ;;
        tests/run.sh)
            set_row tests-run 'tests/run.sh runner' 'tests/run.sh' 'sh tests/run.sh'
            emit_row "$p"; return ;;
        tests/*)
            rel=${p#tests/}
            case "$rel" in
                */*)
                    full_row "unmapped tests path: $p" "$p"; return ;;
                *.sh)
                    if [ -f "$p" ]; then
                        set_row "tests/$rel" "test script $p" "$p" "sh $p"
                        emit_row "$p"
                    else
                        full_row "deleted or unmapped test script: $p" "$p"
                    fi
                    return
                    ;;
                *.ty|*.out|*.out.win|*.in)
                    stem=$rel
                    case "$stem" in
                        *.out.win) stem=${stem%.out.win} ;;
                        *.out) stem=${stem%.out} ;;
                        *.in) stem=${stem%.in} ;;
                        *.ty) stem=${stem%.ty} ;;
                    esac
                    if is_word "$stem"; then
                        one_fixture_row "$p" "$stem"
                    else
                        full_row "unmapped test fixture path: $p" "$p"
                    fi
                    return
                    ;;
                *)
                    full_row "unmapped tests path: $p" "$p"; return ;;
            esac
            ;;
        scripts/*)
            scripts_row "script change $p requires doc/script checks" "$p"
            return
            ;;
        examples/*)
            rel=${p#examples/}
            case "$rel" in
                corelib/*)
                    if [ -f examples/corelib/run.sh ]; then
                        set_row examples-corelib 'corelib examples owned by examples/corelib/run.sh' \
                            'examples/corelib/run.sh' 'sh examples/corelib/run.sh'
                        emit_row "$p"
                    else
                        full_row "examples/corelib runner missing for $p" "$p"
                    fi
                    return
                    ;;
            esac
            d=$(dirname "$p")
            owner=''
            while :; do
                case "$d" in examples|.) break ;; esac
                if [ -f "$d/run.sh" ]; then owner="$d/run.sh"; break; fi
                nd=$(dirname "$d")
                [ "$nd" = "$d" ] && break
                d=$nd
            done
            if [ -n "$owner" ]; then
                set_row "examples:$owner" "example workspace $p is owned by $owner" \
                    "$owner" "sh $owner"
                emit_row "$p"
                return
            fi
            case "$rel" in
                */*)
                    full_row "unmapped examples path: $p" "$p"; return ;;
                *.ty)
                    if [ -f "$p" ]; then
                        set_row "examples-fixture:$rel" "top-level example $p is run by tests/run.sh --one" \
                            "$p" "sh tests/run.sh --one $p"
                    else
                        set_row "examples-fixture:$rel" "deleted top-level example $p falls back to tests/run.sh" \
                            'tests/run.sh' 'sh tests/run.sh'
                    fi
                    emit_row "$p"; return ;;
                *)
                    full_row "unmapped examples path: $p" "$p"; return ;;
            esac
            ;;
        tools/*)
            rel=${p#tools/}
            case "$rel" in
                tychofmt.ty|lsp.ty|lsp_shim.c|tycho.ty|tycho_shim.c)
                    set_row tools-build "toolchain source $p is covered by scripts/tools_check.sh" \
                        'scripts/tools_check.sh' 'sh scripts/tools_check.sh'
                    emit_row "$p"; return ;;
                prunner/*)
                    set_row tools-prunner 'prunner fixture runner' 'make:test-fast' 'make -s test-fast'
                    emit_row "$p"; return ;;
                */*)
                    tool=${rel%%/*}
                    if [ -f "tools/$tool/run.sh" ]; then
                        set_row "tools:$tool" "tool fixture $p is owned by tools/$tool/run.sh" \
                            "tools/$tool/run.sh" "sh tools/$tool/run.sh"
                        emit_row "$p"; return
                    fi
                    case "$p" in
                        *.ty)
                            set_row "tools:$tool" "tool source $p is covered by entrypoint compilation" \
                                'scripts/entrypoints.sh' 'sh scripts/entrypoints.sh'
                            emit_row "$p"; return ;;
                    esac
                    full_row "unmapped tools path: $p" "$p"; return
                    ;;
                *)
                    full_row "unmapped tools path: $p" "$p"; return ;;
            esac
            ;;
        bench/*)
            rel=${p#bench/}
            case "$rel" in
                */*)
                    sub=${rel%%/*}
                    if [ -f "bench/$sub/run.sh" ]; then
                        set_row "bench:$sub" "bench fixture $p is owned by bench/$sub/run.sh" \
                            "bench/$sub/run.sh" "sh bench/$sub/run.sh"
                        emit_row "$p"; return
                    fi
                    case "$sub" in
                        allocator)
                            set_row bench-allocator "allocator bench fixture $p is covered by its directory check and entrypoint compile" \
                                'bench/allocator/directory.py|scripts/entrypoints.sh' \
                                'python3 bench/allocator/directory.py|sh scripts/entrypoints.sh'
                            emit_row "$p"; return ;;
                        *)
                            set_row "bench:$sub" "bench fixture $p without a local runner is covered by entrypoint compilation" \
                                'scripts/entrypoints.sh' 'sh scripts/entrypoints.sh'
                            emit_row "$p"; return ;;
                    esac
                    ;;
                run.sh|*.ty|*.c|*.h)
                    set_row bench-run 'bench harness fixture owned by bench/run.sh' \
                        'bench/run.sh' 'sh bench/run.sh'
                    emit_row "$p"; return ;;
                *.sh)
                    if [ -f "$p" ]; then
                        set_row "bench:$rel" "bench script $p" "$p" "sh $p"
                        emit_row "$p"
                    else
                        full_row "deleted or unmapped bench script: $p" "$p"
                    fi
                    return ;;
                *.py)
                    if [ -f "$p" ]; then
                        set_row "bench:$rel" "bench script $p" "$p" "python3 $p"
                        emit_row "$p"
                    else
                        full_row "deleted or unmapped bench script: $p" "$p"
                    fi
                    return ;;
                *)
                    full_row "unmapped bench path: $p" "$p"; return ;;
            esac
            ;;
        server/*)
            set_row server 'server fixture or source is owned by server/run.sh' \
                'server/run.sh' 'sh server/run.sh'
            emit_row "$p"; return ;;
        editors/*)
            set_row editors 'editor grammar/configuration is covered by scripts/editors_check.sh' \
                'scripts/editors_check.sh' 'sh scripts/editors_check.sh'
            emit_row "$p"; return ;;
        fuzz/*)
            set_row fuzz 'fuzz corpus/harness is covered by make fuzz-quick' \
                'make:fuzz-quick' 'make -s fuzz-quick'
            emit_row "$p"; return ;;
        *)
            full_row "unmapped or cross-cutting path: $p" "$p"; return ;;
    esac
}

while IFS= read -r p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    map_path "$p"
done < "$TMP/paths"

SELROWS="$TMP/selrows"
if awk -F '\t' '$1=="full"{f=1} END{exit f?0:1}' "$ROWS"; then
    awk -F '\t' '$1=="full"' "$ROWS" > "$SELROWS"
    FALLBACK=yes
else
    cp "$ROWS" "$SELROWS"
    FALLBACK=no
fi

IDS="$TMP/ids"
cut -f1 "$SELROWS" | LC_ALL=C sort -u > "$IDS"
COUNT=0
: > "$TMP/order"
: > "$TMP/alltests"
: > "$TMP/allcmds"
while IFS= read -r id || [ -n "$id" ]; do
    [ -n "$id" ] || continue
    COUNT=$((COUNT + 1))
    d="$TMP/s$COUNT"
    mkdir -p "$d"
    printf '%s\n' "$id" > "$d/id"
    awk -F '\t' -v id="$id" '$1==id{print $2}' "$SELROWS" | LC_ALL=C sort -u > "$d/reasons"
    awk -F '\t' -v id="$id" '$1==id{print $3}' "$SELROWS" | LC_ALL=C sort -u > "$d/paths"
    awk -F '\t' -v id="$id" '$1==id{print $4}' "$SELROWS" | tr '|' '\n' | sed '/^$/d' | LC_ALL=C sort -u > "$d/tests"
    awk -F '\t' -v id="$id" '$1==id{print $5}' "$SELROWS" | tr '|' '\n' | sed '/^$/d' | LC_ALL=C sort -u > "$d/cmds"
    cat "$d/tests" >> "$TMP/alltests"
    cat "$d/cmds" >> "$TMP/allcmds"
    printf '%s\n' "$COUNT" >> "$TMP/order"
done < "$IDS"
LC_ALL=C sort -u "$TMP/alltests" -o "$TMP/alltests"
LC_ALL=C sort -u "$TMP/allcmds" -o "$TMP/allcmds"

join_reasons() {
    awk '{printf "%s%s", sep, $0; sep="; "} END{print ""}' "$1"
}
join_space() {
    awk '{printf "%s%s", sep, $0; sep=" "} END{print ""}' "$1"
}
json_arr() {
    first=1
    printf '['
    while IFS= read -r x || [ -n "$x" ]; do
        [ -n "$x" ] || continue
        if [ "$first" = 1 ]; then first=0; else printf ', '; fi
        printf '"%s"' "$x"
    done < "$1"
    printf ']'
}

case "$MODE" in
    list)
        while IFS= read -r x || [ -n "$x" ]; do
            [ -n "$x" ] && printf '%s\n' "$x"
        done < "$TMP/alltests"
        ;;
    commands)
        while IFS= read -r x || [ -n "$x" ]; do
            [ -n "$x" ] && printf '%s\n' "$x"
        done < "$TMP/allcmds"
        ;;
    json)
        printf '{\n'
        printf '  "schema": "%s",\n' "$SCHEMA"
        if [ "$FALLBACK" = yes ]; then
            printf '  "fallback": true,\n'
        else
            printf '  "fallback": false,\n'
        fi
        printf '  "changed": '
        json_arr "$TMP/paths"
        printf ',\n'
        if [ -s "$TMP/order" ]; then
            printf '  "selections": [\n'
            nsel=0
            for n in $(cat "$TMP/order"); do
                d="$TMP/s$n"
                nsel=$((nsel + 1))
                if [ "$nsel" -gt 1 ]; then printf ',\n'; fi
                printf '    {\n'
                printf '      "id": "%s",\n' "$(cat "$d/id")"
                printf '      "reason": "%s",\n' "$(join_reasons "$d/reasons")"
                printf '      "paths": '
                json_arr "$d/paths"
                printf ',\n'
                printf '      "tests": '
                json_arr "$d/tests"
                printf ',\n'
                printf '      "commands": '
                json_arr "$d/cmds"
                printf '\n    }'
            done
            printf '\n  ],\n'
        else
            printf '  "selections": [],\n'
        fi
        printf '  "commands": '
        json_arr "$TMP/allcmds"
        printf '\n}\n'
        ;;
    *)
        printf 'schema: %s\n' "$SCHEMA"
        if [ "$FALLBACK" = yes ]; then
            printf 'fallback: yes\n'
        else
            printf 'fallback: no\n'
        fi
        printf 'changed: %s\n' "$(wc -l < "$TMP/paths" | tr -d ' ')"
        while IFS= read -r p || [ -n "$p" ]; do
            [ -n "$p" ] && printf '  %s\n' "$p"
        done < "$TMP/paths"
        printf 'selections:\n'
        for n in $(cat "$TMP/order"); do
            d="$TMP/s$n"
            printf '  %s: %s\n' "$(cat "$d/id")" "$(join_reasons "$d/reasons")"
            printf '    paths: %s\n' "$(join_space "$d/paths")"
            printf '    tests: %s\n' "$(join_space "$d/tests")"
            printf '    commands: %s\n' "$(join_space "$d/cmds")"
        done
        printf 'commands:\n'
        while IFS= read -r c || [ -n "$c" ]; do
            [ -n "$c" ] && printf '  %s\n' "$c"
        done < "$TMP/allcmds"
        ;;
esac
