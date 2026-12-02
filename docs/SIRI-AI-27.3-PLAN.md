# SIRI AI 27.3 — IMPLEMENTATION, TEST AND DEVICE-ACCEPTANCE PLAN

**Status:** draft 2026-11-29; SDK-independent prework in progress. **27.3-specific implementation
and adoption not started.** Work happens on branch `siri-intelligence` in this repository, with the
coordinated portfolio branch of the same name. The branch was merged to `development` on 2026-11-30
carrying only INT-14 (`MODEL-ESTIMATES.md`) and this draft; **no Siri preview code merges until the
adoption gate is accepted.** Gated on Xcode 27.3 and iOS 27.3 being installed on the owner's iPhone
(and watch, if 27.3 exposes Siri AI there), and on acceptance of portfolio `ADR-INT-024`. The
canonical cross-repository scope and gates are in the
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-9; this file owns the client build, tests and physical-device acceptance.

## 1. Decision summary

- The owner's iPhone and watch are the only targets. Raise both deployment targets from 27.0 to
  27.3; use the preview symbols directly, with no `@available` guards and no dual code path.
- Annotate every existing intent as a Siri tool, and add Siri **write** intents for the confirmed
  contracts. The existing finish intent stays an open-finish action; a new finish intent collects
  sRPE and completes. Every write calls the same route and validation as the app. Symptom logging is
  not planned (owner decision 2026-12-01).
- Ship a `Skills.skillsbundle`, host the existing snippet views in `CardSnippet`, use the 27.3
  semantic Spotlight index, and add a `SiriEvaluations` suite.
- Python remains the only authority for training numbers. Siri may quote the values in the intent
  result; ordinary Siri answers are authoritative-only. An explicit estimate goes through 9c's
  dedicated intent, which generates fresh from the app's model, never reuses/caches, and labels it;
  the spoken label is best-effort.
- Free Apple Intelligence quota only. The paid/expanded path is deferred.

## 2. Branch, preconditions and environment

- Siri work continues on branch `siri-intelligence`; the matching portfolio branch carries the plan
  and ADR. SDK-independent preparation may proceed on this branch before adoption, but the Siri
  preview surface merges only after the adoption gate and owner acceptance. The branch was merged to
  `development` on 2026-11-30 with INT-14 only, because INT-14 has no 27.3 dependency.
- No preview code is written on `development`.
- Keep all pre-27.3 preparation branch-only; it is not adoption evidence and must preserve the 27.0
  deployment targets and CI's existing Xcode/SDK/destination configuration. Source-level static
  validation may be wired into `scripts/ci.sh` without changing that configuration.
- Cross-repository links point at `development`, where these documents now live.

**Preconditions for 27.3-specific implementation and adoption.**

1. Xcode 27.3 with the 27.3 SDK on the MacBook.
2. iPhone on iOS 27.3; watch on watchOS 27.3 if the watch surface is included. The owner is not in
   the EU, so the preview is available.
3. `ADR-INT-024` accepted at the adoption gate.
4. [x] Green baseline on the 27.0 project, owner-confirmed 2026-12-01: `./scripts/ci.sh` passed at
   source/test tree `9afc12e` using Xcode 27.2 (27B52) and the iOS 27.2 simulator runtime: 647 tests,
   4 skipped, 0 failures. This original baseline predates the Skills prework and CI lint hook.
   Hosted iOS CI is also green on `development` at `acfb315`.
   **Post-prework CI rerun (2026-12-02):** `scripts/ci.sh` passed on `siri-intelligence` at the tree
   committed as `2465137`, using Xcode 27.2 (27B52) and the iOS 27.2 simulator runtime: 656 tests,
   4 skipped, 0 failures, zero compiler warnings (one permitted AppIntents tool notice). The Skills
   bundle validator passed, and the run includes the write-contract tests added for the 9b routes
   (`d0d139e`, `2cda693`, `838b077`, `2465137`). Documentation-only commits followed the build.

