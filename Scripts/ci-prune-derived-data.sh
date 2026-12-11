#!/usr/bin/env bash
#
# Prunes non-incremental and redundant directories from an Xcode DerivedData
# folder before saving a CI cache.
#
# Why:
# - SourcePackages (~2.6 GB) is shared across workflows in its own immutable
#   cache via `-clonedSourcePackagesDirPath`, so storing another copy inside
#   each per-commit DerivedData cache triples cache storage and triggers 10 GB
#   GitHub Actions cache eviction.
# - Logs, Index.noindex, TestResults, and Build/ProfileData are never reused by
#   incremental CI builds.
# - ModuleCache.noindex and Build/Intermediates.noindex/ExplicitPrecompiledModules
#   are intentionally KEPT because XCBuildData/build.db tracks their .scan/.dia
#   outputs; instead, Scripts/ci-env.sh keys DerivedData by Xcode build + SDK
#   module.modulemap mtime (`env_id`) so caches are never restored across
#   mismatched macOS runner images.
#
# Usage:
#   Scripts/ci-prune-derived-data.sh [--strip-tsan] [--strip-xctestrun] <derived-data-dir>

set -euo pipefail

strip_tsan=0
strip_xctestrun=0
keep_spm=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --strip-tsan) strip_tsan=1; shift ;;
        --strip-xctestrun) strip_xctestrun=1; shift ;;
        --keep-spm) keep_spm=1; shift ;;
        -*) echo "error: unknown flag $1" >&2; exit 2 ;;
        *) break ;;
    esac
done

if [[ $# -ne 1 ]]; then
    echo "usage: $0 [--strip-tsan] [--strip-xctestrun] <derived-data-dir>" >&2
    exit 2
fi

DD="$1"
if [[ ! -d "$DD" ]]; then
    exit 0
fi

before=$(du -sh "$DD" 2>/dev/null | awk '{print $1}')

rm -rf \
    "$DD/Logs" \
    "$DD/Index.noindex" \
    "$DD/TestResults" \
    "$DD/Build/ProfileData"

if [[ "$keep_spm" -eq 0 ]]; then
    rm -rf "$DD/SourcePackages"
fi

if [[ "$strip_tsan" -eq 1 ]]; then
    rm -rf \
        "$DD/Build/Products/Variant-TSan" \
        "$DD/Build/Intermediates.noindex/Variant-TSan"
fi

if [[ "$strip_xctestrun" -eq 1 ]]; then
    rm -rf "$DD/Build/Products"/*.xctestrun
fi

after=$(du -sh "$DD" 2>/dev/null | awk '{print $1}')
echo "Pruned DerivedData ($DD): ${before:-0} -> ${after:-0}"
