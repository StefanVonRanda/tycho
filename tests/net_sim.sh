#!/bin/sh
# TYCHO_NET_SIM=1 substitution coverage: the new corelib/test/net_sim fixture
# runs identically under sim and real loopback, repeatedly, in an empty cwd and
# under a fresh network namespace; the existing net/net_unix/net_dns/net_ifaces
# goldens must also pass byte-for-byte under the sim env.
set -eu
cd "$(dirname "$0")/.."
TYCHO=${TYCHO:-$(pwd)}
[ -x "$TYCHO/tychoc" ] || { echo "FAIL net_sim: no compiler at $TYCHO/tychoc" >&2; exit 1; }
TMPBASE=${TMPDIR:-/tmp}
mkdir -p "$TMPBASE"
NS=$(mktemp -d "$TMPBASE/tycho-net-sim.XXXXXX")
trap 'rm -rf "$NS"' EXIT INT TERM
export TYCHO_CORELIB="$PWD/corelib"
fail() { echo "FAIL net_sim: $*" >&2; exit 1; }

"$TYCHO/tychoc" corelib/test/net_sim/main.ty -o "$NS/net_sim" >"$NS/build.log" 2>&1 \
    || { cat "$NS/build.log" >&2; fail "compile net_sim fixture"; }

mkdir -p "$NS/default-cwd" "$NS/sim-cwd" "$NS/netns-cwd"
( cd "$NS/default-cwd" && env -u TYCHO_NET_SIM "$NS/net_sim" >"$NS/default.out" 2>"$NS/default.err" ) \
    || fail "default run exited nonzero"
[ ! -s "$NS/default.err" ] || fail "default run wrote stderr"
cmp -s corelib/test/net_sim.out "$NS/default.out" \
    || { diff -u corelib/test/net_sim.out "$NS/default.out" | head -80 >&2; fail "default output != golden"; }

for n in 1 2 3; do
    ( cd "$NS/sim-cwd" && env -i TYCHO_NET_SIM=1 "$NS/net_sim" >"$NS/sim$n.out" 2>"$NS/sim$n.err" ) \
        || fail "sim run $n exited nonzero"
    [ ! -s "$NS/sim$n.err" ] || fail "sim run $n wrote stderr"
    cmp -s corelib/test/net_sim.out "$NS/sim$n.out" \
        || { diff -u corelib/test/net_sim.out "$NS/sim$n.out" | head -80 >&2; fail "sim run $n output != golden"; }
    cmp -s "$NS/sim1.out" "$NS/sim$n.out" || fail "sim run $n differs from run 1"
done
[ -z "$(ls -A "$NS/sim-cwd")" ] || fail "sim run left files in its cwd: $(ls -A "$NS/sim-cwd")"

if command -v unshare >/dev/null 2>&1 && unshare -rn true >/dev/null 2>&1; then
    ( cd "$NS/netns-cwd" && unshare -rn env -i TYCHO_NET_SIM=1 "$NS/net_sim" >"$NS/netns.out" 2>"$NS/netns.err" ) \
        || fail "sim run in a fresh network namespace exited nonzero"
    [ ! -s "$NS/netns.err" ] || fail "netns sim run wrote stderr"
    cmp -s corelib/test/net_sim.out "$NS/netns.out" || fail "netns sim output != golden"
else
    echo "note net_sim: unshare -rn unavailable; netns-restricted leg skipped"
fi

for t in net net_unix net_ifaces net_dns; do
    "$TYCHO/tychoc" "corelib/test/$t/main.ty" -o "$NS/$t" >"$NS/$t.build" 2>&1 \
        || { cat "$NS/$t.build" >&2; fail "compile corelib/test/$t"; }
    ( cd "$PWD" && TYCHO_NET_SIM=1 "$NS/$t" >"$NS/$t.out" 2>"$NS/$t.err" ) \
        || fail "corelib/test/$t under TYCHO_NET_SIM=1 exited nonzero"
    [ ! -s "$NS/$t.err" ] || fail "corelib/test/$t under sim wrote stderr"
    cmp -s "corelib/test/$t.out" "$NS/$t.out" \
        || { diff -u "corelib/test/$t.out" "$NS/$t.out" | head -40 >&2; fail "corelib/test/$t sim output != golden"; }
done

echo "ok   net_sim: fixture default==sim==netns==3x, existing net tests sim parity"