Before 1–3 hold, SDK-independent preparation may proceed only on `siri-intelligence`. This includes
the static Skills bundle and validator, documentation, fixtures and tests that use no 27.3 symbols.
Do not change deployment targets, CI SDK selection, entitlements or preview runtime behavior; do not
claim device acceptance. 27.3-specific APIs, integrated preview behavior, device acceptance,
adoption and merging remain gated on 1–3.

## 3. What already exists

- `StrengthCore/Sources/StrengthIntents`: provider protocol and registry, `ExerciseEntity` with
  `IndexedEntity`, digests and formatters. SwiftUI-free so the watch can link it.
- App-target intents: `TrainingOverviewIntent`, `LastWorkoutIntent`,
  `AverageSessionDurationIntent`, `ExerciseProgressionIntent`, `WeeklyReviewIntent`,
  `StartWorkoutShortcutIntent`, `FinishWorkoutShortcutIntent`.
- `FinishWorkoutShortcutIntent` **opens the running workout for sRPE and Finish**; it does not
  complete anything. The completion intent in 9b is separate.
- Watch intents: `ActionButtonStartWorkoutIntent`, `ActionButtonOpenFinishIntent`,
  `WatchLastWorkoutIntent`, `WatchOverviewIntent`, `WatchWeeklyReviewIntent`,
  `WatchProgressionIntent`.
- Snippet views, intent unit tests, metadata merging into `StrengthApp.app`, and
  `scripts/check-shortcut-phrases.sh`.
- SDK-independent prework now includes the approved Skills markdown files and a static validator on
  this branch. Xcode packaging and runtime consumption remain unverified until the 27.3 SDK is
  available. `CardSnippet`, the semantic Spotlight index and the `SiriEvaluations` harness remain
  unimplemented; their 27.3-specific work is in 9a.

## 4. Project and CI changes

- `StrengthApp.xcodeproj/project.xcproj`: `IPHONEOS_DEPLOYMENT_TARGET` 27.0 → 27.3 and
  `WATCHOS_DEPLOYMENT_TARGET` 27.0 → 27.3. Do not add per-declaration availability guards.
- `.github/workflows/ios-ci.yml`: move `DEVELOPER_DIR` to the Xcode 27.3 application once the
  runner image provides it; keep the Xcode 27 project format.
- `scripts/ci.sh`: no destination change expected; confirm after the SDK change.
- Any Siri capability/Info.plist key required by the 27.3 SDK is added only after the SDK check —
  do not guess an entitlement.
- Rollback is the reverse commit plus a reinstall; no server deploy and no data migration.

## 5. 9a — read-only adoption

### 5.1 Tool annotations and metadata

- Add `@AppIntent(.tool)` to the read-only intents and the lifecycle intents. The existing
  `FinishWorkoutShortcutIntent` is an **open-finish** action: relabel it and annotate it as that,
  never as completion. The separate `FinishWorkoutIntent` is added in 9b. Use
  `@AppIntent(.tool, schema:)` only where a schema is Shortcuts-only.
- Every intent keeps a `title`, a `description`, and a `description` on each parameter; every entity
  keeps a `title` and a `description` on each `@Property`.
- Read-only `perform()` stays side-effect-free. Lifecycle effects remain the user-configured
  HomeKit/Shortcuts actions, not training mutations.
- `RestActivityIntents` are `LiveActivityIntent`s, not Siri tools; leave them unannotated.

### 5.2 Skills bundle

- One `Skills.skillsbundle` in the app target; `Skills/<name>/SKILL.md` files: YAML frontmatter with
  only `name` and `description`, Markdown body ≤10,000 characters, no scripts or reference files.
  Until 9a the bundle lives at the repository root, outside the `StrengthApp/` folder that the app
  target includes wholesale: Xcode flattens nested resources into the app root, so keeping it there
  produced three colliding `SKILL.md` copies. 9a adds it as a folder reference so the directory
  structure survives packaging.
- Three narrow skills: **training overview**, **exercise progression**, **weekly review**. Each says
  when to use which intent and that spoken values come from the app.
