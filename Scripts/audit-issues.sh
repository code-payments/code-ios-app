#!/usr/bin/env bash
#
# Lists every finding of the AX5 accessibility audit (FlipcashUITests/Audit) in a result
# bundle, one per line, sorted:
#
#   screen <TAB> audit type <TAB> element <TAB> description <TAB> status
#
# status is KNOWN (listed in FlipcashUITests/Audit/LargeTextAuditBaseline.tsv), NEW (not
# listed: the audit failed on it), or GONE (a baseline line no finding matched). The first
# three fields are a baseline line without its owner.
#
# The test plan retries a failed test; each screen's findings come from its last attempt.
#
# Usage: ./Scripts/audit-issues.sh <path/to/result.xcresult>

set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
    echo "usage: $0 <path/to/result.xcresult>" >&2
    exit 2
fi

out="$(mktemp -d "${TMPDIR:-/tmp}/audit-issues.XXXXXX")"
trap 'rm -rf "$out"' EXIT
xcrun xcresulttool export attachments --path "$1" --output-path "$out" >/dev/null

python3 -I - "$out" <<'PY'
import json, os, re, sys

out = sys.argv[1]
prefix = "AX5 findings "
latest = {}
for test in json.load(open(os.path.join(out, "manifest.json"))):
    for attachment in test["attachments"]:
        name = attachment["suggestedHumanReadableName"]
        if not name.startswith(prefix):
            continue
        # XCTest may add "_<n>_<UUID>" and an extension to the name it was given.
        screen = re.sub(r"(_\d+_[0-9A-Fa-f-]{36})?(\.txt)?$", "", name[len(prefix):])
        key = (test["testIdentifier"], screen)
        attempt = attachment.get("repetitionNumber", 1)
        if key not in latest or attempt >= latest[key][0]:
            latest[key] = (attempt, attachment["exportedFileName"])

if not latest:
    sys.exit("error: no audit findings in this bundle. The audit runs with "
             "TEST_RUNNER_FLIPCASH_AUDIT=1, and only on a build with LargeTextAuditBaseline.")

lines = []
for _, file in latest.values():
    with open(os.path.join(out, file), encoding="utf-8") as f:
        lines += [line for line in f.read().splitlines() if line]
for line in sorted(lines):
    print(line)
counts = {status: sum(line.endswith("\t" + status) for line in lines) for status in ("NEW", "GONE", "KNOWN")}
print(f"{len(latest)} screens audited: {counts['NEW']} new, {counts['GONE']} gone, {counts['KNOWN']} known", file=sys.stderr)
PY
