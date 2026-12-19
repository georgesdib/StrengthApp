#!/usr/bin/env bash
# Regression tests for check-appmodel-budget.sh.
#
# Fixtures cover comment/string masking (nested block comments, raw, multiline
# and interpolated strings), every hard budget, the extension and
# objectWillChange checks, and the non-gating .shared report.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
check="$here/check-appmodel-budget.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

new_root() {
  local root
  root="$(mktemp -d "$tmp/root.XXXXXX")"
  mkdir -p "$root/StrengthApp/Core"
  echo "$root"
}

budget() {
  sed -n "s/^$1=//p" "$check" | head -1
}
code_budget="$(budget CODE_LINE_BUDGET)"
published_budget="$(budget PUBLISHED_BUDGET)"
func_budget="$(budget FUNC_BUDGET)"
if [[ -z "$code_budget" || -z "$published_budget" || -z "$func_budget" ]]; then
  fail "budget constants not found in $check"
fi

# 1. Comments, doc comments, strings and string data do not spend budget.
root="$(new_root)"
cat > "$root/StrengthApp/Core/AppModel.swift" <<'SWIFT'
import Foundation

// @Published var notAProperty = 0
/* func notAFunc() {
   objectWillChange.send()
   extension AppModel {}
   /* nested comment with @Published and func */
} */
/// Doc comment: @Published var, func, .shared, objectWillChange.send().
@MainActor
final class AppModel: ObservableObject {
    @Published var one = 0
    @Published private(set) var two = ""
    // "func nope" and ".shared"
    let message = "func notAFunc @Published .shared objectWillChange.send()"
    let interpolated = "value: \(lookup["key"] ?? "") and \(make())"
    let raw = #"raw "quoted" func .shared"#
    let multi = """
    func inside multiline
    @Published var x
    """
    func start() {
        print(message)
    }
}
SWIFT
out="$("$check" --root "$root" 2>&1)" || fail "clean fixture failed: $out"
grep -qF "code lines: 13 / $code_budget" <<<"$out" || fail "code line count did not ignore comments/strings: $out"
grep -qF "@Published: 2 / $published_budget" <<<"$out" || fail "@Published count did not ignore comments/strings: $out"
grep -qF "func: 1 / $func_budget" <<<"$out" || fail "func count did not ignore comments/strings: $out"
grep -qF ".shared references: 0 (informational)" <<<"$out" || fail ".shared in a string was counted: $out"

# 2. extension AppModel is allowed only inside the facade file.
root="$(new_root)"
printf 'struct Thing {}\n' > "$root/StrengthApp/Core/AppModel.swift"
printf 'extension AppModel {}\n' > "$root/StrengthApp/Other.swift"
if out="$("$check" --root "$root" 2>&1)"; then
  fail "extension AppModel outside AppModel.swift was accepted"
fi
grep -qF "extension AppModel outside StrengthApp/Core/AppModel.swift: StrengthApp/Other.swift:1" <<<"$out" || fail "extension violation not reported with location: $out"

root="$(new_root)"
printf 'extension AppModel {}\n' > "$root/StrengthApp/Core/AppModel.swift"
out="$("$check" --root "$root" 2>&1)" || fail "extension AppModel inside the facade file was rejected: $out"
grep -qF "code lines: 1 / $code_budget" <<<"$out" || fail "extension fixture line count wrong: $out"

# 3. objectWillChange.send() fails in AppModel or elsewhere, but not in comments or strings.
root="$(new_root)"
printf 'struct Thing {}\n' > "$root/StrengthApp/Core/AppModel.swift"
printf 'func poke() { objectWillChange.send() }\n' > "$root/StrengthApp/Other.swift"
if out="$("$check" --root "$root" 2>&1)"; then
  fail "objectWillChange.send() outside AppModel.swift was accepted"
fi
grep -qF "objectWillChange.send() call: StrengthApp/Other.swift:1" <<<"$out" || fail "objectWillChange violation not reported with location: $out"

# 4. Each hard budget fails when exceeded.
root="$(new_root)"
{
  for ((i = 1; i <= code_budget + 1; i++)); do
    printf 'let v%d = %d\n' "$i" "$i"
  done
} > "$root/StrengthApp/Core/AppModel.swift"
if out="$("$check" --root "$root" 2>&1)"; then
  fail "code-line budget overrun was accepted"
fi
grep -qF "code lines $((code_budget + 1)) > budget $code_budget" <<<"$out" || fail "code-line budget violation not reported: $out"

root="$(new_root)"
{
  printf 'import Foundation\n'
  for ((i = 1; i <= published_budget + 1; i++)); do
    printf '@Published var p%d = %d\n' "$i" "$i"
  done
} > "$root/StrengthApp/Core/AppModel.swift"
if out="$("$check" --root "$root" 2>&1)"; then
  fail "@Published budget overrun was accepted"
fi
grep -qF "@Published declarations $((published_budget + 1)) > budget $published_budget" <<<"$out" || fail "@Published budget violation not reported: $out"

root="$(new_root)"
{
  for ((i = 1; i <= func_budget + 1; i++)); do
    printf 'func f%d() {}\n' "$i"
  done
} > "$root/StrengthApp/Core/AppModel.swift"
if out="$("$check" --root "$root" 2>&1)"; then
  fail "func budget overrun was accepted"
fi
grep -qF "func declarations $((func_budget + 1)) > budget $func_budget" <<<"$out" || fail "func budget violation not reported: $out"

# 5. .shared references are reported but are not a budget.
root="$(new_root)"
{
  printf 'let one = Foo.shared\n'
  printf 'let two = Foo.shared\n'
} > "$root/StrengthApp/Core/AppModel.swift"
out="$("$check" --root "$root" 2>&1)" || fail ".shared references were made gating: $out"
grep -qF ".shared references: 2 (informational)" <<<"$out" || fail ".shared references not reported: $out"

echo "appmodel budget guard tests passed"
