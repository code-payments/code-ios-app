#!/usr/bin/env python3
"""Fixture-drift stake: write and check an app's test-vectors.manifest.

Contract: docs/gardener/stakes.md, "Fixture manifest".

  fixture_manifest.py write --orchestrator PATH [--rev REV] [--app .] [--out test-vectors.manifest]
  fixture_manifest.py check [--manifest test-vectors.manifest] [--app .] [--mode report|enforce]
  fixture_manifest.py hash FILE ...

`write` runs where the private orchestrator repo is readable (a sync PR, the weekly sweep).
`check` runs in public app CI with no access to it. `hash` prints the normalized SHA-256 of each
file. Exit 0 pass/report, 1 drift in enforce mode, 2 usage or infra error.
"""
import argparse
import hashlib
import json
import os
import re
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stake_block as sb  # noqa: E402

STAKE = "fixtures"
MANIFEST_FORMAT = "1"
# Dropped from a top-level JSON object only, as test-vectors/check_fixture_copies.py drops them.
PROVENANCE = ("source", "spec", "note")
HEX40 = re.compile(r"[0-9a-f]{40}$")
HEX64 = re.compile(r"[0-9a-f]{64}$")


def normalized_bytes(raw):
    """The bytes a fixture is hashed over.

    JSON that parses: json.loads(raw) (UTF-8/16/32 detected as json.loads does), drop PROVENANCE
    keys when the root is an object, then json.dumps(sort_keys=True, separators=(",", ":"),
    ensure_ascii=False) encoded as UTF-8. Anything that does not parse, or whose normalized text
    holds a lone surrogate and so cannot be encoded: the raw bytes unchanged.
    """
    try:
        value = json.loads(raw)
    except ValueError:  # includes UnicodeDecodeError and JSONDecodeError
        return raw
    if isinstance(value, dict):
        value = dict((k, v) for k, v in value.items() if k not in PROVENANCE)
    try:
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    except UnicodeEncodeError:  # a lone surrogate escape such as "\ud800": not encodable as UTF-8
        return raw


def fixture_sha256(raw):
    return hashlib.sha256(normalized_bytes(raw)).hexdigest()


def short(sha):
    return sha[:12] if sha and sha != sb.NONE else sb.NONE


def safe_path(path):
    """True for a relative path with no empty, `.` or `..` segment: a PR edits the manifest, so a
    listed path must not point outside the app checkout."""
    return bool(path) and not path.startswith("/") and "\\" not in path and \
        all(seg not in ("", ".", "..") for seg in path.split("/"))


class Manifest(object):
    def __init__(self, orchestrator, entries, canonical=()):
        self.orchestrator = orchestrator
        self.entries = entries  # path -> (copy sha256, canonical sha256)
        # Every canonical fixture basename at the synced commit, copied or not, so check can
        # flag a later app copy of a fixture that had none when the manifest was written.
        self.canonical = set(canonical) | set(os.path.basename(p) for p in entries)


def read_manifest(path):
    """Parse test-vectors.manifest. Raises ValueError with the line on any malformed input."""
    fmt, orchestrator, entries, canonical = None, None, {}, set()
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            where = "%s:%d" % (path, n)
            if parts[0] == "format" and len(parts) == 2:
                fmt = parts[1]
            elif parts[0] == "orchestrator" and len(parts) == 2 and HEX40.match(parts[1]):
                orchestrator = parts[1]
            elif parts[0] == "canonical" and len(parts) == 2 and parts[1] and "/" not in parts[1]:
                canonical.add(parts[1])
            elif len(parts) == 3 and HEX64.match(parts[1]) and HEX64.match(parts[2]):
                if parts[0] in entries or not safe_path(parts[0]):
                    raise ValueError("%s: bad or duplicate path %r" % (where, parts[0]))
                entries[parts[0]] = (parts[1], parts[2])
            else:
                raise ValueError("%s: unrecognized line %r" % (where, line))
    if fmt != MANIFEST_FORMAT:
        raise ValueError("%s: format must be %s, got %r" % (path, MANIFEST_FORMAT, fmt))
    if not orchestrator:
        raise ValueError("%s: missing orchestrator line" % path)
    return Manifest(orchestrator, entries, canonical)


def render_manifest(manifest):
    out = ["# test-vectors.manifest: written by fixture_manifest.py write; do not edit by hand.",
           "# path<TAB>sha256 of this copy<TAB>sha256 of the orchestrator's copy, both normalized",
           "# canonical<TAB>basename: every test-vectors/*.json at the synced commit",
           "format\t" + MANIFEST_FORMAT, "orchestrator\t" + manifest.orchestrator]
    for name in sorted(manifest.canonical, key=lambda n: n.encode("utf-8")):
        out.append("canonical\t" + name)
    for path in sorted(manifest.entries, key=lambda p: p.encode("utf-8")):
        copy, canonical = manifest.entries[path]
        out.append("\t".join((path, copy, canonical)))
    return "\n".join(out) + "\n"


