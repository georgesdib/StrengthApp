#!/usr/bin/env bash
# Build StrengthApp for the paired iPhone and install its embedded watch app on the paired
# Apple Watch.
#
# Why this exists: this is the only install path that works on a personal team. The iPhone's
# Watch app hands the bundle over, the watch's installd refuses it as free-profile-signed
# (MIInstallerErrorDomain 111) and the phone reports only "Please try again later". Even with
# a paid team that handoff gives up silently when the watch is asleep or unreachable. This
# pushes the same embedded bundle with devicectl, which requests the free-profile validation
# the Watch app does not, and prints the real result.
#
# It builds by default, like install-iphone.sh. It used to install whatever bundle was already
# on disk, so on 2026-11-17 it pushed a build that predated the current sources, reported
# success, and the watch kept running stale code while the change was debugged in the wrong
# place. The build and the staleness guard below are the fix for that trap.
#
# It also avoids reinstalling unchanged watch content: every actual install replaces the watch app,
# and a replacement clears its HealthKit authorisation, so re-pushing unchanged content costs a
# re-grant for nothing. It skips only after CoreDevice confirms the expected bundle build number is
# actually installed, and the watch-content stamp (which ignores phone-only files, the iPhone-only
# StrengthIntelligence target and release version metadata) matches. FORCE=1 reinstalls. The stamp
# has no clock, so the watch and the phone can both name the build actually installed on the wrist.
#
# Usage:
#   ./scripts/install-watch.sh              # Release build + install
#   ./scripts/install-watch.sh --launch     # ... and open it on the watch
#   ./scripts/install-watch.sh --uninstall  # remove the watch app from the wrist and stop
#   BUILD=0 ./scripts/install-watch.sh      # install the existing bundle, staleness checked
#   DRY_RUN=1 ./scripts/install-watch.sh    # resolve and print, build and install nothing
#
# Environment overrides:
#   WATCH_UDID     device identifier of the watch (default: its hardware UDID when available,
#                  otherwise the CoreDevice identifier)
#   IPHONE_UDID    destination for the build (default: the paired physical iPhone when it is
#                  reachable, else a generic iOS device)
#   CONFIGURATION  Release (default) or Debug
#   APP_PATH       install this StrengthWatch.app instead of the one embedded in the phone build
#   DERIVED_DATA   build directory (default: .build/DerivedData, the one shared path)
#   BUILD=0        skip the build; the bundle must still be newer than the watch sources
#   FORCE=1        install even when the bundle is older than the watch sources, or unchanged
#   LAUNCH=1       launch the watch app after install (same as --launch)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/require-xcode-27.3.sh"
source "$SCRIPT_DIR/derived-data.sh"

cd "$(dirname "$0")/.."

WATCH_BUNDLE="com.georgesdibpersonalteam.StrengthApp.watchkitapp"

CONFIGURATION="${CONFIGURATION:-Release}"
BUILD="${BUILD:-1}"
FORCE="${FORCE:-0}"
LAUNCH="${LAUNCH:-0}"
DRY_RUN="${DRY_RUN:-0}"
UNINSTALL="${UNINSTALL:-0}"

for argument in "$@"; do
  case "$argument" in
    --launch) LAUNCH=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --no-build) BUILD=0 ;;
    --uninstall | --uninstall-watch-app) UNINSTALL=1 ;;
    -h|--help)
      # Print the header and stop at the first non-comment line; a fixed range drifted when the
      # environment list grew.
      awk 'NR > 1 && $0 !~ /^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$argument' (try --help)" >&2
      exit 2
      ;;
  esac
done

# --- Devices ----------------------------------------------------------------------------------

