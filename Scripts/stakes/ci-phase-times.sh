#!/usr/bin/env bash
# Where did a CI job's time go, and was the run warm? For each job in a GitHub Actions run, prints
# its step times, its cache restore/miss lines and any failed downloads. Given a step, it also
# splits that step's log by phase: a timeline of which Gradle tasks ran in each slice of the step,
# then the first and last timestamp of each task name. Xcode logs name a target only on lines
# that end "(in target '…' from project …)", and `xcodebuild -quiet` prints those only for
# diagnostics, so an Xcode split shows when targets warned, not when they built.
# Run before sizing a job (timeout, task list, heap) from an existing run, and before calling a cache
# useless. A step total can't show whether the run restored a cache or which phase took the time:
# code-android-app#2065 sized a cold job on a 32-minute run that had restored its build cache.
#
# usage: scripts/ci-phase-times.sh <owner/repo> <run-id> [<step>] [--job <name>] [--match <re>] [--top <n>]
#   <step>   case-insensitive part of a step name, e.g. "run tests"; omit for steps and caches only
#   --job    case-insensitive part of a job name; default every job in the run
#   --match  regex on task or target names for the per-name table, e.g. 'UnitTest$|lintAnalyze'
#   --top    rows in the per-name table, longest span first; default 15, 0 for all
set -euo pipefail
command -v gh >/dev/null || { echo "gh not found" >&2; exit 1; }
exec python3 -I - "$@" <<'PY'
import argparse, json, re, subprocess, sys
from collections import Counter
from datetime import datetime, timedelta, timezone

p = argparse.ArgumentParser(prog="ci-phase-times.sh")
p.add_argument("repo", help="owner/repo")
p.add_argument("run", help="run id")
p.add_argument("step", nargs="?", help="part of a step name to split by phase")
p.add_argument("--job", help="part of a job name")
p.add_argument("--match", help="regex on task or target names for the per-name table")
p.add_argument("--top", type=int, default=15, help="rows in the per-name table (0 = all)")
a = p.parse_args(sys.argv[1:])

def gh(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout, r.stderr

def ts(s):
    return datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc) if s else None

def dur(sec):
    sec = max(0, int(round(sec)))
    h, r = divmod(sec, 3600)
    m, s = divmod(r, 60)
    return f"{h}h{m:02d}m{s:02d}s" if h else f"{m}m{s:02d}s" if m else f"{s}s"

def span(start, end):
    return dur((end - start).total_seconds()) if start and end and start.year > 1 else "-"

hms = lambda t: t.strftime("%H:%M:%S")
clip = lambda s, n=170: s if len(s) <= n else s[: n - 1] + "…"

CONTROL = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|[\x00-\x08\x0b-\x1f\x7f]")
LINE = re.compile(r"^\ufeff?(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\S*Z ?(.*)$")
# actions/cache, setup-java ("gradle cache is not found"), setup-ruby and setup-gradle wordings.
CACHE = re.compile(r"Cache restored from key|Cache not found for input keys|cache is not found"
                   r"|No cache found|Cache hit occurred|Cache Size: |Cache saved with key"
                   r"|Failed to (save|restore)|Gradle User Home|Restored .*cache"
                   r"|cache entry .*(not found|restored)", re.I)
RESTORED = re.compile(r"Cache restored from key|Cache hit occurred|Restored .*cache|cache entry .*restored", re.I)
DOWNLOAD = re.compile(r"Could not (GET|HEAD|resolve|download)|Received status code \d+"
                      r"|Read timed out|Connection reset|Too Many Requests")
# Searched, not anchored: fastlane prefixes Gradle's lines with "[15:52:22]: ▸ ".
TASK = re.compile(r"> Task (:?(?:[^\s:]+:)*)([^\s:]+)(?:\s+([A-Z-]+))?\s*$")
TARGET = re.compile(r"\(in target '([^']+)' from project")
RESULT = re.compile(r"BUILD (SUCCESSFUL|FAILED) in|\*\* (BUILD|TEST) (SUCCEEDED|FAILED) \*\*"
                    r"|^##\[error\]|lost communication with the server")
SKIPPED_OUTCOMES = {"UP-TO-DATE", "FROM-CACHE", "NO-SOURCE", "SKIPPED"}

rc, out, err = gh("run", "view", a.run, "--repo", a.repo,
                  "--json", "displayTitle,event,headSha,status,conclusion,jobs")
if rc:
    sys.exit(err.strip() or "gh run view failed")
run = json.loads(out)
print(f"run {a.run} {a.repo}: {run['event']}, {run['conclusion'] or run['status']}, "
      f"head {run['headSha'][:9]}, \"{run['displayTitle']}\"")

jobs = [j for j in run["jobs"] if not a.job or a.job.lower() in j["name"].lower()]
if not jobs:
    sys.exit(f"no job matches {a.job!r}; jobs: " + ", ".join(j["name"] for j in run["jobs"]))

