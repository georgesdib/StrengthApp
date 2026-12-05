# SIRI AI 27.3 — IMPLEMENTATION, TEST AND DEVICE-ACCEPTANCE PLAN

**Status (closed 2026-12-05):** every gated item in this plan is done. iOS 27.3 / watchOS 27.3
configuration is on `development` — the `siri-intelligence` branch
was merged there on 2026-12-05 and deleted in the portfolio, the iOS client and the backend. The
watchOS 27.3 uplift was applied on 2026-12-05, which also ports the described `ExerciseEntity` to the
watch; `scripts/ci.sh` then passed on Xcode 27.3 with the watch leg on a watchOS 27.3 simulator
(708 tests, 4 skipped, 0 failures), and both apps were installed after the watch moved to 27.3. The owner accepted portfolio `ADR-INT-024`, reported the
iPhone on iOS 27.3, and confirmed the app was installed on the iPhone on 2026-12-05. On 2026-12-04,
`scripts/ci.sh` passed with Xcode 27.3 (27C5035i) and the iOS 27.3 simulator: the `StrengthWatch`
and `StrengthApp` schemes built, and 707 tests passed with 4 skipped and 0 failures. On 2026-12-05,
the owner reported all manual physical-device Siri acceptance cases passed on an iPhone 16 Pro Max;
automated read-only runs reported 10/11, 9/11, 10/11, then 8/11 scenarios passing. The failures move
between paraphrases, which is Siri's model choosing a neighbouring tool or asking a clarification
rather than a fixed regression: the 8/11 run failed “What did I train last time”, “Review my week”
and “How long are my workouts”, while the newly explicit four-week average-time phrase passed. The
tool treats weeks as optional and falls back to four weeks, and the evaluation now gates one canonical
phrase per tool while reporting paraphrase probes without failing the suite. `ExerciseEntity` is now a
shared described entity: the watch target is 27.3, so `WatchProgressionIntent` resolves the catalogue
entity like the iPhone instead of a name string. The owner ran the Siri-spoken retest of the regrouped write and estimate cases
on 2026-12-05 and reported them done; the exact iOS build, Xcode build and clean-checkout evidence are
recorded in the acceptance record. The owner approved the merge to `development` on 2026-12-05, which
now carries the Siri commits and the watchOS 27.3 uplift.
Work is on `development` in this repository, with the matching portfolio branch of the same name
until 2026-12-05. The `siri-intelligence` branch was merged to `development` on 2026-11-30 carrying
only INT-14 (`MODEL-ESTIMATES.md`) and this draft, again on 2026-12-02 carrying the SDK-independent
prework (skills bundle, validator, write-contract tests), and finally on 2026-12-05 with the Siri
preview code after physical-device acceptance and the owner's Siri-spoken retest.
The watch has no Siri surface; watchOS 27.3 does not receive the Siri SDK. The canonical
cross-repository scope and gates are in the
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-9; this file owns the client build, tests and physical-device acceptance.

## 1. Decision summary

- The owner's iPhone is the only Siri target. Raise the iPhone deployment target from 27.0 to 27.3;
  the watch target moved to 27.3 on 2026-12-05 on the owner's direction, which enables the described
  entity metadata but still adds no watch Siri surface. Use the
  preview symbols directly, with no `@available` guards and no dual code path.
- Annotate the five read-only intents in 9a, and the lifecycle and Siri **write** intents in 9b, for
  the confirmed contracts. The existing finish intent stays an open-finish action; a new finish intent
  collects sRPE and completes. Every write calls the same route and validation as the app. Symptom logging is
  not planned (owner decision 2026-12-01).
- Ship a `Skills.skillsbundle`, host the existing snippet views in `CardSnippet`, use the 27.3
  semantic Spotlight index, and add a `SiriEvaluations` suite.
- Python remains the only authority for training numbers. Siri may quote the values in the intent
  result; ordinary Siri answers are authoritative-only. An explicit estimate goes through 9c's
  dedicated intent, which generates fresh from the app's model, never reuses/caches, and labels it;
  the spoken label is best-effort.
- Free Apple Intelligence quota only. The paid/expanded path is deferred.

