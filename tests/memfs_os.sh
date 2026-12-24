#!/bin/sh
# core:os substitution under TYCHO_MEMFS=1: chmod on virtual entries,
# deterministic virtual temp files/dirs, virtual cwd/chdir, isolated env
# mutations, and TYCHO_FIXED_PID/UID/GID/PPID overrides. Stub and real-filesystem
# twin run the same fixture in fresh cwds; outputs match byte-for-byte, the stub
# leaves cwd/TMPDIR untouched, and real-mode controls still answer host values.
set -eu
cd "$(dirname "$0")/.."
TYCHO=${TYCHO:-$(pwd)}
[ -x "$TYCHO/tychoc" ] || { echo "FAIL memfs_os: no compiler at $TYCHO/tychoc" >&2; exit 1; }
TMPBASE=${TMPDIR:-/tmp}
mkdir -p "$TMPBASE"
MO=$(mktemp -d "$TMPBASE/tycho-memfs-os.XXXXXX")
trap 'rm -rf "$MO"' EXIT INT TERM
CC=${CC:-cc}
mkdir -p "$MO/stub-cwd" "$MO/twin-cwd" "$MO/stub-tmp" "$MO/twin-tmp"
cat > "$MO/fixture.ty" <<'EOF'
package main
import "core:io"
import "core:os"

fn show_os(r: Result(void, os.OsErr)) -> string:
    match r:
        Ok(): return "Ok"
        Err(os.BadName): return "BadName"
        Err(os.BadValue): return "BadValue"
        Err(os.BadPath): return "BadPath"
        Err(os.NotFound): return "NotFound"
        Err(os.Denied): return "Denied"
        Err(os.Failed): return "Failed"

fn show_cwd(r: Result(string, os.OsErr)) -> string:
    match r:
        Ok(v):
            if len(v) > 0:
                return "Ok"
            return "OkEmpty"
        Err(_): return "Err"

fn show_opt(o: Option(string)) -> string:
    match o:
        Some(v): return "[" + v + "]"
        None: return "none"

fn ev(r: Result(void, io.IoErr)) -> string:
    match r:
        Ok(): return "Ok"
        Err(io.NotFound): return "NotFound"
        Err(io.IsDir): return "IsDir"
        Err(io.Exists): return "Exists"
        Err(io.Failed): return "Failed"
        Err(io.Unsupported): return "Unsupported"
        Err(io.BadPath): return "BadPath"

fn wrote(r: Result(void, io.IoErr)) -> bool:
    match r:
        Ok(): return true
        Err(_): return false

fn ok_bool(r: Result(bool, io.IoErr)) -> bool:
    match r:
        Ok(v): return v
        Err(_): return false

fn read_eq(p: string, want: string) -> bool:
    match io.read_text(p):
        Ok(s): return s == want
        Err(_): return false

fn removed(r: Result(bool, io.IoErr)) -> bool:
    match r:
        Ok(v): return v
        Err(_): return false

fn base_of(p: string) -> string:
    last := 0
    for i := 0; i < len(p); i += 1:
        if p[i] == 47:
            last = i + 1
    return p[last:len(p)]

fn has_prefix(s: string, pfx: string) -> bool:
    if len(s) < len(pfx):
        return false
    for i := 0; i < len(pfx); i += 1:
        if s[i] != pfx[i]:
            return false
    return true

fn ends_with(s: string, suf: string) -> bool:
    if len(s) < len(suf):
        return false
    off := len(s) - len(suf)
    for i := 0; i < len(suf); i += 1:
        if s[off + i] != suf[i]:
            return false
    return true

fn size_is(p: string, want: int) -> bool:
    match io.stat(p):
        Ok(st): return st.size == want
        Err(_): return false

