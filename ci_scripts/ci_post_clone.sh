#!/usr/bin/env bash
#
# Xcode Cloud post-clone script.
# Runs automatically after Xcode Cloud checks out the repository and before
# package resolution and xcodebuild archive.

set -euo pipefail

echo "Xcode Cloud post-clone: $(xcodebuild -version | tr '\n' ' ')"
echo "Hardware: $(sysctl -n hw.ncpu 2>/dev/null || echo '?') CPUs"

# Skip interactive macro / package plugin fingerprint validation dialogs so
# SwiftPM macros resolve cleanly without stalling CI builds.
defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES
defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES
