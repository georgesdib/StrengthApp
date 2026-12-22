#!/usr/bin/env bash
# Regression tests for scripts/check-swift6-invariants.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
guard="$here/check-swift6-invariants.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

write_project() {
  local root="$1"
  local app_version="${2:-6.0}"
  cat > "$root/StrengthApp.xcodeproj/project.xcproj" <<JSON
{
  "targets": [
    { "name": "StrengthApp", "build-settings": { "SWIFT_VERSION": "$app_version" } },
    { "name": "StrengthAppTests", "build-settings": { "SWIFT_VERSION": "6.0" } },
    { "name": "StrengthAppUITests", "build-settings": { "SWIFT_VERSION": "6.0" } },
    { "name": "StrengthWatch", "build-settings": { "SWIFT_VERSION": "6.0" } },
    { "name": "StrengthWatchUITests", "build-settings": { "SWIFT_VERSION": "6.0" } },
    { "name": "StrengthWidgets", "build-settings": { "SWIFT_VERSION": "6.0" } },
    { "name": "StrengthWatchWidgets", "build-settings": { "SWIFT_VERSION": "6.0" } },
  ],
}
JSON
}

write_package() {
  local root="$1"
  local mode="${2:-per-target}"
  case "$mode" in
    per-target)
      cat > "$root/StrengthCore/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StrengthCore",
    targets: [
        .target(name: "StrengthCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "StrengthIntents", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "StrengthIntelligence", swiftSettings: [.swiftLanguageMode(.v6)]),
    ],
    swiftLanguageModes: [.v5]
)
SWIFT
      ;;
    package-default)
      cat > "$root/StrengthCore/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StrengthCore",
    targets: [
        .target(name: "StrengthCore"),
        .target(name: "StrengthIntents"),
        .target(name: "StrengthIntelligence"),
    ],
    swiftLanguageModes: [.v6]
)
SWIFT
      ;;
    intelligence-without-mode)
      cat > "$root/StrengthCore/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StrengthCore",
    targets: [
        .target(name: "StrengthCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "StrengthIntents", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "StrengthIntelligence"),
    ],
    swiftLanguageModes: [.v5]
)
SWIFT
      ;;
    *)
      fail "unknown package mode: $mode"
      ;;
  esac
}

setup_case() {
  local name="$1"
  local root="$tmp/$name"
  mkdir -p "$root/StrengthApp.xcodeproj" \
    "$root/StrengthApp/Core" \
    "$root/StrengthCore/Sources/StrengthCore" \
    "$root/StrengthCore/Sources/StrengthIntents" \
    "$root/StrengthCore/Sources/StrengthIntelligence"
  write_project "$root"
  write_package "$root"
  cat > "$root/StrengthApp/App.swift" <<'SWIFT'
/// Comment mentioning @preconcurrency, nonisolated(unsafe), and @unchecked Sendable.
let note = "@preconcurrency import Foundation nonisolated(unsafe) @unchecked Sendable"
SWIFT
  cat > "$root/StrengthApp/Core/ChatToolbox.swift" <<'SWIFT'
final class ChatToolbox: @unchecked Sendable {}
SWIFT
  printf '%s\n' "$root"
}

expect_pass() {
  local name="$1"
  local root="$2"
  if ! "$guard" --root "$root" >"$root.out" 2>"$root.err"; then
    cat "$root.out" "$root.err" >&2
    fail "$name: expected the guard to pass"
  fi
}

expect_fail() {
  local name="$1"
  local root="$2"
  local needle="${3:-}"
  if "$guard" --root "$root" >"$root.out" 2>"$root.err"; then
    cat "$root.out" >&2
    fail "$name: expected the guard to fail"
  fi
  if [[ -n "$needle" ]] && ! grep -qF -- "$needle" "$root.err"; then
    cat "$root.err" >&2
    fail "$name: guard error did not mention: $needle"
  fi
}

root="$(setup_case valid)"
expect_pass "valid Swift 6 fixture" "$root"

root="$(setup_case package-default)"
write_package "$root" package-default
expect_pass "package-level Swift 6 default" "$root"

root="$(setup_case xcode-swift-5)"
write_project "$root" "5.0"
expect_fail "Xcode target on Swift 5" "$root" "SWIFT_VERSION='5.0'"

root="$(setup_case package-target-missing-mode)"
write_package "$root" intelligence-without-mode
expect_fail "SwiftPM target inheriting Swift 5" "$root" "SwiftPM target StrengthIntelligence resolves to Swift language mode '5'"

root="$(setup_case new-unchecked)"
cat > "$root/StrengthApp/Core/NewBox.swift" <<'SWIFT'
struct NewBox: @unchecked Sendable {}
SWIFT
expect_fail "new @unchecked Sendable" "$root" "new @unchecked Sendable type 'NewBox'"

root="$(setup_case extension-unchecked)"
cat > "$root/StrengthApp/Core/Foreign.swift" <<'SWIFT'
extension ForeignType: @unchecked Sendable {}
SWIFT
expect_fail "unchecked Sendable in extension" "$root" "new @unchecked Sendable type 'ForeignType'"

root="$(setup_case preconcurrency)"
cat > "$root/StrengthApp/Core/Preconcurrency.swift" <<'SWIFT'
@preconcurrency import Foundation
SWIFT
expect_fail "@preconcurrency" "$root" "@preconcurrency is not allowed"

root="$(setup_case unsafe)"
cat > "$root/StrengthApp/Core/Unsafe.swift" <<'SWIFT'
nonisolated(unsafe) var cached = 0
SWIFT
expect_fail "nonisolated(unsafe)" "$root" "nonisolated(unsafe) is not allowed"

echo "Swift 6 invariant guard tests passed"
