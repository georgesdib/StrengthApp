# SIRI AI 27.3 — IMPLEMENTATION, TEST AND DEVICE-ACCEPTANCE PLAN

**Status:** draft 2026-11-29. **Not started.** Work happens on branch `siri-intelligence` in this
repository, with the coordinated portfolio branch of the same name; nothing merges to
`development`/`main` until the adoption gate is accepted. Gated on Xcode 27.3 and iOS 27.3 being
installed on the owner's iPhone (and watch, if 27.3 exposes Siri AI there), and on acceptance of
portfolio `ADR-INT-024`. The canonical cross-repository scope and gates are in the
[Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/siri-intelligence/docs/plans/TRAINING-INTELLIGENCE.md)
§INT-9; this file owns the client build, tests and physical-device acceptance.

## 1. Decision summary

- The owner's iPhone and watch are the only targets. Raise both deployment targets from 27.0 to
  27.3; use the preview symbols directly, with no `@available` guards and no dual code path.
- Annotate every existing intent as a Siri tool, and add Siri **write** intents for the actions the
  app already supports. Every write calls the same route and validation as the app.
- Ship a `Skills.skillsbundle`, host the existing snippet views in `CardSnippet`, use the 27.3
  semantic Spotlight index, and add a `SiriEvaluations` suite.
- Python remains the only authority for training numbers. Siri may quote the values in the intent
  result; model-derived numbers are Phase 0 INT-14's labelled estimate channel, never applied.
  On Siri the label is best-effort.
- Free Apple Intelligence quota only. The paid/expanded path is deferred.

## 2. Branch, preconditions and environment

- All work happens on branch `siri-intelligence`; the matching portfolio branch carries the plan and
  ADR. Merge only after the adoption gate and owner acceptance.
- No preview code is written on `development`.
- Cross-repository links point at the matching `siri-intelligence` branches until the merge.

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

- Add `@AppIntent(.tool)` to the read-only intents and the lifecycle intents. Use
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
retried silently.

| Action | Intent (new) | Route | Confirmation / notes |
|---|---|---|---|
| Start workout | `StartWorkoutShortcutIntent` (annotate existing) | `POST /api/ios/v1/workouts` | Start is reversible via abandon; ask which plan if more than one is ready |
| Log a set | `LogSetIntent` | `POST /api/ios/v1/workouts/<id>/sets` | Phone-only; requires an active workout; explicit load/reps/RIR; no "add 2.5" arithmetic |
| Correct a set | `CorrectSetIntent` | `POST .../update-set` | Read back the set and the change |
| Remove a set | `RemoveSetIntent` | `POST .../remove-set` | Always confirm; never infer the set from a vague phrase |
| Finish workout | `FinishWorkoutShortcutIntent` (annotate existing) | `POST .../complete` | Read back sets and the end time; finish is irreversible |
| Record readiness | `RecordReadinessIntent` | `POST /api/ios/v1/readiness` | Values are validated against the effective registry; if a required field is missing, open the form rather than guess |
| Form rating | `RecordFormIntent` | `POST .../form` | 1–5 plus optional note; confirm the lift and rating |
| Scheduled deload | `ScheduledDeloadIntent` | `POST /api/ios/v1/prescriptions` with `scheduled_deload_decision` | Accept/defer/dismiss; defer requires a date; confirm |
| Symptom | `LogSymptomIntent` | **route gap** | The app has no iOS symptom write route today; add one under the existing symptom contract or reuse the validated state route. Confirm region, level, timing, settle answer and optional attribution before appending. |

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
  [MODEL-ESTIMATES.md](MODEL-ESTIMATES.md). Siri consumes that contract; its label is best-effort
  because Apple's model writes the final sentence, and the evaluation suite records what Siri
  actually says. The app UI is the enforceable surface.

## 8. Watch

- Include watch Siri only if the 27.3 SDK exposes the API there. Raise the watch target with the
  phone. Intents are dialog-only; snippets stay on the phone. Execution writes remain phone-committed.
- If the API is absent, keep the watch on the existing stable intents and record the verification;
  do not claim a watch Siri surface.

## 9. Privacy and security

- Siri AI is an Apple-hosted surface. Record which envelopes it may see; the existing read-only
  intents already return readiness and training context. No measurement, symptom note, attribution
  or credential is added to the Siri path.
- No onscreen entity donation, no cross-app actions, no MCP endpoint/token/catalogue exposed to Siri.
- Skills are advisory; they cannot override determinism or authorise a write.
- No fee-bearing call. The free daily quota is the only path.

## 10. Tests and CI

- Unit: metadata presence, parameter validation, digest formatting, snippet rendering,
  `IndexedEntity` lookup, skills-bundle validation, write-intent routing with a mocked client,
  idempotency replay, and the 400/409/410 error mapping.
- `SiriEvaluations`: the cases in §5.5 plus one write confirmation and one validation-failure case.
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
- [ ] Start, log, correct, remove and finish a workout through Siri, with confirmation read-backs.
- [ ] Readiness, form rating, scheduled-deload and symptom writes round-trip and reject bad input.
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

1. The symptom write route: add an iOS route or reuse the validated state route.
2. The exact 9b-2 set (constraints, suitability, e1RM overrides, breaks) after the first write cut.
3. Skills content approval (three skills, wording).
4. The companion model-estimate decision (`ADR-INT-025`) and which fields are eligible.
5. The privacy note for Apple-hosted Siri and the health-class fields already in the read-only intents.

## 14. References

- [Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/siri-intelligence/docs/plans/TRAINING-INTELLIGENCE.md) §INT-9
- [ADR-INT-024](https://github.com/georgesdib/strength-app/blob/siri-intelligence/docs/decisions/TRAINING-INTELLIGENCE-ADR.md)
- [Server API](https://github.com/georgesdib/strength-training-app/blob/development/docs/API.md)
- [Training Intelligence contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/TRAINING-INTELLIGENCE-CONTRACT.md)
- [INT-7 Siri acceptance](acceptance/device/05-int-7-siri.md)
- [Agent contracts](AGENT-CONTRACTS.md) and [Agent workflows](AGENT-WORKFLOWS.md)
