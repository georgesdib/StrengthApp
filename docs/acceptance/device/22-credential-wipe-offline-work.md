_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Credential wipe, offline preservation and preserved replay (2026-12-19)

**Status:** **automated verification complete 2026-12-19; physical-device pass owner-confirmed
2026-12-19.** This record covers the offline data-loss fix described in StrengthApp issue #13 and
the portfolio [credential-wipe plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/CREDENTIAL-WIPE-OFFLINE-WORK.md).

## Verified scenarios (iPhone simulator)

- A 401 read wipes only credentials/session identity; the offline capture, outbox and mutation
  journal remain (`OfflineCredentialWipeTests.test401ReadPreservesCaptureOutboxAndJournal`).
- A 403 read keeps credentials, pairing, capture and journal and surfaces the server message
  (`test403ReadKeepsCredentialsAndCapturedWork`); watch 403 flushes keep the ledger and report a
  permission stop (`WatchExecutionEngineTests`).
- A held watch finish destroys no work and is not server-acked: `FinishIntent` records
  `phoneHeld`, the watch ledger row is removed only because the phone owns it, and the UI says
  waiting to sync (`WatchHandoffSenderTests` held/committed/relaunch/reconcile cases).
- Held watch finish + credential wipe (401 read or explicit Forget) + same-server re-pair syncs
  every held operation exactly once with `X-Preserved-Pairing`
  (`OfflineFaultMatrixLifecycleTests.testHeldAckCredentialWipeAndRePairSyncsOnce` and
  `testHeldAckExplicitForgetAndRePairSyncsOnce`).
- Capture without a live session: a preserved active workout or a valid cached server-issued
  plan can start/continue while unpaired (`testSessionlessCaptureStartsFromCachedPlanAndContinues`,
  the continuation assertion in `testForgetPreservesWorkAndDifferentServerQuarantinesIt`).
- Explicit Forget preserves work; a different server identity quarantines it and never replays
  it; explicit Discard removes capture and preserved journal entries.
- Server preserved replay: `strength-training-app/tests/test_ios_preserved_replay.py` (8 tests)
  covers old-plan start eligibility, revoked-origin acceptance with the header, unknown pairing
  rejection, receipt resolution across lineages, duplicate suppression, expiry/supersession and
  unchanged watch read-only rules.

## Verification evidence

- Client `StrengthApp/scripts/ci.sh`: both schemes built with warnings-as-errors (zero compiler
  warnings; only the known AppIntents metadata notice); 962 tests, 4 known simulator skips,
  0 failures.
- Server `bash check.sh full`: 2,901 tests passed; fast lane ruff plus mapped tests passed.
- Portfolio Markdown link check and docs taxonomy checks passed.

## Physical-device acceptance

The owner confirmed the physical iPhone/Apple Watch pass on 2026-12-19. No itemised
per-scenario device results were recorded for this pass; the automated simulator matrix above
remains the per-scenario evidence, and this record claims only the owner's confirmation.