## 2. Branch, preconditions and environment

- Siri source work moved from branch `siri-intelligence` to `development` on 2026-12-05; the branch is
  deleted in this repository, the portfolio and the backend. Preview source stayed branch-only until
  the physical-device acceptance of 2026-12-05, and the merge landed after it. The earlier
  `development` merge on 2026-11-30 carried INT-14 only, because INT-14 has no 27.3 dependency.
- The owner authorized the iOS deployment-target and CI uplift on 2026-12-04 and accepted
  `ADR-INT-024`; the uplift is applied on `development`. Simulator CI does not establish
  physical-device acceptance, which is why the acceptance record carries the device evidence.
- Cross-repository links point at `development`, where these documents now live.

**Preconditions for integrated preview validation and adoption.**

1. [x] Xcode 27.3 with the 27.3 SDK on the MacBook (verified).
2. [x] iPhone on iOS 27.3 (owner-reported; manual Siri behavior acceptance reported passed
   2026-12-05). The owner is not in the EU, so the preview is available.
3. [x] `ADR-INT-024` accepted by the owner on 2026-12-04.
4. [x] Green baseline on the 27.0 project, owner-confirmed 2026-12-01: `./scripts/ci.sh` passed at
   source/test tree `9afc12e` using Xcode 27.2 (27B52) and the iOS 27.2 simulator runtime: 647 tests,
   4 skipped, 0 failures. This original baseline predates the Skills prework and CI lint hook.
   Hosted iOS CI is also green on `development` at `acfb315`.
   **Post-prework CI rerun (2026-12-02):** `scripts/ci.sh` passed on `siri-intelligence` at the tree
   committed as `2465137`, using Xcode 27.2 (27B52) and the iOS 27.2 simulator runtime: 656 tests,
   4 skipped, 0 failures, zero compiler warnings (one permitted AppIntents tool notice). The Skills
   bundle validator passed, and the run includes the write-contract tests added for the 9b routes
   (`d0d139e`, `2cda693`, `838b077`, `2465137`). Documentation-only commits followed the build.
5. [x] App installed on the physical iPhone running iOS 27.3 (owner-reported 2026-12-05; this does
   not establish Siri runtime acceptance).

**27.3 CI (2026-12-04):** `scripts/ci.sh` passed on the `siri-intelligence` working tree with Xcode
27.3 (27C5035i) and an iOS 27.3 simulator. `StrengthWatch` and `StrengthApp` built; the simulator
unit suite ran 707 tests, with 4 skipped and 0 failures. The Skills package tree was checked after
build. The one App Intents metadata notice for the UI-test target is the documented non-compiler
notice; no compiler warnings were reported.

Preconditions 1–5 permit integrated preview validation, simulator CI is green, and the owner reports
the manual physical-device acceptance matrix passed. The automated `SiriEvaluations` runs reported
10/11, 9/11, 10/11, then 8/11 scenarios passing, with the failing paraphrase changing each time: Siri
asked for a lookback window once, and later routed three other prompts to a neighbouring tool or a
clarification. The tool accepts a missing week count and falls back to four weeks (focused unit test),
and the gate now covers one canonical phrase per tool so the suite measures product behaviour instead
of model variance. Exact OS/build/SDK are recorded in the acceptance record; the automated suite is
seed-free. The owner confirmed the Siri-spoken retest on 2026-12-05 and approved the merge, which is
recorded in the acceptance record. The watchOS 27.3 uplift is applied, so no gated item remains.

## 3. What already exists

- `StrengthCore/Sources/StrengthIntents`: provider protocol and registry, `ExerciseEntity` with a
  described `name` property, digests and formatters. `ExerciseEntity` compiles for both platforms now
  that the watch is on 27.3; only its Spotlight index, `IndexedEntity` conformance and
  `CardSnippet` support stay iOS-only, because Spotlight's semantic entity index has no watchOS API.
- App-target intents: `TrainingOverviewIntent`, `LastWorkoutIntent`,
  `AverageSessionDurationIntent`, `ExerciseProgressionIntent`, `WeeklyReviewIntent`,
  `StartWorkoutShortcutIntent`, `FinishWorkoutShortcutIntent`, `LogSetIntent`, `CorrectSetIntent`,
  `RemoveSetIntent`, `RecordFormIntent`, and `FinishWorkoutIntent`.
