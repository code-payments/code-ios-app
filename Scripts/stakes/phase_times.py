#!/usr/bin/env python3
"""Phase-times stake: this run's job and step seconds against the median of recent base runs.

Contract: docs/gardener/stakes.md, "Phase times".

  phase_times.py --repo OWNER/REPO --run-id N --job SUBSTR [--job SUBSTR ...]
                 [--base-branch BRANCH | --no-base] [--samples 10]
                 [--gradle-step SUBSTR] [--phase-times-sh PATH] [--budget 60]

Needs `gh` with GH_TOKEN or GITHUB_TOKEN (actions: read). Step seconds come from the jobs API for
this run and the base runs. With --gradle-step, the vendored ci-phase-times.sh splits that step
of each job by Gradle task; those rows have no base. Report only: exit 0, or 2 on usage or infra
error.
"""
import argparse
import datetime
import json
import os
import re
import statistics
import subprocess
import sys
import time
import urllib.parse

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import stake_block as sb  # noqa: E402

STAKE = "phase_times"
REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SPAN = re.compile(r"(?:(\d+)h)?(?:(\d+)m)?(\d+)s$")
GRADLE_ROW = re.compile(r"\s+\d\d:\d\d:\d\d\s+\d\d:\d\d:\d\d\s+(\S+)\s+\d+\s+\d+\s+(\S.*?)\s*$")


class InfraError(Exception):
    pass


def positive(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def gh_api(endpoint, deadline):
    """Parsed JSON of `gh api ENDPOINT`; InfraError with gh's last stderr line on failure."""
    name = endpoint.split("?")[0]
    try:
        r = subprocess.run(["gh", "api", endpoint], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=deadline.remaining())
    except subprocess.TimeoutExpired:
        raise sb.BudgetExceeded("gh api %s ran past the budget" % name)
    except OSError as e:
        raise InfraError("cannot run gh: %s" % e)
    if r.returncode:
        lines = r.stderr.decode("utf-8", "replace").strip().splitlines()
        raise InfraError("gh api %s: %s" % (name, lines[-1] if lines else "exit %d" % r.returncode))
    try:
        return json.loads(r.stdout.decode("utf-8"))
    except ValueError:
        raise InfraError("gh api %s: not JSON" % name)


def seconds(start, end):
    """Whole seconds between two API timestamps, None when either is missing."""
    if not start or not end:
        return None
    fmt = "%Y-%m-%dT%H:%M:%SZ"
    try:
        d = datetime.datetime.strptime(end, fmt) - datetime.datetime.strptime(start, fmt)
    except ValueError:
        return None
    return max(0, int(round(d.total_seconds())))


def find_job(jobs, label):
    """The first job in API order whose name contains the label (case-insensitive)."""
    want = label.lower()
    for job in jobs:
        if want in (job.get("name") or "").lower():
            return job
    return None


def job_metrics(job, label):
    """[(metric, seconds)] for one job: its total, then each step that ran, in run order.

    A job or step without both timestamps, or a step that was skipped, has no metric. Two steps
    with one name get ` #2`, ` #3` so every metric is unique.
    """
    out = []
    total = None if job.get("conclusion") == "skipped" else seconds(job.get("started_at"), job.get("completed_at"))
    if total is not None:
        out.append(("job:%s" % label, total))
    seen = {}
    for step in job.get("steps") or []:
        if step.get("conclusion") == "skipped":
            continue
        name = step.get("name") or "?"
        seen[name] = seen.get(name, 0) + 1
        secs = seconds(step.get("started_at"), step.get("completed_at"))
        if secs is not None:
            out.append(("step:%s :: %s" % (label, name if seen[name] == 1 else "%s #%d" % (name, seen[name])), secs))
    return out


def run_jobs(repo, run_id, deadline):
    return gh_api("repos/%s/actions/runs/%s/jobs?per_page=100" % (repo, run_id), deadline).get("jobs") or []


def gradle_rows(output):
    """[(task name, span seconds)] from the first job's "by gradle task" table in ci-phase-times.sh output."""
    rows, in_table = [], False
    for line in output.splitlines():
        if line.startswith("job \"") and (rows or in_table):
            break  # the second job; the contract takes the first
        if re.match(r"\s+by gradle task\b", line):
            in_table = True
            continue
        if not in_table:
            continue
        m = GRADLE_ROW.match(line)
        if m:
            span = SPAN.match(m.group(1))
            if span:
                h, mi, s = (int(x or 0) for x in span.groups())
                rows.append((m.group(2), h * 3600 + mi * 60 + s))
        elif rows:
            break
    return rows


def run_gradle(a, label, deadline):
    cmd = ["bash", a.phase_times_sh, a.repo, str(a.run_id), a.gradle_step, "--job", label, "--top", "15"]
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=deadline.remaining())
    except subprocess.TimeoutExpired:
        raise sb.BudgetExceeded("ci-phase-times.sh ran past the budget")
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode:
        lines = r.stderr.decode("utf-8", "replace").strip().splitlines()
        raise InfraError("ci-phase-times.sh %s: %s" % (label, lines[-1] if lines else "exit %d" % r.returncode))
    return gradle_rows(out), out


