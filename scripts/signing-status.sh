#!/usr/bin/env bash
# Can this Mac sign and install a StrengthApp device build? Prints each gate and its fix.
#
# A personal team issues seven-day development profiles. They are reissued by a device build that
# runs with -allowProvisioningUpdates while Xcode is signed in, so the weekly loss is one of three
# gates: the Xcode account, the login keychain (or the session allowed to use it), or a lapsed
# profile. This names the failing gate instead of leaving it to a five-minute xcodebuild failure.
#
# Usage: scripts/signing-status.sh
set -uo pipefail

PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
WINDOW_HOURS=48
now=$(date +%s)
problems=""

problem() { problems+="  - $1"$'\n'; }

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

remaining() {
  # "6d 3h left" / "expired 2d ago" for an epoch.
  local diff
  diff=$(($1 - now))
  if ((diff <= 0)); then
    diff=$((-diff))
    printf 'expired %dd %dh ago' "$((diff / 86400))" "$(((diff % 86400) / 3600))"
  elif ((diff >= 86400)); then
    printf '%dd %dh left' "$((diff / 86400))" "$(((diff % 86400) / 3600))"
  else
    printf '%dh %dm left' "$((diff / 3600))" "$(((diff % 3600) / 60))"
  fi
}

# --- Session -----------------------------------------------------------------------------------
# A background (launchd/agent) session has no way to show the keychain prompt, so codesign can be
# refused the signing key even when the GUI is signed in and the keychain is unlocked.

session=$(launchctl managername 2>/dev/null || echo unknown)
echo "session:  $session"
if [[ "$session" != "Aqua" ]]; then
  echo "          not the GUI session; a keychain prompt cannot appear here"
fi

# --- Xcode account -----------------------------------------------------------------------------

accounts=$(defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null |
  grep -c 'identifier = ' || true)
accounts=${accounts:-0}
if ((accounts > 0)); then
  echo "account:  signed in ($accounts Apple ID)"
else
  echo "account:  none"
  echo "          the portal cannot issue a new profile; add one in Xcode -> Settings -> Accounts"
fi

# --- Signing identity and keychain -------------------------------------------------------------

identity=$(security find-identity -v -p codesigning 2>/dev/null |
  grep 'Apple Development' | head -1 || true)
identity_hash=$(awk '{print $2}' <<<"$identity")
identity_name=$(sed -E 's/.*"(.*)".*/\1/' <<<"$identity")
if [[ -z "$identity_hash" ]]; then
  echo "identity: none"
  echo "          create one: Xcode -> Settings -> Accounts -> Manage Certificates -> + Apple Development"
  key="blocked"
  problem "there is no Apple Development signing identity on this Mac"
else
  echo "identity: $identity_name"
  probe=$(mktemp) || probe=""
  if [[ -n "$probe" ]] && cp /bin/echo "$probe" 2>/dev/null; then
    if err=$(codesign --force --sign "$identity_hash" --timestamp=none "$probe" 2>&1); then
      key="usable"
      echo "keychain: usable"
    else
      key="blocked"
      reason=$(tail -1 <<<"$err" | sed 's/.*: //')
      echo "keychain: blocked: ${reason:-unknown}"
    fi
    rm -f "$probe"
  else
    key="blocked"
    echo "keychain: untested (cannot create a probe file)"
  fi
  if [[ "$key" != "usable" ]]; then
    if [[ "$session" != "Aqua" ]]; then
      problem "this process cannot use the signing key from a \"$session\" session; run the build from Terminal.app (and unlock the login keychain)"
    else
      problem "the login keychain refused the signing key; unlock it in Keychain Access, approve the prompt with Always Allow, and retry"
    fi
  fi
fi

# --- Embedded profiles -------------------------------------------------------------------------

profile_list=""
if [[ -d "$PROFILE_DIR" ]]; then
  while IFS= read -r path; do
    raw=$(security cms -D -i "$path" 2>/dev/null |
      plutil -extract ExpirationDate raw -o - - 2>/dev/null) || continue
    expiry=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$raw" +%s 2>/dev/null) || continue
    name=$(security cms -D -i "$path" 2>/dev/null |
      plutil -extract Name raw -o - - 2>/dev/null) || continue
    profile_list+="$expiry"$'\t'"$name"$'\n'
  done < <(find "$PROFILE_DIR" -name '*.mobileprovision' -type f 2>/dev/null)
