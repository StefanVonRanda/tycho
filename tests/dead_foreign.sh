#!/bin/sh
# FRICTION 269: "is never called" is reported only inside the entry's
# project (the nearest directory above it with .git). A package imported from
# another project is not this build's to act on; the project's own dead
# function still is; with no .git above, every file counts, as before.
set -eu
cd "$(dirname "$0")/.."
TC="$PWD/tychoc"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/app/.git" "$T/app/src/util" "$T/other/lib"
printf 'package main\nimport "../../other/lib"\nimport "./util"\n\nfn main():\n    println(str(lib.used() + util.used()))\n' > "$T/app/src/main.ty"
printf 'package util\n\nfn used() -> int:\n    return 1\n\nfn mine_unused() -> int:\n    return 2\n' > "$T/app/src/util/util.ty"
printf 'package lib\n\nfn used() -> int:\n    return 1\n\nfn theirs_unused() -> int:\n    return 2\n' > "$T/other/lib/lib.ty"
(cd "$T/app/src" && "$TC" main.ty -o "$T/a" > "$T/a.log" 2>&1)
grep -q "'mine_unused' is never called" "$T/a.log" || { echo "dead-foreign: the project's own dead function was not reported"; cat "$T/a.log"; exit 1; }
if grep -q "'theirs_unused'" "$T/a.log"; then echo "dead-foreign: another project's dead function was reported"; cat "$T/a.log"; exit 1; fi
rmdir "$T/app/.git"
(cd "$T/app/src" && "$TC" main.ty -o "$T/b" > "$T/b.log" 2>&1)
grep -q "'theirs_unused' is never called" "$T/b.log" || { echo "dead-foreign: with no project root every file should count"; cat "$T/b.log"; exit 1; }
echo "dead-foreign: never-called reported in the project, not in another one imported; everything without a .git"