def main(argv=None):
    started = time.monotonic()
    p = argparse.ArgumentParser(prog="phase_times.py", description=__doc__.splitlines()[0])
    p.add_argument("--repo", required=True, help="owner/repo of the run")
    p.add_argument("--run-id", required=True, type=positive, help="the run to measure (github.run_id)")
    p.add_argument("--job", required=True, action="append",
                   help="case-insensitive part of a job name; repeat per job. Also the metric label")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--base-branch", default="main", help="branch whose push runs give the base (default main)")
    g.add_argument("--no-base", action="store_true", help="no base column")
    p.add_argument("--samples", type=positive, default=10, help="base runs in the median (default 10)")
    p.add_argument("--gradle-step", help="case-insensitive part of the step to split by Gradle task")
    p.add_argument("--phase-times-sh", default=os.path.join(HERE, "ci-phase-times.sh"),
                   help="vendored ci-phase-times.sh (default: next to this script)")
    p.add_argument("--budget", type=positive, default=sb.DEFAULT_BUDGET_S, help="wall-time budget in seconds")
    a = p.parse_args(argv)
    if not REPO.match(a.repo):
        p.error("--repo must be owner/repo, got %r" % a.repo)
    if any(not j.strip() for j in a.job):
        p.error("--job must not be empty")
    if a.gradle_step is not None and not os.path.isfile(a.phase_times_sh):
        p.error("--phase-times-sh %s not found" % a.phase_times_sh)
    labels = []
    for j in a.job:
        if j.strip() not in labels:
            labels.append(j.strip())
    deadline = sb.Deadline(started, a.budget)

    try:
        run = gh_api("repos/%s/actions/runs/%d" % (a.repo, a.run_id), deadline)
        head_jobs = run_jobs(a.repo, a.run_id, deadline)
        head, notes = [], []  # head: [(metric, seconds or None)] in label order
        for label in labels:
            job = find_job(head_jobs, label)
            if job is None:
                head.append(("job:%s" % label, None))
                notes.append("no job in run %d matches %s" % (a.run_id, sb.note(label)))
                continue
            metrics = job_metrics(job, label)
            if not any(m == "job:%s" % label for m, _ in metrics):
                metrics.insert(0, ("job:%s" % label, None))
                notes.append("job %s has no timings yet" % sb.note(job.get("name")))
            head.extend(metrics)

        base, base_runs = {}, None
        if not a.no_base:
            workflow = run.get("workflow_id")
            if not workflow:
                raise InfraError("run %d has no workflow_id" % a.run_id)
            runs = gh_api("repos/%s/actions/workflows/%s/runs?branch=%s&event=push&status=success&per_page=%d"
                          % (a.repo, workflow, urllib.parse.quote(a.base_branch, safe=""), a.samples + 1),
                          deadline).get("workflow_runs") or []
            runs = [r for r in runs if r.get("id") != a.run_id][:a.samples]
            base_runs = len(runs)
            if not runs:
                notes.append("no successful push runs of this workflow on %s, so there is no base"
                             % sb.note(a.base_branch))
            for r in runs:
                jobs = run_jobs(a.repo, r["id"], deadline)
                for label in labels:
                    job = find_job(jobs, label)
                    if job is not None:
                        for metric, secs in job_metrics(job, label):
                            base.setdefault(metric, []).append(secs)

        rows = [sb.row(STAKE, "base_runs", sb.NONE, sb.NONE if a.no_base else base_runs, "report")]
        for label in labels:
            for metric, secs in head:
                if metric == "job:%s" % label or metric.startswith("step:%s :: " % label):
                    values = base.get(metric)
                    rows.append(sb.row(STAKE, metric, round(statistics.median(values)) if values else sb.NONE,
                                       sb.NONE if secs is None else secs, "report"))
            if a.gradle_step and find_job(head_jobs, label) is not None:
                table, text = run_gradle(a, label, deadline)
                if not table:
                    hint = [l.strip() for l in text.splitlines() if "phases" in l or "log:" in l]
                    notes.append("no Gradle table for %s%s" % (sb.note(label), ": " + sb.note(hint[0]) if hint else ""))
                for name, secs in table:
                    rows.append(sb.row(STAKE, "gradle:%s :: %s" % (label, name), sb.NONE, secs, "report"))
        rows.append(sb.wall_row(STAKE, started))
        return sb.emit(rows, STAKE, notes=notes)
    except InfraError as e:
        return sb.error_exit(STAKE, str(e), started)


if __name__ == "__main__":
    sys.exit(sb.guard(STAKE, main))
