#!/bin/sh
# Run a potentially large LLVM backend compile/run under a hard memory cap and
# a wall-clock timeout. Usage:
#   tools/llvm-guard.sh [--mem-mb N] [--timeout SEC] -- command [args...]
# Uses tools/llvm_guard.py (RLIMIT_AS + process-group RSS watchdog) when
# python3 is available; otherwise falls back to ulimit -v + timeout.
set -u
if [ -z "${TYCHO_LLVM_GUARDED:-}" ]; then
    TYCHO_LLVM_GUARDED=1
    export TYCHO_LLVM_GUARDED
fi
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if command -v python3 >/dev/null 2>&1 && [ -f "$DIR/llvm_guard.py" ]; then
    exec python3 "$DIR/llvm_guard.py" "$@"
fi
MEM_MB=4096
SECS=120
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mem-mb) MEM_MB="$2"; shift 2 ;;
        --timeout) SECS="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
if [ "$#" -eq 0 ]; then
    echo "llvm-guard: no command" >&2
    exit 2
fi
ulimit -v $((MEM_MB * 1024)) 2>/dev/null || true
if command -v timeout >/dev/null 2>&1; then
    exec timeout -k 5 "$SECS" "$@"
elif command -v gtimeout >/dev/null 2>&1; then
    exec gtimeout -k 5 "$SECS" "$@"
fi
exec "$@"
