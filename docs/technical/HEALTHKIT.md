# HEALTHKIT — CURRENT STATE

**Status:** describes the development behaviour on 2026-12-06; physical acceptance of the
active-energy read scope and saved-workout calories was closed by owner decision (see
`DEVICE-ACCEPTANCE.md` record 14). The cardio stage is
**implemented and deployed**, not proposed. This is a client-owned document: it describes what the
phone and watch do with HealthKit. Server behaviour is owned by the backend and the shared contract
in the [Phase 3A contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-PHASE-3A-CONTRACT.md).

Read this before changing any HealthKit code.

## 1. What the app touches today

| Surface | Reads | Writes |
|---|---|---|
| iPhone — bodyweight | Body mass | Nothing |
| iPhone — recorded activity | Workouts, heart rate, active energy, VO₂max, workout effort score, Apple's average METs, step count, standing time | One strength-training workout when a session finishes and the watch was not recording |
| Watch — workout execution | Workouts (duplicate check), heart rate and active energy during a running workout session | One strength-training workout, one workout effort score; also when the phone finishes a session it recorded |

### Authorisation ownership

- **One coordinator per device.** `PhoneHealthKitAuthorizationCoordinator` owns the phone's single
  full specification and a workout-write-only profile. `WatchHealthKitAuthorizationCoordinator`
  owns the watch's required and optional write types. The bodyweight service and finish writer
  delegate; the activity service only reads under the same grant and never builds a request.
- **The phone full request** is body mass, workouts, heart rate, active energy, VO₂max, steps,
  Apple stand time and workout effort score read, plus workout write. HRV SDNN and resting heart
  rate are deliberately **not** requested: this client does not read them. The request is issued
  only from the HealthKit switch and **Sync now**.
- **The phone finish request** is workout write only. Finishing never widens the read consent.
- **The watch request** is workout and effort write, and workouts, heart rate and active energy
  read. The workout read is required for the finaliser's existence check; write access alone does
  not permit that query. Workout write is required to start; effort write is optional and its
  denial is shown in Watch Settings without blocking a session.
- Read authorisation cannot be queried per type, so a completed request is not proof of read
  access. Write authorisation is queryable; only the write paths use
  `authorizationStatus(for:)`.

The two iPhone halves run as **one sync**. The HealthKit switch asks for the full specification
above in one prompt; the finish writer also asks for workout write on its own when HealthKit has no
decision yet, so saving the session does not depend on that switch. The switch can be enabled when
either the bodyweight/readiness or the recorded-activity capability is present; an activity-only
server simply skips the bodyweight half. The sync then runs at most once per server day when the app opens: the stamp
is scoped to the backend identity, so re-pairing starts a fresh day, and a run that does not
complete is not stamped, so the next activation retries it. **Sync now** in Settings or on the
Cardio screen forces a run; the automatic run never prompts. An unchanged bodyweight sample is not
re-posted, because the server already holds it by HealthKit UUID.

A locked iPhone is not a sync failure. HealthKit refuses the read with
`HKError.errorDatabaseInaccessible` while the store's data is protected, so the run is not stamped
and nothing is shown on Today: the next activation, after the unlock, retries it. Both halves map
that one code through `HealthKitStoreLock`, so a locked phone never produces an error banner. The
sync also owns any banner it does raise: a failed run puts its message on Today, and the next run
that completes clears exactly that message, so it no longer survives until the app is relaunched.

Because read authorisation cannot be queried per type, the watch coordinator requests its full
scope at app open and at session start; HealthKit prompts only for types that are still
undetermined. That is how a newly added scope (active energy) reaches someone who already granted
workout access.

The live builder owns the save. The watch saves its workout whenever it recorded the session, so
the heart rate and active energy stay on the record. When the phone finishes a session the watch
was recording, the phone sends the local session-end message with `ended_at`; the watch finishes
its live builder at that instant and the phone skips its own, sample-less record. The phone writes
through `PhoneHealthKitWorkoutWriter` only when the watch was not recording, or when the handoff
could not be queued or its heartbeat is stale. Both devices may still save if both finish
independently, and neither deletes, merges or corrects a HealthKit record.

If the watch's live builder reaches `unsaved`, it reports the interval to the phone once. The
phone writes a minimal fallback (no HR samples) using the watch session's UUID as the HealthKit
external UUID, so the watch's own existence check can recognise the record. The phone then tells
the watch, which marks its pending save satisfied; the watch also holds Try again for a short
acknowledgement window so a tap cannot race the fallback. The watch says **Saved on iPhone without
heart rate**, not **Saved to Health**.

The phone writer asks for workout write itself when `authorizationStatus(for: .workoutType())` is
`notDetermined`, so a person who never turned on the bodyweight/activity switch still gets the
workout saved. A denial is not deferred; the report and Settings show why the record is missing.

