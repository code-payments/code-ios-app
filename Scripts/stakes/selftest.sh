#!/usr/bin/env bash
# Offline self-test for the stake scripts: syntax, the stake block round trip, exit codes, manifest
# normalization. Needs bash 3.2+ and python3 only; no network, no gh, no token.
#   usage: scripts/gardener/stakes/selftest.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/stakes-selftest.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1
unset GITHUB_STEP_SUMMARY
PY="python3 -I"
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

# expect <code> <label> <cmd...>: run cmd with stdout to $TMP/out and stderr to $TMP/err.
expect() {
  local want="$1" label="$2" got=0
  shift 2
  "$@" >"$TMP/out" 2>"$TMP/err" || got=$?
  if [ "$got" = "$want" ]; then ok "$label (exit $got)"; else bad "$label: exit $got, want $want"; sed 's/^/     /' "$TMP/err" | tail -5; fi
}

# block <label> <stake> <cmd...>: exit 0, stdout parses, summary parses to the same rows, ends in wall_s.
block() {
  local label="$1" stake="$2" got=0
  shift 2
  : >"$TMP/summary"
  GITHUB_STEP_SUMMARY="$TMP/summary" "$@" >"$TMP/out" 2>"$TMP/err" || got=$?
  if [ "$got" != 0 ]; then bad "$label: exit $got"; sed 's/^/     /' "$TMP/err" | tail -5; return; fi
  if ! $PY "$HERE/stake_block.py" parse --stake "$stake" "$TMP/out" >"$TMP/rows" 2>"$TMP/err"; then
    bad "$label: stdout has no $stake rows"; return
  fi
  if ! $PY "$HERE/stake_block.py" parse --markdown --stake "$stake" "$TMP/summary" >"$TMP/mdrows" 2>"$TMP/err"; then
    bad "$label: summary has no $stake rows"; return
  fi
  if ! cmp -s "$TMP/rows" "$TMP/mdrows"; then bad "$label: stdout and summary rows differ"; return; fi
  if [ "$(tail -1 "$TMP/rows" | cut -f2)" != "wall_s" ]; then bad "$label: last row is not wall_s"; return; fi
  ok "$label ($(wc -l <"$TMP/rows" | tr -d ' ') rows, stdout = summary)"
}