- `scripts/check-siri-skills.sh` validates the exact bundle contents, frontmatter, approved
  descriptions and body size; `scripts/ci.sh` runs it before the Xcode builds.

**Owner-approved wording (2026-12-01; checked in at `Skills.skillsbundle/` as branch-only prework;
Xcode packaging and 27.3 runtime behavior remain unverified).**

`Skills/training-overview/SKILL.md`:

````markdown
---
name: training-overview
description: Use when the athlete asks for a broad summary of current training or how training is going.
---

# Training overview

For a broad question about current training, use `TrainingOverviewIntent`.

Answer from the facts returned by the app. You may summarize those facts, but do not calculate, extrapolate, or invent training values, readiness judgments, or prescriptions. Do not present an estimate as an authoritative result.

If the app returns incomplete or empty information, say so plainly rather than filling in missing details. For a question about a particular exercise or a completed week, use the corresponding skill instead.
````

`Skills/exercise-progression/SKILL.md`:

````markdown
---
name: exercise-progression
description: Use when the athlete asks how a particular exercise or lift is progressing.
---

# Exercise progression

For a question about the progression of a particular exercise or lift, use `ExerciseProgressionIntent`.

If the exercise is unclear, ask which one the athlete means. Answer only with the progression facts returned by the app. Do not calculate a trend, infer a cause, recommend a load, or turn an observed change into a training prescription.

If the app cannot resolve the exercise or does not return progression information, say so and offer to open the app.
````

`Skills/weekly-review/SKILL.md`:

````markdown
---
name: weekly-review
description: Use when the athlete asks for a review of a completed training week.
---

# Weekly review

For a review of a completed training week, use `WeeklyReviewIntent`.

Summarize only the facts returned by the app. Do not fill gaps, calculate additional totals, infer readiness, or create a prescription. If the result does not cover what the athlete asked about, explain that and offer to open the app.

For a question about overall current training, use the training overview skill. For a question about a particular exercise, use the exercise progression skill.
````

### 5.3 Snippet cards

- Wrap the existing value-in snippet views in `CardSnippet`. The views already render through
  `ImageRenderer`; this is a host wrapper, not a redesign.
- Snippets stay on the phone if the watch SDK does not expose `CardSnippet`.

### 5.4 Spotlight

- Add `URLRepresentableEntity` so a Spotlight result opens the app at the right destination.
- Keep the catalogue donation and `IndexedEntityQuery`; re-test the deferred INT-7 Spotlight case
  (Settings → Siri & Search → StrengthApp → Show Content in Search) and record the result in
  `DEVICE-ACCEPTANCE.md`.
- Verify the semantic index surfaces the exercised entities without the app being open.

### 5.5 SiriEvaluations

- Add a `SiriEvaluations` suite beside the intent unit tests. Minimum cases: last workout, overview,
  weekly review, exercise progression, average duration, an empty-window answer, an unknown exercise,
  and one free-form paraphrase per intent. The full matrix — cases, fixtures and pass criteria — is
  [SIRI-EVALUATIONS.md](SIRI-EVALUATIONS.md).
- The suite runs on the physical device, not only the simulator.

## 6. 9b — write intents

**Policy.** Every write intent calls the same route as the app, with the same bearer token,
idempotency key, validation and device rules. No Siri-only route, no client-side training
calculation, no fabricated values. Siri reads back the parsed action and asks for confirmation when
the action is irreversible, destructive or ambiguous. A failed validation is surfaced verbatim, never
retried silently. Only actions with confirmed contracts are in 9b; finish semantics are gated as
shown below, and symptom logging is out of scope.

