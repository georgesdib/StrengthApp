# Unified offline execution — client implementation

This is the client-owned implementation note for the cross-repository plan
[Unified offline workout execution](https://github.com/georgesdib/strength-app/blob/offline-execution/docs/plans/UNIFIED-OFFLINE-EXECUTION.md)
(C1 and C2 of its MacBook handout). The plan and the iOS/watch contract stay canonical in the
portfolio repository; this file records only what the app does.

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
  The acknowledged server id is recorded in a per-device `LocalSetMap`. If the watch has to write
  directly to the server and receives `set_index_conflict`, it reads the active workout, renumbers
  the queued set the same way, and retries once instead of dropping it.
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
- **A pending set is corrected in place.** A set that has not synced has no server identity, so the
  correction rewrites the queued add instead of enqueuing an update for an id the server has never
  seen. The Edit button now appears for those rows too.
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
  stale idempotent receipt cannot drop newer work. A held-accepted finish marks the local session
  finished; sync status shows "Waiting for iPhone · N queued" or "Offline · N queued" and claims
  "Synced" only after an authoritative confirmation.
- **Capability and rollback.** The phone advertises durable-handoff support over WatchConnectivity.
  While a watch has not heard it (a mixed pair or a rollback), the existing live relay remains the
  path. A revoked or missing pairing clears the cached capability, so the watch never hands work
  to a phone that revoked it.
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
- **Not yet covered.** Physical-device acceptance is WP6; the fault-injection harness and automated
  matrix are recorded under WP5 below. On a mixed pair whose phone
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


## Status and accepted limitations

**Closed 2026-11-23 for C1/C2.** Physical-device user testing was done and owner-confirmed
2026-11-25 ([record](../acceptance/device/14-offline-execution.md)). The 2026-12-13 follow-up
(P6 above, and the packages after it) is not covered by that closure.
The server is deployed at `34e7f29` and the app build is installed and user-tested (owner-confirmed 2026-11-25). Keep old app installs short-lived: they cannot request a new plan or substitute.

**WP1/WP2 of the offline execution reliability follow-up (2026-12-17).** The durable handoff and
phone receiver above are implemented in `StrengthApp` `818c9b4` and pass the MacBook client gate:
both schemes built with zero compiler warnings, `scripts/ci.sh` ran 850 tests (4 known simulator
skips, 0 failures). That is automated evidence only: the physical-device scenarios in the shared
plan (§7/WP6) and the outstanding §22 device acceptance are not closed by it.

**WP4 full watch ledger coverage (2026-12-17, D-R8).** Corrections, removals, online start and
abandon are ledger-first in `StrengthApp` `442ea59`; the MacBook client gate is green there at 914
tests (4 known simulator skips, 0 failures) with zero compiler warnings. Automated evidence only:
the physical-device scenarios and the outstanding §22 device acceptance remain WP6.

**WP3 phone local-first write path (2026-12-17).** Every phone execution mutation above is
ledger-first through one store entry point; the MacBook client gate is green at 918 tests (4 known
simulator skips, 0 failures) with zero compiler warnings and both schemes built. Automated evidence
only: the physical-device scenarios and the outstanding §22 device acceptance remain WP6.

**WP5 fault-injection harness and automated matrix (2026-12-17).** The shared seams and the §7
matrix above are implemented in `StrengthApp` `280f3ca`; the MacBook client gate is green there at
939 tests (4 known simulator skips, 0 failures) with zero compiler warnings and both schemes built.
Automated evidence only: the physical-device scenarios (WP6) and the outstanding §22 device
acceptance remain open.

Accepted limitations:

- Watch-authored **new exercise additions** remain phone-only; the watch can log extra sets and
  consume phone-authored additions.
- The phone remains the only server committer and the watch token is read-only for execution. With
  the durable handoff, the watch records first and hands work to the phone through a
  system-queued WatchConnectivity transfer; a queued operation no longer requires the phone to be
  reachable, or the watch app to be awake, at that instant. Delivery timing is controlled by the
  OS and is not yet physically device-accepted.
- The phone HealthKit save asks for workout write when the grant is undetermined. A denied or
  failed save leaves the server record intact and is shown in the session report and Settings.
- The live relay still requires both apps active; it remains the fast path and the fallback when
  the phone has not advertised durable handoff or when an older phone lacks the WP4 handoff
  operations. On such a mixed pair, watch corrections and removals stay queued until the phone is
  updated, and abandon uses the live relay. Phone execution mutations are local-first through the
  WP3 ledger path.
- Phone-recorded sets reach the watch on the push that follows each save; a payload dropped while
  the watch is unreachable costs one stale view until its next foreground refresh.