echo "== syntax"
for f in "$HERE"/*.sh; do
  if bash -n "$f"; then ok "bash -n $(basename "$f")"; else bad "bash -n $(basename "$f")"; fi
done
for f in "$HERE"/*.py; do
  if PYTHONPYCACHEPREFIX="$TMP/pycache" python3 -m py_compile "$f"; then ok "py_compile $(basename "$f")"; else bad "py_compile $(basename "$f")"; fi
done
UPSTREAM="$HERE/../../ci-phase-times.sh"
if [ -f "$UPSTREAM" ]; then
  if cmp -s "$UPSTREAM" "$HERE/ci-phase-times.sh"; then ok "vendored ci-phase-times.sh matches scripts/ci-phase-times.sh"
  else bad "vendored ci-phase-times.sh differs from scripts/ci-phase-times.sh"; fi
else
  echo "skip vendored copy check (no scripts/ci-phase-times.sh here)"
fi

echo "== throwaway repos"
mkrepo() { git init -q "$1" && git -C "$1" symbolic-ref HEAD refs/heads/main; }
g() { local d="$1"; shift; git -C "$d" -c user.name=selftest -c user.email=selftest@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
T=$'\t'
H1=1111111111111111111111111111111111111111111111111111111111111111
# runs <cmd...>: stdout to $TMP/out, stderr to $TMP/err, summary to $TMP/summary, parsed rows to $TMP/rows; sets RC.
runs() {
  RC=0
  : >"$TMP/summary"
  GITHUB_STEP_SUMMARY="$TMP/summary" "$@" >"$TMP/out" 2>"$TMP/err" || RC=$?
  $PY "$HERE/stake_block.py" parse "$TMP/out" >"$TMP/rows" 2>/dev/null || : >"$TMP/rows"
}
want_rc() { if [ "$RC" = "$2" ]; then ok "$1 (exit $RC)"; else bad "$1: exit $RC, want $2"; sed 's/^/     /' "$TMP/err" | tail -5; fi; }
has_row() { if grep -qxF -- "$2" "$TMP/rows"; then ok "$1"; else bad "$1: no row '$2'"; sed 's/^/     /' "$TMP/rows" | head -12; fi; }
has_out() { if grep -qF -- "$2" "$TMP/out"; then ok "$1"; else bad "$1: output lacks '$2'"; sed 's/^/     /' "$TMP/out" | head -8; fi; }
lacks_out() { if grep -qF -- "$2" "$TMP/out"; then bad "$1: output has '$2'"; else ok "$1"; fi; }
has_summary() { if grep -qF -- "$2" "$TMP/summary"; then ok "$1"; else bad "$1: summary lacks '$2'"; sed 's/^/     /' "$TMP/summary" | head -12; fi; }

# A Swift repo: main holds the base, feat branches from it, then main moves on, so the merge-base
# differs from main's tip. The base counts 2 `try!` (FooTests/t.swift is excluded); feat adds a third.
R="$TMP/swift"
mkrepo "$R"
mkdir -p "$R/Sources" "$R/FooTests"
printf 'let a = try! x()\nlet b = 1\n' >"$R/Sources/a.swift"
printf 'let t = try! y()\n' >"$R/FooTests/t.swift"
printf 'let w = try! z()\n@preconcurrency import M\n' >"$R/Sources/a%b,c:d.swift"
g "$R" add -A && g "$R" commit -q -m base
g "$R" checkout -q -b feat
printf 'let n = try! q()\n' >>"$R/Sources/a%b,c:d.swift"
g "$R" commit -q -am "add a try!"
g "$R" checkout -q main
printf 'let m = try! m()\n' >"$R/Sources/later.swift"
g "$R" add -A && g "$R" commit -q -m "main moves on"
g "$R" checkout -q feat
printf '# id\tregex\tmode\tcount\tfiles\ntry_bang\t\\btry!\tratchet\t2\t**/*.swift\npreconcurrency\t@preconcurrency\\b\treport\t0\t**/*.swift\n' >"$TMP/baseline.tsv"
printf '# id\tregex\tmode\tcount\tfiles\ntry_bang\t\\btry!\tratchet\t3\t**/*.swift\npreconcurrency\t@preconcurrency\\b\treport\t1\t**/*.swift\n' >"$TMP/baseline3.tsv"
printf '# tests and generated code\n**/*Tests/**\n**/Generated/**\n' >"$TMP/exclude.txt"
SUP="$PY $HERE/suppressions.py --repo $R --exclude-from $TMP/exclude.txt"

echo "== suppressions (TC4, TC5)"
runs $SUP --baseline "$TMP/baseline.tsv" --base-ref main
want_rc "TC4: a new try! on the branch fails the ratchet" 1
has_row "TC4: the row counts the merge-base, not main's tip" "suppressions${T}try_bang${T}2${T}3${T}+1${T}fail"
has_row "TC4: a report pattern reports" "suppressions${T}preconcurrency${T}1${T}1${T}0${T}report"
has_out "TC4: the ::error names the file, escaped for % , :" '::error file=Sources/a%25b%2Cc%3Ad.swift::'
lacks_out "TC4: untouched files are not annotated" 'file=Sources/later.swift'
has_summary "TC4: the summary notes name the file" 'try_bang 1 -> 2'
runs $SUP --baseline "$TMP/baseline3.tsv" --base-ref main
want_rc "TC5: the same change plus a baseline bump passes" 0
has_row "TC5: the summary row shows the delta" "suppressions${T}try_bang${T}2${T}3${T}+1${T}pass"
has_summary "TC5: the summary table holds the delta row" '| suppressions | try_bang | 2 | 3 | +1 | pass |'
runs $SUP --baseline "$TMP/baseline.tsv" --no-base
want_rc "no base: counts HEAD, fails over the baseline" 1
has_row "no base: base is -" "suppressions${T}try_bang${T}-${T}3${T}-${T}fail"
has_out "no base: every file with the pattern is annotated" 'file=Sources/a.swift'
printf '# id\tregex\tmode\tcount\tfiles\ntry_bang\t\\btry!\tratchet\t9\t**/*.swift\n' >"$TMP/high.tsv"
runs $SUP --baseline "$TMP/high.tsv" --base-ref main
want_rc "a baseline above HEAD passes" 0
has_summary "a baseline above HEAD says it can drop" 'the baseline can drop to 3'
runs $SUP --baseline "$TMP/baseline.tsv" --base-ref main --budget 0
want_rc "an exhausted budget is an error, not a pass" 2
has_row "an exhausted budget emits an error row" "suppressions${T}error${T}-${T}-${T}-${T}error"
runs $PY "$HERE/suppressions.py" --repo "$TMP" --baseline "$TMP/baseline.tsv" --no-base
want_rc "a directory that is not a git repo is an error" 2
runs $PY "$HERE/suppressions.py" --repo "$R" --baseline "$TMP/baseline.tsv" --base-ref no-such-ref
want_rc "an unknown base ref is an error" 2

# 25 files that each gain a suppression: the annotations stop at 20.
B="$TMP/many"
mkrepo "$B"
printf 'x\n' >"$B/seed.swift"
g "$B" add -A && g "$B" commit -q -m seed
i=0
while [ "$i" -lt 25 ]; do printf 'try! f()\n' >"$B/f$i.swift"; i=$((i + 1)); done
g "$B" add -A && g "$B" commit -q -m many
printf 'try_bang\t\\btry!\tratchet\t0\t**/*.swift\n' >"$TMP/zero.tsv"
runs $PY "$HERE/suppressions.py" --repo "$B" --baseline "$TMP/zero.tsv" --base-ref HEAD^1
want_rc "25 rising files fail" 1
if [ "$(grep -c '^::error' "$TMP/out")" = 20 ]; then ok "at most 20 annotations"; else bad "annotation count $(grep -c '^::error' "$TMP/out")"; fi
has_summary "the notes count the files left out" '5 more files rose'