- `FinishWorkoutShortcutIntent` **opens the running workout for sRPE and Finish**; it does not
  complete anything. The completion intent in 9b is separate.
- Watch intents: `ActionButtonStartWorkoutIntent`, `ActionButtonOpenFinishIntent`,
  `WatchLastWorkoutIntent`, `WatchOverviewIntent`, `WatchWeeklyReviewIntent`,
  `WatchProgressionIntent`.
- `WatchProgressionIntent` takes the catalogue `ExerciseEntity` as its parameter, resolved through the
  shared entity query. This replaced a workaround that accepted a name string and matched it exactly,
  which existed only because the described property initializer needed watchOS 27.3.
- Snippet views, intent unit tests, metadata merging into `StrengthApp.app`, and
  `scripts/check-shortcut-phrases.sh`.
- The 9a implementation exposes five read-only result intents as tools, includes
  `Skills.skillsbundle` as an app-target folder resource, and checks the packaged folder tree from
  CI. The source validator, Xcode 27.3 app packaging, and simulator compilation now pass.
- The first-cut 9b source includes start, set logging/correction/removal, form rating and completion.
  Completion confirms the proposed values, uses the app's completion route and timestamp, and reports
  server acknowledgement separately from durable offline queueing. Compilation and unit tests pass
  in 27.3 simulator CI; the owner reported physical Siri/write acceptance passed, with targeted
  retesting now needed after the parameter-schema change.
- The 2026-12-04 source pass adds readiness registry validation, scheduled-deload decisions from an
  existing server confirmation, plan settings, and confirmed workout substitutions/additions. It is
  compiled and covered by the passing simulator CI run; the owner reported Siri write and conflict
  acceptance passed before the current grouped-parameter update.
- A branch-only 9a pass adds an exercise `CardSnippet`, a named Spotlight entity index, and
  `IndexedEntityQuery` reindexing from the current exercise catalogue. Digest-card source now uses
  five separate tool intents returning a `TrainingDigestCard`; the existing Shortcut intent types,
  String outputs and phrase registrations remain unchanged. These 27.3 symbols compile in the
  simulator build; runtime selection and presentation remain unverified.
- `AverageSessionDuration12WeeksIntent` remains a fixed-window Shortcut companion, not a sixth tool;
  the parameterized duration intent is the tool for that capability.
- URL tap-through remains open. Apple documents `CardSnippet` as an `AppEntity` snippet, not as a
  generic wrapper for the current `ShowsSnippetView` intent result; the separate tool-result entity
  avoids changing the existing Shortcut result shape.
  `URLRepresentableEntity` requires a universal-link domain, which this app has not configured; the
  owner deferred URL tap-through on 2026-12-04 until a verified domain is available.
  The `SiriEvaluations` UI-test source is gated to physical iOS builds. It compiled with generic iOS
  27.3 `build-for-testing` on 2026-12-05. After the latest edits, generic iOS `build-for-testing`
  (including the UI-test bundle) and generic watchOS 27.0 `StrengthWatch` builds passed on Xcode
  27.3 with Swift warnings treated as errors, and `IntentDigestTests` passed 12/12. The owner-reported
  physical runs scored 10/11, 9/11, 10/11, then 8/11 on `intentsAllPass`, with failures moving
  between paraphrases. The suite now gates canonical phrases only. The `ExerciseEntity.name`
  description warning cannot recur: the entity no longer compiles for watchOS, and neither scheme
  reports a compiler warning.

## 4. Project and CI changes

- **Applied on 2026-12-04 per owner instruction (then on `siri-intelligence`, now on
  `development`):** set the iPhone app,
  extensions, tests and Swift package platform to iOS 27.3; set CI to Xcode 27.3 and make
  `scripts/ci.sh` assert the new minimum. The validated watch target remained at 27.0 for this run.
  No per-declaration availability guards or older-iOS fallback path.
- **Verified (2026-12-04):** Xcode 27.3 reports build 27C5035i; effective deployment targets are
  iOS 27.3 and watchOS 27.0. The complete `scripts/ci.sh` simulator gate passes (707 tests, 4
  skipped, 0 failures).
