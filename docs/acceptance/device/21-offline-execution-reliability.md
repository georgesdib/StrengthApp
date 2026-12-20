_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md)._

# Offline execution reliability — WP6 closure and physical validation (2026-12-18; validated 2026-12-20)

**Status:** **closed by owner decision on 2026-12-18; connected mixed-device scenario physically
validated 2026-12-20.** The owner directed the reliability plan's WP6 (physical-device acceptance
and close-out) closed on 2026-12-18. No itemised physical-device scenario results were recorded
for that closure; the automated evidence (WP1–WP5 and the MacBook client gate) is in the portfolio
[offline execution reliability plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/OFFLINE-EXECUTION-RELIABILITY.md).
On 2026-12-20 the owner completed a mixed iPhone + Apple Watch workout and confirmed that it was
logged as intended. That session physically validated the connected mixed-device scenario; the
other §7 scenarios remain un-itemised under the 2026-12-18 closure.

## Scope

WP6 covers the physical-device scenarios in the plan's §7: watch-only session with the phone left
behind; handoff with the phone app backgrounded or locked; phone offline when the watch hands off;
both devices connected and training together; watch relaunch before handoff completes; phone
finishing before the watch's work arrives; a rejected operation being visible; and a queue-full
refusal.

## Closure

Owner-confirmed closed 2026-12-18. The server, API and shared contracts are unchanged by this
closure. The
[Unified offline workout execution](https://github.com/georgesdib/strength-app/blob/development/docs/plans/UNIFIED-OFFLINE-EXECUTION.md)
plan's §22 was later closed by owner decision on 2026-12-18 with its §16 device acceptance
waived.

## Physical-device validation — 2026-12-20

The owner completed a mixed iPhone + Apple Watch workout against the deployed ODROID server and
confirmed that it was logged as intended. Read-only inspection of the ODROID web-service journal
and live database recorded:

- one completed workout session in which all **22 performed sets were stored once**, with **18
  sets attributed to the Apple Watch and 4 to the iPhone**;
- no duplicate exercise/set-index rows or rejected sets; capture order was preserved, every
  logged set had matching start/completion telemetry, and the Watch-captured sets mapped to their
  server set IDs;
- the phone was the sole server committer: every mutating request succeeded (HTTP 200), the
  Watch's execution routes stayed read-only, and the earlier Watch finish timestamp was
  preserved;
- no late-reconciliation window was needed because all Watch work reached the server before
  completion.

This validates the §7 **both devices connected and training together** scenario and the physical
durable-handoff/phone-commit path for that session. It adds no itemised results for watch-only
operation, phone-offline handoff, watch relaunch before handoff, phone finishing before the
Watch's work arrives, a rejected operation, or a queue-full refusal; those remain under the
2026-12-18 owner closure and the automated matrix.
