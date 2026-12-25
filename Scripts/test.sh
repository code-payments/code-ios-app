#!/usr/bin/env bash
#
# Run targeted iOS Simulator tests via the Flipcash scheme.
#
# Usage:
#   ./Scripts/test.sh [--ci-destination] <Target>/<Suite>[/<TestName>] [<Target>/<Suite>[/<TestName>]...]
#
# Examples:
#   ./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests
#   ./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests FlipcashCoreTests/FiatTests
#   ./Scripts/test.sh FlipcashCoreTests/ExchangedFiatTests/myTestCase
#   ./Scripts/test.sh --ci-destination FlipcashUITests/LargeTextAuditSignedOutTests
#
# Parallel testing is forced OFF (-parallel-testing-enabled NO) so Xcode does
# not spawn ephemeral "Clone N of ..." simulators that pile up on disk. Targeted
# runs here are small, so the lost parallelism is negligible.
#
# Each checkout runs on its own simulator, "Flipcash Tests <checkout dir>",
# created from the iPhone 17 device type on first use. Every worktree builds the
# same bundle ID, so on a shared simulator one session's install terminates
# another session's running test host mid-test.
#
# Local runs pass -collect-test-diagnostics never, which saves 15-20 s after a
# failing test. Set TEST_DIAGNOSTICS=1 to leave it out when a test hangs or the
# test host dies with no crash report. --ci-destination never passes it.
#
# --ci-destination runs on the device and runtime the "Large text" workflow pins
# (CI_SIMULATOR_DEVICE and CI_SIMULATOR_RUNTIME in .github/workflows/large-text.yml),
# on this checkout's "Flipcash CI <device> <checkout dir>", and warns when this Xcode
# isn't the workflow's CI_XCODE_VERSION. When that simulator doesn't exist it prints
# the command that creates it. It builds into the same DerivedData as a default run,
# prints progress while it builds, and keeps the full log beside the result bundle.
#
# Naming a LargeTextAudit suite sets TEST_RUNNER_FLIPCASH_AUDIT=1, which the audit
# needs to run, and lists its findings with Scripts/audit-issues.sh afterwards.
#
# It fails when no test ran or every test skipped, and prints the result bundle's
# path and the count.
#
# This script intentionally does NOT support -testPlan AllTargets —
# the full suite is run from Xcode or CI, not from here.

set -e

ci_destination=0
if [ "${1:-}" = "--ci-destination" ]; then
    ci_destination=1
    shift
fi

if [ "$#" -eq 0 ]; then
    cat >&2 <<EOF
error: at least one test identifier is required.

Usage: $0 [--ci-destination] <Target>/<Suite>[/<TestName>] [<Target>/<Suite>[/<TestName>]...]

Examples:
  $0 FlipcashCoreTests/ExchangedFiatTests
  $0 FlipcashCoreTests/ExchangedFiatTests FlipcashCoreTests/FiatTests
  $0 FlipcashCoreTests/ExchangedFiatTests/myTestCase
  $0 --ci-destination FlipcashUITests/LargeTextAuditSignedOutTests
EOF
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."
source "$SCRIPT_DIR/lib/xcodebuild.sh"

args=()
audit=0
for target in "$@"; do
    args+=(-only-testing:"$target")
    case "$target" in
        *LargeTextAudit*) audit=1 ;;
    esac
done
if [ "$audit" -eq 1 ]; then
    export TEST_RUNNER_FLIPCASH_AUDIT=1
fi

checkout="$(basename "$(git rev-parse --show-toplevel)")"

if [ "$ci_destination" -eq 1 ]; then
    workflow=.github/workflows/large-text.yml
    ci_value() {
        sed -n -E "s/^[[:space:]]*$1:[[:space:]]*\"?([^\"]*[^\"[:space:]])\"?[[:space:]]*$/\1/p" "$workflow" | head -n 1
    }
    device="$(ci_value CI_SIMULATOR_DEVICE)"
    runtime="$(ci_value CI_SIMULATOR_RUNTIME)"
    ci_xcode="$(ci_value CI_XCODE_VERSION)"
    if [ -z "$device" ] || [ -z "$runtime" ] || [ -z "$ci_xcode" ]; then
        echo "error: $workflow doesn't set CI_SIMULATOR_DEVICE, CI_SIMULATOR_RUNTIME and CI_XCODE_VERSION" >&2
        exit 1
    fi

    local_xcode="$(xcodebuild -version | sed -n 's/^Xcode //p')"
    if [ "$local_xcode" != "$ci_xcode" ]; then
        echo "warning: CI builds with Xcode $ci_xcode, this run with Xcode $local_xcode. Audit findings and snapshots can differ." >&2
        for app in /Applications/Xcode*.app; do
            if [ "$(defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)" = "$ci_xcode" ]; then
                echo "warning: to match CI, rerun with DEVELOPER_DIR=$app/Contents/Developer" >&2
            fi
        done
    fi

    runtime_id="com.apple.CoreSimulator.SimRuntime.$(printf '%s' "$runtime" | tr ' .' '--')"
    if ! xcrun simctl list runtimes | awk -v id="$runtime_id" '$NF == id { found = 1 } END { exit !found }'; then
        cat >&2 <<EOF