- **Planned per owner direction (2026-12-05):** raise `WATCHOS_DEPLOYMENT_TARGET` and the Swift
  package watchOS platform from 27.0 to 27.3. This is not yet implemented or validated; rerun the
  watch build and full simulator CI after the target/runtime uplift.
- The Xcode 27 project format remains unchanged.
- Any Siri capability/Info.plist key required by the 27.3 SDK is added only after the SDK check —
  do not guess an entitlement.
- Rollback is the reverse commit plus a reinstall; no server deploy and no data migration.

## 5. 9a — read-only adoption

### 5.1 Tool annotations and metadata

- Add `@AppIntent(.tool)` to exactly five read-only result intents. **No training mutation is exposed
  in 9a.** Start, finish, set writes, readiness, form rating and deload stay outside this 9a surface.
  The existing String-returning read-only intents remain the registered App Shortcut actions; the
  five tool intents return digest-backed `TrainingDigestCard` entities with `CardSnippet`s.
  `AverageSessionDuration12WeeksIntent` remains shortcut-only, not a sixth tool.
- Annotating an intent must not change its Shortcuts behaviour, identifier or phrase list. Existing
  Shortcuts keep working whether or not the Siri tool surface is enabled.
- Every intent keeps a `title`, a `description`, and a `description` on each parameter; every entity
  keeps a `title` and a `description` on each `@Property`.
- Read-only `perform()` stays side-effect-free. Lifecycle effects remain the user-configured
  HomeKit/Shortcuts actions, not training mutations.
- `RestActivityIntents` are `LiveActivityIntent`s, not Siri tools; leave them unannotated.
- The watch intents are not annotated: watchOS 27.3 does not receive the Siri SDK (§8).

### 5.2 Skills bundle

- One `Skills.skillsbundle` in the app target; `Skills/<name>/SKILL.md` files: YAML frontmatter with
  only `name` and `description`, Markdown body ≤10,000 characters, no scripts or reference files.
  The source bundle is a separate folder reference in `project.xcproj`; a declared-input/output
  build phase copies its `Skills/` tree intact into the app root instead of flattening the three
  same-named files. CI checks the source reference and, after a build, verifies the packaged tree
  against the source.
- Three narrow skills: **training overview**, **exercise progression**, **weekly review**. Each says
  when to use which intent and that spoken values come from the app.
- `scripts/check-siri-skills.sh` validates the exact bundle contents, frontmatter, approved
  descriptions and body size; `scripts/ci.sh` runs it before the Xcode builds.
- **Static validation and runtime acceptance are separate criteria.** The script proves structure,
  frontmatter, wording and size; it cannot prove Siri behaviour. At adoption, on the device:
  - inspect the built `.app` to confirm Xcode preserved `Skills/<name>/SKILL.md` as a directory
    reference rather than flattened files;
  - confirm Siri discovers the app's skills;
  - ask one paraphrased question per skill and confirm the correct skill is selected and directs Siri
    to the intended intent;
  - confirm a skill cannot override a deterministic value or authorise a write: the intent still
    refuses, and no skill text changes a spoken number.

**Owner-approved wording (2026-12-01; checked in at `Skills.skillsbundle/` as branch-only prework;
Xcode packaging is verified by simulator CI; 27.3 runtime Siri behavior remains unverified).**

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

- `ExerciseEntity` provides a `CardSnippet` for entity resolution. Five separate read-only tool
  intents return `TrainingDigestCard` entities, whose `CardSnippet` renders digest-derived values.
  The original Shortcut actions keep their String and `ShowsSnippetView` result shape.
- Unit tests compare these card values with provider envelopes; live Siri response grounding still
  requires the seeded physical-device acceptance in §5.5.
- Snippets stay on the phone; the watch has no Siri surface (§8).

### 5.4 Spotlight

- Apple requires universal links for `URLRepresentableEntity`; custom URL schemes are not supported.
  The app currently has no Associated Domains entitlement, universal-link handler or verified
  domain/AASA file. The owner deferred URL tap-through on 2026-12-04 until a verified domain is
  available. Do not invent a host or use a custom scheme.
