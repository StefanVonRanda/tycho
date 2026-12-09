set -u
cd "$(dirname "$0")/../.." || exit 2                  # repo root
TYCHOC="${TYCHOC:-./tychoc1}"
[ -x "$TYCHOC" ] || { echo "no ./tychoc -- run 'make' first"; exit 2; }
D=tools/tycho-debug
T="$(mktemp -d)"; trap 'rm -rf "$T"; pkill -f "interpreter=mi2 --args /tmp/.tycho_dbg_" 2>/dev/null' EXIT
fail=0
skipped=0

command -v gdb >/dev/null 2>&1 || { echo "SKIP: gdb not on PATH -- tycho-debug lane skipped"; exit 0; }

"$TYCHOC" "$D/main.ty" --shim "$D/debug_shim.c" -o "$T/td" >"$T/build.log" 2>&1 \
    || { echo "FAIL (tool build)"; cat "$T/build.log"; exit 2; }
TD="$T/td"
PWD_ROOT="$PWD"

# the fixture: assignments with known values, then a loop, then output
FIX="$T/fix"
mkdir -p "$FIX"
cat > "$FIX/prog.ty" <<'EOF'
fn main():
    x := 41
    y := x + 1
    total := 0
    i := 0
    for i < 3:
        total = total + i
        i = i + 1
    println(str(y))
    println(str(total))
EOF
# an infinite loop, for the Ctrl-C leg
cat > "$FIX/slow.ty" <<'EOF'
fn main():
    i := 0
    for true:
        i = i + 1
EOF
# a package build: the breakpoint and the listing must follow the owning file
mkdir -p "$FIX/pkg/lib"
cat > "$FIX/pkg/main.ty" <<'EOF'
package main
import "./lib"
fn main():
    println(lib.hi(1))
EOF
cat > "$FIX/pkg/lib/lib.ty" <<'EOF'
package lib
fn hi(x: int) -> string:
    y := x + 1
    return "v" + str(y)
EOF

# [1] the core loop: breakpoint set + hit on the right source line, locals
# under stripped C names (h_x -> x), print, step, clean quit (exit 0)
out=$(printf 'b 4\nr\nloc\np h_x\nn\nq\n' | TYCHOC="$PWD/tychoc" "$TD" "$FIX/prog.ty" 2>&1); rc=$?
ok=1
echo "$out" | grep -q 'breakpoint 1 at prog.ty:4'   || { echo "  no breakpoint set"; ok=0; }
echo "$out" | grep -q '\[breakpoint 1 hit\]'        || { echo "  breakpoint not hit"; ok=0; }
echo "$out" | grep -q 'at prog.ty:4  (main)'        || { echo "  wrong stop location"; ok=0; }
echo "$out" | grep -q '  x = 41'                    || { echo "  local x missing/wrong"; ok=0; }
echo "$out" | grep -q '  y = 42'                    || { echo "  local y missing/wrong"; ok=0; }
echo "$out" | grep -q '^tycho-debug> 41$'                        || { echo "  print h_x wrong"; ok=0; }
echo "$out" | grep -q '\[stepped\]'                 || { echo "  step not reported"; ok=0; }
echo "$out" | grep -q 'at prog.ty:5  (main)'        || { echo "  step landed wrong"; ok=0; }
[ "$rc" -eq 0 ] || { echo "  session exit $rc"; ok=0; }
if [ "$ok" -eq 1 ]; then echo "  [1] scripted session: break/run/locals/print/step/quit ok"
else echo "FAIL [1] scripted session"; echo "$out" | sed 's/^/    /' | head -25; fail=1; fi

# [2] -b pre-set breakpoints do the same without typing `b`
out=$(printf 'r\nq\n' | TYCHOC="$PWD/tychoc" "$TD" -b 4 "$FIX/prog.ty" 2>&1); rc=$?
if echo "$out" | grep -q 'breakpoint 1 at prog.ty:4' && echo "$out" | grep -q '\[breakpoint 1 hit\]' && [ "$rc" -eq 0 ]; then
    echo "  [2] -b flag: pre-set breakpoint ok"
