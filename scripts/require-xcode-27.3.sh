# Shared toolchain guard for client build, test and simulator/device scripts.
# Source this before invoking xcodebuild or xcrun.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if ! DEVELOPER_DIR="$(xcode-select -p 2>/dev/null)"; then
    echo "error: no active Xcode; set DEVELOPER_DIR to Xcode 27.3's Developer directory" >&2
    return 1
  fi
fi

if [[ ! -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
  echo "error: DEVELOPER_DIR does not contain xcodebuild: $DEVELOPER_DIR" >&2
  return 1
fi

if ! xcode_version_output="$("$DEVELOPER_DIR/usr/bin/xcodebuild" -version 2>/dev/null)"; then
  echo "error: could not read the Xcode version under DEVELOPER_DIR: $DEVELOPER_DIR" >&2
  return 1
fi
xcode_version="$(awk 'NR == 1 { print $2 }' <<<"$xcode_version_output")"

if [[ "$xcode_version" != "27.3" ]]; then
  echo "error: Xcode 27.3 is required; found Xcode ${xcode_version:-unknown}. Set DEVELOPER_DIR explicitly." >&2
  return 1
fi

export DEVELOPER_DIR
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
