#!/bin/sh
# `tychoc --copy-lint`: clean fixture, rule fixture with per-line annotations,
# JSON schema/determinism, combined flags, suppression, default --copy-report
# byte-for-byte parity, and malformed-input / argument failures.
set -eu
cd "$(dirname "$0")/.." || exit 2
TC=${TYCHOC:-./tychoc}
[ -x "$TC" ] || { echo "copy-lint: no $TC -- run 'make tychoc' first" >&2; exit 2; }
T="$(mktemp -d "${TMPDIR:-/tmp}/tycho-copy-lint.XXXXXX")"
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "copy-lint: FAILED -- $*" >&2; exit 1; }

# [1] clean fixture: human and JSON both report zero findings.
"$TC" --copy-lint tests/copy_lint/clean/main.ty >"$T/clean.txt"
grep -qx 'copy-lint: 0 findings in 0 functions \[tycho-copy-lint/v1\]' "$T/clean.txt" \
    || fail "clean fixture text: $(cat "$T/clean.txt")"
"$TC" --copy-lint --json tests/copy_lint/clean/main.ty >"$T/clean.json"
python3 - "$T/clean.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d == {"schema": "tycho-copy-lint/v1", "findings": 0,
             "diagnostics": [], "functions": []}, d
PY

# [2] loop fixture: exact rule sets per annotated line, schema, sorting, human
# output parity with the JSON diagnostics.
fx=tests/copy_lint/loop/main.ty
"$TC" --copy-lint "$fx" >"$T/loop.txt"
"$TC" --copy-lint --json "$fx" >"$T/loop.json"
python3 - "$fx" "$T/loop.json" "$T/loop.txt" <<'PY'
import json, re, sys
fx, jp, tp = sys.argv[1:]
lines = open(fx, encoding="utf-8").read().splitlines()
expected = {}
for ln, text in enumerate(lines, 1):
    if text.lstrip().startswith("#"):
        continue
    m = re.search(r"#\s*expect-lint:(.*)$", text)
    if not m:
        continue
    spec = m.group(1)
    if ";" in spec:
        spec = spec.split(";", 1)[0]
    expected[ln] = {r.strip() for r in spec.split(",") if r.strip()}

d = json.load(open(jp, encoding="utf-8"))
assert d.get("schema") == "tycho-copy-lint/v1", d.get("schema")
diags = d["diagnostics"]
assert d["findings"] == len(diags) and diags
required = {"file", "line", "function", "kind", "type", "loop_depth",
            "weight", "rule", "severity", "message", "suggestion"}
got = {}
for x in diags:
    assert required <= set(x), "missing fields: %r" % (required - set(x))
    assert isinstance(x["line"], int) and isinstance(x["loop_depth"], int) \
        and isinstance(x["weight"], int), x
    assert x["file"] == fx and x["function"] == "main", x
    assert x["severity"] in ("warning", "info"), x
    assert x["message"] and x["suggestion"], x
    got.setdefault(x["line"], set()).add(x["rule"])
for ln in sorted(set(expected) | set(got)):
    want = expected.get(ln, set())
    have = got.get(ln, set())
    if want != have:
        raise SystemExit("copy-lint: line %d rules %s != expected %s"
                         % (ln, sorted(have), sorted(want)))
rules = {x["rule"] for x in diags}
need = {"copy-in-loop", "large-copy", "repeated-loop-copy",
        "loop-recycle", "redundant-copy"}
if rules != need:
    raise SystemExit("copy-lint: rules %s != %s" % (sorted(rules), sorted(need)))
# Deterministic sort: function, file, line, kind, type, rule, message.
key = lambda x: (x["function"], x["file"], x["line"], x["kind"],
                 x["type"], x["rule"], x["message"])
keys = [key(x) for x in diags]
assert keys == sorted(keys), "diagnostics are not sorted"
# Per-function summary agrees and rule keys are sorted.
byfn = {}
for x in diags:
    r = byfn.setdefault(x["function"], {})
    r[x["rule"]] = r.get(x["rule"], 0) + 1
fs = d["functions"]
assert [f["name"] for f in fs] == sorted(byfn), fs
for f in fs:
    beyond = f["name"]
    assert f["findings"] == sum(byfn[beyond].values()), f
    assert list(f["rules"]) == sorted(f["rules"]), f
    assert f["rules"] == byfn[beyond], f
# Human output carries every field and the summary line.
txt = open(tp, encoding="utf-8").read().splitlines()
for x in diags:
    lead = "  %s:%d: %s: %s: %s %s (loop depth %d):" % (
        x["file"], x["line"], x["severity"], x["rule"],
        x["kind"], x["type"], x["loop_depth"])
    if not any(line.startswith(lead) for line in txt):
        raise SystemExit("copy-lint: missing human line: " + lead)
assert txt[-1].startswith("copy-lint: %d findings in 1 function " % len(diags)), txt[-1]
print("copy-lint: rule fixture OK (%d diagnostics, 5 rules)" % len(diags))
PY

# [3] Determinism: identical bytes across repeated and reordered flags.
"$TC" --copy-lint "$fx" >"$T/loop2.txt"
"$TC" --copy-lint --json "$fx" >"$T/loop2.json"
cmp -s "$T/loop.txt" "$T/loop2.txt" || fail "text output is not deterministic"
cmp -s "$T/loop.json" "$T/loop2.json" || fail "JSON output is not deterministic"
"$TC" --json --copy-lint "$fx" >"$T/rev.json"
cmp -s "$T/loop.json" "$T/rev.json" || fail "--json before --copy-lint changed output"

# [4] Default --copy-report text/JSON are byte-for-byte unchanged.
"$TC" --copy-report tests/copy_report/main.ty >"$T/crep.txt"
"$TC" --copy-report --json tests/copy_report/main.ty >"$T/crep.json"
cmp -s "$T/crep.txt" tests/copy_lint/copy_report.expected \
    || fail "--copy-report text drifted"
cmp -s "$T/crep.json" tests/copy_lint/copy_report.json.expected \
    || fail "--copy-report --json drifted"
sh scripts/copy_report_check.sh "$TC" tests/copy_report/main.ty >/dev/null

# [5] Malformed sources and bad arguments fail without printing lint output.
if "$TC" --copy-lint >"$T/no.out" 2>"$T/no.err"; then
    fail "--copy-lint with no source was accepted"
fi
grep -q 'usage: tychoc' "$T/no.err" || fail "missing source did not print usage"
if "$TC" --copy-lint "$T/missing.ty" >"$T/miss.out" 2>"$T/miss.err"; then
    fail "--copy-lint accepted a missing file"
fi
[ -s "$T/miss.err" ] || fail "missing file produced no diagnostic"
mkdir -p "$T/bad"
cat >"$T/bad/main.ty" <<'TY'
package main
fn main():
    missing_name()
TY
if "$TC" --copy-lint "$T/bad/main.ty" >"$T/bad.out" 2>"$T/bad.err"; then
    fail "--copy-lint accepted a type error"
fi
[ ! -s "$T/bad.out" ] || fail "--copy-lint printed lint output for a failed compile"
grep -q 'missing_name' "$T/bad.err" || fail "type error diagnostic lost: $(cat "$T/bad.err")"
if "$TC" --copy-lint --bogus tests/copy_lint/clean/main.ty >"$T/opt.out" 2>"$T/opt.err"; then
    fail "--copy-lint accepted an unknown option"
fi
grep -q 'unknown option' "$T/opt.err" || fail "unknown option had no diagnostic"

echo "copy-lint: ok (clean, 5 rules, suppression, deterministic JSON/text, --copy-report parity, error paths)"
