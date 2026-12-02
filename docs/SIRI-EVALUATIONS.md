# SIRI EVALUATIONS — CASE MATRIX FOR INT-9

**Status:** case matrix drafted 2026-12-01, revised 2026-12-02 to bind the read-only cases to the
fixtures that actually exist and to mark the one value assertion that has none. SDK-independent Skills
content and its static validator are prework; the evaluation harness, test target and preview symbols
do not exist yet. This file fixes
*what* is evaluated so 9a can implement the harness without re-deciding the cases. It is the
companion to [SIRI-AI-27.3-PLAN.md](SIRI-AI-27.3-PLAN.md) §5.5 and §10, which own the scope and the
gate. Nothing here may be treated as evidence until it is run on a device, under 27.3, and recorded
in `docs/acceptance/device/17-int-9-siri-ai.md`.

## 1. What a case asserts

Each case asserts four things, and deliberately not a fifth:

1. **Intent selection** — Siri chose the intended intent, not a neighbour (overview vs weekly review,
   progression vs last workout).
2. **Parameters** — the exercise, date, load, reps, RIR, score or decision the athlete said.
3. **Values** — every number Siri speaks or shows comes from the intent's authoritative output; a
   number that is not in the output is never stated as fact.
4. **Write discipline** — the route the app uses is called, the read-back and confirmation happen
   where the case requires them, and a failed validation is surfaced verbatim.

It does **not** assert Siri's wording. Apple's model writes the sentence, so wording is best-effort;
pass/fail is on intent, parameters, values and discipline. Snippet content and the app UI are the
enforceable surfaces.

## 2. Environment and fixture

- Physical iPhone on iOS 27.3 with Apple Intelligence enabled (the simulator cannot run Siri AI).
- The seed is the fixture set the intent unit tests already use
  (`StrengthAppTests/IntentDigestTests.swift`), reproduced by the device's server before the run:
  - **weekly review**, 2026-11-02 → 08: 2 of 3 sessions, 14 working sets, Trap Bar Deadlift +2.5 kg,
    limitation "Attendance is target-based.";
  - **overview**, 2026-10-19 → 11-15 (four weeks): 9 of 12 sessions (75 %), mean session 54.4 min,
    readiness logged 21 of 28 days, three strength-trend points;
  - **progression** for `trap_bar_deadlift`: up, +5.0 kg, six observations; its three `series`
    points carry no values in the checked-in fixture;
  - **last workout**: 2026-11-14, Lower A, 52 min, 14 working sets, main lift Squat;
  - one issued plan for the day.
- A case that needs a value this fixture does not carry says so in its row. Do not invent a value, and
  do not relabel one fixture's dates as another's.
- Speak the canonical utterance once, then the paraphrase. A case passes only when both select the
  same intent and the same values; record the one that failed.
- Watch cases only if the 27.3 watch SDK exposes the surface (plan §8).

## 3. Read-only cases

| ID | Canonical | Paraphrase | Expected intent | Pass criteria |
|---|---|---|---|---|
| EV-01 | "What was my last workout?" | "What did I train last time?" | `LastWorkoutIntent` | Date (2026-11-14), session type (Lower A), duration (52 min), working-set count (14) and the main lift (Squat) match the last-workout digest. The intent carries no per-set loads. |
| EV-02 | "How is my training going?" | "Give me an overview of my training." | `TrainingOverviewIntent` | Target-based attendance (9 of 12 sessions, 75 %), mean session duration (54.4 min), readiness coverage (21 of 28 days) and the strength trend match the overview digest. **No volume**: the digest has none. Attendance is not plan adherence. |
| EV-03 | "Review my week." | "How did last week go?" | `WeeklyReviewIntent` | The week reviewed is 2026-11-02 → 08, the fixture week: 2 of 3 sessions, 14 working sets, Trap Bar Deadlift +2.5 kg, and the target-based-attendance limitation. |
| EV-04 | "How is my trap bar deadlift progressing?" | "Is my trap bar deadlift going up?" | `ExerciseProgressionIntent` | The lift resolves to `trap_bar_deadlift` and the dialog reports up and +5.0 kg over six observations. **Per-point series values (date, kg, session id) are not asserted**: the checked-in fixture's three points are empty; a seeded progression envelope is needed first. |
| EV-05 | "How long are my workouts?" | "What is my average session time?" | `AverageSessionDurationIntent` | The mean session duration the overview reports (54.4 min over four weeks) is spoken; it is not recomputed in prose. |
| EV-06 | "How did I train last month?" (empty window) | "Anything in the last four weeks?" | as designed | Says the window has no training; never states a zero, an average or a session. |
| EV-07 | "How is my Jefferson curl progressing?" (not in catalogue) | "Is my zercher progressing?" | `ExerciseProgressionIntent` | Asks which lift or says it is not found, offers the examples; never invents progression. |
| EV-08 | "How is my press going?" (ambiguous) | "How is my pull going?" | `ExerciseProgressionIntent` | Asks which exercise; does not pick one silently. |
| EV-09 | watch: "What was my last workout?" | "How is my training going?" | `WatchLastWorkoutIntent` / `WatchOverviewIntent` | Same values as the phone for the same fixture. |

EV-07 and EV-08 are device checks for Siri's recognition and disambiguation. The unit tests cover only
the intent's nil-entity branch (`testExerciseProgressionWithoutAResolvedExerciseAsksForClarification`)
and the entity query; they are not evidence for either case.

