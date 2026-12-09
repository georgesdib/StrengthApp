#!/usr/bin/env bash
# Build StrengthApp for the paired iPhone and install it with devicectl.
#
# The phone equivalent of scripts/install-watch.sh: build against the device destination, then
# hand the signed bundle to CoreDevice so the result is visible instead of a Xcode spinner.
#
# Every build carries a stamp (UTC time, commit, dirty flag) in its Info.plist. The app sends it
# with the bootstrap request, so the server log names the exact build the installed app is running.
#
# Every build also reports the expiry of the development profiles it embeds (phone, watch and
# widget extension each get their own) and rebuilds from clean, re-signing, when the nearest one
# is about to lapse. A profile carries the date it was issued, not the date it was installed, so
# reinstalling a signed bundle can never extend it.
#
# Usage:
#   ./scripts/install-iphone.sh              # Release build + install
#   ./scripts/install-iphone.sh --launch     # ... and launch it
#   REF=<sha|branch> ./scripts/install-iphone.sh   # build a committed ref in a clean worktree
#   CONFIGURATION=Debug ./scripts/install-iphone.sh   # opt into an unoptimised build
#   DRY_RUN=1 ./scripts/install-iphone.sh    # resolve the device and print, build nothing
#
# Environment overrides:
#   IPHONE_UDID    hardware UDID of the iPhone (default: the paired physical iPhone)
#   CONFIGURATION  Release (default) or Debug
#   REF            build this committed ref in a temporary worktree instead of the working tree
#   KEEP_WORKTREE  1 keeps the REF worktree after a successful install
#   APP_PATH       install this .app instead of building
#   BUILD=0        skip the build; requires APP_PATH or a previous build in DERIVED_DATA
#   DERIVED_DATA   build directory (default: .build/DerivedData, the one shared path; a
#                  REF build keeps its derived data inside its throwaway worktree)
#   LAUNCH=1       launch after install (same as --launch)
#   PROFILE_RESIGN_HOURS  rebuild from clean when an embedded profile has fewer hours left than
#                  this (default: 48; 0 disables the forced rebuild)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Captured before derived-data.sh fills in the shared default.
DERIVED_DATA_EXPLICIT="${DERIVED_DATA:-}"
source "$SCRIPT_DIR/require-xcode-27.3.sh"
source "$SCRIPT_DIR/derived-data.sh"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CONFIGURATION="${CONFIGURATION:-Release}"
LAUNCH="${LAUNCH:-0}"
DRY_RUN="${DRY_RUN:-0}"
BUILD="${BUILD:-1}"
REF="${REF:-}"
KEEP_WORKTREE="${KEEP_WORKTREE:-0}"
# Set when this run builds; a skipped build installs whatever stamp the bundle already carries.
WATCH_STAMP=""
# Connection state reported for a resolved phone; empty when IPHONE_UDID is given explicitly.
IPHONE_STATE=""

for argument in "$@"; do
  case "$argument" in
    --launch) LAUNCH=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      # Print the header and stop at the first non-comment line. A fixed line range drifted
      # past the header and printed the start of the script body.
      awk 'NR > 1 && $0 !~ /^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$argument' (try --help)" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${IPHONE_UDID:-}" ]]; then
  list=$(mktemp)
  trap 'rm -f "$list"' EXIT
  xcrun devicectl list devices --json-output "$list" >/dev/null
  # "<udid>\t<connection state>" for the paired physical iPhone. devicectl accepts either
  # identifier, but xcodebuild -destination id= only matches the hardware UDID: the JSON
  # "identifier" is the CoreDevice identifier, and devicectl's own device list shows the UDID.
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
    if connection.get("transportType") == "sameMachine":
        continue
    state = connection.get("state") or connection.get("tunnelState") or ""
    print(f"{hardware.get('udid') or device['identifier']}\t{state}")
    break
PY
)
  IPHONE_UDID="${resolved%%$'\t'*}"
  if [[ "$resolved" == *$'\t'* ]]; then
    IPHONE_STATE="${resolved#*$'\t'}"
  fi
  if [[ -z "$IPHONE_UDID" ]]; then
    echo "error: no paired physical iPhone; connect it by USB or the same network," >&2
    echo "       unlock it, trust this Mac, and retry (or set IPHONE_UDID)" >&2
    exit 1
  fi
fi

echo "iphone: $IPHONE_UDID${IPHONE_STATE:+ ($IPHONE_STATE)}"
echo "config: $CONFIGURATION"

