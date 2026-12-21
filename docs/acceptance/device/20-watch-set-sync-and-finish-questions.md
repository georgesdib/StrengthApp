_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Watch set sync, workout-card diagnosis, rest alert and finish questions — implemented (2026-12-12)

**Status:** implemented and unit-tested on 2026-12-12. **Physical iPhone + Apple Watch acceptance
was owner-confirmed 2026-12-13; all remaining physical checklist items were owner-confirmed
2026-12-20.** No physical-device acceptance remains open. The owner reported the four observations
below from a real training session on build 1.209 (commit `2e9de28`, installed 2026-12-09).

## What the owner reported

1. Sets did not sync between the iPhone and the Apple Watch; starting and finishing the session did.
2. No Live Activity card appeared, including after tapping the Control Center **Workout card**.
3. At the end of a rest the phone rang but showed no notification; something appeared and vanished.
4. Finishing on the phone never asked for session RPE or productivity.

## Cause and change

- **Sets.** The WatchConnectivity payload carried the plan and the execution view but no performed
  sets, and `ExecutionView` describes substitutions and additions, not work. The phone therefore had
  no way to tell the watch about a set it saved, and the watch's own reconcile reads the analytics
  envelope, which carries set timing but not load or reps. `RemoteExecutionPayload` now carries the
  phone's server-confirmed `sets` (additive optional field, same schema 2; older payloads decode
  with no sets), the watch unions them by set identity without ever moving its plan backwards, and
  the phone pushes after every set save, correction, removal and replayed set. A watch that adopts a
  session mid-workout starts with the sets already recorded. A missing `plan_revision` no longer
  blocks the push; a zero revision is ignored by the watch's plan guard.
- **Workout card.** The card start already refuses to start in the background and reports nothing
  when Live Activities are off for the app, so a disabled setting or a refused request looked exactly
  like a broken feature. The controller now publishes the reason, the Control Center intent records
  it (it cannot show an error), and the workout screen shows a **Workout card** section with
  **Check again**. The Control Center control no longer returns early when a card is merely
  *listed*: a card whose stale date has passed is retired from the Lock Screen and the Island but is
  not ended, and the control now re-publishes an active card with a fresh stale date so tapping it
  still puts the card back. The start *decision* is otherwise unchanged; the owner confirmed the
  Live Activities setting was on, so the device run must say whether the request was never made or
  the card was retired.
- **Rest alert.** `completeNaturally()` replaced the in-app completion's `cancel()`: the ticker fires
  on the same tick as the notification trigger, so removing the request also removed the banner the
  system had just presented. The natural path now clears only a still-pending request; the banner
  stays in Notification Center until the person taps it or the next rest replaces it. An explicit
  skip/finish still cancels it, and the notification's own sound is suppressed only while the app is
  in front, where the in-app chime plays.
- **Finish questions.** The finish controls were an always-present form section with RPE defaulting
  to 7, so tapping **Finish workout** sent an effort the person may never have looked at. **Finish
  workout** now opens a **Finish session** sheet with session RPE, productivity, duration and notes,
  and the report opens only after the sheet closes.

## Automated

- [x] Focused suites: `WatchMirrorTests` (20), `WatchExecutionEngineTests` (57),
      `AppModelTests` (22) and `RestTimerTests` (8) — 107 tests, 0 failures. The first run caught
      two defects in the new coverage itself: a raw-string interpolation that produced invalid JSON
      (fixed by concatenation) and the old "a workout without a revision cannot be pushed"
      expectation, which the set push deliberately reverses.
- [x] `StrengthApp` and `StrengthWatch` schemes build with zero compiler warnings.
- [x] `scripts/ci.sh` for this tree: 2 builds succeeded, 698 tests with 4 skipped and 0 failures.
      The only warning is the known AppIntents metadata notice for the UI-test bundle.

## Physical device — owner-confirmed 2026-12-20

The owner confirmed these checks on the iPhone and Apple Watch on 2026-12-20 and reported
everything worked as expected. Device and build identifiers were not recorded.

- [x] Start on the phone, log a set on the phone: the watch shows the same completed count within a
      few seconds, and its plan row still shows the plan.