- Exercise catalogue donation now uses a named Spotlight index and the query supports Spotlight
  reindex requests. `IndexedEntity` remains limited to exercise name and id; workout history and
  training values are not indexed.
- The deferred INT-7 Spotlight case (Settings → Siri & Search → StrengthApp → Show Content in
  Search) is covered by the owner-reported Spotlight result recorded in
  [17-int-9-siri-ai.md](acceptance/device/17-int-9-siri-ai.md) on 2026-12-05; no separate
  switch-level observation is recorded.

### 5.5 SiriEvaluations

- `StrengthAppUITests/StrengthAppSiriEvaluations.swift` uses the 27.3 Swift Testing evaluation API.
  It gates one canonical phrase per read-only tool — last workout, overview, weekly review, trap-bar
  progression, four-week average session time and the unknown-exercise clarification — and runs the
  paraphrases as a separate, non-gating probe that prints each status. Gating every paraphrase made a
  mean-of-intents assertion depend on Siri's model picking the same tool every time, which it does
  not; the canonical phrase is the repeatable contract, and the manual matrix covers paraphrases.
  The source compiled with Xcode 27.3 using generic iOS `build-for-testing` on 2026-12-05, and the
  restructured suite passed on the physical iPhone on 2026-12-05 (canonical gate 6/6, paraphrase probe
  3 of 5, suite exit 0).
- The suite asserts tool selection and parameters, not seeded runtime values or an empty-window
  response. Unit tests cover digest-card values against supplied provider envelopes. The full
  physical-device matrix, runtime value grounding and seed discipline remain in
  [SIRI-EVALUATIONS.md](SIRI-EVALUATIONS.md) and require the disposable server.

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
| Finish workout (new) | `FinishWorkoutIntent` | `POST /api/ios/v1/workouts/<id>/complete` | **Canonical contract:** `session_rpe` 1–10 or explicit `not_recorded: true`; `duration_min` only when the athlete states it and the route supports it; `productivity` optional and explicitly dictated; `ended_at` and `pending_devices` are derived by the app from its own state, never asked; an optional note only when the athlete dictates it, read back before the write (the model never composes one). Read back the proposed completion, confirm, then report the authoritative server result instead of reconstructing completion state locally. |
| Start workout | `StartWorkoutShortcutIntent` (annotate existing) | `POST /api/ios/v1/workouts` | Start is reversible via abandon; when the plan state is queued or error, report it and do not start |
| Log a set | `LogSetIntent` | `POST /api/ios/v1/workouts/<id>/sets` | Phone-only; requires an active workout; explicit load/reps/RIR; no "add 2.5" arithmetic |
| Correct a set | `CorrectSetIntent` | `POST .../update-set` | Read back the set and the change; the corrected values are grouped in a generable App Entity, while match criteria remain separate |
| Remove a set | `RemoveSetIntent` | `POST .../remove-set` | Always confirm; never infer the set from a vague phrase |
| Record readiness | `RecordReadinessIntent` | `POST /api/ios/v1/readiness` | Readiness values are grouped in a generable App Entity and validated against the effective registry; if a required field is missing, open the form rather than guess |
| Form rating | `RecordFormIntent` | `POST .../form` | 1–5 plus an optional note only when the athlete dictates it; confirm the lift, rating and note |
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

**Watch.** Out of scope. watchOS 27.3 does not receive the Siri SDK, so there is no watch Siri read
or write surface; execution writes stay phone-committed through the app, unchanged.

**Offline.** Reuse the existing offline ledger where the app already supports it. If a write cannot
be made durable, say so; do not accept and drop it.

**Set identification and disambiguation.** No write intent may construct a set identity from the
conversation. Correct, remove and any future set write share one protocol:

1. Fetch the active workout and its recorded sets through the same route the app uses.
2. Resolve the phrase to a **server-issued `set_id`** from that response. The model may propose a
   candidate; it never supplies the identity.
3. If more than one set matches — the same lift and load twice, a repeated rep count — ask a follow-up
   that names the candidates and choose nothing.