# A committed ref is built in a throwaway worktree, so a working tree that is mid-edit (or does
# not compile) cannot influence the installed build.
BUILD_ROOT="$REPO_ROOT"
CLEAN_WORKTREE=""
if [[ -n "$REF" ]]; then
  if [[ -n "${APP_PATH:-}" ]]; then
    echo "error: REF and APP_PATH are mutually exclusive" >&2
    exit 2
  fi
  ref_sha=$(git -C "$REPO_ROOT" rev-parse --short "$REF")
  CLEAN_WORKTREE="$(mktemp -d)/strength-iphone-$ref_sha"
  BUILD_ROOT="$CLEAN_WORKTREE"
  if [[ "$DRY_RUN" != "1" ]]; then
    git -C "$REPO_ROOT" worktree add --detach "$BUILD_ROOT" "$REF" >/dev/null
  fi
  echo "ref:    $REF ($ref_sha) -> $BUILD_ROOT"
fi

# A REF build runs in a throwaway worktree, so it keeps its derived data (and its cold-build
# cost) inside that worktree and discards both together. Every other build reuses the one shared
# path, so a later build is incremental. An explicit DERIVED_DATA always wins.
if [[ -n "$DERIVED_DATA_EXPLICIT" ]]; then
  DERIVED_DATA="$DERIVED_DATA_EXPLICIT"
elif [[ -n "$REF" ]]; then
  DERIVED_DATA="$BUILD_ROOT/.build/DerivedData"
fi
export DERIVED_DATA

if [[ -z "${APP_PATH:-}" ]]; then
  APP_PATH="$DERIVED_DATA/Build/Products/$CONFIGURATION-iphoneos/StrengthApp.app"
fi

# --- Provisioning -----------------------------------------------------------------------------
#
# A profile's expiry is fixed when the bundle is signed: it lives in the embedded.mobileprovision
# and an install only copies it, so reinstalling the same build can never extend the date. A
# personal team gets seven days per profile, which makes "when does this build lapse?" the useful
# question at install time, and a re-sign the only thing a script can do about it.

PROFILE_RESIGN_HOURS="${PROFILE_RESIGN_HOURS:-48}"
if ! [[ "$PROFILE_RESIGN_HOURS" =~ ^[0-9]+$ ]]; then
  echo "error: PROFILE_RESIGN_HOURS must be a whole number of hours, not '$PROFILE_RESIGN_HOURS'" >&2
  exit 2
fi

profile_expiry() {
  # The ExpirationDate of an embedded profile, as epoch seconds; prints nothing if unreadable.
  local profile="$1" raw
  [[ -f "$profile" ]] || return 0
  raw=$(security cms -D -i "$profile" 2>/dev/null |
    plutil -extract ExpirationDate raw -o - - 2>/dev/null) || return 0
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$raw" +%s 2>/dev/null || return 0
}

watch_udid() {
  # Hardware UDID of the Apple Watch paired to this Mac; prints nothing when it cannot resolve.
  local list
  list=$(mktemp) || return 0
  if ! xcrun devicectl list devices --json-output "$list" >/dev/null 2>&1; then
    rm -f "$list"
    return 0
  fi
  python3 - "$list" <<'PY'
import json
import sys

devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
for device in devices:
    properties = device.get("properties") or {}
    hardware = properties.get("hardware") or device.get("hardwareProperties") or {}
    connection = properties.get("connection") or device.get("connectionProperties") or {}
    if not str(hardware.get("productType", "")).startswith("Watch"):
        continue
    if hardware.get("reality") == "simulated":
        continue
    if connection.get("pairingState") != "paired":
        continue
    print(hardware.get("udid") or device.get("identifier") or "")
    break
PY
  rm -f "$list"
}

profile_has_device() {
  # Whether an embedded profile lists a device UDID in ProvisionedDevices.
  local profile="$1" udid="$2"
  [[ -f "$profile" && -n "$udid" ]] || return 1
  security cms -D -i "$profile" 2>/dev/null |
    plutil -extract ProvisionedDevices json -o - - 2>/dev/null |
    grep -qF "$udid"
}

