# Swift 6 language-mode migration (A1d)

**Status:** package modules and StrengthWidgets migrated 2026-12-19; app/watch/tests deferred until after A1c. Tracks StrengthApp issue #23.
**Base:** `development` at `e4db153`, Xcode 27.3 (27C47), Swift 6.4.4.
**Scope:** spike complete; the package modules and widget migration followed the order below. The
app, watch and test targets remain on Swift 5 and are not part of this change.

## Implementation progress (2026-12-19)

- **StrengthCore, StrengthIntents and StrengthIntelligence are on Swift 6** via per-target
  `swiftSettings: [.swiftLanguageMode(.v6)]`. **StrengthWidgets** is on Swift 6 via
  `SWIFT_VERSION = 6.0`.
- The AppIntent metadata declarations that caused most diagnostics are now `static let`.
- Concurrency annotations added where the migration required them: `Sendable` on `IOSSession`,
  the bootstrap/plan/workout models, request and offline-ledger types, execution-event models and
  HealthKit activity models; `IntentDataProviding` and `WatchRelayTransport` now require
  `Sendable`; `AsyncDeadline.run` requires a `Sendable` result and a `@Sendable` operation.
- A few test fakes that conform to the newly Sendable protocols are now `@MainActor`. The test
  targets themselves remain Swift 5.
- Verification: a clean `scripts/ci.sh` run passed both schemes with warnings-as-errors and 997
  tests (4 known simulator skips, 0 failures), with no compiler warnings.
- **Not started:** StrengthApp, StrengthWatch, StrengthAppTests, StrengthAppUITests and
  StrengthWatchUITests. The issue's after-A1c sequencing still applies. Re-run the diagnostic
  matrix for those targets when they start; the isolated-flip counts below predate the new
  StrengthCore/StrengthIntents concurrency annotations.

## Method

Each target or SwiftPM module was flipped to Swift 6 language mode alone in a disposable
worktree while its dependencies stayed at Swift 5:

- Xcode targets: `SWIFT_VERSION = 6.0` on that target only.
- SwiftPM: `.swiftLanguageMode(.v6)` in `swiftSettings` on that target only. This works with
  `swift-tools-version: 6.0`; the package-level `swiftLanguageModes: [.v5]` default can stay while
  modules move one at a time.
- Builds used `xcodebuild` against a generic iOS Simulator for the app/package/widget modules,
  the watchOS Simulator for watch modules, and `build-for-testing` for the test targets. Warnings
  were not promoted to errors during the spike, so the counts below include both errors and
  warnings; CI's `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES` makes the warnings fail as well.
- Counts are unique `file:line` diagnostics per target/platform, not raw compiler repeats.

## Diagnostic counts

| Target/module | Platform | Errors | Warnings | Files affected | Main diagnostics |
|---|---|---:|---:|---:|---|
| StrengthCore | iOS Simulator | 14 | 0 | 4 | 6 AppIntent metadata statics; 4 `AsyncDeadline` Sendable generics; 3 `WatchToday` actor-crossing; 1 `PlansStateResponse.none` |
| StrengthCore | watchOS Simulator | 5 | 0 | 1 | `AsyncDeadline` Sendable generics (adds one line beyond the iOS set) |
| StrengthIntents | iOS + watchOS | 2 | 0 | 1 | `ExerciseEntity` AppIntent metadata statics |
| StrengthIntelligence | iOS Simulator | 0 | 0 | 0 | Already clean |
| StrengthWidgets | iOS Simulator | 2 | 0 | 1 | `RestControl` AppIntent metadata statics |
| StrengthApp | iOS Simulator | 88 | 0 | 9 | 77 AppIntent metadata statics; 6 Intent initializer actor calls; 5 NetworkMonitor/HealthKit actor-isolation errors |
| StrengthWatch | watchOS Simulator | 21 | 0 | 2 | All AppIntent metadata statics |
| StrengthAppTests | iOS Simulator | 2 | 106 | 11 | Missing explicit `@MainActor` on test classes/functions that touch MainActor APIs; two static-state errors |
| StrengthAppUITests | iOS Simulator | 1 | 360 | 1 | UI-test class not `@MainActor` |
| StrengthWatchUITests | watchOS Simulator | 0 | 71 | 1 | UI-test class not `@MainActor` |

Combined unique production diagnostics: **128 errors across 17 files**. Combined test
diagnostics: **3 errors and 537 warnings across 13 files**. The warning counts are real work:
CI treats them as failures.

