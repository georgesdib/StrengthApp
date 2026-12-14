_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Unified offline execution — closed 2026-11-23; user testing confirmed 2026-11-25

**Status:** closed. Physical-device user testing was done and owner-confirmed on 2026-11-25.
This record states the outcome; it does not itemise every scenario.

Scope: C1/C2 offline ledger, phone-committed watch execution, S5 pairing scope, the audit
remediation, and follow-up findings 1/2/3/5.

## Automated

- [x] Client `scripts/ci.sh`: 563 tests, 1 skipped, 0 failures; iPhone and watch schemes build.
- [x] Server `check.sh full`: 2469 passed, 1 skipped.
- [x] Completed start replay, optimistic offline change (pending and rejected), dose/VBT catalogue
      parity, set origin and watch phone-commit suites pass.

## Physical device

Owner-confirmed 2026-11-25: physical-device user testing was done on the installed build, against
the deployed server.

## Release

The server was deployed first at `34e7f29` on 2026-11-23 (migrations `0076`–`0080`, service
active). The app build was installed and user-tested against it.

Owner sign-off: 2026-11-25.
## §22 follow-up (2026-12-14) — device pass, not yet run

**Status: open.** Everything below is committed and automated-tested; the physical pass has not
been run, and §22 stays open until it is (§22.7 of the plan).

**Automated evidence.** Client `scripts/ci.sh`: 765 passed, 4 skipped, 0 failures, zero compiler
warnings. Server `check.sh full`: 2815 passed; ruff clean. Portfolio docs tests: 26 passed,
1 skipped.

### Before starting

- [ ] Install iPhone **and** Watch from the same client build, `development` @ `0b872a1` or later.
      The build currently on the phone predates this follow-up.
- [ ] Server on `development` @ `48c410fb` or later (the `WindowClosed` 409 fix). The deployed
      server is `6ff3213`, which lacks it.
- [ ] `LiveConfig.swift` left at its committed defaults; no pairing code anywhere in the log.

### P6 — a start no longer waits for the network

- [ ] Airplane mode: Start is immediate.
- [ ] Airplane mode: log a set, rate form, finish — each accepted without a spinner.
- [ ] Airplane mode: exercise history and detail open immediately (empty until the P0 capture runs).
- [ ] Pull to refresh while offline answers within a second with a state, not a timeout.

### P0 — the offline reference bundle and the manual refresh

- [ ] Online: let "Preparing exercises… n/total" finish once on Today.
- [ ] Airplane mode: a plan exercise's history shows the captured sessions.
- [ ] Airplane mode: detail for an exercise that was **not** in the plan shows captured data.
- [ ] Manual refresh (top-right arrow, or pull) flushes the queue and reports a state.

### P1 — corrections and removals

- [ ] Airplane mode: correct a synced set — the row shows the new value and "Correction waiting".
- [ ] Airplane mode: remove a synced set — the row disappears and the totals follow it.
- [ ] Airplane mode: edit a set that has not synced yet (the queued add is rewritten, not duplicated).
- [ ] Reconnect: each lands once, in order, and the report totals match the screen.

### P2 — substitutions and added work

- [ ] Airplane mode: substitute an exercise — the picker responds at once, no ten-second wait.
- [ ] Airplane mode: add extra work with your own reps and RIR (not 8–12 at RIR 2 by default).
- [ ] Reconnect: both land; no duplicate slot and no reordering.

### P3 / P3b — the watch

- [ ] Server unreachable but phone reachable: log a set on the watch; the phone acknowledges and
      holds it.
- [ ] Bring the server back: the set lands once, with the watch as its origin device.
- [ ] Phone offline: finish on the watch — it finishes locally; later there is one completion, and
      the phone writes no second HealthKit record.
- [ ] Airplane mode on both: the watch opens, shows the session, logs and finishes.
- [ ] Finish on the phone, then open the watch: it shows "Ended on your iPhone" and keeps its sets.

### P4 — a late addition

- [ ] Queue an addition offline, finish on the phone, then sync inside the window: the addition
      lands, is marked late, and appears in the session (needs server `48c410fb` or later).
- [ ] Past the window the addition is preserved as unsent with a 409 rather than lost — server
      tests cover this; record it here only if you force it.

### Results

Record the date, the build, the devices and any failure here. One closing note per item is enough;
the plan's §22 status changes only after this pass, per §22.7.
