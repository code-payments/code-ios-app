#!/usr/bin/env python3
"""Suppression-count stake: matching lines per pattern at the merge-base and at HEAD.

Contract: docs/gardener/stakes.md, "Suppression count".

  suppressions.py --baseline stakes/suppressions-baseline.tsv
                  [--exclude-from stakes/suppressions-exclude.txt]
                  [--base-ref origin/main | --no-base] [--repo .] [--update-baseline]
                  [--budget 60]

A ratchet pattern fails when its HEAD count exceeds the count in the baseline file at HEAD.
Report patterns never fail. Exit 0 pass/report, 1 ratchet fail, 2 usage or infra error.
"""
import argparse
import os
import re
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stake_block as sb  # noqa: E402

STAKE = "suppressions"
MODES = ("ratchet", "report")
ID = re.compile(r"[a-z][a-z0-9_]*$")


class Pattern(object):
    def __init__(self, pid, regex, mode, count, files, lineno=0):
        self.id, self.regex, self.mode, self.count, self.files = pid, regex, mode, count, files
        self.compiled = re.compile(regex)
        self.lineno = lineno  # 1-based line in the baseline file, for --update-baseline


def read_baseline(path):
    """Parse the baseline TSV: id, regex, mode, count, files. Raises ValueError on a bad line."""
    patterns, seen = [], set()
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.split("\t")
            where = "%s:%d" % (path, n)
            if len(parts) != 5:
                raise ValueError("%s: want 5 tab-separated fields, got %d" % (where, len(parts)))
            pid, regex, mode, count, files = parts
            if not ID.match(pid) or pid in seen:
                raise ValueError("%s: bad or duplicate id %r" % (where, pid))
            if mode not in MODES:
                raise ValueError("%s: mode must be ratchet or report, got %r" % (where, mode))
            if not re.match(r"\d+$", count):
                raise ValueError("%s: count must be a non-negative integer, got %r" % (where, count))
            globs = [g for g in files.split(",") if g]
            if not globs:
                raise ValueError("%s: files needs at least one glob" % where)
            try:
                pat = Pattern(pid, regex, mode, int(count), [glob_regex(g) for g in globs], n)
            except re.error as e:
                raise ValueError("%s: bad regex or glob in %r: %s" % (where, line, e))
            patterns.append(pat)
            seen.add(pid)
    if not patterns:
        raise ValueError("%s: no patterns" % path)
    return patterns


def glob_regex(glob):
    """Compile a path glob matched against the whole repo-relative POSIX path.

    `**/` matches zero or more leading directories, a trailing `/**` everything below, any other
    `**` any run of characters; `*` matches within one segment, `?` one non-slash character,
    `[...]` a character class (`[!...]` negates). Case-sensitive.
    """
    out, i, n = [], 0, len(glob)
    while i < n:
        c = glob[i]
        if glob.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif glob.startswith("/**", i) and i + 3 == n:
            out.append("/.*")
            i += 3
        elif glob.startswith("**", i):
            out.append(".*")
            i += 2
        elif c == "*":
            out.append("[^/]*")
            i += 1
        elif c == "?":
            out.append("[^/]")
            i += 1
        elif c == "[":
            j = glob.find("]", i + 2)
            if j < 0:
                raise ValueError("unclosed [ in glob %r" % glob)
            body = glob[i + 1:j]
            if body.startswith("!"):
                body = "^" + body[1:]
            out.append("[" + body.replace("\\", "\\\\") + "]")
            i = j + 1
        else:
            out.append(re.escape(c))
            i += 1
    try:
        return re.compile("".join(out) + r"\Z")
    except re.error as e:
        raise ValueError("bad glob %r: %s" % (glob, e))


def selected(path, includes, excludes):
    """True when the path matches an include glob and no exclude glob (compiled by glob_regex)."""
    return any(g.match(path) for g in includes) and not any(g.match(path) for g in excludes)


def read_excludes(path):
    """One glob per line; blank lines and lines starting with # are skipped."""
    if not path:
        return []
    with open(path, encoding="utf-8") as fh:
        return [glob_regex(l.strip()) for l in fh if l.strip() and not l.lstrip().startswith("#")]


MAX_ANNOTATIONS = 20


def tree_blobs(repo, rev, deadline):
    """[(path, blob sha)] for the regular files in the tree of `rev`."""
    out = sb.git(repo, "ls-tree", "-rz", rev, deadline=deadline)
    files = []
    for entry in out.split(b"\0"):
        if not entry:
            continue
        meta, _, path = entry.partition(b"\t")
        mode, kind, sha = meta.decode("ascii").split(" ")
        if kind == "blob" and mode != "120000":  # symlinks hold a path, not source
            files.append((path.decode("utf-8", "replace"), sha))
    return files


