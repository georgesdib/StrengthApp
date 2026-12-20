#!/usr/bin/env bash
# Build the app and run the unit-test target on an iOS simulator.
#
# This is the single entry point used by .github/workflows/ios-ci.yml; run it directly to
# reproduce CI locally. Environment overrides:
#   DESTINATION        xcodebuild destination (default: platform=iOS Simulator,name=iPhone 18 Pro)
#   WATCH_DESTINATION  watch xcodebuild destination (default: Apple Watch Ultra 4, else first available Apple Watch)
#   DERIVED_DATA       derived-data path (default: .build/DerivedData, the one shared path)
#   ONLY_TESTING       test target or class filter (default: StrengthAppTests)
#   RESULT_BUNDLE      optional .xcresult path; must not already exist
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/require-xcode-27.3.sh"
source "$SCRIPT_DIR/derived-data.sh"

cd "$(dirname "$0")/.."

DESTINATION="${DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro}"
ONLY_TESTING="${ONLY_TESTING:-StrengthAppTests}"

if [[ -z "${WATCH_DESTINATION:-}" ]]; then
  # Prefer the owner's watch device type; fall back to any available Apple Watch.
  watch_udid=$(xcrun simctl list devices available --json | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; watches=[x for r in sorted(d, reverse=True) for x in d[r] if x.get('isAvailable') and x['name'].startswith('Apple Watch')]; pick=next((x for x in watches if x['name'].startswith('Apple Watch Ultra 4')), watches[0]); print(pick['udid'])")
  WATCH_DESTINATION="id=$watch_udid"
fi

# A filled-in LiveConfig carries a real server address and a one-use pairing code. CI must never
# pair a device or write to a real database, and a filled copy must never be committed.
config="StrengthAppUITests/LiveConfig.swift"
for expected in 'static let enabled = false' 'static let serverURL = ""' 'static let pairingCode = ""'; do
  if ! grep -qF "$expected" "$config"; then
    echo "error: $config is not at its committed defaults (missing: $expected)" >&2
    echo "restore it with: git checkout -- $config" >&2
    exit 1
  fi
done

# App Shortcuts phrases must carry the app-name token; malformed ones are dropped silently.
"$SCRIPT_DIR/check-shortcut-phrases.sh"

# The approved Siri Skills content is static and can be validated before the 27.3 SDK is available.
"$SCRIPT_DIR/check-siri-skills.sh"

# The watch identity and installed-state checks are pure shell; run them before the builds.
"$SCRIPT_DIR/test-watch-inputs.sh"

# Version and release-tag checks are pure shell too.
"$SCRIPT_DIR/test-version.sh"
"$SCRIPT_DIR/version.sh" --check

# Documentation must stay on its shelves; the client check is pure shell.
"$SCRIPT_DIR/check-docs-taxonomy.sh"

# Swift 6 language-mode and sendability escape-hatch invariants must hold after #23.
"$SCRIPT_DIR/test-swift6-invariants.sh"
"$SCRIPT_DIR/check-swift6-invariants.sh"

# AppModel structural budgets must hold while #22 decomposes the facade.
"$SCRIPT_DIR/test-appmodel-budget.sh"
"$SCRIPT_DIR/check-appmodel-budget.sh"

echo "Xcode: $(xcodebuild -version | paste -sd ' ' -)"
echo "iPhone simulator: $DESTINATION"
echo "Watch simulator: $WATCH_DESTINATION"

# A compiler warning is a defect, not a note: fail the build instead of letting warnings
# accumulate. The AppIntents metadata notice for StrengthAppUITests is tool output, not a
# compiler warning, and is unaffected by these settings.
WARNING_FLAGS=(SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES)

xcodebuild -project StrengthApp.xcodeproj -scheme StrengthWatch \
  -destination "$WATCH_DESTINATION" -derivedDataPath "$DERIVED_DATA" \
  "${WARNING_FLAGS[@]}" build

xcodebuild -project StrengthApp.xcodeproj -scheme StrengthApp \
  -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA" \
  "${WARNING_FLAGS[@]}" build

app_bundle=$(find "$DERIVED_DATA/Build/Products" -type d -name StrengthApp.app -print -quit)
if [[ -z "$app_bundle" ]]; then
  echo "error: StrengthApp.app was not produced under $DERIVED_DATA/Build/Products" >&2
  exit 1
fi
"$SCRIPT_DIR/check-siri-skills.sh" "$PWD/Skills.skillsbundle" "$app_bundle"

embedded_watch=$(find "$DERIVED_DATA/Build/Products" -type d \
  -path '*/StrengthApp.app/Watch/StrengthWatch.app' -print -quit)
if [[ -z "$embedded_watch" ]]; then
  echo "error: StrengthWatch.app is not embedded at StrengthApp.app/Watch" >&2
  exit 1
fi

# The contract fixes the deployment targets (§5). A project edit that lowers one still builds,
# so read the settings back and fail here instead of silently widening the supported range.
assert_deployment_target() {
  local scheme=$1 setting=$2 expected=$3 actual
  actual=$(xcodebuild -project StrengthApp.xcodeproj -scheme "$scheme" -showBuildSettings 2>/dev/null \
    | awk -v key="$setting" '$1 == key { print $3; exit }')
  if [[ "$actual" != "$expected" ]]; then
    echo "error: $scheme $setting is '${actual:-unset}', expected $expected" >&2
    exit 1
  fi
}
assert_deployment_target StrengthApp IPHONEOS_DEPLOYMENT_TARGET 27.3
assert_deployment_target StrengthWatch WATCHOS_DEPLOYMENT_TARGET 27.3

args=(test -only-testing:"$ONLY_TESTING" -project StrengthApp.xcodeproj -scheme StrengthApp
      -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA")
if [[ -n "${RESULT_BUNDLE:-}" ]]; then
  args+=(-resultBundlePath "$RESULT_BUNDLE")
fi
args+=("${WARNING_FLAGS[@]}")

# Simulator start-up occasionally fails before a single test runs ("The test runner hung before
# establishing connection" or "failed to launch"). That is infrastructure, not a test result:
# reboot the simulator and retry, at most three times, and only for those signatures. A real
# failure — a compile error or a failing test — is returned immediately.
#
# A result bundle cannot be reused across attempts, so that path is not retried.
if [[ -n "${RESULT_BUNDLE:-}" ]]; then
  xcodebuild "${args[@]}"
  exit $?
fi

run_tests() {
  local attempt log status udid
  for attempt in 1 2 3; do
    log=$(mktemp)
    set +e
    xcodebuild "${args[@]}" 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    set -e
    if [[ $status -eq 0 ]]; then
      rm -f "$log"
      return 0
    fi
    if ! grep -qE "test runner hung before establishing connection|Simulator device failed to launch|did not return a process handle" "$log"; then
      rm -f "$log"
      return $status
    fi
    echo "warning: the simulator failed to start (attempt $attempt of 3); rebooting it and retrying" >&2
    rm -f "$log"
    udid=$(printf '%s' "$DESTINATION" | sed -n 's/.*id=\([^,]*\).*/\1/p')
    if [[ -n "$udid" ]]; then
      xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
      xcrun simctl boot "$udid" >/dev/null 2>&1 || true
      sleep 5
    fi
  done
  return 1
}

run_tests
