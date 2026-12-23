#!/bin/sh
# Full TYCHO_MEMFS=1 coverage: every core:io/builtin file entry point runs in
# the stub (TYCHO_MEMFS=1) and in the unsandboxed twin (env unset) in separate
# fresh cwds; outputs must match byte-for-byte and the stub cwd must stay empty.
set -eu
cd "$(dirname "$0")/.."
TYCHO=${TYCHO:-$(pwd)}
[ -x "$TYCHO/tychoc" ] || { echo "FAIL memfs_full: no compiler at $TYCHO/tychoc" >&2; exit 1; }
TMPBASE=${TMPDIR:-/tmp}
mkdir -p "$TMPBASE"
MF=$(mktemp -d "$TMPBASE/tycho-memfs-full.XXXXXX")
trap 'rm -rf "$MF"' EXIT INT TERM
CC=${CC:-cc}
mkdir -p "$MF/stub-cwd" "$MF/twin-cwd"
cat > "$MF/fixture.ty" <<'EOF'
package main
import "core:io"
import "core:sort"

fn en(e: io.IoErr) -> string:
    match e:
        io.NotFound: return "NotFound"
        io.IsDir: return "IsDir"
        io.Exists: return "Exists"
        io.Failed: return "Failed"
        io.Unsupported: return "Unsupported"
        io.BadPath: return "BadPath"

fn ev(r: Result(void, io.IoErr)) -> string:
    match r:
        Ok: return "Ok"
        Err(e): return "Err:" + en(e)

fn es(r: Result(string, io.IoErr)) -> string:
    match r:
        Ok(s): return "Ok:" + s
        Err(e): return "Err:" + en(e)

fn eb(r: Result(bytes, io.IoErr)) -> string:
    match r:
        Ok(b): return "Ok:" + to_str(b)
        Err(e): return "Err:" + en(e)

fn ei(r: Result(int, io.IoErr)) -> string:
    match r:
        Ok(n): return "Ok:" + str(n)
        Err(e): return "Err:" + en(e)

fn ebool(r: Result(bool, io.IoErr)) -> string:
    match r:
        Ok(b): return "Ok:" + str(b)
        Err(e): return "Err:" + en(e)

fn rt(p: string) -> string:
    match io.read_text(p):
        Ok(s): return s
        Err(e): return "E:" + en(e)

fn os_(o: Option(string)) -> string:
    match o:
        Some(s): return s
        None: return "NONE"

fn joinlist(xs: [string]) -> string:
    s := ""
    for i := 0; i < len(xs); i += 1:
        if i > 0:
            s = s + ","
        s = s + xs[i]
    return "[" + s + "]"

fn listline(p: string) -> string:
    match io.list_checked(p):
        Ok(xs): return "Ok:" + joinlist(sort.asc(xs))
        Err(e): return "Err:" + en(e)

fn walkline(p: string) -> string:
    match io.walk(p):
        Ok(xs): return "Ok:" + joinlist(xs)
        Err(e): return "Err:" + en(e)

fn addlen(acc: int, line: string) -> int:
    return acc + len(line)

fn worker(i: int) -> int:
    n := "thr_" + str(i) + ".txt"
    body := "v" + str(i)
    match io.write_text(n, body):
        Ok: pass
        Err(_): return -1
    match io.read_text(n):
        Ok(s):
            if s != body:
                return -2
        Err(_): return -3
    match io.append_text("thr_shared.txt", "x"):
        Ok: pass
        Err(_): return -4
    return 0

