#!/bin/sh
# The watch app's CFBundleVersion, shared by the installers so the phone and its embedded watch
# app always agree.
#
# A companion install pushes a new watch app only when its version differs, and a replacement
# clears the watch's HealthKit authorisation. The number therefore has to change when watch code
# changes and stay put for phone-only work. It counts commits that touched watch-relevant source
# and support files, which gives the monotonic property: committing watch code raises it, and
# phone-only work does not. The authoritative content identity is scripts/watch-build-identity.sh;
# this number is only the monotonic CFBundleVersion compatibility field.
#
# It depends on HEAD alone, never on the working tree, so every build of one commit agrees --
# including install-iphone.sh's REF builds, which run in a clean worktree -- and the value can only
# move forwards. CFBundleVersion must never decrease, or the update is refused.
#
# Watch-specific project settings are covered by the identity hash, not by this counter: the
# project file now contains every target, so counting it would let an iPhone-only project edit
# bump the watch version.
#
# Usage: scripts/watch-build-number.sh [repo-root]
set -eu

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
watch_paths="StrengthWatch StrengthCore/Sources StrengthCore/Package.swift Support/WatchInfo.plist Support/StrengthWatch.entitlements"

# shellcheck disable=SC2086 # the path list is intentionally word-split for git pathspecs
commits=$(git -C "$root" rev-list --count HEAD -- $watch_paths 2>/dev/null || echo 0)
printf '1.%s\n' "$commits"
