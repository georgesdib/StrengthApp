# SIRI AI 27.3 — IMPLEMENTATION, TEST AND DEVICE-ACCEPTANCE PLAN

**Status:** draft 2026-11-29. **Not started.** Work happens on branch `siri-intelligence` in this
repository, with the coordinated portfolio branch of the same name. The branch was merged to
`development` on 2026-11-30 carrying only INT-14 (`MODEL-ESTIMATES.md`) and this draft; **no Siri
preview code merges until the adoption gate is accepted.** Gated on Xcode 27.3 and iOS 27.3 being
installed on the owner's iPhone (and watch, if 27.3 exposes Siri AI there), and on acceptance of
portfolio `ADR-INT-024`. The canonical cross-repository scope and gates are in the
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-9; this file owns the client build, tests and physical-device acceptance.

## 1. Decision summary

- The owner's iPhone and watch are the only targets. Raise both deployment targets from 27.0 to
  27.3; use the preview symbols directly, with no `@available` guards and no dual code path.
- Annotate every existing intent as a Siri tool, and add Siri **write** intents for the confirmed
  contracts. The existing finish intent stays an open-finish action; a new finish intent collects
  sRPE and completes. The symptom intent waits for a new authenticated iOS route. Every write calls
  the same route and validation as the app.
- Ship a `Skills.skillsbundle`, host the existing snippet views in `CardSnippet`, use the 27.3
  semantic Spotlight index, and add a `SiriEvaluations` suite.
- Python remains the only authority for training numbers. Siri may quote the values in the intent
  result; ordinary Siri answers are authoritative-only. An explicit estimate goes through 9c's
  dedicated intent, which generates fresh from the app's model, never reuses/caches, and labels it;
  the spoken label is best-effort.
- Free Apple Intelligence quota only. The paid/expanded path is deferred.

## 2. Branch, preconditions and environment

- Siri work continues on branch `siri-intelligence`; the matching portfolio branch carries the plan
  and ADR. The Siri surface merges only after the adoption gate and owner acceptance. The branch was
  merged to `development` on 2026-11-30 with INT-14 only, because INT-14 has no 27.3 dependency.
- No preview code is written on `development`.
- Cross-repository links point at `development`, where these documents now live.

**Preconditions.**

1. Xcode 27.3 with the 27.3 SDK on the MacBook.
2. iPhone on iOS 27.3; watch on watchOS 27.3 if the watch surface is included. The owner is not in
   the EU, so the preview is available.
3. `ADR-INT-024` accepted at the adoption gate, after the Siri Integration Advisor review is
   available.
4. A green baseline: `./scripts/ci.sh` on the current 27.0 project before the target change.
5. No preview code is written before 1–3 hold. The draft is the only artifact now.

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
- `CardSnippet`, the skills bundle, the semantic Spotlight index and `SiriEvaluations` do **not**
  exist yet; they are 9a.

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
- Three narrow skills: **training overview**, **exercise progression**, **weekly review**. Each says
  when to use which intent and that spoken values come from the app.
- No number is hardcoded in a skill. No skill states a load, e1RM, RIR, set count, readiness verdict,
  gate or prescription as static text.
- Add a small validation script (for example `scripts/check-siri-skills.sh`) for frontmatter, size,
  and forbidden numeric claims; wire it into `scripts/ci.sh` if the bundle format allows a stable
  check.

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
  and one free-form paraphrase per intent.
- The suite runs on the physical device, not only the simulator.

## 6. 9b — write intents

**Policy.** Every write intent calls the same route as the app, with the same bearer token,
idempotency key, validation and device rules. No Siri-only route, no client-side training
calculation, no fabricated values. Siri reads back the parsed action and asks for confirmation when
the action is irreversible, destructive or ambiguous. A failed validation is surfaced verbatim, never
retried silently. Only actions with confirmed contracts are in 9b; finish semantics and symptom
persistence are gated as shown.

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
| Symptom | `LogSymptomIntent` — **blocked** | **new authenticated iOS route required** | Backend prerequisite: bearer + Idempotency-Key, existing validation and attribution, append-only persistence. `POST /api/state/symptom` is the unauthenticated web/CLI surface and is not acceptable. Confirm region, level, timing, settle answer and optional attribution before appending. |

