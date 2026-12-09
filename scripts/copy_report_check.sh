#!/bin/sh
# Annotation check for `tychoc --copy-report`.
#
# Each fixture line carrying `# copy: <kind>` must report that kind, and any
# unannotated reported line fails too.
#
# usage: scripts/copy_report_check.sh [compiler] [fixture]
set -eu
tc=${1:-./tychoc1}
fx=${2:-tests/copy_report/main.ty}
want=$(grep -nE '# copy: (copy|move|borrow|recycle|append-inplace)' "$fx" |
    sed -E 's/^([0-9]+):.*# copy: (copy|move|borrow|recycle|append-inplace).*/\1 \2/' | sort -u)
got=$("$tc" --copy-report "$fx" | grep "^  $fx:" |
    sed "s|^  $fx:\([0-9]*\): \([a-z-]*\).*|\1 \2|" | sort -u)
if [ "$want" != "$got" ]; then
    echo "copy-report: $fx disagrees with its annotations"
    echo "--- want (line verdict)"; echo "$want"
    echo "--- got"; echo "$got"
    exit 1
fi
echo "copy-report: $fx OK ($(echo "$want" | wc -l | tr -d ' ') annotated sites)"