| Action | Intent | Route | Confirmation / notes |
|---|---|---|---|
| Open finish surface (existing) | `FinishWorkoutShortcutIntent` — keep it, relabel title/description | **no route** | It opens the running workout for sRPE and Finish; it does not complete. Do not reuse its identifier for the completion action. Existing Shortcuts keep working. |
| Finish workout (new) | `FinishWorkoutIntent` | `POST /api/ios/v1/workouts/<id>/complete` | Requires `session_rpe` 1–10 or explicit `not_recorded: true`; optional `duration_min`, `notes`, `ended_at`, `productivity`, `pending_devices`; read back sets and end time; explicit confirmation; report the authoritative result. |
| Start workout | `StartWorkoutShortcutIntent` (annotate existing) | `POST /api/ios/v1/workouts` | Start is reversible via abandon; ask which plan if more than one is ready |
| Log a set | `LogSetIntent` | `POST /api/ios/v1/workouts/<id>/sets` | Phone-only; requires an active workout; explicit load/reps/RIR; no "add 2.5" arithmetic |
| Correct a set | `CorrectSetIntent` | `POST .../update-set` | Read back the set and the change |
| Remove a set | `RemoveSetIntent` | `POST .../remove-set` | Always confirm; never infer the set from a vague phrase |
| Record readiness | `RecordReadinessIntent` | `POST /api/ios/v1/readiness` | Values are validated against the effective registry; if a required field is missing, open the form rather than guess |
| Form rating | `RecordFormIntent` | `POST .../form` | 1–5 plus optional note; confirm the lift and rating |
| Scheduled deload | `ScheduledDeloadIntent` | `POST /api/ios/v1/prescriptions` with `scheduled_deload_decision: {event_id, decision, expected_decision_id}` | Accept/defer/dismiss; the current contract has **no defer date** (date-based postponement retired); the idempotency header is the operation identity; handle 409 `confirmation_required`, `decision_changed`, `decision_already_final`, `idempotency_conflict`, `deload_event_changed` without inventing a state. |

**Verified contract note (2026-11-29).** The scheduled-deload field is implemented: the backend
`POST /api/ios/v1/prescriptions` accepts `scheduled_deload_decision: {event_id, decision,
expected_decision_id}`, and `API.md` documents it. `confirmations` accepts only `drop`; it is not the
deload decision. There is no defer date in the current contract. The missing piece was the plan's
state mapping, now in the table above.

**Symptom logging is not planned.** The app has no iOS symptom capture, and the owner dropped the
feature on 2026-12-01. No authenticated iOS symptom route, client service, contract change or
`LogSymptomIntent` is added. `POST /api/state/symptom` stays the web/CLI surface, unchanged, and the
Progress screen keeps displaying the server-computed back-symptom summary.

**Watch.** Execution writes stay phone-committed. A watch Siri write either asks the phone to commit
or reports that the phone is needed; it never bypasses `watch_read_only`.

**Offline.** Reuse the existing offline ledger where the app already supports it. If a write cannot
be made durable, say so; do not accept and drop it.

**After the first write cut (9b-2).** The second cut is prescription settings and in-workout
substitution, both already on the app's routes: `POST /api/ios/v1/prescriptions` with `settings`
(minimum session and target minutes, session type, top-set intent, technique throttle), read back
from `GET /api/ios/v1/plans/current`; and `POST /api/ios/v1/workouts/<id>/execution` with
`change: substitution|addition`, read back against the frozen plan item. Constraints, suitability,
e1RM overrides and withdrawals, and declared breaks stay web/CLI-only — they have no iOS route and no
app surface, so they are not Siri candidates and each would need an iOS route and form first (owner
decision 2026-12-01). Bulk import and profile editing stay app-only.

## 7. Numbers and model estimates

- **Quote-only.** Siri states values returned by the intent. A number not in the intent output is not
  spoken as fact.
- **No computation.** "Add 2.5 kg" is resolved by reading the authoritative target or by the user
  stating the exact load, not by Siri arithmetic.
- **Model estimates are Phase 0 (INT-14), not a companion after Siri.** The enforceable dual-number
  surface is INT-14 (`ADR-INT-025`): authoritative value first, labelled estimate with
  model/version/time/inputs, never applied. The client shape and rendering are in
  [MODEL-ESTIMATES.md](MODEL-ESTIMATES.md). Ordinary Siri answers are authoritative-only; an
  explicit estimate goes through 9c below.