fn main():
    memfs := false
    match os.env("TYCHO_MEMFS"):
        Some(v):
            if v == "1":
                memfs = true
        None: pass

    # chmod on files, dirs, symlinks (follows), missing path, invalid inputs
    println("md=" + str(ok_bool(io.make_dir_all("osd/sub"))))
    println("wf=" + str(wrote(io.write_text("osd/f.txt", "abc"))))
    println("chmod_file=" + show_os(os.chmod("osd/f.txt", 384)))
    println("chmod_dir=" + show_os(os.chmod("osd/sub", 448)))
    println("chmod_norm=" + show_os(os.chmod("osd/../osd/f.txt", 384)))
    println("chmod_missing=" + show_os(os.chmod("osd/absent", 384)))
    println("chmod_empty=" + show_os(os.chmod("", 384)))
    println("chmod_nul=" + show_os(os.chmod("osd/f" + chr(0), 384)))
    println("chmod_neg=" + show_os(os.chmod("osd/f.txt", -1)))
    println("sym_link=" + str(wrote(io.symlink("f.txt", "osd/link"))))
    println("sym_dangle=" + str(wrote(io.symlink("absent", "osd/dangle"))))
    println("chmod_link=" + show_os(os.chmod("osd/link", 384)))
    println("chmod_dangle=" + show_os(os.chmod("osd/dangle", 384)))

    # cwd/chdir: relative resolution, "..", absolute temp dir, error mapping
    println("cwd_initial=" + show_cwd(os.cwd()))
    orig := "/"
    match os.cwd():
        Ok(c):
            if len(c) > 0:
                orig = c
        Err(_): pass
    initial_abs := len(orig) > 0 and orig[0] == 47
    println("cwd_absolute=" + str(initial_abs))
    println("rel_md=" + str(ok_bool(io.make_dir_all("osrel/sub"))))
    println("chdir_rel=" + show_os(os.chdir("osrel")))
    rel_in := false
    match os.cwd():
        Ok(c): rel_in = ends_with(c, "/osrel")
        Err(_): pass
    println("cwd_ends_rel=" + str(rel_in))
    println("rel_w=" + str(wrote(io.write_text("sub/x.txt", "q"))))
    println("chdir_sub=" + show_os(os.chdir("sub")))
    println("rel_read=" + str(read_eq("x.txt", "q")))
    println("chdir_up=" + show_os(os.chdir("..")))
    println("rel_exists=" + str(io.exists("sub/x.txt")))
    println("chdir_up2=" + show_os(os.chdir("..")))
    println("rel_exists2=" + str(io.exists("osrel/sub/x.txt")))
    println("chdir_missing=" + show_os(os.chdir("osrel/absent")))
    println("chdir_file=" + show_os(os.chdir("osrel/sub/x.txt")))
    println("chdir_empty=" + show_os(os.chdir("")))
    println("rel_clean1=" + str(removed(io.remove("osrel/sub/x.txt"))))
    println("rel_clean2=" + str(removed(io.remove("osrel/sub"))))
    println("rel_clean3=" + str(removed(io.remove("osrel"))))

    # temp file: deterministic/created, chmod, write/read/stat, rename, remove
    tbase := os.temp_dir()
    match os.create_temp_file("osmut-"):
        Some(p):
            println("tf_some=true")
            println("tf_under=" + str(has_prefix(p, tbase)))
            println("tf_prefix=" + str(has_prefix(base_of(p), "osmut-")))
            println("tf_exists=" + str(io.exists(p)))
            println("tf_chmod=" + show_os(os.chmod(p, 384)))
            println("tf_write=" + str(wrote(io.write_text(p, "hello"))))
            println("tf_size=" + str(size_is(p, 5)))
            println("tf_rename=" + ev(io.rename(p, p + ".r")))
            println("tf_rread=" + str(read_eq(p + ".r", "hello")))
            println("tf_remove=" + str(removed(io.remove(p + ".r"))))
        None:
            println("tf_some=false")
            println("tf_under=false")
            println("tf_prefix=false")
            println("tf_exists=false")
            println("tf_chmod=Failed")
            println("tf_write=false")
            println("tf_size=false")
            println("tf_rename=Failed")
            println("tf_rread=false")
            println("tf_remove=false")

    # temp dir: kind, chmod, nested write, chdir absolute, rename, remove
    match os.create_temp_dir("osmutd-"):
        Some(d):
            println("td_some=true")
            println("td_under=" + str(has_prefix(d, tbase)))
            println("td_prefix=" + str(has_prefix(base_of(d), "osmutd-")))
            println("td_isdir=" + str(ok_bool(io.is_dir(d))))
            println("td_chmod=" + show_os(os.chmod(d, 448)))
            println("td_write=" + str(wrote(io.write_text(d + "/n.txt", "n"))))
            println("td_chdir=" + show_os(os.chdir(d)))
            at_d := false
            match os.cwd():
                Ok(c): at_d = c == d
                Err(_): pass
            println("td_cwd_eq=" + str(at_d))
            println("td_rel=" + str(read_eq("n.txt", "n")))
            println("td_back=" + show_os(os.chdir(orig)))
            println("td_rename=" + ev(io.rename(d, d + ".r")))
            println("td_read=" + str(read_eq(d + ".r/n.txt", "n")))
            println("td_rmfile=" + str(removed(io.remove(d + ".r/n.txt"))))
            println("td_rmdir=" + str(removed(io.remove(d + ".r"))))
        None:
            println("td_some=false")
            println("td_under=false")
            println("td_prefix=false")
            println("td_isdir=false")
            println("td_chmod=Failed")
            println("td_write=false")
            println("td_chdir=Failed")
            println("td_cwd_eq=false")
            println("td_rel=false")
            println("td_back=Failed")
            println("td_rename=Failed")
            println("td_read=false")
            println("td_rmfile=false")
            println("td_rmdir=false")
    println("temp_bad_slash=" + str(show_opt(os.create_temp_file("bad/prefix")) == "none"))
    println("temp_bad_bslash=" + str(show_opt(os.create_temp_dir("bad" + chr(92) + "prefix")) == "none"))

    # Urani-style flow: virtual temp, chmod 0600, write, stat, rename, remove
    match os.create_temp_file("urani-"):
        Some(p):
            ok := show_os(os.chmod(p, 384)) == "Ok"
            ok = ok and wrote(io.write_text(p, "payload"))
            ok = ok and size_is(p, 7)
            ok = ok and read_eq(p, "payload")
            ok = ok and ev(io.rename(p, p + ".bak")) == "Ok"
            ok = ok and read_eq(p + ".bak", "payload")
            ok = ok and removed(io.remove(p + ".bak"))
            println("urani_flow=" + str(ok))
        None:
            println("urani_flow=false")

    # env: isolated overlay under memfs, real process env under twin
    ename := "TYCHO_MEMFS_OS_ENV"
    println("env_unset0=" + show_os(os.unset_env(ename)))
    println("env_absent=" + show_opt(os.env(ename)))
    rset := os.set_env(ename, "v1")
    vset := os.env(ename)
    println("env_set=" + show_os(rset) + " " + show_opt(vset))
    rempty := os.set_env(ename, "")
    vempty := os.env(ename)
    println("env_empty=" + show_os(rempty) + " " + show_opt(vempty))
    println("env_badname=" + show_opt(os.env("")) + " " + show_os(os.set_env("", "x")) + " " + show_os(os.set_env("A=B", "x")))
    rnul := os.set_env(ename, "a" + chr(0) + "b")
    vnul := os.env(ename)
    println("env_nul=" + show_os(rnul) + " " + show_opt(vnul))
    runset := os.unset_env(ename)
    vunset := os.env(ename)
    println("env_unset1=" + show_os(runset) + " " + show_opt(vunset))
    rreset := os.set_env(ename, "v2")
    vreset := os.env(ename)
    println("env_reset=" + show_os(rreset) + " " + show_opt(vreset))
    child := os.exec_out(["/bin/sh", "-c", "printf %s \"$TYCHO_MEMFS_OS_ENV\""])
    want_child := "v2"
    if memfs:
        want_child = ""
    println("env_child_isolated=" + str(child.out == want_child))
    runset2 := os.unset_env(ename)
    vunset2 := os.env(ename)
    println("env_unset2=" + show_os(runset2) + " " + show_opt(vunset2))

    # identity/pid: deterministic overrides; checks are false in real default
    println("pid_positive=" + str(os.pid() > 0))
    println("pid_fixed=" + str(os.pid() == 4242424))
    println("ppid_positive=" + str(os.ppid() > 0))
    println("ppid_fixed=" + str(os.ppid() == 4242423))
    println("uid_fixed=" + str(os.uid() == 31415))
    println("euid_fixed=" + str(os.euid() == 31416))
    println("gid_fixed=" + str(os.gid() == 31417))
    println("egid_fixed=" + str(os.egid() == 31418))

    # cleanup virtual/real fixture tree
    println("clean_link=" + str(removed(io.remove("osd/link"))))
    println("clean_dangle=" + str(removed(io.remove("osd/dangle"))))
    println("clean_file=" + str(removed(io.remove("osd/f.txt"))))
    println("clean_dir=" + str(removed(io.remove("osd/sub"))))
    println("clean_root=" + str(removed(io.remove("osd"))))
    println("memfs-os-ok")