A bundle replacement clears the HealthKit record while the bodyweight opt-in (app defaults)
survives. The app no longer prompts on launch or foreground: the next explicit HealthKit action
(the switch or **Sync now**) requests the full specification, and the next finish requests workout
write, so the silent-save gap is closed without an unprompted sheet. HealthKit prompts only for
types still undetermined, so a granted or denied scope is never re-asked; a denial stays a Settings
matter. Both targets carry `NSHealthUpdateUsageDescription` because both request workout write;
without it HealthKit fails the request instead of showing the sheet.

## 2. iPhone — bodyweight read

- Read-only adapter (`HealthKitBodyweightService`): no writes, no observer queries, no background
  delivery. Its authorisation request asks for body mass read and the workout write the phone's
  finaliser needs; the single HealthKit switch also asks for the recorded-activity read types, so
  one switch owns every consent the phone needs.
- Query window: 30 days back to five minutes ahead of now; one newest bodyweight sample is chosen.
- The selected sample reports `eligible`, `stale` or `missing`; an empty result is never treated as
  denied access and never as zero.
- Uploaded as one `bodyweight_kg` sample to `POST api/ios/v1/healthkit/readiness` with sample
  identity and source provenance. The client never sends HRV or resting heart rate. The backend
  stores samples append-only and rejects a reused identity with changed immutable fields.

## 3. iPhone — recorded activity (incremental, post-cutoff only)

`HealthKitActivityService` implements the sync:

- **Backend scope.** The workout cursor, sample cursor, uploaded intervals and both quarantines
  describe what one backend database already has, so they are scoped to the backend identity the
  server issues at pairing (`HealthKitActivityServerIdentity`, derived from the paired device id,
  not the base URL). Home and Away are two routes to the same database and share one identity, so
  changing route keeps the cursors; pairing with a different database clears all five pieces of
  state, and a sync whose scope changed mid-flight cannot commit its batch. A missing stored
  identity (fresh install or upgrade) clears once, which costs one idempotent re-sync.
- **Workouts** since the workout cursor minus one day (idempotent re-send), never before
  `history_cutoff`; the server also rejects pre-cutoff workouts as defence in depth. The cursor
  advances after the server answers. A rejected workout key is quarantined and skipped, so one
  immutable conflict cannot stall every later workout. An older server that returns only a count
  keeps the conservative behaviour: hold the cursor and defer samples.
- **Active energy** is read from each uploaded workout's statistics and sent as
  `active_energy_kj`; absence is recorded as absence, never zero.
- **Uploaded workout intervals** are persisted (HealthKit UUID, start, end, ten-minute tail) so a
  sample that arrives after its workout has left the 24-hour workout query can still be attached.
  The first run after this build backfills the interval store from the sample window once.
- **Heart rate** inside each uploaded or previously uploaded workout and for ten minutes after its
  end, so recovery HR can be computed later. Samples after the workout end are labelled
  `association = "tail"`; the server retains them but excludes them from workout classification and
  time-in-zone. Background samples are never uploaded. A rejected sample key is quarantined and the
  sample cursor advances past it; without keys the cursor is held.
- **VO₂max** as a standalone metric, sent without a cutoff because the server deduplicates on time,
  value and method — that lets a sync fill a gap in the exported history without duplicating it.
- **Workout effort** (`HKMetadataKeyAverageMETs` and the effort score, 1–10) read from metadata and
  matched to its workout by interval; stored as `avg_mets` and `srpe`. Apple supplies them only for
  some recordings (the effort score is athlete-rated on the watch), so a missing value is stored as
  absent and the backend's cardio classification falls back to heart rate.
- **Steps per day and sitting time** as one already-averaged measurement per completed calendar
  week (Monday–Sunday), sent in the metrics array. Daily totals come from a
  `HKStatisticsCollectionQuery` (`cumulativeSum`) over that week. The window digest is the key, so
  a re-sync of the same week is a server-side no-op and a daily sync changes nothing until the week
  rolls over — a rolling window would mint a new row every day. Sitting has no HealthKit type: it
  is `24 h − appleStandTime`, clamped, with the derivation carried in `method`, and an iPhone-only
  athlete writes no row at all. A day without data is absent rather than zero, and a failed query
  yields no metric instead of an empty week.