else echo "FAIL [2] -b flag"; echo "$out" | sed 's/^/    /' | head -15; fail=1; fi

# [3] a run to completion (no breakpoint) reports the exit and the program's
# own output survives (@ records: "42" and "3")
out=$(printf 'r\nq\n' | TYCHOC="$PWD/tychoc" "$TD" "$FIX/prog.ty" 2>&1); rc=$?
if echo "$out" | grep -q '\[program exited normally\]' && echo "$out" | grep -q '^42$' \
   && echo "$out" | grep -q '^3$' && [ "$rc" -eq 0 ]; then
    echo "  [3] run to completion: exit + program output ok"
else echo "FAIL [3] run to completion"; echo "$out" | sed 's/^/    /' | head -15; fail=1; fi

# [4] Ctrl-C interrupts a RUNNING program: SIGINT to the tool must become a
# stop (the shim forwards it to the inferior; gdb reports *stopped SIGINT),
# after which the session still answers commands and quits cleanly
if [ "$(uname -s | grep -ciE 'MSYS|MINGW|CYGWIN')" -ne 0 ]; then
  skipped=1
  echo "  [4] SKIP Ctrl-C interrupt on Windows: no SIGINT-to-inferior (tools/tycho-debug/debug_shim.c@dbgx_kill)"
  echo "      -- the console handler runs on a new thread and a blocked pipe read has no EINTR to wake it;"
  echo "      the flag is set but unread until the next command. \`q\` still quits. Measured: gdb reports the"
  echo "      SIGINT itself, the tool never prints [stopped by SIGINT]."
else
printf 'r\nq\n' | TYCHOC="$PWD/tychoc" "$TD" "$FIX/slow.ty" >"$T/int.out" 2>&1 &
TPID=$!
sleep 5
kill -INT "$TPID" 2>/dev/null
i=0
while kill -0 "$TPID" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 0.25; i=$((i + 1)); done
if kill -0 "$TPID" 2>/dev/null; then
    echo "FAIL [4] interrupt: debugger still alive after Ctrl-C"; kill -9 "$TPID" 2>/dev/null; fail=1
else
    wait "$TPID"; rc=$?
    if grep -q '\[stopped by SIGINT\]' "$T/int.out" && [ "$rc" -eq 0 ]; then
        echo "  [4] Ctrl-C interrupt: stop reported, clean exit"
    else echo "FAIL [4] interrupt"; grep -v "libthread\|host lib" "$T/int.out" | sed 's/^/    /' | head -15; fail=1; fi
fi
fi

# [5] fail-closed refusals: missing file and a breakpoint on a non-code line
# (error, session continues)
"$TD" "$FIX/nope.ty" >"$T/e1.out" 2>&1; rc1=$?
out=$(printf 'b 999\nr\nq\n' | TYCHOC="$PWD/tychoc" "$TD" "$FIX/prog.ty" 2>&1); rc3=$?
if [ "$rc1" -ne 0 ] && grep -q 'no such file' "$T/e1.out" \
   && echo "$out" | grep -Eq 'No compiled code for line 999|No line 999 in file' && [ "$rc3" -eq 0 ]; then
    echo "  [5] fail-closed: missing file / bad line ok"
else echo "FAIL [5] fail-closed"; cat "$T/e1.out" | sed 's/^/    /'; echo "$out" | sed 's/^/    /' | head -8; fail=1; fi

# [6] the `tycho debug` dispatcher command: build the driver, hand a session
# through it (TYCHODEBUG points at the lane's own tool binary)
"$TYCHOC" tools/tycho.ty --shim tools/tycho_shim.c -o "$T/tycho" >"$T/tycho.log" 2>&1 \
    || { echo "FAIL [6] tycho driver build"; cat "$T/tycho.log"; fail=1; }