def cmd_hash(a):
    for name in a.files:
        with open(name, "rb") as fh:
            print("%s\t%s" % (fixture_sha256(fh.read()), name))
    return sb.EXIT_OK


MAX_ANNOTATIONS = 20


def canonical_fixtures(orchestrator, commit, deadline):
    """{basename: bytes} of every test-vectors/*.json directly under the orchestrator at `commit`."""
    out = sb.git(orchestrator, "ls-tree", "-z", commit, "test-vectors/", deadline=deadline)
    names = {}
    for entry in out.split(b"\0"):
        if not entry:
            continue
        meta, _, path = entry.partition(b"\t")
        sha = meta.decode("ascii").split(" ")
        name = path.decode("utf-8", "replace")
        base = name[len("test-vectors/"):]
        if sha[1] == "blob" and base.endswith(".json") and "/" not in base:
            names[base] = sha[2]
    blobs = sb.read_blobs(orchestrator, names.values(), deadline)
    missing = [n for n, sha in names.items() if sha not in blobs]
    if missing:
        raise sb.GitError("blob of %s is missing from %s" % (missing[0], orchestrator))
    return dict((n, blobs[sha]) for n, sha in names.items())


def tracked_copies(app, canonical, deadline):
    """Sorted tracked paths in the app whose basename is a canonical fixture name. Symlinks (mode
    120000) and tracked files missing from the work tree are skipped, as the contract skips symlinks."""
    out = sb.git(app, "ls-files", "-s", "-z", deadline=deadline)
    paths = set()
    for rec in out.split(b"\0"):
        if not rec or b"\t" not in rec:
            continue
        meta, raw = rec.split(b"\t", 1)
        if meta.startswith(b"120000"):
            continue
        p = raw.decode("utf-8", "replace")
        if p.rsplit("/", 1)[-1] in canonical and regular_file(app, p):
            paths.add(p)
    return sorted(paths, key=lambda p: p.encode("utf-8"))


def regular_file(app, path):
    """True when app/path is a regular file reached without following a symlink at any level, so a
    PR cannot point a listed or tracked path outside the checkout through a symlinked directory."""
    full = app
    for part in path.split("/"):
        full = os.path.join(full, part)
        if os.path.islink(full):
            return False
    return os.path.isfile(full)


def file_hash(app, path):
    """Normalized hash of the work-tree file, or None when it is not a regular file (see
    `regular_file`)."""
    full = os.path.join(app, path)
    if not regular_file(app, path):
        return None
    with open(full, "rb") as fh:
        return fixture_sha256(fh.read())


