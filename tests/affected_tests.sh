#!/bin/sh
# Tests for tools/affected-tests.sh: mappings, fallbacks, CLI errors, git diff
# inputs (add/delete/rename), determinism, JSON schema and command targets.
set -u
cd "$(dirname "$0")/.." || exit 2
TOOL=tools/affected-tests.sh
[ -f "$TOOL" ] || { echo "affected-tests: missing $TOOL" >&2; exit 2; }
T="${TMPDIR:-/tmp}/tycho-affected-tests.$$"
mkdir -p "$T/tmp" || exit 2
trap 'rm -rf "$T"' EXIT HUP INT TERM
export TMPDIR="$T/tmp"
fail=0
note() { echo "FAIL affected-tests: $*" >&2; fail=$((fail + 1)); }

git status --porcelain --untracked-files=all | LC_ALL=C sort > "$T/status.before"

expect_cmd() {   # desc, expected commands, args...
    _d=$1; _exp=$2; shift 2
    if ! out=$(sh "$TOOL" --commands "$@" 2>"$T/err"); then
        note "$_d: exited nonzero: $(cat "$T/err")"; return
    fi
    [ "$out" = "$_exp" ] || note "$_d: got [$out], expected [$_exp]"
}

expect_fail() {  # desc, args...
    _d=$1; shift
    if sh "$TOOL" "$@" >"$T/out" 2>"$T/err"; then
        note "$_d: unexpectedly succeeded"
    elif [ ! -s "$T/err" ]; then
        note "$_d: failed without an error message"
    fi
}

