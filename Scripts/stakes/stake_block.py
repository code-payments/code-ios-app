#!/usr/bin/env python3
"""Emit and parse the stake block shared by every gardener stake.

Contract: docs/gardener/stakes.md in the orchestrator repo. Each stake prints one machine line per
row to stdout and appends a markdown table to $GITHUB_STEP_SUMMARY when that variable is set.

  stake_block.py parse [--markdown] [--stake NAME] [FILE ...]   rows from job logs or a summary
  stake_block.py emit --stake NAME [--title TEXT]               rows from TSV on stdin

`parse` prints each row as tab-separated fields and exits 0 when it found at least one valid row,
2 otherwise. `emit` reads `metric<TAB>base<TAB>head<TAB>verdict` lines, computes the delta, emits
the block and exits with the block's exit code (0 pass/report, 1 fail, 2 error).
"""
import argparse
import os
import re
import subprocess
import sys
import time
import traceback

PREFIX = "GARDENER-STAKE"
FORMAT = "1"
NONE = "-"
STAKES = ("suppressions", "phase_times", "fixtures", "app_size")
VERDICTS = ("pass", "fail", "report", "error")
COLUMNS = ("stake", "metric", "base", "head", "delta", "verdict")

EXIT_OK, EXIT_FAIL, EXIT_ERROR = 0, 1, 2

# Unanchored: GitHub prefixes every log line with a timestamp.
MACHINE = re.compile(PREFIX + r"\t(\d+)\t([^\t\r\n]*)\t([^\t\r\n]*)\t([^\t\r\n]*)\t([^\t\r\n]*)"
                     r"\t([^\t\r\n]*)\t([^\t\r\n]*)\s*$")
INTEGER = re.compile(r"-?\d+$")
DELTA = re.compile(r"[+-]?\d+$|-$")
FORBIDDEN = re.compile(r"[\t\r\n]")


class StakeError(ValueError):
    pass


class Row(object):
    __slots__ = COLUMNS

    def __init__(self, stake, metric, base, head, delta, verdict):
        self.stake, self.metric, self.base, self.head = stake, metric, base, head
        self.delta, self.verdict = delta, verdict

    def fields(self):
        return tuple(getattr(self, c) for c in COLUMNS)

    def __eq__(self, other):
        return isinstance(other, Row) and self.fields() == other.fields()

    def __ne__(self, other):
        return not self == other

    def __repr__(self):
        return "Row%r" % (self.fields(),)


def clean(value):
    """A cell value: str, tabs and newlines folded to spaces, empty or None as NONE."""
    if value is None:
        return NONE
    text = FORBIDDEN.sub(" ", str(value)).strip()
    return text or NONE


def delta(base, head):
    """head - base for two integers, signed ("+3", "-2", "0"); NONE when either is not one."""
    base, head = clean(base), clean(head)
    if not (INTEGER.match(base) and INTEGER.match(head)):
        return NONE
    d = int(head) - int(base)
    return "+%d" % d if d > 0 else str(d)


def row(stake, metric, base=NONE, head=NONE, verdict="report", delta_value=None):
    """Build a validated row. The delta is computed from base and head unless given."""
    r = Row(clean(stake), clean(metric), clean(base), clean(head),
            delta(base, head) if delta_value is None else clean(delta_value), clean(verdict))
    validate(r)
    return r


def validate(r):
    if r.stake not in STAKES:
        raise StakeError("unknown stake %r" % r.stake)
    if r.verdict not in VERDICTS:
        raise StakeError("unknown verdict %r" % r.verdict)
    if r.metric == NONE:
        raise StakeError("empty metric")
    if not DELTA.match(r.delta):
        raise StakeError("bad delta %r" % r.delta)
    for value in r.fields():
        if FORBIDDEN.search(value) or value == "":
            raise StakeError("bad cell %r" % value)


def exit_code(rows):
    """2 if any row is error, else 1 if any row is fail, else 0."""
    verdicts = set(r.verdict for r in rows)
    if "error" in verdicts:
        return EXIT_ERROR
    if "fail" in verdicts:
        return EXIT_FAIL
    return EXIT_OK


def machine_line(r):
    return "\t".join((PREFIX, FORMAT) + r.fields())


HEADER = "| " + " | ".join(COLUMNS) + " |"


def md_cell(value):
    # Backslash first: GFM reads `\\|` as an escaped backslash and then a cell delimiter.
    return value.replace("\\", "\\\\").replace("|", "\\|")


