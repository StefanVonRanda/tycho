#!/usr/bin/env python3
"""Run a command under a memory cap and wall-clock timeout (LLVM backend work)."""
import os
import resource
import signal
import subprocess
import sys
import time


def parse_args(argv):
    mem_mb = 4096
    timeout = 120.0
    i = 0
    while i < len(argv):
        if argv[i] == "--mem-mb" and i + 1 < len(argv):
            mem_mb = int(argv[i + 1])
            i += 2
        elif argv[i] == "--timeout" and i + 1 < len(argv):
            timeout = float(argv[i + 1])
            i += 2
        elif argv[i] == "--":
            i += 1
            break
        else:
            break
    return mem_mb, timeout, argv[i:]


def limit_as(mem_mb):
    try:
        lim = mem_mb * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (lim, lim))
    except Exception:
        pass


def group_rss_kb(pgid):
    for cmd in (["ps", "-eo", "rss=,pgid="], ["ps", "-axo", "rss=,pgid="]):
        try:
            out = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)
        except Exception:
            continue
        total = 0
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                try:
                    rss = int(parts[0])
                    g = int(parts[1])
                except ValueError:
                    continue
                if g == pgid:
                    total += rss
        return total
    return 0


def main():
    mem_mb, timeout, cmd = parse_args(sys.argv[1:])
    if not cmd:
        sys.stderr.write("llvm-guard: no command\n")
        return 2
    try:
        p = subprocess.Popen(cmd, start_new_session=True,
                             preexec_fn=lambda: limit_as(mem_mb))
    except Exception as e:
        sys.stderr.write("llvm-guard: %s\n" % e)
        return 127
    deadline = time.monotonic() + timeout
    limit_kb = mem_mb * 1024
    while True:
        rc = p.poll()
        if rc is not None:
            return rc if rc >= 0 else 128 + (-rc)
        if time.monotonic() >= deadline:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except Exception:
                pass
            p.wait()
            sys.stderr.write("llvm-guard: timeout after %ss\n" % timeout)
            return 124
        rss = group_rss_kb(p.pid)
        if rss > limit_kb:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except Exception:
                pass
            p.wait()
            sys.stderr.write("llvm-guard: memory %d KiB exceeded limit %d KiB\n" %
                             (rss, limit_kb))
            return 137
        time.sleep(0.2)


if __name__ == "__main__":
    sys.exit(main())