if [[ -z "${WATCH_UDID:-}" ]]; then
  list=$(mktemp)
  trap 'rm -f "$list"' EXIT
  xcrun devicectl list devices --json-output "$list" >/dev/null
  WATCH_UDID=$(python3 - "$list" <<'PY'
import json
import sys

devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
for device in devices:
    properties = device.get("properties") or {}
    hardware = properties.get("hardware") or device.get("hardwareProperties") or {}
    connection = device.get("connectionProperties") or properties.get("connection") or {}
    if "Watch" not in str(hardware.get("productType", "")):
        continue
    # Simulators report sameMachine; a paired watch on the LAN reports localNetwork.
    if connection.get("transportType") == "localNetwork":
        # devicectl accepts both; prefer the hardware UDID and fall back to the CoreDevice
        # identifier when it is absent.
        print(hardware.get("udid") or device["identifier"])
        break
PY
)
  if [[ -z "$WATCH_UDID" ]]; then
    echo "error: no paired watch on the local network; wake it, keep it on its charger and retry" >&2
    echo "       (or set WATCH_UDID to the watch's hardware UDID)" >&2
    exit 1
  fi
fi

if [[ "$UNINSTALL" == "1" ]]; then
  # Removing the wrist copy is the one operation the Watch app used to own; keep it here so
  # there is a single watch install/remove entry point.
  echo "uninstalling $WATCH_BUNDLE from the watch..."
  xcrun devicectl device uninstall app --device "$WATCH_UDID" "$WATCH_BUNDLE"
  echo "done: $WATCH_BUNDLE removed from the watch"
  exit 0
fi

# The phone is only the build destination here; the watch install never uses it. Pick it by its
# hardware UDID, which is what xcodebuild -destination id= matches (devicectl's JSON "identifier"
# is the CoreDevice identifier), and fall back to a generic device when it is not reachable.
if [[ -z "${IPHONE_UDID:-}" ]]; then
  list=$(mktemp)
  trap 'rm -f "$list"' EXIT
  xcrun devicectl list devices --json-output "$list" >/dev/null
  resolved=$(python3 - "$list" <<'PY'
import json
import sys

devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
for device in devices:
    properties = device.get("properties") or {}
    hardware = properties.get("hardware") or device.get("hardwareProperties") or {}
    connection = properties.get("connection") or device.get("connectionProperties") or {}
    if not str(hardware.get("productType", "")).startswith("iPhone"):
        continue
    if (device.get("deviceProperties") or {}).get("provider"):
        continue  # simulator
    if hardware.get("reality") == "simulated":
        continue  # simulator, new JSON schema
    if connection.get("pairingState") != "paired":
        continue
    state = connection.get("state") or connection.get("tunnelState") or ""
    print(f"{hardware.get('udid') or device['identifier']}\t{state}")
    break
PY
)
  if [[ -n "$resolved" ]]; then
    IPHONE_UDID="${resolved%%$'\t'*}"
    IPHONE_STATE="${resolved#*$'\t'}"
    if [[ -n "$IPHONE_STATE" && "$IPHONE_STATE" != "connected" ]]; then
      echo "note:   the paired iPhone is $IPHONE_STATE; building for a generic iOS device" >&2
      IPHONE_UDID=""
    fi
  fi
fi

WATCH_APP_RELATIVE="StrengthApp.app/Watch/StrengthWatch.app"

echo "watch:  $WATCH_UDID"
echo "config: $CONFIGURATION"

# --- Build ------------------------------------------------------------------------------------

# The watch stamp identifies the code on the wrist, not the moment of the build: the same tree
# must produce the same bundle, or the skip below can never fire. No time, on purpose.
watch_stamp() {
  # Content identity of the watch inputs only. An iPhone-only edit must not change it.
  scripts/watch-build-identity.sh "$PWD" "$CONFIGURATION"
}

WATCH_STAMP="$(watch_stamp)"
WATCH_BUILD_NUMBER="$(scripts/watch-build-number.sh "$PWD")"

