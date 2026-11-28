#!/bin/sh
# The watch app's CFBundleVersion, shared by the installers so the phone and its embedded watch
# app always agree.
#
# A companion install pushes a new watch app only when its version differs, and a replacement
# clears the watch's HealthKit authorisation. The number therefore has to change when watch code
# changes and stay put for phone-only work. It counts the commits that touched the watch sources,
# which gives both properties for free: committing watch code raises it, and nothing else does.
#
# It depends on HEAD alone, never on the working tree, so every build of one commit agrees --
# including install-iphone.sh's REF builds, which run in a clean worktree -- and the value can only
# move forwards. CFBundleVersion must never decrease, or the update is refused.
#
# Uncommitted watch edits do not change this number; push those with install-watch.sh, which
# installs directly and needs no version delta. The build stamp (STRENGTH_WATCH_STAMP) still marks
# a dirty tree, so provenance stays visible on the wrist.
#
# Usage: scripts/watch-build-number.sh [repo-root]
set -eu

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
watch_paths="StrengthWatch StrengthCore Support/WatchInfo.plist Support/StrengthWatch.entitlements StrengthApp.xcodeproj"

# shellcheck disable=SC2086 # the path list is intentionally word-split for git pathspecs
commits=$(git -C "$root" rev-list --count HEAD -- $watch_paths 2>/dev/null || echo 0)
printf '1.%s\n' "$commits"