EOF
"$TYCHO/tychoc" "$MO/fixture.ty" --emit-c -o "$MO/out" > "$MO/log" 2>&1 || { cat "$MO/log"; exit 1; }
shims=$("$TYCHO/tychoc" "$MO/fixture.ty" --print-shims)
CFLAGS="-O2 -fwrapv -std=c11"
if [ "${MEMFS_SAN:-0}" = 1 ]; then
    CFLAGS="$CFLAGS -g -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer"
fi
# shellcheck disable=SC2086
$CC $CFLAGS -o "$MO/bin" "$MO/out.c" $shims -lm > "$MO/cc.log" 2>&1 || { cat "$MO/cc.log"; exit 1; }
FIXED="TYCHO_FIXED_PID=4242424 TYCHO_FIXED_PPID=4242423 TYCHO_FIXED_UID=31415 TYCHO_FIXED_EUID=31416 TYCHO_FIXED_GID=31417 TYCHO_FIXED_EGID=31418"
# shellcheck disable=SC2086
( cd "$MO/stub-cwd" && env -i PATH="$PATH" TYCHO_MEMFS=1 TMPDIR="$MO/stub-tmp" $FIXED "$MO/bin" > "$MO/stub.out" 2>"$MO/stub.err" ) || { cat "$MO/stub.err"; exit 1; }
# shellcheck disable=SC2086
( cd "$MO/twin-cwd" && env -i PATH="$PATH" TMPDIR="$MO/twin-tmp" $FIXED "$MO/bin" > "$MO/twin.out" 2>"$MO/twin.err" ) || { cat "$MO/twin.err"; exit 1; }
if ! cmp -s "$MO/stub.out" "$MO/twin.out"; then
    echo "FAIL memfs_os: stub and twin outputs differ" >&2
    diff "$MO/stub.out" "$MO/twin.out" | head -80 >&2
    exit 1
