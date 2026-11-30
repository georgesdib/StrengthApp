# MODEL ESTIMATES — LABELLED, NEVER APPLIED

**Status:** draft 2026-11-29. **Phase 0 (INT-14)** on branch `siri-intelligence`. `ADR-INT-025` is
accepted 2026-11-29. WP-A (server + web) is implemented 2026-11-30; WP-B (this client plan) is not
started.
This is the client-side plan for the labelled model-estimate channel; the canonical scope, server
contract and decision are in the portfolio
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/siri-intelligence/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-14 and [ADR-INT-025](https://github.com/georgesdib/strength-app/blob/siri-intelligence/docs/decisions/TRAINING-INTELLIGENCE-ADR.md).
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
- A number in the prose must be present in the facts or in `estimates`. On the device,
  `NarrativeValidator` is extended to accept the estimate values as allowed numbers; every other
  number is still rejected.
- On the server, an ungrounded prose number is a **warning, not a hard failure**: the answer is
  returned with a prominent "unverified numbers" warning and that number is not shown as an
  estimate. The iOS client displays that warning and renders only structured estimates.
- No rule reads `estimates`. No "use this estimate" action exists in v1.

## 3. Client surfaces and files

| Surface | Shape / file | Change |
|---|---|---|
| Narrative (on-device) | `GeneratedNarrative` in `IntelligenceNarrative.swift` | add `estimates: [GeneratedEstimate]`; validator allows facts + estimate values |
| Narrative (server) | `NarrativePanel` / server narration response | decode `estimates`; render the block |
| Chat (on-device) | `ChatAnswer` in `IntelligenceChat.swift` | add `estimates`; keep `suggestions` separate |
| Chat (DeepSeek/server) | `DeepSeekChatGenerator.swift`, `TrainingChatModel` | decode server `estimates`; render the block |
| Today summary | `GeneratedTodaySummary` in `TodaySummaryGenerators.swift` | add `estimates`; the card already allows numbers and keeps its model footer |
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
- The DeepSeek path keeps the existing chat consent and plan-data toggle. The estimate adds no new
  data class; it is model output over the same facts.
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
- The Siri estimate intent's implementation and its spoken-label guarantee (INT-9c, `ADR-INT-026`);
  this plan provides the shared shape it uses.
- The reminder nudge.
- New persistence, migration or training policy.

## 8. Open decisions

None blocking; the owner's 2026-11-29 answers settle the surfaces, the any-number rule, the
structured shape, persistence, the default-on opt-out toggle and conflict behaviour. `ADR-INT-025` is
accepted; implementation starts WP-A and WP-B together.
