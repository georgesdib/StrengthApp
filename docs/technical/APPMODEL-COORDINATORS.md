# AppModel coordinator extraction — decision record

**Status:** accepted 2026-12-19 for the A1c decomposition ([#22](https://github.com/georgesdib/StrengthApp/issues/22), [#26](https://github.com/georgesdib/StrengthApp/issues/26)).
**Scope:** the revived offline/sync/watch-handoff/credential extraction from
`StrengthApp/Core/AppModel.swift`. Swift 6 (A1d), versioning (A1e), device targeting (A1a) and the
README/plan truth pass (A1b) remain outside it.
**Owner:** this client-owned record lives here; shared plans and contracts stay canonical in the
[iOS client plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md)
and the [iOS/watch contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-WATCH-CONTRACT.md).

This record fixes three contracts for the extraction slices: which views observe coordinator-owned
state, who owns the iPhone's offline capture store, and the actor isolation of the new coordinator
types. It changes no server contract, capture file format or replay rule.

## Observation

**Decision.**

1. Every `@Published` stored property has one owner: `AppModel` while it still lives there, or
   exactly one extracted coordinator. A moved property is deleted from `AppModel` in the same
   slice; it is never mirrored there. `AppModel` remains the `ObservableObject` for its own state.
2. A coordinator is `@MainActor final class ...: ObservableObject` in the app target. `AppModel`
   owns the instance and exposes it as an immutable dependency.
3. A SwiftUI view that renders a coordinator's state observes that coordinator directly through a
   nested `@ObservedObject`, obtaining the shared instance from `AppModel` in its initializer. The
   established pattern is `WatchSettingsSection`'s `model.watchPairing`. The view must observe
   every coordinator whose state feeds a value it renders; reading a coordinator-backed value
   through an `AppModel` facade does not make the view update.
4. `AppModel` may keep read-only computed facades and forwarding action methods for callers that do
   not observe: App Intents, services and tests. They compute from the coordinator and are not
   stored or published duplicates.
5. `AppModel` does not re-publish coordinator changes and no manual `objectWillChange.send()` is
   added; the #25 budget guard rejects calls. `@EnvironmentObject` is not used (zero sites today);
   keep explicit injection. Coordinators are created by `AppModel`, not `.shared` singletons.
6. The credential pilot (#27) moves behavior. If it moves no published property, no view changes
   for observation; any slice that moves a published property updates its readers in the same
   change. **As landed in #27:** `CredentialCoordinator` owns credential revocation, explicit and
   401 forget/restore ordering and journal preservation, holds no `@Published` state, and no view
   changed. `AppModel` remains the `ObservableObject` and state owner, exposing
   `CredentialCoordinatorHosting` and `CredentialCaptureBridging` to the coordinator; tests keep
   observing the `AppModel` facade.

**Slice application.** #28 moves the offline capture/recovery state and its direct readers:
`TodayView`, `ActiveWorkoutView`, `ExerciseWorkoutView`, `SettingsView` and
`PrescriptionPreviewView` observe the offline coordinator directly. They keep observing `AppModel`
for AppModel-owned state (for example `isSaving`). `SiriWriteIntents` and `WorkoutWriteIntents`
read the facade at call time and do not observe. Each later slice adds direct observation for the
coordinator-owned properties it moves.

**As landed in #28:** `OfflineCaptureCoordinator` owns the `OfflineCaptureStore`, loads it
synchronously in its initializer, and owns the ten capture-backed `@Published` properties
(`offlineCapture`, `offlineRecoveryError`, `offlineStorageLocked`, `offlinePersistenceError`,
`offlineTelemetryError`, `offlineRecoveryConflict`, `isOffline`, `isSyncingOffline`,
`offlineSyncError`, `pendingSetCorrections`). `AppModel` retains workout/plan/journal/drain state,
supplies `OfflineCaptureCoordinatorHosting`, and keeps read-only computed facades;
`credentials.capture` now points at the capture coordinator. Direct observation was added to the
five named views and `RootView`; the two intent files use the facades.

**As landed in #29:** `PendingMutationCoordinator` owns the pending-mutation journal mirror and
mutation presentation state (`mutationError`, `mutationFailureAmbiguous`, `pendingMutations`,
`executionChangeRejection`, `recoveryMessage`, `isRecovering`), the journal replay/retry loop and
the local-first queue entry points. `AppModel` keeps the active workout, execution view,
`recoveryIssue`, the `isSaving` lock with its `didSet` drain trigger, the session-reducer adapter
and the drain scheduling, and supplies `PendingMutationCoordinatorHosting`. `TodayView`,
`ActiveWorkoutView`, `ExerciseWorkoutView` and `PrescriptionPreviewView` observe `model.mutations`
directly; intents and tests use the read-only AppModel facades.

**Exercise setup notes (2026-12-20).** `PendingMutationCoordinator` also owns the published
`exerciseNotes` map, the `exerciseNote(for:)` / `refreshExerciseNotes()` readers and the
`saveExerciseNote(exerciseId:note:)` local-first action. Views that show notes observe
`model.mutations` directly; `AppModel` gains no note state or methods, preserving the facade
budget. Acknowledged notes are cached by `ExerciseNoteCache` beside the reference bundle, while
pending writes use the mutation journal's `exerciseNote` kind and are independent of the workout
capture store.

**As landed in #30:** `WatchHandoffCoordinator` owns the durable watch handoff receiver and
per-kind hold paths, outbox provenance/attempt marking, revoked-watch quarantine, watch status
reconciliation, pending-device reporting and execution push. It holds no `OfflineCaptureStore`,
owns no `@Published` property and is not observed by a view; `AppModel` keeps the active workout,
plan, exercise, health and session state, supplies `WatchHandoffCoordinatorHosting`, and forwards
its watch callbacks and push call sites to `AppModel.watchHandoff`. The decision lock's
reload-before-decide helpers remain on `OfflineCaptureCoordinator`.

**As landed in #31 replay slice:** `OfflineReplayCoordinator` owns per-operation replay and
failure/conflict semantics (acknowledgement, local set mapping, add-set renumbering, abandon
settlement and execution-change rejection). It holds no `OfflineCaptureStore`, owns no
`@Published` property and is not observed by a view; `AppModel` keeps the workout, execution,
plan and recovery state, supplies `OfflineReplayCoordinatorHosting`, and keeps the drain
loop/scheduling, start binding, retry and discard entry points until the second #31 PR moved them
to `OfflineDrainCoordinator`.

**As landed in #31 drain slice:** `OfflineDrainCoordinator` owns the serialized drain task,
pass ordering, start binding and rejection policy, bounded retry scheduling, queue-room flush and
operation retry/discard actions. It holds no `OfflineCaptureStore`, owns no `@Published`
property and is not observed by a view; it composes `OfflineReplayCoordinator`, owns the drain
and retry task/attempt state, and `AppModel` supplies `OfflineDrainCoordinatorHosting` plus the
forwarding action facades. The `isSaving` `didSet` still triggers `AppModel.drain`.

## Capture-store ownership

**Decision.** The offline capture coordinator (#28) is the sole owner of the `OfflineCaptureStore`
on the `AppModel` side:

1. From #28 it holds the store, performs every load/read/mutation for that graph and owns the
   published capture mirror and capture-backed error/status state. `AppModel`'s `offlineStore`
   property is deleted; the `offlineStore:` initializer parameter stays, is passed to the
   coordinator, and tests keep injecting a temporary store. The coordinator's init loads
   synchronously, preserving `AppModel.init`'s synchronous capture loading.
2. No other coordinator, helper or `AppModel` property holds an `OfflineCaptureStore` or writes the
   capture file. Other coordinators call the capture coordinator's API. The store stays private to
   the coordinator.
3. The #27 credential pilot lands before #28 and must not take the store. Its capture-dependent
   steps (owner stamping, restoring capture-backed surfaces, clearing) use an AppModel-provided
   interface at that slice; #28 rewires them to the capture coordinator. Every slice boundary thus
   has one AppModel-side writer. **As landed in #27:** the coordinator calls `stampCaptureOwner`
   and `restoreOfflineStateFromCapture` through `CredentialCaptureBridging`, implemented by
   `AppModel`; `CredentialCoordinator` holds no `OfflineCaptureStore`. `AppModel`'s own
   pairing/refresh stamping and `adoptCurrentCaptureOwnerIfSettled` stayed direct AppModel calls
   until #28. **As landed in #28:** `OfflineCaptureCoordinator` owns the store and implements
   `CredentialCaptureBridging`; `credentials.capture` points to it, and
   `reloadOfflineCaptureFromStore` / `currentOutboxOperations` are coordinator methods.
4. `WatchHandoffInbox` is the one deliberate exception: it keeps its own store instance and
   appends/acknowledges at the WatchConnectivity boundary because a background wake can arrive
   before an `AppModel` exists (`WatchBackgroundBridge.start`). It never publishes UI state and
   never obtains the coordinator.
5. The file, not the published mirror, is the shared source of truth across that boundary. Any
   `AppModel`-side path that decides from the outbox begins with a fresh store read; the published
   mirror is for UI. The drain's re-read step and the watch-handoff reload-before-decide rule stay.
   `OfflineCaptureStore`'s `NSLock` is per instance, not a file lock, so it is not cross-instance
   serialization: phone capture access is main-actor confined, and the inbox/file reload covers the
   interleaving.
6. Helper locations after each slice:

| Point | AppModel-side store owner | `reloadOfflineCaptureFromStore` | `currentOutboxOperations` |
|---|---|---|---|
| Before #27 | `AppModel` | `AppModel` | `AppModel` |
| After #27 | `AppModel` | `AppModel` | `AppModel` |
| After #28 | `OfflineCaptureCoordinator` | coordinator | coordinator |
| After #29–#31 | `OfflineCaptureCoordinator` | coordinator | coordinator |

   Both helpers move to the coordinator in #28. `AppModel` keeps forwarding wrappers only while
   remaining in-file call sites and tests still use them; each slice removes the wrappers as its
   call sites move. `WatchHandoffInbox` never calls them. Final state: only the capture coordinator
   and the inbox hold a phone-side `OfflineCaptureStore`. **As landed in #27:**
   `CredentialCoordinator` owns credential/forget orchestration; `AppModel` still owns the capture
   store, `reloadOfflineCaptureFromStore` and `currentOutboxOperations`, as the table shows.
**As landed in #28:** `OfflineCaptureCoordinator` is the store owner and helper home;
`AppModel.offlineStore` is deleted and remaining capture mutations use the coordinator's
store-private transaction API until #30–#31 move them. **As landed in #29:** the pending-mutation
coordinator records phone operations through that same transaction API; it holds no
`OfflineCaptureStore` and adds no second store writer. **As landed in #30:**
`WatchHandoffCoordinator` performs every handoff outbox read/write through the capture
coordinator's transaction API and the reload-before-decide seam; it holds no store and adds no
second phone writer. The #31 replay and drain slices use the same seam.

## Swift 6 isolation

**Decision.** New coordinators are explicitly `@MainActor final class ...: ObservableObject` in the
app target, even though the app already sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. This
matches `AppModel`, `WatchPairingCoordinator` and `WatchHandoffInbox`, and keeps the contract
explicit after the #23 migration. They use existing async client APIs with `await`, just as
`AppModel` does; they do not move mutable coordinator or capture state into detached tasks or
nonisolated code. No `@unchecked Sendable`, `nonisolated(unsafe)` or `@preconcurrency` is added.

`OfflineCaptureStore` stays a non-`Sendable`, main-actor-confined dependency on the phone; its
synchronous API needs no actor or task hop. If a future requirement needs off-main capture access,
this decision must be revisited because the serialization argument above would no longer hold.
Existing WatchConnectivity entry points keep hopping to `@MainActor` as they do today;
`WatchBackgroundBridge`, `WatchHandoffInbox`, `AppModel` and all coordinators are main-actor
isolated. Tests touching coordinators use explicit `@MainActor` per the Swift 6 migration plan.

## Alternatives considered

- **Mirror coordinator state on `AppModel` and forward changes.** Rejected: it duplicates the source
  of truth and depends on `objectWillChange`/Combine forwarding timing for SwiftUI to see the right
  value. The existing `objectWillChange.send()` guard and this record rule it out.
- **Use `@EnvironmentObject` for the coordinators.** Rejected: implicit environment dependencies with
  no current use in the app; explicit injection is visible in initializers and tests.
- **Keep the current single store instance in a new `OfflineCaptureStore.shared`.** Rejected for
  #22: it adds a new global singleton and a startup-order dependency, while the inbox must work
  before the app model exists. Main-actor confinement plus reload-before-decide covers the two
  writers; a single shared store can be a separate decision if profiling shows a need.
- **Move the coordinators into StrengthCore.** Rejected: they own SwiftUI-published app state and
  orchestration of AppModel-owned services. StrengthCore remains the shared model/store/engine.

## Relationship to the completed S1–S4 extraction

The [iOS/watch contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-WATCH-CONTRACT.md)
§6.3–§6.5 records the completed StrengthCore S1–S4 extraction, whose rules included changing no
view and leaving `AppModel` as the `ObservableObject` adapter. That extraction is not reopened
here. A1c is a separate axis: it lets offline-reading views observe coordinator state directly and
records current ownership instead of treating S1–S4 as covering it. The plan/contract claims are
reconciled with the slices under #22.

## Status

Accepted 2026-12-19 for #22 (#26). #27 landed as the pilot and #28 as the capture/recovery slice,
#29 as the pending-mutation slice and #30 as the watch handoff slice on 2026-12-19; #31 landed
its replay slice and drain orchestration slice on 2026-12-19. This record itself changes no
production code; the landed implementation and ownership split are recorded in
`OFFLINE-EXECUTION.md`.