fi
if [ -n "$(ls -A "$MO/stub-cwd")" ]; then
    echo "FAIL memfs_os: memfs run left files in cwd:" >&2
    ls -A "$MO/stub-cwd" >&2
    exit 1
fi
if [ -n "$(ls -A "$MO/twin-cwd")" ]; then
    echo "FAIL memfs_os: twin run left files in cwd:" >&2
    ls -A "$MO/twin-cwd" >&2
    exit 1
fi
if [ -n "$(ls -A "$MO/stub-tmp")" ]; then
    echo "FAIL memfs_os: memfs run wrote host TMPDIR:" >&2
    ls -A "$MO/stub-tmp" >&2
    exit 1
fi
if [ -n "$(ls -A "$MO/twin-tmp")" ]; then
    echo "FAIL memfs_os: twin left files in TMPDIR:" >&2
    ls -A "$MO/twin-tmp" >&2
    exit 1
fi
if ! grep -q '^memfs-os-ok$' "$MO/stub.out"; then
    echo "FAIL memfs_os: fixture did not complete" >&2
    tail -20 "$MO/stub.out" >&2
    exit 1
fi
for want in 'chmod_file=Ok' 'chmod_link=Ok' 'chmod_dangle=NotFound' 'cwd_absolute=true' \
    'rel_read=true' 'td_cwd_eq=true' 'tf_chmod=Ok' 'tf_remove=true' 'td_isdir=true' \
    'td_rmdir=true' 'urani_flow=true' 'env_set=Ok [v1]' 'env_empty=Ok []' \
    'env_unset1=Ok none' 'env_reset=Ok [v2]' 'env_child_isolated=true' \
    'env_unset2=Ok none' 'pid_fixed=true' 'uid_fixed=true'; do
    grep -Fqx "$want" "$MO/stub.out" || { echo "FAIL memfs_os: missing expected line: $want" >&2; exit 1; }
