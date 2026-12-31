# Unified offline execution — client implementation

This is the client-owned implementation note for the cross-repository plan
[Unified offline workout execution](https://github.com/georgesdib/strength-app/blob/offline-execution/docs/plans/UNIFIED-OFFLINE-EXECUTION.md)
(C1 and C2 of its MacBook handout). The plan and the iOS/watch contract stay canonical in the
portfolio repository; this file records only what the app does.

## How offline execution works — a newcomer's guide

Read this section first. Everything below it is a dated implementation history; the
sections are still useful for the reason behind a specific rule, but they assume the
reader already knows the model described here.

### The one-sentence model

The server is still the only authority for plans, loads, sets and training decisions.
Each device writes every execution action to its own durable JSON ledger first and
shows an optimistic view immediately. The iPhone is the only device that sends
execution writes to the server: the Apple Watch records locally, then hands its
operations to the iPhone through a system-queued WatchConnectivity transfer. When the
server is reachable the iPhone replays its ledger in the order the operations were
captured, using each operation's id as the server idempotency key.

In practice this means:

- Nothing the athlete logs is lost just because the network or the other device is
  unavailable.
- The phone and watch can keep logging independently; operations are reconciled
  later, not merged on the fly.
- A retry re-sends the same operation id and body, so the server can recognise and
  deduplicate a request whose response was lost.
- The watch never needs the phone to be reachable at the moment of capture. The OS
  queues the handoff and delivers it when it can; the ledger entry stays on the
  watch until the phone acknowledges it.

### What is stored, and where

Both devices use the same `OfflineCapture` model and `OfflineCaptureStore`
(`StrengthCore/Offline/OfflineCapture.swift`), written as one atomic JSON file.
The capture schema is version 3. Files are written with
`NSFileProtectionCompleteUntilFirstUserAuthentication` and excluded from backups;
a locked-device read is reported as `deviceLocked`, never as corruption, and is
retried after the next unlock.

| Device | File (inside the app's Application Support directory) | What it holds |
|---|---|---|
| iPhone | `StrengthApp/offline-capture.json` | The active workout snapshot, the ordered operation ledger, the cached issued plan, the active load catalogue, optimistic plan changes, and a few session pointers (see below). |
| Apple Watch | `StrengthWatch/execution.json` | The watch's session record, active workout snapshot and its own operation ledger. Same schema and store as the phone. |
| Apple Watch | `StrengthWatch/plan-cache.json` | A `WatchPlanCache`: the issued plan, execution id, expiry, warnings and load catalogue, enough to show and start a workout without the server. |

The phone also has display caches that keep pickers usable offline:
`StrengthApp/exercise-catalogue.json` (the exercise picker list) and
`StrengthApp/exercise-references.json` (the exercise library/reference bundle).
`StrengthApp/exercise-notes.json` holds acknowledged exercise setup notes keyed by server
identity, so a saved note remains visible even when the reference bundle has no entry yet.
They are display and selection aids, not training authority, and are scoped to one
server identity. A plan's load catalogue comes from the issued plan itself and is
stored in the capture.

The phone capture file itself contains:

| Field | What it is |
|---|---|
| `activeWorkout` | The optimistic `WorkoutDetail` for the session in progress: the plan frozen at start, plus sets and form ratings applied from local work that is not acknowledged yet. |
| `operations` | The durable ledger of queued actions. One active workout at a time, at most 256 entries; entries do not expire and are removed only on acknowledgement or deliberate discard. |
| `session` | A watch-side session record (device id, start, plan revision, clock offset); normally nil on the phone. |
| `cachedPlan` | The issued plan downloaded before start: plan body, execution id, warnings and load catalogue. Cleared once the start is accepted or the plan is consumed, expired or superseded. |
| `activeCatalogue` | The catalogue the active workout started with, kept after `cachedPlan` is cleared so an offline substitution can still be prefilled. |
| `localExecutionChanges` | Optimistic substitution and addition rows shown over the server's execution view. Each carries a local state (`pending` or `rejected`) and the id of the queued operation that authored it. |
| `removedServerSetIds` | Server set ids the phone removed, repeated on pushes so the watch can drop them (the set union cannot express a deletion). |
| `lastCompletedWorkoutId` | The session this phone finished most recently, so late watch work can still be queued against it inside the reconciliation window. |
| `updatedAt` | Last successful write time. |

### What one ledger entry contains

Every queued action is an `OfflineOperation`. The important fields are:

- `operationId` — the operation identity and the server `Idempotency-Key`. It is
  minted once and never changed, so a retry is the same request.
- `workoutId` — the session's execution id. It is the server workout id once the
  start binds.
- `body` — the tagged request: `start`, `addSet`, `updateSet`, `removeSet`,
  `executionChange`, `executionEvents`, `rateForm`, `completeWorkout` or
  `abandon`.
- `localSetId` / `localFormId` — negative local ids for a set or form the server
  has not assigned an id to yet. Positive ids are server ids.
- `localSetMappings` — phone-local negative set id to the server set id learned
  when the add-set was acknowledged. Corrections target this mapping instead of
  guessing by exercise, index or the highest set id.
- `state` — `pending` is replayable; `failed`, `conflict` and `expired`
  are kept and surfaced rather than silently dropped (expired work is not
  replayable).
- `attemptedAt` — set before the first network attempt. An attempted operation
  keeps its exact body, because the server may already hold its receipt; only an
  entry that has not been attempted may be coalesced or rewritten.
- Provenance — `deviceId`, `deviceSeq`, `createdAtLocal`, `clockOffsetSeconds`
  and `planWatermark`. In particular, an operation handed over by the watch keeps
  the watch's device id and original timestamps.

The ledger is a queue of intent, not a second plan. The plan stays frozen at
start; the execution view (substitutions and additions) is a separate overlay
described below.

### The phone's local-first write path

Every phone execution mutation goes through one entrance:
`OfflineCaptureStore.recordMutation(_:)`. It does not touch the network.

1. The UI describes the action as an `OfflineMutation`: an operation id, the
   target workout, the request body, the capturing device and plan watermark, and
   for a start the optimistic workout (or for a plan change the optimistic
   execution-change row).
2. `recordMutation` validates the request, fills the operation envelope and
   provenance, mints a negative set/form id where needed, applies the kind's
   coalescing rule, and writes the operation and its optimistic view to
   `offline-capture.json` in one atomic save.
3. The model publishes the returned capture, so the screen updates immediately
   (the local session is the acknowledgement of a start; a finish is reported as
   durably queued).
4. The model schedules the **drain**. The drain is the only code that talks to the
   server for execution writes. Mutations return after the local write and never
   wait on a network timeout.

The optimistic view is the server snapshot with still-queued work applied.
`OfflineWorkoutProjection` is shared by the store (when it writes) and the model
(when it merges an authoritative snapshot), so the local-first path and the replay
path cannot disagree. A queued add-set is visible with a negative id until the
server assigns the real one.

Not all operations are rewritten when another one arrives:

- A correction of an unsynced, never-attempted set (negative id) rewrites the
  queued add instead of producing an update for an id the server has never seen.
  Once that add has been attempted, editing it is refused until it resolves; the
  correction then targets the server set id under a fresh operation id.
- A newer unattempted correction for the same server set replaces the earlier one;
  a removal drops a pending correction for that set.
- A newer unattempted substitution for the same plan slot replaces the earlier one.
  Additions never coalesce: two extra exercises are two pieces of work.
- Telemetry batches merge only into the newest unattempted batch at the tail of
  the queue; once attempted, a batch is frozen so a later event cannot change a
  body already sent under that idempotency key.

### What the drain does, step by step

The drain is a single serialized task, triggered on launch, on foreground, after
every local mutation, on network recovery and by bounded retries. If work arrives
while a pass is running, the loop takes one more pass after the current one.

1. If the legacy `pending-mutations.json` journal has entries (older requests
   whose outcome was not acknowledged), replay those first, before the execution
   ledger.
   Exercise setup-note writes use that same journal with kind `exerciseNote`;
   they are replayed through `POST /api/ios/v1/exercises/<id>/note` and are not
   tied to an active workout, so finishing or discarding the workout does not
   discard them.
   Recorded-activity HealthKit uploads are not journaled at all: that sync is
   cursor-driven and the server deduplicates each item by its HealthKit UUID.
   Legacy `healthkitActivity` journal entries are discarded during journal
   recovery, and a HealthKit sync clears superseded activity and bodyweight
   entries before starting, so a full journal cannot block health sync.
2. Re-read `offline-capture.json`. A background watch-handoff receiver can append
   to the same file while no `AppModel` exists; the drain must not decide from a
   stale in-memory copy.
3. If the first queued work is a start, bind it with `POST /workouts`, sending the
   plan's `execution_id` and the athlete's recorded `started_at`. Every later
   operation references that id, so the start must succeed first.
4. Read the server's current state (`GET /today`) once. This tells the drain
   whether the session is still active elsewhere. A completed-elsewhere session
   still accepts late work inside its reconciliation window; the server's answer —
   not the app — decides that.
5. Walk the ledger snapshot in creation order. For each pending entry:
   - Re-read the entry and claim its current body atomically immediately before
     sending (`claimForSend`). Events merged into a still-unattempted batch before
     the claim are included in the request; events appended after the claim become
     a new operation. A never-attempted add-set is renumbered against the server's
     sets and the earlier queued add-sets that will commit ahead of it. A tried
     entry keeps its body unchanged.
   - The claim marks the entry attempted; send the claimed body with its original
     operation id as the idempotency key. The store refuses any later rewrite of
     that body. Work appended after the pass's snapshot is drained by a follow-up
     pass, including writes from the background handoff inbox.
   - On success, remove the entry and apply the server's authoritative workout or
     execution view. Still-pending operations are re-applied over the snapshot so
     unacknowledged rows stay visible. The phone pushes the updated state to the
     watch.
   - A definitive 4xx is kept as `conflict` (a form rating as `failed`), with its
     message. It is surfaced and not retried automatically; the rest of the queue
     keeps draining because one refused entry must not freeze the others. An
     execution change is additionally marked rejected on its overlay row.
     A closed reconciliation window or a late-event refusal keeps the payload
     visible as unsent and never retries it.
   - A transport failure or 5xx leaves the entry pending with its error, stops
     the pass and schedules a bounded backoff retry (2, 5, 10, 30 seconds).

An entry's state stays until an acknowledgement or a deliberate discard. The
absence of a network never ages work out of the queue.

If the queue is at its 256-entry guard, the app makes one flush attempt to free
room; if it is still full, the new write is refused with a clear message rather
than silently dropping earlier work.

### Starting a workout offline

**On the iPhone**

1. The issued plan was cached in `cachedPlan` with its execution id, plan body,
   warnings and load catalogue. The request also arrives with an exercise
   catalogue/reference cache already prepared on a previous connection.
2. Start builds the optimistic workout using the plan's execution id as its
   workout id and records a `.start` operation (with `issuedPlanId`,
   `executionId` and, when starting from the cached plan, the athlete's
   `started_at`). A live start omits `started_at`.
3. The local session becomes active, the plan cache is consumed (its catalogue is
   saved as `activeCatalogue`), and the phone pushes the started workout to the
   watch locally. Both devices can now continue even if the server has never heard
   of the session.
4. The drain binds the start at first sync. The same execution id makes the start
   idempotent and lets sets queued before that sync target the right session.

**On the Apple Watch**

1. The phone sends a `WatchPlanCache` file with `transferFile`
   (`kind: plan_cache`); the watch stores it at
   `StrengthWatch/plan-cache.json`. The watch may also store a plan it read from
   the server itself. An expired cache is not used for an offline start.
2. A matching, unexpired plan snapshot is always the first path: start writes the
   session record, the optimistic workout and a `.start` operation in one ledger
   write, then drains. No server or relay write happens before that write is
   durable. The operation id is derived from the issued plan id, so retrying the
   same start reuses it.
3. The start is handed to the phone by the handoff below (or relayed live when the
   phone has not advertised durable handoff). A definitive refusal clears the
   optimistic session; a transport failure leaves it active with the start queued.
4. Only with no usable plan snapshot does the watch fall back to a network-first
   server start.

### Logging a set, correcting, removing, rating and finishing

The same ledger mechanism is used for all of these; only the body and its
optimistic projection differ.

- **Add set.** A set is appended with its exercise, load, reps, RIR, velocity, set
  index, plan slot (or substitution slot), start-of-set `performed_at` and origin
  device id. The optimistic row gets a negative id. On the watch, recording a set
  also closes its rest and records its visit telemetry in the same write.
- **Correction.** A full snapshot (load, reps, RIR, velocity) replays under the
  same set identity; the newest correction wins, and both edits remain in the
  server's append-only event stream. A correction of a never-attempted pending
  set rewrites the queued add (see coalescing above); an attempted add is edited
  only after it resolves, against the server set id.
- **Removal.** The row disappears locally at once; the removal replays with the
  set id. The phone records confirmed removals in `removedServerSetIds` and
  repeats them in pushes until the workout ends, because the watch merges sets by
  union and cannot observe an absence.
- **Form rating.** First rating of an exercise wins across the two devices; only
  the device that rated it can revise it. Like other work, it is queued and replayed.
- **Telemetry.** Execution events (exercise start/end, rest, set timing) batch up
  and replay before/after the work they describe in capture order. A completion
  owed at finish is queued against the finished workout if it could not be written
  while the session was active.
- **Finish.** A finish is queued durably and the server produces the report. When
  the watch may still hold sets, the phone names it in `pending_devices`, the
  report shows "Apple Watch data pending", and it refreshes while the server's
  reconciliation state is open. A finish queued for a session the server already
  closed is settled locally rather than re-sent.
- **Abandon.** The abandon is written to the ledger and the local session is
  cleared. On the watch it is written as a durable operation before clearing and
  replays on relaunch, preserving earlier unsent work.

### How the watch hands work to the phone

This is the durable path (capture schema 3, handoff protocol version 1). The
server API, schemas, authentication and set identity are unchanged; the phone
remains the only committer.

1. **Watch records.** The watch appends the operation (and any merged telemetry
   batch) to `StrengthWatch/execution.json` and updates its optimistic view. The
   wrist UI never waits for the phone to save a set.
2. **Watch selects work.** After each append or finish, and on launch, activation,
   reachability or capability changes, the watch selects pending operations the
   phone says it supports. Operations are marked attempted in one ledger write
   *before* the transport is called, so later telemetry cannot grow a batch already
   on the wire.
3. **Watch sends.** Each `WatchHandoffOperation` carries the watch's original
   operation id (the idempotency key), workout id, body in the same snake_case JSON
   as the live relay, timestamps, device id, device sequence, clock offset and plan
   watermark. Small messages travel as per-operation `transferUserInfo`
   (`watch_handoff_operation`). If any pending operation exceeds the user-info
   size bound, the whole ordered batch travels as one `transferFile`
   (`watch_handoff_file`), so nothing is truncated and a file cannot overtake an
   earlier operation. WatchConnectivity queues delivery while the phone is
   unreachable or asleep; the watch ledger remains the source of truth until an
   acknowledgement.
4. **Phone receives.** If the app is warm, the pairing coordinator validates the
   sender against the current non-revoked pair, drains envelopes serially,
   deduplicates by operation id, and either:
   - commits through the existing relay path when the phone has no queued work and
     can reach the server, returning `accepted` with the committed workout when it
     fits, `retry` for a transient failure, or `rejected` for a definitive
     refusal; or
   - **holds** the operation in `offline-capture.json` with the watch's original
     id, timestamps and provenance, returning `accepted` (held) before any server
     round trip. The phone drains it later, whether or not the watch is awake. A
     held add-set is renumbered by the shared merge rule, and the chosen index is
     remembered so a lost-ack resend sends the identical body.
   If the app is woken in the background before `AppModel` exists,
   `WatchHandoffInbox` performs the same validation and append directly to the
   capture and acknowledges **held** — accepted is sent only after the durable
   write succeeds; a storage failure returns retry. The next app launch drains the
   appended work.
5. **Watch applies the acknowledgement.** `accepted` removes the ledger entry
   (the phone owns it, held or committed). If the phone only held it, the watch
   keeps a negative-id optimistic row and a pending count until an authoritative
   snapshot replaces it. `retry` keeps the entry pending and clears the in-process
   sent mark so it is resent with the same identity. `rejected` keeps it as unsent
   with the phone's code and message; it is not retried automatically. A duplicate
   or unknown acknowledgement is ignored.
6. **Capability and mixed pairs.** The phone advertises durable handoff support
   and the operation kinds it can receive over WatchConnectivity; the watch sends
   only those. Until a watch hears that advertisement (mixed pair or a rollback),
   it uses the existing live relay, which needs both apps active. An older phone
   that advertises only the baseline handoff set (start, add-set, telemetry,
   finish, form) leaves the watch's corrections, removals and abandon queued
   until the phone is updated. A revoked or missing pairing clears the cached
   capability. A revoked credential stops sending on both channels; a live
   credential with a missing token may still use the relay fallback.

The watch never signs execution writes with its own credential: its token is
read-only for execution. It records, hands over and reads; the phone commits.

### Substitutions and added exercises, step by step

The issued plan is frozen at start. A substitution replaces what a plan slot
displays and prescribes for the rest of the session; an addition inserts extra work
after a plan item. Neither edits the frozen plan on the server. Both are
`ExecutionChange` rows in the server's execution view, ordered by a watermark, and
the phone can author them while offline. The watch cannot author either (it has no
catalogue picker); it consumes them once the phone pushes the server-accepted view.

**On the iPhone**

1. **Choose the exercise.** The substitution/add picker reads the cached exercise
   catalogue, so it opens offline. A substitution targets an existing plan slot
   (`planItemIndex`); an addition targets an anchor item (`afterItemIndex`) and
   asks the athlete for reps and RIR (defaults 8 / RIR 2) because extra work is the
   athlete's, not the plan's.
2. **Build the request.** The phone creates an `ExecutionChangeRequest` with a new
   event id / idempotency key, the change kind, the target slot, the exercise id,
   and — when a load catalogue is held — a catalogue prefill:
   `prefill_load_kg`, `prefill_catalogue_version` and `prefill_as_of`.
   The prefill reads the server-shipped catalogue. A `load-catalogue/v2`
   catalogue (flag-on issuance, server issue #137) is the exact precomputed
   table: the phone looks up load and effective RIR by exercise,
   essential/accessory, reps and RIR, applies the stated set delta/cap and
   dose, reads the VBT target at the exact rep count, and never offers a load
   for an exercise the catalogue refuses or a shape outside the stated grid.
   A `load-catalogue/v1` catalogue (flag-off issuance, older plans) keeps the
   deterministic tail: an essential slot uses
   `round_down(base / (1 + (reps + rir) / 30), increment)` (missing RIR uses plain
   Epley, i.e. RIR 0); an addition or non-essential slot uses the accessory working
   load; bodyweight/power and a live erector dose have their own rules; rounding is
   decimal, not binary floating point. A catalogue miss sends the version with no
   value, and no catalogue sends neither so the server solves it.
3. **Write an optimistic row.** The phone builds a local `ExecutionChange`
   (`localState: "pending"`, linked to the operation id) with the replacement's own
   load, reason, set count, set groups, VBT target and top-set status
   (`not_applicable · substituted` — a substitute never inherits top-set
   eligibility). For an addition these are drawn from the catalogue for the extra
   work. `recordMutation` appends the `.executionChange` operation and stores the
   row in `localExecutionChanges` in the same atomic capture write.
4. **Show it immediately.** The effective execution view is the server execution
   view merged with `localExecutionChanges`: a local substitution replaces the row
   for its slot, and local additions stay visible until acknowledged.
   `ExecutionView.rows(plan:)` turns that into display rows — a planned row mirrors
   the plan, a substituted row keeps the slot for attribution but shows the
   substitute's fields, and an added row follows its anchor. When a second,
   unattempted substitution for the same slot replaces the first, the store removes
   both the old operation and its overlay row in the same save; orphaned overlay
   rows are pruned on load too.
5. **Drain in authored order.** The ledger preserves capture order, so a change
   authored before the sets logged against it is sent first. That ordering is the
   whole guarantee: a change authored *after* a planned or differently-substituted
   set already on that slot may arrive after it and be legitimately refused as
   late. The server accepts a late change only when every set already on the slot
   is an annotated substitution to the same exercise.
6. **Handle the answer.**
   - **Accepted:** the response's execution view (with its advanced watermark)
     replaces the server view, the overlay row and the ledger entry are removed for
     that operation, and the phone pushes the accepted plan change to the watch.
     A prefill the server disagrees with is logged as a diagnostic; the value the
     athlete saw is never silently replaced.
   - **Transport failure or 5xx:** the operation stays pending and retries later;
     the optimistic row stays visible as pending.
   - **Definitive 4xx:** the operation is marked conflict, the overlay row is marked
     `rejected` and stays visible with the server's message. It is not retried.
     **Discard change** removes both the queued operation and its row (for a
     pending change that never reached the server, nothing is left behind).
7. **Log sets against the row.** A set logged on a substituted row is annotated
   with `substitutes_plan_item_index` so the server credits the replacement to the
   original slot without changing the set key. An added row has no plan slot and is
   extra work. The performed set remains the durable record even if a plan change
   is later refused.

**On the Apple Watch**

The watch has no exercise picker and never authors an `executionChange`; a watch
operation of that kind has no handoff representation and is rejected by the phone
if one ever arrives. Instead:

1. The phone pushes the execution view (substitutions, additions, watermark) and
   the frozen plan to the watch, together with the phone's server-confirmed set
   rows, in the execution payload. The watch replaces its execution view only when
   the payload watermark is at least as new, and takes a plan revision only when it
   is newer.
2. The watch shows the substituted or added rows from that payload and logs sets
   against them: a substituted row carries `substitutesPlanItemIndex`, and an added
   row can receive sets as extra work. It can also log extra working sets beyond the
   planned groups.
3. Pending phone changes are not pushed before the server accepts them, so a watch
   in a split session shows only changes the server has confirmed. The watch's
   recorded set is queued through the same handoff path as any other set and is
   delivered when WatchConnectivity can carry it.
4. Known limitation: watch-authored **new exercise additions** are not supported.
   The watch consumes phone-authored additions and its extra sets are durable; the
   addition itself is a phone-side view hint.

### What the devices share, and what they do not

- **Shared execution state travels as payloads.** The phone pushes the plan and
  execution view, the server-confirmed set rows (local-only rows filtered out), the
  removed server-set ids, the exercise-visit ledger and form ratings. Sets are
  unioned by set identity, so a watch set never disappears because the phone has
  not received it yet; a row both hold takes the payload's values.
- **The visit ledger is shared.** The first device to start an exercise opens its
  visit and the first to end it closes it; the other device's duplicate start/end
  is not uploaded. A later start after a recorded end opens a new visit. Two
  disconnected devices can still upload two completions; that is accepted.
- **The watch's set visibility is limited by the union.** The watch sees phone
  removals only because the phone names the removed server ids in the payload. A
  payload dropped while the watch is unreachable costs one stale view until its next
  foreground refresh.
- **HealthKit ownership is separate.** The watch's per-session finaliser owns the
  save when it recorded the session; the phone writes nothing then (and does not
  delete, merge or correct records). Training data still comes from the server's
  sets.
- **Sync status is honest.** A watch that has only handed work off shows
  "Waiting for iPhone · N queued" or "Offline · N queued"; it claims "Synced" only
  after an authoritative confirmation. A phone-held write that the server later
  refuses is surfaced on the phone; the watch is not told retroactively and the
  server preserves the payload for audit.

### Accepted limitations and current guards

- The phone remains the only server committer; the watch token is read-only for
  execution.
- Watch-authored new exercise additions are phone-only.
- Durable handoff delivery timing is controlled by WatchConnectivity/the OS and
  does not require the phone to be reachable at capture time. Physical-device
  acceptance of the handoff scenarios was owner-confirmed 2026-12-20
  ([record 21](../acceptance/device/21-offline-execution-reliability.md)).
- A queued operation is never aged out; only an acknowledgement or deliberate
  discard removes it. A full queue (256) refuses a new write after one flush
  attempt.
- Diagnostic code must not replace the value the athlete saw with a
  server-suggested prefill; a mismatch is a device-log diagnostic only.

### Where to look in the code

| File | Role |
|---|---|
| `StrengthCore/Offline/OfflineCapture.swift` | Capture schema, operation kinds, durable store, `recordMutation`, coalescing, handoff append and local id minting. |
| `StrengthCore/Offline/OfflineMutation.swift` | The phone's single mutation request and the shared optimistic workout projection. |
| `StrengthCore/Execution/ExecutionChangeModels.swift` | Execution view, its merge with local optimistic changes, display rows, request prefill fields. |
| `StrengthCore/Models/LoadCatalogue.swift` | The shipped load catalogue (v2 exact-table lookup, v1 deterministic tail), `CachedIssuedPlan` and `WatchPlanCache`. |
| `StrengthCore/Execution/WatchExecutionEngine.swift` | Watch capture, local-first start, handoff selection/send, acknowledgement handling and live relay fallback. |
| `StrengthCore/Execution/WatchHandoff.swift` | Versioned handoff wire protocol, operation support sets and envelopes. |
| `StrengthApp/Core/WatchHandoffInbox.swift` | Cold background receive: pairing validation, durable append, held acknowledgement. |
| `StrengthApp/Core/WatchPairing.swift` | Warm receiver/serial drain, capability advertisement, plan push and execution push. |
| `StrengthWatch/WatchSessionController.swift` | Watch plan cache file, WatchConnectivity file/plan delivery and handoff staging. |
| `StrengthApp/Core/AppModel.swift` | Local-first call sites, outcome handling, execution change UI flow, `recoveryIssue` and the session-reducer adapter; read-only facades to the extracted coordinators. |
| `StrengthApp/Core/OfflineCaptureCoordinator.swift` | Sole AppModel-side owner of `OfflineCaptureStore`; synchronous initial load, published capture mirror and capture-backed error/status state, recovery/conflict/locked handling, owner stamping/restore and the store-transaction API used by the extracted coordinators. |
| `StrengthApp/Core/OfflineReplayCoordinator.swift` | Per-operation replay and failure/conflict semantics: acknowledgement, local set mapping, add-set renumbering, abandon settlement and execution-change rejection; it holds no store and publishes no state. |
| `StrengthApp/Core/OfflineDrainCoordinator.swift` | Serialized drain scheduling, pass ordering, start binding, retry/backoff, queue-room flush and operation retry/discard actions; it holds no store and publishes no state. |
| `StrengthApp/Core/PendingMutationCoordinator.swift` | Pending-mutation journal mirror and replay, mutation error/ambiguity and recovery messages, execution-change rejection state, journal retry and the local-first queue entry points. |
| `StrengthApp/Core/CredentialCoordinator.swift` | Credential revocation, explicit/401 forget/restore ordering and journal preservation; its capture bridge is wired to `OfflineCaptureCoordinator`. |
| `StrengthApp/Core/WatchHandoffCoordinator.swift` | Durable watch handoff receiver and outbox ownership, revoked-watch quarantine, attempt marking, watch status reconciliation, pending-device reporting and execution push; it holds no store and publishes no state. |
| `StrengthApp/Core/ExerciseCatalogueCache.swift`, `ExerciseReferenceCache.swift` | Offline picker/source caches keyed by server identity. |
| `StrengthApp/Core/ExerciseNoteCache.swift` | Acknowledged exercise setup-note cache keyed by server identity; pending note saves stay in the mutation journal. |

### Coordinator ownership after A1c #31

The A1c pilot (#27), offline extraction (#28), pending-mutation extraction (#29), watch handoff
extraction (#30) and both drain/replay slices (#31) follow the decision record
[`APPMODEL-COORDINATORS.md`](APPMODEL-COORDINATORS.md). Ownership is:

| Behavior | Owner | Notes |
|---|---|---|
| `OfflineCaptureStore`, capture mirror (`offlineCapture`), and capture-backed published state (`offlineRecoveryError`, `offlineStorageLocked`, `offlinePersistenceError`, `offlineTelemetryError`, `offlineRecoveryConflict`, `isOffline`, `isSyncingOffline`, `offlineSyncError`, `pendingSetCorrections`) | `OfflineCaptureCoordinator` | Created by `AppModel`; loads synchronously in its initializer; `AppModel.offline` is the immutable dependency. |
| Recovery (retry, conflict choice, locked/deferred write, completion clear), capture-owner stamping/restore/adoption, `reloadOfflineCaptureFromStore` and `currentOutboxOperations` | `OfflineCaptureCoordinator` | `AppModel.retryOfflineRecovery()` and the two conflict actions remain forwarding facades for tests and views; stamp/restore/adoption calls now target the coordinator. |
| Capture mutations used by replay and drain | `OfflineCaptureCoordinator` API (`perform`, `record`, `recordMutation`, `claimForSend`, `acknowledge`, `updateState`, `remove`, `clear`, etc.) | Store-private transaction seam used by the extracted coordinators; no other type holds an `OfflineCaptureStore`. |
| Pending-mutation journal (`pendingMutations`), mutation error/ambiguity (`mutationError`, `mutationFailureAmbiguous`), execution-change rejection (`executionChangeRejection`), journal replay message (`recoveryMessage`), `isRecovering`, journal retry and local-first queue entry points (`queueAddSet`, `queueForm`, `queueFinish`, late set/form holds, `correctPendingSet`) | `PendingMutationCoordinator` | Created by `AppModel`; owns the six moved published properties and calls `OfflineCaptureCoordinator`'s store-transaction API; `AppModel.mutations` is the immutable dependency. |
| Durable watch handoff receiver (`holdHandoffOperation`, per-kind holds), watch outbox entry/provenance helpers (`markHandedOffOperationAttempted`, `quarantineWatchOperations`), watch status reconciliation (`settleWatchReconciliation`), pending watch device reporting (`pendingWatchDevices`) and execution push (`pushExecutionToWatch`) | `WatchHandoffCoordinator` | Created by `AppModel`; owns no published state and no store; calls `OfflineCaptureCoordinator`'s transaction API and the reload-before-decide `currentOutboxOperations` seam; `AppModel.watchHandoff` is the immutable dependency. |
| Per-operation replay and failure/conflict semantics: acknowledgement, local set mapping, add-set renumbering, abandon settlement, execution-change rejection and retry classification | `OfflineReplayCoordinator` | Created by `AppModel`; holds no store and no published state; calls `OfflineCaptureCoordinator`'s transaction API and `AppModel.replay` is the immutable dependency. |
| Serialized drain scheduling, pass ordering, start binding, retry/backoff, queue-room flush and operation retry/discard actions | `OfflineDrainCoordinator` | Created by `AppModel`; owns the single drain task and retry task/attempt state; holds no store and no published state; calls `OfflineReplayCoordinator` and `AppModel.drain` is the immutable dependency. |
| `@Published` active workout, execution view, plan preview, exercise/progress state, `recoveryIssue`, `isSaving`, the session-reducer adapter and the coordinator host hooks | `AppModel` | AppModel supplies all coordinator hosts; `isSaving` keeps its `didSet` drain trigger and `apply`/`execute` stay the state adapter. The `syncOfflineCapture`, `retryOfflineOperation` and `discardOfflineOperation` action facades forward to `AppModel.drain`. No coordinator state is mirrored. |
| Credential revocation, explicit forget, 401/`device_revoked` forget policy, forget/restore ordering and journal preservation | `CredentialCoordinator` | Its capture bridge points at `OfflineCaptureCoordinator` since #28. |
| Cold WatchConnectivity capture writes | `WatchHandoffInbox` | Deliberate second file writer; `WatchBackgroundBridge` may append before an `AppModel` exists. Phone paths re-read the store before deciding from the outbox. |

The five views named by the decision record (`TodayView`, `ActiveWorkoutView`,
`ExerciseWorkoutView`, `SettingsView`, `PrescriptionPreviewView`) plus `RootView` observe
`OfflineCaptureCoordinator` directly through nested `@ObservedObject` obtained from
`AppModel.offline`; they keep observing `AppModel` for AppModel-owned state. Since #29,
`TodayView`, `ActiveWorkoutView`, `ExerciseWorkoutView` and `PrescriptionPreviewView` also observe
`PendingMutationCoordinator` through `model.mutations`; they still read `AppModel` for
`recoveryIssue`, `isSaving` and the derived pending views.
`SiriWriteIntents` and `WorkoutWriteIntents` read the AppModel facades at call time and do not
observe. `AppModel` keeps read-only computed facades for the ten offline and six pending-mutation
moved properties and their derived helpers so existing tests and non-observing callers compile
unchanged; it does not re-publish coordinator changes. `WatchHandoffCoordinator` moved no
`@Published` property in #30, so no view observation changed; `AppModel` forwards its watch
callbacks and push call sites to `AppModel.watchHandoff`.

`OfflineCaptureCoordinatorTests` covers synchronous init/relaunch, store transactions, external
append reload, recovery/conflict/locked/deferred writes, owner stamping/restore/adoption, quarantine
and state mutators. `OfflineRecoveryTests`, `OfflineCredentialWipeTests`, the fault-matrix suites
and `WatchHandoffReceiverTests` remain the AppModel-level parity gates, and the new
`testIsSavingDrainTriggerReplaysQueuedWork` covers the `isSaving` true-to-false drain trigger. The
unreferenced pre-#13 `clearOfflineState()` helper and the dead `noteRemovedSetId` wrapper were
deleted; explicit `discardAllOfflineCapture()` remains the only capture-clearing path.

`PendingMutationCoordinatorTests` covers direct journal replay success, idempotency conflict and
ambiguous transport retry, definitive execution-change rejection, local-first queueing,
unattempted-add correction, quarantined-capture refusal and explicit discard. `Phase2ClientTests`,
`AppModelTests`, `OfflineRecoveryTests`, the fault-matrix suites and `WatchHandoffReceiverTests`
remain the model-level parity gates; no existing test was removed or weakened.

`WatchHandoffCoordinatorTests` covers held start/add-set/form/finish/abandon/correction/removal
paths, watch-link and busy-phone gating, quarantine and attempt marking across a background
append to the shared capture file, watch status reconciliation, pending-device reporting and
execution push. `WatchHandoffReceiverTests`, `WatchRelayGatewayTests`, the fault-matrix suites,
`OfflineRecoveryTests` and `OfflineCredentialWipeTests` remain the boundary and model-level
parity gates for the background writer and relay gating; no existing test was removed or weakened.

`OfflineReplayCoordinatorTests` covers direct add-set acknowledgement and local-set mapping,
execution-change refusal preservation, transient retry classification, operation-specific
removal messages, abandon settlement, add-set renumbering in both the outbox and optimistic row,
and watch-captured pairing identity. The fault-matrix, recovery, Issue 16 and Phase 2 suites
remain the model-level parity gates; no existing test was removed or weakened.

`OfflineDrainCoordinatorTests` covers serialized flush ordering, the follow-up pass for work
appended while a send awaits, Today/history refresh after a completed workout, refused-start plan
retirement, expired/conflict retry handling, the live-workout discard gate, and the saving/session
guards. The fault-matrix, recovery, Issue 16 and Phase 2 suites remain the drain's parity gates;
no existing test was removed or weakened.

The dated sections below record each of these behaviours as it was introduced and
the reviews/tests behind it. The automated coverage lives mainly in
`OfflineCaptureTests`, `OfflineLedgerMergeTests`, `OfflineExecutionContractTests`,
`OfflineRecoveryTests`, `WatchOfflineDetailTests`, `WatchExecutionCoreTests`,
`Phase2ClientTests` and the `OfflineFaultMatrix*Tests` suites;
physical-device acceptance is tracked in
[`docs/acceptance/device/14-offline-execution.md`](../acceptance/device/14-offline-execution.md)
and [`docs/acceptance/device/21-offline-execution-reliability.md`](../acceptance/device/21-offline-execution-reliability.md).

## C1 — S0 client

- **Technique throttle.** The request sheet has a main-work-only toggle. It is sent as
  `settings.technique_throttle`. The issued plan marks every item whose rationale refs contain
  `MOD-TECH-001` and explains that main-work loads were reduced for this session only. Accessory
  work is untouched by the server.
- **Execution identity.** `execution_id` is decoded from `POST /prescriptions` and
  `GET /plans/current`. It is stored with the cached plan and sent as `execution_id` on
  `POST /workouts`. A start from the cached plan also sends the athlete's `started_at`; a live
  start does not.
- **Cached plan.** The issued plan (plan body, execution id, warnings and the
  `load-catalogue/v1` catalogue) is stored in `OfflineCapture.cachedPlan`. It is cleared when the
  start is accepted or the plan is reported consumed/expired/superseded.
- **Catalogue prefill.** A substitution for an essential slot uses
  `round_down(base / (1 + (reps + rir) / 30), increment)`; an addition or non-essential slot uses
  the accessory value. Missing RIR falls back to plain Epley. Rounding is decimal, not binary
  floating point. The request carries `prefill_load_kg`, `prefill_catalogue_version` and
  `prefill_as_of`. A `prefill_verified: false` response is logged as a diagnostic; the value the
  athlete saw is never replaced.
- **Pending devices and finality.** Finishing a phone-owned workout names the watch in
  `pending_devices` when its events may still be missing. The report shows
  "Apple Watch data pending" and refreshes while `reconciliation.state == "open"`; it never treats
  those totals as final.

## C2 — S1 client

- **Capture version 2.** `OfflineCapture` decodes version 1 and migrates it in place (ledger
  fields filled, plan cache added as absent). The version-1 file is readable after an app update
  mid-workout.
- **Ledger entries.** Every queued write carries `entry_id`, `workout_id`, `device_id`,
  `device_seq`, `kind`, payload, local creation time, clock offset, plan watermark and
  acknowledgement state. The provenance falls back to the active session record, so a write queued
  by the watch or the phone is attributed even when the caller did not pass it explicitly. Entries
  are not aged out before acknowledgement; only an acknowledgement or a deliberate discard removes
  one.
- **Plan-only watch cache.** The phone sends a `WatchPlanCache` file with `transferFile`
  (`kind: plan_cache`), not the application context. The watch copies it to
  `Application Support/StrengthWatch/plan-cache.json` and can show and start a watch-targeted
  plan with no server connection.
- **Offline start.** On either device, a transport failure during start writes a local session
  under the plan's `execution_id` and queues a `start` ledger entry. The first sync calls
  `POST /workouts` with the original `started_at`; subsequent sets already target that id.
- **Ack-before-commit.** With the phone reachable, the watch commits a set through the existing
  phone relay and waits for its acknowledgement. No acknowledgement within three seconds leaves
  the set in the ledger as offline work; it is retried later under the same idempotency key.
- **Merge.** The phone merges a relayed set against its committed sets: a colliding
  `(exercise, set_index)` is renumbered after the current maximum in capture order, warm-up
  indexes `>= 1000` stay in their band, and device/plan provenance is retained. No set is rejected.
  The acknowledged server id is recorded in a per-device `LocalSetMap`. When a watch write is
  refused with `set_index_conflict`, on the direct path, live relay or durable handoff, the watch
  reads the active workout, renumbers the queued set the same way, and retries once instead of
  dropping it.
- **Late reconciliation.** The phone settles the window through
  `POST /workouts/{id}/reconciliation` when the watch reports nothing left to send. A refused late
  set (`409 reconciliation_window_closed`) remains visible on the device as unsent; the server has
  preserved it for audit only.

## Audit remediation (2026-11-23)

- **HealthKit writer policy (C3/D11).** The watch keeps its per-device finaliser keyed by
  `sessionUUID`. The phone saves one HealthKit workout when it finishes a session, through a local
  writer that never deletes, merges or corrects a record. **Updated 2026-12-07:** when the watch
  was recording, the watch owns the save so its heart rate and energy survive a phone finish; the
  phone then writes nothing. Both devices may still save after independent finishes; training data
  still comes from the server's sets.
- **Execution-change payload.** Substitutions now render the replacement's own `set_groups`,
  `sets`, `top_set` and `vbt_target`/`vbt`; top-set eligibility is shown as
  `not_applicable · substituted`, never inherited from the planned lift.
- **Prefill protocol.** The legacy `prefill_requested` flag is gone. A catalogue value is sent
  with its version; a catalogue miss sends the version with no value; no catalogue sends neither
  and the server solves.
- **Corrections.** A set is corrected with one `POST .../update-set`; it keeps its `set_id`, so
  the merge map and telemetry stay attached. A `late_event_rejected` or
  `reconciliation_window_closed` response leaves the correction unsent and shown, never retried.
- **Plan binding.** `409 plan_not_bindable` clears the unusable cached plan and asks for a fresh
  one.

## Follow-up findings (2026-11-23)

- **Completed start replay.** If another pairing device completed a session before the watch
  flushed its offline start, the server now returns the existing workout for the same
  `execution_id` instead of `410 plan_consumed`; the watch drops the start and sends the queued
  sets through the late-reconciliation window.
- **Optimistic execution changes.** A substitution or addition is persisted and applied to the
  local execution view before the server answers, including its catalogue load, set groups, set
  cap and VBT target. A transport, decoding or 5xx failure keeps it marked `pending`; a
  definitive 4xx keeps it marked `rejected` and visible until the athlete discards it. The
  journal replays on launch, foreground, network recovery and a bounded retry, always before the
  offline outbox, so a change cannot arrive after the sets logged against it. The server accepts
  a late change when every set already on that slot is an annotated substitution to the same
  exercise; a planned or different-substitute set still rejects it. The server response replaces
  the optimistic row on acknowledgement, and **Discard change** removes a rejected one.
- **A replaced substitution's optimistic row leaves with it (2026-12-16).** Two substitutions for
  the same slot while offline coalesce into one queued operation, but the superseded
  `ExecutionChange` stayed in `localExecutionChanges`. The overlay is applied in array order over
  the server view, so it outlived its replacement and, once that was acknowledged, put the old
  exercise back on the slot; a set logged afterwards was credited to it.
  `OfflineCaptureStore.replace` now prunes overlay entries whose operation it removed in the same
  save, and `load()` drops any pending entry whose operation is gone, so captures written before
  the fix are repaired on the next launch. Tests: `OfflineLedgerMergeTests` and
  `Phase2AppModelTests`.
- **Complete catalogue contract.** Swift decodes `dose_load_kg`, `dose_sets_cap` and
  `vbt_target`. A live erector dose wins over the ordinary base, caps sets and uses straight sets,
  matching Python's `prescription_from_catalogue`. Parity tests cover ordinary, dose and
  bodyweight/power entries.
- **Set origin.** Every set carries `origin_device_id`. The watch relay adds the watch id before
  the phone commits; the phone adds its own id on direct writes. The server validates that the
  origin belongs to the workout's pairing and persists it without changing the set key.

## Storage protection while the phone is locked (2026-11-27)

- `OfflineCaptureStore` and `MutationJournal` write with
  `NSFileProtectionCompleteUntilFirstUserAuthentication`, not the complete class. The complete
  class is unreadable whenever the phone is locked, and a watch relay can wake the app in a pocket;
  the OS then reports "you don't have permission to view it", which looked like a corrupt file.
- A locked read of a file written by an older build is reported as `deviceLocked`, not as
  corruption: the app keeps the file untouched, retries and migrates it to the background-accessible
  class on the next unlock, and never offers to discard it. The active-workout snapshot is written
  from memory after that unlock, so a finish processed while locked is not resurrected.

## S5 — pairing-scoped execution

- An issued plan belongs to the iPhone/watch pairing. The request screen no longer has a device
  picker and the client no longer sends `execution_target`.
- Either device in the pairing can start the plan. `owner_device_id` is provenance only.
- A start committed through the phone relay is applied to the phone: the running workout is
  adopted, and the issued preview plus its on-disk cache are cleared because the pairing's plan is
  consumed. A relayed finish or abandon clears the active workout, the plan state and refreshes
  Today and History.
- The phone no longer enters mirror mode: it can log, rate form, edit and finish whenever a session
  is open. The takeover button, its confirmation sheet and the takeover request are gone.
- The watch no longer turns read-only because another device owns the session.
- The watch keeps its read-only credential. Execution writes no longer go direct: the watch
  sends each start, set, form, event batch and finish to the phone, which commits it with its own
  credential. If the phone is unreachable the operation stays in the watch ledger for the next
  connection. Reads still use the watch credential. The wrist has no correction or removal
  affordance, so its relay cases for those two operations were removed on 2026-12-13.

## S3 completeness

The watch can log extra working sets beyond the planned groups, and phone-authored execution-change
additions appear in its plan and can be logged. The watch does not author a new exercise addition
(no watch-side catalogue picker); the performed set remains the durable record and the execution
change is a phone-side view hint.

## Set mirroring between phone and watch (2026-12-12)

The execution payload describes the plan (substitutions and additions) and its watermark; it never
carried performed work, and the watch's reconcile reads the analytics envelope, which has set
timing but no load or reps. A watch running a phone-started session therefore showed the plan and
its own sets but never the phone's, while starting and finishing — which travel as lifecycle
messages and are followed by a reconcile — did appear to sync.

- `RemoteExecutionPayload.sets` carries the phone's server-confirmed rows (local-only rows are
  filtered out). It is an additive optional field: the schema stays at 2 and an older payload
  decodes with no sets.
- The watch unions the rows by set identity (`RemoteSetMerge`), so a set the wrist already wrote is
  never erased by a phone snapshot that has not received it; a row both hold takes the payload's
  values. Sets merge whatever the plan revision is, so a mutation response without a revision still
  reaches the wrist; only a newer revision replaces the plan.
- The phone pushes after every set save, correction, removal and replayed set, and the
  phone-started announcement carries the sets recorded so far, so a watch that joins mid-session
  starts from the real count.
- The union cannot see a removal made on the phone as an absence; the watch learns it from its next
  server reconcile. Watch-authored sets still reach the phone only through the relay, which needs
  the iPhone app to be reachable.

## Exercise visits (2026-12-12)

Each device used to record its own `exercise_started` and `exercise_completed`, so an exercise
touched on both produced two windows and two completions. The devices now share one visit ledger
per exercise key (plan slot, or the exercise when there is no slot):

- The **first start** opens the window and the **first end** closes it, whichever device reported
  it; the other device's start or end is not uploaded, so the report sees one window.
- A start after the recorded end opens a new visit, which is how going back to an exercise is
  recorded as its own window.
- An end with no known start still records the window, because the device is then the only source.
- The ledger travels in the execution payload (phone to watch) and in the status heartbeat (watch
  to phone), and is persisted with the phone's active-exercise session and inside the watch's
  session record.
- Two devices that both end a visit while disconnected can still upload two completions. That
  needs no connection between them and is accepted; a connected pair records one.
- **The completion is durable before the visit closes (2026-12-16).** The completion event must be
  in the outbox before `endExercise` commits the ledger and removes the exercise, and
  `endAllExercises` writes its whole batch first. A failed write leaves the visit open and the
  exercise active, so ending it again retries instead of losing the window. The event id is derived
  from the visit key and its start, so a retry after a failed commit is the same event; the server
  reports a duplicate, never a second end. Merging a retry into the queue skips an id that is
  already pending, because the server rejects a repeated id inside one batch even though it
  deduplicates across requests.
- **A completion owed at the finish survives it (2026-12-16).** Finishing used to clear the
  capture and swap out the ledger, so a completion batch that could not be written while the
  workout was active was lost. The finish now keeps the events it owes and queues them against
  the finished workout after the clear; the outbox replays by the operation's workout id and the
  server accepts a late event for a finished session, so the completion still lands. The clear
  keeps unsent execution events for that workout and discards the rest of the finished session's
  queued work. A queued finish and the telemetry it owed replay in one pass: the events are
  accepted late for a finished session, so they are not reported as work needing attention. A
  capture that cannot be written at all still cannot preserve the batch, and the failure is shown
  to the athlete rather than dropped silently.

Form ratings follow the same rule. The first rating of an exercise wins; the other device shows the
value ("Rated 5 on Apple Watch") instead of offering a second one, and only the device that rated
it can revise it. The server keeps its append-only history, so a deliberate revision still appends
and the report shows the newest value; a second *device* no longer appends.

## Known-offline fast path (2026-12-13, P6)

A request that cannot land used to be discovered the slow way: the app tried the server, waited
out the ten-second request timeout, and only then wrote the same durable local copy it already
had. In the gym that was a stall before the first set, and again for a form rating, a finish or an
exercise history screen.

- `OfflineHint` (StrengthCore) records that a request failed at the transport layer and keeps the
  app on its local-first path for 60 seconds. A 4xx, a 5xx or a decoding failure is deliberately
  not recorded: the server answered, so the network is working and the next request deserves a
  real attempt.
- `AppModel.knownOffline` is queued work, or a read that never reached the server, or that
  hint. Exercise history and exercise detail still consult it before a read. **Since WP3
  (2026-12-17) no execution mutation consults it:** start, add-set, form rating, corrections,
  removals, execution changes, telemetry, finish and abandon are appended locally first and the
  drain is their only network path.
- A reachable server that answers 5xx no longer selects a different write path. `isOffline` still
  reports a failed read to the banner; the mutation is durable locally and the 5xx is treated as
  transient, preserved for retry.
- Every start queues the plan's `execution_id` and the athlete's `started_at` immediately, so the
  first sync binds by the athlete's start.
- History and detail answer from what is already on screen and say the server is needed, instead
  of waiting when a read is known offline.
- `forceNetwork` bypasses the hint for a read refresh. It no longer exists on `startWorkout`: a
  start is always local-first, and its drain always attempts the server.

Superseded: execution changes (P2) and every other phone mutation now follow the same local-first
path, documented under WP3 below.

## Offline reference data (2026-12-13, P0)

Exercise detail and history used to need the server, and a substitution could land on an exercise
nobody had opened before. The plan download now captures both for the whole exercise library, so
the screens work with no connection.

- **Cache.** `ExerciseReferenceCache` stores one entry per exercise — detail plus the first history
  page of five sessions — keyed by server URL, versioned, written atomically and excluded from
  backups. It is display data, never training authority.
- **Incremental.** An entry inside its seven-day TTL is not fetched again. The first sweep of a
  library is the expensive one (two requests per exercise); a re-issued plan with a warm cache
  costs nothing, and a new exercise costs two.
- **Triggers.** The plan download is the guaranteed-online moment; the manual refresh (toolbar,
  pull to refresh, or the pending banner) re-runs the sweep after flushing whatever is waiting.
  One sweep runs at a time, so a plan download and a refresh cannot double the work.
- **Bounded and resilient.** Five requests in flight, one history page per exercise, each finished
  entry written through. An exercise that fails is skipped and retried on the next trigger; the
  rest of the bundle stays usable.
- **Serving.** Offline, detail and history come from the bundle; a miss shows the empty state with
  the server-required message. Online, a live read refreshes an existing entry, so the bundle ages
  from real use as well as from captures. Pagination beyond the first page stops offline.
- **Progress.** Today shows "Preparing exercises… n/total" while a sweep runs; Start is never
  blocked by it.

## Offline corrections and removals (2026-12-13, P1)

A correction or a removal of a set that already reached the server used to be refused offline.
Both now queue, replay under the same set identity, and never lose the change.

- **Corrections are full snapshots.** A correction carries load, reps, RIR and velocity, so replay
  cannot half-apply it; the newest correction wins by the plan's ordering rule, and both edits stay
  in the server's event stream.
- **Repeated corrections coalesce.** Fixing the same set twice offline sends one request with the
  last values. Only an operation that has never been attempted is replaced: an attempted one keeps
  its id and body, because the server may already hold its receipt.
- **A never-attempted pending set is corrected in place.** A set that has not been sent has no
  server identity, so the correction rewrites the queued add instead of enqueuing an update for an
  id the server has never seen. Once the add has been attempted, editing is refused with a visible
  message until it resolves; the correction then uses the server set id under a fresh operation
  id. The Edit button appears for those rows too.
- **A removal leaves the screen at once.** The row disappears and derived totals follow it; the
  server's answer replaces the local view on replay. A correction queued for the same set is
  dropped, since correcting a set the athlete removed has no meaning.
- **A dying network still keeps the change.** If the request itself fails at the transport layer,
  the correction or removal is queued under the same operation id the journal used, so a replay the
  server already saw stays a replay.
- **The watch drops a removal (2026-12-16).** The union that preserves unacknowledged watch work
  cannot express a deletion, so the phone names the removed server set ids in the payload. The
  watch drops exactly those after merging and keeps its own pending rows. The phone records a
  removal once the server confirms it — immediately online, or when an offline removal's replay is
  acknowledged — and repeats the ids on every push for the rest of the workout, so a relaunch or a
  lost nudge cannot leave the wrist showing a removed row. A refused removal is never named, so a
  set the server kept is not hidden. The field is additive; an older watch ignores it.
- **Late delivery is attempted, not assumed.** When the session is no longer active on the server
  the queued writes are still tried once: the server is the only authority on whether its
  reconciliation window is open, and a refusal preserves the payload for audit while the app shows
  it as unsent and never retries it. A queued finish is settled instead of sent, because a finished
  session cannot be finished again.
- **Ledger compatibility.** `updateSet` and `removeSet` join the stored operation kinds. An older
  build cannot read a capture that contains them; it refuses the file and keeps it for recovery
  rather than discarding it. That is accepted because only test builds downgrade.

## Offline plan changes (2026-12-13, P2)

A substitution or an added exercise used to wait for the server and then fall back to a journaled
change. Both now queue in the offline ledger, so the picker and the change itself cost nothing
offline and the plan on screen updates immediately.

- **One mechanism.** Execution changes moved off the `MutationJournal`: the request is sent with
  journaling off, and a transport or 5xx failure queues the change instead of leaving a journal
  entry. The ledger is what owns their order and their recovery.
- **Authored order is replay order.** A change is sent after the work already logged and before the
  sets that reference it, because entries replay in the order they were created. That is the whole
  ordering guarantee; a change authored *after* a planned set on the same slot therefore arrives
  after it and may be refused as late, which is the truthful outcome rather than a rewritten order.
- **Substitutions coalesce per slot.** Choosing a different exercise twice offline sends one
  request with the newest choice. Additions never coalesce: two extra exercises are two pieces of
  work.
- **Extra work is the athlete's.** The add-exercise flow now asks for reps and RIR (defaults 8 and
  RIR 2) instead of sending a fixed 8–12 at RIR 2 as if the plan had supplied it.
- **The optimistic row survives.** The change, its catalogue prefill, set groups, top set and VBT
  target appear at once and are marked pending; discarding the queued operation removes the row
  with it. The watch is pushed the change when it is reachable, so a split session does not show
  two different plans.
- **Refusals stay visible.** A window-closed or removed-set refusal keeps the change shown as
  unsent and never retries it, exactly as before.

## The watch hands writes to the phone (2026-12-13, P3)

A set logged on the wrist used to depend on the wrist being awake and in range at the moment the
phone could finally reach the server. If the phone could not commit, it answered "retryable" and
the set waited on the watch — which is exactly the device most likely to be suspended.

- **Accept-and-hold.** When the phone's commit fails on a transport error or a 5xx, the phone now
  writes the watch's set, form rating or event batch into its own ledger under the watch's device
  id and operation id, and answers with its optimistic workout. The wrist treats that as a commit;
  the phone flushes it later, awake watch or not, and a retry still dedupes.
- **Only undelivered work is held.** A 4xx is the server's answer and still reaches the watch as a
  rejection, so a refused set is never acknowledged as saved (O7).
- **A finish is held too, without a body.** The phone queues a watch finish through its own finish
  path and answers "owned, no details yet", because the completed workout — status, ended time,
  totals — is the server's to produce and the client may not compute it. The watch keeps its local
  finished state, and the phone treats the wrist as the Health owner so no duplicate record is
  written (plan §22.5 P3b-1).
- **Start and abandon stay with the watch.** A start binds at first sync through the watch's own
  queue (D13), and an abandon is the safety valve that only means something once the server hears
  it. The watch keeps both and retries.
- **The clock survives.** A watch bootstrap that cannot reach the server is answered with the
  phone's last-known clock instead of failing, so a watch that starts offline still has a usable
  offset.
- **A later refusal is the phone's to own.** If the server eventually rejects a held write, the
  phone shows it as unsent; the watch is not told retroactively. That is accepted: the wrist has
  no place to show it, and the server preserved the payload for audit.

- **Reads degrade instead of blocking.** A failed `today` or `reconcile` keeps the local session,
  marks the watch offline ("Offline — changes stay on the watch") and leaves a transport failure a
  sync status rather than an error. A snapshot that reports the session completed ends it as
  "Ended on your iPhone" and keeps the sets locally. The rest timer and set logging never wait on
  a read at all.

## Late work after the finish, and atomic ledger writes (2026-12-14)

- **The phone remembers the session it finished.** A watch set, form rating or event batch relayed
  for it is held against that workout id and replayed inside the reconciliation window even though
  nothing is active; the wrist's ack may carry no body, which means "the phone owns it". A
  completed answer never reopens the session on screen.
- **One write per logical transition.** Replacing a queued correction, removal, substitution or
  pending-set rewrite removes the earlier operation and stores the new one in a single save, and an
  acknowledged operation is dropped together with the snapshot it published. A failed write leaves
  the original exactly where it was.

## One reference download, keyed by the server (2026-12-14, P0c)

The exercise library used to be captured by sweeping the per-exercise routes — a few hundred round
trips, and the same work again when the same server was reached through another address.

- **One request.** The server assembles a `reference-bundle/v1` download in the background; the
  phone fetches it once, stages it and swaps it in atomically. A failed download leaves the
  previous bundle exactly as it was.
- **The 503 is a wait, not a failure.** While the server builds its first bundle it answers
  `503 bundle_building` with `Retry-After`; the phone retries for about a minute, then gives up
  with the old bundle still in place.
- **Identity, not address.** The bundle and the exercise catalogue are keyed by the server's
  `server_id` (from `/pair` and `/bootstrap`), so Home and Away share one cache.
- **Freshness.** Every plan download and every launch sends a conditional request carrying the
  held `as_of`; a `304` changes nothing, and a delta is merged into the held bundle. The manual
  refresh always re-downloads. A server-served bundle marks itself `stale` while it is being
  rebuilt, and the phone still shows it.
- **It prepares before the plan needs it.** The first launch that can reach the server downloads
  the bundle even if no plan is issued yet, so a fresh install does not wait for a workout.
- **The status is visible.** Today shows one line: "Preparing exercises…" while it downloads,
  "Offline data ready · Updated just now" afterwards, and, when a download fails, what failed
  with a **Try again** button. A failure used to be invisible.

## Durable watch handoff and phone receiver (2026-12-17, WP1/WP2)

The P3 accept-and-hold path above is the live-relay half of the story: it still needed the phone to
be reachable for the wrist to attempt a write. WP1/WP2 of the
[offline execution reliability plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/OFFLINE-EXECUTION-RELIABILITY.md)
make the handoff itself durable and asynchronous. The server, its routes, schemas, authentication
and set identity are unchanged; the phone remains the only server committer.

- **Versioned handoff protocol.** `StrengthCore/Execution/WatchHandoff.swift` defines the
  `watch_handoff_operation` user-info envelope (one operation each, or an ordered file batch), the
  per-operation `watch_handoff_ack` result, and the `watch_handoff_capability` advertisement.
  Each operation carries the watch's original operation id (the idempotency key), timestamps,
  device id, device sequence, clock offset and plan watermark.
- **Watch sender (WP1).** `WatchExecutionEngine.handoffPendingOperations` runs after each local
  append and finish, and on launch, activation, reachability and capability changes. It marks the
  selected ledger entries attempted **before** sending, so events merged into a batch cannot grow an
  operation already on the wire under the same idempotency key. Small operations travel as
  per-operation `transferUserInfo`; if any pending operation exceeds the user-info bound, the
  whole ordered batch travels as one `transferFile`, so nothing is truncated and a file cannot
  overtake an earlier operation. Unacknowledged operations stay in the ledger and are re-sent on
  relaunch, a retry acknowledgement, or manual Retry with the same identity.
- **Acknowledgements.** The phone answers `accepted` (durably owned by the phone, including held),
  `retry` (transient; keep and re-send) or `rejected` (terminal; keep as unsent with code and
  message). The watch removes a ledger operation only on `accepted`. An accepted add-set the phone
  only holds keeps a negative-id optimistic row and a pending count until an authoritative snapshot
  replaces it; a committed receipt is folded into the current view rather than replacing it, so a
  stale idempotent receipt cannot drop newer work. A held-accepted finish records `phoneHeld`
  (not server-committed): the local session is finished, the ledger row is removed because the
  phone owns it, and the UI says "On iPhone — waiting to sync"; "Saved to the home server" and
  "Synced" appear only after a server-committed acknowledgement or authoritative completion.
- **Capability and rollback.** The phone advertises durable-handoff support over WatchConnectivity.
  While a watch has not heard it (a mixed pair or a rollback), the existing live relay remains the
  path. A revoked or missing pairing clears the cached capability, so the watch never hands work
  to a phone that revoked it. A revoked watch also refuses the relay and opens no new network
  session; the phone rejects a live relay from any sender that is not its live non-revoked link.
- **Phone receiver (WP2).** `WatchPairingCoordinator` receives user-info and file handoffs in one
  serial FIFO drain, verifies the envelope comes from the current non-revoked paired watch, drops
  stale, revoked or unknown senders without appending or committing, deduplicates by operation
  identity and only then acknowledges. An empty outbox commits through the existing relay path
  with the handoff context, so holdable failures keep the original key and provenance; pending
  outbox work makes the new operation append in order instead of leaping ahead. Add-sets are
  renumbered by the shared merge rule before commit, and the assigned index is remembered so a
  lost-ack re-send sends the identical body. A cold background wake before `AppModel` exists is
  handled at the WatchConnectivity boundary by `WatchHandoffInbox`, which validates the pairing
  from `PairedStore`, stores the operations with provenance in the phone capture and acknowledges
  held — never accepted on a storage failure. The next `AppModel` launch replays them, renumbering
  never-attempted add-sets against the fresh server snapshot, the optimistic rows and earlier
  queued sets before their first send.
- **Full watch ledger coverage (WP4, D-R8).** Corrections and removals are watch ledger operations
  (`.updateSet`/`.removeSet`) applied optimistically and committed by the phone, which also fixes
  the old direct-to-server correction path that a read-only watch credential could not commit. The
  wrist UI keeps its last-confirmed-set-only scope: no fallback to older sets, and pending sets
  stay undo-only. Online start persists a full plan snapshot from the phone push or a ready
  `plans/current` read and starts locally first whenever a matching snapshot exists, creating the
  session and start operation before any network write; a refused start clears the optimistic
  session. Abandon queues a durable `.abandon` operation before clearing the local session,
  preserves earlier unsent work and drains on relaunch. The capability advertises the full handoff
  operation set; an older phone keeps the baseline set, so corrections/removals stay unsent rather
  than lost and abandon falls back to the live relay. The capture schema is version 3 with an
  in-place migration.
- **Physical-device acceptance.** The WP6 scenarios were owner-confirmed on 2026-12-20
  ([record 21](../acceptance/device/21-offline-execution-reliability.md)); the fault-injection
  harness and automated matrix are recorded under WP5 below. On a mixed pair whose phone
  predates WP4, corrections and removals remain queued until the phone is updated; a rejected
  correction/removal keeps its optimistic row until a later authoritative snapshot; a later server
  refusal of a held write remains the phone's to surface; and a late add-set for a completed
  session with no server-active workout can still be preserved as `set_index_conflict` instead of
  renumbered.

## Fault-injection harness and automated matrix (2026-12-17, WP5)

WP5 makes the §7 matrix executable on an iPhone simulator with no Apple devices. It adds shared
test doubles only; the app's production behaviour is unchanged except for one replay fix the matrix
uncovered.

- **Shared seams.** `StrengthAppTests/FaultInjectionSupport.swift` provides `TestClock` (injected
  through the existing `now:` seams), `FaultWatchConnectivity` (the phone
  `WatchConnectivitySession` plus watch `WatchHandoffTransport`: queued and later delivery,
  duplication, reachability and capability flags, lost acknowledgements, continuation-driven
  waits), `FaultHTTPTransport` (scheduled transport errors, forced 4xx/5xx and forward-then-lost
  responses), the in-memory `FaultServerTransport` and `FaultTestData` promoted from the receiver
  suite (idempotent receipts, conflicts, gates and an injected-clock seven-day late window), and
  `CaptureStoreHarness` (temporary capture store with clock, queue saturation and deterministic
  write-failure injection). The receiver suite now uses the same shared server, connectivity and
  data doubles.
- **Automated matrix.** `OfflineFaultMatrixTransportTests`, `OfflineFaultMatrixLifecycleTests` and
  `OfflineFaultMatrixServerStateTests` cover every §7 row: delayed handoff, duplicate delivery, lost
  acknowledgement, oversize file fallback, watch/phone kills at each boundary, week-long absence
  with open/closed late windows, transport/5xx/4xx/idempotency/late-window server faults, phone and
  watch logging the same exercise (phone finishing first), queue-full and storage-write refusals for
  both devices. Expectations are event-driven, not sleeps or polling; the only timeout is a failure
  guard.
  The credential-wipe row was added on 2026-12-19: held watch finish ack → 401 read wipe →
  same-server re-pair → the preserved outbox syncs once with `X-Preserved-Pairing`, nothing lost
  or duplicated (`OfflineFaultMatrixLifecycleTests.testHeldAckCredentialWipeAndRePairSyncsOnce`).
- **Replay fix uncovered by the matrix.** A watch add-set held after a commit attempt whose response
  was lost was stored as never-attempted. Replay then renumbered it against the server's already
  committed set, changing the body under the same idempotency key and turning an idempotent replay
  into `idempotency_conflict`. `WatchPairingCoordinator.onHandoffOperationAttempted` now tells the
  phone the operation was already sent, so `AppModel` records `attemptedAt` before the outbox
  replays it; the retry keeps its exact body and the server's stored receipt absorbs it. The
  capture schema remains version 3, the handoff protocol version 1 and the server unchanged.

## Phone local-first write path (2026-12-17, WP3)

Every phone execution mutation now takes one durable path (OFFLINE-EXECUTION-RELIABILITY D-R1):

- **One entry point.** `StrengthCore/Offline/OfflineMutation.swift` defines `OfflineMutation` and
  `OfflineWorkoutProjection`; `OfflineCaptureStore.recordMutation(_:)` validates and appends one
  operation in a single atomic capture write covering start, add-set, correction, removal, form
  rating, execution change, telemetry, finish and abandon. The same write mints local ids, fills
  provenance, applies the kind's coalescing rule and writes the optimistic workout or
  execution-change overlay. The capture schema stays version 3.
- **Mutations return after the local write.** `AppModel` converts every network-first call site
  to the entry point and schedules one serialized drain; the drain is the only code that talks
  to the server. `knownOffline` remains for UI and read shortcuts only. Start always records the
  plan's `execution_id` and the athlete's `started_at`; the local session is the acknowledgement.
  A finish returns as durably queued and the server confirmation/report arrives from the drain.
- **Refusals stay visible.** A transport or 5xx failure leaves an operation pending with a retry.
  A definitive 4xx marks it conflict/failed with its message, keeps the optimistic row or change
  visible and never deletes the entry; an execution change is marked rejected for discard, and a
  refused start applies the existing plan recovery states. Replaying an acknowledgement merges
  still-pending operations onto the authoritative snapshot so unacknowledged rows stay visible.
- **Shared drain and handoff.** `syncOfflineCapture()` joins a running drain and requests one more
  pass for work appended while it ran; replay calls disable the legacy mutation journal for
  execution writes. `appendHandoffOperation` moved from the app target into `StrengthCore`, and
  handoff operations keep the watch's keys, timestamps and provenance.
- **Tests.** `Phase2ClientTests` adds a transport-blackholed test for start, one that records every
  non-terminal kind (add, correction, removal, form, execution change, telemetry, finish) and
  commits them on recovery, one for abandon, and one for preserved definitive rejections.
  Existing tests that asserted the old `knownOffline` network skip now assert local durability
  and drain behaviour.


## Credential wipe, revoked 403 and preserved replay (2026-12-19, amended by issue #40)

Canonical plan: portfolio `docs/plans/CREDENTIAL-WIPE-OFFLINE-WORK.md` (and the original issue
`StrengthApp#13`).

- **Credential invalidation preserves work.** HTTP 401 or a coded `403 device_revoked` (or explicit
  Forget) clears the token, device identity, watch link/session and authenticated read surfaces.
  `AppModel` no longer
  discards the mutation journal or calls `offlineStore.clear()`; the capture, outbox and journal
  are stamped with `serverId` and the pairing device id and stay on disk indefinitely until an
  explicit **Discard offline work** action (also available from Settings while unpaired). Forget
  warns when unsynced work exists.
- **Coordinator extraction (A1c #27/#28/#29/#30 and #31).** The forget/restore orchestration lives in
  `CredentialCoordinator` and the capture store/recovery state lives in
  `OfflineCaptureCoordinator`; the pending-mutation journal, mutation state and local-first queue
  live in `PendingMutationCoordinator`; the durable watch handoff receiver, outbox helpers and
  watch status/push glue live in `WatchHandoffCoordinator`; per-operation replay and
  failure/conflict semantics live in `OfflineReplayCoordinator`, and drain scheduling, ordering,
  start binding, retry and queue actions live in `OfflineDrainCoordinator`; `AppModel` remains
  the `ObservableObject` facade and workout/plan state owner. `CredentialCoordinatorTests`,
  `OfflineCaptureCoordinatorTests`, `PendingMutationCoordinatorTests` and
  `WatchHandoffCoordinatorTests` cover the coordinators, with
  `OfflineReplayCoordinatorTests` and `OfflineDrainCoordinatorTests` for the #31 slices;
  `OfflineCredentialWipeTests`,
  `OfflineRecoveryTests`, `WatchHandoffReceiverTests` and `WatchRelayGatewayTests` stay the
  model-level parity gates.
- **Revoked 403 is death; other 403s are permission.** The client decodes coded 403s into the
  server-error form with message/code. `isAuthenticationFailure` is true for 401 and
  `403 device_revoked` (codeless `device revoked` is accepted for legacy servers);
  `isPermissionFailure` excludes `device_revoked`. No permission 403 clears credentials,
  changes phase to pairing or drops work. A revoked credential keeps queued journal/outbox
  entries pending so the preserved pass retries after re-pairing; the watch reports
  `device_revoked` as `credentialsMissing` and keeps its ledger, while other coded 403s are
  permission stops.
- **Capture without a live session.** A preserved active workout and a still-valid cached
  server-issued plan remain available while unpaired, and set/correction/removal/form/finish/
  abandon/plan-change capture works with the stored pairing identity instead of a live session.
  A cached plan that has expired is surfaced as unsyncable and can only be discarded; the client
  never invents prescription content or retroactively creates a workout on the server.
- **Ownership and quarantine.** Pairing stamps the capture with the server identity; replay is
  gated on same-server re-pairing. Work whose `serverId` differs from the new pairing is
  quarantined (kept, never replayed or uploaded) until the owner discards it. Same-server replay
  sends the optional `X-Preserved-Pairing` header on the preserved-work mutation requests
  (start, workout mutations, prescriptions, HealthKit, illness and deload when journaled;
  watch minting stays exempt); the server accepts the old pairing's plans/origins and resolves
  receipts across the preserved lineage, while requests without the header keep the strict
  checks. The header is outside the body and carries no credential.
- **Held finish semantics.** The drain sends a held finish even when the server reports no active
  workout (same-pairing double completions are idempotent server-side), and a queued watch
  finish keeps its exact request body across retries. `FinishIntent` stores `pending | phoneHeld | serverCommitted`
  (legacy `serverAcked` still decodes/encodes for older builds, true only for commit). Both the
  durable handoff and live-relay held paths record `phoneHeld`, never a server commit; a held
  finish is never resent while uncommitted and reconciles to committed from an authoritative
  completion. The old test asserting held ⇒ `serverAcked == true` was replaced.
- **Tests.** `OfflineCredentialWipeTests` covers 401, permission 403 and `device_revoked` read
  preservation, session-less start and set capture, forget/discard and quarantine;
  `Issue40ContractTests` drives the shared edge-contract fixture (revoked, preserved-unknown on
  workout and non-workout preserved-work routes, idempotency-key-invalid, plan-consumed and
  double-finish cases); `IOSAPIClientTests` covers the 401/403 split;
  the new fault-matrix row covers held ack + credential wipe + re-pair; watch tests cover the
  held/committed state, relaunch, authoritative completion and 403 handling. Server tests live
  in `strength-training-app/tests/test_ios_preserved_replay.py`.

## Frozen bodies, fresh correction keys and explicit set targets (2026-12-19, issue #16)

- **A drain sends what it claimed.** `OfflineCaptureStore.claimForSend(_:)` reads an operation's
  current body and marks it attempted in one write. The phone and watch drains send that body, so
  telemetry merged into a still-unattempted batch before the claim is included and telemetry
  appended after the claim becomes a new operation. A background handoff write during a pass is
  drained by a follow-up pass. The store rejects every body change to an attempted entry; a
  changed body is a new operation with a new idempotency key.
- **Corrections use fresh keys.** Phone edits no longer derive their key from set id and values.
  A -> B -> A is three operations and the final A applies instead of replaying the first A's
  receipt; a lost-response retry reuses the id stored with the queued operation. Attempted
  phone-local add-sets are no longer rewritten: the edit is refused until the add resolves.
- **Watch rewrites re-key.** A set-index-collision recovery replaces the attempted operation in
  place with a new operation id, migrating the local-set identity on unattempted telemetry and the
  session mapping. Telemetry enrichment is frozen into the queued body before the first attempt;
  sending and handoff no longer add `set_id`. Network-first and offline watch starts use distinct
  keys because their request bodies differ.
- **Targets are not guessed.** An acknowledged add-set records the server set id resolved from
  the new set in the response, filtered by the performed values and origin, with plan item and
  index as tie-breakers. Ambiguous results stay unresolved. The local mapping is stored in the
  capture (`localSetMappings`) and used for later corrections/removals; the old highest-set-id
  and exercise-plus-index twin guesses are gone.
- **Conflict state survives a pass.** A pass that skips conflicted or failed work no longer clears
  `isOffline` or the conflict summary; a successful read does not hide refused work either. Tests
  in `OfflineIssue16Tests` cover the mid-pass merge, the 409 double, attempted-body immutability,
  fresh correction keys, target resolution and conflict persistence.

## Issue 14 — relay error fidelity and watch conflicts (2026-12-19)

- **Faithful relay errors.** `WatchRelayResponse` and `WatchHandoffAck` carry the server's optional
  error status, fields and details alongside its code and message. The phone forwards them from
  `APIError`; the watch reconstructs the typed error instead of a synthetic
  `.server(400, "relay_failed")`. A legacy phone that sends only a known code still maps to its
  status (for example `set_index_conflict` to 400 and `workout_not_active` to 409); a reply with
  neither status nor code keeps the old `relay_failed` fallback. New optional fields leave the
  wire format and the handoff protocol version unchanged.
- **One recovery pipeline.** Live-relay failures and durable-handoff rejections feed the same
  `handleFlushFailure`. A relayed `set_index_conflict` on an add-set is renumbered and resent under
  a fresh operation id; a 409 finish is settled as server-committed only when the server's
  `details.status` is `completed`. The retired `plan_consumed` and `plan_item_mismatch` recoveries
  are gone and surface as conflicts.
- **Phone-owned relay 401.** Relayed execution writes commit with the phone's credential, so a 401
  on that path is the phone's auth failure: the phone runs its own invalidation path and returns a
  retryable reply, and the watch keeps its own credential and operation. A coded 403 other than
  `device_revoked` is a permission refusal that keeps the operation pending;
  `device_revoked` is credential death. The relayed bootstrap read still carries the watch
  token, so its 401 remains faithful to the watch.
- **Persisted, counted conflicts.** Conflict operations keep their status and code in the ledger and
  survive relaunch. `pendingCount` includes unresolved conflicts for the active (or just-finished)
  workout, and `WatchWorkoutStatus.conflictCount` reports the same count to a new phone; the phone
  will not settle a reconciliation window while either is nonzero. Conflicts for an older workout
  stay visible but do not block a new session. `finish()` refuses while blocking conflicts exist.
  The watch lists each conflict with the server's message and code and offers **Retry** (same
  operation identity; safe to replay) or **Discard** (after confirmation; removes the local effect
  and reconciles with the server).

## Issue 15 — live-relay authorisation (2026-12-19)

- **Live relay gated at receive.** The phone accepts a live-relay message only when the current
  watch link is live and non-revoked and the request's device id matches it. A missing, stale or
  revoked sender gets a non-retryable 403 `watch_not_authorized`; the wrist keeps its queued work.
  Every watch build that can use the relay has sent its device id since the relay was introduced,
  so a missing id is rejected rather than trusted.
- **Phone-owned bootstrap.** The relayed bootstrap now uses the phone's pinned Home session like
  every other relayed operation. The watch-supplied base URL and token are ignored, so a relay
  message cannot make the phone call a watch-chosen origin or forward a watch-chosen credential.
  A relayed bootstrap 401 is therefore the phone's credential failure (retryable, reported to the
  phone), the same as a write.
- **Token-free writes.** A new watch sends an empty token on live-relay writes; the token remains
  only on the bootstrap read for compatibility with older phones. The phone already ignored it for
  writes. A new phone ignores both the watch-supplied origin and token, so an older watch still
  works; a new watch still decodes against an older phone.
- **Tokenless context after ack.** Once the watch acknowledges a credential, the phone overwrites
  the single application-context slot with a tokenless ready context. Duplicate acks do not resend
  it and a newer pending token is never clobbered; the watch policy ignores the tokenless context
  and keeps its own Keychain token.
- **Fail-closed revocation.** The phone marks the link revoked and tells the watch before the
  server round trip. A failed or lost server confirmation leaves the link closed locally and is
  retried on foreground; a delayed ready acknowledgement cannot resurrect a revoked link. Held
  watch operations in the phone outbox are quarantined as conflicts (`watch_revoked`, 403)
  instead of replaying under the phone credential.
- **Watch stops sending.** A revoked watch refuses live-relay and durable-handoff sends and opens
  no new network session. The credential store's live-token test governs handoff and session
  creation; the relay additionally refuses a revoked credential while still allowing the legacy
  fallback for a live credential whose token is missing.

## Issue 34 — watch sessionless capture (2026-12-19)

- **Capture no longer needs a live credential.** Watch start, log-set, finish, correction,
  removal and form capture queue to the local ledger first and attempt a flush only when a usable
  session exists. A start still requires a still-valid server-issued cached plan; absent or expired
  work is not invented and only surfaces the pairing copy. The Today screen keeps that valid cached
  plan after a 401/token wipe or revocation, so the athlete can start or continue and sees the
  queued state instead of an empty screen.
- **Visible queued state.** When the watch has pending work but no usable session, the session and
  finish status text says it is saved on the watch and to pair the iPhone to sync. The manual Retry
  shows the same message instead of doing nothing.
- **Re-pair drains immediately.** Applying a usable credential (a new token or a re-pair with a new
  watch device id) triggers a drain/reconcile without waiting for the next activation. A re-pair
  mints a new watch device id and revokes the old one, so before sending, never-attempted local
  entries adopt the current watch identity in one ledger write (including an explicit add-set
  origin when the body already carries one). Attempted entries keep their original body and
  idempotency key, because changing those under the same key would risk a same-key /
  different-body conflict; they stay for reconciliation or explicit resolution.
- **Tests.** `Issue34WatchSessionlessCaptureTests` covers a sessionless start from a cached plan,
  a log-set relayed after a re-pair under the new watch identity and the same idempotency key,
  and finish/correction/removal/form capture with no session and no network call. The watch
  controller is watch-target code and is not linked into the iPhone test bundle, so these tests
  exercise the engine seam it calls; the watch scheme compiles the controller with warnings as
  errors.

## Issue 34 — live-relay body and key stability (2026-12-19)

- **One body per add-set key.** The phone's live relay now consults and updates the same persisted
  operation-id-to-index map the durable handoff path uses before every add-set attempt, including
  retries without durable handoff. A retry after a lost acknowledgement therefore sends the
  identical renumbered body under the original idempotency key, and the server receipt absorbs it
  instead of answering an idempotency conflict. The in-memory server-set-id map remains only a
  lookup for later corrections and telemetry enrichment; it is not the replay identity.
- **Held-live keeps the attempted body.** A holdable live-relay failure queues the exact effective
  body that was sent (including its renumbered index) and marks the phone outbox entry attempted.
  The drain then skips renumbering for that entry and repeats the same key/body. A held entry is
  no longer built from the watch's pre-renumber request with `attemptedAt == nil`.
- **OK relay with no body is not a conflict.** `IOSAPIClient.relayed<T>` treats an `ok: true`
  reply with a nil payload as a retryable decode failure rather than a 400 `relay_failed`
  conflict. Start, correction, removal, execution-events, abandon and bootstrap therefore keep
  the queued operation pending and retry under the same key; a phone that committed the write but
  failed to encode its reply can no longer strand it as refused. The held-specific add-set, form
  and finish paths keep their nil-as-held handling.
- **Tests.** `WatchRelayTests` covers the retryable result for every generic relayed operation,
  `WatchRelayGatewayTests` covers a lost live-relay add-set acknowledgement replaying the same
  renumbered body, `WatchHandoffReceiverTests` covers a held-live add-set keeping the renumbered
  body and attempted state before its replay, and `Issue34WatchSessionlessCaptureTests` covers a
  committed correction whose relay reply carries no body.

## Issue 34 — journal quarantine and settlement (2026-12-19)

- **A journal conflict gates only its workout.** The drain refreshes and replays the journal, then
  maps every unresolved (pending or conflicted) entry to the outbox work it can affect. Workout-
  scoped entries gate that workout; a start entry maps through its issued plan id to the active or
  queued start for that plan; entries without a workout target (prescription, HealthKit, illness,
  explanation) gate nothing. Outbox work for another workout still drains. The journal entry stays
  visible for retry or discard, and resolving or discarding it schedules another drain.
- **One replay authority per relayed watch write.** Relayed start, correction, removal and abandon
  now pass `journaling: false` and drop any journal entry for the operation key, matching add-set,
  form, finish and telemetry. A live relay can no longer leave a second journal copy that retries
  alongside the watch ledger.
- **Settlement needs a server-committed finish for this workout.** The watch status must name the
  completed workout and have `finishAcknowledged == true`, with no pending work or unresolved
  conflict. The phone also requires its outbox to hold no operation for the workout and its journal
  to hold no entry for the workout (or its issued plan for a start). A nil-workout `0/0` status,
  a phone-held finish, or an unreadable watch ledger can no longer close the reconciliation window.
- **Monotonic status and truthful reporting.** The phone ignores a watch heartbeat older than the
  latest `updatedAt`. The watch suppresses its status while `restore()` throws, retries the
  restore on activation, and reports only after it succeeds. The phone-side status comparison and
  settlement guards, and the drain/journal paths, are covered by `WatchPairingTests`,
  `WatchHandoffCoordinatorTests`, `WatchRelayGatewayTests` and `Phase2AppModelTests`; the
  controller is watch-target code compiled with the watch scheme.

## Issue 34 — structured set-index conflict (2026-12-19)

- **The server names the conflict.** A set that reuses an exercise/index with a different payload
  is `400 set_index_conflict` on the iOS API (same message text as before), not
  `400 validation_failed`. Old and new clients decode the same envelope.
- **The watch recovers from both shapes.** The recovery predicate accepts the structured
  `set_index_conflict` code and, during the upgrade window, the legacy
  `validation_failed` envelope whose message starts with `set_index_conflict`. Both renumber the
  add-set and resend under a fresh operation id. The phone relay's fake server now emits the
  structured shape; `Issue14WatchRecoveryTests` covers both shapes.

## Issue 34 — recovery restorations (2026-12-19)

- **Legacy off-plan fallback restored.** A `409 plan_item_mismatch` on a replayed older plan is
  rewritten once with `plan_item_index = null`; the set, its performed values and its original
  index survive, and `offPlanNoted` shows the note. New plans never receive this refusal (the
  server keeps a stale index as extra work), so this is compatibility only.
- **A same-workout consumed start keeps the session.** A `410 plan_consumed` whose
  `details.workout_id` names the start's execution, while the optimistic session is still present,
  acknowledges and drops the start so queued sets continue. A `plan_consumed` that does not name
  this execution, or arrives after the session was cleared, stays a visible conflict.
- **A retried start can recreate its session.** The ledger marks a start retried from a conflict
  (`retryAdoptsStartReceipt`). If that retry returns a workout, the watch rebuilds the session
  record and active workout, re-materializes queued add-sets (all unacknowledged sets when a
  phone-held acknowledgement carries no body), adopts the server's active or remotely-ended phase,
  and the controller restarts Health liveness for an active session after a retry, drain or
  handoff acknowledgement. The success receipt is no longer discarded for lack of a session.
- **Both delivery paths restore.** Live relay and durable handoff both drop a same-workout consumed
  start and rewrite a legacy `plan_item_mismatch` off-plan. Durable handoff additionally adopts a
  bodyless held start acknowledgement by rebuilding from the cached plan and the ledger.
- **Finish-409 evidence and cap order.** The server iOS workflow test and API reference now record
  that a finish `409 workout_not_active` carries `details.status`; the ack factory drops field
  messages before details so that status survives the size cap.
- **Remaining terminal cases.** A genuine `plan_consumed` (different execution or no matching
  details) stays a visible conflict; the conflict list shows the server message and code, with
  explicit Retry and Discard. The conflict controller is watch-target code compiled with the watch
  scheme, not exercised by the iPhone unit target.
- **Tests.** `WatchExecutionEngineTests` covers the legacy off-plan rewrite, the consumed-start
  drop and retried-start adoption; `Issue14WatchRecoveryTests` covers the relay and durable-handoff
  versions of all three plus the bodyless held start ack; `WatchHandoffReceiverTests` covers the
  oversize ack retaining details; the server `test_ios_workflow.py` asserts the finish conflict's
  details.

## Issue 34 — handoff telemetry enrichment and loader scope (2026-12-19)

- **Watch set completions gain the committed server set id.** The watch still freezes its queued
  event body before its first attempt, so a watch `set_completed` is stored without a `set_id`.
  When the phone commits the matching watch add-set it records the server id under that watch
  operation id in `localSetMappings` (including on the direct relay path) and enriches every
  queued, never-attempted telemetry batch whose `local_set_id` matches. The direct relay of an
  event batch and the held-event path apply the same mapping before the first send, and the drain
  enriches a queued batch before claiming it, so a mapping survives relaunch and late delivery.
  Attempted batches are never rewritten; the watch's own enrichment for direct-server sends is
  unchanged.
- **Authenticated loaders are session-scoped and latest-wins.** `LoaderGuards` gives each loader a
  ticket carrying the session generation and the latest request for its key. Exercise detail no
  longer drops exercise B behind an in-flight load for A, a Progress window change supersedes the
  in-flight request, and a History refresh supersedes a load; ordinary pagination stays
  single-flight. Stale results and errors are ignored, and a stale loader's 401 cannot unpair a
  newer session because credential invalidation is skipped for a stale ticket.
- **Tests.** `Issue34LoaderTests` covers the exercise B load, Progress window change, History
  refresh and the stale-401 session guard; `WatchHandoffReceiverTests` covers the held and direct
  watch set-completion set-id paths. The phone's `WatchPairingTests`, relay and offline coordinator
  suites stay green.

## Issue 34 residuals and issue 40 contract edges (2026-12-19)

- **Capture, errors and handoff.** Watch set capture no longer requires a live credential;
  controller-local refusal/conflict messages survive `sync()`, a start without a session or
  cached plan sets its error instead of returning silently, and handoff drains work with no
  watch credential. Collision renumbering keeps the set pending when its read is unreachable
  instead of freezing a conflict. The background handoff inbox uses the remembered persisted
  set index, the durable memory is shared with the live path, and it no longer evicts entries at
  256. A storage failure while marking an operation attempted is surfaced rather than swallowed.
- **Deterministic bodies and keys.** A watch start key includes its recorded `startedAt`; a
  retried finish reuses its queued body instead of changing the hash under the same key; a
  successful retried start cannot overwrite a newer live workout view; an acknowledged-row
  removal failure stops the pass instead of resending forever.
- **Settlement and heartbeats.** Watch settlement reads the mutation journal fresh and can settle
  a completed session after its summary was dismissed. Equal-timestamp conflicting status
  heartbeats are ignored, and the watch publishes strictly increasing heartbeat instants so a
  backwards clock cannot freeze the phone's status view. The watch window settles only when the
  phone has no pending outbox or journal work for that workout.
- **HealthKit and revocation.** An unexpected HealthKit session end reports a foreground-only
  banner; a watch-owned Health save waits for the server-committed finish and finalizes when the
  commit arrives. `403 device_revoked` is credential death (wipe and preserve), while other coded
  403s remain permission refusals; a revoked credential context is never deferred behind a
  home-server change.
- **Remaining for follow-up in issue #34:** the watch ledger still does not carry a server
  identity/owner stamp for cross-server quarantine; collision renumbering still needs a direct
  `today` read (no phone-relay fallback); and `plan_consumed` recovery still requires
  `details.workout_id`. These are preserved/retryable, not silent data loss.

## Issue 42 — loader lifecycle and phone start replay (2026-12-19)

- **Session replacement releases dropped loaders.** Assigning a new live session increments the
  loader generation and clears the History, catalogue, exercise-detail, exercise-history and
  Progress loading flags. A stale completion can no longer leave those flags set and block the
  next load. The catalogue begins its ticket before the cached-catalogue Spotlight await, so a
  session switch during that await cannot stamp an old-session request as current; its stale 401
  is ignored like the other guarded loaders. `loadLongevity` and `refreshExecutionView` now carry
  tickets too, and the execution view re-checks the still-active workout after the await.
- **A phone start receipt obeys the watch's newer-workout rule.** When a manually retried old
  start returns after the phone has opened another active workout, the stale start operation is
  settled and removed without replacing the newer active view, cached plan, catalogue, workout
  card or watch state. The watch's analogous `retryAdoptsStartReceipt` guard is unchanged.
- **Tests.** `Issue34LoaderTests` adds catalogue session-switch/stale-401, stale-longevity and
  stale-execution-view cases; `OfflineDrainCoordinatorTests` adds the retried-old-start against a
  newer active workout. The AppModel structural budget remains 4344 code lines.

## Issue 6 — manual-workout recovery for a refused start (2026-12-20)

- **Eligible refusals only.** When the drain replays a queued start and the server
  definitively refuses it because the issued plan can no longer bind —
  `plan_expired`, `plan_superseded`, `plan_not_found`, `plan_not_executable` or
  `plan_not_bindable` — the start stays in the outbox as a conflict with the refusal's
  status and code persisted, and Today offers **Save as manual workout** above the
  Offline capture section, with a summary of exactly what confirming would save.
  `plan_consumed` is split three ways: naming this execution settles the start and its
  dependents replay normally; naming a different workout offers; naming none is verified
  with `GET .../execution` (404 offers, 200 settles, anything else offers nothing and is
  rechecked on a later drain). Authentication and permission refusals, transport and
  decoding failures, 5xx, 408 and 429, codeless refusals and every other code never
  offer; 408/429 keep the start pending instead of conflicting it, while a permission
  refusal remains a visible conflict with its status and code. No offer is derived for a
  group holding an abandon or for a quarantined capture.
- **The group is gated.** Dependent operations of an eligible (or still-unverified
  consumed) group stay pending and pristine — the drain skips them — until the athlete
  confirms or declines, instead of replaying into a workout the server never bound and
  conflicting one by one. Incoming watch handoff work is likewise held into the group
  rather than relayed.
- **Confirm transforms, decline discards exactly the group.** Confirming atomically
  replaces the group with one pending `manualCompletion` operation whose id is derived
  deterministically from the refused start's operation id, and schedules the drain.
  Nothing is sent before confirmation. The drain posts the folded group to
  `POST api/ios/v1/workouts/manual-recovery` (phone-only, journaling off like start
  replay, `X-Preserved-Pairing` honoured); the acknowledgement removes the operation,
  refreshes Today and history, never clears a newer active workout, and writes no second
  HealthKit workout. A transient or authentication failure keeps it pending; a
  definitive refusal is a visible conflict with the ordinary retry and discard.
  Declining discards exactly the group's operations in reverse ledger order behind a
  confirmation alert; other queued work is untouched.
- **The fold.** `ManualSaveOfferBuilder` (StrengthCore) folds the group in ledger order:
  add-sets become the saved sets (origin from the body, else the operation's device),
  corrections and removals naming a group set — by local id, or by a server id the local
  mappings tie to a group add-set — fold into it, and unapplied corrections are warned
  about in the summary and kept in the request's `source_operation_ids` audit list. All
  form ratings are sent (the summary shows the latest per exercise), execution events
  travel verbatim, execution changes travel as audit, and the finish supplies the end
  fields; without a finish the end is derived from the last captured activity, labelled
  as such, and `not_recorded` is true. Session type and date come from the cached plan
  or active workout when present and are preserved on the refused start when the refusal
  retires them.
- **Watch handoff.** A handoff envelope's start refused for an eligible reason is held
  on the phone as a conflict with its code and status and acknowledged held, so the
  watch's later operations join the group and the offer appears on iOS; a watch finish
  joins a conflicted-start group too. A live-relay start with no envelope keeps today's
  behaviour and stays watch-side. The watch never authors a manual completion and the
  handoff never carries one.
- **Tests.** `ManualSaveOfferTests` pins the fold, origins, no-finish derivation,
  abandon/quarantine suppression, zero sets, gating and the classification table;
  `OfflineDrainCoordinatorTests` pins eligible-code offer/persist/gate, ineligible and
  retryable refusals, `plan_consumed` three ways plus verification recheck, the confirm
  transform with its derived key and preserved header, manual-save failure states and
  the scoped decline; `Phase2ClientTests` pins the request body, headers and tolerant
  response decoding; `OfflineCaptureTests` pins the codable round-trip and pre-feature
  capture decoding; `WatchHandoffCoordinatorTests` pins the refused-start hold. Written
  on a Linux VM without Swift/Xcode: not compiled or run there, and the Today layout is
  unverified in portrait and landscape until the Mac gate runs.

## Status and accepted limitations

**Closed 2026-11-23 for C1/C2.** Physical-device user testing was done and owner-confirmed
2026-11-25 ([record](../acceptance/device/14-offline-execution.md)). The 2026-12-13 follow-up
(P6 above, and the packages after it) is not covered by that closure; the offline execution
reliability follow-up's WP6 physical-device acceptance was owner-confirmed on 2026-12-20
([record 21](../acceptance/device/21-offline-execution-reliability.md)), while the separate §22
checklist remains unrun and waived.
The server is deployed at `34e7f29` and the app build is installed and user-tested (owner-confirmed 2026-11-25). Keep old app installs short-lived: they cannot request a new plan or substitute.

**WP1/WP2 of the offline execution reliability follow-up (2026-12-17).** The durable handoff and
phone receiver above are implemented in `StrengthApp` `818c9b4` and pass the MacBook client gate:
both schemes built with zero compiler warnings, `scripts/ci.sh` ran 850 tests (4 known simulator
skips, 0 failures). That was automated evidence only; the shared plan's §7/WP6 physical-device
acceptance was later owner-confirmed on 2026-12-20.

**WP4 full watch ledger coverage (2026-12-17, D-R8).** Corrections, removals, online start and
abandon are ledger-first in `StrengthApp` `442ea59`; the MacBook client gate is green there at 914
tests (4 known simulator skips, 0 failures) with zero compiler warnings. Automated evidence only;
the WP6 physical-device scenarios were later owner-confirmed 2026-12-20.

**WP3 phone local-first write path (2026-12-17).** Every phone execution mutation above is
ledger-first through one store entry point; the MacBook client gate is green at 918 tests (4 known
simulator skips, 0 failures) with zero compiler warnings and both schemes built. Automated evidence
only; the WP6 physical-device scenarios were later owner-confirmed 2026-12-20.

**WP5 fault-injection harness and automated matrix (2026-12-17).** The shared seams and the §7
matrix above are implemented in `StrengthApp` `280f3ca`; the MacBook client gate is green there at
939 tests (4 known simulator skips, 0 failures) with zero compiler warnings and both schemes built.
Automated evidence only; the WP6 physical-device scenarios were later owner-confirmed 2026-12-20.

Accepted limitations:

- Watch-authored **new exercise additions** remain phone-only; the watch can log extra sets and
  consume phone-authored additions.
- The phone remains the only server committer and the watch token is read-only for execution. With
  the durable handoff, the watch records first and hands work to the phone through a
  system-queued WatchConnectivity transfer; a queued operation no longer requires the phone to be
  reachable, or the watch app to be awake, at that instant. Delivery timing is controlled by the
  OS; the physical-device acceptance was owner-confirmed 2026-12-20
  ([record 21](../acceptance/device/21-offline-execution-reliability.md)).
- The phone HealthKit save asks for workout write when the grant is undetermined. A denied or
  failed save leaves the server record intact and is shown in the session report and Settings.
- The live relay still requires both apps active; it remains the fast path and the fallback when
  the phone has not advertised durable handoff or when an older phone lacks the WP4 handoff
  operations. On such a mixed pair, watch corrections and removals stay queued until the phone is
  updated, and abandon uses the live relay. Phone execution mutations are local-first through the
  WP3 ledger path.
- Phone-recorded sets reach the watch on the push that follows each save; a payload dropped while
  the watch is unreachable costs one stale view until its next foreground refresh.


## Telemetry enrichment boundary

Execution-event batches are enriched with the phone's local-to-server set mapping immediately before the batch is claimed for replay. Only an unattempted batch may be rewritten: after an HTTP attempt, its operation id and exact encoded body are immutable because the server may already have committed it and stored an idempotency receipt.

Consequently, if a set mapping arrives after a telemetry batch was attempted, or the phone is offline and cannot establish the mapping before the attempt, the event may be accepted without `set_id`. The set itself remains durable and is not affected; the limitation is loss of the optional event-to-set/heart-rate association. The client deliberately does not rewrite or resend the attempted event body under the same key. A future protocol that needs complete linkage must provide a server-supported event correction/association operation with its own idempotency identity.
