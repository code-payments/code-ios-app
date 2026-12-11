#!/usr/bin/env bash
#
# Packs only the compiled test products + .xctestrun needed by `xcodebuild
# test-without-building` into a compact zstd tarball (~220-240 MB instead of
# the full 2.5 GB DerivedData tree) so parallel CI test shards can download
# and unpack them in ~10-15 seconds while the simulator boots.
#
# On `unpack`, sanitizes the .xctestrun plist for cross-runner CI execution:
# - Strips build-host-specific cryptex `libMainThreadChecker.dylib` paths
#   (whose random cryptex mount suffix fails on other runners) and
#   `libRPAC.dylib` (Runtime Performance Antipattern Checker), while preserving
#   `libXCTestBundleInject.dylib` and TSan/ASan runtime dylibs.
# - Drops `TestRepetitionPolicy` (`retryOnFailure`, 3x full-suite retries in
#   Swift Testing) unless `--keep-retries` is passed, preventing a single test
#   failure from tripling shard wall-clock time.
#
# Usage:
#   Scripts/ci-pack-products.sh pack <products-dir> <output-tar-zst> [--include-ui-tests] [--shards-dir <dir>]
#   Scripts/ci-pack-products.sh unpack <input-tar-zst> <products-dir> [--keep-retries] [--keep-checkers]
#   Scripts/ci-pack-products.sh sanitize <products-dir> [--keep-retries] [--keep-checkers]

set -euo pipefail

sanitize_xctestrun() {
    local products_dir="$1"
    local keep_retries="$2"
    local keep_checkers="$3"
    python3 - "$products_dir" "$keep_retries" "$keep_checkers" <<'PY'
import glob, os, plistlib, sys

products_dir = sys.argv[1]
keep_retries = sys.argv[2] == "1"
keep_checkers = sys.argv[3] == "1"

def filter_dyld(val):
    parts = [p for p in val.split(":") if p]
    kept = [
        p for p in parts
        if "libMainThreadChecker.dylib" not in p and "libRPAC.dylib" not in p
    ]
    return ":".join(kept)

for path in sorted(glob.glob(os.path.join(products_dir, "*.xctestrun"))):
    with open(path, "rb") as f:
        data = plistlib.load(f)

    for cfg in data.get("TestConfigurations", []):
        targets = cfg.get("TestTargets", [])
        filtered_targets = []
        for t in targets:
            host = t.get("TestHostPath", "")
            if t.get("BlueprintName") == "FlipcashUITests" and "__TESTROOT__/" in host:
                rel = host.split("__TESTROOT__/", 1)[1]
                if not os.path.exists(os.path.join(products_dir, rel)):
                    continue

            if not keep_retries:
                t.pop("TestRepetitionPolicy", None)

            if not keep_checkers:
                if "UITargetAppPerformanceAntipatternCheckerEnabled" in t:
                    t["UITargetAppPerformanceAntipatternCheckerEnabled"] = False
                for env_key in ("TestingEnvironmentVariables", "EnvironmentVariables"):
                    env = t.get(env_key)
                    if not isinstance(env, dict):
                        continue
                    if "DYLD_INSERT_LIBRARIES" in env:
                        new_val = filter_dyld(env["DYLD_INSERT_LIBRARIES"])
                        if new_val:
                            env["DYLD_INSERT_LIBRARIES"] = new_val
                        else:
                            del env["DYLD_INSERT_LIBRARIES"]
                    for k in (
                        "PERFC_ENABLE_EXTENDED_DIAGNOSTIC_FORMAT",
                        "PERFC_ENABLE_PROFILE_MODE",
                        "PERFC_RESET_INSERT_LIBRARIES",
                    ):
                        env.pop(k, None)

            deps = t.get("DependentProductPaths")
            if isinstance(deps, list):
                t["DependentProductPaths"] = [
                    d for d in deps
                    if not d.startswith("__TESTROOT__/")
                    or os.path.exists(os.path.join(products_dir, d.split("__TESTROOT__/", 1)[1]))
                ]

            filtered_targets.append(t)
        cfg["TestTargets"] = filtered_targets

    with open(path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_XML)
    print(f"Sanitized {os.path.basename(path)} (keep_retries={keep_retries}, keep_checkers={keep_checkers})")
PY
}

cmd="${1:-}"
shift || true

