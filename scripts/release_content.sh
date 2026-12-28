# What is INSIDE the release archive -- not whether the script that built it
# exited 0. `make release-check` rebuilds both archives and asserts only that two
# builds are byte-identical (`Makefile@release-check`), which is green for an
# archive containing the wrong compiler, four .exe files that cannot start, and
# no runtime/ directory. All three shipped; commit 7534812f found them by hand.
#
# Usage:
#   sh scripts/release_content.sh              build both archives, then check them
#   sh scripts/release_content.sh --selfcheck  the two package defects, each
#                                              rebuilt for real and each required
#                                              to redden the leg that names it
#   RELEASE_CONTENT_SLOW=1 sh scripts/release_content.sh --selfcheck
#                                              also run the two mingw
#                                              cross-build controls
#
# If a wine lane was killed mid-run, `wineserver -k` first.
set -u
cd "$(dirname "$0")/.." || exit 2
. ./scripts/shlib.sh          # `timeout` is not in the macOS base system
root="$(pwd)"
export LD_PRELOAD=

MINGWCC="$(command -v x86_64-w64-mingw32-gcc || true)"
OBJDUMP="$(command -v x86_64-w64-mingw32-objdump || command -v objdump || true)"
WINE="$(command -v wine64 || command -v wine || true)"
W="env -u LD_PRELOAD WINEDEBUG=-all $WINE"