def cmd_write(a, started):
    deadline = sb.Deadline(started, sb.DEFAULT_BUDGET_S)
    if not os.path.isdir(a.orchestrator):
        return sb.error_exit(STAKE, "--orchestrator %s is not a directory" % a.orchestrator, started)
    commit = sb.git(a.orchestrator, "rev-parse", "--verify", "--end-of-options", a.rev + "^{commit}",
                    deadline=deadline).decode().strip()
    if not HEX40.match(commit):
        return sb.error_exit(STAKE, "--rev %s did not resolve to a full commit" % a.rev, started)
    fixtures = canonical_fixtures(a.orchestrator, commit, deadline)
    if not fixtures:
        return sb.error_exit(STAKE, "no test-vectors/*.json at %s in %s" % (commit[:12], a.orchestrator), started)
    canonical_hash = dict((n, fixture_sha256(raw)) for n, raw in fixtures.items())
    entries = {}
    for path in tracked_copies(a.app, canonical_hash, deadline):
        copy = file_hash(a.app, path)
        if copy is not None:  # tracked but deleted in the work tree: not a copy any more
            entries[path] = (copy, canonical_hash[path.rsplit("/", 1)[-1]])
    manifest = Manifest(commit, entries, canonical_hash)
    out = os.path.join(a.app, a.out)
    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
    with open(out, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(render_manifest(manifest))
    known = sum(1 for copy, canonical in entries.values() if copy != canonical)
    rows = [sb.row(STAKE, "synced_from", sb.NONE, short(commit), "report", delta_value=sb.NONE),
            sb.row(STAKE, "listed", sb.NONE, len(entries), "report"),
            sb.row(STAKE, "known_drift", sb.NONE, known, "report"),
            sb.wall_row(STAKE, started)]
    return sb.emit(rows, STAKE + " (write)",
                   notes=["wrote %s: %d canonical fixtures, %d copies" % (sb.note(a.out), len(fixtures), len(entries))])


def cmd_check(a, started):
    deadline = sb.Deadline(started, a.budget)
    try:
        manifest = read_manifest(os.path.join(a.app, a.manifest))
    except (OSError, ValueError) as e:
        return sb.error_exit(STAKE, str(e), started)
    enforce = a.mode == "enforce"
    bad = "fail" if enforce else "report"
    changed, missing, unlisted, details = [], [], [], []
    for n, path in enumerate(sorted(manifest.entries, key=lambda p: p.encode("utf-8"))):
        if n % 64 == 0:
            deadline.check()
        current = file_hash(a.app, path)
        if current is None:
            missing.append(path)
            details.append((path, "missing", manifest.entries[path][0], sb.NONE))
        elif current != manifest.entries[path][0]:
            changed.append(path)
            details.append((path, "changed", manifest.entries[path][0], current))
    for path in tracked_copies(a.app, manifest.canonical, deadline):
        if path not in manifest.entries:
            unlisted.append(path)
            current = file_hash(a.app, path)
            details.append((path, "unlisted", sb.NONE, current or sb.NONE))
    drift = sorted((p for p, (copy, canonical) in manifest.entries.items() if copy != canonical),
                   key=lambda p: p.encode("utf-8"))

    def count_row(metric, items):
        return sb.row(STAKE, metric, sb.NONE, len(items), bad if items else "pass")

    rows = [sb.row(STAKE, "synced_from", sb.NONE, short(manifest.orchestrator), "report", delta_value=sb.NONE),
            sb.row(STAKE, "listed", sb.NONE, len(manifest.entries), "report"),
            count_row("changed", changed), count_row("missing", missing), count_row("unlisted", unlisted),
            sb.row(STAKE, "known_drift", sb.NONE, len(drift), "report")]
    notes, annotations = [], []
    for path, kind, was, now in details:
        rows.append(sb.row(STAKE, "file:" + path, short(was), short(now), bad, delta_value=sb.NONE))
        notes.append("`%s`: %s" % (sb.note(path), kind))
        if len(annotations) < MAX_ANNOTATIONS:
            what = {"changed": "changed without a manifest update",
                    "missing": "is listed in the manifest but not in the tree",
                    "unlisted": "is not listed in the manifest, though its name is a canonical fixture"}[kind]
            annotations.append(sb.annotation("error" if enforce else "warning",
                                             "Fixture copy %s. Resync it and rewrite the manifest." % what,
                                             file=path))
    for path in drift:
        copy, canonical = manifest.entries[path]
        rows.append(sb.row(STAKE, "drift:" + path, short(canonical), short(copy), "report", delta_value=sb.NONE))
    if drift:
        notes.append("%d listed copies differed from the orchestrator when the manifest was written" % len(drift))
    if len(details) > MAX_ANNOTATIONS:
        notes.append("%d more copies differ; the first %d are annotated" % (len(details) - MAX_ANNOTATIONS,
                                                                        MAX_ANNOTATIONS))
    rows.append(sb.wall_row(STAKE, started))
    code = sb.emit(rows, STAKE, notes=["mode %s" % a.mode] + notes)
    for line in annotations:
        print(line)
    return code


def main(argv=None):
    started = time.monotonic()
    p = argparse.ArgumentParser(prog="fixture_manifest.py", description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd")
    pw = sub.add_parser("write", help="write the manifest from the orchestrator's test-vectors/")
    pw.add_argument("--orchestrator", required=True, help="path to an orchestrator checkout")
    pw.add_argument("--rev", default="HEAD", help="orchestrator revision to sync from (default HEAD)")
    pw.add_argument("--app", default=".", help="app repo root (default .)")
    pw.add_argument("--out", default="test-vectors.manifest", help="manifest path, relative to --app")
    pc = sub.add_parser("check", help="re-hash the app's fixture copies against the manifest")
    pc.add_argument("--manifest", default="test-vectors.manifest", help="manifest path, relative to --app")
    pc.add_argument("--app", default=".", help="app repo root (default .)")
    pc.add_argument("--mode", choices=("report", "enforce"), default="report",
                    help="enforce turns changed, missing and unlisted copies into fail (default report)")
    pc.add_argument("--budget", type=int, default=sb.DEFAULT_BUDGET_S, help="wall-time budget in seconds")
    ph = sub.add_parser("hash", help="print the normalized SHA-256 of each file")
    ph.add_argument("files", nargs="+")
    a = p.parse_args(argv)
    if not a.cmd:
        p.print_usage(sys.stderr)
        return sb.EXIT_ERROR
    if a.cmd != "hash" and not os.path.isdir(a.app):
        p.error("--app %s is not a directory" % a.app)
    try:
        if a.cmd == "hash":
            return cmd_hash(a)
        if a.cmd == "write":
            return cmd_write(a, started)
        return cmd_check(a, started)
    except OSError as e:
        print("fixture_manifest.py: %s" % e, file=sys.stderr)
        return sb.EXIT_ERROR


if __name__ == "__main__":
    sys.exit(sb.guard(STAKE, main))