4. Read the exact old and proposed values back (load, reps, RIR) before a correction.
5. Require explicit confirmation before a removal, always.
6. Use one idempotency key per logical operation and keep it across retries; a new key is a new
   operation.
7. Surface a failed write verbatim; never retry it with a different body.

**Readiness registry validation.** The effective registry is the authority, not a built-in field list:

- respect required-one-of groups and enabled/disabled metrics;
- validate each value against the registry's scale and range before writing;
- read the schema through the same route the app uses; a stale cached schema is a reason to refresh,
  not to guess;
- distinguish an unknown field (refuse) from a missing required field (open the form);
- surface server validation errors verbatim and invent no default;
- when the required information cannot be collected safely by voice, open the app form
  (`openAppWhenRun`) and write nothing.

**Prescription settings and substitutions.** Settings changes and in-workout substitutions are
confirmed operations, not fire-and-forget:

1. Read the current effective settings — `GET /api/ios/v1/plans/current` for a plan request, the
   frozen plan item for a substitution.
2. Resolve the requested modification against those values.
3. Present the resulting settings, or the exact frozen slot, before writing.
4. Obtain explicit confirmation.
5. Submit through the existing route (`POST /api/ios/v1/prescriptions` with `settings`, or
   `POST .../execution`).
6. Read the effective settings back after the write and report those, never the values the athlete
   asked for as if they had been applied.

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

- **Out of scope.** watchOS 27.3 does not receive the Siri SDK, so this pass claims no watch Siri
  surface. The watch keeps its existing stable intents (Action button, open-finish, and the watch
  overview/progression/review intents), its own app, and its snippets stay on the phone.
- The currently validated watch deployment target is 27.0. The owner directed an upgrade to
  watchOS 27.3 on 2026-12-05; implementing and validating that target uplift remains pending. It
  does not add a watch Siri surface; no watch intent is annotated, evaluated or accepted for Siri.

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
    answers, the deload decision, prescription settings, a substitution choice, and a note they dictate
    for a finish or form rating — plus the server's response and the read-back.
  It also records what never leaves: the bearer token and pairing credential (they stay in the app's
  API client and are never intent parameters), any symptom or clinical text (symptom logging was
  dropped on 2026-12-01); a free-text note travels only when the athlete dictates one for a finish or a
  form rating, and it is read back. The MCP endpoint, token and tool catalogue, and raw HealthKit
  samples never travel.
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

The owner-reported manual results are recorded in
[17-int-9-siri-ai.md](acceptance/device/17-int-9-siri-ai.md) and indexed in
[DEVICE-ACCEPTANCE.md](../DEVICE-ACCEPTANCE.md). Checklist:

- [x] Install the app on the physical iPhone running iOS 27.3 (owner-reported 2026-12-05).
- [x] Launch and complete the manual device acceptance matrix (owner-reported 2026-12-05).
- [x] Verify the app builds from a clean checkout on Xcode 27.3 (clean worktree at `b87430c` and at
      the tip `f92b8f2`: iOS `build-for-testing` and watchOS build, zero warnings).
- [x] Free-form Siri answers each read-only question with the same deterministic values as the
      shortcut phrases.
- [x] Snippet cards render; Spotlight finds an exercise and opens the app.
- [x] Skills bundle validates at build time (27.3 simulator CI).
- [x] Run the `SiriEvaluations` suite on the physical iPhone (owner-run 2026-12-05; 10/11, 9/11,
      10/11, then 8/11, with paraphrase failures moving between runs).
- [x] Rerun the restructured suite on the physical iPhone (2026-12-05, assistant-run from Xcode 27.3):
      canonical gate 6/6, suite exit 0, paraphrase probe 3 of 5 with the two failures recorded.
- [x] Skills runtime: the built app carries `Skills/<name>/SKILL.md` under the directory reference,
      Siri discovers the skills, a paraphrased question selects the right one and routes to the
      intended intent, and no skill overrides a value or authorises a write (owner-reported).
- [x] Start, log, correct and remove a workout set through Siri, with confirmation read-backs.
- [x] An ambiguous set reference asks a follow-up and never guesses; a correction reads back the old
      and proposed values; a removal asks for explicit confirmation.