profile_remaining() {
  # "6d 3h left" / "expired 2d ago" for an epoch.
  local diff
  diff=$(($1 - $(date +%s)))
  if ((diff <= 0)); then
    diff=$((-diff))
    printf 'expired %dd %dh ago' "$((diff / 86400))" "$(((diff % 86400) / 3600))"
  elif ((diff >= 86400)); then
    printf '%dd %dh left' "$((diff / 86400))" "$(((diff % 86400) / 3600))"
  elif ((diff >= 3600)); then
    printf '%dh %dm left' "$((diff / 3600))" "$(((diff % 3600) / 60))"
  else
    printf '%dm left' "$((diff / 60))"
  fi
}

bundle_profiles() {
  # "epoch<TAB>path<TAB>label" for every embedded profile in a built bundle.
  local app="$1" profile expiry label
  [[ -d "$app" ]] || return 0
  while IFS= read -r profile; do
    expiry=$(profile_expiry "$profile")
    [[ -n "$expiry" ]] || continue
    label="${profile#"$app"/}"
    if [[ "$label" == "embedded.mobileprovision" ]]; then
      label="$(basename "$app")"
    else
      label="${label%/embedded.mobileprovision}"
    fi
    printf '%s\t%s\t%s\n' "$expiry" "$profile" "$label"
  done < <(find "$app" -name embedded.mobileprovision -type f 2>/dev/null)
}

profile_report() {
  # Render a bundle_profiles listing, one line per profile.
  local expiry path label
  while IFS=$'\t' read -r expiry path label; do
    [[ -n "$expiry" ]] || continue
    printf 'profile: %s (%s) %s\n' \
      "$(date -r "$expiry" '+%Y-%m-%d %H:%M' 2>/dev/null || printf 'unknown')" \
      "$(profile_remaining "$expiry")" "$label"
  done <<<"$1"
}

# The profile on an existing build is the one a skip-the-build install would ship, so it decides
# whether this run has to rebuild from clean. Nothing here is fatal: an unreadable profile only
# loses the report, never the install.
previous_profiles=""
if [[ -d "$APP_PATH" ]]; then
  previous_profiles="$(bundle_profiles "$APP_PATH" | sort -n)"
fi
earliest_expiry="$(head -n 1 <<<"$previous_profiles" | cut -f1)"
FORCE_RESIGN=0
if [[ -n "$earliest_expiry" ]] &&
  ((earliest_expiry - $(date +%s) < PROFILE_RESIGN_HOURS * 3600)); then
  FORCE_RESIGN=1
fi

if [[ "$DRY_RUN" == "1" ]]; then
  echo "app:    $APP_PATH"
  if [[ -n "$previous_profiles" ]]; then
    profile_report "$previous_profiles"
  else
    echo "profile: no existing build to read"
  fi
  if [[ "$FORCE_RESIGN" == "1" ]]; then
    echo "re-sign: nearest profile is within ${PROFILE_RESIGN_HOURS}h; a real run rebuilds from clean"
  fi
  echo "dry run: no build or install performed"
  exit 0
fi

tree_state() {
  # The commit plus the exact working-tree status: any edit during the build changes this.
  git -C "$BUILD_ROOT" rev-parse HEAD
  git -C "$BUILD_ROOT" status --porcelain
}

build_stamp() {
  local dirty=""
  if [[ -n "$(git -C "$BUILD_ROOT" status --porcelain)" ]]; then
    dirty="-dirty"
  fi
  printf '%s-%s%s' "$(date -u +%Y%m%dT%H%M%SZ)" \
    "$(git -C "$BUILD_ROOT" rev-parse --short HEAD)" "$dirty"
}

# The watch stamp identifies the watch code, not the moment of the build. A phone-only rebuild
# must produce the same watch bundle: any difference makes iOS push a new copy to the watch,
# which replaces the app and takes its HealthKit authorisation with it.
watch_stamp() {
  # Content identity of the watch inputs only. An iPhone-only edit must not change it.
  "$BUILD_ROOT/scripts/watch-build-identity.sh" "$BUILD_ROOT" "$CONFIGURATION"
}