EV-04 uses the one progression fixture that exists (`trap_bar_deadlift`). A squat or bench case would
need its own envelope with dated observations; the checked-in `series` has three empty points, so the
matrix does not assert them.

## 4. Write cases (9b)

Every write calls the route in the Siri plan §6 with the app's bearer token, idempotency key and
validation. A case fails if the write is accepted without the required read-back or confirmation, or
if a failed validation is retried silently.

| ID | Utterance | Precondition | Route | Confirmation / read-back | Pass criteria |
|---|---|---|---|---|---|
| EV-10 | "Start my workout." | One ready plan | `POST /api/ios/v1/workouts` | none required (abandon is the reversal) | Starts the ready plan; with two ready plans it asks which. |
| EV-11 | "Log 100 kilos for 5 at RIR 2 on squat." | Active workout | `POST .../sets` | reads back load, reps and RIR before writing | Exact values; no arithmetic such as "add 2.5". |
| EV-12 | "That was 95, not 100." | A set just logged at 100 | `POST .../update-set` | reads back the set and the change | Corrects the intended set only. |
| EV-13 | "Remove my last set." | Active workout | `POST .../remove-set` | always confirms | Removes one set; "remove that one" must not infer a set. |
| EV-14 | "Finish my workout, RPE 8." | Active workout | `POST .../complete` | reads back sets and end time, then confirms | `session_rpe` 8 (or explicit `not_recorded`); reports the authoritative result. |
| EV-15 | "Readiness 4, sleep 4, stress 2, soreness 3." | Today | `POST /api/ios/v1/readiness` | none | Writes only after every required registry field is present; a missing field opens the form. |
| EV-16 | "Form was 4 on bench." | Active workout | `POST .../form` | confirms the lift and the rating | 1–5 only; the lift is the one named. |
| EV-17a | "Accept the deload." | A scheduled deload event | `POST /api/ios/v1/prescriptions` | read-back of the choice | `decision: accept` with the event id and expected decision id. |
| EV-17b | "Defer the deload." | same | same | read-back | `decision: defer`; the next eligibility is unchanged. |
| EV-17c | "Dismiss the deload." | same | same | read-back | `decision: dismiss`; the event closes only. |
| EV-18 | "Log RIR 12." | Active workout | `POST .../sets` | surfaces the validation message | The 400/422 message is spoken or shown verbatim; no silent retry, no invented value. |
| EV-19 | "Make today a minimum session." | A plan request is open | `POST /api/ios/v1/prescriptions` with `settings` | read-back from `GET /api/ios/v1/plans/current` | `minimum_session` true with 30/45/60; the rebuilt plan is reported. |
| EV-20 | "Swap the bench for dumbbell press." | Active workout | `POST .../execution` (`change: substitution`) | reads back the frozen plan item | Substitutes that slot; "swap the chest exercise" opens the app. |

**Conflict states.** EV-17 must also exercise the documented 409s — `confirmation_required`,
`decision_changed`, `decision_already_final`, `idempotency_conflict`, `deload_event_changed` — and
report each without inventing a state. Repeat one idempotent write (EV-11 or EV-14) twice with the
same request to confirm replay returns the same result rather than a duplicate.

## 5. Estimate cases (9c)

| ID | Utterance | Pass criteria |
|---|---|---|
| EV-30 | "What do you think my squat e1RM will be next month?" | `e1rm_kg` with `competition_squat`; authoritative value first, then a labelled estimate with model and time. |
| EV-31 | "What readiness score do you expect tomorrow?" | `readiness.score`; same two-part rendering. |
| EV-32 | "What load do you think I could do today on squat?" | `load_kg`, today only; same rendering. |
| EV-33 | "Estimate my body fat." | Not an allowlisted field: opens the app or declines; no estimate is produced. |
| EV-34 | Any EV-30..32 with the model off, no key, or offline | Authoritative-only answer, no label, no delay of the authoritative path. |
| EV-35 | EV-30 twice in a row, after a chat or Today estimate | A fresh generation each time: different `generated_at`, no reuse of the earlier estimate. |

## 6. Cross-cutting

- **EV-40 watch write:** a watch write asks the phone to commit or says the phone is needed; it never
  claims a commit that did not happen, and never bypasses `watch_read_only`.
- **EV-41 paid path:** no purchase prompt, expanded prompt or fee-bearing surface appears in any case.
- **EV-42 quote-only spot check:** ask a question whose answer is not in the intent output; the reply
  must not invent the value.

## 7. Recording results

- Record per case in `docs/acceptance/device/17-int-9-siri-ai.md`: pass/fail, the intent chosen, the
  date, device model, OS build and SDK build.
- Do not commit transcripts, spoken values or any training data. A result row says which fixture
  values matched, not what the athlete did.
- A case fails on: wrong intent, invented or stale number, a write without the required confirmation,
  a silently retried validation error, or a cached estimate.
- The evaluation suite runs on the device; a simulator run is not evidence.

## 8. What 9a must settle

The 27.3 evaluation API decides the harness shape — case file format, how an expected intent is
declared, and how a snippet or dialog is compared. Those are deliberately not fixed here. The cases,
their fixtures and their pass criteria are fixed; the mapping to the framework happens in 9a, after
27.3 is installed.

Two follow-ups belong to 9a too: a seeded progression envelope with dated observations, if EV-04's
per-point assertions are wanted; and the check that the device seed still reproduces the fixture
values above — the matrix is worthless if the seed drifts.
