_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Watch adoption, entry-time rest, exercise history and device-owned HealthKit write — physical acceptance owner-confirmed 2026-12-20

**Status: closed by owner confirmation 2026-12-20.** Implemented on the iPhone and watch clients;
focused automated checks pass. The owner completed the physical iPhone + Apple Watch acceptance
pass on 2026-12-20 and reported everything worked as expected, including the HomeKit scene. Device
and build identifiers were not recorded, and the owner asked not to spend time on a simulator
acceptance run for this batch.

## What changed

- A workout started on the iPhone is announced over WatchConnectivity. An idle watch adopts the
  same server session (no second start), starts liveness only after reconciling that the session is
  still running, and fetches the sets already recorded. A live session or queued work is never
  replaced.
- WatchConnectivity is local: the start announcement and the session-end message work when both
  devices and the home server are offline. The watch stays active instead when the phone cannot
  rule out unsent watch sets, and retries those sets into the late window.
- The device holding the live HealthKit builder owns the Health workout. When the phone finishes a
  session the watch recorded, the phone sends the local end message with `ended_at`; the watch
  saves its heart-rate/energy workout and the phone skips its sample-less one. The phone writes
  only when the watch was not recording. Two records remain possible only if both finish
  independently.
- The phone rest starts at the first edit of the log sheet (the 2026-11-14 anchor, restored) and is
  finalised at Done. Cancel ends it. Every logged set rests, warm-ups included; RIR 6 still marks
  warm-up volume.
- The in-workout exercise screen shows recent completed sets for that exercise from the existing
  read-only history endpoint.
- The phone HealthKit writer requests workout write itself when HealthKit has no decision, so a
  phone-owned save no longer depends on the bodyweight/activity import switch. A watch-owned save
  that ends unsaved reports the interval to the phone once, and the phone writes a minimal fallback
  so the session is still recorded; the phone then tells the watch, which stops offering a retry.
  A refused or failed save is shown in the session report and **Settings → HealthKit**.
- A chosen Home scene asks **Run scene** or **Skip** before it runs, on the phone and the watch, by
  default. The workout start or finish is not delayed; the Shortcut is held until the choice. The
  switch is **Settings → Workout automation → Home scenes → Confirm before running a scene**.
- HealthKit authorization has one owner per device. The phone's full request runs only from the
  switch and **Sync now**; the finish path requests workout write only. Launch, foreground and the
  automatic sync never prompt. The watch requires workout write, treats effort write as optional,
  and shows both states in Watch Settings.

## Entitlement audit (2026-12-07)

- Bundle identifiers are stable: app `com.georgesdibpersonalteam.StrengthApp`, watch
  `…StrengthApp.watchkitapp`, widgets `…StrengthApp.widgets`.
- HealthKit is enabled on the phone and watch entitlements; both targets carry the Health usage
  strings.
- The phone entitlement carried unused `health-records` access and
  `healthkit.background-delivery`. Both were removed on 2026-12-07 so the entitlement matches the
  code and `HEALTHKIT.md`.
- No identifiers or signing settings were changed.

## Automated

- [x] Focused tests: `WatchHealthKitFinalizerTests`, `HealthKitAuthorizationCoordinatorTests`,
      `HealthKitActivityTests`, `WorkoutAutomationTests`, `WatchMirrorTests`,
      `WatchExecutionEngineTests`, `WatchWorkoutStatusTests`, `RestTimerTests` and the
      finish/Health sync flows — 133 tests, 0 failures.
- [x] `StrengthApp` and `StrengthWatch` schemes build with zero compiler warnings.
- [ ] Full `scripts/ci.sh` gate for this tree was not completed; the simulator test runner hung
      before attaching and the owner said a simulator run was not needed.

## Physical device — owner-confirmed 2026-12-20

The owner checked the physical iPhone + Apple Watch pass on 2026-12-20 and reported everything
worked as expected, including the HomeKit scene. No itemised per-scenario results were recorded;
the checklist below is retained as the accepted definition of the pass.

- [x] Phone starts a workout with the watch app closed; opening the watch shows the same session
      (no second start) and the sets already logged on the phone.
- [x] Phone starts with the home server unreachable and the watch reachable only over the local
      link; the watch adopts the same session. Repeat with both offline for the server.
- [x] Finish on the phone while the watch runs the adopted session with Health permission. The
      watch saves its own workout with heart rate and active energy, and the phone does not add a
      second, HR-less record.
- [x] Finish on the phone while the watch is running but has no live Health builder (denied
      permission). The phone saves the one record and shows no HealthKit error on the watch.
- [x] Finish on the phone while the watch has unsent sets and the server is offline. The watch
      saves its Health workout and retries the sets on the next activation; they reach the server
      inside the late window or are kept unsent as the server decides.
- [x] Finish on the phone while the watch is unreachable at start and at finish. The phone writes
      one Health workout; a delayed start that reaches the watch later does not create a second,
      empty one.
- [x] A delayed start that arrives after the session ended returns the watch to Today when it had
      recorded nothing for that session.
- [x] Working set and warm-up: the rest countdown starts at the first edit of the log sheet, not
      at Done; cancel ends it. The warm-up's rest appears in the session breakdown as recorded
      recovery, while the warm-up set stays outside working volume.
- [x] The in-workout exercise screen lists recent completed sets for that exercise and shows a
      quiet offline message when the history cannot be loaded.
- [x] Workout write permission has never been granted: finishing shows the HealthKit prompt once;
      granting saves one workout. Denying shows the notice in the report and Settings.
- [x] Watch owns the save but its HealthKit finaliser reaches **unsaved**: the phone writes a
      minimal fallback using the watch session UUID; the watch briefly holds **Try again** until
      the acknowledgement, then says **Saved on iPhone without heart rate**. Tapping **Try again**
      after that does not create another workout.
- [x] Start and end with a Home scene and confirmation on: **Run scene** runs it and the Shortcut
      runs after it; **Skip** runs no scene but still runs the Shortcut; the workout itself starts
      or finishes immediately.
- [x] Turn **Confirm before running a scene** off: the scene runs directly. Turn it back on and
      repeat on the watch; the watch prompt appears and the choice reaches the wrist.
- [x] With workout write undetermined, opening or foregrounding the app does not prompt. **Sync
      now** shows the full Health sheet; finishing a session asks only for workout write.
- [x] The watch Health sheet asks for workouts read and write, heart rate and active energy read,
      and effort write. Workout read is present; without it the finaliser cannot see an existing
      record.
- [x] Deny effort write but allow workout write on the watch. A session starts and saves its
      workout; no effort is written; **Watch Settings** shows Workout Allowed / Effort Not allowed.
- [x] Deny workout write on the watch. The existing “Enable Health access” start refusal appears.
- [x] With a read grant missing, the automatic sync does not prompt; it reports no data rather than
      claiming a denial.
- [x] If the server advertises recorded activity without bodyweight, the HealthKit switch enables
      and the activity sync runs; the bodyweight half is skipped without reporting HealthKit
      unavailable.

Owner sign-off: 2026-12-20 (physical iPhone + Apple Watch acceptance; no itemised scenario results
recorded).