def md_unescape_split(line):
    """Split a table row on unescaped pipes; `\\x` stands for `x` inside a cell."""
    cells, cur, i = [], [], 0
    while i < len(line):
        c = line[i]
        if c == "\\" and i + 1 < len(line):
            cur.append(line[i + 1])
            i += 2
            continue
        if c == "|":
            cells.append("".join(cur))
            cur = []
        else:
            cur.append(c)
        i += 1
    cells.append("".join(cur))
    return cells


def _escape_data(value):
    return value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def _escape_property(value):
    return _escape_data(value).replace(":", "%3A").replace(",", "%2C")


def annotation(level, message, file=None):
    """A GitHub workflow command line, escaped so PR-controlled paths cannot end or inject one.

    level is error, warning or notice. Property values (file) escape % CR LF : and ,; the
    message escapes % CR LF.
    """
    if level not in ("error", "warning", "notice"):
        raise StakeError("bad annotation level %r" % level)
    props = " file=%s" % _escape_property(file) if file is not None else ""
    return "::%s%s::%s" % (level, props, _escape_data(message))


def markdown(rows, title, notes=()):
    out = ["### Stake: %s" % title, "", HEADER,
           "|" + "---|" * len(COLUMNS)]
    for r in rows:
        out.append("| " + " | ".join(md_cell(v) for v in r.fields()) + " |")
    if notes:
        out.append("")
        out.extend("- %s" % n for n in notes)
    out.append("")
    return "\n".join(out) + "\n"


def emit(rows, title=None, notes=(), out=None, summary_path=None):
    """Print the machine lines, append the markdown table to the summary, return the exit code.

    summary_path defaults to $GITHUB_STEP_SUMMARY; nothing is written when it is unset or empty.
    Notes go to the markdown only. Detail lines (annotations, per-file lists) are printed by the
    caller after this returns, and the parser ignores them.
    """
    out = out or sys.stdout
    rows = list(rows)
    if not rows:
        raise StakeError("a stake block needs at least one row")
    for r in rows:
        validate(r)
        out.write(machine_line(r) + "\n")
    out.flush()
    if summary_path is None:
        summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(markdown(rows, title or rows[0].stake, notes))
    return exit_code(rows)


DEFAULT_BUDGET_S = 60


def wall_row(stake, started):
    """The `wall_s` row every block ends with: seconds since `started` (time.monotonic())."""
    return row(stake, "wall_s", NONE, int(round(time.monotonic() - started)), "report")


CONTROL = re.compile(r"[\x00-\x1f\x7f]")


def note(text):
    """A summary note with control characters folded to spaces and backticks to quotes, so a
    PR-controlled path cannot add lines or break out of the code span it is wrapped in."""
    return CONTROL.sub(" ", str(text)).replace("`", "'")


def error_exit(stake, message, started, out=None, summary_path=None):
    """Infra or input failure after arguments parsed: one `error` row plus wall_s, exit 2."""
    print("%s: %s" % (stake, message), file=sys.stderr)
    return emit([row(stake, "error", NONE, NONE, "error"), wall_row(stake, started)], stake,
                notes=[note(message)], out=out, summary_path=summary_path)


class BudgetExceeded(Exception):
    pass


class Deadline(object):
    """A wall-time budget. `check()` raises BudgetExceeded once it is spent; `remaining()` is the
    seconds left for a subprocess timeout, and raises BudgetExceeded too once nothing is left, so no
    call starts after the budget ends."""

    def __init__(self, started, budget):
        self.started, self.budget = started, budget

    def remaining(self):
        self.check()
        return max(0.01, self.budget - (time.monotonic() - self.started))

    def check(self):
        if time.monotonic() - self.started > self.budget:
            raise BudgetExceeded("exceeded the %ds budget" % self.budget)


class GitError(Exception):
    pass


def git(repo, *args, **kw):
    """stdout bytes of `git -C repo args`. `input` is fed to stdin; `deadline` bounds the call.
    Raises GitError carrying git's last stderr line on a non-zero exit."""
    deadline = kw.get("deadline")
    try:
        r = subprocess.run(("git", "-C", repo) + args, input=kw.get("input"), stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=deadline.remaining() if deadline else None)
    except subprocess.TimeoutExpired:
        raise BudgetExceeded("git %s ran past the budget" % (args[0] if args else ""))
    except OSError as e:
        raise GitError("cannot run git: %s" % e)
    if r.returncode:
        lines = r.stderr.decode("utf-8", "replace").strip().splitlines()
        raise GitError("git %s: %s" % (args[0] if args else "", lines[-1] if lines else "exit %d" % r.returncode))
    return r.stdout