if [[ "$BUILD" == "1" ]]; then
  BUILD_SETTINGS=(STRENGTH_WATCH_STAMP="$WATCH_STAMP"
    CURRENT_PROJECT_VERSION="$WATCH_BUILD_NUMBER")
  # A generic destination builds the phone app and its embedded watch app without needing the
  # watch awake; a connected iPhone is a better destination when there is one.
  if [[ -n "${IPHONE_UDID:-}" ]]; then
    BUILD_DESTINATION="id=$IPHONE_UDID"
  else
    BUILD_DESTINATION="generic/platform=iOS"
  fi
  # Signing uses the login keychain's key, and a background (agent/launchd) session cannot show
  # the keychain prompt. Say that before the build rather than after it fails in CodeSign.
  if [[ "$(launchctl managername 2>/dev/null)" != "Aqua" ]]; then
    echo "note:   this shell is not in the GUI session; if signing fails with" >&2
    echo "        errSecInternalComponent, run again from Terminal.app (see docs/operations/SIGNING.md)." >&2
  fi
  echo "building $CONFIGURATION ($BUILD_DESTINATION)..."
  if ! xcodebuild -project StrengthApp.xcodeproj -scheme StrengthApp \
    -configuration "$CONFIGURATION" -destination "$BUILD_DESTINATION" \
    -derivedDataPath "$DERIVED_DATA" -allowProvisioningUpdates \
    ${BUILD_SETTINGS[@]+"${BUILD_SETTINGS[@]}"} \
    build; then
    echo "error: the build failed; run ./scripts/signing-status.sh to check the Xcode account," >&2
    echo "       keychain and profiles (see docs/operations/SIGNING.md)." >&2
    exit 1
  fi
else
  echo "build skipped (BUILD=0)"
fi

# --- Locate the bundle ------------------------------------------------------------------------

if [[ -z "${APP_PATH:-}" ]]; then
  # Prefer the shared derived-data path, then fall back to the pre-shared layout and Xcode's
  # DerivedData location so a bundle built before this change is still found.
  for candidate in \
    "$DERIVED_DATA/Build/Products/$CONFIGURATION-iphoneos/$WATCH_APP_RELATIVE" \
    "$PWD/.build/device/Build/Products/$CONFIGURATION-iphoneos/$WATCH_APP_RELATIVE" \
    "$HOME"/Library/Developer/Xcode/DerivedData/StrengthApp-*/Build/Products/"$CONFIGURATION"-iphoneos/"$WATCH_APP_RELATIVE"; do
    if [[ -d "$candidate" ]]; then
      APP_PATH="$candidate"
      break
    fi
  done
fi
if [[ -z "${APP_PATH:-}" || ! -d "$APP_PATH" ]]; then
  echo "error: StrengthWatch.app not found; build the StrengthApp scheme for your iPhone in $CONFIGURATION first" >&2
  exit 1
fi

# --- Staleness guard --------------------------------------------------------------------------
#
# Only sources that rebuild the watch bundle count: phone-only edits legitimately leave it stale
# and must not block an install. A bundle older than these is the exact failure this guards.

WATCH_BINARY="$APP_PATH/StrengthWatch"
stale_source=""
if [[ -f "$WATCH_BINARY" ]]; then
  # Generated directories are pruned: Xcode rewrites .swiftpm and xcuserdata on every open, so
  # their timestamps say nothing about whether the watch sources changed.
  # Phone-only files are excluded for the same reason as the build identity: they must not block
  # an install of an otherwise current watch bundle. StrengthIntelligence is iPhone-only and is
  # not scanned at all; inside StrengthCore the two iOS-only files are filtered out.
  stale_source=$(find StrengthWatch StrengthCore/Sources/StrengthCore StrengthCore/Sources/StrengthIntents \
    StrengthCore/Package.swift Support/WatchInfo.plist StrengthApp.xcodeproj \
    \( -name .swiftpm -o -name .build -o -name xcuserdata -o -name DerivedData -o -name .git \) -prune -o \
    -type f \( -name '*.swift' -o -name '*.plist' -o -name '*.xcproj' \) \
    -newer "$WATCH_BINARY" -print 2>/dev/null |
    grep -v -E '/(RestActivityIntents|WorkoutActivityAttributes)\.swift$' |
    head -1 || true)
fi

