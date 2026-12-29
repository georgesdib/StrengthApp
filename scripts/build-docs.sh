#!/usr/bin/env bash
# Build the StrengthApp Swift API reference with DocC.
#
# Symbol graphs are emitted for StrengthCore, StrengthIntents and StrengthIntelligence,
# converted to one DocC archive per module, merged, and transformed into a static site
# under build/docs/swift-api by default. The portfolio's scripts/build-docs.sh calls this
# script and links its output at dist/swift-api.
#
# Requires Xcode 27.3, which the iOS 27.3 deployment target demands. Set DEVELOPER_DIR
# or let this script find the 27.3 toolchain in the usual locations.
#
# Usage: scripts/build-docs.sh [--output PATH]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CORE="$ROOT/StrengthCore"
DEFAULT_OUTPUT="$ROOT/build/docs/swift-api"
BUILD="$CORE/.build/docc"
LOG="$BUILD/build.log"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<TEXT
Usage: scripts/build-docs.sh [--output PATH]

Build the Swift API reference (StrengthCore, StrengthIntents, StrengthIntelligence)
with DocC. The default output is build/docs/swift-api below this repository.

  -o, --output PATH  Write the static site to PATH.
  -h, --help         Show this help and exit.

The site is served with /swift-api as its hosting base path.
TEXT
}

OUTPUT="$DEFAULT_OUTPUT"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o|--output)
      [[ $# -ge 2 ]] || die "--output needs a path"
      OUTPUT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (usage: $0 [--output PATH])"
      ;;
  esac
done

if [[ "$OUTPUT" != /* ]]; then
  OUTPUT="$ROOT/$OUTPUT"
fi

run_step() {
  local name="$1"; shift
  printf '==> %s\n' "$name"
  if ! "$@" >>"$LOG" 2>&1; then
    printf 'error: %s failed; last lines of %s:\n' "$name" "$LOG" >&2
    tail -20 "$LOG" >&2
    exit 1
  fi
}

# The iOS 27.3 deployment target needs Xcode 27.3; the active toolchain is often older.
find_developer_dir() {
  local candidate version
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    printf '%s' "$DEVELOPER_DIR"
    return 0
  fi
  # Capture the version instead of piping into grep -q: under pipefail grep's
  # early exit can raise SIGPIPE and make the test fail despite a match.
  for candidate in /Applications/Xcode.app "$HOME/Downloads/Xcode.app" "$HOME/Downloads/Xcode-beta.app"; do
    [[ -x "$candidate/Contents/Developer/usr/bin/xcodebuild" ]] || continue
    version="$("$candidate/Contents/Developer/usr/bin/xcodebuild" -version 2>/dev/null | head -1 || true)"
    if [[ "$version" == "Xcode 27.3" ]]; then
      printf '%s' "$candidate/Contents/Developer"
      return 0
    fi
  done
  return 1
}

DEVELOPER_DIR="$(find_developer_dir)" ||
  die "Xcode 27.3 not found; set DEVELOPER_DIR to that Xcode's Contents/Developer"
source "$SCRIPT_DIR/require-xcode-27.3.sh"
export DEVELOPER_DIR

printf '==> toolchain: %s (%s)\n' "$DEVELOPER_DIR" \
  "$("$DEVELOPER_DIR/usr/bin/xcodebuild" -version 2>/dev/null | head -1)"

mkdir -p "$BUILD" "$(dirname "$OUTPUT")"
: >"$LOG"

# DocC needs symbol graphs, not just catalogs, because the articles link symbols.
# Each module converts against only its own graph: a shared graph directory puts
# every module into every archive, and 'docc merge' rejects those as overlapping.
rm -rf "$BUILD/symbols" "$BUILD/archives"
mkdir -p "$BUILD/symbols/all" "$BUILD/archives"

cd "$CORE"
build_target() {
  xcodebuild build -quiet \
    -scheme "$1" \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$BUILD/dd" \
    -clonedSourcePackagesDirPath "$BUILD/spm" \
    -packageCachePath "$BUILD/pkgcache" \
    OTHER_SWIFT_FLAGS="\$(inherited) -emit-symbol-graph -emit-symbol-graph-dir $BUILD/symbols/all" \
    CODE_SIGNING_ALLOWED=NO
}

for target in StrengthCore StrengthIntents StrengthIntelligence; do
  graph="$BUILD/symbols/all/$target.symbols.json"
  rm -f "$graph"
  run_step "symbol graph: $target" build_target "$target"
  if [[ ! -f "$graph" ]]; then
    # An up-to-date build compiles nothing, so nothing was emitted. A clean tree
    # forces the compiler to write this module's symbol graph again.
    printf '==> symbol graph: %s (clean rebuild)\n' "$target"
    rm -rf "$BUILD/dd"
    run_step "symbol graph: $target (clean)" build_target "$target"
  fi
  [[ -f "$graph" ]] || die "no symbol graph for $target in $BUILD/symbols/all"

  mkdir -p "$BUILD/symbols/$target"
  cp "$graph" "$BUILD/symbols/$target/"

  run_step "DocC archive: $target" \
    xcrun docc convert "Sources/$target/$target.docc" \
      --additional-symbol-graph-dir "$BUILD/symbols/$target" \
      -o "$BUILD/archives/$target.doccarchive"
done

run_step "merge archives" \
  xcrun docc merge \
    "$BUILD/archives/StrengthCore.doccarchive" \
    "$BUILD/archives/StrengthIntents.doccarchive" \
    "$BUILD/archives/StrengthIntelligence.doccarchive" \
    -o "$BUILD/archives/StrengthApp.doccarchive" \
    --synthesized-landing-page-name "StrengthApp Swift API"

rm -rf "$OUTPUT"
# The base path needs its leading slash: without it DocC emits baseUrl="/" on every
# page, the browser then requests /js/... from the server root and renders nothing.
run_step "Swift static site" \
  xcrun docc process-archive transform-for-static-hosting "$BUILD/archives/StrengthApp.doccarchive" \
    --output-path "$OUTPUT" --hosting-base-path /swift-api

# DocC's own root index.html keeps baseUrl="/" and would render blank under /swift-api;
# replace it with a redirect into the documentation root.
cat >"$OUTPUT/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>StrengthApp Swift API</title>
<meta http-equiv="refresh" content="0; url=documentation/"></head>
<body><p><a href="documentation/">StrengthApp Swift API</a></p></body>
</html>
HTML

printf '\nSwift API reference ready:\n'
printf '  %s/index.html\n' "$OUTPUT"
printf '\nServe it from the portfolio:  python3 -m http.server -d dist 8791\n'
