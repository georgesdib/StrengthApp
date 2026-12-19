#!/bin/sh
# The watch app's CFBundleVersion, shared by the installers so the phone and its embedded watch
# app always agree.
#
# The installers compare it against what CoreDevice reports to decide whether the wrist already
# has the current build, and a replacement clears the watch's HealthKit authorisation. (The
# companion install that once consumed the same rule cannot run on a personal team; see
# docs/operations/SIGNING.md.) The number therefore has to change when watch code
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
watch_paths="StrengthWatch StrengthCore/Sources/StrengthCore StrengthCore/Sources/StrengthIntents StrengthCore/Package.swift Support/WatchInfo.plist Support/StrengthWatch.entitlements"
# Phone-only files that are not watch inputs. A commit that touches only these must not raise
# CFBundleVersion: an install would replace the watch app and clear its HealthKit
# authorization for a change the watch cannot use. StrengthIntelligence is iPhone-only, so it is
# not a watch path at all. Keep in step with watch-build-identity.sh.
watch_excludes=":(exclude)StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift :(exclude)StrengthCore/Sources/StrengthCore/Execution/WorkoutActivityAttributes.swift"

excluded_paths="StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift StrengthCore/Sources/StrengthCore/Execution/WorkoutActivityAttributes.swift"

# shellcheck disable=SC2086 # the path list is intentionally word-split for git pathspecs
all_commits=$(git -C "$root" rev-list --count HEAD -- $watch_paths 2>/dev/null || echo 0)
# Count commits whose watch-path change is entirely inside the phone-only files. Subtracting
# those from the all-path count avoids pathspec exclusions dropping a mixed commit that also
# changed a real watch input.
phone_only_commits=$(
  git -C "$root" log --format='commit %H' --name-only -- $watch_paths 2>/dev/null |
    python3 -c '
import sys
excluded = set(sys.argv[1].split())
count = 0
has_files = False
only_excluded = True
for line in sys.stdin:
    line = line.rstrip("\n")
    if line.startswith("commit "):
        if has_files and only_excluded:
            count += 1
        has_files = False
        only_excluded = True
    elif line.strip():
        has_files = True
        if line.strip() not in excluded:
            only_excluded = False
if has_files and only_excluded:
    count += 1
print(count)
' "$excluded_paths"
)
commits=$((all_commits - phone_only_commits))
# Fixed offset keeps the history from lowering CFBundleVersion. The original exclusion used an
# offset of 5 to compensate for five phone-only commits from the pre-exclusion history (the
# counter was 1.176 when introduced; all_commits - phone_only_commits was 171). On 2026-12-19 the
# watch inputs narrowed to the watch-linked StrengthCore and StrengthIntents targets
# (StrengthIntelligence is iPhone-only) and the two stale exclusions were removed. The same
# history now counts 239 commits, so the fixed offset is 2 to keep the value at 1.241 for this
# commit. Future StrengthIntelligence-only or phone-only commits add nothing; any commit touching
# a real watch input still advances the number.
legacy_phone_only_commits=2
printf '1.%s\n' "$((commits + legacy_phone_only_commits))"
