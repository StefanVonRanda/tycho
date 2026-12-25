#!/bin/sh
# Run a potentially large LLVM backend compile/run under a hard memory cap and
# a wall-clock timeout. Usage:
#   tools/llvm-guard.sh [--mem-mb N] [--timeout SEC] -- command [args...]
# Linux caps virtual memory with ulimit -v; Darwin applies ulimit -v when the
# shell supports it. Always pass a timeout for engine/package-sized inputs.
set -u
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
