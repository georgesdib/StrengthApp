#!/usr/bin/env bash
# Deterministic identity for the watch bundle.
#
# Hashes only watch build inputs. An iPhone-only source or project change must leave this
# value unchanged; a watch source, resource, dependency, entitlement or non-version watch-specific
# project setting change must move it. No git commit identity and no clock are part of the hash.
#
# Usage: scripts/watch-build-identity.sh [repo-root] [configuration]
set -euo pipefail

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
configuration="${2:-Release}"

python3 - "$root" "$configuration" <<'PY'
import hashlib
import json
import os
import re
import sys

root, configuration = sys.argv[1], sys.argv[2]
digest = hashlib.sha256()
digest.update(f"configuration={configuration}\n".encode())

def add(label: str, value: str) -> None:
    digest.update(label.encode())
    digest.update(b"\0")
    digest.update(value.encode())
    digest.update(b"\n")

# Watch-specific project settings only. The new project file is one JSON document for every
# target, so hashing the file would let iPhone-only settings invalidate the watch.
#
# Xcode 27's project format is JSON with trailing commas, so it is normalised before parsing; a
# malformed project is an error rather than a silently ignored input.
#
# Release metadata is not watch content. A MARKETING_VERSION bump (or build/stamp override) must
# not replace the watch app and clear its HealthKit authorisation, so those keys are removed from
# the hashed target settings.
version_settings = {
    "MARKETING_VERSION",
    "CURRENT_PROJECT_VERSION",
    "STRENGTH_WATCH_STAMP",
    "STRENGTH_BUILD_STAMP",
}
project_path = os.path.join(root, "StrengthApp.xcodeproj", "project.xcproj")
try:
    with open(project_path, encoding="utf-8") as handle:
        raw_project = handle.read()
except OSError as error:
    raise SystemExit(f"error: cannot read {project_path}: {error}")
raw_project = re.sub(r",(\s*})", r"\1", raw_project)
raw_project = re.sub(r",(\s*])", r"\1", raw_project)
try:
    project = json.loads(raw_project)
except ValueError as error:
    raise SystemExit(f"error: {project_path} is not readable as Xcode JSON: {error}")
target = next(
    (item for item in project.get("targets") or []
     if item.get("name") == "StrengthWatch"),
    None,
)
if target is None:
    raise SystemExit(f"error: {project_path} has no StrengthWatch target")
target = dict(target)
target["build-settings"] = {
    key: value for key, value in (target.get("build-settings") or {}).items()
    if key not in version_settings
}
project_settings = project.get("build-settings") or {}
watch_settings = {
    key: value for key, value in project_settings.items()
    if key.startswith("WATCHOS_") or key == "SUPPORTED_PLATFORMS"
}
add("project", json.dumps(
    {"target": target, "project": watch_settings},
    sort_keys=True, separators=(",", ":"),
))

watch_roots = [
    os.path.join(root, "StrengthWatch"),
    os.path.join(root, "StrengthCore", "Sources", "StrengthCore"),
    os.path.join(root, "StrengthCore", "Sources", "StrengthIntents"),
]
watch_files = [
    os.path.join(root, "StrengthCore", "Package.swift"),
    os.path.join(root, "StrengthCore", "Package.resolved"),
    os.path.join(root, "Support", "WatchInfo.plist"),
    os.path.join(root, "Support", "StrengthWatch.entitlements"),
]
prune = {".build", ".swiftpm", "xcuserdata", "DerivedData", ".git"}

# Files compiled only for iOS inside the watch-linked StrengthCore target. Editing them must not
# change the watch bundle identity: the installers would otherwise replace the watch app for a
# phone-only fix, and a replacement clears the watch's HealthKit authorization. Keep this list
# narrow and explicit; anything watch code can reach belongs in the hash. StrengthIntelligence is
# iPhone-only (the watch links only StrengthCore and StrengthIntents), so its directory is not a
# watch root at all.
excluded = {
    "StrengthCore/Sources/StrengthCore/Execution/RestActivityIntents.swift",
    "StrengthCore/Sources/StrengthCore/Execution/WorkoutActivityAttributes.swift",
}
excluded = {os.path.normpath(path) for path in excluded}

paths = []
for directory in watch_roots:
    for current, dirs, files in os.walk(directory):
        dirs[:] = [name for name in dirs if name not in prune]
        for name in files:
            if name == ".DS_Store":
                continue
            path = os.path.join(current, name)
            if os.path.relpath(path, root) in excluded:
                continue
            paths.append(path)
for path in watch_files:
    if os.path.isfile(path):
        paths.append(path)

for path in sorted(set(paths)):
    relative = os.path.relpath(path, root)
    add("file", relative)
    with open(path, "rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    digest.update(b"\0")

print("w" + digest.hexdigest()[:12])
PY