# --update-baseline rewrites the count field and nothing else (comment, blank line, no final newline).
printf '# header\n\ntry_bang\t\\btry!\tratchet\t2\t**/*.swift\npreconcurrency\t@preconcurrency\\b\treport\t7\t**/*.swift' >"$TMP/upd.tsv"
printf '# header\n\ntry_bang\t\\btry!\tratchet\t3\t**/*.swift\npreconcurrency\t@preconcurrency\\b\treport\t1\t**/*.swift' >"$TMP/upd.want"
runs $SUP --baseline "$TMP/upd.tsv" --no-base --update-baseline
want_rc "--update-baseline exits 0 even over the baseline" 0
has_row "--update-baseline reports the HEAD count" "suppressions${T}try_bang${T}-${T}3${T}-${T}report"
if cmp -s "$TMP/upd.tsv" "$TMP/upd.want"; then ok "--update-baseline changed only the count fields"; else bad "--update-baseline bytes"; od -c "$TMP/upd.tsv" | head -8; fi
cp "$TMP/upd.tsv" "$TMP/upd.before"
runs $SUP --baseline "$TMP/upd.tsv" --no-base --update-baseline
if cmp -s "$TMP/upd.tsv" "$TMP/upd.before"; then ok "--update-baseline twice changes nothing more"; else bad "--update-baseline not idempotent"; fi

