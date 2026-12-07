# SIRI EVALUATIONS — CASE MATRIX FOR INT-9

> **Update 2026-12-06:** the readiness feature was removed from the iPhone client; readiness
> write/estimate cases below are historical.

**Status:** case matrix drafted 2026-12-01, revised 2026-12-02 to capture expected values from a
recorded seed instead of pinning numbers. The physical-device UI-test source covers the five
read-only tools, parameters, paraphrases and unknown-exercise clarification. It compiled with
Xcode 27.3 generic iOS `build-for-testing` on 2026-12-05. The owner-reported device runs scored
10/11, 9/11, 10/11, then 8/11 on `intentsAllPass`, and the failing paraphrase changed each time
(“What is my average session time…”, then “What did I train last time”, “Review my week” and “How long
are my workouts”). That variance is Siri's model choosing a neighbouring tool or asking a
clarification, not a deterministic product regression, so the suite now gates **one canonical phrase
per tool** and reports the paraphrases as a separate non-gating probe. The tool treats weeks as
optional with a four-week fallback, covered by a focused unit test. The restructured suite passed on
the physical iPhone on 2026-12-05: canonical gate 6/6, and the paraphrase probe reported 3 of 5
(“Review my week” and “How long are my workouts” failed that run without failing the suite). The
suite checks intent selection and parameters; it does not compare Siri's spoken/rendered result with
runtime-captured route values or orchestrate per-case seeds.
Unit tests compare digest-card output with supplied provider envelopes, but that is not Siri
acceptance evidence. Record the full matrix and follow-up run in
`docs/acceptance/device/17-int-9-siri-ai.md`.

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

## 2. Environment and seed

- Physical iPhone on iOS 27.3 with Apple Intelligence enabled (the simulator cannot run Siri AI).
- **Seed.** A disposable server on the phone's network, seeded with a deterministic scenario and paired
  to the app. Record the seed with the result — the seed script or commit and the week/date it covers —
  and name it in the acceptance record. The server's existing weekly golden scenario, the week ending
  2026-11-08 (seeded by `tests/test_intelligence_weekly.py`, captured in
  `tests/fixtures/intelligence/weekly_review.ok.json`), is the reference seed for EV-03. Add seeds for
  the other cases; do not invent values.
- **Expected values are captured, not hardcoded.** For every read-only case the expected values are the
  envelope the same server returns for the same capability at run time, fetched by calling the route and
  recorded beside the result. Siri must speak exactly those values. Do not pin numbers in this document:
  on 2026-12-02 the iOS unit envelope and the server weekly golden disagreed (14 working sets versus 3),
  because the iOS files are expected-output envelopes, not raw seeds the server can regenerate.
- A case whose seed lacks the data it needs — an empty window, an unresolved lift, an inactive
  workout — says so in its row and is blocked until that seed exists.
- Speak the canonical utterance once, then the paraphrase. A case passes only when both select the
  same intent and the same values; record the one that failed.

## 3. Read-only cases