- **Siri estimate intent (9c).** A dedicated intent generates a **fresh** estimate from the app's
  model; nothing is reused or cached. The label is best-effort in speech; the snippet and app UI are
  the enforceable surfaces.

### 7.1 Siri estimate intent (9c, ADR-INT-026)

- The intent answers an explicit estimate request only; it is not the default answer path.
- It calls the app's configured model with the same facts the deterministic intent returned and
  returns the authoritative value plus `estimates[]`. It never looks up a prior chat, narration or
  Today estimate.
- Returned dialog/snippet: authoritative value first, then “model estimate — not used for your
  plan” with the model and time. For the allowlisted fields, the authoritative value comes from the
  intent's facts; the estimate entry never replaces it. Apple's model may paraphrase the spoken sentence; the snippet and
  the app UI are enforceable.
- Timeout, no key, offline, model unavailable or an invalid estimate returns **authoritative-only**.
  The estimate is optional; the authoritative answer is not delayed past its own path.
- No auto-apply; no rule reads it. Existing model consent applies; OS Siri consent is sufficient per
  the owner; the bearer token stays in the app.
- Settled v1 parameter set:

  | Field | Qualifier | Behaviour |
  |---|---|---|
  | `e1rm_kg` | exercise required, date optional | estimate the lift's e1RM |
  | `readiness.score` | date optional | estimate the readiness score |
  | `load_kg` | exercise required, today only | estimate a load for the current plan |

  Every other estimate request opens the app. An unresolved exercise or field asks a follow-up;
  free-form estimate questions stay in the app UI.

## 8. Watch

- Include watch Siri only if the 27.3 SDK exposes the API there. Raise the watch target with the
  phone. Intents are dialog-only; snippets stay on the phone. Execution writes remain phone-committed.
- If the API is absent, keep the watch on the existing stable intents and record the verification;
  do not claim a watch Siri surface.

## 9. Privacy and security

- Siri AI is an Apple-hosted surface: the athlete's spoken request and the values an intent returns
  are processed by Apple under the OS Siri consent. The app's Chat-model consent toggles cover the
  DeepSeek path, not the Siri surface; the OS consent is the Siri consent surface (owner decision
  2026-11-30/2026-12-01).
- **Approved privacy note (2026-12-01).** It enumerates what Siri may see:
  - read-only intents: readiness status, coverage and the score where the overview carries it; the
    planned or recorded sessions with lift names, loads, reps and RIR; progression; the weekly
    review, attendance and compliance facts;
  - the 9c estimate intent: those facts plus the athlete's estimate question (exercise, field, date);
  - write intents: only the values the athlete dictates — sRPE, load/reps/RIR, form rating, readiness
    answers, the deload decision, prescription settings, a substitution choice — plus the server's
    response and the read-back.
  It also records what never leaves: the bearer token and pairing credential (they stay in the app's
  API client and are never intent parameters), any symptom, note or clinical text (symptom logging
  was dropped on 2026-12-01), the MCP endpoint, token and tool catalogue, and raw HealthKit samples.
- **Placement.** This section and `ADR-INT-024` are the canonical note. At adoption, one paragraph is
  added under **Settings → Intelligence**, shown with the Siri integration, and a short section is
  added to `USER-GUIDE.md`, so the athlete can see what the surface carries before enabling a write.
  The note is in place before the first write intent is enabled.
- No onscreen entity donation, no cross-app actions, no MCP endpoint/token/catalogue exposed to Siri.
- Skills are advisory; they cannot override determinism or authorise a write.
- The 9c estimate intent sends the same facts to the selected model under the existing model
  consent; OS Siri consent is sufficient per the owner (2026-11-30). The estimate is optional and the
  authoritative path never waits on it.
- No fee-bearing call. The free daily quota is the only path.

## 10. Tests and CI

