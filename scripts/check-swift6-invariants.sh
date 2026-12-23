#!/usr/bin/env bash
# Ratchet guard for the Swift 6 migration (A1d / #23).
#
# Fails when:
# - an Xcode target in project.xcproj does not set SWIFT_VERSION = 6.0;
# - a StrengthCore SwiftPM target does not resolve to Swift 6 language mode
#   (per-target swiftLanguageMode(.v6) or a Swift 6 package default);
# - a Swift source adds @preconcurrency, nonisolated(unsafe), or an @unchecked Sendable
#   conformance outside the reviewed allowlist below.
#
# Remove allowlist entries when an escape hatch is retired. Adding an entry requires review:
# do not hide a concurrency diagnostic just to satisfy this guard.
#
# Usage: scripts/check-swift6-invariants.sh [--root <repo-root>]
# The root defaults to the StrengthApp repository containing this script.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/.." && pwd)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root)
      if [[ $# -lt 2 ]]; then
        echo "error: --root requires a path" >&2
        exit 2
      fi
      root="$(cd "$2" && pwd)"
      shift 2
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

exec python3 - "$root" <<'PY'
import json
import os
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
excluded_dirs = {".git", ".build", "DerivedData", "build", ".swiftpm", "dist", "private", "Pods"}
expected_xcode_targets = {
    "StrengthApp", "StrengthAppTests", "StrengthAppUITests",
    "StrengthWatch", "StrengthWatchUITests", "StrengthWidgets", "StrengthWatchWidgets",
}
expected_package_targets = {"StrengthCore", "StrengthIntents", "StrengthIntelligence"}

# Reviewed escape hatches. Remove an entry when it is retired; adding one needs review.
allowed_unchecked = {
    ("StrengthApp/Core/ChatToolbox.swift", "ChatToolbox"),
    ("StrengthApp/Core/WatchPairing.swift", "WatchReplyHandler"),
    ("StrengthApp/Core/WorkoutLiveActivityController.swift", "LiveActivityHandle"),
    ("StrengthAppTests/DeepSeekChatTests.swift", "MockURLHandler"),
    ("StrengthAppTests/DeepSeekChatTests.swift", "StubDeepSeekAPI"),
    ("StrengthAppTests/DeepSeekChatTests.swift", "StubFacts"),
    ("StrengthAppTests/FaultInjectionSupport.swift", "TestClock"),
    ("StrengthAppTests/IntelligenceNarrativeTests.swift", "FailingProvider"),
    ("StrengthAppTests/IntelligenceNarrativeTests.swift", "StubGenerator"),
    ("StrengthAppTests/IntelligenceNarrativeTests.swift", "StubProvider"),
    ("StrengthAppTests/OnDeviceContextProbeTests.swift", "ProbeProvider"),
    ("StrengthAppTests/TestSupport.swift", "TestCounter"),
    ("StrengthAppTests/TodaySummaryTests.swift", "CountingGenerator"),
    ("StrengthAppTests/TrainingChatTests.swift", "StubChatFacts"),
    ("StrengthAppTests/WorkoutCritiqueTests.swift", "StubCritiqueGenerator"),
    ("StrengthCore/Sources/StrengthIntelligence/DeepSeekAPI.swift", "DeepSeekClient"),
    ("StrengthCore/Sources/StrengthIntelligence/IntelligenceTools.swift", "ToolFailureLog"),
}


def skip_block_comment(s, i):
    n = len(s)
    depth = 1
    j = i + 2
    while j < n and depth:
        if s.startswith("/*", j):
            depth += 1
            j += 2
        elif s.startswith("*/", j):
            depth -= 1
            j += 2
        else:
            j += 1
    return j


def skip_string_literal(s, i):
    n = len(s)
    hashes = 0
    j = i
    while j < n and s[j] == "#":
        hashes += 1
        j += 1
    if j >= n or s[j] != '"':
        return i
    multiline = s.startswith('"""', j)
    quote_len = 3 if multiline else 1
    j += quote_len
    closing = '"' * quote_len + "#" * hashes
    while j < n:
        c = s[j]
        if c == "\\":
            k = j + 1
            if hashes:
                if s.startswith("#" * hashes, k):
                    k2 = k + hashes
                    if k2 < n and s[k2] == "(":
                        j = skip_code_to_paren(s, k2 + 1)
                        continue
                    j = k2 + 1
                    continue
                j += 1
                continue
            if k < n and s[k] == "(":
                j = skip_code_to_paren(s, k + 1)
                continue
            j = k + 1
            continue
        if s.startswith(closing, j):
            return j + len(closing)
        if c == "\n" and not multiline:
            return j
        j += 1
    return n


def skip_code_to_paren(s, i):
    n = len(s)
    depth = 1
    while i < n:
        c = s[i]
        if c == "/" and i + 1 < n and s[i + 1] == "/":
            nl = s.find("\n", i + 2)
            i = n if nl == -1 else nl
        elif c == "/" and i + 1 < n and s[i + 1] == "*":
            i = skip_block_comment(s, i)
        elif c == '"':
            i = skip_string_literal(s, i)
        elif c == "#":
            j = i
            while j < n and s[j] == "#":
                j += 1
            if j < n and s[j] == '"':
                i = skip_string_literal(s, i)
            else:
                i += 1
        elif c == "(":
            depth += 1
            i += 1
        elif c == ")":
            depth -= 1
            i += 1
            if depth == 0:
                return i
        else:
            i += 1
    return n


def blank(text):
    return "".join("\n" if ch == "\n" else " " for ch in text)


def mask_swift(s):
    n = len(s)
    out = []
    i = 0
    while i < n:
        c = s[i]
        if c == "/" and i + 1 < n and s[i + 1] == "/":
            nl = s.find("\n", i + 2)
            j = n if nl == -1 else nl
            out.append(blank(s[i:j]))
            i = j
        elif c == "/" and i + 1 < n and s[i + 1] == "*":
            j = skip_block_comment(s, i)
            out.append(blank(s[i:j]))
            i = j
        elif c == '"':
            j = skip_string_literal(s, i)
            out.append(blank(s[i:j]))
            i = j
        elif c == "#":
            j = i
            while j < n and s[j] == "#":
                j += 1
            if j < n and s[j] == '"':
                k = skip_string_literal(s, i)
                out.append(blank(s[i:k]))
                i = k
            else:
                out.append(c)
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def line_number(text, offset):
    return text.count("\n", 0, offset) + 1


def swift_files():
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [name for name in dirnames if name not in excluded_dirs]
        for filename in filenames:
            if filename.endswith(".swift"):
                yield Path(dirpath) / filename


def parse_project(path):
    raw = path.read_text(encoding="utf-8")
    normalised = re.sub(r",(\s*})", r"\1", raw)
    normalised = re.sub(r",(\s*])", r"\1", normalised)
    return json.loads(normalised)


def main():
    errors = []
    xcode_target_count = 0
    package_target_count = 0
    unchecked_seen = 0

    project_path = root / "StrengthApp.xcodeproj" / "project.xcproj"
    if not project_path.is_file():
        errors.append(f"missing Xcode project: {project_path}")
    else:
        try:
            project = parse_project(project_path)
        except (OSError, ValueError) as error:
            errors.append(f"cannot read {project_path}: {error}")
        else:
            targets = project.get("targets") or []
            names = {target.get("name") for target in targets}
            missing = sorted(expected_xcode_targets - names)
            if missing:
                errors.append("Xcode project is missing target(s): " + ", ".join(missing))
            for target in targets:
                name = target.get("name", "<unnamed>")
                settings = target.get("build-settings") or {}
                version = settings.get("SWIFT_VERSION")
                xcode_target_count += 1
                if version != "6.0":
                    errors.append(
                        f"Xcode target {name} has SWIFT_VERSION={version!r}; expected '6.0'"
                    )

    package_dir = root / "StrengthCore"
    if not (package_dir / "Package.swift").is_file():
        errors.append(f"missing Swift package manifest: {package_dir / 'Package.swift'}")
    else:
        try:
            result = subprocess.run(
                ["swift", "package", "--package-path", str(package_dir), "dump-package"],
                capture_output=True, text=True, check=False,
            )
        except FileNotFoundError:
            errors.append("swift executable not found; cannot inspect the StrengthCore package")
        else:
            if result.returncode != 0:
                detail = result.stderr.strip().splitlines()
                suffix = f": {detail[-1]}" if detail else ""
                errors.append(f"swift package dump-package failed for StrengthCore{suffix}")
            else:
                try:
                    package = json.loads(result.stdout)
                except ValueError as error:
                    errors.append(f"swift package dump-package output is not JSON: {error}")
                else:
                    targets = package.get("targets") or []
                    names = {target.get("name") for target in targets}
                    missing = sorted(expected_package_targets - names)
                    if missing:
                        errors.append("StrengthCore package is missing target(s): " + ", ".join(missing))
                    modes = [str(mode) for mode in (package.get("swiftLanguageVersions") or [])]
                    tools = str((package.get("toolsVersion") or {}).get("_version", "0"))
                    tools_major = int(tools.split(".", 1)[0]) if tools.split(".", 1)[0].isdigit() else 0
                    if not modes:
                        default_mode = "6" if tools_major >= 6 else "5"
                    elif len(modes) == 1:
                        default_mode = modes[0]
                    else:
                        errors.append(
                            "StrengthCore package declares multiple swiftLanguageModes; "
                            "use one package default or per-target swiftLanguageMode settings"
                        )
                        default_mode = None
                    for target in targets:
                        name = target.get("name", "<unnamed>")
                        effective = default_mode
                        for setting in target.get("settings") or []:
                            kind = setting.get("kind") or {}
                            if "swiftLanguageMode" in kind:
                                value = kind["swiftLanguageMode"]
                                if isinstance(value, dict):
                                    value = value.get("_0")
                                effective = str(value)
                        package_target_count += 1
                        if default_mode is not None and effective != "6":
                            errors.append(
                                f"SwiftPM target {name} resolves to Swift language mode "
                                f"{effective!r}; expected '6'"
                            )

    unchecked_found = set()
    unmatched_unchecked = []
    preconcurrency_hits = []
    unsafe_hits = []
    unchecked_pattern = re.compile(r"@unchecked\s+Sendable\b")
    declaration_pattern = re.compile(
        r"\b(?:class|struct|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*)[^{}]*?@unchecked\s+Sendable\b"
    )
    extension_pattern = re.compile(
        r"\bextension\s+([A-Za-z_][A-Za-z0-9_]*)[^{}]*?@unchecked\s+Sendable\b"
    )
    for path in sorted(swift_files()):
        try:
            raw = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            raw = path.read_text(encoding="utf-8", errors="replace")
        masked = mask_swift(raw)
        rel = path.relative_to(root).as_posix()
        for match in re.finditer(r"@preconcurrency\b", masked):
            preconcurrency_hits.append(f"{rel}:{line_number(masked, match.start())}")
        for match in re.finditer(r"\bnonisolated\s*\(\s*unsafe\s*\)", masked):
            unsafe_hits.append(f"{rel}:{line_number(masked, match.start())}")
        matched_offsets = set()
        for pattern in (declaration_pattern, extension_pattern):
            for match in pattern.finditer(masked):
                unchecked = unchecked_pattern.search(match.group(0))
                if unchecked is None:
                    continue
                matched_offsets.add(match.start() + unchecked.start())
                unchecked_seen += 1
                unchecked_found.add((rel, match.group(1)))
        for match in unchecked_pattern.finditer(masked):
            if match.start() not in matched_offsets:
                unmatched_unchecked.append(f"{rel}:{line_number(masked, match.start())}")

    for item in sorted(unchecked_found):
        if item not in allowed_unchecked:
            rel, name = item
            errors.append(
                f"new @unchecked Sendable type '{name}' in {rel}; remove it or add it to "
                "the reviewed allowlist in scripts/check-swift6-invariants.sh"
            )
    for location in unmatched_unchecked:
        errors.append(f"@unchecked Sendable at {location} is not on a class/struct/actor/enum or extension declaration")
    if preconcurrency_hits:
        errors.append("@preconcurrency is not allowed: " + ", ".join(preconcurrency_hits))
    if unsafe_hits:
        errors.append("nonisolated(unsafe) is not allowed: " + ", ".join(unsafe_hits))

    print("Swift 6 migration invariants (A1d, #23)")
    print(f"  Xcode targets on Swift 6: {xcode_target_count}")
    print(f"  SwiftPM targets resolving to Swift 6: {package_target_count}")
    print(f"  @unchecked Sendable declarations: {unchecked_seen} (reviewed allowlist)")
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        print(
            "hint: targets must stay on Swift 6; do not add @preconcurrency, nonisolated(unsafe), "
            "or @unchecked Sendable without review. Update the allowlist only for an audited boundary.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