built_at=$(date -r "$WATCH_BINARY" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown")
installed_stamp=$(/usr/libexec/PlistBuddy -c 'Print :StrengthBuildStamp' \
  "$APP_PATH/Info.plist" 2>/dev/null || true)
echo "app:    $APP_PATH"
echo "built:  $built_at"
echo "stamp:  ${installed_stamp:-unknown}"

if [[ "$BUILD" == "1" && "$installed_stamp" != "$WATCH_STAMP" ]]; then
  echo "error: the watch bundle carries stamp '${installed_stamp:-none}', not '$WATCH_STAMP';" >&2
  echo "       it was not rebuilt" >&2
  exit 1
fi

# An install replaces the watch app, and a replacement clears its HealthKit authorisation. Skip
# when the built bundle and the watch content identity are already installed, so the athlete pays
# that re-grant only when the watch code actually changed. FORCE=1 reinstalls on purpose (a
# re-paired watch needs it). The identity deliberately ignores phone-only files (including the
# iPhone-only StrengthIntelligence target) and release version metadata, so a phone-only or
# version-only rebuild can reuse the installed watch
# app instead of replacing it.
WATCH_STATE_FILE="$PWD/.build/installed-watch-${WATCH_UDID}.stamp"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null || true)
bundle_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Info.plist" 2>/dev/null || true)

# The local state file is not proof of installation: the app can be uninstalled or the watch
# erased. Ask CoreDevice what is actually installed. "unknown" is conservative and installs.
# The skip check compares the monotonic build number, not the marketing version: a release version
# bump alone does not change watch content and must not replace the app (a replacement clears the
# watch's HealthKit authorisation).
installed_state="unknown"
if [[ -n "$bundle_id" && -n "$bundle_build" ]]; then
  installed_apps=$(mktemp)
  if xcrun devicectl device info --timeout 15 apps --device "$WATCH_UDID" --json-output "$installed_apps" >/dev/null 2>&1; then
    installed_state=$(scripts/watch-installed-state.sh "$installed_apps" "$bundle_id" "" "$bundle_build")
  fi
  rm -f "$installed_apps"
fi

if [[ "$FORCE" != "1" && "$installed_state" == "match" && -f "$WATCH_STATE_FILE" && "$(cat "$WATCH_STATE_FILE")" == "$WATCH_STAMP" ]]; then
  echo "skip:   this watch build is verified as installed on the watch"
  echo "        (FORCE=1 to reinstall; a re-paired or erased watch needs one)"
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "dry run: no install performed"
  fi
  exit 0
fi
if [[ "$FORCE" != "1" && "$installed_state" != "match" ]]; then
  case "$installed_state" in
    missing) echo "install: the watch app is not installed" ;;
    mismatch) echo "install: a different watch build is installed" ;;
    *) echo "install: installed watch state is unavailable" ;;
  esac
fi

if [[ -n "$stale_source" && "$FORCE" != "1" ]]; then
  echo "error: the bundled watch app predates the current watch sources." >&2
  echo "       newer than the bundle: $stale_source" >&2
  echo "       Run without BUILD=0 so it rebuilds, or set FORCE=1 to install anyway." >&2
  exit 1
fi
if [[ -n "$stale_source" ]]; then
  echo "warning: installing a bundle older than $stale_source (FORCE=1)" >&2
fi

if [[ "$DRY_RUN" == "1" ]]; then
  echo "dry run: no install performed"
  exit 0
fi

# --- Install ----------------------------------------------------------------------------------

attempt=1
until xcrun devicectl device install app --device "$WATCH_UDID" "$APP_PATH"; do
  if [[ "$attempt" -ge 3 ]]; then
    echo "error: install failed after 3 attempts." >&2
    echo "       Wake the watch, keep it on its charger and on the same network, then retry." >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  echo "install did not reach the watch; retrying in 5 s (attempt $attempt/3)..." >&2
  sleep 5
done

# Only record the identity after the device accepted the bundle: a failed install must not make
# the next run believe this code is already on the wrist.
mkdir -p "$(dirname "$WATCH_STATE_FILE")"
printf '%s' "$WATCH_STAMP" > "$WATCH_STATE_FILE"

if [[ "$LAUNCH" == "1" ]]; then
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null || echo "com.georgesdibpersonalteam.StrengthApp.watchkitapp")
  echo "launching $bundle_id..."
  xcrun devicectl device process launch --device "$WATCH_UDID" --terminate-existing "$bundle_id" || true
fi

echo "done: StrengthWatch is installed on the watch"
