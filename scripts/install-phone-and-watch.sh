#!/usr/bin/env bash
# Install the iPhone app, the Apple Watch app, or both, whichever is out of date.
#
# The decision is based on the last successful installs, not on a clock:
#   iPhone  install when the working tree is dirty, the recorded installed commit differs from
#           HEAD, or no install record exists. install-iphone.sh writes
#           .build/installed-iphone.state after a successful install.
#   Watch   install when the watch content identity differs from the identity recorded by the
#           last successful install-watch.sh. That identity deliberately ignores phone-only
#           StrengthCore files, so a phone-only fix does not replace the watch app or clear its
#           Health permission.
#
# Usage:
#   ./scripts/install-phone-and-watch.sh              # install what is out of date
#   ./scripts/install-phone-and-watch.sh --launch     # ... and launch what was installed
#   ./scripts/install-phone-and-watch.sh --force      # reinstall both
#   ./scripts/install-phone-and-watch.sh --dry-run    # print the decision, build nothing
#
# Environment overrides:
#   CONFIGURATION  Release (default) or Debug
#   FORCE=1        same as --force
#   LAUNCH=1       same as --launch
#   DRY_RUN=1      same as --dry-run
set -euo pipefail

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${CONFIGURATION:-Release}"
FORCE="${FORCE:-0}"
LAUNCH="${LAUNCH:-0}"
DRY_RUN="${DRY_RUN:-0}"

for argument in "$@"; do
  case "$argument" in
    --launch) LAUNCH=1 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      awk 'NR > 1 && $0 !~ /^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$argument' (try --help)" >&2
      exit 2
      ;;
  esac
done

# --- Phone decision ---------------------------------------------------------------------------

current_commit="$(git rev-parse --short HEAD)"
current_dirty=""
if [[ -n "$(git status --porcelain)" ]]; then
  current_dirty="-dirty"
fi
current_key="${current_commit}${current_dirty}"
phone_state="$ROOT/.build/installed-iphone.state"

phone_needed=0
if [[ "$FORCE" == "1" ||
      -n "$current_dirty" ||
      ! -f "$phone_state" ||
      "$(cat "$phone_state")" != "$current_key" ]]; then
  phone_needed=1
fi

# --- Watch decision ---------------------------------------------------------------------------

watch_identity="$("$ROOT/scripts/watch-build-identity.sh" "$ROOT" "$CONFIGURATION")"
watch_needed=1
shopt -s nullglob
for state in "$ROOT"/.build/installed-watch-*.stamp; do
  if [[ -f "$state" && "$(cat "$state")" == "$watch_identity" ]]; then
    watch_needed=0
  fi
done
if [[ "$FORCE" == "1" ]]; then
  watch_needed=1
fi

echo "commit: ${current_commit}${current_dirty}"
echo "config: ${CONFIGURATION}"
if [[ "$phone_needed" == "1" ]]; then
  echo "phone:  install"
else
  echo "phone:  current"
fi
if [[ "$watch_needed" == "1" ]]; then
  echo "watch:  install"
else
  echo "watch:  current"
fi

if [[ "$DRY_RUN" == "1" ]]; then
  echo "dry run: no build or install performed"
  exit 0
fi

if [[ "$phone_needed" == "0" && "$watch_needed" == "0" ]]; then
  echo "nothing to install"
  exit 0
fi

# --- Phone ------------------------------------------------------------------------------------

phone_installed=0
if [[ "$phone_needed" == "1" ]]; then
  phone_args=()
  if [[ "$LAUNCH" == "1" ]]; then
    phone_args+=(--launch)
  fi
  # BUILD=1 is explicit: the combined script always builds the app before deciding what to
  # install, so an old .build/device bundle cannot be mistaken for the current commit.
  if ! BUILD=1 CONFIGURATION="$CONFIGURATION" "$ROOT/scripts/install-iphone.sh" ${phone_args[@]+"${phone_args[@]}"}; then
    echo "error: the iPhone install failed" >&2
    exit 1
  fi
  phone_installed=1
fi

# --- Watch ------------------------------------------------------------------------------------

if [[ "$watch_needed" == "1" ]]; then
  watch_build=1
  if [[ "$phone_installed" == "1" ]]; then
    # install-iphone.sh just built the embedded watch app with this identity.
    watch_build=0
  else
    embedded="$ROOT/.build/device/Build/Products/$CONFIGURATION-iphoneos/StrengthApp.app/Watch/StrengthWatch.app"
    embedded_stamp=""
    if [[ -f "$embedded/Info.plist" ]]; then
      embedded_stamp=$(/usr/libexec/PlistBuddy -c 'Print :StrengthBuildStamp' "$embedded/Info.plist" 2>/dev/null || true)
    fi
    if [[ "$embedded_stamp" == "$watch_identity" ]]; then
      watch_build=0
    fi
  fi

  watch_args=()
  if [[ "$LAUNCH" == "1" ]]; then
    watch_args+=(--launch)
  fi
  watch_env=(BUILD="$watch_build" CONFIGURATION="$CONFIGURATION")
  if [[ "$FORCE" == "1" ]]; then
    watch_env+=(FORCE=1)
  fi

  log="$(mktemp)"
  # Stream the watch step instead of buffering it. It builds and installs for minutes, so capturing
  # its output and printing it afterwards made the combined installer look hung exactly when the
  # watch step began. tee keeps the log that the stale-bundle retry below greps, and PIPESTATUS is
  # read first because any other command would reset it.
  set +e
  env "${watch_env[@]}" "$ROOT/scripts/install-watch.sh" ${watch_args[@]+"${watch_args[@]}"} 2>&1 | tee "$log"
  status="${PIPESTATUS[0]}"
  set -e
  if [[ "$status" -ne 0 ]]; then
    # A missing or stale bundle is a reason to build, not a reason to stop. A device failure is
    # not: retrying that with a build would only waste time.
    if [[ "$watch_build" == "0" ]] &&
       grep -q -e 'predates the current watch sources' -e 'StrengthWatch.app not found' "$log"; then
      echo "watch bundle was stale; rebuilding and retrying..." >&2
      if ! env BUILD=1 CONFIGURATION="$CONFIGURATION" FORCE="${FORCE}" \
        "$ROOT/scripts/install-watch.sh" ${watch_args[@]+"${watch_args[@]}"}; then
        rm -f "$log"
        echo "error: the watch install failed" >&2
        exit 1
      fi
    else
      rm -f "$log"
      echo "error: the watch install failed" >&2
      exit 1
    fi
  fi
  rm -f "$log"
else
  echo "watch is current; leaving it installed"
fi

if [[ "$phone_installed" == "1" && "$watch_needed" == "0" ]]; then
  echo "done: iPhone installed; watch left unchanged"
elif [[ "$phone_installed" == "0" && "$watch_needed" == "1" ]]; then
  echo "done: watch installed; iPhone left unchanged"
else
  echo "done: requested installs completed"
fi
