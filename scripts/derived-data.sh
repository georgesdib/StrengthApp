# Shared derived-data path for every client build in this repository.
#
# Source this from a bash script (after require-xcode-27.3.sh). It resolves the repository root
# from this file's own location, so the exported path does not depend on the caller's working
# directory.
#
# One reused path keeps module and product caches warm between builds and leaves cleanup a single
# target (scripts/clean-build.sh). Do not create per-task variants such as .build/agent-fix,
# .build/DerivedData-live or .build/verify: each one starts cold and multiplies disk use.
#
# Environment override: DERIVED_DATA (CI runners point it at an ephemeral temp directory).
#
# Exports:
#   STRENGTHAPP_ROOT  absolute path to the repository root
#   DERIVED_DATA      absolute path to the derived-data directory

if [[ -z "${STRENGTHAPP_ROOT:-}" ]]; then
  STRENGTHAPP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
DERIVED_DATA="${DERIVED_DATA:-$STRENGTHAPP_ROOT/.build/DerivedData}"
export STRENGTHAPP_ROOT DERIVED_DATA
