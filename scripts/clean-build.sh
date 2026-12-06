#!/usr/bin/env bash
# Remove the shared derived-data directory that scripts/derived-data.sh defines.
#
# Usage:
#   ./scripts/clean-build.sh              # remove .build/DerivedData
#   ./scripts/clean-build.sh --all        # remove the whole gitignored .build/ tree, including
#                                         # legacy per-task build directories
#   ./scripts/clean-build.sh --dry-run    # report the size, remove nothing
#
# Only build output is affected: .build/ is gitignored and holds no source of truth. The next
# build starts cold.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/derived-data.sh"

all=0
dry_run=0
for argument in "$@"; do
  case "$argument" in
    --all) all=1 ;;
    --dry-run) dry_run=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $argument" >&2; exit 2 ;;
  esac
done

if [[ "$all" == "1" ]]; then
  target="$STRENGTHAPP_ROOT/.build"
else
  target="$DERIVED_DATA"
fi

# Never remove anything outside this repository's gitignored .build tree, whatever DERIVED_DATA says.
case "$target" in
  "$STRENGTHAPP_ROOT/.build"|"$STRENGTHAPP_ROOT/.build/"*) ;;
  *)
    echo "error: refusing to remove $target (outside $STRENGTHAPP_ROOT/.build)" >&2
    echo "       override check: pass --all, or unset DERIVED_DATA to use the shared path" >&2
    exit 1
    ;;
esac

if [[ ! -e "$target" ]]; then
  echo "nothing to remove: $target does not exist"
  exit 0
fi

size="$(du -sh "$target" 2>/dev/null | awk '{print $1}')"
if [[ "$dry_run" == "1" ]]; then
  echo "would remove $target ($size)"
  exit 0
fi
rm -rf -- "$target"
echo "removed $target ($size)"
