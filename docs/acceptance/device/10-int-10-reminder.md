_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md). Content preserved verbatim._

# INT-10 Daily reminder acceptance — waived 2026-11-18, not run

_Informational record only. This file is not agent guidance and is not loaded by default._

**Status 2026-11-16:** implemented on the iOS client; automated tests pass. The physical-device checks
were **not run** — simulator success is not proof of notification delivery.

**Status 2026-11-18:** the owner waived the remaining physical-device checks (delivery timing, tap
routing, Focus behaviour) rather than running them, and the nudge shipped in StrengthApp v1.2. The
unrun list below is retained as the procedure a future device run would follow; it is not pending
work or a blocker.

**Status 2026-11-29:** the reminder and the Today "Nudge" passage now use one server-authored
`coaching` cue (`ADR-INT-023`). The cue is the model's source and the deterministic fallback. A
later reminder reuses a cue only while its exact wording stays true (`valid_until`): a cue that
names today's plan, today's counts or an outstanding decision is scoped to its own day, and only a
genuinely week-stable statement may cover later days. Automated tests cover the cue fallback, the
300-character limit, and both later-day reuse and the day-scoped fallback. Physical delivery remains
waived as above; this update does not re-open it.

**Status 2026-12-01 — closed on sustained use.** The owner reports the reminder has been delivering
correctly in ordinary use for some time and closes the remaining physical-device checks on that
statement. The checklist below was not individually re-run; it is kept as the procedure a future
audit would follow, not as pending work. The watch-only suppression behaviour is a recorded design
choice (no remote push), not a limitation awaiting work.

## Automated

- [x] `xcodebuild test -only-testing:StrengthAppTests/NudgeSchedulerTests` — 18 tests, 0 failures.
- [x] `NudgeSchedulerTests`, `AppModelTests` and `RestTimerTests` pass together (29 tests).
- [x] The iOS scheme builds for the iPhone 18 Pro simulator (iOS 27.2).
- [x] The full `scripts/ci.sh` gate: both schemes build and 425 tests pass (1 skipped).

## Physical device — waived, not run

- [ ] Enable the reminder, set it two minutes ahead, background the app and receive it on time.
- [ ] The message names only facts the app already shows; with Apple Intelligence off it shows the
      server's coaching cue rather than failing.
- [ ] A readiness cue (for example low sleep) appears in both the reminder and the Today Nudge, and
      does not carry into the next day.
- [ ] A cue the server scopes to today (for example volume under target or an attendance shortfall)
      is not repeated on later days; a cue whose wording is valid for the whole period is.
- [ ] Tapping the notification opens Today; with readiness missing it presents the readiness form.
- [ ] With only part of the core readiness answered, the reminder asks you to finish it rather than
      saying it is logged, and tapping it opens the readiness form.
- [ ] The **Log readiness** action opens the readiness form directly.
- [ ] Complete a session before the reminder time and confirm no reminder fires that day.
- [ ] Change the time, foreground the app, and confirm one pending reminder on each of the next seven
      days and no duplicates.
- [ ] With a Focus mode on, confirm the reminder's behaviour (this build adds no time-sensitive
      entitlement, so Focus may hold it).

## First device run — 2026-11-16 (two defects found)

- **Wrong readiness state.** The reminder said readiness had not been logged after it had been. Cause:
  the server omits `known` when a day has a usable merged row and sends `known: false` only when it
  has none, and the client tested for `known == true`. Fixed with `ReadinessPayload.isLogged`
  (`known ?? true`) and a decoding test that pins both shapes.
- **No model prose.** The readiness facts contain no numbers, so any numeral the model wrote failed
  the grounding check and the template always shipped. The owner then asked for numbers to be allowed
  in a reminder: the nudge now enforces only length, while the narrative surfaces keep the strict
  number-grounding check. Settings reports the last composition's origin and reason.
- **Not mirrored to the watch.** Expected behaviour, not a defect: iOS mirrors an iPhone notification
  only while the iPhone is locked or asleep.

Both fixes are covered by `NudgeSchedulerTests` (20 tests). The physical-device list above was never
re-run against the fixed build.

Owner confirmation: acceptance waived 2026-11-18; the device checks above were not run.

---