out=$(printf 'b 4\nr\nq\n' | TYCHODEBUG="$TD" TYCHOC="$PWD/tychoc" "$T/tycho" debug "$FIX/prog.ty" 2>&1); rc=$?
if echo "$out" | grep -q 'breakpoint 1 at prog.ty:4' && echo "$out" | grep -q '\[breakpoint 1 hit\]' \
   && [ "$rc" -eq 0 ]; then
    echo "  [6] tycho debug wrapper ok"
else echo "FAIL [6] tycho debug wrapper"; echo "$out" | sed 's/^/    /' | head -15; fail=1; fi

# [7] which tychoc it runs. Every leg above pins TYCHOC explicitly, so all six
# exercise rung 1 and NONE can see the other two -- `./tycho-debug f.ty` in a
# checkout died with `sh: 1: tychoc: not found` while ./tychoc sat beside it,
# and this lane was green throughout. The rule is TYCHOC, then a tychoc beside
# this binary, then PATH; each rung gets a leg, and [7b] is the one that matters
# because a fallback outranking an explicit override is worse than the bug.
mkdir -p "$T/beside" "$T/elsewhere"
cp "$TD" "$T/beside/tycho-debug"; cp "$PWD/tychoc" "$T/beside/tychoc"
cp -r "$PWD/runtime" "$T/beside/"
cp "$TD" "$T/elsewhere/tycho-debug"
export TYCHO_CORELIB="$PWD/corelib"
a=$(printf 'b 4\nr\nq\n' | (cd "$T/beside" && env -u TYCHOC PATH=/usr/bin:/bin ./tycho-debug "$FIX/prog.ty") 2>&1)
b=$(printf 'q\n' | env TYCHOC=/nonexistent/tychoc "$TD" "$FIX/prog.ty" 2>&1)
c=$(printf 'b 4\nr\nq\n' | (cd "$T/elsewhere" && env -u TYCHOC PATH="$PWD_ROOT:/usr/bin:/bin" ./tycho-debug "$FIX/prog.ty") 2>&1)
if echo "$a" | grep -q '\[breakpoint 1 hit\]' \
   && echo "$b" | grep -q 'compile failed' \
   && echo "$c" | grep -q '\[breakpoint 1 hit\]'; then
    echo "  [7] tychoc lookup: beside-the-binary, TYCHOC override, PATH -- all three"
else
    echo "FAIL [7] tychoc lookup"
    echo "$a" | sed 's/^/    a /' | head -4; echo "$b" | sed 's/^/    b /' | head -3
    echo "$c" | sed 's/^/    c /' | head -4; fail=1
fi
unset TYCHO_CORELIB

# [8] a package build: break in the library, list the library, and display the
# function as package.name rather than the mangled C spelling.
out=$(printf 'b %s:4\nr\nl\nq\n' "$FIX/pkg/lib/lib.ty" | TYCHOC="$PWD/tychoc" "$TD" "$FIX/pkg/main.ty" 2>&1); rc=$?
if echo "$out" | grep -q 'breakpoint 1 at lib.ty:4' \
   && echo "$out" | grep -q '\[breakpoint 1 hit\]' \
   && echo "$out" | grep -q 'at lib.ty:4  (lib.hi)' \
   && echo "$out" | grep -q -- '-> 4' \
   && [ "$rc" -eq 0 ]; then
    echo "  [8] package build: break/list/function name ok"
else echo "FAIL [8] package build"; echo "$out" | sed 's/^/    /' | head -20; fail=1; fi

# [9] bt: .ty frames keep their file:line and demangled package.name, while the
# generated C main is tagged as runtime glue instead of looking like user code.
out=$(printf 'b %s:4\nr\nbt\nq\n' "$FIX/pkg/lib/lib.ty" | TYCHOC="$PWD/tychoc" "$TD" "$FIX/pkg/main.ty" 2>&1); rc=$?
if echo "$out" | grep -q '#0  lib.ty:4  (lib.hi)' \
   && echo "$out" | grep -q '#1  main.ty:' \
   && echo "$out" | grep -q '(main)  \[runtime\]' \
   && [ "$rc" -eq 0 ]; then
    echo "  [9] bt: .ty frames, demangled names, runtime glue ok"
