
# Cap every recipe at MEMCAP_MB MiB (0 disables) in a cgroup, so a runaway
# compiler dies there instead of OOM-killing the caller's session; see
# scripts/memcap.sh. Hosts without a systemd user manager run uncapped.
MEMCAP_MB ?= 8192
export MEMCAP_MB
ifeq ($(OS),Windows_NT)
SHELL := sh
else
SHELL := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))scripts/memcap.sh
endif

CC      ?= cc
# -fwrapv: signed integer overflow wraps, never C UB. The compiler's own
# arithmetic honours the same contract it gives generated programs.
CFLAGS  ?= -O2 -fwrapv -Wall -Wextra -std=c11

# Which compiler the bench lanes build and measure. Override to point the suite
# at a different build: make bench-guard TYCHOC=./tychoc1
TYCHOC  ?= ./tychoc

EMBED   := build/tycho_rt_embed.h
RUNTIME := runtime/tycho_rt.c

# The cold-start artifact: compiler/main.ty emitted as C by the last good
# self-hosted compiler. It is generated, not maintained; the historical C
# compiler has been deleted (see docs/internals/archived-c-compiler.md).
BOOTSTRAP_C     := bootstrap/tycho_compiler.c
BOOTSTRAP_SHIMS := corelib/os/os_shim.c corelib/io/io_shim.c

.PHONY: type-agreement shadercross preflight prunner-check ci-linux bootstrap-check single-compiler-check fixpoint-check corpus-check packed-check vector-check align-probe status status-net status-check fstr-hole-file-check script-check builtin-qualified parity-fuzz bounds-fuzz oracle-fuzz fuzz-tsan fault-inject alloc-fail descriptor-fail mutation-check json-conformance friction-check friction-check-light surface-check net-poll-check version-check docs-counts-check all tools tools-check demo test test-fast check-fast parse-check tir-check prunner test-update conc rtparity bench bench-prongB bench-dbquery bench-conc bench-indexer bench-flat-state bench-window bench-latency bench-gcscan bench-floor bench-backends bench-llvm llvm-corpus llvm-fuzz llvm-own llvm-mem bench-suite bench-suite-report bench-suite-backends bench-suite-gate bench-ab external-check bench-guard bench-site fuzz fuzz-quick fuzz-reject fuzz-leak fuzz-newcomers corelib corelib-examples android-check ios-check shim-check shim-warn emit-warn mingw-warn source-bytes goldens-check embed-check tls-verify http-verify handle-guard format-diff math-diff traversal-check ar-check bindgen-check freestanding-check build-check debug-check q-check vm-check scheme-check kv-check db-check flow-check docs-site-check ed-check sheet-check sim-check make-check snap-check tally-check agg-check tmpl-check stat-check ledger-check fh-check dupe-check grid-check grade-check chess-check kvsrv-check sat-check locale-check glibc-check fetch weblog webserver site docs-site docs-site-check raytrace mandelbrot ffi recursion entrypoints platform-check platform-check-strict platform-list spec-check spec-fast docs-fences check-links corelib-doc-check server server-check wiki ci ci-release release-check release-content hooks ilp32 asan-self editors-check elision-diff import-check clean

# The self-hosted compiler is the only maintained compiler. `tychoc` is a copy
# of it so the CLI and tools keep one spelling.
all: tychoc

# Turn the runtime C source into a single C string literal the compiler
# embeds into every generated file. Each line is escaped and suffixed
# with \n so the emitted C is byte-for-byte the runtime source.
$(EMBED): $(RUNTIME) | build
	@awk 'BEGIN{print "static const char *TYCHO_RUNTIME ="; bs=sprintf("%c",92); q=sprintf("%c",34)} \
	     {out=""; n=length($$0); for(i=1;i<=n;i++){c=substr($$0,i,1); out = (c==bs||c==q) ? out bs c : out c} \
	      printf "%s%s%sn%s\n", q, out, bs, q} \
	     END{print ";"}' $(RUNTIME) > $(EMBED)

build:
	@mkdir -p build

# The bootstrap and stage 1 only have to RUN; -O0 keeps a clean self-build
# fast. Stage 2 is the compiler that ships and keeps the optimized flags below.
# The bootstrap is a generated artifact, not a second compiler source. It needs
# the same three corelib shims the compiler imports.
# Darwin scarce-memfs externs in os_shim.c are weak_import, but ld64 still
# rejects undefined weak references from a main executable unless told to
# allow them (measured: ld-27200, macOS 27). Emitted binaries define the
# symbols strongly and never need this; only the bootstrap link does.
ifeq ($(shell uname -s),Darwin)
BOOTSTRAP_LDFLAGS ?= -Wl,-undefined,dynamic_lookup
endif
BOOTSTRAP_LDFLAGS ?=

bootstrap-tychoc: $(BOOTSTRAP_C) $(BOOTSTRAP_SHIMS)
	@t=bootstrap-tychoc.$$$$; trap 'rm -f "$$t"' EXIT; \
	$(CC) -O0 -fwrapv -std=c11 -pthread -Icorelib $(BOOTSTRAP_LDFLAGS) -o "$$t" \
		$(BOOTSTRAP_C) $(BOOTSTRAP_SHIMS) -lm && mv "$$t" bootstrap-tychoc