- Uploads go to `POST api/ios/v1/healthkit/workouts` then `.../samples` (samples and metrics in the
  second call), each device-authenticated and idempotent on the HealthKit UUID. The response reports
  `created`, `existing`, `rejected`, `rejected_keys` (plus nested
  `metrics.written`/`metrics.skipped` on the sample call). The app inspects both responses and
  quarantines the named keys: their workout intervals and samples are filtered from later batches,
  while the cursors advance past them. A skipped metric is surfaced but does not hold a cursor
  because metrics are re-read on every sync. The Cardio and Settings screens show the partial counts
  and quarantined keys with a warning; the last partial sync and the quarantine survive relaunches.
  "Dismiss warning" clears the local skip list only — it does not restore the missing records.
  Recorded-activity uploads are cursor-driven and therefore bypass the bounded pending-mutation
  journal: a failed attempt is retried from the saved cursor, and the server deduplicates the
  re-sent items by HealthKit UUID. A legacy `healthkitActivity` journal entry cannot add safety and
  is discarded on recovery; the health sync also clears superseded activity (and bodyweight) journal
  entries before starting, so the 16-entry journal cap cannot block HealthKit sync.

The **Cardio overview** (`CardioOverviewView`, Progress → Cardio activity) reads
`GET api/ios/v1/healthkit/activity/summary`: last 7 days, last 28 days, twelve weeks, recent
workouts, and a sync button. Windows are calendar windows ending today, not windows ending at the
last workout.

## 4. Privacy limits that shape every design

- Read authorisation cannot be queried per type: a denied read is indistinguishable from an empty
  result. Missing data is therefore modelled as unknown, never as zero.
- Write authorisation *is* queryable and is used, but it is not a proxy for the read scopes. The
  watch therefore asks on every launch, not only when the workout-write status is undetermined. A
  replaced watch bundle can leave the write status reading authorized while the read types need a
  fresh grant; gating the launch request on write status hid that prompt until the first workout
  start. HealthKit only prompts for types that are still undetermined.
- The app cannot enumerate what was granted; coverage is established by what arrives.
- Values cross the trusted home LAN to the local server; nothing is sent anywhere else.

## 5. Entitlements and usage strings

- `StrengthApp.entitlements`: `com.apple.developer.healthkit` for HealthKit, plus
  `com.apple.developer.homekit` for the scene automation.
- `StrengthWatch.entitlements`: `com.apple.developer.healthkit` for HealthKit, plus
  `com.apple.developer.homekit` for the scene automation.
- The unused `healthkit.background-delivery` and `healthkit.access = health-records` entitlements
  were removed on 2026-12-07: no code performs background delivery or reads clinical records.
- `NSHealthShareUsageDescription` covers the full read scope (bodyweight, workouts, heart rate,
  active energy, VO₂max, steps, standing time and workout effort). The watch string covers
  workouts, heart rate and active energy during a workout, including the duplicate-workout check.
- `NSHealthUpdateUsageDescription` is required on **both** targets: the phone saves one workout at
  finish and the watch saves its own. The phone's key was missing until 2026-11-27, which made its
  authorisation request fail before the sheet, so the write grant could never be established.

## 6. What is not implemented

- **Deletion detection.** A workout deleted in Health is never removed; the web panel's **Hide**
  action is the substitute.
- **Per-workout heart-rate charts on the phone**, and the web time-in-zone chart. Detailed traces
  remain a web concern that is not built. The phone shows aggregated time-in-zone with covered and
  unobserved minutes; zone time is elapsed-time integration over workout-interval samples, so a
  sparse recording reports less coverage rather than being spread across the workout.
- No HRV or resting-heart-rate reads, no sleep import, no clinical records and no background
  delivery.

## 7. Behaviour authority and tests

- The Phase 2 suite — bodyweight selection, the bodyweight-only upload shape, the
  empty-never-denied rule, a locked store retried instead of reported, and a completed sync that
  clears the error its failed run left.
- `StrengthAppTests/WatchHealthKitFinalizerTests.swift` — the watch's exactly-once workout save.
- `StrengthAppTests/FakePhoneHealthKitWorkoutWriter.swift` and the Phase 2 suite — the phone saves
  one workout at finish, and no save happens without write authorisation.
- `StrengthAppTests/HealthKitActivityTests.swift` — independent cursor advancement, persisted
  workout-interval association, partial-response handling, the `rejected`/`skipped` decoding and
  backend scoping (same identity keeps state, a different identity clears it, a mid-sync scope
  change discards the batch, Home/Away keep one identity).
- `StrengthAppTests/HealthKitWindowMetricsTests.swift` — the completed-week window and its roll on
  Monday, window-key stability, the mean that skips days without data, and the sitting clamp.
- The watch's active-energy scope and the saved workout's calorie statistic are physical-device
  behaviour; the simulator cannot create a HealthKit workout session. The check lives in the 6.5
  record linked from `WATCH-ACCEPTANCE.md`.
- The activity sync's contract is also enforced backend-side by `tests/test_ios_workflow.py`.
