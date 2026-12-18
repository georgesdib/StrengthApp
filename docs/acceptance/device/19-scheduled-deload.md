_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Scheduled deload — standing indicator, decisions and postponement (2026-12-12)

**Status: owner-confirmed 2026-12-12.** The owner completed the physical-device acceptance pass
for the scheduled-deload controls on the iPhone against the running server. Device model, iOS
version and build number were not recorded.

## What changed

- A due scheduled deload is presented even while a reactive (local) deload is active. The prior
  suppression rested on the false premise that the athlete could not change the outcome; the local
  decision is narrower, not stricter, than the scheduled one.
- An **accepted** scheduled decision replaces the reactive decision for that issuance; deferred and
  dismissed decisions leave the reactive one in place. Only one decision reaches the reducer, so
  the overlapping lift is reduced once.
- `programme_header.deload.scheduled` carries `{event_id, window_starts_on, window_ends_on,
  decision, pending}` whenever an event is open, so Today can show the standing state without a
  prescription request. The header `reason` appends the due window while a reactive deload is
  active.
- Today → **Programme** renders the scheduled decision and, while it is pending, **Accept**,
  **Defer one prescription**, **Dismiss for this block**, and **Postpone to this date** with a date
  picker.
- The decision routes are `POST /api/ios/v1/deload/decision` (accept, defer, dismiss) and
  `POST /api/ios/v1/deload/postpone`; both are server-persisted and shared with the web UI. The
  web dashboard carries the same choices.

## Automated

- [x] `StrengthApp` and `StrengthWatch` built warning-free on the MacBook, 2026-12-09.
- [x] `scripts/ci.sh`: 692 tests, 4 skipped, 0 failures in 24 s after the HealthKit test writer was
      faked (the simulator could not dismiss the authorisation sheet).
- [x] The first build found the optional `pending` flag tested as a `Bool`; fixed in
      `fix(today): unwrap the optional deload pending flag`. A later fix made the client read
      `deload.scheduled` from the nested block instead of the top level.

## Physical device — owner-confirmed 2026-12-12

The accepted surface is the one above: the standing Programme section and its reason, the four
choices, and server persistence across a relaunch. The owner reports the acceptance pass complete.
Device and build identifiers were not recorded, so this record is an owner confirmation rather
than a step-by-step transcript.

## Related

- Shared plan: [SCHEDULED-DELOAD-PRESENTATION.md](https://github.com/georgesdib/strength-app/blob/development/docs/plans/SCHEDULED-DELOAD-PRESENTATION.md)
- Contract: [IOS-R7-CONTRACT.md](https://github.com/georgesdib/strength-app/blob/development/docs/contracts/IOS-R7-CONTRACT.md) §4.1 and §4.1a
- Web surface: `strength_coach/features/programme.py`, `strength_coach/web/static/app.js`