- [x] Start on the watch, log a set on the watch while the iPhone app is reachable: the phone shows
      the set. Lock the phone and log a set: the phone shows it when the app next becomes reachable.
- [x] Open the watch app mid-session (after two phone sets): it starts with those two sets visible.
- [x] Start a workout: the card appears. If it does not, the workout screen names the reason and
      **Check again** starts it; **Copy diagnostics** in Settings carries a `workout card:` line
      (running/absent plus the recorded reason) for the report. With a card already listed, tapping
      the Control Center **Workout card** control re-publishes it instead of doing nothing.
- [x] Let a rest end with the app open: one chime, a **Rest complete** banner that stays in
      Notification Center, and no flash. Tap **Done**: the app clears it.
- [x] Tap **Finish workout**: the **Finish session** sheet asks RPE and productivity; the report
      opens after the sheet closes, and the report shows the chosen values.

## Limits

- A watch set reaches the phone only while the iPhone app answers the relay; with the phone locked
  and the app not running, the set stays queued on the wrist and arrives when the phone is reachable.
- The union merge cannot see a removal made on the phone as an absence; the watch learns it from its
  next server reconcile.
- A session finished on the watch while the phone was closed cannot ask the phone for RPE afterwards.
## Exercise visits (recorded once, 2026-12-12)

The owner reported the follow-on: ending an exercise on the watch did not end it on the phone, and
vice versa, so an exercise touched on both devices produced two `exercise_completed` events and
two windows. The watch also forces **End exercise** to leave an exercise, so the duplicate is not a
corner case.

Implemented and unit-tested the same day: the devices share one visit ledger per exercise key, the
first start and the first end win, and the second device's start/end is not uploaded (it still
closes its own screen). The ledger travels in the execution payload and the status heartbeat and is
persisted with both session records. A start after the recorded end opens a new visit.

Automated:

- [x] `ExerciseVisitTests` (12 cases: first start, first end, going back, late start, end with no
      start, out-of-order observation, keying, Codable round trip).
- [x] `WatchMirrorTests`: a phone visit suppresses the watch's duplicate start, the watch closes a
      visit the phone left open, a set after a remote close opens a new visit, and the payload
      round-trips visits.
- [x] `AppModelTests`: a watch visit suppresses the phone's own start and end; a phone visit is
      recorded normally when the watch did not.
- [x] Full `scripts/ci.sh` gate: 720 tests, 4 skipped, 0 failures; both schemes build with zero
      compiler warnings.

Physical device — owner-confirmed 2026-12-20:

- [x] Open and end the same exercise on both devices: the report shows one exercise window.
- [x] End on the phone, then log a set on the watch: the report shows a second, later window.
Form ratings implemented the same day: the first rating of an exercise wins, the other device shows
the value instead of asking again, and only the recorder can revise it. One device's rating means
one row; a deliberate same-device revision still appends.

- [x] `ExerciseFormRatingTests` (5 cases), engine suppression and phone suppression/send tests.
- [x] Physical: rate 5 on the watch at **End exercise**, then end on the phone — the phone shows
      "Rated 5 / 5 on Apple Watch" and the server gains one `workout_form_rating` row.
## Owner confirmation (2026-12-13)

Confirmed on hardware after installing the visit and form-rating build on both devices:

- Sets sync in both directions, including a set logged on the watch reaching the phone.
- Ending the same exercise on both devices records **one** exercise window (verified in the server
  log: one `exercise_started`, one `exercise_completed`, three sets split 2 phone / 1 watch).
- The rest-end alert stays in Notification Center instead of flashing away.
- **Finish workout** asks session RPE and productivity, and the report records the chosen values.
- One form rating per exercise: the second device shows the recorded value and the server keeps one
  row for a single rating action.

Device and build identifiers were not recorded, per the record's convention.

Not separately exercised, covered by the same ledger rules and unit tests: opening the watch app
mid-session on a fresh session, and ending on the phone before logging a later set on the watch (the
second-visit case).

## Owner confirmation update (2026-12-20)

The owner confirmed all remaining physical-device checklist items in this record, including the two
cases previously noted as not separately exercised, and reported everything worked as expected.
Device and build identifiers were not recorded; no itemised per-scenario results were recorded for
this update.