fi

phone_ok=0
watch_ok=0
widgets_ok=0
nearest=""
echo "profiles:"
if [[ -z "$profile_list" ]]; then
  echo "  none in $PROFILE_DIR"
else
  while IFS=$'\t' read -r expiry name; do
    [[ -n "$expiry" ]] || continue
    valid=0
    ((expiry > now)) && valid=1
    if ((valid)); then status="valid"; else status="expired"; fi
    if ((expiry - now < WINDOW_HOURS * 3600)); then status+="*"; fi
    printf '  %-8s %s (%s) %s\n' "$status" \
      "$(date -r "$expiry" '+%Y-%m-%d %H:%M' 2>/dev/null || printf 'unknown')" \
      "$(remaining "$expiry")" "${name##*: }"
    if ((valid)); then
      case "$name" in
        *.widgets) widgets_ok=1 ;;
        *.watchkitapp) watch_ok=1 ;;
        *.StrengthApp) phone_ok=1 ;;
      esac
    fi
    if [[ -z "$nearest" ]] || ((expiry < nearest)); then
      nearest=$expiry
    fi
  done < <(printf '%s' "$profile_list" | sort -n)
fi
echo "  (* expires within ${WINDOW_HOURS}h)"

if ((accounts > 0)); then
  if ((phone_ok && watch_ok && widgets_ok)); then
    echo "renewal:  automatic while Xcode stays signed in"
  else
    echo "renewal:  the next -allowProvisioningUpdates build reissues the missing profile"
  fi
elif ((phone_ok && watch_ok && widgets_ok)); then
  echo "renewal:  NONE; every profile must be reissued when one lapses"
  problem "Xcode has no Apple ID, so the app/watch/widget profiles cannot be renewed; sign in before $(date -r "$nearest" '+%Y-%m-%d %H:%M' 2>/dev/null || printf 'expiry')"
fi

# --- Watch profile binding ---------------------------------------------------------------------
# A watch profile regenerated from an iPhone-only build lists the phone, not the watch, and the
# watch rejects it with 0xe8008012. Surface that here, before an install fails on the wrist.
watch_device=$(watch_udid 2>/dev/null || true)
if [[ -n "$watch_device" ]]; then
  watch_profile=""
  while IFS= read -r candidate; do
    name=$(security cms -D -i "$candidate" 2>/dev/null |
      plutil -extract Name raw -o - - 2>/dev/null) || continue
    if [[ "$name" == *.watchkitapp ]]; then
      watch_profile="$candidate"
      break
    fi
  done < <(find "$PROFILE_DIR" -name '*.mobileprovision' -type f 2>/dev/null)
  if [[ -n "$watch_profile" ]]; then
    if security cms -D -i "$watch_profile" 2>/dev/null |
      plutil -extract ProvisionedDevices json -o - - 2>/dev/null |
      grep -qF "$watch_device"; then
      echo "watch:    profile includes $watch_device"
    else
      echo "watch:    profile does NOT include $watch_device (the watch will reject it)"
      problem "the watch profile is bound to another device; rebuild StrengthWatch for the watch with -allowProvisioningUpdates"
    fi
  fi
else
  echo "watch:    not paired with this Mac; profile binding not checked"
fi

# --- Verdict -----------------------------------------------------------------------------------

echo
if ((accounts == 0)) && ((phone_ok && watch_ok && widgets_ok)); then
  echo "verdict:  READY until the nearest profile lapses"
  echo "          sign in to Xcode before then; see docs/operations/SIGNING.md"
  exit 0
fi
if [[ -n "$problems" ]]; then
  echo "verdict:  NOT READY"
  printf '%s' "$problems"
  echo "          see docs/operations/SIGNING.md"
  exit 1
fi
echo "verdict:  READY"
echo "          build with -allowProvisioningUpdates to renew lapsed profiles; see docs/operations/SIGNING.md"
exit 0