- Unit: metadata presence, parameter validation, digest formatting, snippet rendering,
  `IndexedEntity` lookup, skills-bundle validation, write-intent routing with a mocked client,
  idempotency replay, and the 400/409/410 error mapping.
- Write-contract tests (SDK-independent, already on the branch) pin the method, path, bearer and
  idempotency headers and the snake_case body for start, log a set, correct, remove, readiness,
  form rating, finish (including the explicit `not_recorded` flag), scheduled deload and plan
  settings. Every route a 9b intent will call is covered before the intent exists.
- `SiriEvaluations`: the cases in [SIRI-EVALUATIONS.md](SIRI-EVALUATIONS.md), including one write
  confirmation, one validation-failure case and the scheduled-deload accept/defer/dismiss states.
- 9c: a fresh model call, no cache/reuse, timeout/no-key/offline returns authoritative-only, the
  label appears in the snippet, and the authoritative values match the plain intent.
- `scripts/check-shortcut-phrases.sh` stays green; add the skills check if implemented.
- CI runs on Xcode 27.3 for the adoption branch. The 27.0 build is not a supported target after the
  change.

## 11. Device acceptance

Create `docs/acceptance/device/17-int-9-siri-ai.md` at acceptance and add the row to
`DEVICE-ACCEPTANCE.md`. Checklist:

- [ ] Install and launch on iOS 27.3; the app still builds from a clean checkout on Xcode 27.3.
- [ ] Free-form Siri answers each read-only question with the same deterministic values as the
      shortcut phrases.
- [ ] Snippet cards render; Spotlight finds an exercise and opens the app.
- [ ] Skills bundle validates at build time; the evaluation suite passes on the device.
- [ ] Start, log, correct and remove a workout set through Siri, with confirmation read-backs.
- [ ] The existing open-finish action opens the running workout; the new finish intent collects
      `session_rpe` or explicit `not_recorded`, reads back, confirms and reports the completion.
- [ ] Readiness, form rating and scheduled-deload writes round-trip and reject bad input; the deload
      accept/defer/dismiss states and the 409 conflict states are exercised.
- [ ] The 9c estimate intent returns a fresh labelled estimate with the authoritative value; a
      timeout/no-key/offline run returns authoritative-only; no prior estimate is reused.
- [ ] Watch Siri (if included) answers and defers execution writes to the phone.
- [ ] No paid/expanded prompt or purchase appears.

## 12. Out of scope / deferred

- Paid or expanded Apple Intelligence access (deferred; new owner decision required).
- EU availability.
- Onscreen entity donation and cross-app actions.
- MCP as a Siri transport.
- Model estimates being applied to a prescription.
- Bulk import and profile editing by voice; Siri opens the app. Constraint, suitability, e1RM-override
  and declared-break forms are web/CLI-only and not Siri candidates.
- Symptom logging, symptom write intents and an authenticated iOS symptom route (dropped 2026-12-01).
- Watch Siri if the 27.3 API is not available there.

## 13. Decisions recorded before implementation

Decided 2026-12-01: 9b-2 is prescription settings and in-workout substitution/addition;
constraints, suitability, e1RM overrides and withdrawals, and declared breaks are web/CLI-only and
out of Siri scope. The Siri privacy note is approved and published in §9; its Settings paragraph and
user-guide section ship with the surface at adoption.

**Resolved 2026-12-01:** owner approved the three Skills wording drafts in §5.2; bundle implementation
remains gated with INT-9.

## 14. References

- [Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md) §INT-9
- [ADR-INT-024](https://github.com/georgesdib/strength-app/blob/development/docs/decisions/TRAINING-INTELLIGENCE-ADR.md)
- [Server API](https://github.com/georgesdib/strength-training-app/blob/development/docs/API.md)
- [Training Intelligence contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/TRAINING-INTELLIGENCE-CONTRACT.md)
- [INT-7 Siri acceptance](acceptance/device/05-int-7-siri.md)
- [Agent contracts](AGENT-CONTRACTS.md) and [Agent workflows](AGENT-WORKFLOWS.md)