case "$cmd" in
    pack)
        products_dir="${1:?missing products-dir}"
        out_archive="${2:?missing output-tar-zst}"
        shift 2
        include_ui=0
        shards_dir=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --include-ui-tests) include_ui=1; shift ;;
                --shards-dir) shards_dir="${2:?missing shards-dir}"; shift 2 ;;
                *) echo "error: unknown flag $1" >&2; exit 2 ;;
            esac
        done

        mkdir -p "$(dirname "$out_archive")"
        items=()
        staged_shards=0
        cleanup_shards() {
            if [[ "$staged_shards" -eq 1 ]]; then
                rm -rf "$products_dir/.ci-shards"
            fi
        }
        trap cleanup_shards EXIT

        if [[ -n "$shards_dir" ]]; then
            if [[ ! -d "$shards_dir" ]]; then
                echo "error: shards directory not found: $shards_dir" >&2
                exit 1
            fi
            rm -rf "$products_dir/.ci-shards"
            cp -R "$shards_dir" "$products_dir/.ci-shards"
            staged_shards=1
            items+=(".ci-shards")
        fi

        shopt -s nullglob
        xctestrun_count=0
        for f in "$products_dir"/*.xctestrun; do
            items+=("$(basename "$f")")
            xctestrun_count=$((xctestrun_count + 1))
        done
        if [[ "$xctestrun_count" -eq 0 ]]; then
            echo "error: no .xctestrun files found in $products_dir" >&2
            exit 1
        fi

        # Match either Debug-iphonesimulator or Variant-TSan/Debug-iphonesimulator.
        for subdir in "Debug-iphonesimulator" "Variant-TSan/Debug-iphonesimulator"; do
            base="$products_dir/$subdir"
            [[ -d "$base" ]] || continue
            candidates=(
                "Flipcash.app"
                "FlipcashCoreTests.xctest"
                "PackageFrameworks"
                "SharedCore.framework"
                "opencv2.framework"
            )
            if [[ "$include_ui" -eq 1 ]]; then
                candidates+=("FlipcashUITests-Runner.app")
            fi
            for name in "${candidates[@]}"; do
                if [[ -e "$base/$name" ]]; then
                    items+=("$subdir/$name")
                fi
            done
            # Include appex targets, runtime dylibs, bundles, and frameworks at top of subdir.
            for extra in "$base"/*.appex "$base"/*.bundle "$base"/*.dylib "$base"/*.framework; do
                rel="$subdir/$(basename "$extra")"
                already=0
                for existing in "${items[@]}"; do
                    if [[ "$existing" == "$rel" ]]; then
                        already=1
                        break
                    fi
                done
                if [[ "$already" -eq 0 ]]; then
                    items+=("$rel")
                fi
            done
        done

        echo "Packing ${#items[@]} product entries from $products_dir -> $out_archive"
        if command -v zstd >/dev/null 2>&1; then
            tar -C "$products_dir" -cf - "${items[@]}" | zstd -T0 -3 -f -o "$out_archive"
        else
            tar -C "$products_dir" -czf "$out_archive" "${items[@]}"
        fi
        ls -lh "$out_archive"
        ;;

    unpack)
        in_archive="${1:?missing input-tar-zst}"
        products_dir="${2:?missing products-dir}"
        shift 2
        keep_retries=0
        keep_checkers=0
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --keep-retries) keep_retries=1; shift ;;
                --keep-checkers) keep_checkers=1; shift ;;
                *) echo "error: unknown flag $1" >&2; exit 2 ;;
            esac
        done

        mkdir -p "$products_dir"
        if command -v zstd >/dev/null 2>&1 && file "$in_archive" 2>/dev/null | grep -qi zstandard; then
            zstd -dc "$in_archive" | tar -C "$products_dir" -xf -
        else
            tar -C "$products_dir" -xf "$in_archive"
        fi

        sanitize_xctestrun "$products_dir" "$keep_retries" "$keep_checkers"
        ;;

    sanitize)
        products_dir="${1:?missing products-dir}"
        shift
        keep_retries=0
        keep_checkers=0
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --keep-retries) keep_retries=1; shift ;;
                --keep-checkers) keep_checkers=1; shift ;;
                *) echo "error: unknown flag $1" >&2; exit 2 ;;
            esac
        done
        sanitize_xctestrun "$products_dir" "$keep_retries" "$keep_checkers"
        ;;

    *)
        echo "usage: $0 pack <products-dir> <output-tar-zst> [--include-ui-tests] | unpack <input-tar-zst> <products-dir> [--keep-retries] [--keep-checkers] | sanitize <products-dir> [--keep-retries] [--keep-checkers]" >&2
        exit 2
        ;;
esac