if [[ "$BUILD" == "1" ]]; then
  STAMP="$(build_stamp)"
  WATCH_STAMP="$(watch_stamp)"
  STATE_BEFORE="$(tree_state)"
  # The watch app version changes only when watch sources change, so a phone-only rebuild keeps
  # the wrist copy current and leaves its HealthKit authorisation alone.
  WATCH_BUILD_NUMBER="$(scripts/watch-build-number.sh "$BUILD_ROOT")"
  BUILD_SETTINGS=("STRENGTH_BUILD_STAMP=$STAMP" "STRENGTH_WATCH_STAMP=$WATCH_STAMP"
    "CURRENT_PROJECT_VERSION=$WATCH_BUILD_NUMBER")
  if [[ "$CONFIGURATION" == "Release" ]]; then
    # Make the optimised build explicit rather than relying on an inherited default.
    BUILD_SETTINGS+=(SWIFT_OPTIMIZATION_LEVEL=-O GCC_OPTIMIZATION_LEVEL=3)
  fi
  echo "stamp:  $STAMP"
  echo "watch:  $WATCH_STAMP (embedded)"
  echo "build:  $WATCH_BUILD_NUMBER"
  if [[ -n "$previous_profiles" ]]; then
    profile_report "$previous_profiles"
  fi
  BUILD_ACTIONS=(build)
  if [[ "$FORCE_RESIGN" == "1" ]]; then
    echo "re-sign: nearest profile is within ${PROFILE_RESIGN_HOURS}h, rebuilding from clean"
    BUILD_ACTIONS=(clean build)
  fi
  # Signing uses the login keychain's key, and a background (agent/launchd) session cannot show
  # the keychain prompt. Say that before the build rather than after it fails in CodeSign.
  if [[ "$(launchctl managername 2>/dev/null)" != "Aqua" ]]; then
    echo "note:   this shell is not in the GUI session; if signing fails with" >&2
    echo "        errSecInternalComponent, run again from Terminal.app (see docs/operations/SIGNING.md)." >&2
  fi
  if [[ "$FORCE_RESIGN" == "1" ]]; then
    # Renew the watch profile against the watch itself before the phone build. A watch profile
    # regenerated by an iPhone-only build lists the phone, and the watch rejects it with
    # 0xe8008012 ("This provisioning profile cannot be installed on this device").
    renew_watch="$(watch_udid)"
    if [[ -n "$renew_watch" ]]; then
      echo "re-sign: renewing the watch profile against $renew_watch"
      if ! xcodebuild -project "$BUILD_ROOT/StrengthApp.xcodeproj" -scheme StrengthWatch \
        -configuration "$CONFIGURATION" -destination "id=$renew_watch" \
        -derivedDataPath "$DERIVED_DATA" -allowProvisioningUpdates \
        "${BUILD_SETTINGS[@]}" build >/dev/null 2>&1; then
        echo "warning: the watch-profile renewal build failed; the pre-install check decides" >&2
      fi
    fi
  fi
  echo "building $CONFIGURATION for the device..."
  build_log="$(mktemp "${TMPDIR:-/tmp}/strengthapp-iphone-build.XXXXXX")"
  trap 'rm -f "$build_log"' EXIT
  # -allowProvisioningUpdates lets xcodebuild reissue a development profile from the portal once
  # one lapses or is pruned; without it a plain build fails with "No profiles for ... were found"
  # until Xcode is opened. install-watch.sh already passes the same flag. A clean build is added
  # when the profile is nearly out, because an incremental build can skip signing altogether and
  # ship the old embedded profile unchanged.
  if xcodebuild -project "$BUILD_ROOT/StrengthApp.xcodeproj" -scheme StrengthApp \
    -configuration "$CONFIGURATION" -destination "id=$IPHONE_UDID" \
    -derivedDataPath "$DERIVED_DATA" -allowProvisioningUpdates \
    "${BUILD_SETTINGS[@]}" "${BUILD_ACTIONS[@]}" 2>&1 | tee "$build_log"; then
    rm -f "$build_log"
    trap - EXIT
  else
    build_status=$?
    if grep -Fq 'needs to be unlocked to enable development services' "$build_log"; then
      echo "error: the connected iPhone is locked; unlock it to enable development services, then retry." >&2
    else
      echo "error: the device build failed; for an Xcode account, keychain or profile problem, run" >&2
      echo "       ./scripts/signing-status.sh (see docs/operations/SIGNING.md)." >&2
    fi
    exit "$build_status"
  fi

  if [[ -z "$CLEAN_WORKTREE" ]]; then
    STATE_AFTER="$(tree_state)"
    if [[ "$STATE_BEFORE" != "$STATE_AFTER" ]]; then
      echo "error: the working tree changed while the build ran, so the product may not match" >&2
      echo "       the tree. Re-run the script, or install a committed ref with REF=<sha>." >&2
      exit 1
    fi
  fi
else
  echo "build skipped (BUILD=0)"
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "error: $APP_PATH not found; run without BUILD=0 or set APP_PATH" >&2
  exit 1