for job in jobs:
    jstart, jend = ts(job.get("startedAt")), ts(job.get("completedAt"))
    print(f"\njob \"{job['name']}\" ({job.get('conclusion') or job.get('status')}, "
          f"{span(jstart, jend)}), id {job['databaseId']}")
    print("  steps:")
    for s in job.get("steps", []):
        print(f"    {span(ts(s.get('startedAt')), ts(s.get('completedAt'))):>9}  "
              f"{(s.get('conclusion') or s.get('status') or ''):<9}  {s['name']}")

    # Gradle and Xcode color their output; strip it here so no raw escape reaches the terminal.
    rc, log, err = gh("api", "--allow-escape-sequences",
                      f"repos/{a.repo}/actions/jobs/{job['databaseId']}/logs")
    if rc:
        print(f"  log: unavailable ({clip(err.strip().splitlines()[-1] if err.strip() else 'gh api failed')})")
        continue
    lines, last = [], None
    for raw in log.splitlines():
        line = CONTROL.sub("", raw)
        m = LINE.match(line)
        if m:
            last = ts(m.group(1))
            lines.append((last, m.group(2)))
        elif last:
            lines.append((last, line))

    cache = [(t, x) for t, x in lines if CACHE.search(x)]
    print("  cache:" + ("" if cache else " no cache restore, miss or save lines"))
    for t, x in cache:
        print(f"    {hms(t)}  {clip(x.strip())}")

    downloads = [(t, x) for t, x in lines if DOWNLOAD.search(x)]
    if downloads:
        print(f"  failed downloads: {len(downloads)} lines" + (", first 15:" if len(downloads) > 15 else ":"))
        for t, x in downloads[:15]:
            print(f"    {hms(t)}  {clip(x.strip())}")

    if not a.step:
        continue
    steps = [s for s in job.get("steps", []) if a.step.lower() in s["name"].lower() and s.get("startedAt")]
    if not steps:
        print(f"  phases: no step matches {a.step!r}")
        continue
    st = steps[0]
    wstart = ts(st["startedAt"])
    wend = ts(st.get("completedAt")) or (lines[-1][0] if lines else wstart)
    if wend.year == 1:
        wend = lines[-1][0] if lines else wstart
    window = [(t, x) for t, x in lines if wstart <= t <= wend]
    print(f"  phases of step \"{st['name']}\": {hms(wstart)} -> {hms(wend)}, {span(wstart, wend)}, "
          f"{len(window)} log lines")
    if not window:
        continue

    events, outcomes, kind = [], Counter(), None
    for t, x in window:
        m = TASK.search(x.rstrip())
        if m:
            kind, name, outcome = "gradle task", m.group(2), m.group(3) or ""
            outcomes[outcome or "executed"] += 1
        else:
            m = TARGET.search(x)
            if not m:
                continue
            kind, name, outcome = kind or "xcode target", m.group(1), ""
        events.append((t, name, outcome not in SKIPPED_OUTCOMES))
    if not events:
        print("    no Gradle task or Xcode target lines in this step")
    else:
        if kind == "gradle task":
            print("    gradle tasks: " + ", ".join(f"{k} {v}" for k, v in outcomes.most_common()))
            if outcomes["FROM-CACHE"] and not any(RESTORED.search(x) for _, x in cache):
                print("    no cache was restored in this job, so FROM-CACHE hits are entries this build "
                      "wrote earlier, or a remote build cache if the build configures one")
        else:
            print(f"    xcode targets from {len(events)} diagnostic lines only: a target that built clean "
                  "under -quiet prints nothing, so empty slices are not stalls")
        # About 12 slices of whole minutes; each shows how much ran in it and what ran most.
        size = max(60, -(-int((wend - wstart).total_seconds() / 12) // 60) * 60)
        buckets = {}
        for t, name, ran in events:
            c = buckets.setdefault(int((t - wstart).total_seconds() // size), Counter())
            if ran:
                c[name] += 1
        print(f"    timeline ({dur(size)} slices: {kind}s that ran, commonest names):")
        for b in range(min(buckets), max(buckets) + 1):  # empty slices print 0: a stall shows up
            c = buckets.get(b, Counter())
            names = ", ".join(f"{n} {k}" for n, k in c.most_common(3)) or "-"
            print(f"      {hms(wstart + timedelta(seconds=b * size))}  {sum(c.values()):>5}  {clip(names, 140)}")

        groups = {}
        for t, name, ran in events:
            if a.match and not re.search(a.match, name):
                continue
            g = groups.setdefault(name, {"first": t, "last": t, "n": 0, "ran": 0})
            g["last"] = t
            g["n"] += 1
            g["ran"] += ran
        top = sorted(groups.items(), key=lambda kv: kv[1]["last"] - kv[1]["first"], reverse=True)
        top = top if a.top <= 0 else top[: a.top]
        top.sort(key=lambda kv: kv[1]["first"])
        shown = f"{len(top)} of {len(groups)}" + (f" matching {a.match!r}" if a.match else "")
        print(f"    by {kind} ({shown} with the longest first-to-last span, ordered by start):")
        print(f"      {'first':<8}  {'last':<8}  {'span':>9}  {'count':>5}  {'ran':>5}  name")
        for name, g in top:
            print(f"      {hms(g['first'])}  {hms(g['last'])}  {span(g['first'], g['last']):>9}  "
                  f"{g['n']:>5}  {g['ran']:>5}  {name}")
    for t, x in window:
        if RESULT.search(x):
            print(f"    {hms(t)}  {clip(x.strip())}")
PY
