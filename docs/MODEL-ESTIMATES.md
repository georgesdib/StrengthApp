# MODEL ESTIMATES — LABELLED, NEVER APPLIED

**Status:** **Phase 0 (INT-14)**, merged to `development` 2026-11-30. `ADR-INT-025` is accepted
2026-11-29. WP-A (server + web) is implemented 2026-11-30; WP-B (this client plan) is implemented
2026-11-30. Device acceptance was closed by owner decision 2026-12-01 without a run; the record is
[16-int-14-model-estimates.md](acceptance/device/16-int-14-model-estimates.md).
This is the client-side plan for the labelled model-estimate channel; the canonical scope, server
contract and decision are in the portfolio
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-14 and [ADR-INT-025](https://github.com/georgesdib/strength-app/blob/development/docs/decisions/TRAINING-INTELLIGENCE-ADR.md).
The server/web work is WP-A; this file is WP-B. Both start together; there is no gate between
them, only separate acceptance.

## 1. Purpose

The model may compute its own numbers. Those numbers are allowed only inside a structured
`estimates` channel, are labelled, are shown beside the Python value where one exists, and are
never applied to a load, prescription, readiness score, selection or deload. The authoritative
value is always shown first and is never replaced.

## 2. Contract

The shared shape, mirrored on the server:

```text
estimates: [
  { field, label, value, unit, basis?, model, generated_at, limitations?, authoritative? }
]
```

- `field` is a **fixed allowlist** of authoritative paths; INT-14 v1 uses `e1rm_kg`,
  `readiness.score` and `load_kg`. A free-text label is used only when no authoritative path exists.
- `authoritative` is optional and server-resolved for an allowlisted field: `{value, unit}`. The UI
  shows it first and the estimate beside it. If the field has no authoritative match, the entry has
  no `authoritative` value.
- `value` is the model's number. `unit` is required when it is not dimensionless.
- `model` and `generated_at` are provenance, not model-supplied strings: the client or server
  fills them from the actual call.
- Chat uses the JSON envelope `{answer, suggestions, estimates}`. A prose fallback omits the
  estimates; no regex or trailing-block extraction is used.
- A number in the prose must be present in the facts or in `estimates`. On the device an
  estimate's value grounds its own number; a number in neither is reported beside the explanation,
  because the validator is length-only (owner decision 2026-11-30).
- On the server, an ungrounded prose number is a **warning, not a hard failure**: the answer is
  returned with a prominent "unverified numbers" warning and that number is not shown as an
  estimate. That warning is the server's own surface; the client never receives a server estimate
  (§3.2).
- No rule reads `estimates`. No "use this estimate" action exists in v1.

## 3. Client surfaces and files

| Surface | Shape / file | Change |
|---|---|---|
| Narrative (on-device) | `GeneratedNarrative` in `IntelligenceNarrative.swift` | carries `estimates`; the validator is length-only and grounds an estimate's value |
| Server shape (decode only) | `ModelEstimate` in `StrengthCore` | decodes a server `estimates[]` for fixtures and the 9c intent; no live iOS route consumes it |
| Chat (on-device) | `ChatAnswer` in `IntelligenceChat.swift` | add `estimates`; keep `suggestions` separate |
| Chat (DeepSeek) | `DeepSeekChatGenerator.swift` | asks for the same envelope and applies the rules locally; renders the block |
| Today summary | `GeneratedTodaySummary` in `TodaySummaryGenerators.swift` | `estimates` on-device and in the DeepSeek `{overview, encouragement, estimates}` envelope, with the two-line prose fallback; the card keeps its model footer |
| Views | `NarrativePanel`, `TrainingChatView`, Today views | labelled estimates block; authoritative-first ordering; model/time line |

A shared `ModelEstimate` value type in `StrengthCore` is the decoded form. The `@Generable`
variant is a separate generated struct, mapped into `ModelEstimate`.

### 3.1 Siri consumer (9c)

The Siri estimate intent (`MODEL-ESTIMATES` is its client shape; `ADR-INT-026` is the decision)
uses the same `ModelEstimate` type, but generates **fresh** on every request: it does not read a
prior chat, narration or Today estimate and keeps no cache. It is the one read-only-facing intent
allowed a model call; timeout, no key, offline, model unavailable or an invalid estimate returns the
authoritative answer only. The Siri dialog/snippet shows the label; the spoken sentence remains
best-effort. The settled v1 fields are `e1rm_kg` (exercise, optional date), `readiness.score`
(optional date) and `load_kg` (exercise, today only); every other request opens the app. See
[SIRI-AI-27.3-PLAN.md](SIRI-AI-27.3-PLAN.md) §7.1.

### 3.2 WP-B implementation (2026-11-30)

- `ModelEstimate`, `ModelEstimateRules`, `ModelEstimateDraft` and `ModelEstimateBlock` live in
  `StrengthCore/Intelligence/ModelEstimate*.swift`. The bounds, the three-field allowlist and the
  label/unit fallbacks mirror `strength_coach/intelligence/estimates.py`; server-shape fixtures in
  `ModelEstimateTests` pin the decode.
- **No server estimates reach iOS.** `/api/intelligence/chat` and `/narrate` are web-scoped routes;
  the client generates its own answers, so it runs the same envelope and rules locally rather than
  decoding a server response. This is the accepted duplication: one small rule set in Python and in
  Swift, with the allowlist and caps mirrored and the decode pinned.
- Chat: `ChatAnswer.estimates` (on-device) and the DeepSeek JSON envelope both map into
  `ChatReply.estimates`; an estimate's value grounds its own number in the prose and nothing else.
- Narrative: `GeneratedNarrative.estimates`; the panel renders the block and reports any number that
  is in neither the facts nor the estimates.
- Today: `GeneratedTodaySummary.estimates` (on-device) and a DeepSeek JSON envelope
  `{overview, encouragement, estimates}`. The two-line prose answer is still accepted and then
  carries no estimates.
- `NarrativeValidator` is length-only. `ungrounded(in:context:)` replaces the thrown
  `notGrounded`: the explanation renders and the panel names the numbers it could not check, which
  is the owner's 2026-11-30 decision (no hard rejection on the device either).
- One switch, `intelligence.estimates.enabled`, default on: **Settings → Model estimates**. The
  block hides itself when the switch is off or there is nothing to show.

## 4. Display rules

- The block is titled **Model estimates — not used for your plan**.
- Each row shows the label, value and unit, the model name, and the generation time.
- If the same field is visible in the authoritative panel, the authoritative value is shown first
  and the estimate beside it; the estimate is never the only number.
- If the model returns no estimate, no block is shown; the authoritative content is unchanged.
- A validation failure drops the estimate, not the authoritative answer; the model text that
  failed is replaced by the deterministic fallback where one exists.
- A per-surface toggle is **enabled by default (opt-out)**; turning it off disables the block. The
  setting is local, not a server field.

## 5. Safety and privacy

- Estimates are display-only. No estimate is written into a prescription, a set, a readiness
  record, a symptom, a selection or a deload.
- The DeepSeek path keeps the existing chat consent and the plan/health data toggles for their
  respective facts. The estimate adds no new data class; it is model output over the same facts.
- The on-device path leaves nothing on the device beyond the existing chat/narrative behaviour.
- No new table, migration or stored training artifact.

## 6. Tests

- Unit: `ModelEstimate` decode/encode; generated shape; validator accepts facts + estimates and
  still rejects an unrelated digit; no-estimate fallback; label rendering; toggle off.
- Chat: on-device and DeepSeek paths both render the block; a number only in prose (not in
  `estimates`) is rejected or replaced.
- Narrative: server and on-device paths render the block; authoritative text unaffected.
- Today summary: estimate block beside the card; existing length/empty checks unchanged.
- `scripts/ci.sh` stays the entry point; zero compiler warnings on both schemes.
- Physical iPhone: on-device chat, narrative and Today summary; DeepSeek chat with the block;
  toggle off; no apply path.

## 7. Out of scope

- Applying, accepting or auto-adjusting an estimate.
- Estimate-driven prescriptions, readiness or deloads.
- A separate model or provider for estimates.
- A guaranteed spoken-label from Siri: Apple's model composes speech; the intent's dialog and
  result card enforce the authoritative-first label. The 9c source implementation is in
  `StrengthApp/Intents/ModelEstimateIntent.swift` and
  `StrengthApp/Intelligence/SiriEstimateGenerator.swift`; Xcode/device acceptance remains part of
  the gated INT-9 adoption pass.
- The reminder nudge.
- New persistence, migration or training policy.

## 8. Open decisions

None blocking; the owner's 2026-11-29 answers settle the surfaces, the any-number rule, the
structured shape, persistence, the default-on opt-out toggle and conflict behaviour. `ADR-INT-025` is
accepted; implementation starts WP-A and WP-B together.
