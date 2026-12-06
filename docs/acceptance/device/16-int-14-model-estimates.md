_Part of the device acceptance record. Index: [DEVICE-ACCEPTANCE.md](../../../DEVICE-ACCEPTANCE.md). Content preserved verbatim._

# INT-14 labelled model estimates acceptance — closed by owner decision (2026-12-01)

**Status 2026-12-01:** implemented on the server/web (WP-A) and the iOS client (WP-B); automated tests
pass on both. The owner closed the phase without a physical-device run, so the device checks below
remain unverified on hardware. Nothing here claims a device result.

## Automated

- [x] `ModelEstimateTests` and `GeneratedEstimateMappingTests` — 9 tests, 0 failures: server-shape
      decode with and without an authoritative value, the mirrored rules (allowlist, label/unit
      fallbacks, 8-entry cap, the 120/240/16/240-character text limits and the 3-limitation cap), a
      numeric-string value, estimate grounding, the switch default, and the generated-to-labelled
      mapping.
- [x] Narrative: the validator is length-only, a labelled estimate grounds its own number, and an
      unrelated number is reported rather than thrown.
- [x] DeepSeek chat: the JSON envelope carries estimates, an estimate grounds its own number, and a
      plain answer still parses with no estimates.
- [x] Today: the JSON envelope `{overview, encouragement, estimates}` parses; the two-line prose
      answer still parses with no estimates.
- [x] The full `scripts/ci.sh` gate on the merged tree: 647 tests, 4 skipped, 0 failures; both
      schemes build with zero compiler warnings.
- [x] WP-A on the backend: `check.sh full` — 2774 passed, 1 skipped.

## Physical device — not run (waived)

- [ ] With Apple Intelligence on, a chat answer that computes a number shows the labelled block, with
      **On this iPhone** and the generation time.
- [ ] An "Explain" narrative that computes a number shows the block under the explanation.
- [ ] The Today card shows the block beside the nudge when the model computes a number.
- [ ] With DeepSeek selected and a key saved, the block shows **DeepSeek** and the same value.
- [ ] With the computed number also stated in the prose, no "Unverified numbers" warning appears.
- [ ] A prose number that is in neither the facts nor the estimates is named under the explanation.
- [ ] **Settings → Model estimates** off hides the block on chat, explanations and Today; the
      authoritative content is unchanged.
- [ ] No estimate can be applied: there is no accept action, and no load, prescription, readiness
      score, selection or deload changes after a generation.
- [ ] Where a server-supplied estimate carries `authoritative`, the plan's value is shown first and
      the estimate beside it.

Owner confirmation: closed by owner decision 2026-12-01; no device run.

---
