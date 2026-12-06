#!/usr/bin/env bash
# Diagnose and repair the iPhone -> Watch app companion link.
#
# The iPhone's Watch app installs and registers the watch app only when the watch app embedded in
# the installed phone bundle is strictly newer than the one on the wrist, or when the wrist copy
# is absent. A devicectl install bypasses that registry, so the app can sit on the wrist while the
# Watch app shows "not installed" and never offers an update. An Xcode Run is worse: it builds
# with the project defaults (CFBundleVersion 1, stamp dev), a downgrade the registry ignores.
#
# Usage:
#   scripts/repair-watch-link.sh        # diagnose; print the exact next action
#   scripts/repair-watch-link.sh --uninstall-watch-app
#                                       # remove the wrist copy so the companion can perform a
#                                       # first install; asks for confirmation
#   scripts/repair-watch-link.sh --uninstall-watch-app --yes
#                                       # same without the prompt (unattended)
#
# Environment overrides: IPHONE_UDID, WATCH_UDID (both resolved from devicectl by default).
#
# Exit codes: 0 = the companion has a first install or a version delta to apply; 1 = no version
# delta; 2 = the phone bundle is behind the watch; 3 = a device or app could not be resolved.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/require-xcode-27.3.sh"

PHONE_BUNDLE="com.georgesdibpersonalteam.StrengthApp"
WATCH_BUNDLE="$PHONE_BUNDLE.watchkitapp"

UNINSTALL=0
ASSUME_YES=0
for argument in "$@"; do
  case "$argument" in
    --uninstall-watch-app) UNINSTALL=1 ;;
    --yes) ASSUME_YES=1 ;;
    -h | --help)
      awk 'NR > 1 && $0 !~ /^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$argument' (try --help)" >&2
      exit 2
      ;;
  esac
done

resolve_device() {
  # Hardware UDID of the paired physical device whose productType starts with the given prefix.
  local prefix="$1" list
  list=$(mktemp) || return 0
  if ! xcrun devicectl list devices --json-output "$list" >/dev/null 2>&1; then
    rm -f "$list"
    return 0
  fi
  python3 - "$list" "$prefix" <<'PY'
import json
import sys

devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
for device in devices:
    properties = device.get("properties") or {}
    hardware = properties.get("hardware") or device.get("hardwareProperties") or {}
    connection = properties.get("connection") or device.get("connectionProperties") or {}
    if not str(hardware.get("productType", "")).startswith(sys.argv[2]):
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

installed_version() {
  # CFBundleVersion of an installed app, or nothing when it is not installed on that device.
  local device="$1" bundle="$2" list
  list=$(mktemp) || return 0
  if ! xcrun devicectl device info apps --device "$device" --json-output "$list" >/dev/null 2>&1; then
    rm -f "$list"
    return 0
  fi
  python3 - "$list" "$bundle" <<'PY'
import json
import sys

apps = json.load(open(sys.argv[1])).get("result", {}).get("apps", [])
for app in apps:
    if app.get("bundleIdentifier") == sys.argv[2]:
        print(app.get("bundleVersion") or app.get("version") or "")
        break
PY
  rm -f "$list"
}

version_relation() {
  # newer / equal / older for two CFBundleVersion strings, printed as one word.
  python3 - "$1" "$2" <<'PY'
import sys

def key(value):
    parts = []
    for piece in str(value).split("."):
        try:
            parts.append(int(piece))
        except ValueError:
            parts.append(0)
    return parts

left, right = key(sys.argv[1]), key(sys.argv[2])
width = max(len(left), len(right))
left += [0] * (width - len(left))
right += [0] * (width - len(right))
print("newer" if left > right else "older" if left < right else "equal")
PY
}

PHONE_UDID="${IPHONE_UDID:-$(resolve_device iPhone)}"
WATCH_UDID="${WATCH_UDID:-$(resolve_device Watch)}"
if [[ -z "$PHONE_UDID" ]]; then
  echo "error: no paired physical iPhone found; connect it, unlock it and trust this Mac" >&2
  exit 3
fi
if [[ -z "$WATCH_UDID" ]]; then
  echo "error: no paired Apple Watch found; it must be paired with this Mac to inspect installs" >&2
  exit 3
fi

phone_version="$(installed_version "$PHONE_UDID" "$PHONE_BUNDLE")"
watch_version="$(installed_version "$WATCH_UDID" "$WATCH_BUNDLE")"

echo "iphone: $PHONE_UDID"
echo "watch:  $WATCH_UDID"
echo "phone app:  ${phone_version:-not installed}"
echo "watch app:  ${watch_version:-not installed}"

if [[ -z "$phone_version" ]]; then
  echo "error: the phone app is not installed; run scripts/install-iphone.sh" >&2
  exit 3
fi

if [[ "$UNINSTALL" == "1" ]]; then
  if [[ -z "$watch_version" ]]; then
    echo "nothing to uninstall: the watch app is not on the wrist"
    exit 0
  fi
  if [[ "$ASSUME_YES" != "1" ]]; then
    if [[ ! -t 0 ]]; then
      echo "error: refusing to uninstall without a terminal; pass --yes to confirm" >&2
      exit 2
    fi
    read -r -p "Remove $WATCH_BUNDLE from the watch? It can clear the stored credential. [y/N] " answer
    case "$answer" in
      y | Y | yes | YES) ;;
      *) echo "cancelled"; exit 0 ;;
    esac
  fi
  xcrun devicectl device uninstall app --device "$WATCH_UDID" "$WATCH_BUNDLE"
  echo
  echo "next: with the watch on the charger, unlocked and near the phone, open the iPhone's Watch"
  echo "      app and tap Install for Strength. A first install needs no version delta and is"
  echo "      what registers the companion."
  exit 0
fi

if [[ -z "$watch_version" ]]; then
  echo
  echo "action: the watch app is absent. With the watch on the charger, unlocked and near the"
  echo "        phone, open the iPhone's Watch app and tap Install. A first install creates the"
  echo "        companion registry entry without needing a version delta."
  exit 0
fi

relation="$(version_relation "$phone_version" "$watch_version")"
case "$relation" in
  newer)
    echo
    echo "action: the phone carries a newer watch app ($phone_version > $watch_version), so the"
    echo "        Watch app has a real update to install. With the watch on the charger and both"
    echo "        unlocked, open the Watch app and install/update Strength; that install also"
    echo "        registers the companion."
    ;;
  older)
    echo
    echo "action: the phone is BEHIND the watch ($phone_version < $watch_version). That is what an"
    echo "        Xcode Run installs (version 1, stamp dev). Run scripts/install-iphone.sh to put"
    echo "        the scripted build on the phone, then install/update from the Watch app."
    exit 2
    ;;
  *)
    echo
    echo "action: no version delta ($phone_version == $watch_version), so the Watch app has nothing"
    echo "        to install and cannot take ownership of a devicectl-installed copy. Either run"
    echo "        scripts/repair-watch-link.sh --uninstall-watch-app and then tap Install in the"
    echo "        Watch app, or install a newer phone bundle first (scripts/install-iphone.sh)."
    exit 1
    ;;
esac
