_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Unified offline execution — closed 2026-11-23; user testing confirmed 2026-11-25

**Status:** closed. Physical-device user testing was done and owner-confirmed on 2026-11-25.
This record states the outcome; it does not itemise every scenario.

The §22 follow-up (below) was closed by owner decision on 2026-12-18; its physical-device pass
was waived and not run.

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
## §22 follow-up (2026-12-14) — closed by owner decision; device pass not run

**Status: closed by owner decision 2026-12-18; the physical pass was waived and not run.**
Everything below is committed and automated-tested. The owner closed §22 without this pass; the
checkboxes below remain the unrun checklist (§22.7 of the plan).

**Automated evidence.** Client `scripts/ci.sh`: 777 passed, 4 skipped, 0 failures, zero compiler
warnings. Server `check.sh full`: 2816 passed; ruff clean. Portfolio documentation tests pass.

### Before starting

- [ ] Install iPhone **and** Watch from the same client build, `development` @ `6674ab7` or later
      (the reference bundle, its status line, and prepare-at-launch).
- [ ] Server on `development` @ `24852122` or later. Anything older has no
      `/api/ios/v1/reference-bundle` and the phone will show "could not update" with a 404 reason.
      The deployed server is `24852122`; confirm with `git log --oneline -1` on the host.
- [ ] `LiveConfig.swift` left at its committed defaults; no pairing code anywhere in the log.
- [ ] Know that the **first** download builds the bundle on the server (~12 s on the ODROID) and
      later launches cost one conditional request.

### P6 — a start no longer waits for the network

- [ ] Airplane mode: Start is immediate.
- [ ] Airplane mode: log a set, rate form, finish — each accepted without a spinner.
- [ ] Airplane mode: exercise history and detail open immediately — instantly once the library has
      been prepared, empty with a note before that.
- [ ] Pull to refresh while offline answers within a second with a state, not a timeout.

### P0 / P0c — one reference download, and the visible status

- [ ] Online, first launch after install: Today shows "Preparing exercises…" and then
      "Offline data ready · Updated just now" — never "could not update".
- [ ] Relaunch the app: the line still reads ready, and the server log shows one
      `GET /api/ios/v1/reference-bundle` answered **304** rather than another download.
- [ ] Log or sync a session, then relaunch (or pull to refresh): the line's time updates, and the
      server answers with a delta — only the trained exercises are rebuilt.
- [ ] Airplane mode: a plan exercise's history shows the captured sessions.
- [ ] Airplane mode: detail for an exercise that was **not** in the plan shows captured data,
      including the e1RM section.
- [ ] Manual refresh (top-right arrow, or pull) forces a fresh download and reports a state.
- [ ] Failure is visible: stop the server (or point the app at a dead address), launch, and the
      line says "Offline data could not update" with a reason and a **Try again** button. Start the
      server, tap **Try again**, and it becomes ready.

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
      lands, is marked late, and appears in the session (needs server `24852122` or later).
- [ ] Past the window the addition is preserved as unsent with a 409 rather than lost — server
      tests cover this; record it here only if you force it.

### Results

No pass was run. The owner closed §22 by decision on 2026-12-18 and waived this pass; the plan's
§22 status records that closure, per §22.7. The checkboxes above remain unrun.
