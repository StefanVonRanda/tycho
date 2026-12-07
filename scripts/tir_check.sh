#!/bin/sh
# The `--emit-tir` coverage ledger (FRICTION-free): which tests/*.ty programs
# the typed IR covers today, pinned BY NAME in tests/tir_covered.txt. Not a
# correctness gate -- a correctness bug fails make test; this lane exists so
# that widening the script subset can be measured and so that a widened subset
# cannot silently lose a program it used to lower.
#
# The pin is compared both ways: a lost file has a name, not just a count that
# moved by one. When a change really does cover a new program, add its name.
#
# The refusal census is printed every run, so the next increment picks its
# family from data instead of guessing.
set -u
cd "$(dirname "$0")/.." || exit 2

PIN=tests/tir_covered.txt
TC=./tychoc1
if [ ! -x "$TC" ]; then
    echo "tir-check: FAILED — $TC is not built (run: make tychoc1)"
    exit 2
fi
if [ ! -f "$PIN" ]; then
    echo "tir-check: FAILED — $PIN is missing"
    exit 2
fi

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

: >"$TMP/got"
: >"$TMP/reasons"
for f in tests/*.ty; do
    if "$TC" "$f" --emit-tir >/dev/null 2>"$TMP/err"; then
        basename "$f" >>"$TMP/got"
    else
        sed -n '1s/^[^ ]*: tir: //p' "$TMP/err" >>"$TMP/reasons"
    fi
done

sort "$PIN" >"$TMP/want"
sort "$TMP/got" >"$TMP/have"
have=$(wc -l <"$TMP/have")
total=$(ls tests/*.ty | wc -l)

echo "tir: $have of $total programs lower to the typed IR (pinned: $(wc -l <"$TMP/want"))"

echo "tir: top refusals"
sed 's/`[^`]*`/X/g' "$TMP/reasons" | sed "s/'[^']*'/Q/g" | sed 's/[0-9][0-9]*/N/g' |
    sort | uniq -c | sort -rn | head -12

rc=0
if [ -n "$(comm -23 "$TMP/want" "$TMP/have")" ]; then
    echo "tir: FAILED — these programs no longer lower:"
    comm -23 "$TMP/want" "$TMP/have" | sed 's/^/  - /'
    rc=1
fi
if [ -n "$(comm -13 "$TMP/want" "$TMP/have")" ]; then
    echo "tir: FAILED — these programs lower now and are not pinned:"
    comm -13 "$TMP/want" "$TMP/have" | sed 's/^/  + /'
    rc=1
fi
[ "$rc" = 0 ] && echo "tir-check: ok ($have pinned names, none lost, none new)"
exit $rc
