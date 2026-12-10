#!/bin/sh
# A read-only projection in a three-clause `for` caches one data pointer and
# length; growing the field or writing the index must keep the checked get.
set -eu
cd "$(dirname "$0")/.."
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM
python3 - "$t" <<'PY'
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

root = Path.cwd()
tmp = Path(sys.argv[1])
env = dict(os.environ, TYCHO_CORELIB=str(root / 'corelib'), TYCHO_THREADS='2')
cc = shlex.split(os.environ.get('CC', 'cc'))

prelude = '''struct Posting:
    docs: [int]
    freqs: [int]

fn postings(n: int) -> [Posting]:
    acc := []Posting
    for p := 0; p < n; p += 1:
        ds := []int
        fs := []int
        for q := 0; q < p + 1; q += 1:
            push(ds, p * 10 + q)
            push(fs, q + 1)
        push(acc, Posting(ds, fs))
    return acc
'''

cached = prelude + '''
fn main():
    ps := postings(4)
    total := 0
    for pi := 0; pi < len(ps); pi += 1:
        for j := 0; j < len(ps[pi].freqs); j += 1:
            total += ps[pi].freqs[j]
    println("total " + str(total))
'''

declined = prelude + '''
fn main():
    ps := postings(4)
    s := 0
    i2 := 0
    for k := 0; k < 4; k += 1:
        s += ps[i2].docs[0]
        i2 += 1
    println("walk " + str(s))

    sum := 0
    for g := 0; g < 5; g += 1:
        sum += ps[0].freqs[0]
        push(ps[0].freqs, 1)
    println("grow " + str(sum) + " " + str(len(ps[0].freqs)))
'''


def emit(compiler, label, text):
    work = tmp / f'{compiler}-{label}'
    work.mkdir()
    src = work / 'main.ty'
    src.write_text(text)
    stem = work / 'main'
    built = subprocess.run([str(root / compiler), str(src), '--emit-c', '-o', str(stem)],
                           env=env, capture_output=True, text=True, timeout=60)
    assert built.returncode == 0, built.stderr
    return stem


def run(stem, expected):
    subprocess.run(cc + ['-O2', '-fwrapv', str(stem.with_suffix('.c')), '-lm',
                         '-pthread', '-o', str(stem)], check=True, timeout=60)
    result = subprocess.run([str(stem)], env=env, check=True,
                            capture_output=True, text=True, timeout=30)
    assert result.stdout == expected, result.stdout


def main_region(stem):
    code = stem.with_suffix('.c').read_text()
    assert 'void h_main(Arena *_parent) {' in code, code[-2000:]
    return code.split('void h_main(Arena *_parent) {', 1)[1].split('\nint main(', 1)[0]


for compiler in ('tychoc1', 'tychoc'):
    stem = emit(compiler, 'cached', cached)
    body = main_region(stem)
    m = re.search(r'tycho_int \*_fd(\d+) = \(_fd\d+\[h_pi\]\)\.f_freqs\.data; '
                  r'tycho_int _fd\1l = \(_fd\d+\[h_pi\]\)\.f_freqs\.len;', body)
    assert m, f'{compiler} cached: no projection cursor\n{body}'
    fd = m.group(1)
    assert body.count('.f_freqs.data') == 1, f'{compiler} cached: extra int cursor'
    assert f'while (h_j < _fd{fd}l)' in body, f'{compiler} cached: guard not hoisted\n{body}'
    assert f'_fd{fd}[h_j]' in body, f'{compiler} cached: body not hoisted\n{body}'
    assert 'tycho_arr_int_get' not in body, f'{compiler} cached: checked get remains\n{body}'
    run(stem, 'total 20\n')

    stem = emit(compiler, 'declined', declined)
    body = main_region(stem)
    assert '.f_freqs.data' not in body, f'{compiler} declined: cursor opened\n{body}'
    # Loop versioning clones the freqs loop (guarded data[0] clone + checked-get
    # fallback), so the count is the docs get plus one get per clone.
    assert body.count('tycho_arr_int_get') == 3, f'{compiler} declined: fallback missing\n{body}'
    run(stem, 'walk 60\ngrow 5 6\n')
    print(f'projection-cursor: {compiler}: cached + declined')
PY
