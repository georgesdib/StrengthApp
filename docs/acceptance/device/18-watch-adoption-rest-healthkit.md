_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Watch adoption, entry-time rest, exercise history and phone HealthKit write — pending physical acceptance (2026-12-07)

**Status:** implemented on the iPhone and watch clients; focused automated checks pass. Physical
iPhone + Apple Watch acceptance has not been run, so nothing here claims a device result. The owner
asked not to spend time on a simulator acceptance run for this batch.

## What changed

- A workout started on the iPhone is announced over WatchConnectivity. An idle watch adopts the
  same server session (no second start), starts liveness only after reconciling that the session is
  still running, and fetches the sets already recorded. A live session or queued work is never
  replaced.
- WatchConnectivity is local: the start announcement and the session-end message work when both
  devices and the home server are offline. A phone finish stops the watch without a second Health
  workout; the watch stays active instead when the phone cannot rule out unsent watch sets.
- The phone rest starts at the first edit of the log sheet (the 2026-11-14 anchor, restored) and is
  finalised at Done. Cancel ends it; RIR 6 starts no rest.
- The in-workout exercise screen shows recent completed sets for that exercise from the existing
  read-only history endpoint.
- The phone HealthKit writer requests workout write itself when HealthKit has no decision, so the
  save no longer depends on the bodyweight/activity import switch. A refused or failed save is
  shown in the session report and **Settings → HealthKit**.

## Automated

- [x] Focused tests: `WatchMirrorTests`, `RestTimerTests` and the finish flow — 20 tests,
      0 failures.
- [x] `StrengthApp` and `StrengthWatch` schemes build with zero compiler warnings.
- [ ] Full `scripts/ci.sh` gate for this tree was not completed; the simulator test runner hung
      before attaching and the owner said a simulator run was not needed.

## Physical device — pending

- [ ] Phone starts a workout with the watch app closed; opening the watch shows the same session
      (no second start) and the sets already logged on the phone.
- [ ] Phone starts with the home server unreachable and the watch reachable only over the local
      link; the watch adopts the same session. Repeat with both offline for the server.
- [ ] Finish on the phone while the watch runs the adopted session. The watch stops and Apple
      Health receives one workout. A duplicate is acceptable if both devices finished; under-saving
      is not.
- [ ] Finish on the phone while the watch is unreachable at start and at finish. The phone writes
      one Health workout; a delayed start that reaches the watch later does not create a second,
      empty one.
- [ ] A delayed start that arrives after the session ended returns the watch to Today when it had
      recorded nothing for that session.
- [ ] Working set: the rest countdown starts at the first edit of the log sheet, not at Done;
      cancel ends it; a warm-up (RIR 6) starts no rest.
- [ ] The in-workout exercise screen lists recent completed sets for that exercise and shows a
      quiet offline message when the history cannot be loaded.
- [ ] Workout write permission has never been granted: finishing shows the HealthKit prompt once;
      granting saves one workout. Denying shows the notice in the report and Settings.

Owner sign-off: pending.