check_cmds_exist() {  # desc, file
    _d=$1
    while IFS= read -r cmd || [ -n "$cmd" ]; do
        [ -n "$cmd" ] || continue
        set -- $cmd
        case "$1" in
            sh|python3)
                [ "$#" -ge 2 ] || { note "$_d: short command: $cmd"; continue; }
                [ -f "$2" ] || note "$_d: missing script $2 in [$cmd]"
                shift 2
                for arg in "$@"; do
                    case "$arg" in -*) continue ;; /dev/null) continue ;; esac
                    case "$arg" in
                        */*|*.ty|*.out|*.sh|*.py)
                            [ -e "$arg" ] || note "$_d: missing file $arg in [$cmd]" ;;
                    esac
                done
                ;;
            make)
                [ "$#" -ge 3 ] && [ "$2" = -s ] || { note "$_d: unexpected make command: $cmd"; continue; }
                grep -q "^$3:" Makefile || note "$_d: missing make target $3 in [$cmd]"
                ;;
            *)
                note "$_d: unsupported command: $cmd"
                ;;
        esac
    done < "$2"
}

# --help and usage errors.
if ! sh "$TOOL" --help > "$T/help" 2>&1; then
    note "--help exited nonzero"
fi
grep -q 'tycho-affected-tests/v1' "$T/help" || note "--help does not name schema"
grep -q -- '--commands' "$T/help" || note "--help does not document --commands"
expect_fail "unknown option" --nope
expect_fail "missing --base arg" --base
expect_fail "missing --range arg" --range
expect_fail "bad base ref" --base no-such-ref-tycho-affected
expect_fail "bad range ref" --range no-such-ref-tycho-affected..HEAD
expect_fail "bad range end" --range HEAD..no-such-ref-tycho-affected
expect_fail "bad range format" --range HEAD
expect_fail "bad range triple dot" --range HEAD...HEAD
expect_fail "conflicting modes" --list --commands tests/prove_report.sh
expect_fail "no inputs" 
expect_fail "absolute path" /etc/passwd
expect_fail "parent traversal" ../outside
expect_fail "bad path chars" 'bad path'
expect_fail "double slash" tests//prove_report.sh

# Representative mappings.
expect_cmd "prove_report script" "sh tests/prove_report.sh" tests/prove_report.sh
expect_cmd "fixture audit_http" "sh tests/http_header_guard.sh" \
    tests/fixtures/audit_http_header_guard/main.ty
expect_cmd "fixture return_projection" "sh tests/return_projection.sh" \
    tests/fixtures/return_projection.src
expect_cmd "fixture scheme" "sh tools/tycho-scheme/run.sh" \
    tests/fixtures/scheme_layout_owner.src
expect_cmd "fixture db" "sh tools/tycho-db/run.sh" tests/fixtures/tycho_db_index_scale.src
expect_cmd "reject fixture lane" "sh compiler/run.sh
sh tests/run.sh" tests/reject/example_deleted.ty
expect_cmd "deleted top fixture" "sh compiler/run.sh
sh tests/run.sh" tests/deleted_fixture.ty
expect_cmd "tir lane" "sh tests/tir.sh" tests/tir/layout/main.ty
expect_cmd "conc lane" "sh compiler/run.sh
sh tests/conc/run.sh" tests/conc/reject/example.ty
expect_cmd "docs check" "make -s check-links
make -s docs-counts-check
make -s version-check" docs/architecture.md
expect_cmd "scripts check" "make -s check-links
make -s script-check
python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py" scripts/check_goldens.py
expect_cmd "bench local runner" "sh bench/corelib_fast/run.sh" bench/corelib_fast/main.ty
expect_cmd "bench top fixture" "sh bench/run.sh" bench/append.ty
expect_cmd "bench allocator" "python3 bench/allocator/directory.py
sh scripts/entrypoints.sh" bench/allocator/directory.py
expect_cmd "example runner" "sh examples/life/run.sh" examples/life/main.ty
expect_cmd "example top fixture" "sh tests/run.sh --one examples/hello.ty" examples/hello.ty
expect_cmd "tool runner" "sh tools/tycho-scheme/run.sh" tools/tycho-scheme/main.ty
expect_cmd "corelib package" "python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" corelib/strings/strings.ty
expect_cmd "corelib test golden" "python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" corelib/test/io.out
expect_cmd "pkg fixture" "sh compiler/run.sh
sh tests/run.sh --one tests/pkg/generic/main.ty pkg_generic tests/pkg/generic.out /dev/null" \
    tests/pkg/generic/main.ty
expect_cmd "full compiler fallback" "make -s test
python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" compiler/emit/emit.ty
expect_cmd "full runtime fallback" "make -s test
python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" runtime/tycho_rt.c
expect_cmd "full Makefile fallback" "make -s test
python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" Makefile
expect_cmd "unknown fallback" "make -s test
python3 scripts/check_corpus_counts.py
python3 scripts/check_goldens.py
sh compiler/run.sh
sh corelib/run.sh" unknown/blob.bin

out=$(sh "$TOOL" --list corelib/strings/strings.ty 2>"$T/err") || note "corelib --list failed"
printf '%s\n' "$out" | grep -qxF 'corelib/test/strings' \
    || note "corelib --list omits corelib/test/strings: [$out]"

# JSON schema, list/commands parity, and sorted/deduped output.
sh "$TOOL" --json tests/prove_report.sh corelib/io/io.ty tests/pkg/generic/main.ty \
    > "$T/union.json" 2>"$T/err" || note "union --json failed"
sh "$TOOL" --commands tests/pkg/generic/main.ty corelib/io/io.ty tests/prove_report.sh \
    > "$T/union.commands" 2>"$T/err" || note "union --commands failed"
sh "$TOOL" --list tests/pkg/generic/main.ty corelib/io/io.ty tests/prove_report.sh \
    > "$T/union.list" 2>"$T/err" || note "union --list failed"
python3 - "$T/union.json" "$T/union.commands" "$T/union.list" <<'PY' || fail=$((fail + 1))
import json, sys
j = json.load(open(sys.argv[1]))
assert j["schema"] == "tycho-affected-tests/v1", j
assert j["fallback"] is False, j
assert j["changed"] == sorted(set(j["changed"])), j["changed"]
selections = j["selections"]
assert [s["id"] for s in selections] == sorted(s["id"] for s in selections), selections
assert [s["id"] for s in selections] == ["corelib:io", "tests-pkg:generic", "tests/prove_report.sh"], selections
allcmds = sorted({c for s in selections for c in s["commands"]})
assert allcmds == j["commands"] == sorted(set(j["commands"])), (allcmds, j["commands"])
alltests = sorted({t for s in selections for t in s["tests"]})
assert open(sys.argv[2]).read().splitlines() == j["commands"], "commands mismatch"
assert open(sys.argv[3]).read().splitlines() == alltests, "list mismatch"
for s in selections:
    assert set(s) == {"id", "reason", "paths", "tests", "commands"}, s
    assert s["reason"], s
PY

# Fallback JSON shape.
sh "$TOOL" --json compiler/emit/emit.ty > "$T/fb.json" 2>"$T/err" || note "fallback --json failed"
python3 - "$T/fb.json" <<'PY' || fail=$((fail + 1))
import json, sys
j = json.load(open(sys.argv[1]))
assert j["fallback"] is True and len(j["selections"]) == 1, j
s = j["selections"][0]
assert s["id"] == "full" and s["reason"] and s["paths"] == ["compiler/emit/emit.ty"], s
assert j["commands"] == sorted(j["commands"]) and "sh compiler/run.sh" in j["commands"], j
assert "make -s test" in j["commands"], j
PY

# Determinism: reversed input and repeated runs are byte-identical.
sh "$TOOL" --json tests/prove_report.sh corelib/io/io.ty > "$T/d1.json" 2>"$T/err"
sh "$TOOL" --json corelib/io/io.ty tests/prove_report.sh > "$T/d2.json" 2>"$T/err"
cmp -s "$T/d1.json" "$T/d2.json" || note "json output depends on argument order"
sh "$TOOL" --commands tests/prove_report.sh corelib/io/io.ty > "$T/c1" 2>"$T/err"
sh "$TOOL" --commands tests/prove_report.sh corelib/io/io.ty > "$T/c2" 2>"$T/err"
cmp -s "$T/c1" "$T/c2" || note "commands output is not deterministic"
sh "$TOOL" tests/prove_report.sh corelib/io/io.ty > "$T/h1" 2>"$T/err"
sh "$TOOL" corelib/io/io.ty tests/prove_report.sh > "$T/h2" 2>"$T/err"
cmp -s "$T/h1" "$T/h2" || note "human output is not deterministic"

# Empty diff (explicit range and base in a temp repo).
sh "$TOOL" --range HEAD..HEAD --json > "$T/empty.json" 2>"$T/err" \
    || note "empty --range failed"
python3 - "$T/empty.json" <<'PY' || fail=$((fail + 1))
import json, sys
j = json.load(open(sys.argv[1]))
assert j == {"schema": "tycho-affected-tests/v1", "fallback": False,
             "changed": [], "selections": [], "commands": []}, j
PY

# Deletion, rename, addition through real git diff in a throwaway repo.
R="$T/repo"
mkdir -p "$R/tools" "$R/tests/pkg/demo" "$R/tests/fixtures" "$R/bench/foo" "$R/compiler"
cp "$TOOL" "$R/tools/affected-tests.sh"
: > "$R/tests/run.sh"
: > "$R/compiler/run.sh"
printf 'package main\n' > "$R/tests/old.ty"
: > "$R/tests/old.out"
printf 'package main\n' > "$R/tests/pkg/demo/main.ty"
: > "$R/tests/pkg/demo.out"
: > "$R/tests/fixtures/field_rebuild.src"
: > "$R/tests/field_rebuild.sh"
: > "$R/bench/foo/main.ty"
: > "$R/bench/foo/run.sh"
git -C "$R" init -q
git -C "$R" config user.email affected@example.invalid
git -C "$R" config user.name affected-test
git -C "$R" add -A
git -C "$R" commit -qm base
sh "$R/tools/affected-tests.sh" --range HEAD..HEAD --json > "$T/t.empty" 2>"$T/err" \
    || note "temp repo empty range failed"
sh "$R/tools/affected-tests.sh" --base HEAD --json > "$T/t.baseempty" 2>"$T/err" \
    || note "temp repo empty base failed"
cmp -s "$T/t.empty" "$T/t.baseempty" || note "empty range and base outputs differ"
git -C "$R" mv tests/old.ty tests/new.ty
git -C "$R" mv tests/old.out tests/new.out
git -C "$R" rm -q tests/pkg/demo/main.ty
git -C "$R" rm -q tests/pkg/demo.out
printf 'package main\n' > "$R/tests/added.ty"
git -C "$R" add tests/added.ty
git -C "$R" commit -qm change
sh "$R/tools/affected-tests.sh" --range HEAD~1..HEAD --json > "$T/t.diff" 2>"$T/err" \
    || note "temp repo range diff failed"
sh "$R/tools/affected-tests.sh" --base HEAD~1 --json > "$T/t.base" 2>"$T/err" \
    || note "temp repo base diff failed"
cmp -s "$T/t.diff" "$T/t.base" || note "range and base diff outputs differ"
python3 - "$T/t.diff" <<'PY' || fail=$((fail + 1))
import json, sys
j = json.load(open(sys.argv[1]))
assert j["fallback"] is False, j
assert j["changed"] == sorted([
    "tests/added.ty", "tests/new.out", "tests/new.ty",
    "tests/old.out", "tests/old.ty",
    "tests/pkg/demo.out", "tests/pkg/demo/main.ty"]), j["changed"]
cmds = "\n".join(j["commands"])
for gone in ("tests/old.ty", "tests/old.out",
             "tests/pkg/demo/main.ty", "tests/pkg/demo.out"):
    assert gone not in cmds, (gone, cmds)
assert "sh tests/run.sh --one tests/new.ty" in j["commands"], j["commands"]
assert "sh tests/run.sh --one tests/added.ty" in j["commands"], j["commands"]
assert "sh tests/run.sh" in j["commands"], j["commands"]
PY
[ -z "$(git -C "$R" status --porcelain)" ] || note "tool dirtied the temp repo"

# Every command in representative outputs points at an existing script/file,
# and an existing make target.
SAMPLES="tests/prove_report.sh tests/fixtures/audit_http_header_guard/main.ty
tests/fixtures/return_projection.src tests/fixtures/scheme_layout_owner.src
tests/fixtures/tycho_db_index_scale.src corelib/strings/strings.ty
corelib/test/io.out tests/pkg/generic/main.ty tests/reject/example_deleted.ty
tests/tir/layout/main.ty tests/conc/reject/example.ty docs/architecture.md
scripts/check_goldens.py bench/corelib_fast/main.ty bench/append.ty
bench/allocator/directory.py examples/life/main.ty examples/hello.ty
tools/tycho-scheme/main.ty Makefile unknown/blob.bin"
for s in $SAMPLES; do
    sh "$TOOL" --commands "$s" > "$T/cmds" 2>"$T/err" || { note "sample $s failed"; continue; }
    [ -s "$T/cmds" ] || note "sample $s selected no commands"
    check_cmds_exist "sample $s" "$T/cmds"
done

git status --porcelain --untracked-files=all | LC_ALL=C sort > "$T/status.after"
cmp -s "$T/status.before" "$T/status.after" || note "test polluted the repository status"

if [ "$fail" -ne 0 ]; then
    echo "affected-tests: FAILED ($fail)" >&2
    exit 1
fi
echo "affected-tests: ok (mappings, fallbacks, git diff add/delete/rename, errors, determinism, command targets, no repo pollution)"