fn main():
    # whole-file / append / truncate / ranged writes and reads / line APIs
    println("bt=" + ev(io.write_text("t.cfg", "alpha")))
    println("rb=" + es(io.read_text("t.cfg")))
    println("br=" + eb(io.read_bytes("t.cfg")))
    println("ba=" + ev(io.append_text("t.cfg", "beta")))
    println("ab=" + es(io.read_text("t.cfg")))
    println("ap=" + str(io.append("t.cfg", "!")))
    println("ab2=" + es(io.read_text("t.cfg")))
    println("tr=" + ev(io.write_text("t.cfg", "xy")))
    println("tl=" + es(io.read_text("t.cfg")) + ":" + ei(io.size("t.cfg")))
    println("wa=" + ev(io.write_at("t.cfg", 1, to_bytes("Z"))))
    println("wa2=" + es(io.read_text("t.cfg")))
    println("ra=" + eb(io.read_at("t.cfg", 0, 1)) + "|" + eb(io.read_at("t.cfg", 5, 3)) + "|" + eb(io.read_at("t.cfg", 1, 10)))
    println("wb=" + ev(io.write_bytes("b.bin", to_bytes("A"))))
    println("ba2=" + ev(io.append_text("b.bin", "BC")))
    println("bb=" + eb(io.read_bytes("b.bin")) + ":" + ei(io.size("b.bin")))
    println("wl=" + str(io.write_lines("l.txt", ["one", "two", "three"])))
    lr := io.read_lines("l.txt")
    println("rl=" + str(len(lr)) + ":" + lr[0] + ":" + lr[2])
    println("fl=" + str(io.fold_lines("l.txt", 0, addlen)))
    match io.open_lines("l.txt"):
        Ok(r):
            a := io.read_line(r)
            b := io.read_line(r)
            c := io.read_line(r)
            d := io.read_line(r)
            io.close_lines(r)
            println("ol=" + os_(a) + "," + os_(b) + "," + os_(c) + "," + os_(d))
        Err(e): println("ol=E:" + en(e))

    # persistent file handles
    match io.open_write("fh.txt"):
        Ok(f):
            s1 := io.file_write(f, to_bytes("hello"))
            s2 := io.file_write_at(f, 1, to_bytes("XY"))
            fl := io.file_flush(f)
            sz := io.file_size(f)
            io.file_close(f)
            println("fw=" + ei(s1) + ":" + ei(s2) + ":" + ev(fl) + ":" + str(sz))
        Err(e): println("fw=E:" + en(e))
    println("fr=" + es(io.read_text("fh.txt")))
    match io.open_rw("fh.txt"):
        Ok(f):
            r1 := io.file_read_at(f, 0, 2)
            r2 := io.file_read_at(f, 2, 10)
            w1 := io.file_write_at(f, 5, to_bytes("!"))
            io.file_close(f)
            println("frw=" + eb(r1) + "|" + eb(r2) + "|" + ei(w1))
        Err(e): println("frw=E:" + en(e))
    println("fh2=" + es(io.read_text("fh.txt")))
    match io.open_read("fh.txt"):
        Ok(f):
            r := io.file_read_at(f, 1, 3)
            sz := io.file_size(f)
            io.file_close(f)
            println("fo=" + eb(r) + ":" + str(sz))
        Err(e): println("fo=E:" + en(e))

    # directories, listings, walk, copy/rename/remove
    println("md=" + ebool(io.make_dir("d")))
    println("md2=" + ebool(io.make_dir("d")))
    println("mdall=" + ebool(io.make_dir_all("d/a/b")))
    println("mdall2=" + ebool(io.make_dir_all("d/a/b")))
    println("wd=" + ev(io.write_text("d/z.txt", "z")) + ":" + ev(io.write_text("d/a/one.txt", "1")))
    println("ls=" + listline("d"))
    println("ls2=" + listline("d/a"))
    println("walk=" + walkline("d"))
    println("isd=" + ebool(io.is_dir("d")) + ":" + ebool(io.is_dir("d/z.txt")))
    println("exists=" + str(io.exists("d/a/one.txt")) + ":" + str(io.exists("d/nope")))
    println("cp=" + ev(io.copy("d/z.txt", "d/z2.txt")) + ":" + rt("d/z2.txt"))
    println("rn=" + ev(io.rename("d/z2.txt", "d/z3.txt")) + ":" + str(io.exists("d/z2.txt")) + ":" + rt("d/z3.txt"))
    println("rm=" + ebool(io.remove("d/z3.txt")))
    println("rm2=" + ebool(io.remove("d/z3.txt")))
    println("rnd=" + ev(io.rename("d", "d2")) + ":" + rt("d2/a/one.txt") + ":" + str(io.exists("d")))
    println("rmne=" + ebool(io.remove("d2")))
    println("rmf=" + ebool(io.remove("d2/a/one.txt")))
    println("rmd=" + ebool(io.remove("d2/a/b")) + ":" + ebool(io.remove("d2/a")) + ":" + ebool(io.remove("d2")))
    println("mdall3=" + ebool(io.make_dir_all("listd")) + ":" + ev(io.write_text("listd/b.txt", "b")) + ":" + ev(io.write_text("listd/a.txt", "a")))
    println("ld=" + joinlist(sort.asc(list_dir("listd"))))

    # stat / mtime / same_file / symlink / mmap / sync
    println("mt=" + ev(io.set_mtime("t.cfg", 1234567890)))
    println("mtv=" + ei(io.mtime("t.cfg")))
    match io.stat("t.cfg"):
        Ok(st): println("st=" + str(st.kind == io.KindFile) + ":" + str(st.size) + ":" + str(st.mtime))
        Err(e): println("st=E:" + en(e))
    match io.lstat("t.cfg"):
        Ok(st): println("lst0=" + str(st.kind == io.KindFile) + ":" + str(st.size))
        Err(e): println("lst0=E:" + en(e))
    println("same=" + ebool(io.same_file("t.cfg", "t.cfg")) + ":" + ebool(io.same_file("t.cfg", "b.bin")))
    println("sym=" + ev(io.symlink("t.cfg", "sym.txt")))
    match io.read_link("sym.txt"):
        Ok(t): println("rl=" + t)
        Err(e): println("rl=E:" + en(e))
    match io.lstat("sym.txt"):
        Ok(st): println("lst=" + str(st.kind == io.KindSymlink) + ":" + str(st.size))
        Err(e): println("lst=E:" + en(e))
    match io.stat("sym.txt"):
        Ok(st): println("sst=" + str(st.kind == io.KindFile) + ":" + str(st.size) + ":" + str(st.mtime))
        Err(e): println("sst=E:" + en(e))
    println("symread=" + rt("sym.txt"))
    match io.mmap_open("b.bin"):
        Ok(m):
            sz := io.mmap_size(m)
            pn := not is_null(io.mmap_ptr(m))
            mr := io.mmap_read_at(m, 1, 2)
            io.mmap_close(m)
            println("mm=" + str(sz) + ":" + str(pn) + ":" + eb(mr))
        Err(e): println("mm=E:" + en(e))
    println("sy=" + ev(io.sync("t.cfg")) + ":" + ev(io.sync(".")))

    # error mapping and missing parent / directory cases
    println("emk=" + ebool(io.make_dir_all("keep")) + ":" + ev(io.write_text("keep/f", "f")))
    println("e_rdir=" + es(io.read_text("keep")))
    println("e_bdir=" + eb(io.read_bytes("keep")))
    println("e_adir=" + eb(io.read_at("keep", 0, 1)))
    println("e_wdir=" + ev(io.write_text("keep", "x")))
    println("e_wadir=" + ev(io.write_at("keep", 0, to_bytes("x"))))
    println("e_apdir=" + ev(io.append_text("keep", "x")))
    println("e_szdir=" + ei(io.size("keep")))
    println("e_mtdir=" + ev(io.set_mtime("keep", 77)))
    println("e_mtdirv=" + ei(io.mtime("keep")))
    println("e_lsfile=" + listline("keep/f"))
    println("e_lsmiss=" + listline("keep/nope"))
    match io.open_lines("keep"):
        Ok(_): println("e_oldir=Ok")
        Err(e): println("e_oldir=" + en(e))
    match io.open_read("keep"):
        Ok(_): println("e_ordir=Ok")
        Err(e): println("e_ordir=" + en(e))
    match io.open_write("keep"):
        Ok(_): println("e_owdir=Ok")
        Err(e): println("e_owdir=" + en(e))
    match io.mmap_open("keep"):
        Ok(_): println("e_mmdir=Ok")
        Err(e): println("e_mmdir=" + en(e))
    println("e_cpdir=" + ev(io.copy("keep", "kcopy")))
    println("e_cpmiss=" + ev(io.copy("nope", "ncopy")) + ":" + str(io.exists("ncopy")))
    println("e_wmiss=" + ev(io.write_text("nodir/x", "x")))
    println("e_wamiss=" + ev(io.write_at("nodir/x", 0, to_bytes("x"))))
    println("e_apmiss=" + ev(io.append_text("nodir/x", "x")))
    println("e_mdmiss=" + ebool(io.make_dir("nodir/x")))
    println("e_mdexs=" + ebool(io.make_dir("keep/f")))
    println("e_rmmiss=" + ebool(io.remove("nope")))
    println("e_rename=" + ev(io.rename("nope", "x")))
    println("e_symdir=" + ev(io.symlink("t.cfg", "keep")))
    println("e_symmiss=" + ev(io.symlink("t.cfg", "nodir/s")))
    match io.stat("nope"):
        Ok(_): println("e_stat=Ok")
        Err(e): println("e_stat=" + en(e))
    println("e_szmiss=" + ei(io.size("nope")))
    println("e_ramiss=" + eb(io.read_at("nope", 0, 1)))
    println("e_mtmiss=" + ei(io.mtime("nope")))
    println("e_setmiss=" + ev(io.set_mtime("nope", 1)))
    println("e_symiss=" + ev(io.sync("nope")))
    match io.read_link("nope"):
        Ok(_): println("e_rlmiss=Ok")
        Err(e): println("e_rlmiss=" + en(e))
    match io.read_link("keep/f"):
        Ok(_): println("e_rlfile=Ok")
        Err(e): println("e_rlfile=" + en(e))
    println("e_olmiss=" + ev(io.io_nope()) if false else "skip")
    println("e_owmiss=" + direct_open_write("nodir/x"))
    println("e_rmne=" + ebool(io.remove("keep")))
    println("e_rmf=" + ebool(io.remove("keep/f")))
    println("e_rmk=" + ebool(io.remove("keep")))

    # thread-safety smoke: tasks write distinct files and append one byte to one
    t0 := spawn worker(0)
    t1 := spawn worker(1)
    t2 := spawn worker(2)
    t3 := spawn worker(3)
    t4 := spawn worker(4)
    t5 := spawn worker(5)
    t6 := spawn worker(6)
    t7 := spawn worker(7)
    println("thr=" + str(wait(t0) + wait(t1) + wait(t2) + wait(t3) + wait(t4) + wait(t5) + wait(t6) + wait(t7)))
    println("thrs=" + rt("thr_shared.txt") + ":" + ei(io.size("thr_shared.txt")))
    println("thrl=" + listline("."))
    println("memfs-full-ok")