echo "== fixtures (TC6)"
# The orchestrator has a.json (copied by the app twice, one copy drifted) and b.json (no app copy yet).
O="$TMP/orch"
mkrepo "$O"
mkdir -p "$O/test-vectors/sub"
printf '{"source":"o","v":1}\n' >"$O/test-vectors/a.json"
printf '{"v":2}\n' >"$O/test-vectors/b.json"
printf '{"v":3}\n' >"$O/test-vectors/sub/c.json"
printf 'print(1)\n' >"$O/test-vectors/gen.py"
g "$O" add -A && g "$O" commit -q -m vectors
printf '{"v":22}\n' >"$O/test-vectors/b.json"
g "$O" commit -q -am "b changes"
A="$TMP/fapp"
mkrepo "$A"
mkdir -p "$A/m1" "$A/m2" "$A/unrelated"
printf '{"note":"app","v":1}\n' >"$A/m1/a.json"
printf '{"v":9}\n' >"$A/m2/a.json"
printf '{"v":1}\n' >"$A/unrelated/other.json"
g "$A" add -A && g "$A" commit -q -m app
FM="$PY $HERE/fixture_manifest.py"
MAN=stakes/test-vectors.manifest
runs $FM write --orchestrator "$O" --rev HEAD~1 --app "$A" --out "$MAN"
want_rc "write at an older rev" 0
WANT_REV="$(git -C "$O" rev-parse HEAD~1)"
if [ "$(sed -n "s/^orchestrator${T}//p" "$A/$MAN")" = "$WANT_REV" ]; then ok "write resolves --rev to the full commit"; else bad "write --rev: $(grep ^orchestrator "$A/$MAN")"; fi
if [ "$(grep -c '^canonical' "$A/$MAN")" = 2 ] && grep -q "^canonical${T}b.json$" "$A/$MAN" && ! grep -q 'c.json\|gen.py' "$A/$MAN"; then
  ok "write lists a canonical line per direct test-vectors/*.json, copied or not"
else bad "canonical lines"; cat "$A/$MAN"; fi
HA1="$($PY "$HERE/fixture_manifest.py" hash "$A/m1/a.json" | cut -f1)"
HA2="$($PY "$HERE/fixture_manifest.py" hash "$A/m2/a.json" | cut -f1)"
HOA="$(git -C "$O" show HEAD~1:test-vectors/a.json >"$TMP/oa.json" && $PY "$HERE/fixture_manifest.py" hash "$TMP/oa.json" | cut -f1)"
if grep -q "^m1/a.json${T}$HA1${T}$HOA$" "$A/$MAN" && grep -q "^m2/a.json${T}$HA2${T}$HOA$" "$A/$MAN" && [ "$HA1" = "$HOA" ] && [ "$HA1" != "$HA2" ]; then
  ok "write hashes the copy and the orchestrator's file; provenance keys do not count"
else bad "entry lines"; cat "$A/$MAN"; fi
if grep -q 'unrelated' "$A/$MAN"; then bad "write listed a file whose name is not canonical"; else ok "write skips files with no canonical name"; fi
runs $FM write --orchestrator "$O" --app "$A" --out "$MAN"
if [ "$(sed -n "s/^orchestrator${T}//p" "$A/$MAN")" = "$(git -C "$O" rev-parse HEAD)" ]; then ok "write defaults --rev to HEAD"; else bad "write default rev"; fi
runs $FM write --orchestrator "$O" --rev HEAD~1 --app "$A" --out "$MAN"
runs $FM check --app "$A" --manifest "$MAN" --mode enforce
want_rc "check on the tree the manifest was written from passes in enforce" 0
has_row "check lists both copies" "fixtures${T}listed${T}-${T}2${T}-${T}report"
has_row "check: nothing changed" "fixtures${T}changed${T}-${T}0${T}-${T}pass"
has_row "check: known_drift counts the drifted copy" "fixtures${T}known_drift${T}-${T}1${T}-${T}report"
has_row "check: the drift row names the copy, canonical hash first" "fixtures${T}drift:m2/a.json${T}${HOA:0:12}${T}${HA2:0:12}${T}-${T}report"
printf '{"v":1,"note":"edited provenance","spec":"s"}\n' >"$A/m1/a.json"
runs $FM check --app "$A" --manifest "$MAN" --mode enforce
want_rc "a provenance-only edit is not a change" 0
printf '{"v":5}\n' >"$A/m1/a.json"
runs $FM check --app "$A" --manifest "$MAN" --mode enforce
want_rc "TC6: editing a listed fixture fails in enforce" 1
has_row "TC6: changed counts it" "fixtures${T}changed${T}-${T}1${T}-${T}fail"
HN="$($PY "$HERE/fixture_manifest.py" hash "$A/m1/a.json" | cut -f1)"
has_row "TC6: a file: row gives the manifest hash and the current one" "fixtures${T}file:m1/a.json${T}${HA1:0:12}${T}${HN:0:12}${T}-${T}fail"
has_out "TC6: the ::error names the file" '::error file=m1/a.json::'
runs $FM check --app "$A" --manifest "$MAN" --mode report
want_rc "TC6: the same edit only reports in report mode" 0
has_row "TC6: report mode downgrades the verdict" "fixtures${T}changed${T}-${T}1${T}-${T}report"
printf '{"note":"app","v":1}\n' >"$A/m1/a.json"
# An app's first copy of a fixture it had no copy of, at a path with % , : in it.
mkdir -p "$A/x%y,z:w"
printf '{"v":2}\n' >"$A/x%y,z:w/b.json"
g "$A" add "$A/x%y,z:w/b.json"
runs $FM check --app "$A" --manifest "$MAN" --mode enforce
want_rc "an unlisted first copy of a canonical-only fixture fails in enforce" 1
has_row "unlisted counts it" "fixtures${T}unlisted${T}-${T}1${T}-${T}fail"
has_out "its annotation escapes % , :" '::error file=x%25y%2Cz%3Aw/b.json::'
g "$A" rm -q -f --cached "$A/x%y,z:w/b.json"
g "$A" rm -q -f m2/a.json
runs $FM check --app "$A" --manifest "$MAN" --mode enforce
want_rc "a listed copy gone from the tree fails in enforce" 1
has_row "missing counts it" "fixtures${T}missing${T}-${T}1${T}-${T}fail"
has_row "its file: row has no head hash" "fixtures${T}file:m2/a.json${T}${HA2:0:12}${T}-${T}-${T}fail"
printf 'format\t1\norchestrator\t%s\n../outside.json\t%s\t%s\n' "$WANT_REV" "$H1" "$H1" >"$A/escape.manifest"
runs $FM check --app "$A" --manifest escape.manifest
want_rc "a manifest path that leaves the app is an error" 2

echo "== phase_times (fake gh)"
mkdir -p "$TMP/bin" "$TMP/gh"
cat >"$TMP/bin/gh" <<'GHEOF'
#!/usr/bin/env python3
import os, sys
d = os.environ["FAKE_GH"]
a = sys.argv[1:]
with open(os.path.join(d, "calls.log"), "a") as f:
    f.write(" ".join(a) + "\n")
if a[:2] == ["run", "view"]:
    sys.stdout.write(open(os.path.join(d, "runview.json")).read())
    sys.exit(0)
if a and a[0] == "api":
    ep = [x for x in a[1:] if x != "--allow-escape-sequences"][-1]
    name = ep.split("?")[0].replace("/", "__")
    for ext in (".json", ".txt"):
        p = os.path.join(d, name + ext)
        if os.path.exists(p):
            sys.stdout.write(open(p).read())
            sys.exit(0)
sys.stderr.write("gh: Not Found (HTTP 404)\n")
sys.exit(1)
GHEOF
chmod +x "$TMP/bin/gh"
printf '#!/bin/sh\nPATH="%s/bin:$PATH" FAKE_GH="%s/gh" exec "$@"\n' "$TMP" "$TMP" >"$TMP/withgh"
chmod +x "$TMP/withgh"
$PY - "$TMP/gh" <<'PYEOF'
import json, os, sys
d = sys.argv[1]
P = "repos__o__r__actions__"
def t(s):
    return "2026-12-06T%02d:%02d:%02dZ" % (10 + s // 3600, s % 3600 // 60, s % 60)
def step(name, a, b, conclusion="success"):
    return {"name": name, "conclusion": conclusion, "started_at": t(a) if b is not None else None,
            "completed_at": t(b) if b is not None else None}
def put(name, value):
    with open(os.path.join(d, name), "w") as fh:
        fh.write(value if isinstance(value, str) else json.dumps(value))
put(P + "runs__42.json", {"id": 42, "workflow_id": 7, "status": "in_progress"})
put(P + "runs__42__jobs.json", {"jobs": [
    {"id": 1, "name": "Unit tests", "conclusion": "success", "started_at": t(0), "completed_at": t(600),
     "steps": [step("Set up job", 0, 2), step("Cache", 2, 7), step("Cache", 7, 14), step("Deploy", 14, None, "skipped"),
               step("Run unit tests", 14, 594), step("Complete job", 594, 595)]},
    {"id": 2, "name": "Phase times", "conclusion": None, "started_at": t(0), "completed_at": None, "steps": []}]})
put(P + "workflows__7__runs.json", {"workflow_runs": [{"id": i} for i in (42, 41, 40, 39, 38)]})
for rid, job, run, cache2 in ((41, 100, 80, 6), (40, 200, 160, 8), (39, 300, 240, 10), (38, 400, 320, None)):
    steps = [step("Set up job", 0, 1), step("Cache", 1, 6)]
    if cache2 is not None:
        steps.append(step("Cache", 6, 6 + cache2))
    steps.append(step("Run unit tests", 20, 20 + run))
    put(P + "runs__%d__jobs.json" % rid, {"jobs": [
        {"id": rid, "name": "Unit tests (push)", "conclusion": "success", "started_at": t(0), "completed_at": t(job), "steps": steps}]})
# The vendored ci-phase-times.sh reads `gh run view` and the job log.
put("runview.json", {"displayTitle": "t", "event": "pull_request", "headSha": "abcdef0123456789", "status": "in_progress",
    "conclusion": None, "jobs": [{"name": "Unit tests", "databaseId": 1, "status": "completed", "conclusion": "success",
    "startedAt": t(0), "completedAt": t(600), "steps": [
        {"name": "Run unit tests", "status": "completed", "conclusion": "success", "startedAt": t(14), "completedAt": t(594)}]}]})
def line(s, text):
    return "2026-12-06T%02d:%02d:%02d.0000000Z %s\n" % (10 + s // 3600, s % 3600 // 60, s % 60, text)
put(P + "jobs__1__logs.txt", "".join([line(20, "> Task :app:compileKotlin"), line(60, "> Task :app:testDebugUnitTest"),
    line(200, "> Task :app:compileKotlin UP-TO-DATE"), line(270, "> Task :app:testDebugUnitTest"),
    line(590, "BUILD SUCCESSFUL in 9m 40s")]))
PYEOF
PT="$TMP/withgh $PY $HERE/phase_times.py --repo o/r --run-id 42"
: >"$TMP/gh/calls.log"
runs $PT --job "Unit tests" --job "Phase times" --job Nope --base-branch code/cash
want_rc "phase_times reports" 0
has_row "base_runs is how many base runs the medians use (this run left out)" "phase_times${T}base_runs${T}-${T}4${T}-${T}report"
has_row "job base is the median of the base runs, head is this run" "phase_times${T}job:Unit tests${T}250${T}600${T}+350${T}report"
has_row "a step matches by exact name" "phase_times${T}step:Unit tests :: Run unit tests${T}200${T}580${T}+380${T}report"
has_row "a repeated step name gets #2" "phase_times${T}step:Unit tests :: Cache #2${T}8${T}7${T}-1${T}report"
has_row "a metric missing from one base run takes the median of the rest" "phase_times${T}step:Unit tests :: Cache${T}5${T}5${T}0${T}report"
if grep -q 'Deploy' "$TMP/rows"; then bad "a skipped step got a row"; else ok "a skipped step has no row"; fi
has_row "a job still running has no head" "phase_times${T}job:Phase times${T}-${T}-${T}-${T}report"
has_row "a label that matches no job has head -" "phase_times${T}job:Nope${T}-${T}-${T}-${T}report"
if grep -q 'branch=code%2Fcash&event=push&status=success' "$TMP/gh/calls.log"; then ok "base runs are successful push runs of the base branch"; else bad "workflow runs query"; cat "$TMP/gh/calls.log"; fi
runs $PT --job "Unit tests" --samples 2
has_row "--samples 2 uses the two newest base runs" "phase_times${T}job:Unit tests${T}150${T}600${T}+450${T}report"
: >"$TMP/gh/calls.log"
runs $PT --job "Unit tests" --no-base
has_row "--no-base leaves every base -" "phase_times${T}job:Unit tests${T}-${T}600${T}-${T}report"
has_row "--no-base: base_runs is -" "phase_times${T}base_runs${T}-${T}-${T}-${T}report"
if grep -q workflows "$TMP/gh/calls.log"; then bad "--no-base still asked for base runs"; else ok "--no-base makes no base calls"; fi
runs $PT --job "Unit tests" --no-base --gradle-step "run unit tests"
want_rc "phase_times with a Gradle split" 0
has_row "gradle row: span of the first to the last line of a task" "phase_times${T}gradle:Unit tests :: compileKotlin${T}-${T}180${T}-${T}report"
has_row "gradle row: another task" "phase_times${T}gradle:Unit tests :: testDebugUnitTest${T}-${T}210${T}-${T}report"
runs "$TMP/withgh" $PY "$HERE/phase_times.py" --repo o/r --run-id 99 --job x
want_rc "an API failure is an error" 2
has_row "an API failure emits an error row" "phase_times${T}error${T}-${T}-${T}-${T}error"
runs "$TMP/withgh" $PY "$HERE/phase_times.py" --repo o/r --run-id 42 --job x --budget 1
want_rc "phase_times within its budget" 0

echo "== stake blocks: stdout = summary"
block "suppressions --base-ref" suppressions $SUP --baseline "$TMP/baseline3.tsv" --base-ref main
block "suppressions --no-base" suppressions $SUP --baseline "$TMP/baseline3.tsv" --no-base
block "phase_times" phase_times "$TMP/withgh" $PY "$HERE/phase_times.py" --repo o/r --run-id 42 --job "Unit tests" --job Phase
block "phase_times --no-base" phase_times "$TMP/withgh" $PY "$HERE/phase_times.py" --repo o/r --run-id 42 --job "Unit tests" --no-base --gradle-step "run unit tests"
block "fixture_manifest check" fixtures $FM check --app "$A" --manifest "$MAN" --mode report
block "fixture_manifest write" fixtures $FM write --orchestrator "$O" --app "$A" --out "$TMP/out.manifest"

echo "== no summary file, log prefixes"
if $SUP --baseline "$TMP/baseline3.tsv" --no-base >"$TMP/out" 2>&1; then ok "runs with GITHUB_STEP_SUMMARY unset"; else bad "fails with GITHUB_STEP_SUMMARY unset"; fi
sed 's/^/2026-12-06T10:00:00.1234567Z /' "$TMP/out" >"$TMP/log"
if [ "$($PY "$HERE/stake_block.py" parse "$TMP/log" | wc -l | tr -d ' ')" = 3 ]; then ok "parses machine lines behind a log timestamp"; else bad "log-prefixed lines not parsed"; fi

echo "== exit codes"
expect 2 "suppressions without --base-ref or --no-base" $PY "$HERE/suppressions.py" --baseline "$TMP/baseline.tsv"
expect 2 "suppressions with a missing baseline" $PY "$HERE/suppressions.py" --baseline "$TMP/nope.tsv" --no-base
printf 'x\t(\tratchet\t1\t**/*.swift\n' >"$TMP/badregex.tsv"
expect 2 "suppressions with a bad regex" $PY "$HERE/suppressions.py" --baseline "$TMP/badregex.tsv" --no-base
printf 'x\tfoo\tsometimes\t1\t**/*.swift\n' >"$TMP/badmode.tsv"
expect 2 "suppressions with a bad mode" $PY "$HERE/suppressions.py" --baseline "$TMP/badmode.tsv" --no-base
expect 2 "phase_times with a bad repo" $PY "$HERE/phase_times.py" --repo nope --run-id 1 --job x
expect 2 "phase_times without --job" $PY "$HERE/phase_times.py" --repo o/r --run-id 1
expect 2 "fixture_manifest without a subcommand" $PY "$HERE/fixture_manifest.py"
expect 2 "fixture_manifest check with no manifest" $PY "$HERE/fixture_manifest.py" check --app "$TMP"
expect 2 "fixture_manifest check with a bad mode" $PY "$HERE/fixture_manifest.py" check --app "$A" --mode strict
printf 'format\t2\n' >"$TMP/v2.manifest"
expect 2 "fixture_manifest check with format 2" $PY "$HERE/fixture_manifest.py" check --app "$TMP" --manifest v2.manifest
expect 0 "stake_block emit pass and report" $PY "$HERE/stake_block.py" emit --stake suppressions <<<$'a\t1\t1\tpass\nb\t-\t3\treport'
expect 1 "stake_block emit with a fail row" $PY "$HERE/stake_block.py" emit --stake suppressions <<<$'a\t1\t2\tfail'
expect 2 "stake_block emit with fail and error rows" $PY "$HERE/stake_block.py" emit --stake suppressions <<<$'a\t1\t2\tfail\nb\t-\t-\terror'
expect 2 "stake_block emit with an unknown verdict" $PY "$HERE/stake_block.py" emit --stake suppressions <<<$'a\t1\t2\tmaybe'
expect 2 "stake_block parse with no rows" $PY "$HERE/stake_block.py" parse <<<"nothing here"

echo "== delta and escaping"
if $PY "$HERE/stake_block.py" emit --stake phase_times <<<$'up\t10\t13\treport\ndown\t10\t8\treport\nsame\t5\t5\treport\nnobase\t-\t5\treport\nstep:a | b\t1\t1\treport' \
  | $PY "$HERE/stake_block.py" parse | cut -f2,5 | tr '\t\n' ':,' | grep -qx 'up:+3,down:-2,same:0,nobase:-,step:a | b:0,'; then
  ok "delta is head - base, signed, - without a base"
else
  bad "delta formatting"
fi
: >"$TMP/summary"
GITHUB_STEP_SUMMARY="$TMP/summary" $PY "$HERE/stake_block.py" emit --stake phase_times <<<$'step:a | b\t1\t2\treport' >/dev/null
if $PY "$HERE/stake_block.py" parse --markdown "$TMP/summary" | cut -f2 | grep -qx 'step:a | b'; then ok "a | in a metric survives the summary table"; else bad "| escaping in the summary table"; fi

echo "== manifest normalization"
printf '{"source":"x","spec":"y","note":"z","b":[1,2.5,{"note":"kept"}],"a":"\\u00e9"}' >"$TMP/f1.json"
printf '{\n  "a": "\xc3\xa9",\n  "b": [1, 2.5, {"note": "kept"}]\n}\n' >"$TMP/f2.json"
printf '{"a":"\xc3\xa9","b":[1,2.5,{"note":"kept"}]}' >"$TMP/expected"
printf 'not json {' >"$TMP/raw.txt"
WANT="$($PY -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMP/expected")"
WANT_RAW="$($PY -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMP/raw.txt")"
$PY "$HERE/fixture_manifest.py" hash "$TMP/f1.json" "$TMP/f2.json" "$TMP/raw.txt" | cut -f1 >"$TMP/hashes"
if [ "$(sed -n 1p "$TMP/hashes")" = "$WANT" ] && [ "$(sed -n 2p "$TMP/hashes")" = "$WANT" ]; then
  ok "top-level source/spec/note dropped, nested kept, keys sorted, compact, UTF-8"
else
  bad "normalized hash: got $(tr '\n' ' ' <"$TMP/hashes"), want $WANT"
fi
if [ "$(sed -n 3p "$TMP/hashes")" = "$WANT_RAW" ]; then ok "unparseable file hashed as raw bytes"; else bad "raw fallback hash"; fi
printf '"\\ud800"' >"$TMP/surrogate.json"
WANT_SUR="$($PY -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMP/surrogate.json")"
if [ "$($PY "$HERE/fixture_manifest.py" hash "$TMP/surrogate.json" | cut -f1)" = "$WANT_SUR" ]; then
  ok "lone surrogate escape hashed as raw bytes"
else
  bad "lone surrogate escape"
fi

echo "== review fixes: backslash-pipe cells, annotations, canonical inventory"
: >"$TMP/summary"
GITHUB_STEP_SUMMARY="$TMP/summary" $PY "$HERE/stake_block.py" emit --stake phase_times <<<$'file:a\\|b\t1\t2\treport' >/dev/null
if grep -qF 'file:a\\\|b' "$TMP/summary" \
  && $PY "$HERE/stake_block.py" parse --markdown "$TMP/summary" | cut -f2 | grep -qxF 'file:a\|b'; then
  ok "a backslash before a pipe is escaped and round-trips"
else
  bad "backslash-pipe cell escaping"
fi
ANN="$($PY -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import stake_block as sb; print(sb.annotation("error", "rose 1%\nx", file="a,b:c%d\ne.json"))' "$HERE")"
if [ "$ANN" = '::error file=a%2Cb%3Ac%25d%0Ae.json::rose 1%25%0Ax' ]; then
  ok "annotation escapes % , : CR LF in file and % CR LF in the message"
else
  bad "annotation escaping: $ANN"
fi
printf 'format\t1\norchestrator\t%s\ncanonical\tnew.json\ncanonical\tx.json\na/x.json\t%s\t%s\n' \
  0123456789abcdef0123456789abcdef01234567 "$H1" "$H1" >"$TMP/canon.manifest"
if $PY -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import fixture_manifest as fm
m = fm.read_manifest(sys.argv[2])
assert m.canonical == {"new.json", "x.json"}, m.canonical
assert "canonical\tnew.json" in fm.render_manifest(m)
assert fm.read_manifest(sys.argv[2]).canonical == fm.Manifest(m.orchestrator, m.entries, ["new.json"]).canonical' "$HERE" "$TMP/canon.manifest" 2>"$TMP/err"; then
  ok "manifest keeps canonical basenames that have no app copy"
else
  bad "canonical inventory"; sed 's/^/     /' "$TMP/err" | tail -5
fi

echo "== review fixes: symlinks, baseline error row, spent deadline"
B="$TMP/symapp"
mkrepo "$B"
mkdir -p "$B/d"
git -C "$O" show HEAD:test-vectors/a.json >"$B/d/a.json"
g "$B" add -A && g "$B" commit -q -m app
runs $FM write --orchestrator "$O" --app "$B" --out "$MAN"
mv "$B/d" "$TMP/outside_d" && ln -s "$TMP/outside_d" "$B/d"
runs $FM check --app "$B" --manifest "$MAN" --mode enforce
want_rc "a listed path reached through a symlinked directory fails" 1
has_row "it counts as missing, not read through the link" "fixtures${T}missing${T}-${T}1${T}-${T}fail"
C="$TMP/linkapp"
mkrepo "$C"
mkdir -p "$C/m" "$C/l"
git -C "$O" show HEAD:test-vectors/a.json >"$C/m/a.json"
ln -s ../m/a.json "$C/l/a.json"
g "$C" add -A && g "$C" commit -q -m app
runs $FM write --orchestrator "$C/../orch" --app "$C" --out "$MAN"
if grep -q '^l/a.json' "$C/$MAN"; then bad "write listed a tracked symlink"; else ok "write skips a tracked symlink"; fi
runs $FM check --app "$C" --manifest "$MAN" --mode enforce
want_rc "a tracked symlink named after a canonical fixture is not unlisted" 0
has_row "unlisted stays 0 with a tracked symlink" "fixtures${T}unlisted${T}-${T}0${T}-${T}pass"
runs $PY "$HERE/suppressions.py" --baseline "$TMP/badmode.tsv" --no-base --repo "$TMP"
want_rc "a malformed baseline exits 2" 2
has_row "a malformed baseline still emits an error row" "suppressions${T}error${T}-${T}-${T}-${T}error"
got=0
$PY -B -c 'import sys, time; sys.path.insert(0, sys.argv[1]); import stake_block as sb
d = sb.Deadline(time.monotonic() - 10, 1)
try:
    d.remaining()
except sb.BudgetExceeded:
    sys.exit(0)
sys.exit(1)' "$HERE" || got=$?
if [ "$got" = 0 ]; then ok "remaining() on a spent budget raises, so no call starts late"; else bad "spent deadline still returned a timeout"; fi

echo "== crash guard"
got=0
$PY -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); import stake_block as sb; sys.exit(sb.guard("fixtures", lambda: 1 // 0))' "$HERE" >"$TMP/out" 2>"$TMP/err" || got=$?
if [ "$got" = 2 ] && $PY "$HERE/stake_block.py" parse "$TMP/out" | grep -q "^fixtures	error	-	-	-	error$" && grep -q ZeroDivisionError "$TMP/err"; then
  ok "an unhandled exception is an error row and exit 2"
else
  bad "crash guard: exit $got"
fi

echo "== path globs"
if $PY - "$HERE" <<'EOF'
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from suppressions import glob_regex, selected
cases = [
    ("**/*.swift", "a.swift", True), ("**/*.swift", "Flipcash/Core/a.swift", True),
    ("**/*.swift", "a.swift.orig", False), ("*.swift", "Flipcash/a.swift", False),
    ("**/*Tests/**", "FlipcashTests/Chat/a.swift", True),
    ("**/*Tests/**", "FlipcashCore/Tests/a.swift", True),
    ("**/*Tests/**", "Flipcash/Core/TestsHelper.swift", False),
    ("**/src/*[Tt]est*/**", "libs/x/src/commonTest/kotlin/A.kt", True),
    ("**/src/*[Tt]est*/**", "apps/x/src/androidHostTest/kotlin/A.kt", True),
    ("**/src/*[Tt]est*/**", "apps/x/src/main/kotlin/com/latest/A.kt", False),
    ("**/src/*[Tt]est*/**", "apps/x/src/main/kotlin/test/A.kt", False),
    ("**/lint-baseline.xml", "apps/flipcash/app/lint-baseline.xml", True),
    ("a?c", "abc", True), ("a?c", "a/c", False), ("[!a]b", "cb", True), ("[!a]b", "ab", False),
]
bad = [c for c in cases if bool(glob_regex(c[0]).match(c[1])) != c[2]]
inc, exc = [glob_regex("**/*.kt")], [glob_regex("**/src/test/**")]
if not selected("m/src/main/A.kt", inc, exc) or selected("m/src/test/A.kt", inc, exc):
    bad.append("selected")
for c in bad:
    print("     glob case failed: %r" % (c,))
sys.exit(1 if bad else 0)
EOF
then ok "globs: ** spans directories, * stays in a segment, classes and ? work"; else bad "path globs"; fi

if [ -n "$(find "$HERE" -name __pycache__ -print -quit)" ]; then bad "__pycache__ written under $HERE"; else ok "no __pycache__ written"; fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