else echo "FAIL [9] bt"; echo "$out" | sed 's/^/    /' | head -20; fail=1; fi

# [10] Tycho-level values & expressions: loc pretty-prints inout, structs,
# arrays and strings, and `p` accepts Tycho spellings (`p n`, `p pt.x`, `p xs[1]`).
cat > "$FIX/vals.ty" <<'EOF'
struct Pt:
    x: int
    name: string
fn bump(n: inout int, pt: Pt, xs: [int]):
    s := "hi"
    n = n + pt.x + len(xs) + len(s)
fn main():
    k := 10
    bump(&k, Pt(3, "ok"), [1, 2, 3])
    println(str(k))
EOF
out=$(printf 'b 6\nr\nloc\np n\np pt.x\np pt.name\np xs\np xs[1]\nq\n' | TYCHOC="$PWD/tychoc" "$TD" "$FIX/vals.ty" 2>&1); rc=$?
if echo "$out" | grep -q '  n = 10' \
   && echo "$out" | grep -q '  pt = {x = 3, name = "ok"}' \
   && echo "$out" | grep -q '  xs = \[1, 2, 3\]' \
   && echo "$out" | grep -q '  s = "hi"' \
   && echo "$out" | grep -q '^tycho-debug> 10$' \
   && echo "$out" | grep -q '^tycho-debug> 3$' \
   && echo "$out" | grep -q '^tycho-debug> "ok"$' \
   && echo "$out" | grep -q '^tycho-debug> \[1, 2, 3\]$' \
   && echo "$out" | grep -q '^tycho-debug> 2$' \
   && [ "$rc" -eq 0 ]; then
    echo "  [10] Tycho values & expressions: inout/struct/array/string ok"
else echo "FAIL [10] Tycho values"; echo "$out" | sed 's/^/    /' | head -30; fail=1; fi

# [11] Enums (inline & boxed Option) and maps pretty-print cleanly in loc and p.
cat > "$FIX/em.ty" <<'EOF'
enum Shape:
    Empty
    Circle(float)
    Rect(int, int)
fn main():
    e0 := Empty
    e1 := Circle(2.5)
    e2 := Rect(3, 4)
    o0: Option(int) = None
    o1 := Some(42)
    m := ["a": 10, "b": 20]
    m0 := []int: string
    println(str(e0) + str(e1) + str(e2) + str(o0) + str(o1) + str(len(m)) + str(len(m0)))
EOF
out=$(printf 'b 13\nr\nloc\np e0\np e1\np e2\np o0\np o1\np m\np m0\nq\n' | TYCHOC="$PWD/tychoc1" "$TD" "$FIX/em.ty" 2>&1); rc=$?
if echo "$out" | grep -q '  e0 = Empty' \
   && echo "$out" | grep -q '  e1 = Circle(2.5)' \
   && echo "$out" | grep -q '  e2 = Rect(3, 4)' \
   && echo "$out" | grep -q '  o0 = None' \
   && echo "$out" | grep -q '  o1 = Some(42)' \
   && echo "$out" | grep -q '  m = \["a": 10, "b": 20\]' \
   && echo "$out" | grep -q '  m0 = \[:\]' \
   && echo "$out" | grep -q '^tycho-debug> Circle(2.5)$' \
   && echo "$out" | grep -q '^tycho-debug> Some(42)$' \
   && echo "$out" | grep -q '^tycho-debug> \["a": 10, "b": 20\]$' \
   && [ "$rc" -eq 0 ]; then
    echo "  [11] Tycho enums & maps: inline/boxed/Option/map ok"
else echo "FAIL [11] Tycho enums & maps"; echo "$out" | sed 's/^/    /' | head -35; fail=1; fi

[ "$fail" -ne 0 ] && { echo "tycho-debug: FAIL"; exit 1; }
[ "$skipped" -eq 0 ] && echo "tycho-debug: all green (11 legs)" \
                     || echo "tycho-debug: green ($((11 - skipped)) legs, $skipped skipped -- see the SKIP line above)"
exit 0
