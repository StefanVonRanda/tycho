#!/bin/sh
# A source read as a push VALUE must not refuse the read-only borrow: only the
# first argument of a mutating builtin is written (FRICTION 251). The control
# pushes onto the source and must still copy.
set -eu
cd "$(dirname "$0")/.."
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM
python3 - "$t" <<'PY'
import os
import re
import subprocess
import sys
from pathlib import Path

root = Path.cwd()
tmp = Path(sys.argv[1])
env = dict(os.environ, TYCHO_CORELIB=str(root / 'corelib'), TYCHO_THREADS='2')

src = tmp / 'main.ty'
src.write_text('''struct F:
    name: string
    ks: [int]

struct P:
    fs: [F]

fn read(f: F) -> int:
    return len(f.ks) + len(f.name)

fn take(p: P, out: inout [int]) -> int:
    f := p.fs[0]
    push(out, p.fs[1].ks[0])
    return read(f) + out[0]

fn take_mut(p: inout P) -> int:
    f := p.fs[0]
    push(p.fs[0].ks, 9)
    return len(f.ks)

fn main():
    p := P([F("a", [1, 2]), F("b", [3])])
    out := []int
    println(str(take(p, &out)))
    p2 := P([F("c", [1, 2])])
    println(str(take_mut(&p2)))
''')


def region(code, fn):
    m = re.search(r'^.*tycho_int ' + fn + r'\(.*\) \{$', code, re.M)
    assert m, fn
    return code[m.start():code.index('\n}', m.start())]


for compiler in ('tychoc1', 'tychoc'):
    stem = tmp / compiler
    built = subprocess.run([str(root / compiler), str(src), '--emit-c', '-o', str(stem)],
                           env=env, capture_output=True, text=True, timeout=60)
    assert built.returncode == 0, built.stderr
    code = stem.with_suffix('.c').read_text()
    body = region(code, 'h_take')
    assert 'tycho_copy_S_F' not in body, f'{compiler}: the source read as a push value refused the borrow\n{body}'
    ctl = region(code, 'h_take_mut')
    assert 'tycho_copy_S_F' in ctl, f'{compiler}: a push onto the source did not keep the copy\n{ctl}'
    subprocess.run([os.environ.get('CC', 'cc'), '-O2', '-fwrapv', str(stem.with_suffix('.c')),
                    '-lm', '-pthread', '-o', str(stem)], check=True, timeout=60)
    result = subprocess.run([str(stem)], env=env, check=True, capture_output=True, text=True, timeout=30)
    assert result.stdout == '6\n2\n', result.stdout
    print(f'ro-borrow-push: {compiler}: borrowed, control copied')
PY