`StrengthAppUITests` was re-run after adding `@MainActor` to its single test class: all 361
diagnostics disappeared and the test build succeeded. An experiment setting
`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on `StrengthAppTests` was much worse (249 errors in
62 files, mostly XCTestCase initializer/setUp/tearDown isolation mismatches) and should not be
used for XCTest targets.

## What the diagnostics mean

1. **AppIntents metadata dominates production diagnostics.** 108 of the 128 production errors
   are `static var` AppIntent metadata (`title`, `description`, `openAppWhenRun`,
   `typeDisplayRepresentation`, `caseDisplayRepresentations`, `isDiscoverable`,
   `suggestedWorkouts`) reported as nonisolated global shared mutable state. Most should be
   mechanical `static let` changes, provided each protocol requirement and metadata type is
   Sendable. Verify each AppIntent conformance rather than assuming all can be `let`.
2. **StrengthCore has the substantive fixes.** `Watch/AsyncDeadline.swift` needs a Sendable/sending
   design for its generic result; `Watch/WatchToday.swift` sends `IOSSession` across actors and
   returns a non-Sendable `BootstrapResponse`; `Models/Phase2Models.swift`'s `PlansStateResponse.none`
   sits on a non-Sendable type. Those are the changes most likely to alter public concurrency
   annotations in StrengthCore, so re-run every dependent target after Core moves.
3. **The app's remaining errors are small and isolated.** Outside AppIntent metadata they are
   `NetworkMonitor.swift` closure isolation (static signature helper, main-actor `lastSignature`),
   two HealthKit `isLocked` calls from nonisolated synchronous contexts, and six MainActor
   initializer calls in the intent files. No errors surfaced in the WatchConnectivity or HealthKit
   delegate bridges that carry non-Sendable payloads into `Task { @MainActor in ... }`; the app and
   watch targets already have MainActor default isolation and the app has approachable concurrency.
   That was the expected hard area and it did not materialize in this configuration.
4. **Tests are mostly annotation work.** The 537 warnings are concentrated in 11 app-test files,
   `StrengthAppUITests.swift`, and `WatchSmokeTests.swift`; the repeated pattern is calling
   MainActor-isolated XCTest/UI APIs from nonisolated test classes or functions. Add explicit
   `@MainActor` annotations to those classes/functions. Do not default-isolate XCTest targets.
   Tests with XCTestCase lifecycle overrides need method/helper-level annotations where a
   class-level annotation conflicts with the nonisolated override.
5. **Isolated-flip caveat.** These counts measure each target alone against existing Swift 5
   dependencies. Once StrengthCore/StrengthIntents publish Swift 6 concurrency annotations, the
   downstream app/watch/widget/test counts can shift. Re-run the matrix in the same order after
   each module change. There is no SwiftPM test target; package changes are validated through the
   app and watch builds and `StrengthAppTests`.

## Proposed migration order

1. **StrengthIntelligence** — 0 diagnostics today; safe canary and iOS-only. Flip it first if a
   zero-risk first module is wanted.
2. **StrengthIntents** (2) and **StrengthWidgets** (2) — trivial AppIntent metadata fixes; verify
   the watch scheme for Intents as well as the app scheme.
3. **StrengthCore** — first substantive module; fix the generic/sending and actor-crossing issues
   plus its 6 metadata statics, then rebuild app, watch, widgets and tests to re-measure.
4. **StrengthApp** and **StrengthWatch** — after A1c's AppModel decomposition. The app's 77
   AppIntent metadata errors plus five actor-isolation errors and the watch's 21 metadata errors
   should be mostly mechanical; keep the new coordinator types Swift-6-ready while A1c runs.
5. **StrengthAppTests**, **StrengthAppUITests**, **StrengthWatchUITests** — last, using explicit
   `@MainActor` annotations; keep CI's warnings-as-errors gate and run both schemes.

Keep the existing app/watch isolation settings (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`;
app `SWIFT_APPROACHABLE_CONCURRENCY = YES`). Do not add default MainActor isolation to XCTest
targets. Decide separately whether tests need `SWIFT_APPROACHABLE_CONCURRENCY`; the spike did not
establish a benefit there.

## Known blockers and risks

- AppIntent metadata may not all be convertible to `static let`; confirm each protocol
  requirement and framework type before changing it. Do not silence with `@preconcurrency` or
  `nonisolated(unsafe)`.
- `AsyncDeadline`'s generic API and `WatchToday`'s `IOSSession`/`BootstrapResponse` crossing need
  deliberate Sendable/actor-isolation decisions; they can ripple into callers in the app/watch
  targets.
- The 3 production `@unchecked Sendable` classes (`ChatToolbox`, `DeepSeekClient`,
  `ToolFailureLog`) should be reviewed while touching concurrency. The spike did not treat them
  as blockers.
- Test annotations must respect XCTestCase's nonisolated lifecycle overrides; default MainActor
  isolation is not a shortcut.
- No SwiftPM test target exists, so each package module move must be verified through both app
  and watch schemes (and the full test target).
- Run the implementation after A1c's decomposition as the issue requests; do not mix it with
  coordinator refactors. The isolated counts suggest a small-to-medium migration, not a rewrite,
  but re-measure after Core because its public annotations are the shared contract.