def read_blobs(repo, shas, deadline=None):
    """{sha: bytes} for the blobs `shas` through one `git cat-file --batch`. A missing object is
    left out of the result."""
    shas = sorted(set(shas))
    out = git(repo, "cat-file", "--batch", input=("\n".join(shas) + "\n").encode("ascii") if shas else b"",
              deadline=deadline)
    blobs, pos = {}, 0
    for sha in shas:
        nl = out.index(b"\n", pos)
        header = out[pos:nl].split(b" ")
        pos = nl + 1
        if len(header) == 3 and header[1] == b"blob":
            size = int(header[2])
            blobs[sha] = out[pos:pos + size]
            pos += size + 1
    return blobs


def guard(stake, main):
    """Run main(); an unhandled exception becomes an `error` row and exit 2, never exit 1."""
    started = time.monotonic()
    try:
        return main()
    except SystemExit:
        raise
    except (BudgetExceeded, GitError) as e:
        try:
            return error_exit(stake, str(e), started)
        except Exception:  # noqa: BLE001
            return EXIT_ERROR
    except Exception:  # noqa: BLE001 - any crash is an infra error by contract
        traceback.print_exc()
        message = "unhandled %s" % sys.exc_info()[0].__name__
        try:
            return error_exit(stake, message, started)
        except Exception:  # noqa: BLE001
            return EXIT_ERROR


def parse_lines(text, stake=None):
    """Rows from any text holding machine lines (a job log, captured stdout)."""
    rows = []
    for line in text.splitlines():
        m = MACHINE.search(line)
        if not m:
            continue
        if m.group(1) != FORMAT:
            raise StakeError("unsupported stake format %s" % m.group(1))
        r = Row(*m.groups()[1:])
        validate(r)
        if stake is None or r.stake == stake:
            rows.append(r)
    return rows


def parse_markdown(text, stake=None):
    """Rows from the summary tables this module writes."""
    rows, in_table = [], False
    for line in text.splitlines():
        line = line.strip()
        if line == HEADER:
            in_table = True
            continue
        if not in_table:
            continue
        if not line.startswith("|"):
            in_table = False
            continue
        if set(line) <= set("|-: "):
            continue
        cells = [c.strip() for c in md_unescape_split(line)[1:-1]]
        if len(cells) != len(COLUMNS):
            raise StakeError("bad table row %r" % line)
        r = Row(*cells)
        validate(r)
        if stake is None or r.stake == stake:
            rows.append(r)
    return rows


def main(argv=None):
    p = argparse.ArgumentParser(prog="stake_block.py", description="Emit or parse a gardener stake block.")
    sub = p.add_subparsers(dest="cmd")
    pp = sub.add_parser("parse", help="print rows found in job logs, captured stdout or a summary")
    pp.add_argument("files", nargs="*", help="files to read; stdin when none")
    pp.add_argument("--markdown", action="store_true", help="read summary tables, not machine lines")
    pp.add_argument("--stake", choices=STAKES, help="keep rows of this stake only")
    pe = sub.add_parser("emit", help="emit a block from metric/base/head/verdict TSV on stdin")
    pe.add_argument("--stake", required=True, choices=STAKES)
    pe.add_argument("--title")
    a = p.parse_args(argv)
    if not a.cmd:
        p.print_usage(sys.stderr)
        return EXIT_ERROR
    try:
        if a.cmd == "parse":
            texts = [sys.stdin.read()] if not a.files else []
            for name in a.files:
                with open(name, encoding="utf-8", errors="replace") as fh:
                    texts.append(fh.read())
            rows = []
            for text in texts:
                rows.extend(parse_markdown(text, a.stake) if a.markdown else parse_lines(text, a.stake))
            for r in rows:
                print("\t".join(r.fields()))
            if not rows:
                print("no stake rows found", file=sys.stderr)
                return EXIT_ERROR
            return EXIT_OK
        rows = []
        for n, line in enumerate(sys.stdin.read().splitlines(), 1):
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 4:
                raise StakeError("stdin line %d: want metric, base, head, verdict" % n)
            rows.append(row(a.stake, parts[0], parts[1], parts[2], parts[3]))
        return emit(rows, a.title)
    except (StakeError, OSError) as e:
        print("stake_block: %s" % e, file=sys.stderr)
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