fail=0
legs=0
ok()   { legs=$((legs + 1)); echo "   ok  $*"; }
bad()  { legs=$((legs + 1)); fail=$((fail + 1)); echo "FAIL $*"; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/src"
printf 'package main\nimport "core:strings"\nfn main():\n    println(strings.to_upper("release ok"))\n' > "$T/src/t.ty"

# Windows system DLLs, which the archive is not expected to carry. Anything else
# an .exe imports must be a file in the archive, or the .exe cannot start:
# libwinpthread-1.dll was imported by all four and carried by none.
sysdll=" kernel32.dll msvcrt.dll advapi32.dll user32.dll ws2_32.dll shell32.dll bcrypt.dll ucrtbase.dll "

# ---------------------------------------------------------------- shared legs

# --print-shims from the packaged compiler answers with the paths the COMPILER
# resolved. Since the argv0 fix those are absolute WINDOWS paths (`Z:\dir\...`)
# whenever wine hands the exe its full path, which a real Windows cc takes and
# this Linux cross-gcc cannot; Z: is wine's root, so dropping the drive and
# flipping the separators gives the same file back as a POSIX path.
winshims() {
    ( cd "$1" && env -u TYCHO_CORELIB $W "$2" "$3" --print-shims 2>/dev/null ) \
        | tr -d '\r' | tr '\\\\' '/' | sed 's/^[A-Za-z]://' | tr '\n' ' '
}

# Every .exe's imports, against the allowlist plus whatever the archive carries.
check_imports() {
    st="$1"; tag="$2"
    carried=""
    for f in "$st"/*.dll; do [ -e "$f" ] && carried="$carried $(basename "$f" | tr 'A-Z' 'a-z')"; done
    for exe in "$st"/*.exe; do
        [ -e "$exe" ] || { bad "$tag: no .exe in the archive"; return; }
        miss=""
        for d in $("$OBJDUMP" -p "$exe" | sed -n 's/.*DLL Name: //p' | sort -u); do
            l="$(echo "$d" | tr 'A-Z' 'a-z')"
            case "$sysdll$carried " in *" $l "*) ;; *) miss="$miss $d" ;; esac
        done
        if [ -n "$miss" ]; then
            bad "$tag: $(basename "$exe") imports a DLL the archive does not carry:$miss"
        else
            ok "$tag: $(basename "$exe") imports only DLLs the archive can rely on"
        fi
    done
}

# Layout + the runtime's identity. tychoc1 COPIES runtime/tycho_rt.c into its
# output at emit time rather than embedding it, so a missing or drifted file is
# a compiler that dies on the first program a user compiles.
check_layout() {
    st="$1"; tag="$2"; shift 2
    for want in "$@"; do
        [ -e "$st/$want" ] && ok "$tag: $want present" || bad "$tag: $want MISSING from the archive"
    done
    if [ -f "$st/runtime/tycho_rt.c" ]; then
        cmp -s "$st/runtime/tycho_rt.c" "$root/runtime/tycho_rt.c" \
            && ok "$tag: runtime/tycho_rt.c identical to the repo's" \
            || bad "$tag: runtime/tycho_rt.c DIFFERS from runtime/tycho_rt.c"
    fi
    if [ -f "$st/runtime/tycho_llvm_rt.c" ]; then
        cmp -s "$st/runtime/tycho_llvm_rt.c" "$root/runtime/tycho_llvm_rt.c" \
            && ok "$tag: runtime/tycho_llvm_rt.c identical to the repo's" \
            || bad "$tag: runtime/tycho_llvm_rt.c DIFFERS from runtime/tycho_llvm_rt.c"
    fi
}

# ---------------------------------------------------- native portability legs
#
# The mingw leg has STARTED every .exe under wine since 2026-09-05; nothing ever
# started the native binaries, and that asymmetry is why a glibc floor shipped
# unseen. This host's `cc` defaults to __STDC_VERSION__ 202311L, glibc redirects
# strtol to __isoc23_strtol@GLIBC_2.38, and tychofmt/tycho-lsp/tycho-debug then
# refuse to start on Debian 12 (2.36), Ubuntu 22.04 (2.35) and Rocky 9 (2.34).
# The gate's assertion is the SYMBOL TABLE, not a container: `objdump -T` and the
# maximum GLIBC_ version in it, which is exactly what the dynamic loader compares.
# 2.17 is the ceiling because it predates every distro still receiving updates;
# a -static-pie binary has no versioned GLIBC symbol at all and reads as "none".
maxglibc="2.17"

# Every regular executable directly in the archive root. corelib/ carries .ty and
# .c sources only, so the root is the whole shipped executable set.
archive_exes() {
    for f in "$1"/*; do
        [ -f "$f" ] && [ -x "$f" ] && printf '%s\n' "$f"
    done
}

glibc_floor() {
    v="$("$OBJDUMP" -T "$1" 2>/dev/null | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -1)"
    [ -n "$v" ] && printf '%s' "$v" || printf 'none'
}

check_native_start() {
    st="$1"; tag="$2"
    n=0
    for exe in $(archive_exes "$st"); do
        n=$((n + 1))
        err="$(timeout 20 "$exe" --version </dev/null 2>&1 >/dev/null)"; rc=$?
        # A loader failure is the whole subject: rc 127 plus ld.so's own words.
        case "$err" in
            *"not found"*GLIBC*|*GLIBC*"not found"*|*"error while loading shared libraries"*)
                bad "$tag: $(basename "$exe") does not START on this host -- $(printf '%s' "$err" | head -1)" ;;
            *)
                [ "$rc" -eq 127 ] \
                    && bad "$tag: $(basename "$exe") exited 127 (not executed)" \
                    || ok "$tag: $(basename "$exe") starts (exit $rc)" ;;
        esac
    done
    [ "$n" -ge 4 ] && ok "$tag: $n executables in the archive were started" \
                   || bad "$tag: only $n executables found in the archive -- the start legs cover almost nothing"
}

check_native_glibc() {
    st="$1"; tag="$2"
    for exe in $(archive_exes "$st"); do
        f="$(glibc_floor "$exe")"
        if [ "$f" = "none" ]; then
            ok "$tag: $(basename "$exe") needs no versioned glibc symbol (statically linked)"
        elif [ "$(printf '%s\n%s\n' "$f" "$maxglibc" | sort -V | tail -1)" = "$maxglibc" ]; then
            ok "$tag: $(basename "$exe") glibc floor $f (<= $maxglibc)"
        else
            bad "$tag: $(basename "$exe") requires GLIBC_$f, above the $maxglibc ceiling -- it cannot start on an older distro"
        fi
    done
}

# ------------------------------------------------------------- native archive

# The DARWIN analogue of check_native_glibc. There are no versioned glibc symbols
# in a Mach-O binary, so glibc_floor() returns "none" and the glibc leg would
# congratulate the archive for being "statically linked" -- a sentence that is
# false twice over: macOS has no static libc, and these binaries are dynamically
# linked against libSystem. A leg that cannot fail on a platform is worse than no
# leg, because it reads in the log exactly like one that passed.
#
# Three things actually decide whether this tarball runs on someone else's Mac:
#
#   [1] the ARCHITECTURE is the one the name promises -- an x86-64 binary in a
#       -arm64 archive runs under Rosetta if it is installed and not at all if it
#       is not, and either way it is not what was shipped.
#   [2] NOTHING OUTSIDE THE SYSTEM is linked. This is the classic macOS packaging
#       failure: the build box has Homebrew, the binary picks up
#       /opt/homebrew/lib/..., and the archive works everywhere except on a
#       machine that does not have that library at that path -- which is every
#       machine that is not the build box.
#   [3] the MINIMUM OS is reported. `minos` is the true floor here, exactly as
#       GLIBC_x.y is on Linux: a binary built on macOS 27 does not start on 15.
#       It is REPORTED rather than gated because this project has no macOS
#       deployment-target policy to check it against -- inventing a ceiling here
#       would be asserting a decision nobody made. See FRICTION 109.
check_native_darwin() {
    st="$1"; tag="$2"; want_arch="$3"
    for exe in $(archive_exes "$st"); do
        b="$(basename "$exe")"
        a="$(lipo -archs "$exe" 2>/dev/null || echo unknown)"
        [ "$a" = "$want_arch" ] && ok "$tag: $b is Mach-O $a"                                 || bad "$tag: $b is '$a', but the archive name says $want_arch"
        ext="$(otool -L "$exe" 2>/dev/null | tail -n +2 | awk '{print $1}' \
               | grep -vE '^(/usr/lib/|/System/)' || true)"
        [ -z "$ext" ] && ok "$tag: $b links only system libraries"                       || bad "$tag: $b links OUTSIDE the system, so it needs a path the user may not have: $(printf '%s' "$ext" | tr '\n' ' ')"
        mo="$(otool -l "$exe" 2>/dev/null | awk '/LC_BUILD_VERSION/{f=1} f&&/^ *minos/{print $2; exit}')"
        [ -n "$mo" ] && ok "$tag: $b needs macOS $mo or newer (reported, not gated -- no deployment-target policy exists)"                      || bad "$tag: $b carries no LC_BUILD_VERSION, so its minimum macOS is unknowable"
    done
}

check_native() {
    st="$1"; ver="$2"
    check_layout "$st" native tychoc tychofmt tycho-lsp tycho-debug corelib runtime/tycho_rt.c runtime/tycho_llvm_rt.c README.md LICENSE
    check_native_start "$st" native
    case "$(uname -s)" in
        Darwin) check_native_darwin "$st" native "$(uname -m)" ;;
        *)      check_native_glibc  "$st" native ;;
    esac

    v="$("$st/tychoc" --version 2>/dev/null | awk '{print $2}')"
    [ "$v" = "$ver" ] && ok "native: the packaged tychoc reports $ver" \
                      || bad "native: the packaged tychoc reports '$v', expected '$ver'"

    # Which compiler is in the box: the packaged binary must emit the same C as
    # the local self-hosted compiler.
    ( cd "$st" && ./tychoc "$root/bench/treewalk.ty" --emit-c -o "$T/nat_pkg" ) >/dev/null 2>&1
    ./tychoc1 "$root/bench/treewalk.ty" --emit-c -o "$T/nat_c1" >/dev/null 2>&1
    cmp -s "$T/nat_pkg.c" "$T/nat_c1.c" \
        && ok "native: the packaged tychoc IS the local self-hosted compiler (emit byte-identical)" \
        || bad "native: the packaged tychoc is NOT the local self-hosted compiler (emit differs)"

    # corelib found beside the binary, from a cwd that is not the repo.
    ( cd "$st" && env -u TYCHO_CORELIB ./tychoc "$T/src/t.ty" -o "$T/nat_t" ) >/dev/null 2>&1
    out="$("$T/nat_t" 2>/dev/null || true)"
    [ "$out" = "RELEASE OK" ] && ok "native: compiled and RAN a core:strings program with no TYCHO_CORELIB" \
                              || bad "native: the packaged compiler did not build+run a core:strings program (got '$out')"

    # A backslash is a legal byte in a POSIX filename, so `dir_of` may not cut on
    # it here -- `back\slash.ty` importing `./p` resolves only while the whole
    # name is ONE component. This is the half the mingw leg below cannot see, and
    # the reason the Windows fix is guarded rather than unconditional.
    rm -rf "$T/bs"; mkdir -p "$T/bs/p"
    printf 'package p\nfn hi() -> string:\n    return "POSIX OK"\n' > "$T/bs/p/p.ty"
    printf 'package main\nimport "./p"\nfn main():\n    println(p.hi())\n' > "$T/bs/back\\slash.ty"
    ( cd "$st" && env -u TYCHO_CORELIB ./tychoc "$T/bs/back\\slash.ty" -o "$T/bs/out" ) >/dev/null 2>&1
    out="$("$T/bs/out" 2>/dev/null || true)"
    [ "$out" = "POSIX OK" ] && ok "native: a source path with a literal backslash did compile (one filename, not two components)" \
                            || bad "native: a source path with a literal backslash did not compile (got '$out') -- dir_of is cutting on a POSIX filename byte"
}

# ------------------------------------------------------------- mingw archive

check_mingw() {
    st="$1"; ver="$2"
    check_layout "$st" mingw tychoc.exe tychofmt.exe tycho-lsp.exe tycho-debug.exe corelib runtime/tycho_rt.c runtime/tycho_llvm_rt.c README.md LICENSE
    check_imports "$st" mingw

    # An import the loader cannot satisfy is exit 53 under wine, and that is what
    # every .exe this loop shipped before 2026-09-05 did. --version is not a flag
    # tycho-debug takes, so the assertion is that the process STARTED, not that
    # it succeeded.
    # A wedged wine prefix answers this probe in minutes at 0% CPU, and the
    # probe only needs the loader to resolve the imports (exit 53 is the
    # failure), so it is capped like the native leg's. The shlib timeout is a
    # perl alarm on hosts without gtimeout: it reports 142, not 124.
    for exe in "$st"/*.exe; do
        timeout 20 $W "$exe" --version </dev/null >/dev/null 2>&1; rc=$?
        if [ "$rc" -eq 53 ]; then
            bad "mingw: $(basename "$exe") does not start under wine (exit 53 -- a DLL is missing)"
        elif [ "$rc" -eq 124 ] || [ "$rc" -eq 142 ]; then
            ok "mingw: $(basename "$exe") starts under wine (still running at the 20s cap)"
        else
            ok "mingw: $(basename "$exe") starts under wine (exit $rc)"
        fi
    done

    v="$(timeout 20 $W "$st/tychoc.exe" --version </dev/null 2>/dev/null | awk '{print $2}')"
    [ "$v" = "$ver" ] && ok "mingw: the packaged tychoc.exe reports $ver" \
                      || bad "mingw: the packaged tychoc.exe reports '$v', expected '$ver'"

    # Same identity question as the native leg: the packaged binary must emit the
    # same C as the local self-hosted compiler.
    rm -f "$T/win_pkg.c"
    ( cd "$st" && $W ./tychoc.exe "$root/bench/treewalk.ty" --emit-c -o "$T/win_pkg" ) >/dev/null 2>&1
    ./tychoc1 "$root/bench/treewalk.ty" --emit-c -o "$T/win_c1" >/dev/null 2>&1
    if [ ! -s "$T/win_pkg.c" ]; then
        bad "mingw: the packaged tychoc.exe emitted nothing for bench/treewalk.ty (a missing runtime/ dies here)"
    else
        cmp -s "$T/win_pkg.c" "$T/win_c1.c" \
            && ok "mingw: the packaged tychoc.exe IS the local self-hosted compiler (emit byte-identical)" \
            || bad "mingw: the packaged tychoc.exe is NOT the local self-hosted compiler (emit differs)"
    fi

    # The whole route: emit under wine with corelib beside the binary, link with
    # whatever shims the packaged compiler names (empty for a pure core:strings
    # program), and RUN the result.
    rm -f "$T/win_t.c" "$T/win_t.exe"
    ( cd "$st" && env -u TYCHO_CORELIB $W ./tychoc.exe "$T/src/t.ty" --emit-c -o "$T/win_t" ) >/dev/null 2>&1
    shims="$(winshims "$st" ./tychoc.exe "$T/src/t.ty")"
    out=""
    if [ -s "$T/win_t.c" ]; then
        # shellcheck disable=SC2086
        ( cd "$st" && "$MINGWCC" -O1 -fwrapv -static -pthread -o "$T/win_t.exe" "$T/win_t.c" $shims -lm ) 2>/dev/null
        out="$($W "$T/win_t.exe" 2>/dev/null | tr -d '\r' || true)"
    fi
    [ "$out" = "RELEASE OK" ] && ok "mingw: emitted, linked and RAN a core:strings program under wine with no TYCHO_CORELIB" \
                              || bad "mingw: the packaged compiler did not build+run a core:strings program under wine (got '$out')"

    # The same route from a FOREIGN cwd, naming the .exe by an absolute path --
    # tychoc.exe on PATH, which is the only shape a Windows user who installed
    # tycho actually types. Every leg above cd's into the archive first, which is
    # why `compiler/types/load.ty@dir_of` cutting on '/' alone was invisible: wine
    # hands the program `Z:\...\tychoc.exe` as argv[0], that returned ".", and the
    # corelib and runtime fallbacks beside the binary were both dead.
    rm -f "$T/far_t.c" "$T/far_t.exe"
    ( cd "$T/src" && env -u TYCHO_CORELIB $W "$st/tychoc.exe" t.ty --emit-c -o "$T/far_t" ) >/dev/null 2>&1
    out=""
    if [ ! -s "$T/far_t.c" ]; then
        out="(nothing emitted)"
    elif ! grep -q arena_alloc_slow "$T/far_t.c"; then
        # A separate assertion on purpose: corelib_root and write_runtime are two
        # independent argv0-relative fallbacks and either can die on its own.
        out="(emitted, but the runtime was not copied in)"
    else
        shims="$(winshims "$T/src" "$st/tychoc.exe" t.ty)"
        # shellcheck disable=SC2086
        "$MINGWCC" -O1 -fwrapv -static -pthread -o "$T/far_t.exe" "$T/far_t.c" $shims -lm 2>/dev/null
        out="$($W "$T/far_t.exe" 2>/dev/null | tr -d '\r' || true)"
    fi
    [ "$out" = "RELEASE OK" ] && ok "mingw: tychoc.exe named by absolute path from a foreign cwd built and RAN the same program" \
                              || bad "mingw: tychoc.exe from a foreign cwd could not build a core:strings program (got '$out') -- argv0-relative lookup is dead"

    # The SOURCE path spelled the way a Windows shell hands it over --
    # `tychoc.exe C:\proj\main.ty`. Every leg above names the source POSIX-style,
    # so none of them can see this: `compiler/types/load.ty@dir_of` cut on '/'
    # alone, answered ".", and the compile died before reading a byte.
    rm -f "$T/bsrc.c" "$T/bsrc.exe"
    wsrc="Z:$(printf '%s' "$T/src/t.ty" | tr '/' '\\')"
    ( cd "$st" && env -u TYCHO_CORELIB $W ./tychoc.exe "$wsrc" --emit-c -o "$T/bsrc" ) >/dev/null 2>&1
    out=""
    if [ ! -s "$T/bsrc.c" ]; then
        out="(nothing emitted)"
    else
        shims="$(winshims "$st" ./tychoc.exe "$wsrc")"
        # shellcheck disable=SC2086
        "$MINGWCC" -O1 -fwrapv -static -pthread -o "$T/bsrc.exe" "$T/bsrc.c" $shims -lm 2>/dev/null
        out="$($W "$T/bsrc.exe" 2>/dev/null | tr -d '\r' || true)"
    fi
    [ "$out" = "RELEASE OK" ] && ok "mingw: a BACKSLASH source path (Windows-spelled, drive and all) built and RAN the same program" \
                              || bad "mingw: a backslash source path could not build a core:strings program (got '$out') -- dir_of does not cut on '\\' on Windows"
}

# ------------------------------------------------------------------ selfcheck
#
# Each control rebuilds the real defect rather than simulating it, asserts the
# substitution landed, and requires the named leg to redden.

ctl_pass=0; ctl_fail=0
ctl() {
    what="$1"; want="$2"; log="$3"
    if grep -q "$want" "$log"; then
        ctl_pass=$((ctl_pass + 1)); echo "   ok  control: $what reddens the lane -- $(grep -m1 "$want" "$log")"
    else
        ctl_fail=$((ctl_fail + 1)); echo "FAIL control: $what did NOT redden the lane (expected a leg matching /$want/)"
    fi
}

selfcheck() {
    ver="$1"; base="$2"
    echo ">> selfcheck: the two package defects commit 7534812f found by hand, plus the argv0 one"

    # [C2] -pthread with no -static. The link line is release.sh's own, minus the
    # one flag; the .exe then imports libwinpthread-1.dll, which nothing carries.
    c="$T/c2"; rm -rf "$c"; cp -r "$base" "$c"
    ./tychoc tools/tychofmt.ty --emit-c -o "$T/fmt" >/dev/null 2>&1
    "$MINGWCC" -O2 -fwrapv -pthread -o "$c/tychofmt.exe" "$T/fmt.c" -lm 2>/dev/null
    if "$OBJDUMP" -p "$c/tychofmt.exe" 2>/dev/null | grep -qi winpthread; then
        echo "   substitution applied: $c/tychofmt.exe imports $("$OBJDUMP" -p "$c/tychofmt.exe" | sed -n 's/.*DLL Name: //p' | grep -i winpthread)"
        ( fail=0; legs=0; check_mingw "$c" "$ver" ) > "$T/c2.log" 2>&1
        ctl "-static dropped from the link line" "imports a DLL the archive does not carry" "$T/c2.log"
        ctl "-static dropped from the link line (the .exe cannot start)" "exit 53" "$T/c2.log"
    else
        echo "FAIL control: the -static-less rebuild did not import winpthread; the control is dead"
        ctl_fail=$((ctl_fail + 1))
    fi

    # [C3] no runtime/ directory, which is what the mingw leg staged until
    # 7534812f. The emit legs die: tychoc1 copies the runtime in at emit time.
    c="$T/c3"; rm -rf "$c"; cp -r "$base" "$c"; rm -rf "$c/runtime"
    if [ ! -e "$c/runtime" ]; then
        echo "   substitution applied: $c/runtime removed"
        ( fail=0; legs=0; check_mingw "$c" "$ver" ) > "$T/c3.log" 2>&1
        ctl "runtime/ removed from the archive" "runtime/tycho_rt.c MISSING" "$T/c3.log"
        ctl "runtime/ removed from the archive (the compiler dies on the first program)" "emitted nothing" "$T/c3.log"
    fi

    if [ "${RELEASE_CONTENT_SLOW:-0}" = 1 ]; then
    # [C4] dir_of cutting on '/' alone, which is what compiler/types/load.ty did
    # until 2026-09-05. Rebuilt for real from a mutated copy of the compiler, so
    # the leg is scored against the actual defect rather than a simulation.
    c="$T/c4"; rm -rf "$c"; cp -r "$base" "$c"
    rm -rf "$T/c4src"; mkdir -p "$T/c4src"; cp -r compiler corelib "$T/c4src/"
    sed 's/if p\[i\] == 47 or p\[i\] == 92:/if p[i] == 47:/' "$T/c4src/compiler/types/load.ty" > "$T/c4.patched" && mv "$T/c4.patched" "$T/c4src/compiler/types/load.ty"
    if grep -q 'p\[i\] == 47 or p\[i\] == 92' "$T/c4src/compiler/types/load.ty"; then
        echo "FAIL control: the exe_dir_of mutation did not apply"; ctl_fail=$((ctl_fail + 1))
    else
        echo "   substitution applied: exe_dir_of in $T/c4src cuts on 47 only ($(grep -c 'p\[i\] == 92' "$T/c4src/compiler/types/load.ty") backslash tests left)"
        ./tychoc "$T/c4src/compiler/main.ty" --emit-c -o "$T/c4c" >/dev/null 2>&1
        # shellcheck disable=SC2086
        "$MINGWCC" -O1 -fwrapv -static -pthread -o "$c/tychoc.exe" "$T/c4c.c" \
            $(./tychoc "$T/c4src/compiler/main.ty" --print-shims 2>/dev/null | tr '\n' ' ') -lm 2>/dev/null
        ( fail=0; legs=0; check_mingw "$c" "$ver" ) > "$T/c4.log" 2>&1
        ctl "dir_of cutting on '/' alone" "argv0-relative lookup is dead" "$T/c4.log"
        grep -q "^   ok  mingw: emitted, linked and RAN a core:strings program" "$T/c4.log" \
            && { ctl_pass=$((ctl_pass + 1)); echo "   ok  control: the mutated compiler still works with cwd = the archive, so the leg above is about the CWD"; } \
            || { ctl_fail=$((ctl_fail + 1)); echo "FAIL control: the mutated compiler fails from the archive cwd too -- C4 is not isolating the argv0 path"; }
    fi

    # [C5] dir_of ignoring '\' on Windows, which is what it did until 2026-09-06.
    # The mingw twin of C4: same function, the SOURCE path rather than argv0.
    c="$T/c5"; rm -rf "$c"; cp -r "$base" "$c"
    rm -rf "$T/c5src"; mkdir -p "$T/c5src"; cp -r compiler corelib "$T/c5src/"
    sed 's/win := os.is_windows()/win := false/' "$T/c5src/compiler/types/load.ty" > "$T/c5.patched" && mv "$T/c5.patched" "$T/c5src/compiler/types/load.ty"
    rm -f "$c/tychoc.exe"
    if grep -q 'win := os.is_windows()' "$T/c5src/compiler/types/load.ty"; then
        echo "FAIL control: the dir_of mutation did not apply"; ctl_fail=$((ctl_fail + 1))
    else
        echo "   substitution applied: dir_of in $T/c5src answers the host predicate false ($(grep -c 'win := false' "$T/c5src/compiler/types/load.ty") site)"
        ./tychoc "$T/c5src/compiler/main.ty" --emit-c -o "$T/c5c" >/dev/null 2>&1
        # shellcheck disable=SC2046
        "$MINGWCC" -O1 -fwrapv -static -pthread -o "$c/tychoc.exe" "$T/c5c.c" \
            $(./tychoc "$T/c5src/compiler/main.ty" --print-shims 2>/dev/null | tr '\n' ' ') -lm 2>/dev/null
        [ -s "$c/tychoc.exe" ] || { echo "FAIL control: the C5 mutant did not BUILD -- the control is dead"; ctl_fail=$((ctl_fail + 1)); }
        ( fail=0; legs=0; check_mingw "$c" "$ver" ) > "$T/c5.log" 2>&1
        ctl "dir_of ignoring a backslash SOURCE path" "backslash source path could not build" "$T/c5.log"
        grep -q "^   ok  mingw: tychoc.exe named by absolute path from a foreign cwd" "$T/c5.log" \
            && { ctl_pass=$((ctl_pass + 1)); echo "   ok  control: the same mutant still builds a POSIX-spelled source path, so C5 is isolating the SOURCE path"; } \
            || { ctl_fail=$((ctl_fail + 1)); echo "FAIL control: the C5 mutant fails the POSIX-spelled legs too -- C5 is not isolating the source path"; }
    fi

    else
        echo "   ..  skip C4/C5: the mingw cross-build of the mutated compiler is slow; set RELEASE_CONTENT_SLOW=1 to run them"
    fi

    # [C6] the fix OVERSHOOTING: dir_of cutting on '\' with no host guard. No
    # Windows leg can see this one -- what breaks is the POSIX filename.
    c="$T/c6"; rm -rf "$c"; cp -r "$nats" "$c"
    rm -rf "$T/c6src"; mkdir -p "$T/c6src"; cp -r compiler corelib "$T/c6src/"
    # `win := true` deletes the only `os.` use in this file, and an unused import
    # is an ERROR here -- so the import goes with it or the mutant does not build
    # and the control is dead (it was, until 2026-09-10: the C6 leg was scoring a
    # log written by a compiler that had never been produced).
    sed 's/win := os.is_windows()/win := true/' "$T/c6src/compiler/types/load.ty" > "$T/c6.patched" && mv "$T/c6.patched" "$T/c6src/compiler/types/load.ty"
    rm -f "$c/tychoc"
    if grep -q 'win := os.is_windows()' "$T/c6src/compiler/types/load.ty"; then
        echo "FAIL control: the unconditional-cut mutation did not apply"; ctl_fail=$((ctl_fail + 1))
    else
        echo "   substitution applied: dir_of in $T/c6src answers the host predicate true ($(grep -c 'win := true' "$T/c6src/compiler/types/load.ty") site), so it cuts on 92 everywhere"
        # A dead mutant must not ALSO score its leg green: check_native would run
        # the archive's own unmutated tychoc, whose log carries the very message
        # ctl greps for, so the leg passed for exactly the wrong reason.
        if ./tychoc "$T/c6src/compiler/main.ty" -o "$c/tychoc" >/dev/null 2>&1 && [ -x "$c/tychoc" ]; then
            ( fail=0; legs=0; check_native "$c" "$ver" ) > "$T/c6.log" 2>&1
            ctl "dir_of cutting on a POSIX filename's backslash" "literal backslash did not compile" "$T/c6.log"
        else
            echo "FAIL control: the C6 mutant did not BUILD -- the control is dead"; ctl_fail=$((ctl_fail + 1))
        fi
    fi

    # [C7] the glibc floor: one tool rebuilt WITHOUT Makefile:TOOL_CFLAGS, which is
    # exactly how tychofmt/tycho-lsp/tycho-debug were built until 2026-09-06. Not a
    # simulation -- the same tychoc1 on the same source, one flag removed.
    c="$T/c7"; rm -rf "$c"; cp -r "$nats" "$c"
    rm -f "$c/tychofmt"
    env -u TYCHO_CFLAGS ./tychoc1 tools/tychofmt.ty -o "$c/tychofmt" >/dev/null 2>&1
    f7="$(glibc_floor "$c/tychofmt")"
    if [ ! -x "$c/tychofmt" ]; then
        echo "FAIL control: the C7 rebuild did not produce a binary -- the control is dead"; ctl_fail=$((ctl_fail + 1))
    elif [ "$f7" = "none" ] || [ "$(printf '%s\n%s\n' "$f7" "$maxglibc" | sort -V | tail -1)" = "$maxglibc" ]; then
        echo "FAIL control: tychofmt rebuilt without -static-pie has floor '$f7', at or under the $maxglibc ceiling -- this host's cc does not reproduce the defect, so C7 proves nothing"
        ctl_fail=$((ctl_fail + 1))
    else
        echo "   substitution applied: $c/tychofmt rebuilt with no TOOL_CFLAGS requires GLIBC_$f7 ($("$OBJDUMP" -T "$c/tychofmt" | grep -o '__isoc23_[a-z]*' | sort -u | tr '\n' ' ')), against $(glibc_floor "$nats/tychofmt") in the archive"
        ( fail=0; legs=0; check_native "$c" "$ver" ) > "$T/c7.log" 2>&1
        ctl "one tool built without -static-pie" "tychofmt requires GLIBC_$f7, above the $maxglibc ceiling" "$T/c7.log"
        grep -q "^   ok  native: tychoc needs no versioned glibc symbol" "$T/c7.log" \
            && { ctl_pass=$((ctl_pass + 1)); echo "   ok  control: the other three binaries in the same archive stay green, so the leg names the ONE that regressed"; } \
            || { ctl_fail=$((ctl_fail + 1)); echo "FAIL control: C7 reddens binaries it did not touch -- the leg is not per-binary"; }
    fi

    # And the revert: the untouched archive must still be clean, or every control
    # above is measuring a lane that reddens for everything.
    ( fail=0; legs=0; check_mingw "$base" "$ver" ) > "$T/c0.log" 2>&1
    if grep -q '^FAIL' "$T/c0.log"; then
        echo "FAIL control: the UNMUTATED archive reddens -- the three controls above prove nothing"
        sed -n 's/^FAIL/     FAIL/p' "$T/c0.log"
        ctl_fail=$((ctl_fail + 1))
    else
        ctl_pass=$((ctl_pass + 1)); echo "   ok  control: the unmutated archive stays clean"
    fi

    ( fail=0; legs=0; check_native "$nats" "$ver" ) > "$T/c0n.log" 2>&1
    if grep -q '^FAIL' "$T/c0n.log"; then
        echo "FAIL control: the UNMUTATED native archive reddens -- C6 proves nothing"
        sed -n 's/^FAIL/     FAIL/p' "$T/c0n.log"
        ctl_fail=$((ctl_fail + 1))
    else
        ctl_pass=$((ctl_pass + 1)); echo "   ok  control: the unmutated native archive stays clean"
    fi

    echo "release-content selfcheck: $ctl_pass ok, $ctl_fail failed"
    [ "$ctl_fail" -eq 0 ] || exit 1
    exit 0
}

# The controls for check_native_darwin. Its three legs all PASS on a correct
# archive, and a leg that has only ever been seen passing is indistinguishable
# from a leg that cannot fail -- which is precisely what check_native_glibc was
# on this platform before today. So each one is driven against a binary built to
# break it:
#
#   [d1] an x86_64 binary in an arm64 archive     -> the architecture leg
#   [d2] a binary linked against Homebrew         -> the external-library leg
#   [d3] the unmutated archive stays clean        -> the control's control
#
# [d2] is the one worth the trouble. It is the classic macOS packaging failure --
# the build box has Homebrew, the binary quietly picks up /opt/homebrew/..., and
# the tarball runs everywhere except on a machine that is not the build box.
selfcheck_darwin() {
    nats="$1"
    cp=0; cf=0
    tmp="$T/dsc"; mkdir -p "$tmp"
    printf 'int main(void){return 0;}\n' > "$tmp/c.c"

    dleg() {   # $1 label, $2 the mutated exe, $3 = the string its FAIL must contain
        out="$( fail=0; legs=0; check_native_darwin "$2" native "$(uname -m)" 2>&1 )"
        case "$out" in
            *FAIL*"$3"*) cp=$((cp + 1)); echo "   ok  control: $1" ;;
            *) cf=$((cf + 1)); echo "FAIL control: $1 did NOT redden"; printf '%s\n' "$out" | sed 's/^/     /' ;;
        esac
    }

    if clang -arch x86_64 "$tmp/c.c" -o "$tmp/a1/tychoc" 2>/dev/null \
       || { mkdir -p "$tmp/a1" && clang -arch x86_64 "$tmp/c.c" -o "$tmp/a1/tychoc" 2>/dev/null; }; then
        dleg "[d1] an x86_64 binary in an arm64 archive" "$tmp/a1" "the archive name says"
    else
        echo "   ..  skip [d1]: this clang cannot target x86_64"
    fi

    lib="$(ls /opt/homebrew/lib/*.dylib 2>/dev/null | head -1)"
    if [ -n "$lib" ]; then
        mkdir -p "$tmp/a2"
        clang "$tmp/c.c" -o "$tmp/a2/tychoc" "$lib" 2>/dev/null \
            && dleg "[d2] a binary linked against Homebrew" "$tmp/a2" "links OUTSIDE the system" \
            || echo "   ..  skip [d2]: could not link the probe against $lib"
    else
        echo "   ..  skip [d2]: no Homebrew dylib on this host to link against"
    fi

    out="$( fail=0; legs=0; check_native_darwin "$nats" native "$(uname -m)" 2>&1 )"
    case "$out" in
        *FAIL*) cf=$((cf + 1)); echo "FAIL control: the UNMUTATED archive reddens -- [d1]/[d2] prove nothing"
                printf '%s\n' "$out" | sed -n 's/^FAIL/     FAIL/p' ;;
        *) cp=$((cp + 1)); echo "   ok  control: [d3] the unmutated archive stays clean" ;;
    esac

    echo "release-content darwin selfcheck: $cp ok, $cf failed"
    [ "$cf" -eq 0 ] || exit 1
    exit 0
}

# ----------------------------------------------------------------------- main

# THE TWO LEGS ARE INDEPENDENT AND ARE NO LONGER GATED TOGETHER. Until
# 2026-09-19 this script exited at the first missing Windows tool, BEFORE
# check_native ran -- so on any host without wine + mingw + objdump, which is
# every Mac and most Linux boxes, the NATIVE archive got zero content checks
# while the lane printed a tidy SKIP. That is the shape the macOS artifact would
# have shipped in: built, smoke-tested by release.sh, and unexamined by the gate
# whose whole job is examining it (FRICTION 109).
#
# Now each leg states its own prerequisites. The native leg needs nothing this
# host does not already have, so it always runs; the mingw leg skips by name and
# says which tool is missing. A run that checked one archive says so in its
# summary rather than reporting "ok" for work it did not do.
mingw_skip=""
[ -n "$WINE" ]    || mingw_skip="neither wine64 nor wine on PATH"
[ -n "$MINGWCC" ] || mingw_skip="x86_64-w64-mingw32-gcc not on PATH"
[ -n "$OBJDUMP" ] || mingw_skip="no objdump on PATH"
# The merge gate reads the native archive only. The Windows legs cross-build and
# then start every .exe under wine, a cost larger than the rest of `make ci`
# together; they belong to the release gate, which runs the same script with
# this unset. The summary below names the archive that was not checked.
[ "${RELEASE_CONTENT_MINGW:-1}" = 1 ] || mingw_skip="Windows archive deferred to the release gate (make ci-release)"
# objdump is the glibc-floor reader, so a Linux host without it cannot run the
# native floor leg either. Darwin reads its floor with otool and does not care.
case "$(uname -s)" in
    Darwin) ;;
    *) [ -n "$OBJDUMP" ] || { echo "SKIP release-content: no objdump on PATH"; exit 0; } ;;
esac

make -s tychoc tychoc1 >/dev/null || { echo "release-content: build failed" >&2; exit 2; }
ver="$(./tychoc1 --version | awk '{print $2}')"
os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
nat="dist/tycho-v$ver-$os-$arch"; win="dist/tycho-v$ver-mingw64-$arch"

echo ">> building the native archive (scripts/release.sh v$ver)"
sh scripts/release.sh "v$ver" >/dev/null || { echo "release-content: native release.sh failed" >&2; exit 1; }
mkdir -p "$T/x"
tar -C "$T/x" -xzf "$nat.tar.gz" || exit 2
nats="$T/x/$(basename "$nat")"

wins=""
if [ -z "$mingw_skip" ]; then
    echo ">> building the mingw archive (scripts/release.sh v$ver --mingw)"
    sh scripts/release.sh "v$ver" --mingw >/dev/null || { echo "release-content: mingw release.sh failed" >&2; exit 1; }
    tar -C "$T/x" -xzf "$win.tar.gz" || exit 2
    wins="$T/x/$(basename "$win")"
fi

case "${1:---run}" in
    --selfcheck)
        if [ -z "$wins" ]; then
            # The original selfcheck mutates the WINDOWS archive, so it cannot run
            # here -- but the Darwin legs added today have their own controls and
            # there is no reason to skip those too.
            case "$(uname -s)" in
                Darwin) selfcheck_darwin "$nats" ;;
                *) echo "SKIP release-content --selfcheck: $mingw_skip (its controls mutate the WINDOWS archive)"; exit 0 ;;
            esac
        fi
        selfcheck "$ver" "$wins" ;;
    --run) ;;
    *) echo "usage: scripts/release_content.sh [--selfcheck]" >&2; exit 2 ;;
esac

echo ">> $nat.tar.gz"
check_native "$nats" "$ver"
if [ -n "$wins" ]; then
    echo ">> $win.tar.gz"
    check_mingw "$wins" "$ver"
else
    echo ">> SKIP $win.tar.gz -- $mingw_skip"
fi

if [ -n "$wins" ]; then
    echo "release-content: $legs legs over BOTH archives, $fail failed"
else
    echo "release-content: $legs legs over the NATIVE archive only, $fail failed -- the Windows archive was NOT checked ($mingw_skip)"
fi
[ "$fail" -eq 0 ] || exit 1