**Verified contract note (2026-11-29).** The scheduled-deload field is implemented: the backend
`POST /api/ios/v1/prescriptions` accepts `scheduled_deload_decision: {event_id, decision,
expected_decision_id}`, and `API.md` documents it. `confirmations` accepts only `drop`; it is not the
deload decision. There is no defer date in the current contract. The missing piece was the plan's
state mapping, now in the table above.

**Backend prerequisite — authenticated iOS symptom write.** Add `POST /api/ios/v1/symptoms` (name
to be fixed in the contract) with device bearer auth, Idempotency-Key, the existing symptom and
attribution validation, and the same append-only persistence as the web/CLI path; update the iOS
contract, server tests and the iOS client service. Only then can `LogSymptomIntent` exist. This is
not an action the app already supports on iOS and is not part of the first write cut.

**Watch.** Execution writes stay phone-committed. A watch Siri write either asks the phone to commit
or reports that the phone is needed; it never bypasses `watch_read_only`.

**Offline.** Reuse the existing offline ledger where the app already supports it. If a write cannot
be made durable, say so; do not accept and drop it.

**After the first write cut (9b-2), if the routes exist:** constraints, suitability, e1RM overrides and
withdrawals, declared breaks. These are multi-field forms; they are candidates only if they can be
read back safely. Bulk import and profile editing stay app-only; Siri opens the app.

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

- Siri AI is an Apple-hosted surface. Record which envelopes and parameters it may see. The
  read-only intents already expose readiness and training context; the planned symptom intent will
  carry the region, level, timing, settle answer, optional note and attribution the athlete
  dictates. The bearer token and pairing credential stay in the app's API client and are never
  intent parameters. The privacy note enumerates those parameters and the OS consent before the
  symptom intent is enabled.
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
- `SiriEvaluations`: the cases in §5.5 plus one write confirmation, one validation-failure case and
  the scheduled-deload accept/defer/dismiss states.
- 9c: a fresh model call, no cache/reuse, timeout/no-key/offline returns authoritative-only, the
  label appears in the snippet, and the authoritative values match the plain intent.
- `scripts/check-shortcut-phrases.sh` stays green; add the skills check if implemented.
- CI runs on Xcode 27.3 for the adoption branch. The 27.0 build is not a supported target after the
  change.

## 11. Device acceptance

Create `docs/acceptance/device/16-int-9-siri-ai.md` at acceptance and add the row to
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
- [ ] The symptom intent is absent until the authenticated iOS route exists and passes its own
      contract tests; then the symptom write round-trips.
- [ ] The 9c estimate intent returns a fresh labelled estimate with the authoritative value; a
      timeout/no-key/offline run returns authoritative-only; no prior estimate is reused.
- [ ] Watch Siri (if included) answers and defers execution writes to the phone.
- [ ] No paid/expanded prompt or purchase appears.
- [ ] The Siri Integration Advisor review is recorded.

## 12. Out of scope / deferred

- Paid or expanded Apple Intelligence access (deferred; new owner decision required).
- EU availability.
- Onscreen entity donation and cross-app actions.
- MCP as a Siri transport.
- Model estimates being applied to a prescription.
- Bulk/profile/constraint forms by voice; Siri opens the app.
- Watch Siri if the 27.3 API is not available there.

## 13. Open decisions before implementation

1. The authenticated iOS symptom route is a backend prerequisite (name, contract, tests); it is not
   a Siri-only change.
2. The exact 9b-2 set (constraints, suitability, e1RM overrides, breaks) after the first write cut.
3. Skills content approval (three skills, wording).
4. The privacy note for Apple-hosted Siri and the health-class fields already in the read-only intents.

## 14. References

- [Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md) §INT-9
- [ADR-INT-024](https://github.com/georgesdib/strength-app/blob/development/docs/decisions/TRAINING-INTELLIGENCE-ADR.md)
- [Server API](https://github.com/georgesdib/strength-training-app/blob/development/docs/API.md)
- [Training Intelligence contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/TRAINING-INTELLIGENCE-CONTRACT.md)
- [INT-7 Siri acceptance](acceptance/device/05-int-7-siri.md)
- [Agent contracts](AGENT-CONTRACTS.md) and [Agent workflows](AGENT-WORKFLOWS.md)