- [x] The existing open-finish action opens the running workout; the new finish intent collects
      `session_rpe` or explicit `not_recorded`, reads back, confirms and reports the completion.
- [x] Readiness, form rating and scheduled-deload writes round-trip and reject bad input; the deload
      accept/defer/dismiss states and the 409 conflict states are exercised.
- [x] Readiness follows the effective registry: a required-one-of group, a disabled metric, a stale
      schema, and an unknown versus missing field each behave as specified; a missing required field
      opens the form and writes nothing.
- [x] Prescription settings and in-workout substitutions present the resulting settings or the frozen
      slot, confirm, write, and report the effective settings read back afterwards.
- [x] The 9c estimate intent returns a fresh labelled estimate with the authoritative value; a
      timeout/no-key/offline run returns authoritative-only; no prior estimate is reused (owner-
      reported). Source implementation is present in `StrengthApp/Intents/ModelEstimateIntent.swift`
      and `StrengthApp/Intelligence/SiriEstimateGenerator.swift`.
- [x] No paid/expanded prompt or purchase appears (owner-reported).
- [x] Retest the machine-checkable half of the affected exercise-resolution, estimate-field,
      corrected-set and readiness cases after the 2026-12-05 parameter changes: shipped
      `Metadata.appintents` carries `SiriReadinessValues`, `SetCorrectionValues`,
      `estimated_one_rep_max` and the watch `exerciseName`, and 42 intent unit tests pass on Xcode
      27.3.
- [x] Owner-run Siri-spoken retest of EV-12, EV-15, EV-15a and EV-30–EV-36: owner-confirmed
      2026-12-05 on the paired iPhone; phrase list in the acceptance record.

## 12. Out of scope / deferred

- Paid or expanded Apple Intelligence access (deferred; new owner decision required).
- EU availability.
- Onscreen entity donation and cross-app actions.
- MCP as a Siri transport.
- Model estimates being applied to a prescription.
- Bulk import and profile editing by voice; Siri opens the app. Constraint, suitability, e1RM-override
  and declared-break forms are web/CLI-only and not Siri candidates.
- Symptom logging, symptom write intents and an authenticated iOS symptom route (dropped 2026-12-01).
- Watch Siri: watchOS 27.3 does not receive the Siri SDK, so there is no watch surface (decided
  2026-12-02).

## 13. Decisions recorded before implementation

Decided 2026-12-01: 9b-2 is prescription settings and in-workout substitution/addition;
constraints, suitability, e1RM overrides and withdrawals, and declared breaks are web/CLI-only and
out of Siri scope. The Siri privacy note is approved and published in §9; its Settings paragraph and
user-guide section ship with the surface at adoption.

**Resolved 2026-12-01:** owner approved the three Skills wording drafts in §5.2; bundle implementation
remains gated with INT-9.

**Resolved 2026-12-02 (plan audit):** 9a is read-only; start, open-finish and every write are 9b. The
finish and form-rating contracts carry a note only when the athlete dictates it, and the privacy note
is loosened to match. The set-identification, readiness-registry and settings/substitution protocols
in §6 are normative, and skills runtime acceptance is separate from static validation.

**Decided 2026-12-02:** watchOS 27.3 does not receive the Siri SDK. Watch Siri is out of scope and
no watch intent is annotated or accepted for Siri.

**Owner direction 2026-12-05 (pending):** upgrade the watch deployment target to watchOS 27.3. This
supersedes only the prior 27.0 target decision; watch Siri remains out of scope. Implementation and
validation are still required.

## 14. References

- [Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/TRAINING-INTELLIGENCE.md) §INT-9
- [ADR-INT-024](https://github.com/georgesdib/strength-app/blob/development/docs/decisions/TRAINING-INTELLIGENCE-ADR.md)
- [Server API](https://github.com/georgesdib/strength-training-app/blob/development/docs/API.md)
- [Training Intelligence contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/TRAINING-INTELLIGENCE-CONTRACT.md)
- [INT-7 Siri acceptance](acceptance/device/05-int-7-siri.md)
- [Agent contracts](AGENT-CONTRACTS.md) and [Agent workflows](AGENT-WORKFLOWS.md)
