#!/usr/bin/env bash
# Every client document lives in a shelf directory (docs/README.md "Shelves").
#
# The six shelves are defined in the portfolio docs/DOCUMENTATION.md. A client document at the
# docs root other than the index and the IOS-CLIENT-PLAN compatibility pointer bypasses the
# shelf its reader would look in. Run directly or through scripts/ci.sh.
set -euo pipefail

cd "$(dirname "$0")/.."

allowed='^(docs/(agent|plans|technical|operations|acceptance)/|docs/README\.md$|docs/IOS-CLIENT-PLAN\.md$)'
status=0

while IFS= read -r file; do
  if [[ ! "$file" =~ $allowed ]]; then
    echo "docs taxonomy: $file is not in a shelf directory" >&2
    echo "  allowed: docs/agent/, docs/plans/, docs/technical/, docs/operations/, docs/acceptance/," >&2
    echo "           docs/README.md, docs/IOS-CLIENT-PLAN.md (compatibility pointer)" >&2
    status=1
  fi
done < <(find docs -type f -name '*.md' | sort)

if [ "$status" -eq 0 ]; then
  echo "docs taxonomy: every document is on a shelf"
fi
exit "$status"
