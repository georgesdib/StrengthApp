#!/bin/sh
# The watch app's CFBundleVersion, shared by the installers so the phone and its embedded watch
# app always agree.
#
# A companion install pushes a new watch app only when its version differs, and a replacement
# clears the watch's HealthKit authorisation. So the number has to change when watch code
# changes and stay put for phone-only work: it counts the commits that touched the watch
# sources, and a third component marks an uncommitted watch edit.
#
# Usage: scripts/watch-build-number.sh [repo-root]
set -eu

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
watch_paths="StrengthWatch StrengthCore Support/WatchInfo.plist Support/StrengthWatch.entitlements StrengthApp.xcodeproj"

# shellcheck disable=SC2086 # the path list is intentionally word-split for git pathspecs
commits=$(git -C "$root" rev-list --count HEAD -- $watch_paths 2>/dev/null || echo 0)
dirty=0
# shellcheck disable=SC2086
if [ -n "$(git -C "$root" status --porcelain -- $watch_paths 2>/dev/null)" ]; then
  dirty=1
fi
printf '1.%s.%s\n' "$commits" "$dirty"