done
if ! grep -q '^pid_fixed=true$' "$MO/stub.out" || ! grep -q '^uid_fixed=true$' "$MO/stub.out"; then
    echo "FAIL memfs_os: fixed identity overrides did not apply" >&2
    exit 1
fi
# Repeat the stub in a fresh cwd: deterministic temp names and state reset
mkdir -p "$MO/stub2-cwd" "$MO/stub2-tmp"
# shellcheck disable=SC2086
( cd "$MO/stub2-cwd" && env -i PATH="$PATH" TYCHO_MEMFS=1 TMPDIR="$MO/stub2-tmp" $FIXED "$MO/bin" > "$MO/stub2.out" 2>"$MO/stub2.err" ) || { cat "$MO/stub2.err"; exit 1; }
cmp -s "$MO/stub.out" "$MO/stub2.out" || { echo "FAIL memfs_os: stub runs not deterministic" >&2; diff "$MO/stub.out" "$MO/stub2.out" | head -40 >&2; exit 1; }
[ -z "$(ls -A "$MO/stub2-cwd")" ] && [ -z "$(ls -A "$MO/stub2-tmp")" ] || { echo "FAIL memfs_os: repeated stub left host files" >&2; exit 1; }

# Real-mode control: no fixed overrides -> host pid/ids answer, fixture still exits 0
mkdir -p "$MO/real-cwd" "$MO/real-tmp"
( cd "$MO/real-cwd" && env -i PATH="$PATH" TMPDIR="$MO/real-tmp" "$MO/bin" > "$MO/real.out" 2>"$MO/real.err" ) || { cat "$MO/real.err"; exit 1; }
grep -q '^memfs-os-ok$' "$MO/real.out" || { echo "FAIL memfs_os: real-mode run did not complete" >&2; exit 1; }
grep -q '^pid_positive=true$' "$MO/real.out" || { echo "FAIL memfs_os: real pid not positive" >&2; exit 1; }
if grep -q '^pid_fixed=true$' "$MO/real.out" || grep -q '^uid_fixed=true$' "$MO/real.out"; then
    echo "FAIL memfs_os: real-mode run reported fixed identity values" >&2
    exit 1
fi
if ! grep -q '^env_child_isolated=true$' "$MO/real.out"; then
    echo "FAIL memfs_os: real-mode env did not reach child process" >&2
    exit 1
fi
[ -z "$(ls -A "$MO/real-cwd")" ] && [ -z "$(ls -A "$MO/real-tmp")" ] || { echo "FAIL memfs_os: real run left files" >&2; exit 1; }

echo "ok   memfs_os: $(wc -l < "$MO/stub.out" | tr -d ' ') checks, stub == twin, fixed overrides, real control, cwd/TMPDIR clean"
