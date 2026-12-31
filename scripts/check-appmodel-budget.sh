#!/usr/bin/env bash
# Ratchet guard for StrengthApp/Core/AppModel.swift (A1c / #22).
#
# Protects the AppModel facade while #22 extracts the offline/sync coordinators. The
# hard budgets are comment/blank-free Swift code lines, @Published declarations and
# func declarations. The guard also fails on an `extension AppModel` outside the
# facade and on objectWillChange.send() calls anywhere in the repository, and reports
# `.shared` references without gating on them.
#
# Counts ignore comments and string literals (line, block, nested block, raw,
# multiline and interpolated strings), so DocC and string data do not spend budget.
# Comments are nested as Swift allows.
#
# Budgets may only decrease in review. Lower the constants in the same change that
# shrinks the file; never raise them.
#
# Usage: scripts/check-appmodel-budget.sh [--root <repo-root>]
# The root defaults to the StrengthApp repository containing this script.
set -euo pipefail

# Pinned 2026-12-19 after #23; lowered after #27, #28, #29, #30, #31 (both slices), the item #34
# loader guards, the #42 poll-cadence extraction, the #54 deep-link extraction, and the #73
# local-state copy helper extraction. Lower only.
CODE_LINE_BUDGET=4303
PUBLISHED_BUDGET=85
FUNC_BUDGET=229

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/.." && pwd)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root)
      if [[ $# -lt 2 ]]; then
        echo "error: --root requires a path" >&2
        exit 2
      fi
      root="$(cd "$2" && pwd)"
      shift 2
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

exec python3 - "$root" "$CODE_LINE_BUDGET" "$PUBLISHED_BUDGET" "$FUNC_BUDGET" <<'PY'
import os
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
code_line_budget = int(sys.argv[2])
published_budget = int(sys.argv[3])
func_budget = int(sys.argv[4])
app_model = root / "StrengthApp" / "Core" / "AppModel.swift"
excluded_dirs = {".git", ".build", "DerivedData", "build", ".swiftpm", "dist", "private", "Pods"}


def skip_block_comment(s, i):
    n = len(s)
    depth = 1
    j = i + 2
    while j < n and depth:
        if s.startswith("/*", j):
            depth += 1
            j += 2
        elif s.startswith("*/", j):
            depth -= 1
            j += 2
        else:
            j += 1
    return j


def skip_string_literal(s, i):
    n = len(s)
    hashes = 0
    j = i
    while j < n and s[j] == "#":
        hashes += 1
        j += 1
    if j >= n or s[j] != '"':
        return i
    multiline = s.startswith('"""', j)
    quote_len = 3 if multiline else 1
    j += quote_len
    closing = '"' * quote_len + "#" * hashes
    while j < n:
        c = s[j]
        if c == "\\":
            k = j + 1
            if hashes:
                if s.startswith("#" * hashes, k):
                    k2 = k + hashes
                    if k2 < n and s[k2] == "(":
                        j = skip_code_to_paren(s, k2 + 1)
                        continue
                    j = k2 + 1
                    continue
                j += 1
                continue
            if k < n and s[k] == "(":
                j = skip_code_to_paren(s, k + 1)
                continue
            j = k + 1
            continue
        if s.startswith(closing, j):
            return j + len(closing)
        if c == "\n" and not multiline:
            return j
        j += 1
    return n


def skip_code_to_paren(s, i):
    n = len(s)
    depth = 1
    while i < n:
        c = s[i]
        if c == "/" and i + 1 < n and s[i + 1] == "/":
            nl = s.find("\n", i + 2)
            i = n if nl == -1 else nl
        elif c == "/" and i + 1 < n and s[i + 1] == "*":
            i = skip_block_comment(s, i)
        elif c == '"':
            i = skip_string_literal(s, i)
        elif c == "#":
            j = i
            while j < n and s[j] == "#":
                j += 1
            if j < n and s[j] == '"':
                i = skip_string_literal(s, i)
            else:
                i += 1
        elif c == "(":
            depth += 1
            i += 1
        elif c == ")":
            depth -= 1
            i += 1
            if depth == 0:
                return i
        else:
            i += 1
    return n


def blank(text):
    return "".join("\n" if ch == "\n" else " " for ch in text)


def mask_swift(s):
    n = len(s)
    out = []
    i = 0
    while i < n:
        c = s[i]
        if c == "/" and i + 1 < n and s[i + 1] == "/":
            nl = s.find("\n", i + 2)
            j = n if nl == -1 else nl
            out.append(blank(s[i:j]))
            i = j
        elif c == "/" and i + 1 < n and s[i + 1] == "*":
            j = skip_block_comment(s, i)
            out.append(blank(s[i:j]))
            i = j
        elif c == '"':
            j = skip_string_literal(s, i)
            out.append(blank(s[i:j]))
            i = j
        elif c == "#":
            j = i
            while j < n and s[j] == "#":
                j += 1
            if j < n and s[j] == '"':
                k = skip_string_literal(s, i)
                out.append(blank(s[i:k]))
                i = k
            else:
                out.append(c)
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def swift_files(root):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [name for name in dirnames if name not in excluded_dirs]
        for filename in filenames:
            if filename.endswith(".swift"):
                yield Path(dirpath) / filename


def line_number(text, offset):
    return text.count("\n", 0, offset) + 1


def main():
    if not app_model.is_file():
        print(f"error: {app_model} not found", file=sys.stderr)
        return 2
    try:
        source = app_model.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as error:
        print(f"error: cannot read {app_model}: {error}", file=sys.stderr)
        return 2

    masked = mask_swift(source)
    code_lines = sum(1 for line in masked.splitlines() if line.strip())
    published = len(re.findall(r"@Published\b", masked))
    funcs = len(re.findall(r"\bfunc\b", re.sub(r"\x60[^\x60\n]*\x60", " ", masked)))
    shared = len(re.findall(r"\.shared\b", masked))

    errors = []
    if code_lines > code_line_budget:
        errors.append(f"code lines {code_lines} > budget {code_line_budget}")
    if published > published_budget:
        errors.append(f"@Published declarations {published} > budget {published_budget}")
    if funcs > func_budget:
        errors.append(f"func declarations {funcs} > budget {func_budget}")

    app_model_resolved = app_model.resolve()
    extension_hits = []
    send_hits = []
    for path in swift_files(root):
        try:
            raw = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if "AppModel" not in raw and "objectWillChange" not in raw:
            continue
        file_masked = mask_swift(raw)
        relative = path.relative_to(root)
        for match in re.finditer(r"\bextension\s+AppModel\b", file_masked):
            if path.resolve() != app_model_resolved:
                extension_hits.append(f"{relative}:{line_number(file_masked, match.start())}")
        for match in re.finditer(r"\bobjectWillChange\s*\.\s*send\s*\(", file_masked):
            send_hits.append(f"{relative}:{line_number(file_masked, match.start())}")

    if extension_hits:
        errors.append("extension AppModel outside StrengthApp/Core/AppModel.swift: " + ", ".join(extension_hits))
    if send_hits:
        errors.append("objectWillChange.send() call: " + ", ".join(send_hits))

    print("AppModel.swift structural budgets (A1c, #22)")
    print(f"  code lines: {code_lines} / {code_line_budget}")
    print(f"  @Published: {published} / {published_budget}")
    print(f"  func: {funcs} / {func_budget}")
    print(f"  .shared references: {shared} (informational)")
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        print("hint: AppModel.swift must not grow; lower the budgets in scripts/check-appmodel-budget.sh in the same change that shrinks it.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
