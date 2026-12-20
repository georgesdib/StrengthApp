#!/usr/bin/env bash
# Decide whether the expected watch bundle is actually installed.
#
# Usage: scripts/watch-installed-state.sh <apps-json> <bundle-id> <version-or-empty> <build>
# An empty expected version compares the build only; install-watch.sh uses that for the skip
# decision so a release version bump alone never replaces the watch app.
# Prints exactly one of: match, mismatch, missing, unknown.
# `unknown` is the conservative answer: the caller must install rather than skip.
set -euo pipefail

python3 - "$@" <<'PY'
import json
import sys

path, target, expected_version, expected_build = sys.argv[1:5]

try:
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
except (OSError, ValueError):
    print("unknown")
    raise SystemExit

applications = []

def walk(value):
    if isinstance(value, dict):
        for key in ("bundleIdentifier", "bundleID", "bundleId"):
            if value.get(key) == target:
                applications.append(value)
                return
        for item in value.values():
            walk(item)
    elif isinstance(value, list):
        for item in value:
            walk(item)

walk(document)
if not applications:
    print("missing")
    raise SystemExit

application = applications[0]
version = (
    application.get("shortVersionString")
    or application.get("CFBundleShortVersionString")
    or application.get("version")
)
build = (
    application.get("bundleVersion")
    or application.get("CFBundleVersion")
    or application.get("buildVersion")
)

if build is None:
    print("unknown")
elif str(build) != str(expected_build):
    print("mismatch")
elif expected_version and version is None:
    print("unknown")
elif expected_version and str(version) != str(expected_version):
    print("mismatch")
else:
    print("match")
PY