error: the $runtime simulator runtime isn't installed. Install it from Xcode > Settings >
Components, or with: xcodebuild -downloadPlatform iOS -buildVersion ${runtime#iOS }
EOF
        exit 1
    fi

    sim_name="Flipcash CI $device $checkout"
    sim_state="$(xcrun simctl list devices available -j | python3 -I -c '
import json, sys
devices = json.load(sys.stdin)["devices"].get(sys.argv[1], [])
print(next((d["udid"] + " " + d["state"] for d in devices if d["name"] == sys.argv[2]), ""))
' "$runtime_id" "$sim_name")"
    if [ -z "$sim_state" ]; then
        cat >&2 <<EOF
error: no "$sim_name" simulator. Create it, then run this again:
  xcrun simctl create '$sim_name' '$device' $runtime_id
EOF
        exit 1
    fi
    sim_udid="${sim_state%% *}"
    echo "+ CI destination: $device, $runtime: '$sim_name' ($sim_udid)"
    if [ "${sim_state#* }" != "Booted" ]; then
        echo "+ it's shut down, so xcodebuild boots it without a window. To watch it, boot it in loupe first:"
        echo "+   POST https://localhost:18456/api/devices/boot?target=sim:$sim_udid"
    fi
else
    sim_name="Flipcash Tests $checkout"
    sim_udid="$(xcrun simctl list devices available \
        | grep -F "    $sim_name (" \
        | grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' \
        | head -n 1 || true)"
    if [ -z "$sim_udid" ]; then
        echo "+ xcrun simctl create '$sim_name' 'iPhone 17'"
        sim_udid="$(xcrun simctl create "$sim_name" "iPhone 17")"
    fi
fi

tmp="${TMPDIR:-/tmp}"
dir="$(mktemp -d "${tmp%/}/flipcash-tests.XXXXXX")"
bundle="$dir/Tests.xcresult"
xcodebuild_args=(
    test
    -scheme Flipcash
    -destination "id=$sim_udid"
    -parallel-testing-enabled NO
    -resultBundlePath "$bundle"
)

# After a failing test xcodebuild collects simulator diagnostics, which adds
# 15-20 s after the last test and about 50 MB to the result bundle. Local runs
# skip them. The failure messages and crash report stay in the bundle.
# --ci-destination keeps them. Set TEST_DIAGNOSTICS=1 to keep them locally too,
# for a test that hangs or a test host that dies with no crash report.
diagnostics_flag=""
if [ "$ci_destination" -eq 0 ] && [ -z "${TEST_DIAGNOSTICS:-}" ]; then
    xcodebuild_args+=(-collect-test-diagnostics never)
    diagnostics_flag=" -collect-test-diagnostics never"
fi
xcodebuild_args+=("${args[@]}")

echo "+ xcodebuild test -scheme Flipcash -destination 'id=$sim_udid' -parallel-testing-enabled NO${diagnostics_flag} ${args[*]}"
status=0
if [ "$ci_destination" -eq 1 ]; then
    echo "+ full log: $dir/xcodebuild.log"
    stream_xcodebuild "$dir/xcodebuild.log" "${xcodebuild_args[@]}" || status=$?
else
    run_xcodebuild "${xcodebuild_args[@]}" || status=$?
fi
echo "+ result bundle: $bundle"
if [ "$audit" -eq 1 ] && [ -d "$bundle" ]; then
    echo "+ ./Scripts/audit-issues.sh $bundle"
    "$SCRIPT_DIR/audit-issues.sh" "$bundle" || true
fi
[ "$status" -eq 0 ] || exit "$status"

# xcodebuild exits 0 when no identifier matches a test, so a typo or a list
# passed as one argument would otherwise read as a pass. An opt-in suite run
# without its variable skips every test, which also isn't a pass.
summary="$(xcrun xcresulttool get test-results summary --path "$bundle" --compact 2>/dev/null || true)"
read -r count skipped < <(printf '%s' "$summary" | python3 -I -c '
import json, sys
try:
    summary = json.load(sys.stdin)
    print(summary["totalTestCount"], summary.get("skippedTests", 0))
except (ValueError, KeyError):
    print("")
' || true)
if [ -z "$count" ]; then
    echo "error: couldn't read the test count from $bundle" >&2
    exit 1
fi
if [ "$count" -eq 0 ]; then
    cat >&2 <<EOF
error: no tests ran. Pass each identifier as its own argument, as
<Target>/<Suite> or <Target>/<Suite>/<test>() (Swift Testing tests end in "()").
EOF
    exit 1
fi
if [ "${skipped:-0}" -eq "$count" ]; then
    echo "error: all $count tests skipped. Each skip's reason is in $bundle." >&2
    exit 1
fi
echo "+ $count tests ran, ${skipped:-0} skipped"
