#!/usr/bin/env bash
#
# Selects the newest installed Xcode and emits cache-key environment identifiers
# for GitHub Actions macOS runners.
#
# Why `sdk_mtime` is part of the DerivedData cache key:
# GitHub's `macos-15` pool rotates across multiple runner image releases whose
# Xcode SDK header mtimes differ (e.g. by 7 days). Restoring DerivedData built
# against one runner image onto another either invalidates every target (full
# rebuild) or crashes Clang's dependency scanner with:
#   "file '.../shims/module.modulemap' has been modified since the module file
#    '.../SwiftShims-*.pcm' was built: mtime changed".
#
# Keying DerivedData on `env_id` (`<xcode-build>-<sdk-mtime>`) keeps incremental
# caches isolated per runner image while `SourcePackages` stays in its own
# image-independent cache (`spm-<os>-<pkg-hash>`).
#
# Usage:
#   Scripts/ci-env.sh [expected-xcode-version]
#
# CI_XCODE_PIN (optional, e.g. 26.3) selects /Applications/Xcode_<CI_XCODE_PIN>.app
# instead of the newest installed Xcode, and fails if it is missing. The workflows
# set it from the IOS_XCODE_VERSION repository variable, so a runner image that
# also ships a newer Xcode (a Blacksmith macOS image can) doesn't silently change
# the toolchain. Unset or empty keeps the newest-Xcode behavior.

set -euo pipefail

expected_version="${1:-}"
pin="${CI_XCODE_PIN:-}"

if [ -n "$pin" ]; then
    XCODE="/Applications/Xcode_${pin}.app"
    if [ ! -d "$XCODE" ]; then
        echo "::error::CI_XCODE_PIN=${pin} but ${XCODE} is not installed. Installed: $(ls -d /Applications/Xcode_*.app 2>/dev/null | tr '\n' ' ')"
        exit 1
    fi
else
    XCODE=$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -1 || true)
fi
if [ -n "$XCODE" ]; then
    sudo xcode-select -s "$XCODE"
fi

xcodebuild -version
VERSION=$(xcodebuild -version | sed -n 's/^Xcode //p')
BUILD=$(xcodebuild -version | sed -n 's/^Build version //p')

if [ -n "$expected_version" ] && [ "$VERSION" != "$expected_version" ]; then
    echo "::warning::Xcode is $VERSION, CI_XCODE_VERSION says $expected_version. Update it so Scripts/test.sh --ci-destination warns on the right version."
fi

SDK_PATH=$(xcrun --sdk iphonesimulator --show-sdk-path)
SHIMS_MAP="$SDK_PATH/usr/lib/swift/shims/module.modulemap"
if [ -f "$SHIMS_MAP" ]; then
    SDK_MTIME=$(stat -f %m "$SHIMS_MAP")
else
    SDK_MTIME=$(stat -f %m "$SDK_PATH")
fi

ENV_ID="${BUILD}-${SDK_MTIME}"
echo "CI Xcode env: version=${VERSION} build=${BUILD} sdk_mtime=${SDK_MTIME} env_id=${ENV_ID}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        echo "xcode_version=${VERSION}"
        echo "xcode_build=${BUILD}"
        echo "sdk_mtime=${SDK_MTIME}"
        echo "env_id=${ENV_ID}"
    } >> "$GITHUB_OUTPUT"
fi