def count_tree(repo, rev, patterns, excludes, deadline):
    """{pattern id: {path: matching lines}} for the files of `rev`.

    A file counts for a pattern when its path matches one of the pattern's globs and none of the
    excludes. Matching lines are counted once per line, as `rg -c` does.
    """
    wanted = {}  # path -> (sha, patterns that count it)
    for path, sha in tree_blobs(repo, rev, deadline):
        if any(x.match(path) for x in excludes):
            continue
        pats = [p for p in patterns if any(g.match(path) for g in p.files)]
        if pats:
            wanted[path] = (sha, pats)
    deadline.check()
    blobs = sb.read_blobs(repo, [sha for sha, _ in wanted.values()], deadline)
    result = dict((p.id, {}) for p in patterns)
    memo = {}  # (sha, pattern id) -> count; identical blobs are scanned once
    for n, path in enumerate(sorted(wanted)):
        if n % 256 == 0:
            deadline.check()
        sha, pats = wanted[path]
        if sha not in blobs:
            raise sb.GitError("object %s of %s is missing from %s" % (sha[:12], path, repo))
        lines = None
        for p in pats:
            key = (sha, p.id)
            if key not in memo:
                if lines is None:
                    lines = blobs[sha].decode("utf-8", "replace").split("\n")
                search = p.compiled.search
                memo[key] = sum(1 for line in lines if search(line))
            if memo[key]:
                result[p.id][path] = memo[key]
    return result


def update_baseline(path, patterns, head_totals):
    """Rewrite the count field of each pattern line; every other byte of the file stays."""
    with open(path, "rb") as fh:
        data = fh.read()
    lines = data.split(b"\n")
    by_line = dict((p.lineno, p) for p in patterns)
    for n, line in enumerate(lines, 1):
        p = by_line.get(n)
        if p is None:
            continue
        fields = line.split(b"\t")
        fields[3] = str(head_totals[p.id]).encode("ascii")
        lines[n - 1] = b"\t".join(fields)
    new = b"\n".join(lines)
    if new != data:
        with open(path, "wb") as fh:
            fh.write(new)
    return new != data


def main(argv=None):
    started = time.monotonic()
    p = argparse.ArgumentParser(prog="suppressions.py", description=__doc__.splitlines()[0])
    p.add_argument("--baseline", required=True, help="committed baseline TSV")
    p.add_argument("--exclude-from", help="file of globs to leave out (tests, generated code)")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--base-ref", help="ref whose merge-base with HEAD gives the base counts")
    g.add_argument("--no-base", action="store_true", help="no base column (weekly run on the base branch)")
    p.add_argument("--repo", default=".", help="git work tree to count in (default .)")
    p.add_argument("--update-baseline", action="store_true",
                   help="rewrite the count column with HEAD counts and exit 0")
    p.add_argument("--budget", type=int, default=sb.DEFAULT_BUDGET_S, help="wall-time budget in seconds")
    a = p.parse_args(argv)
    if not os.path.isdir(a.repo):
        p.error("--repo %s is not a directory" % a.repo)
    try:
        patterns = read_baseline(a.baseline)
        excludes = read_excludes(a.exclude_from)
    except (OSError, ValueError) as e:
        return sb.error_exit(STAKE, str(e), started)
    deadline = sb.Deadline(started, a.budget)

    head_counts = count_tree(a.repo, "HEAD", patterns, excludes, deadline)
    base_counts, notes = None, []
    if not a.no_base:
        merge_base = sb.git(a.repo, "merge-base", a.base_ref, "HEAD", deadline=deadline).decode().strip()
        base_counts = count_tree(a.repo, merge_base, patterns, excludes, deadline)
        notes.append("base is the merge-base with %s, %s" % (sb.note(a.base_ref), merge_base[:12]))

    head_totals = dict((pat.id, sum(head_counts[pat.id].values())) for pat in patterns)
    rows, failed = [], []
    for pat in patterns:
        head = head_totals[pat.id]
        base = sb.NONE if base_counts is None else sum(base_counts[pat.id].values())
        if a.update_baseline or pat.mode == "report":
            verdict = "report"
        elif head > pat.count:
            verdict = "fail"
            failed.append(pat)
        else:
            verdict = "pass"
        rows.append(sb.row(STAKE, pat.id, base, head, verdict))
        if pat.mode == "ratchet" and not a.update_baseline:
            if head > pat.count:
                notes.append("%s: %d now, baseline %d. Raise the count in the baseline file in this "
                             "diff if the new use is intended." % (pat.id, head, pat.count))
            elif head < pat.count:
                notes.append("%s: %d now, baseline %d, so the baseline can drop to %d."
                             % (pat.id, head, pat.count, head))

    annotations = []
    if failed:
        rising = {}  # path -> [(pattern id, base, head)]
        for pat in failed:
            for path, n in head_counts[pat.id].items():
                before = 0 if base_counts is None else base_counts[pat.id].get(path, 0)
                if n > before:
                    rising.setdefault(path, []).append((pat.id, before, n))
        paths = sorted(rising)
        for path in paths[:MAX_ANNOTATIONS]:
            detail = ", ".join("%s %d -> %d" % r for r in rising[path])
            annotations.append(sb.annotation(
                "error", "Suppression count rose (%s). Remove the new use, or raise the count in "
                "the baseline file in this PR." % detail, file=path))
            notes.append("`%s`: %s" % (sb.note(path), detail))
        if len(paths) > MAX_ANNOTATIONS:
            notes.append("%d more files rose; the first %d are annotated" % (len(paths) - MAX_ANNOTATIONS,
                                                                           MAX_ANNOTATIONS))

    if a.update_baseline:
        changed = update_baseline(a.baseline, patterns, head_totals)
        notes.append("baseline %s" % ("rewritten with the HEAD counts" if changed else "already matches HEAD"))
    rows.append(sb.wall_row(STAKE, started))
    code = sb.emit(rows, STAKE, notes=notes)
    for line in annotations:
        print(line)
    return code


if __name__ == "__main__":
    sys.exit(sb.guard(STAKE, main))