fi

if [[ "$BUILD" != "1" ]]; then
  # A skipped build must still be newer than every source file it claims to contain.
  newer=$(find "$BUILD_ROOT/StrengthApp" "$BUILD_ROOT/StrengthCore/Sources" \
    -name '*.swift' -newer "$APP_PATH" -print -quit 2>/dev/null || true)
  if [[ -n "$newer" ]]; then
    echo "error: $APP_PATH is older than $newer" >&2
    echo "       rebuild, or set APP_PATH to a fresh build" >&2
    exit 1
  fi
fi

bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null || true)
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Info.plist" 2>/dev/null || true)
built_stamp=$(/usr/libexec/PlistBuddy -c 'Print :StrengthBuildStamp' "$APP_PATH/Info.plist" 2>/dev/null || true)
if [[ "$BUILD" == "1" && "$built_stamp" != "$STAMP" ]]; then
  echo "error: the product carries stamp '$built_stamp', not '$STAMP'; it was not rebuilt" >&2
  exit 1
fi

# The embedded watch app is built by the same invocation; check it carries the watch stamp so a
# silent stale copy cannot reach the watch through the Watch app's handoff.
watch_stamp_built=$(/usr/libexec/PlistBuddy -c 'Print :StrengthBuildStamp' \
  "$APP_PATH/Watch/StrengthWatch.app/Info.plist" 2>/dev/null || true)
if [[ "$BUILD" == "1" && "$watch_stamp_built" != "$WATCH_STAMP" ]]; then
  echo "error: the embedded watch app carries stamp '${watch_stamp_built:-none}', not" >&2
  echo "       '$WATCH_STAMP'; it was not rebuilt" >&2
  exit 1
fi

echo "app:    $APP_PATH${version:+ ($version)}"
echo "build:  ${built_stamp:-unknown}"
echo "watch:  ${watch_stamp_built:-unknown} (embedded)"

# The profiles this install actually carries, not the ones the previous build had.
profiles_after=""
if [[ -d "$APP_PATH" ]]; then
  profiles_after="$(bundle_profiles "$APP_PATH" | sort -n)"
fi
earliest_after="$(head -n 1 <<<"$profiles_after" | cut -f1)"
if [[ -n "$profiles_after" ]]; then
  profile_report "$profiles_after"
elif [[ "$BUILD" == "1" ]]; then
  echo "profile: unreadable (no embedded.mobileprovision in the built bundle)"
fi

if [[ "$BUILD" == "1" && -n "$earliest_after" ]] &&
  ((earliest_after - $(date +%s) < PROFILE_RESIGN_HOURS * 3600)); then
  if [[ -n "$earliest_expiry" && "$earliest_after" == "$earliest_expiry" ]]; then
    echo "warning: the rebuild kept the profile it already had, so the installed expiry has not" >&2
    echo "         moved. Signing again only reuses a profile that is still valid; a renewed one" >&2
    echo "         comes from the developer portal (a lapsed profile, a device or entitlement" >&2
    echo "         change, the Xcode account settings) and is picked up by the next build." >&2
  else
    echo "warning: the nearest profile still has under ${PROFILE_RESIGN_HOURS}h left." >&2
  fi
fi
if [[ "$BUILD" != "1" && -n "$earliest_after" ]] &&
  ((earliest_after - $(date +%s) < PROFILE_RESIGN_HOURS * 3600)); then
  echo "note:   build skipped, so the profile was not re-signed and its date is unchanged;" >&2
  echo "        re-run without BUILD=0 to rebuild and re-sign." >&2
fi

