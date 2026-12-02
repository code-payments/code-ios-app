#!/usr/bin/env python3
#
# Saves and restores the mtimes of the repository's tracked files and their
# directories, next to a DerivedData cache.
#
# The build treats an input whose mtime differs from the one DerivedData recorded
# as changed. A checkout gives every file a new mtime, so a restored DerivedData
# still rebuilds every source in the repository. `save` records each tracked
# file's blob id and mtime, and each directory's entry names and mtime, after a
# build. `restore` puts back the mtime of every one whose content still matches,
# so only what changed since that build rebuilds.
#
# Usage, from the repository root:
#   Scripts/source-mtimes.py save MANIFEST
#   Scripts/source-mtimes.py restore MANIFEST
#
# The output is counts only: CI logs are public.

import hashlib
import json
import os
import subprocess
import sys


def git_paths(*args):
    out = subprocess.run(["git", *args, "-z"], check=True, capture_output=True).stdout
    return [p for p in out.split(b"\0") if p]


def tracked_files():
    """Maps each tracked regular file that matches the index to its blob id."""
    modified = set(git_paths("ls-files", "-m"))
    files = {}
    for entry in git_paths("ls-files", "-s"):
        meta, path = entry.split(b"\t", 1)
        mode, blob, _stage = meta.split(b" ")
        # Symlinks and submodules are left alone: utime would follow the link.
        if mode not in (b"100644", b"100755") or path in modified:
            continue
        files[os.fsdecode(path)] = blob.decode()
    return files


def directories(files):
    """Every directory below the root that holds a tracked file."""
    dirs = set()
    for path in files:
        parent = os.path.dirname(path)
        while parent and parent not in dirs:
            dirs.add(parent)
            parent = os.path.dirname(parent)
    return dirs


def entry_names(path):
    return hashlib.sha256("\0".join(sorted(os.listdir(path))).encode()).hexdigest()


def save(manifest):
    files = tracked_files()
    saved = {"files": {}, "dirs": {}}
    for path, blob in files.items():
        try:
            saved["files"][path] = [blob, os.stat(path).st_mtime_ns]
        except FileNotFoundError:
            pass
    for path in directories(files):
        saved["dirs"][path] = [entry_names(path), os.stat(path).st_mtime_ns]
    with open(manifest, "w") as f:
        json.dump(saved, f)
    print(f"Recorded {len(saved['files'])} file and {len(saved['dirs'])} directory mtimes")


def restore(manifest):
    try:
        with open(manifest) as f:
            saved = json.load(f)
    except FileNotFoundError:
        print("No mtimes saved with this DerivedData: every source keeps its checkout mtime")
        return

    files = tracked_files()
    restored = changed = gone = 0
    for path, (blob, mtime) in saved["files"].items():
        current = files.get(path)
        if current is None:
            gone += 1
        elif current != blob:
            changed += 1
        else:
            os.utime(path, ns=(mtime, mtime))
            restored += 1
    new = len(files.keys() - saved["files"].keys())

    dirs_restored = 0
    for path, (names, mtime) in saved["dirs"].items():
        if os.path.isdir(path) and entry_names(path) == names:
            os.utime(path, ns=(mtime, mtime))
            dirs_restored += 1

    print(
        f"Restored {restored} file mtimes; {changed} changed, {new} new and {gone} gone since "
        f"the saved build. Restored {dirs_restored} of {len(saved['dirs'])} directory mtimes."
    )


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("save", "restore"):
        sys.exit("usage: source-mtimes.py save|restore MANIFEST")
    (save if sys.argv[1] == "save" else restore)(sys.argv[2])


if __name__ == "__main__":
    main()
