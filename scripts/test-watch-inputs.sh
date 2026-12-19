#!/usr/bin/env bash
# Regression tests for the watch build identity and installed-state checks.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

root="$tmp/repo"
mkdir -p "$root/StrengthWatch" "$root/StrengthCore/Sources" "$root/StrengthCore/Sources/StrengthCore/Execution" "$root/StrengthCore/Sources/StrengthCore/Intelligence" "$root/Support" "$root/StrengthApp.xcodeproj"
printf 'print("watch")\n' > "$root/StrengthWatch/App.swift"
printf 'let core = 1\n' > "$root/StrengthCore/Sources/Core.swift"
printf 'let iosOnly = 1\n' > "$root/StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift"
printf 'let summary = 1\n' > "$root/StrengthCore/Sources/StrengthCore/Intelligence/TodaySummary.swift"
printf '// package\n' > "$root/StrengthCore/Package.swift"
printf '<plist/>\n' > "$root/Support/WatchInfo.plist"
printf 'entitlements\n' > "$root/Support/StrengthWatch.entitlements"
# The fixture keeps Xcode's JSON dialect (trailing commas) and carries release metadata.
write_project() {  # write_project <marketing> <build> <watch stamp> <deployment target>
  cat > "$root/StrengthApp.xcodeproj/project.xcproj" <<JSON
{
  "targets": [
    {
      "name": "StrengthWatch",
      "id": "AAAA",
      "build-settings": {
        "MARKETING_VERSION": "$1",
        "CURRENT_PROJECT_VERSION": "$2",
        "STRENGTH_WATCH_STAMP": "$3",
        "WATCHOS_DEPLOYMENT_TARGET": "$4",
      },
    },
  ],
  "build-settings": {
    "WATCHOS_DEPLOYMENT_TARGET": "27.2",
  },
}
JSON
}

write_project 2.2 1 dev 27.3

a=$("$here/watch-build-identity.sh" "$root" Release)
b=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" == "$b" ]] || fail "watch identity is not deterministic"

# Release metadata must not look like watch content, or every version bump would replace the app.
write_project 2.3 9 dev2 27.3
meta=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" == "$meta" ]] || fail "release version metadata changed the watch identity"

# A real watch-specific project setting still moves the identity.
write_project 2.2 1 dev 27.2
project=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" != "$project" ]] || fail "a watch project setting did not change the identity"
write_project 2.2 1 dev 27.3

printf 'let iphone = 1\n' > "$root/iPhoneOnly.swift"
c=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" == "$c" ]] || fail "an iPhone-only file changed the watch identity"

printf 'let iosOnly = 2\n' > "$root/StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift"
printf 'let summary = 2\n' > "$root/StrengthCore/Sources/StrengthCore/Intelligence/TodaySummary.swift"
ios=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" == "$ios" ]] || fail "an iOS-only StrengthCore file changed the watch identity"

printf 'print("watch changed")\n' > "$root/StrengthWatch/App.swift"
d=$("$here/watch-build-identity.sh" "$root" Release)
[[ "$a" != "$d" ]] || fail "a watch source change did not change the identity"

e=$("$here/watch-build-identity.sh" "$root" Debug)
[[ "$a" != "$e" ]] || fail "the configuration did not change the identity"

cat > "$tmp/apps.json" <<'JSON'
{"result":{"apps":[{"bundleIdentifier":"com.example.watch","shortVersionString":"1.0","bundleVersion":"1.7"}]}}
JSON
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.watch 1.0 1.7)" == "match" ]] || fail "matching installed state not detected"
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.watch 1.0 1.8)" == "mismatch" ]] || fail "build mismatch not detected"
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.watch "" 1.7)" == "match" ]] || fail "build match with no expected marketing version not detected"
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.watch "" 1.8)" == "mismatch" ]] || fail "build mismatch with no expected marketing version not detected"
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.watch 2.2 1.7)" == "mismatch" ]] || fail "marketing version mismatch not detected when supplied"
[[ "$("$here/watch-installed-state.sh" "$tmp/apps.json" com.example.other 1.0 1.7)" == "missing" ]] || fail "missing app not detected"
cat > "$tmp/apps-unknown.json" <<'JSON'
{"result":{"apps":[{"bundleIdentifier":"com.example.watch","shortVersionString":"1.0"}]}}
JSON
[[ "$("$here/watch-installed-state.sh" "$tmp/apps-unknown.json" com.example.watch 1.0 1.7)" == "unknown" ]] || fail "missing build identity was not unknown"

gitroot="$tmp/git"
mkdir -p "$gitroot/StrengthWatch" "$gitroot/StrengthCore/Sources" "$gitroot/StrengthCore/Sources/StrengthCore/Execution" "$gitroot/StrengthCore/Sources/StrengthCore/Intelligence" "$gitroot/Support"
git -C "$gitroot" init -q
git -C "$gitroot" config user.email test@example.com
git -C "$gitroot" config user.name Test
printf 'print("watch")\n' > "$gitroot/StrengthWatch/App.swift"
printf 'let core = 1\n' > "$gitroot/StrengthCore/Sources/Core.swift"
printf 'let iosOnly = 1\n' > "$gitroot/StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift"
printf 'let summary = 1\n' > "$gitroot/StrengthCore/Sources/StrengthCore/Intelligence/TodaySummary.swift"
printf '// package\n' > "$gitroot/StrengthCore/Package.swift"
printf '<plist/>\n' > "$gitroot/Support/WatchInfo.plist"
printf 'entitlements\n' > "$gitroot/Support/StrengthWatch.entitlements"
printf 'let iphone = 1\n' > "$gitroot/iPhoneOnly.swift"
git -C "$gitroot" add .
git -C "$gitroot" commit -qm initial
first=$("$here/watch-build-number.sh" "$gitroot")
printf 'let iphone = 2\n' > "$gitroot/iPhoneOnly.swift"
git -C "$gitroot" add .
git -C "$gitroot" commit -qm iphone-only
second=$("$here/watch-build-number.sh" "$gitroot")
[[ "$first" == "$second" ]] || fail "an iPhone-only commit changed the watch version"
printf 'let iosOnly = 2\n' > "$gitroot/StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift"
printf 'let summary = 2\n' > "$gitroot/StrengthCore/Sources/StrengthCore/Intelligence/TodaySummary.swift"
git -C "$gitroot" add .
git -C "$gitroot" commit -qm ios-only
ios=$("$here/watch-build-number.sh" "$gitroot")
[[ "$first" == "$ios" ]] || fail "an iOS-only StrengthCore commit changed the watch version"
printf 'let summary = 3\n' > "$gitroot/StrengthCore/Sources/StrengthCore/Intelligence/TodaySummary.swift"
printf 'print("watch mixed")\n' > "$gitroot/StrengthWatch/App.swift"
git -C "$gitroot" add .
git -C "$gitroot" commit -qm mixed
mixed=$("$here/watch-build-number.sh" "$gitroot")
[[ "$first" != "$mixed" ]] || fail "a mixed phone/watch commit did not change the watch version"
printf 'print("watch changed")\n' > "$gitroot/StrengthWatch/App.swift"
git -C "$gitroot" add .
git -C "$gitroot" commit -qm watch
third=$("$here/watch-build-number.sh" "$gitroot")
[[ "$mixed" != "$third" ]] || fail "a watch commit did not change the watch version"

echo "watch input tests: ok"