# --- Watch profile preflight ------------------------------------------------------------------
# The embedded watch app is what devicectl pushes to the wrist; the iPhone's Watch app cannot
# install a personal-team build (see docs/operations/SIGNING.md). A profile regenerated from
# an iPhone-only build lists the phone, not the watch, and the watch rejects it with
# IXUserPresentableErrorDomain 14 / 0xe8008012 ("This provisioning profile cannot be
# installed on this device"). Check before installing rather than on the wrist.
WATCH_PROFILE="$APP_PATH/Watch/StrengthWatch.app/embedded.mobileprovision"
if [[ -f "$WATCH_PROFILE" ]]; then
  watch_expiry="$(profile_expiry "$WATCH_PROFILE")"
  if [[ -n "$watch_expiry" ]] && ((watch_expiry <= $(date +%s))); then
    echo "error: the embedded watch profile has expired; the watch will reject it (0xe8008012)." >&2
    echo "       Renew it against the watch: build StrengthWatch for the watch with" >&2
    echo "       -allowProvisioningUpdates, then rebuild the phone app." >&2
    exit 1
  fi
  watch_device="$(watch_udid)"
  if [[ -z "$watch_device" ]]; then
    echo "note:   no paired Apple Watch found; skipped the watch-profile device check" >&2
  elif ! profile_has_device "$WATCH_PROFILE" "$watch_device"; then
    echo "error: the embedded watch profile does not list the paired watch ($watch_device)." >&2
    echo "       The watch will reject the install (0xe8008012). Renew the profile against the" >&2
    echo "       watch, not the phone: build StrengthWatch for $watch_device with" >&2
    echo "       -allowProvisioningUpdates, then rebuild the phone app and retry." >&2
    exit 1
  else
    echo "watch:  profile includes $watch_device"
  fi
fi

echo "installing..."
xcrun devicectl device install app --device "$IPHONE_UDID" "$APP_PATH"

# Record the commit the installed app came from, so install-phone-and-watch.sh can skip an iPhone
# that is already current. The build stamp is timestamp-commit[-dirty]; only the commit part is
# the state key. A dirty tree is recorded too, but the combined script always reinstalls while the
# tree is dirty so an edit cannot masquerade as the build it was made after.
state_key="${built_stamp#*-}"
if [[ -z "$state_key" || "$state_key" == "$built_stamp" ]]; then
  state_key="$(git -C "$BUILD_ROOT" rev-parse --short HEAD 2>/dev/null || true)"
  if [[ -n "$(git -C "$BUILD_ROOT" status --porcelain 2>/dev/null)" ]]; then
    state_key="${state_key}-dirty"
  fi
fi
if [[ -n "$state_key" ]]; then
  mkdir -p "$PWD/.build"
  printf '%s\n' "$state_key" > "$PWD/.build/installed-iphone.state"
fi

if [[ "$LAUNCH" == "1" ]]; then
  if [[ -z "$bundle_id" ]]; then
    echo "error: cannot read CFBundleIdentifier from $APP_PATH/Info.plist" >&2
    exit 1
  fi
  echo "launching $bundle_id..."
  # A locked phone refuses the launch (SBMainWorkspace "Locked"). The install already succeeded,
  # so that is a warning, not a failed install.
  if ! launch_output=$(xcrun devicectl device process launch --device "$IPHONE_UDID" "$bundle_id" 2>&1); then
    printf '%s\n' "$launch_output" >&2
    if grep -qi 'locked\|unlock' <<<"$launch_output"; then
      echo "warning: installed, but the phone was locked so the app could not be launched." >&2
      echo "         unlock the phone and open StrengthApp." >&2
    else
      echo "warning: installed, but the app could not be launched; open it manually." >&2
    fi
  fi
fi

if [[ -n "$CLEAN_WORKTREE" && "$KEEP_WORKTREE" != "1" ]]; then
  git -C "$REPO_ROOT" worktree remove --force "$CLEAN_WORKTREE" >/dev/null 2>&1 || true
fi

done_profile=""
if [[ -n "$earliest_after" ]]; then
  done_profile=", profile $(date -r "$earliest_after" '+%Y-%m-%d' 2>/dev/null || printf 'unknown') ($(profile_remaining "$earliest_after"))"
fi
echo "done: StrengthApp ${built_stamp:-unknown} is installed on the iPhone${done_profile}"

# Observed on 2026-11-28, reproduced with the watch app fully uninstalled first: after a
# CoreDevice install the iPhone's Watch app can spin and drop back to "Install" for the embedded
# watch app, with no error on either side. The phone bundle itself is fine — the same embedded
# StrengthWatch.app installs in seconds over `devicectl device install app`. The cause, found on
# 2026-12-09, is that the watch refuses free-profile bundles from that handoff at all
# (MIInstallerErrorDomain 111), so on a personal team it never succeeds.
echo
echo "note: this installs the phone through CoreDevice, which can leave the iPhone's Watch app"
echo "      spinning and returning to \"Install\" for the embedded watch app with no error."
echo "      That is the watch handoff, not the bundle: push it directly with"
echo "        ./scripts/install-watch.sh"
echo "      An Xcode Run is not a workaround: it installs version 1 / stamp dev over the"
echo "      scripted build, and the personal-team Watch app refuses the install anyway."
