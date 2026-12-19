#!/usr/bin/env bash
# Regression tests for scripts/version.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

root="$tmp/repo"
mkdir -p "$root/StrengthApp.xcodeproj"
git -C "$root" init -q
git -C "$root" checkout -qb development
git -C "$root" config user.email test@example.com
git -C "$root" config user.name Test

# The project is Xcode's JSON dialect with trailing commas; keep that shape in the fixture.
write_project() {
  cat > "$root/StrengthApp.xcodeproj/project.xcproj" <<JSON
{
  "default-configuration": "Debug",
  "targets": [
    {
      "name": "StrengthApp",
      "id": "AAAA",
      "product": "Products/StrengthApp.app",
      "build-settings": {
        "MARKETING_VERSION": "$1",
        "CURRENT_PROJECT_VERSION": "$4",
      },
    }, {
      "name": "StrengthWatch",
      "id": "CCCC",
      "product": "Products/StrengthWatch.app",
      "build-settings": {
        "MARKETING_VERSION": "$2",
        "CURRENT_PROJECT_VERSION": "$4",
      },
    }, {
      "name": "StrengthWidgets",
      "id": "DDDD",
      "product": "Products/StrengthWidgets.appex",
      "build-settings": {
        "MARKETING_VERSION": "$3",
        "CURRENT_PROJECT_VERSION": "$4",
      },
    },
  ],
  "build-settings": {},
}
JSON
}

write_project 2.2 2.2 2.2 1
git -C "$root" add .
git -C "$root" commit -qm initial

[[ "$("$here/version.sh" --print "$root")" == "2.2" ]] || fail "--print did not read 2.2"
"$here/version.sh" --check "$root" >/dev/null || fail "untagged 2.2 project did not pass --check"

# Non-release tags are ignored.
git -C "$root" tag watch-phase6-baseline
"$here/version.sh" --check "$root" >/dev/null || fail "a non-release tag failed --check"

# A matching release tag passes; a mismatched or malformed one fails.
git -C "$root" tag -a v2.2 -m "v2.2"
"$here/version.sh" --check "$root" >/dev/null || fail "matching v2.2 tag failed --check"
git -C "$root" tag -d v2.2 >/dev/null
git -C "$root" tag -a v2.3 -m "v2.3"
if "$here/version.sh" --check "$root" >/dev/null 2>&1; then fail "mismatched v2.3 tag passed"; fi
git -C "$root" tag -d v2.3 >/dev/null
git -C "$root" tag -a v2 -m "v2"
if "$here/version.sh" --check "$root" >/dev/null 2>&1; then fail "malformed v2 tag passed"; fi
git -C "$root" tag -d v2 >/dev/null

# Version mismatch across the three bundle targets fails.
write_project 2.2 2.1 2.2 1
git -C "$root" commit -qam "mismatched watch version"
if "$here/version.sh" --check "$root" >/dev/null 2>&1; then fail "target version mismatch passed"; fi
write_project 2.2 2.2 2.2 1
git -C "$root" commit -qam "restore version"

# The Xcode build-number default must stay 1.
write_project 2.2 2.2 2.2 2
git -C "$root" commit -qam "bumped project build number"
if "$here/version.sh" --check "$root" >/dev/null 2>&1; then fail "CURRENT_PROJECT_VERSION 2 passed"; fi
write_project 2.2 2.2 2.2 1
git -C "$root" commit -qam "restore build number"

# --bump refuses a dirty tree, non-forward or malformed values, and non-development branches.
touch "$root/untracked.tmp"
if "$here/version.sh" --bump 2.3 "$root" >/dev/null 2>&1; then fail "bump accepted a dirty tree"; fi
rm "$root/untracked.tmp"
if "$here/version.sh" --bump 2.2 "$root" >/dev/null 2>&1; then fail "bump accepted the current version"; fi
if "$here/version.sh" --bump 2.1 "$root" >/dev/null 2>&1; then fail "bump accepted a lower version"; fi
if "$here/version.sh" --bump 2.3.0 "$root" >/dev/null 2>&1; then fail "bump accepted a three-part version"; fi
"$here/version.sh" --bump 2.3 "$root" >/dev/null || fail "bump 2.2 -> 2.3 failed"
for value in "$root/StrengthApp.xcodeproj/project.xcproj"; do
  [[ "$(grep -c '"MARKETING_VERSION": "2.3"' "$value")" == "3" ]] || fail "bump did not update three targets"
  [[ "$(grep -c '"CURRENT_PROJECT_VERSION": "1"' "$value")" == "3" ]] || fail "bump changed the build default"
done
[[ "$("$here/version.sh" --print "$root")" == "2.3" ]] || fail "--print after bump did not read 2.3"
git -C "$root" commit -qam "release: 2.3"
git -C "$root" checkout -qb feature
if "$here/version.sh" --bump 2.4 "$root" >/dev/null 2>&1; then fail "bump accepted a non-development branch"; fi
git -C "$root" checkout -q development
git -C "$root" tag -a v2.3 -m "v2.3"
"$here/version.sh" --check "$root" >/dev/null || fail "bumped and tagged project did not pass --check"
if "$here/version.sh" --bump 2.4 "$root" >/dev/null 2>&1; then fail "bump accepted a tagged HEAD"; fi

echo "version tests: ok"