EOF
# Replace placeholder lines in fixture with valid helpers
python3 - "$MF/fixture.ty" <<'PY'
import sys
from pathlib import Path
p=Path(sys.argv[1])
s=p.read_text()
s=s.replace('    println("e_olmiss=" + ev(io.io_nope()) if false else "skip")\n    println("e_owmiss=" + direct_open_write("nodir/x"))\n',
'''    match io.open_lines("nope"):
        Ok(_): println("e_olmiss=Ok")
        Err(e): println("e_olmiss=" + en(e))
    match io.open_write("nodir/x"):
        Ok(_): println("e_owmiss=Ok")
        Err(e): println("e_owmiss=" + en(e))
''')
p.write_text(s)
PY
"$TYCHO/tychoc" "$MF/fixture.ty" --emit-c -o "$MF/out" > "$MF/log" 2>&1 || { cat "$MF/log"; exit 1; }
shims=$("$TYCHO/tychoc" "$MF/fixture.ty" --print-shims)
CFLAGS="-O2 -fwrapv -std=c11"
if [ "${MEMFS_SAN:-0}" = 1 ]; then
    CFLAGS="$CFLAGS -g -fsanitize=address,undefined -fno-omit-frame-pointer"
fi
# shellcheck disable=SC2086
$CC $CFLAGS -o "$MF/bin" "$MF/out.c" $shims -lm > "$MF/cc.log" 2>&1 || { cat "$MF/cc.log"; exit 1; }
( cd "$MF/stub-cwd" && TYCHO_MEMFS=1 TYCHO_FIXED_CLOCK_NS=1234567890123 "$MF/bin" > "$MF/stub.out" 2>"$MF/stub.err" ) || { cat "$MF/stub.err"; exit 1; }
( cd "$MF/twin-cwd" && env -u TYCHO_MEMFS -u TYCHO_FIXED_CLOCK_NS "$MF/bin" > "$MF/twin.out" 2>"$MF/twin.err" ) || { cat "$MF/twin.err"; exit 1; }
if ! cmp -s "$MF/stub.out" "$MF/twin.out"; then
    echo "FAIL memfs_full: stub and twin outputs differ" >&2
    diff "$MF/stub.out" "$MF/twin.out" | head -80 >&2
    exit 1
fi
if [ -n "$(ls -A "$MF/stub-cwd")" ]; then
    echo "FAIL memfs_full: memfs run left files in cwd:" >&2
    ls -A "$MF/stub-cwd" >&2
    exit 1
fi
if [ ! -f "$MF/twin-cwd/t.cfg" ] || [ ! -f "$MF/twin-cwd/thr_shared.txt" ]; then
    echo "FAIL memfs_full: twin did not create real files" >&2
    exit 1
fi
if ! grep -q '^memfs-full-ok$' "$MF/stub.out"; then
    echo "FAIL memfs_full: fixture did not complete" >&2
    tail -20 "$MF/stub.out" >&2
    exit 1
fi
echo "ok   memfs_full: $(wc -l < "$MF/stub.out" | tr -d ' ') checks, stub == twin, stub cwd empty"