# The self-hosted compiler reads runtime/tycho_rt.c at emit time rather than
# embedding it, so it must be run from the repo root or given --runtime.
TYCHOC1_SRC := compiler/main.ty $(wildcard compiler/*/*.ty)

# TWO-STAGE. Stage 1 is built by the checked-in bootstrap artifact; stage 2 is
# built by stage 1, so the shipped compiler carries its OWN elisions. Stage 1
# lives in the repo root, not under build/, because the corelib is located
# relative to the binary.
#
# TYCHOC1_CFLAGS picks the COMPILER BINARY's own cc flags. It is not the default
# for user programs: driver.ty stays -O3 and adds -flto=auto for optimized
# builds, because inline-unit-growth costs bench/transient 3-5%. On this one
# translation unit inline-unit-growth is worth 1051.3e6 -> 864.2e6 Ir.
# -static-pie, not -static: a plain static link leaves the .eh_frame table
# unsorted, so the first unwind runs classify_object_over_fdes over the whole
# thing -- 201,604 Ir on EVERY compile regardless of input size (48% of a
# two-line program, measured identical on tiny.ty and examples/invindex.ty).
# -fPIE is not redundant beside -static-pie. On gcc 16.2.1 / Fedora 44 the
# implication does not reach the compile step, and any translation unit with a
# string literal to relocate dies at the link:
#   relocation R_X86_64_32 against `.rodata.str1.1' can not be used when
#   making a PIE object; recompile with -fPIE
# -flto=auto, not bare -flto: the 36-48 LTRANS jobs are independent, and bare
# -flto runs them serially (70s versus ~6s on the compiler translation unit).
# Darwin: cc is clang and there is no static linking, so --param and -static-pie
# are ignored with a warning each. -Wno-pass-failed: clang cannot honour every
# unroll hint emit_scope.ty@_unroll_hint asks for and says so per loop; under LTO
# ld64 runs that pass and says it again, which only -Wl,-w quiets.
# ponytail: -Wl,-w hides every ld64 warning for this one binary; Linux links still
# show them. Keyed on Darwin, not on clang; a Linux clang still warns on --param.
ifeq ($(shell uname -s),Darwin)
TYCHOC1_CFLAGS ?= -flto=auto -fPIE -Wno-pass-failed -Wl,-w
TOOL_CFLAGS ?= -fPIE
endif
TYCHOC1_CFLAGS ?= --param inline-unit-growth=150 -static-pie -flto=auto -fPIE
# $(RUNTIME) too: the compiler embeds the runtime it was built with, and a
# runtime edit left a stale ./tychoc that still crashed on what the edit fixed.
tychoc1: bootstrap-tychoc $(TYCHOC1_SRC) $(RUNTIME)
	@set -e; s=tychoc1-stage1.$$$$; t=tychoc1.$$$$; \
	trap 'rm -f "$$s" "$$t"' EXIT; \
	TYCHO_CFLAGS="-O0" ./bootstrap-tychoc compiler/main.ty --backend=c -o "$$s"; \
	TYCHO_CFLAGS="$(TYCHOC1_CFLAGS)" "./$$s" compiler/main.ty --backend=c -o "$$t"; \
	mv "$$t" tychoc1

tychoc: tychoc1
	@t=tychoc.$$$$; trap 'rm -f "$$t"' EXIT; cp tychoc1 "$$t"; mv "$$t" tychoc

bootstrap-check:
	@sh scripts/bootstrap_check.sh

# No lane may build the archived C compiler, and it must not reappear in the
# tree: historical citations resolve against git history instead.
single-compiler-check:
	@if [ -e src/tychoc.c ]; then \
		echo "single-compiler-check: src/tychoc.c is back in the tree" >&2; exit 1; \
	fi
	@if git grep -nE '(^|[^A-Za-z])(cc|gcc|clang|MINGWCC)[[:space:]].*src/tychoc\.c|src/tychoc\.c.*-o' -- Makefile scripts .githooks fuzz; then \
		echo "single-compiler-check: a lane still builds src/tychoc.c" >&2; exit 1; \
	fi
	@echo "single-compiler-check: ok (src/tychoc.c is deleted; no lane builds it)"

# The three tools SHIP in the release archive beside tychoc, and until 2026-09-06
# they were the only shipped binaries linked dynamically -- so they carried this
# host cc's glibc floor into the tarball. `cc (Debian 16.1.0)` defaults to
# __STDC_VERSION__ 202311L, glibc redirects strtol to __isoc23_strtol@GLIBC_2.38,
# and all three failed to start on Debian 12 / Ubuntu 22.04 / Rocky 9.
# -std=gnu17 does NOT fix it here and the measurement is the reason: the emitted C
# opens with runtime/tycho_rt.c's `#define _GNU_SOURCE` (runtime/tycho_rt.c:42-43),
# and glibc's features.h makes _GNU_SOURCE imply _ISOC23_SOURCE, so the C23
# redirect survives the language level. Measured on a bare strtol program:
# no flag 2.38, -std=gnu17 2.34, -D_GNU_SOURCE 2.38, both 2.38.
# -static-pie is what tychoc1 itself already uses (TYCHOC1_CFLAGS above) and it
# removes the floor outright: max GLIBC symbol version becomes NONE, ldd reports
# "statically linked". Cost is ~0.93 MB per binary uncompressed.
# -fPIE for the same reason as TYCHOC1_CFLAGS above; tychofmt has no LTO and
# still needs it, which is what shows the cause is not LTO.
TOOL_CFLAGS ?= -static-pie -fPIE

# `tycho` is NOT in either archive (scripts/release.sh:130 copies three tools), so
# no lane can redden for it and it is left alone deliberately -- reported, not fixed.
tycho: tychoc1 tools/tycho.ty tools/tycho_shim.c
	./tychoc1 tools/tycho.ty --shim tools/tycho_shim.c -o tycho

tychofmt: tychoc1 Makefile tools/tychofmt.ty
	TYCHO_CFLAGS="$(TOOL_CFLAGS)" ./tychoc1 tools/tychofmt.ty -o tychofmt

tycho-lsp: tychoc1 Makefile tools/lsp.ty tools/lsp_shim.c
	TYCHO_CFLAGS="$(TOOL_CFLAGS)" ./tychoc1 tools/lsp.ty --shim tools/lsp_shim.c -o tycho-lsp

tycho-debug: tychoc1 Makefile tools/tycho-debug/main.ty tools/tycho-debug/debug_shim.c
	TYCHO_CFLAGS="$(TOOL_CFLAGS)" ./tychoc1 tools/tycho-debug/main.ty --shim tools/tycho-debug/debug_shim.c -o tycho-debug

tools: tycho tychofmt tycho-lsp tycho-debug

tools-check: tychoc1
	@sh scripts/tools_check.sh

editors-check:
	@sh scripts/editors_check.sh

entrypoints: tychoc1
	@sh scripts/entrypoints.sh

# Every platform release_cross.sh SHIPS, executed rather than assumed. Six
# targets are built and four carried a hardcoded UNTESTED-PLATFORM.txt, which
# made the shipped disclaimer a belief rather than a measurement: aarch64-linux
# went 1065/1065 by hand and still shipped saying nobody had run it. Verdicts
# land in build/platform-matrix.tsv and release_cross.sh reads them.
#
# Coverage depends on the machine you run it from and the lane SAYS so: a
# platform whose runner is unreachable is a loud SKIP, never a silent pass.
platform-check:
	@sh scripts/platform_matrix.sh --selfcheck
	@sh scripts/platform_matrix.sh

# The release gate: every shipped platform must have been executed.
platform-check-strict: platform-check
	@sh scripts/platform_matrix.sh --strict

platform-list:
	@sh scripts/platform_matrix.sh --list

spec-check:
	@sh scripts/spec_check.sh

# The text half of spec-check -- Appendix A vs the chapters, and Appendix E's
# fixture citations. ~0.03s against ~20s for the whole gate, which is what makes
# it affordable in .githooks/pre-push. See scripts/spec_check.sh.
spec-fast:
	@sh scripts/spec_check.sh --fast

# `tycho` is a PREREQUISITE, not a convenience: docs/debugging.md:73 is a fence
# whose command is the bare `tycho` wrapper, and scripts/docs_fences.py's
# ensure_repo_tool only builds names matching `tycho-<name>` out of
# tools/<name>/main.ty -- `tycho` matches neither the regex nor that layout, and
# it needs a --shim besides. Without this the fence's verdict depended on whether
# some OTHER lane had built ./tycho first: inside `make ci` on a tree that had
# not, it ran as exit 127 `tycho: command not found`, which the synopsis rule
# records as a SKIP, and an unenumerated skip is a hard failure. Found on macOS
# 2026-09-19 (FRICTION 100); nothing about it is Darwin-specific -- a fresh Linux
# clone running `make docs-fences` as its first target reddens the same way.
docs-fences: tychoc1 tycho
	@python3 scripts/docs_fences.py

check-links:
	@python3 scripts/corelib_doc_check.py --selfcheck
	@python3 scripts/corelib_doc_check.py
	@sh scripts/check_links.sh
	@python3 scripts/check_citations.py --selfcheck
	@python3 scripts/check_citations.py
# reanchor_citations.py is the tool that MAINTAINS the refs check_citations.py
# scores, so its selfcheck belongs in the same lane. It ran only when somebody
# typed it; script-check merely parses the file.
	@python3 scripts/reanchor_citations.py --selfcheck

WIKI_DIR ?= .wiki
WIKI_REMOTE ?= https://github.com/StefanVonRanda/tycho.wiki.git
wiki:
	@if [ -d $(WIKI_DIR)/.git ]; then git -C $(WIKI_DIR) pull --ff-only; \
	else git clone $(WIKI_REMOTE) $(WIKI_DIR); fi
	@python3 scripts/sync-wiki.py $(WIKI_DIR)
	@echo "Review $(WIKI_DIR)/, then: git -C $(WIKI_DIR) add -A && git -C $(WIKI_DIR) commit -m ... && git -C $(WIKI_DIR) push"

demo: tychoc1
	./tychoc examples/hello.ty
	@echo "--- running examples/hello (type a name) ---"
	@./examples/hello

wine-smoke:
	@sh scripts/wine_smoke.sh

wine-test:
	@sh scripts/wine_test.sh

wine-corelib:
	@sh scripts/wine_corelib.sh

wine-ubsan:
	@sh scripts/wine_ubsan.sh

wine-tools:
	@sh scripts/wine_tools.sh

wine-ffi:
	@sh scripts/wine_ffi.sh

test: tychoc
	@python3 scripts/type_agreement.py --gate > /tmp/tycho_type_agreement.log 2>&1 || { tail -25 /tmp/tycho_type_agreement.log; exit 1; }
	@tail -1 /tmp/tycho_type_agreement.log
	@sh tests/tir.sh
	@sh tests/comptime.sh
	@sh tests/llvm_backend.sh
	@sh tests/llvm_own.sh
	@sh tests/llvm_mem.sh
	@sh tests/llvm_fuzz.sh
	@sh tests/llvm_compiler_mem.sh
	@sh tests/result_expect.sh
	@sh tests/compress_limits.sh
	@sh tests/accumulator_scope.sh
	@sh tests/inout_append.sh
	@sh tests/compiler_storage.sh
	@sh tests/cow_scalar_share.sh
	@sh tests/field_rebuild.sh
	@sh tests/return_projection.sh
	@sh tests/projection_cursor.sh
	@sh tests/ro_borrow_push.sh
	@sh tests/allocator_contract.sh
	@sh tests/arena_stats_threads.sh
	@sh tests/arena_stats_report.sh
	@sh tests/cross_thread_pool_scale.sh
	@python3 bench/allocator/directory.py
	@sh tests/loop_temp_recycle.sh
	@sh tests/recv_loop_scale.sh
	@sh tests/map_overwrite_scale.sh
	@sh tests/field_replace_scale.sh
	@sh tests/arrays_truncate_scale.sh
	@sh tests/field_string_recycle_scale.sh
	@sh tests/enum_recycle_size.sh
	@sh tests/audit_runtime_guards.sh
	@sh tests/http_header_guard.sh
	@sh tests/run.sh
	@sh tests/memfs_os.sh
	@sh tests/gfxgpu_sim.sh
	@sh tests/elif_chain.sh
	@sh tests/nested_blocks_scale.sh
	@sh tests/stream_source.sh
	@sh tests/debug_path.sh
	@sh tests/trap_location.sh
	@sh tests/shim_werror.sh
	@sh tests/dead_foreign.sh
	@sh tests/struct_defs_scale.sh
	@sh tests/expression_scale.sh
	@sh tests/depth_recovery.sh
	@sh tests/array_literal_scale.sh
	@sh tests/emitter_nested_calls.sh
	@sh tests/emitter_memory_scale.sh
	@sh tests/fn_attrs.sh
	@sh tests/budget.sh
	@sh tests/emitter_hints.sh
	@sh tests/copy_lint.sh
	@sh tests/packed_inout_ffi.sh
	@sh tests/offset_of.sh
	@sh tests/package_diagnostic_name.sh
	@sh tests/deps_unresolved.sh
	@sh tests/cli_flags.sh
	@sh tests/package_builtin_shadow.sh
	@sh tests/proc_signature_scale.sh
	@sh tests/name_registry_scale.sh
	@sh tests/place_store_order.sh
	@sh tests/extern_inout_slice.sh
	@sh tests/split_cache_build.sh
	@sh tests/cache_incremental.sh
	@sh tests/cache_decls.sh
	@sh tests/affected_tests.sh

build/prunner: tools/prunner/main.ty tychoc | build
	@./tychoc tools/prunner/main.ty -o build/prunner

prunner: build/prunner

# The per-change loop: fast enough to run constantly, wide enough to cover the
# ordinary corelib/runtime/docs change. `test-fast` is the worker-pool fixture
# judge, so a compiler regression can green its own judge; compiler/emitter
# changes still use `make test` (the shell/cmp differential harness) and `make ci`
# at a merge point. `parse-check` needs both built compilers, hence its absence
# from the build-free pre-push hook.
check-fast: tychoc tychoc1
	@$(MAKE) -s test-fast
	@$(MAKE) -s parse-check
	@$(MAKE) -s check-links
	@$(MAKE) -s corelib
	@$(MAKE) -s debug-check
	@$(MAKE) -s surface-check
	@$(MAKE) -s docs-counts-check
	@$(MAKE) -s import-check
	@$(MAKE) -s elision-diff
	@$(MAKE) -s fuzz-quick

parse-check: tychoc tychoc1
	@sh compiler/run.sh

# Standalone on purpose: a coverage LEDGER, not a correctness gate. It fails
# only when the set of lowering programs drifts from tests/tir_covered.txt.
tir-check: tychoc1
	@sh scripts/tir_check.sh

# Compiler import-boundary lint: the recorded edge golden pins who may
# import whom among the compiler packages (compiler/imports.expected).
import-check:
	@python3 scripts/import_edges.py
	@python3 scripts/import_edges.py --selftest

# Bounds-elision differential: every golden program compiled with and
# without TYCHOC_NO_BOUNDS_ELISION must agree arm-to-arm and with its
# golden. Wired into check-fast only while it measures under ~3 min.
elision-diff: tychoc1
	@sh scripts/elision_diff.sh

# prunner-check: prunner runs end to end on one fixture per kind. test-fast is
# not in the sweep (it repeats make test), so this is what keeps it honest.
prunner-check: build/prunner
	@out=$$(./build/prunner --only=hello 2>&1); echo "$$out" | grep -q "all green" \
	    || { echo "prunner-check: FAILED"; echo "$$out" | tail -5; exit 1; }; \
	echo "prunner-check: ok (prunner ran the hello fixtures to all green)"

test-fast: build/prunner
	@./build/prunner

asan-self: $(BOOTSTRAP_C)
	@sh scripts/asan_self.sh

conc: tychoc1
	@sh tests/conc/run.sh

rtparity: tychoc1
	@python3 tests/rtparity/run.py

locale-check: tychoc1
	@sh scripts/locale_check.sh

test-update: tychoc1
	@RECORD=1 sh tests/run.sh

bench: $(TYCHOC) entrypoints
	@TYCHOC=$(TYCHOC) sh bench/run.sh

bench-prongB: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/prongB/run.sh

bench-dbquery: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/dbquery/run.sh

bench-conc: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/conc/run.sh

bench-indexer: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/indexer/run.sh

bench-flat-state: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/flat-state/run.sh

bench-site: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/site/run.sh

bench-window: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/window/run.sh

bench-latency: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/latency/run.sh

bench-gcscan: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/gcscan/run.sh

bench-floor: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/floor.sh

bench-backends: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/backends.sh

bench-llvm: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh tests/llvm_perf.sh

llvm-corpus: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh tests/llvm_corpus.sh

llvm-fuzz: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh tests/llvm_fuzz.sh

llvm-own: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh tests/llvm_own.sh

llvm-mem: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh tests/llvm_mem.sh

bench-suite: $(TYCHOC)
	@TYCHOC=$(TYCHOC) python3 bench/suite.py

bench-suite-report:
	@python3 bench/suite.py --report-only

bench-suite-gate:
	@python3 bench/gate.py

# Interleaved A/B against BASE=<rev> on this machine; see bench/ab.py.
bench-ab: tychoc1
	@python3 bench/ab.py

bench-suite-baseline:
	@python3 bench/make_baseline.py

external-check:
	@sh tools/tycho-hash/run.sh

bench-suite-backends: $(TYCHOC)
	@TYCHOC=$(TYCHOC) python3 bench/suite.py --results bench/RESULTS.md --json bench/gen/results.json
	@TYCHOC=$(TYCHOC) python3 bench/suite.py --cc clang --results bench/RESULTS-clang.md --json bench/gen/results-clang.json

corelib: tychoc1
	@sh corelib/run.sh

# Android target: NDK cross-compile + qemu-user runtime. Optional toolchain, so
# this is a standalone gate rather than part of `make ci`.
android-check: tychoc1
	@sh scripts/android_check.sh

# iOS target: Xcode simulator run + device-SDK build. macOS only.
ios-check: tychoc1
	@sh scripts/ios_check.sh

# Optional SDL_GPU support. The pinned translator is a separate runtime, not part
# of the compiler archive; build it before compiling core:gfxgpu programs.
shadercross:
	@sh scripts/build-shadercross.sh

corelib-examples: tychoc1
	@sh examples/corelib/run.sh

# `packed struct` layout, in BOTH compilers. No golden can see this feature:
# tests/packed_struct.ty prints the same lines whether the attribute reached the
# emitted C or not, and only sizeof moves. Needs tychoc and tychoc1 built.
packed-check: tychoc tychoc1
	@sh scripts/packed_check.sh

vector-check: tychoc tychoc1
	@sh scripts/vector_check.sh

align-probe: tychoc tychoc1
	@sh scripts/align_probe.sh

# The checker and the C emitter each type every expression; this compares them
# over every accepting program in the tree (scripts/type_agreement.py).
type-agreement: tychoc
	@python3 scripts/type_agreement.py

shim-check:
	@sh scripts/shim_check.sh

# The shims' WARNINGS, against a locked baseline -- shim-check compiles them
# without -Wall and so cannot see one.
shim-warn:
	@sh scripts/shim_warn.sh

# The warnings EMITTED C raises in a user's build, over every corelib test and
# every positive fixture. shim-warn reads hand-written shim C; nothing read cc's
# stderr on emitted C unless the build failed (FRICTION 128).
emit-warn: tychoc
	@sh scripts/emit_warn.sh

# The warnings the mingw64 CROSS build emits -- the four .exe files
# scripts/release.sh --mingw ships. shim-warn covers hand-written shim C under
# the host cc; this covers EMITTED C under the cross cc, which nothing read.
mingw-warn: tychoc
	@sh scripts/mingw_warn.sh

# The BYTES of a source file -- a CRLF line ending and a NUL byte -- which no
# checked-in fixture can carry (git normalises one, the other is a binary blob).
source-bytes: tychoc tychoc1
	@sh scripts/source_bytes.sh

goldens-check:
	@python3 scripts/check_goldens.py

# The embed rule is load-bearing and awk-dependent: Debian/Ubuntu mawk halved
# a backslash in a gsub replacement, so every fresh clone there failed to build.
embed-check:
	@python3 scripts/embed_check.py

# The sub-second predictor of the fixture runners' opening counts. No compiler,
# so a commit that adds or deletes a .ty can afford it.
corpus-check:
	@python3 scripts/check_corpus_counts.py
	@python3 scripts/check_corpus_counts.py --selfcheck

fstr-hole-file-check:
	@sh scripts/fstr_hole_file_check.sh

glibc-check: tychoc1
	@sh scripts/glibc_floor.sh --selfcheck
	@sh scripts/glibc_floor.sh

tls-verify:
	@sh scripts/tls_verify.sh

handle-guard:
	@sh scripts/handle_guard.sh

http-verify:
	@sh scripts/http_verify.sh

format-diff:
	@sh scripts/format_diff.sh

math-diff:
	@sh scripts/math_diff.sh

net-poll-check:
	@sh scripts/net_poll_check.sh

traversal-check:
	@sh scripts/traversal_depth.sh

ar-check: tychoc1
	@sh tools/tycho-ar/run.sh

# Needs clang, which the Windows/minimal CI hosts may not have -- not in `ci`.
bindgen-check: tychoc1
	@sh tools/tycho-bindgen/run.sh

# Needs SDL3 headers and libSDL3; not in `ci` (absent on the minimal hosts).
bindgen-sdl: tychoc1
	@sh tools/tycho-bindgen/sdl.sh

image-ceiling: tychoc1
	@sh scripts/image_ceiling.sh

# The core:zip sibling of image-ceiling. tycho-ar's bomb leg covers gzip via
# compress.decompress; zip entries are RAW deflate, a different function.
zip-ceiling: tychoc1
	@sh scripts/zip_ceiling.sh

build-check: tychoc1
	@sh tools/tycho-build/run.sh

debug-check: tychoc1
	@sh tools/tycho-debug/run.sh

q-check: tychoc1
	@sh tools/tycho-q/run.sh

vm-check: tychoc1
	@sh tools/tycho-vm/run.sh

scheme-check: tychoc1
	@sh tools/tycho-scheme/run.sh

kv-check: tychoc1
	@sh tools/tycho-kv/run.sh

db-check: tychoc1
	@sh tools/tycho-db/run.sh

flow-check: tychoc1
	@sh tools/tycho-flow/run.sh

ed-check: tychoc1
	@sh tools/tycho-ed/run.sh

sheet-check: tychoc1
	@sh tools/tycho-sheet/run.sh

sim-check: tychoc1
	@sh tools/tycho-sim/run.sh

make-check: tychoc1
	@sh tools/tycho-make/run.sh

diff-check: tychoc1
	@sh tools/tycho-diff/run.sh

hash-check: tychoc1
	@sh tools/tycho-hash/run.sh

fold-check: tychoc1
	@sh tools/tycho-fold/run.sh

snap-check: tychoc1
	@sh tools/tycho-snap/run.sh

tally-check: tychoc1
	@sh tools/tycho-tally/run.sh

agg-check: tychoc1
	@sh tools/tycho-agg/run.sh

tmpl-check: tychoc1
	@sh tools/tycho-tmpl/run.sh

stat-check: tychoc1
	@sh tools/tycho-stat/run.sh

ledger-check: tychoc1
	@sh tools/tycho-ledger/run.sh

fh-check: tychoc1
	@sh tools/tycho-fh/run.sh

# tycho-du: the only program in the tree that builds a `handle` with --shim,
# which is the pair docs/reference/ffi.md recommends -- tycho-fh hand-builds a
# static library instead, so until this landed the recommended spelling had no
# worked user (the 2026-09-21 handle probe's finding 12). Its load-bearing leg is
# the one no transcript shows: 200 strict walks over an unreadable directory,
# each unwinding through or_return out of a frame that still owns its Dir, all
# ending live=0 with opens==closes.
du-check: tychoc1
	@sh tools/tycho-du/run.sh

# tycho-dupe: content-addressed duplicate finder. The gate's tree orders four
# non-empty groups by reclaimable bytes (2 MiB, 1 MiB, 18 B, 5 B) and every
# digest is checked against Python's hashlib, not against this tree's output.
dupe-check: tychoc1
	@sh tools/tycho-dupe/run.sh

grid-check: tychoc1
	@sh tools/tycho-grid/run.sh

# tycho-grade: the tree's one worked user of vector[4]f32, swizzling and the
# .r/.g/.b/.a lane names (FRICTION 128, layout 4). Its oracle is python3, which
# writes the input TGAs and computes every expected output byte independently.
grade-check: tychoc1
	@sh tools/tycho-grade/run.sh

chess-check: tychoc1
	@sh tools/tycho-chess/run.sh

kvsrv-check: tychoc1
	@sh tools/tycho-kvsrv/run.sh

sat-check: tychoc1
	@sh tools/tycho-sat/run.sh

fetch: tychoc1
	@sh examples/fetch/run.sh

weblog: tychoc1
	@sh examples/weblog/run.sh

webserver: tychoc1
	@sh examples/webserver/run.sh

server: tychoc1
	@./tychoc server/main.ty -o tycho-httpd
	@echo "built ./tycho-httpd -- try: ./tycho-httpd --root server/www --port 8080"

server-check: tychoc1
	@sh server/run.sh

site: tychoc1
	@sh examples/site/run.sh

docs-site: tychoc1
	@mkdir -p build
	@./tychoc1 tools/tycho-docs/main.ty -o build/tycho-docs
	@./build/tycho-docs docs build/docs-site

docs-site-check: tychoc1
	@sh tools/tycho-docs/run.sh

raytrace: tychoc1
	@sh examples/raytrace/run.sh

mandelbrot: tychoc1
	@sh examples/mandelbrot/run.sh

# Rebuild every emitted fixture C under a 32-bit-long data model and compare
# against the same goldens: Tycho int is int64_t, so a value above 2^31 must
# survive. -msse2 -mfpmath=sse because gcc -m32 defaults to the x87 FPU, which
# evaluates doubles in 80-bit registers -- Tycho float is IEEE-754 binary64, so
# x87 evaluation is not a permitted configuration. -ffloat-store is not enough:
# it rounds on store but not in a comparison.
ilp32: tychoc1
	@printf '#include <stdint.h>\n_Static_assert(sizeof(long)==4,"want ILP32 long");\nint main(void){int64_t x=5000000000LL;return x==5000000000LL?0:1;}\n' > build/.m32probe.c
	@gcc -m32 build/.m32probe.c -o build/.m32probe 2>build/.m32probe.log || { \
	  echo "ilp32: FATAL -- 'gcc -m32' cannot build a 32-bit int64 program." >&2; \
	  echo "ilp32: install gcc-multilib + lib32gcc-*-dev, or run on an ILP32 host. NOT skipping (RULE 4)." >&2; \
	  sed 's/^/ilp32:   /' build/.m32probe.log >&2; \
	  rm -f build/.m32probe.c build/.m32probe build/.m32probe.log; exit 1; }
	@rm -f build/.m32probe.c build/.m32probe build/.m32probe.log
	@echo "ilp32: -m32 toolchain OK (32-bit long, 64-bit int64_t verified)"
	@echo "ilp32: ASan lane SKIPPED for ilp32 (32-bit ASan runtime absent under multilib; 64-bit 'make test' covers ASan)"
	@CC="gcc -m32 -msse2 -mfpmath=sse" TYCHO_NO_ASAN=1 sh tests/allocator_contract.sh
	@CC="gcc -m32 -msse2 -mfpmath=sse" TYCHO_NO_ASAN=1 TYCHO_ABI_DEP="offset_of" sh tests/run.sh

ffi: tychoc1
	@sh tests/ffi/run.sh

# Standalone (NOT in `make ci`): a --freestanding --entry program with a
# heredoc shim, linked -nostdlib and run. Linux-only; skips loudly elsewhere.
freestanding-check: tychoc1
	@sh tests/freestanding/run.sh

recursion: tychoc1
	@sh tests/recursion/run.sh

N ?= 200
fuzz: tychoc1
	@python3 fuzz/run.py $(N)

# Per-change fuzz depth: the pre-push hook and check-fast. Nightly `make ci`
# runs 200; `make ci-release` runs at least 1000 and refuses less.
QN ?= 20
fuzz-quick: tychoc1
	@python3 fuzz/run.py $(QN)

fuzz-reject: tychoc1
	@python3 fuzz/run_reject.py $(N)

fuzz-leak: tychoc1
	@python3 fuzz/run_leak.py $(N)

# The codecs added during the parity push: HXA, BNG, shoco, PPMd, PKZIP
# legacy, Deflate64 and BCJ2, all fed attacker-controlled bytes under
# ASan+UBSan. 80 by default; `FUZZ_NEWCOMERS_N=1000 make fuzz-newcomers` for a deeper run.
fuzz-newcomers: tychoc1
	@sh scripts/fuzz_newcomers.sh

.PHONY: allocator-contract allocator-baseline allocator-packing allocator-dual dir-packing allocator-directory allocator-callers allocator-peaks allocator-compiler compiler-storage field-rebuild return-projection
allocator-contract:
	@sh tests/allocator_contract.sh

# Real frontend workload; diagnostic measurements, not a noisy timing gate.
allocator-baseline: tychoc1
	@python3 bench/allocator/run.py

# Opt-in emitted-C experiment; never changes the production runtime.
allocator-packing: allocator-baseline
	@python3 bench/allocator/compare.py

allocator-dual:
	@python3 bench/allocator/dual.py

dir-packing:
	@python3 bench/allocator/directory.py

allocator-directory:
	@python3 bench/allocator/directory.py --bench

allocator-callers: tychoc tychoc1
	@python3 bench/allocator/callers.py

allocator-peaks: tychoc1
	@python3 bench/allocator/peaks.py

allocator-compiler: tychoc1
	@python3 bench/allocator/compiler_peak.py

compiler-storage: tychoc tychoc1
	@sh tests/compiler_storage.sh

field-rebuild: tychoc tychoc1
	@sh tests/field_rebuild.sh

return-projection: tychoc tychoc1
	@sh tests/return_projection.sh

bench-guard: $(TYCHOC)
	@TYCHOC=$(TYCHOC) sh bench/guard.sh

# The Linux gate. Fresh clone of HEAD in a throwaway podman container; see
# scripts/ci_linux.sh. Uncommitted work is not tested, on purpose.
ci-linux:
	@sh scripts/ci_linux.sh $(N)

ci:
	@sh scripts/ci.sh $(N)

# The release depth: 1000 fuzz seeds minimum, raised (never lowered) with N=.
# Nightly is `make ci` (200); the per-change smoke is `make fuzz-quick` (20).
ci-release:
	@CI_RELEASE=1 sh scripts/ci.sh $${N:-1000}

release-check: tychoc1
	@set -eu; \
	  version="$$(./tychoc --version | awk '{print $$2}')"; \
	  os="$$(uname -s | tr '[:upper:]' '[:lower:]')"; \
	  archive="dist/tycho-v$$version-$$os-$$(uname -m).tar.gz"; \
	  first="$$(mktemp)"; trap 'rm -f "$$first"' EXIT HUP INT TERM; \
	  sh scripts/release.sh "v$$version"; cp "$$archive" "$$first"; \
	  sh scripts/release.sh "v$$version"; \
	  cmp -s "$$first" "$$archive" || { echo "release-check: archives differ" >&2; exit 1; }; \
	  echo "release-check: byte-identical archives ($$archive)"; \
	  win="dist/tycho-v$$version-mingw64-x86_64.tar.gz"; \
	  if ! command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then \
	    echo "release-check: WINDOWS ARCHIVE NOT REBUILT (no mingw here). $$win, if it"; \
	    echo "               exists, is from an earlier build and may be STALE."; \
	  else \
	    sh scripts/release.sh "v$$version" --mingw >/dev/null; \
	    echo "release-check: rebuilt $$win"; \
	  fi

# release-check proves two builds agree byte for byte; it asserts nothing about
# what is IN the archive, which is how a wrong compiler, four .exe files that
# could not start and a missing runtime/ all shipped (commit 7534812f).
release-content:
	@sh scripts/release_content.sh --selfcheck
	@sh scripts/release_content.sh

# ABSOLUTE, not `.githooks`: a relative hooksPath resolves inside whichever
# worktree pushes, and a worktree without a .githooks directory gets no hook
# at all. Run from the main checkout.
hooks:
	@git config core.hooksPath "$$(git rev-parse --show-toplevel)/.githooks"
	@echo "git hooks activated: core.hooksPath -> $$(git config core.hooksPath)"
	@echo "  pre-push: script-check + check-links + version-check + docs-counts-check + spec-fast + fuzz-quick, and on a gh-pages push, contrast-check + site-code-check"

contrast-check:
	@python3 scripts/check_contrast.py --selfcheck
	@python3 scripts/check_contrast.py

script-check:
	@python3 scripts/check_scripts.py --selfcheck
	@python3 scripts/check_scripts.py

# The self-hosted compiler reproduces its own output. ~2.3s: the comparison is
# on the emitted C, and the one generation it has to BUILD is built -O0 because
# it only has to run.
fixpoint-check: tychoc1
	@sh scripts/fixpoint_check.sh --selfcheck
	@sh scripts/fixpoint_check.sh

# What THIS MACHINE can run. Not a gate -- run it BEFORE the gate, so a missing
# package is one line instead of five rounds of diagnosis.
preflight:
	@sh scripts/preflight.sh --selfcheck
	@sh scripts/preflight.sh

# BOTH compilers are prerequisites, and leaving them undeclared was FRICTION 100
# repeated by the commit that fixed it. The script compares tychoc against
# tychoc1, so with either missing it compares a message to an empty string and
# calls it a disagreement. On the machine it was written on both binaries were
# lying around from earlier work and it passed; on a FRESH CLONE it failed 42 of
# 42 -- caught 2026-09-19 by the first `make ci` on aarch64 Linux, in a VM whose
# whole value is having nothing left over (FRICTION 110).
# The three differential fuzzers docs/spec/appendix-e-conformance.md cites as
# "lanes" for section 5.5, 9.3, 13.3 and 22 -- and which nothing ran until
# 2026-09-19. They generate cases, compile them with BOTH compilers, and compare
# accept/reject plus the emitted C against an oracle. 6s for all three together,
# which is why there was never a cost argument for leaving them out; there was
# simply never a target (FRICTION 119).
#
# typeparity (65s, cited for section 8.1) and run_pkg.py (143s, cited by nothing)
# are deliberately NOT here: they are a budget decision on a ~300s gate, recorded
# in 119 rather than taken unilaterally.
parity-fuzz: tychoc1 bounds-fuzz
	@python3 fuzz/run_eqparity.py
	@python3 fuzz/run_unaryparity.py
	@python3 fuzz/run_parforparity.py

# Bounds-check elision differential (fuzz/run_bounds.py): 500 loop-shaped
# cases built with and without TYCHOC_NO_BOUNDS_ELISION, ~30s. Runs as a
# prerequisite of parity-fuzz.
bounds-fuzz: tychoc1
	@python3 fuzz/run_bounds.py $(or $(BN),500)

# Random integer programs checked against a Python oracle, not another build
# of the same compiler.
oracle-fuzz: tychoc tychoc1
	@python3 fuzz/oracle.py $(N)

# The generated concurrency shapes under ThreadSanitizer; run.py only sees ASan.
fuzz-tsan: tychoc1
	@python3 fuzz/run_tsan.py $(N)

fault-inject: tychoc1
	@sh scripts/fault_inject.sh

alloc-fail: tychoc1
	@sh scripts/alloc_fail.sh

descriptor-fail: tychoc1
	@sh scripts/descriptor_fail.sh

mutation-check: tychoc1
	@python3 scripts/mutation_check.py

json-conformance: tychoc1
	@sh scripts/json_conformance.sh

builtin-qualified: tychoc tychoc1
	@sh scripts/builtin_qualified.sh

friction-check: tychoc tychoc1
	@python3 scripts/friction_check.py --selfcheck
	@python3 scripts/friction_check.py

# The probe runner's own controls: a wedged process must be detected as quiet, a
# working one must be left alone. Both were spelled for Linux (/proc, GNU find
# -printf) and went CONSTANT on macOS, so the watchdog scored every probe on this
# host as finished and truncated it at QUIET seconds -- and --selfcheck FAILED on
# the parent commit the whole time, attached to no verdict (FRICTION 122). It was
# left out of the sweep on the grounds that it sleeps through two controls;
# measured at 9.2s, which is not a budget argument. ROADMAP.md 1 is the condition
# this script exists to serve, so the instrument gets a lane like everything else.
probe-selfcheck:
	@sh scripts/probe_run.sh --selfcheck

# The subset `make ci` runs: every pin that asserts a SPECIFIC FACT (a grep, a
# test -f, an inline python3 -c), and none of the `make`/`sh scripts/` pins,
# which re-run suites ci has just finished. That duplication is the whole reason
# the full target stayed out of ci -- 113s against a ~288s gate for coverage ci
# largely already has (FRICTION 104). The split is one rule in
# friction_check.py@split, shared with the full run so the two cannot disagree
# about which pins are the expensive ones, and selfcheck legs [7]-[10] pin it in
# both directions: classify everything light and ci re-runs the suites; classify
# everything heavy and the lane scores nothing while still printing ok.
friction-check-light: tychoc tychoc1
	@python3 scripts/friction_check.py --selfcheck
	@python3 scripts/friction_check.py --light

surface-check:
	@python3 scripts/surface_lock.py --selfcheck
	@python3 scripts/surface_lock.py

version-check:
	@python3 scripts/check_version_status.py --selfcheck
	@python3 scripts/check_version_status.py

docs-counts-check:
	@python3 scripts/check_doc_counts.py --selfcheck
	@python3 scripts/check_doc_counts.py

# `make status --net` cannot work: make reads --net as its own flag. The two
# spellings that do are ARGS=--net and this target.
status:
	@sh scripts/status.sh $(ARGS)

status-net:
	@sh scripts/status.sh --net

status-check:
	@sh scripts/status.sh --selfcheck

site-code-check: tychoc1
	@python3 scripts/check_site_code.py --selfcheck
	@python3 scripts/check_site_code.py

# `--emit-c -o <base>` writes and keeps `<base>.c`, so the intermediates below
# are removed here rather than by the build.
clean:
	rm -f bootstrap-tychoc bootstrap-tychoc.* tychoc tychoc.* tychoc1 tychoc1.* tychoc1-stage1* tycho tycho.c tychofmt tychofmt.c tycho-lsp tycho-lsp.c tycho-debug tycho-debug.c build/tycho_rt_embed.h
	rm -f tycho-httpd tycho-httpd.c
	rm -f examples/hello examples/hello.c examples/demo examples/demo.c
	rm -f examples/accumulate examples/accumulate.c
	rm -f examples/arrays examples/arrays.c
	rm -f examples/array_fns examples/array_fns.c
	rm -f examples/structs examples/structs.c
	rm -f examples/strings examples/strings.c
	rm -f examples/words examples/words.c
	rm -f examples/records examples/records.c
	rm -f examples/inout examples/inout.c
	rm -f examples/memo examples/memo.c
	rm -f examples/collect examples/collect.c
	rm -f examples/context examples/context.c
	-rmdir build 2>/dev/null || true