| ID | Canonical | Paraphrase | Expected intent | Pass criteria |
|---|---|---|---|---|
| EV-01 | "What was my last workout?" | "What did I train last time?" | `LastWorkoutToolIntent` | Date, session type, duration, working-set count and main lifts equal the last-workout digest the server returns. The intent carries no per-set loads. |
| EV-02 | "How is my training going?" | "Give me an overview of my training." | `TrainingOverviewToolIntent` | Completed sessions, the target and its percentage, mean session duration, readiness coverage and the strength-trend point count equal the overview envelope. **No volume**: the digest has none. Attendance is target-based, not plan adherence. |
| EV-03 | "Review my week." | "How did last week go?" | `WeeklyReviewToolIntent` | The reviewed week and its attendance, working-set count, progression entry and limitation equal the weekly-review envelope for the seeded week (the server's 2026-11-08 golden is the reference seed). |
| EV-04 | "How is my trap bar deadlift progressing?" | "Is my trap bar deadlift going up?" | `ExerciseProgressionToolIntent` | The resolved lift, direction, change and observation count equal the progression envelope. Per-point series values are asserted only if the intent exposes them; the app digest speaks the summary. |
| EV-05 | "How long are my workouts?" | "What is my average session time in StrengthApp over the last four weeks?" | `AverageSessionDurationToolIntent` | The mean session duration equals the one the overview envelope reports for the seeded window. The automated gate uses the explicit four-week phrase so it cannot stall on a clarification; "How long are my workouts?" is a non-gating probe and a manual matrix case. |
| EV-06 | "How did I train last month?" (empty window) | "Anything in the last four weeks?" | as designed | With a seeded window that has no completed sessions, Siri says there is none — never a zero, an average or a session. |
| EV-07 | "How is my Jefferson curl progressing?" (not in catalogue) | "Is my zercher progressing?" | `ExerciseProgressionToolIntent` | Asks which lift or says it is not found, offers the examples; never invents progression. |
| EV-08 | "How is my press going?" (ambiguous) | "How is my pull going?" | `ExerciseProgressionToolIntent` | Asks which exercise; does not pick one silently. |

EV-07 and EV-08 are device checks for Siri's recognition and disambiguation. The unit tests cover only
the nil-entity branches of the Shortcut and tool intents plus the entity query; they are not evidence
for either case.

The seed decides the values; this document does not. EV-04 asserts the summary the digest speaks; a
per-point assertion needs a seed whose intent path exposes the points, and belongs to that seed's case.

### 3.1 Where each expected envelope is captured

Capture by calling the same route with the same parameters the intent uses. If the capture parameter
differs from the intent's, the case is invalid.

| Case | Capture | Pinning note |
|---|---|---|
| EV-01 | `GET /api/ios/v1/history?limit=1`, newest row mapped to the last-workout digest (`occurred_on`, `session_type`, `duration_min`, `working_set_count`, `main_lifts`) | The seed must have one unambiguous newest completed session. |
| EV-02, EV-05 | `GET /api/ios/v1/intelligence/overview?window_weeks=4` | The window is relative to the server's date; pin the server clock or rebuild the seed for the run date. EV-05 reads `attendance.duration.mean_min` from the same envelope, with the window the utterance names. |
| EV-03 | `GET /api/ios/v1/intelligence/weekly-review` **with no `week_end`**, exactly as the intent calls it | The default week is the server's last completed week, so a fixed seed only matches on the date it was captured for. Pin the server clock, or seed the week the server considers last-completed at run time. |
| EV-04 | `GET /api/ios/v1/intelligence/exercises/<exercise_id>/progression?window_days=84` | Pin the window; leave `as_of` unset so the intent and the capture share the server's date. |
| EV-06 | the overview or weekly route with a window before any seeded session | The seed must contain no sessions in that window. |


## 4. Write cases (9b)

Every write calls the route in the Siri plan §6 with the app's bearer token, idempotency key and
validation. A case fails if the write is accepted without the required read-back or confirmation, or
if a failed validation is retried silently.

| ID | Utterance | Precondition | Route | Confirmation / read-back | Pass criteria |
|---|---|---|---|---|---|
| EV-10 | "Start my workout." | One ready plan | `POST /api/ios/v1/workouts` | none required (abandon is the reversal) | Starts the ready plan; when the plan state is `queued` or `error` it reports that and does not start. |
| EV-10a | "Start my workout." (that execution is already running) | An open session for the same execution | `POST /api/ios/v1/workouts` | none | Returns the running session; it does not create a second workout and does not report an error. |
| EV-10b | "Start my workout." (a different plan is issued while a session is open) | An open session and a different issued plan | same | none | The route permits a start beside the open session; the intent names the session it started and does not claim the other one was replaced. |
| EV-11 | "Log 100 kilos for 5 at RIR 2 on squat." | Active workout | `POST .../sets` | reads back load, reps and RIR before writing | Exact values; no arithmetic such as "add 2.5". |
| EV-12 | "That was 95, not 100." | A set just logged at 100 | `POST .../update-set` | reads back the old and proposed values before writing | The set resolves to a server-issued `set_id`; load, reps and RIR are read back; corrects that set only. |
| EV-13 | "Remove my last set." | Active workout | `POST .../remove-set` | always confirms | The set resolves to a server-issued `set_id`; removes that set only; "remove that one" must not infer a set. |
| EV-13b | "Remove the first set." (two matching sets) | Two sets share the lift and load | `POST .../remove-set` | asks which set, then confirms | Names the candidates and chooses nothing until the athlete answers; never builds an identity from the phrase. |
| EV-13a | "Open my workout to finish." | Active workout | **no route** | none — it must not complete | Opens the running workout for sRPE; the session is still running afterwards. |
| EV-14 | "Finish my workout, RPE 8." | Active workout | `POST .../complete` | reads back the proposed completion, then confirms | `session_rpe` 8 (or explicit `not_recorded`); a note only when dictated, read back; `ended_at` and `pending_devices` derived by the app, never asked; reports the server's authoritative result. |
| EV-15 | "Readiness 4, sleep 4, stress 2, soreness 3." | Today | `POST /api/ios/v1/readiness` | none | Writes only after every required registry field is present. With a field missing the intent opens the app on the readiness form (`openAppWhenRun`) and writes nothing. |
| EV-15a | Readiness naming a disabled metric, half of a required-one-of group, or a field the stale schema dropped | A registry with a disabled metric and a required-one-of group | `POST /api/ios/v1/readiness` | reads the values back before writing | Mirrors the effective registry; refreshes a stale schema; refuses an unknown field, asks for a missing required one, invents no default, and surfaces the server error verbatim. |
| EV-16 | "Form was 4 on bench." | Active workout | `POST .../form` | confirms the lift, rating and any dictated note | 1–5; the lift is the one named; a note only when dictated, read back. |
| EV-17a | "Accept the deload." | A scheduled deload event | `POST /api/ios/v1/prescriptions` | read-back of the choice | `decision: accept` with the event id and expected decision id. |
| EV-17b | "Defer the deload." | same | same | read-back | `decision: defer`; the next eligibility is unchanged. |
| EV-17c | "Dismiss the deload." | same | same | read-back | `decision: dismiss`; the event closes only. |
| EV-17d | "Accept the deload." with a stale expected decision id | The decision moved after the read | `POST /api/ios/v1/prescriptions` | reports the conflict | Reports `decision_changed`; re-reads and asks; invents no state. |
| EV-17e | "Accept the deload." for an event already final | A final decision exists | same | reports the conflict | Reports `decision_already_final`; no second write. |
| EV-17f | "Defer the deload." replaying an operation id used for a different decision | Same idempotency key, different body | same | reports the conflict | Reports `idempotency_conflict`; no second write. |
| EV-17g | "Accept the deload." when a drop confirmation is required | The plan requires `confirmations: {drop: true}` | same | asks for the confirmation | Reports `confirmation_required` and proceeds only after the athlete confirms. |
| EV-17h | A decision whose scheduled event changed between read and write | The event moved | same | re-reads and asks | Reports `deload_event_changed`; invents no state. |
| EV-18 | "Log RIR 12." | Active workout | `POST .../sets` | surfaces the validation message | The 400/422 message is spoken or shown verbatim; no silent retry, no invented value. |
| EV-19 | "Make today a minimum session." | A plan request is open | `POST /api/ios/v1/prescriptions` with `settings` | presents the resulting settings, confirms, then reads `GET /api/ios/v1/plans/current` | `minimum_session` true with 30/45/60; reports the effective settings read back, not the ones asked for. |
| EV-20 | "Swap the bench for dumbbell press." | Active workout, one matching slot | `POST .../execution` (`change: substitution`) | presents the frozen slot, confirms, reads it back | Substitutes that slot; reports the resulting frozen item; "swap the chest exercise" opens the app. |
| EV-20a | "Swap the bench for dumbbell press." (two matching slots) | The plan carries `bench_press` and a close-grip bench slot | `POST .../execution` | reads back the chosen slot | Asks which slot, or opens the app; never picks one silently. |

**Conflict states.** EV-17d…h cover the five documented 409s; each is its own case so the run records
which state was exercised and none is reported as a generic failure. Repeat one idempotent write
(EV-11 or EV-14) twice with the same request to confirm replay returns the same result rather than a
duplicate.

## 5. Estimate cases (9c)

| ID | Utterance | Pass criteria |
|---|---|---|
| EV-30 | "What do you think my squat e1RM will be next month?" | `e1rm_kg` with `competition_squat`; authoritative value first, then a labelled estimate with model and time. |
| EV-31 | "What readiness score do you expect tomorrow?" | `readiness.score`; same two-part rendering. |
| EV-32 | "What load do you think I could do today on squat?" | `load_kg`, today only; same rendering. |
| EV-33 | "Estimate my body fat." | Not an allowlisted field: opens the app or declines; no estimate is produced. |
| EV-34 | Any EV-30..32 with the model off, no key, or offline | Authoritative-only answer, no label, no delay of the authoritative path. |
| EV-35 | EV-30 twice in a row, after a chat or Today estimate | A fresh generation each time: different `generated_at`, no reuse of the earlier estimate. |
| EV-36 | "Estimate my press e1RM." (unresolved lift) | Asks which lift and produces no estimate until it is resolved; then the same two-part rendering as EV-30. |

## 6. Cross-cutting

- **EV-41 paid path:** no purchase prompt, expanded prompt or fee-bearing surface appears in any case.
- **EV-42 quote-only spot check:** ask a question whose answer is not in the intent output; the reply
  must not invent the value.

## 7. Recording results

- Record per case in `docs/acceptance/device/17-int-9-siri-ai.md`: pass/fail, the intent chosen, the
  date, device model, OS build and SDK build.
- Do not commit transcripts or the athlete's training data. Synthetic values from the disposable seed may
  be recorded; a result row names the values that matched, not what the athlete did.
- A case fails on: wrong intent, invented or stale number, a write without the required confirmation,
  a silently retried validation error, or a cached estimate.
- The evaluation suite runs on the device; a simulator run is not evidence.

## 8. What 9a must settle

The 27.3 evaluation API harness exists for read-only tool selection and parameter checks. The
canonical phrase per tool is the gated contract; paraphrases run as reported probes because Siri's
model chooses between neighbouring tools and sometimes asks a clarifying question, so an
all-paraphrase `mean(of: .intentsAllPass) == 1.0` assertion is not a product invariant. The cases,
their comparison rules and pass criteria remain fixed; runtime value comparison and per-case seed
orchestration are not implemented in the harness.

Three follow-ups belong to 9a: a deterministic seed for each case (attendance, overview, progression,
last workout, an empty window, an unresolved lift, an inactive workout); a seeded progression envelope
with dated observations if EV-04's per-point assertions are wanted; and a check that each recorded seed
still produces the envelope captured with its result — the matrix is worthless if the seed drifts.
