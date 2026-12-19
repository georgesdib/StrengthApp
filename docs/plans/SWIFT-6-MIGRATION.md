# Swift 6 language-mode migration (A1d)

**Status:** complete 2026-12-19; all six Xcode targets and the three SwiftPM targets use Swift 6 language mode. Tracks StrengthApp issue #23.
**Base:** `development` at `e4db153`, Xcode 27.3 (27C47), Swift 6.4.4.
**Scope:** spike and full migration complete. App, watch and tests were migrated ahead of A1c at
the owner's direction; A1c's new coordinator types will be built under Swift 6.

## Implementation progress (2026-12-19)

- **All nine build units are on Swift 6:** StrengthCore, StrengthIntents and StrengthIntelligence
  via per-target `swiftSettings: [.swiftLanguageMode(.v6)]`; StrengthApp, StrengthWatch,
  StrengthAppTests, StrengthAppUITests, StrengthWatchUITests and StrengthWidgets via
  `SWIFT_VERSION = 6.0`.
- AppIntent metadata declarations are `static let`; `Sendable` was added to `IOSSession`, the
  bootstrap/plan/workout models, request and offline-ledger types, execution-event models and
  HealthKit activity models. `IntentDataProviding` and `WatchRelayTransport` now require
  `Sendable`; `AsyncDeadline.run` requires a `Sendable` result and a `@Sendable` operation.
- Additional fixes required once the app/watch/test targets moved:
  - WatchConnectivity delegate payloads are snapshotted as property-list `Data` through
    `WatchPayloadCoding` before hopping to the main actor; the one-shot WCSession reply handler
    crosses in a private `@unchecked Sendable` box.
  - ActivityKit's non-Sendable `Activity` is handed to its async update/end calls through a
    private `LiveActivityHandle` `@unchecked Sendable` box.
  - AppIntent `requestChoice` options are created and consumed in a nonisolated helper that
    returns only the chosen index.
  - Test classes are explicitly `@MainActor` where they touch MainActor APIs, their lifecycle
    overrides are async, and the URLProtocol stub's handler is lock-protected. XCTest targets do
    not use default MainActor isolation.
- Verification: clean `scripts/ci.sh` passed both schemes with warnings-as-errors, 997 tests (4
  known simulator skips, 0 failures), and no compiler warnings.
- Verification covers both scheme builds and the unit-test target; the UI test targets compile
  under Swift 6, but the live UI test suites are not executed by CI because they need a disposable
  server and pairing data.
- No `@preconcurrency` imports, no `nonisolated(unsafe)`, and no suppressed warnings. The migration
  adds two narrow production `@unchecked Sendable` boundary boxes where Apple SDK types lack the
  annotation; existing ones remain to review.
- `scripts/check-swift6-invariants.sh` (wired into `scripts/ci.sh` and self-tested by
  `scripts/test-swift6-invariants.sh`) guards the Swift 6 target settings and the reviewed
  `@unchecked Sendable` allowlist, and rejects any new `@preconcurrency` or `nonisolated(unsafe)`.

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
3. **The isolated app counts were a lower bound.** In the app-only spike the non-AppIntent
   diagnostics were `NetworkMonitor` closure isolation, two HealthKit `isLocked` calls, and six
   intent initializer calls. Once the package modules and app moved together, more surfaced:
   non-Sendable API results returned from main-actor client methods, AppIntents `requestChoice`
   options, Apple's non-Sendable `Activity`, and WatchConnectivity delegate payloads/reply
   handlers. The full migration addresses those with `Sendable` response additions, a nonisolated
   choice helper, the `LiveActivityHandle` box and `WatchPayloadCoding` snapshots.
4. **Tests are mostly annotation work.** The 537 spike warnings were concentrated in test and UI
   test files; the repeated pattern is calling MainActor-isolated XCTest/UI APIs from nonisolated
   test classes or functions. The migration adds explicit `@MainActor` annotations to those
   classes/functions, converts `setUp`/`tearDown` on MainActor test classes to their async forms,
   and leaves XCTest targets without default MainActor isolation. Some classes only surfaced once
   earlier errors were fixed, so the spike counts were also a lower bound for tests.
5. **Isolated-flip caveat.** These counts measure each target alone against existing Swift 5
   dependencies. Once StrengthCore/StrengthIntents publish Swift 6 concurrency annotations, the
   downstream app/watch/widget/test counts shift. The full migration confirmed that: engine/SDK
   boundary errors (WatchConnectivity payload sends, ActivityKit `Activity` sends, AppIntents
   choice options, test lifecycle overrides) appeared only after earlier errors were fixed. Treat
   the table as a lower bound rather than an estimate of total work. There is no SwiftPM test
   target; package changes are validated through the app and watch builds and `StrengthAppTests`.

## Migration order used

1. **StrengthIntelligence** — 0 diagnostics today; safe canary and iOS-only. Flip it first if a
   zero-risk first module is wanted.
2. **StrengthIntents** (2) and **StrengthWidgets** (2) — trivial AppIntent metadata fixes; verify
   the watch scheme for Intents as well as the app scheme.
3. **StrengthCore** — first substantive module; fix the generic/sending and actor-crossing issues
   plus its 6 metadata statics, then rebuild app, watch, widgets and tests to re-measure.
4. **StrengthApp** and **StrengthWatch** — migrated ahead of A1c at the owner's direction. The
   app's diagnostics were mostly AppIntent metadata plus NetworkMonitor/HealthKit/intent
   isolation and API-result Sendability; the watch's were AppIntent metadata plus WatchConnectivity
   delegate payload sends.
5. **StrengthAppTests**, **StrengthAppUITests**, **StrengthWatchUITests** — last, using explicit
   `@MainActor` annotations and async lifecycle overrides; keep CI's warnings-as-errors gate and
   run both schemes.

Keep the existing app/watch isolation settings (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`;
app `SWIFT_APPROACHABLE_CONCURRENCY = YES`). Do not add default MainActor isolation to XCTest
targets. Decide separately whether tests need `SWIFT_APPROACHABLE_CONCURRENCY`; the spike did not
establish a benefit there.

## Follow-ups and residual risks

- Future AppIntent metadata should be confirmed against each protocol requirement and framework
  type before changing it. Do not silence diagnostics with `@preconcurrency` or
  `nonisolated(unsafe)`.
- `AsyncDeadline` now requires a `Sendable` result and a `@Sendable` operation, and
  `WatchToday`'s session/bootstrap crossing relies on the added `Sendable` conformances; new callers
  and new API response types need to keep those guarantees.
- The production `@unchecked Sendable` boundaries now include `ChatToolbox`, `DeepSeekClient`,
  `ToolFailureLog`, `WatchReplyHandler` and `LiveActivityHandle`; the last two exist because the
  current WatchConnectivity and ActivityKit SDK types do not declare `Sendable`. Revisit them if
  Apple adds those annotations, and remove their entries from the guard allowlist when they go.
- Test annotations must respect XCTestCase's nonisolated lifecycle overrides; default MainActor
  isolation is not a shortcut.
- No SwiftPM test target exists, so each package module move must be verified through both app
  and watch schemes (and the full test target).
- This ran ahead of A1c at the owner's direction; A1c's new coordinator types must remain
  Swift-6-ready. The migration is a small-to-medium set of concurrency fixes, not a rewrite.
