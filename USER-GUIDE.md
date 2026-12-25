# StrengthApp — iPhone user guide

This is the owner-facing guide for the native iPhone client. The server, web UI and training
engine are documented separately in the
[strength-training-app docs](https://github.com/georgesdib/strength-training-app/blob/development/docs/README.md).

## 1. What the app does

StrengthApp is a companion for one local strength-coach server. Python remains the authority for
prescriptions, loads, sets, e1RM, volume and training decisions. The phone displays those results
and records what actually happened during a workout.

The core loop is:

1. Review today's prescription.
2. Start the workout on the phone.
3. Record each set and the rest between working sets.
4. Finish the workout with session RPE and optional notes.
5. Review the completed session and progress.

The app is not a cloud service and does not replace the server's training rules.

## 2. Before pairing

You need:

- the server running strength-coach web and reachable from the phone;
- an iOS 27.3 or newer iPhone;
- a build signed for your phone (the personal-team build expires after seven days);
- a one-use pairing code from the server.

The server may be reached over the trusted home LAN, or through a private HTTPS address such as
Tailscale Serve. Do not expose the unauthenticated web server to the public Internet.

### Pairing

On the server, run from the server checkout (the default database is `data/coach.db`):

    strength-coach ios pair --label "iPhone"

Use `--db` for another database, e.g. `strength-coach --db /path/to/coach.db ios pair`; if the
tool is not on `PATH`, call it as `.venv/bin/strength-coach`. It prints the code once, grouped
as 4+4 digits, with its expiry:

    pairing code: 1234 5678
    expires at:   2026-11-11T23:15:00+00:00 (300s)
    device label: iPhone (enter it in the app if it differs)

Enter the code in the app's pairing screen, choose a label and pair. The token is stored in the
iPhone Keychain and the server keeps only its SHA-256 digest. The code is single-use and expires
after five minutes; `--ttl 60-3600` changes the lifetime.

Manage credentials with `strength-coach ios devices` (device ids, last-seen times) and
`strength-coach ios revoke <device-id>`. Revoking a device also revokes the watches that paired
through it.

If pairing fails:

- check the code was copied exactly and has not expired;
- check the address from the phone, not only from the computer;
- use HTTPS for a Tailscale/MagicDNS address; plain HTTP is for the trusted LAN only.

## 3. Home and Away servers

Settings has:

- **Home Server** — usually the LAN address;
- **Away Server** — usually a private Tailscale/HTTPS address;
- **Prefer Home Server** — the manual preference.

With Prefer Home Server on, the app makes a short reachability check against Home and uses Away
when Home does not answer. Turn it off to force Away when configured. The choice is saved when
you tap **Save server settings**.

Both addresses should normally point at the same paired server/database. Changing to a different
server may require pairing again. A Tailscale HTTPS URL should use the MagicDNS hostname, not a
raw 100.x address.

The **Web** tab opens that active server's web UI in the tab. It is unauthenticated and does not
receive the app's Keychain credential. The bottom tab bar is hidden while viewing Web, and the web
page fills the available space. Keep the server on a trusted network; do not expose its web UI to
the public Internet.

## 4. Daily workout flow

1. Open **Today** and review the prescription. A **Review** card may show one
   coaching nudge at a time (for example a scheduled deload or an active competition window);
   **Snooze 14 days** or **Dismiss** changes notification visibility only, not the underlying
   training decision. The card returns when its nudge rule allows it. The read-only **Programme** card
   shows the trained week, the DUP cycle, the deload status with its calendar week, and the
   competition date/countdown. Trained week and deload week are different definitions: trained
   weeks count only weeks with a session, while the deload calendar counts every week since the
   block anchor.
2. When requesting a new workout, the plan belongs to the iPhone/watch pairing. It appears on
   both devices and either device can start it.
   The main-lift structure offers **Server default**, **Prefer top set + back-off**,
   **Require top set + back-off** or **Straight sets**. Preferred accepts a straight-set fallback
   with a recorded reason; required marks an unexpected fallback as unsatisfied, but the plan stays
   startable. **Technique throttle (main work)** asks the server to lighten main-work loads for
   this session only; the issued plan marks the affected exercises and explains why. The server
   owns eligibility and every load. If the server asks about a scheduled deload, choose **Accept**,
   **Defer one prescription**, **Dismiss for this block**, or **Postpone to this date**. Acceptance
   takes the deload from this plan for the rest of that deload week. Deferral skips the current
   plan and asks again at the next eligible prescription; dismissal closes only that scheduled
   block. Postponement moves the deload week to the date you pick and re-anchors the cycle to it,
   so it is the choice that neither takes the deload nor spends a prescription. Reactive deloads
   remain automatic and take precedence.
3. When the plan is ready, open **Review workout** to see every exercise, target set, rep range,
   load, RIR, any velocity target, rest and any warnings. Plans with multiple target groups show
   each group separately and in order. **Start workout** is on that screen, so the plan is always
   visible before it is consumed. The server issues the plan; the phone never invents plan content.
   Starting on the phone also opens the same session on the Apple Watch: the watch adopts the
   running workout instead of offering a second start. This uses the local phone-watch link, so it
   also works when the home server is unreachable; finishing on the phone stops the watch too. A
   set saved on either device is sent to the other: the phone pushes its recorded sets to the watch
   on every save, and the watch relays its own sets to the phone. The wrist can take a moment to
   show a phone set, and a set logged on the wrist reaches the phone as soon as the iPhone app can
   answer the relay (the phone app must be reachable, not necessarily open on screen). An exercise
   is recorded once per visit: the first start and the first end win, so ending it on both devices
   does not double the exercise in the report — the second tap only closes its own screen. Going
   back to an exercise after ending it is recorded as a new visit.
4. Open an exercise and tap **Start set** before the set. The first set starts the exercise;
   the exercise stays open until you end it, and starting a set in another exercise leaves the
   first one open, which is how a superset is recorded. The exercise screen shows this exercise's
   recent completed sets, so the next load and reps can be judged against real history. It also
   shows the exercise's **Setup note** when one is saved. Use **Add setup note** / **Edit setup
   note** to record persistent practical settings such as a rack pin or seat height; the same
   note is available in the web exercise editor. A note saved while offline stays on the phone
   and syncs when the server is reachable.
5. Enter load, reps and RIR. Values the server would reject are refused on the phone before
   the set is queued: reps and load cannot be negative, RIR must be 0–6 when recorded, and an
   unrecorded RIR is left empty. An unsubmitted entry is kept on the phone and restored if the app
   is closed and reopened. When the plan gives the lift a velocity target, it is shown beside
   RIR on the phone and the watch; optional mean and per-rep velocity are offered, and bodyweight
   work is not asked for them. The rest
   is anchored at your **first edit** of the sheet, so the time you spend entering numbers is rest,
   not part of the set; the set keeps the time you started it.
6. Each main lift lists its warm-up ramp, starting with the empty bar (the first rung is capped
   at 20 kg, or the first warm-up when that is lighter). Warm-up rows are optional: skipping them
   and logging the working sets is valid. To record one, tap **Start set** on its warm-up row: it
   fills that row's load and reps, and RIR 6 is what records the set as a warm-up.
   Every logged set, warm-ups included, starts the rest timer automatically.
7. A saved set has **Edit**: saving appends one correction and keeps the set's server identity.
   **Remove set** is a separate action; it never resurrects or re-adds a set.
8. Repeat for the remaining sets and exercises. If the server becomes unreachable after a
   plan has been downloaded, **Start workout** still starts it: the plan's execution id and your
   start time are kept locally and bound on the next sync. When an exercise is done, tap **End exercise**:
   it closes any running rest, records the exercise's completion and offers the optional 1–5 form
   rating. A form rating is recorded once per exercise: if the other device already rated it, this
   one shows the value instead of asking again, and only the device that rated it can revise it. Leaving the screen does not end the exercise.
9. Tap **Finish workout**: a **Finish session** sheet asks session RPE (default 7, or **Not
   recorded**), productivity (**Not recorded** by default), optional duration and notes, and confirms
   before anything is sent. The session report opens after the sheet closes.
10. Review the **Session report** that opens after completion: prescription adherence, velocity,
   session feedback, quality flags and evidence. It is read-only. If the Apple Watch still owes
   sets, the report says **Apple Watch data pending** and refreshes until the server settles the
   window; do not treat those totals as final until then. **Done** returns to Today.
11. The same report is available later from the session's **History** detail. An imported session
    with no workout record explains that no report exists.

### Illness

Today's **Illness** section carries the server's illness state. **I'm ill** starts an episode, after
a confirmation so a stray tap cannot do it, and **I'm better** ends it; the state survives days
and does not expire at midnight. It drives
the Today coaching cue, and while an episode is active **Request workout** asks for a choice: a
recovery session (the reduced-volume minimum session, no top set, cited as MOD-ILL-001) or
training normally. The app never hides a rest day; the choice is explicit and recorded with the
plan.

### Substituting and adding work

A plan item with more than one target group (for example a top set and a back-off) lists each
group as its own target line, in order, on the phone and on the watch. The logging sheet
prefills the next group by the number of working sets already recorded, and the last group holds
beyond the plan.

The plan is frozen when the workout starts. The **⋯** menu on a plan row offers the two
mid-session changes:

- **Substitute exercise…** replaces that plan slot for this session. It is available only
  before any set is recorded for the slot; after that the menu is disabled, because the
  replacement never takes over a partly completed slot. The performed sets stay attributed to
  the slot, the phone and watch show the substitute, and the watch labels it **Changed on
  phone**.
- **Add extra work after…** adds work after that slot. It appears under **Extra work**, is
  selectable on the phone and watch, and its sets are recorded as extra work without a plan
  slot.

The phone applies the server-built catalogue's prefill, including the live erector dose and set
cap, and shows it on both devices. The phone never invents a load: a catalogue miss stays blank
and is never replaced by the original exercise's load. The change is applied locally before the
server answers; if the phone is offline it stays **Saved on this iPhone** and syncs later. If the
server rejects it, the row stays visible as **Unresolved** rather than silently reverting.

In the substitute sheet, the **Describe the replacement** field asks the model selected in the
Chat model picker (on-device or DeepSeek) to choose one exercise for you — for example “a cable
based alternative” or “something that targets the lower back”. The model picks only from the
same library the sheet offers, using its own knowledge of each exercise's equipment and muscles;
the exercise being replaced is passed with the request. You see the suggested exercise and confirm
it with **Use** before it replaces the slot. The suggestion needs no server connection: the
library is cached and the on-device model runs on the phone. DeepSeek needs a network and a saved
key, and the request and exercise list are sent to it. Only exercises the plan's load catalogue
can price are offered when that catalogue is present.

![Frozen plan with per-exercise options](docs/images/workout-plan.png)

![Extra work after the plan](docs/images/extra-work.png)

### Modifying the plan with AI

Before a workout starts, **Review workout** offers **Modify with AI…**. Ask the server's configured
model for a change in words, for example “swap the main lift” or “fewer accessory sets”. The
server sends the current plan, applicable constraints and suitability to that model only after you
tick the consent switch; the request and its reply stay in the sheet, and follow-up messages carry
the conversation. The model proposes changes to exercises, sets, reps and RIR, never loads. The
sheet shows the proposed changes and a preview of the plan; nothing changes until you tap
**Accept**. Accept issues a replacement plan, and the next refresh shows it on the phone;
**Discard** leaves the plan as it was. The feature needs the server, so it is unavailable offline.
A plan that has already started cannot be changed. Loads, sets and constraint checks remain the
server's.

### Set controls

- **Start set** records when you began the set.
- Saving records the completion time and actual set duration.
- The performed set remains the canonical load/reps/RIR/velocity record.
- Removing a set records the correction; it does not rewrite history.
- Unplanned exercises and repeated occurrences of the same exercise are supported.

### Pause and resume

**Pause workout** is on the active workout screen (and in the watch session sheet). Both
devices can pause and resume while they are connected: the device that started the workout
owns the authoritative pause state and records the events, and the other device sends the
request and mirrors the state. If the connection is lost, the non-owning device cannot pause
or resume until it reconnects.

While paused:

- the elapsed clock and any running rest timer freeze, the rest-end notification is cancelled
  and the Lock Screen card shows **Paused** with the frozen rest remaining instead of counting
  down; **Resume workout** continues the rest with exactly the time it had left and reschedules
  the notification;
- set logging, set corrections and **Finish** are disabled, with copy saying to resume first.
  Abandoning/discarding the workout stays available;
- paused time does not count as training time, in the app or on the server.

While paused, the Home Screen Today widget and the watch Today complication show **Paused**.

Pausing works fully offline and survives quitting and relaunching either app: a workout paused
before a relaunch is still paused after it, with the same frozen rest. The pause and resume are
recorded as events and sync with the rest of the workout when a connection returns, including
pauses captured offline or on the watch and replayed later.

### Rest timer

The timer uses the prescription's rest seconds when available.

- It displays prescribed rest and counts down above the tab bar, on Today and every other tab,
  so leaving the workout does not hide it.
- For every set, including a warm-up, the countdown starts at your **first edit** of the sheet,
  so the time you spend entering the numbers is rest rather than part of the set. Saving without
  an edit falls back to when the sheet opened; cancelling the sheet ends a rest it started.
- **Skip** ends the rest early.
- **+15 s** extends the timer.
- Starting the next set also ends the current rest.
- When rest finishes, the timer dismisses itself, plays an audible chime and the app records the
  actual interval. If rest-end notifications are allowed, the **Rest complete** notification stays
  in Notification Center with a **Done** action; tapping it later opens the app and clears it, and
  starting the next rest replaces it. The notification's own sound is left to the in-app chime
  while the app is in front, and plays when it is not.
- The interval survives a relaunch: a rest that ended while the app was closed is recorded at the
  time it actually ended, not when the app next opened.
- Pausing the workout freezes the countdown (see **Pause and resume**); the rest's actual
  duration excludes the paused time.

### Lock Screen and Control Center

The phone shows one Live Activity card for the whole workout on the Lock Screen and in the Dynamic
Island. During a rest it shows the countdown; between rests it shows the active state, **Next set
on iPhone** or **Next set on Apple Watch**. The countdown is drawn by the system from the rest's end
time, so it stays correct with the app closed. **+15 s** and **Skip** are buttons on a phone-owned
rest; a rest owned by the Apple Watch shows **Rest on Apple Watch** instead, because the wrist owns
the interval and ends it. The compact Island shows the timer only.

iOS only lets a Live Activity *start* while the app is in the foreground, so a workout running on
the Apple Watch uses one extra step for the first rest:

- if the phone app is not open, the phone posts a **Rest on Apple Watch** notification instead of
  starting the card, and the notification is replaced at each rest until a card exists;
- tap the notification (or its **Show countdown** action) to open the app and start the workout
  card, anchored to the rest's original end time so the countdown is correct even if the tap was
  late; if the **Workout card** control is in Control Center or on the Action button, it starts the
  same countdown without opening the app;
- after that the card stays for the workout and later rests, extensions and skips update it in the
  background with no further taps or notifications;
- if the app is already open when the watch reports a rest, the card starts directly;
- the card ends when the workout finishes or is abandoned, and a phone-owned rest takes precedence
  over a watch rest.

While the workout is paused the card shows **Paused** and holds the frozen rest remaining as
still text, with no **+15 s**/**Skip** controls; resuming restores the countdown. The card is
not a substitute for the watch: the wrist still shows and ends its own rest. If
notifications are denied, the phone has no way to prompt you, but the watch notification and the
watch screen still work.

When the card cannot start, the workout screen says why in a **Workout card** section, with
**Check again** to retry after a fix. The common cause is a system setting: **Settings → Apps →
Strength → Live Activities** must be on. The Control Center control cannot show an error, so it
records the reason there instead of doing nothing silently.

Settings → Control Center (or the Action button) can host the **Strength** control. It opens the
running workout; it does not record a set or change a rest on its own. There is also a **Workout
card** control: it starts the workout card without opening the app, but only when the phone already
knows about an active workout (it does nothing on a blank Today screen). If a card still exists but
has gone stale, that control brings it back rather than ignoring the tap. Starting the card this way
means later watch rests update it in the background with no notification tap.

The timer is descriptive. It does not change the next prescription or declare the session
compliant.

### Home Screen widget

The **Today** widget (small or medium) shows the last Today state the app saw: no session yet,
the issued session with its exercise count, a workout in progress with its start time (or paused), trained
today, or unavailable before the first refresh. The medium size adds the coaching cue. The
**Updated** line at the bottom is when the app last published that state, so an old snapshot —
after a day offline, say — reads as old rather than live; if it belongs to an earlier day it
says which date it is for. The widget never talks to the server itself: opening the app,
requesting a session, or starting, finishing or abandoning a workout is what updates it.
Tapping the widget opens Today. It holds no illness, injury or health detail.

### Watch complication

The **Today** complication (circular, rectangular or inline) shows the last status the watch
app saw: not paired, no plan, the issued session with its exercise count, a workout in
progress (including paused), trained today, or offline — with the saved plan's name when there is one. The
rectangular size shows when it was last updated, and a plan or trained session from an
earlier day reads as **Open Strength** rather than as today's. The complication never talks
to the server itself: opening the watch app, or starting, finishing or abandoning a workout,
is what updates it. Tapping it opens the watch app. It holds no heart-rate, health or
credential detail.

### Rest alerts

The first rest timer asks for notification permission. If allowed, the app schedules a local
notification for the rest end. The same permission lets a watch rest alert the phone when it
cannot start the workout card:

- the notification is time-sensitive, plays the system sound and follows the phone's
  vibration/silent settings, so a Focus mode does not silently delay it;
- it carries a **Done** action, which records the rest as done without taking you anywhere;
  tapping the notification itself clears the alert and opens the active workout, where the rest
  timer also lives. A watch-rest notification does the same. If the workout has already finished,
  the tap lands on Today instead;
- extension reschedules the notification;
- skip/finish cancels it;
- pausing the workout cancels it, and resuming reschedules it for the remaining rest.

While the app is active, completion also uses an in-app haptic and a two-note chime. The chime
plays through the media volume even when the Ring/Silent switch is silent, so it is audible in a
gym; it does not override a phone whose media volume is at zero. If notifications are denied, the
in-app timer and chime still work. If the app is force-quit, the timer state is lost and no
rest-completion event is fabricated.

## 5. Offline use

The app keeps the active workout and pending operations on the phone before acknowledging them.

- Sets, form ratings, finish operations and execution events can be queued, including
  pause/resume: pausing offline freezes the clocks on the device and the event replays later
  with its original time.
- Exercise setup-note edits are journaled separately from the workout: they stay visible
  offline, survive finishing or discarding the workout, and replay when the server is reachable.
- Recorded-activity HealthKit uploads retry from their saved cursor rather than filling the
  bounded pending-mutation journal; a pending entry from an older build is cleared on sync.
- The exercise catalogue is cached on the phone: the library and exercise pickers remain usable
  offline. Substitutions and additions are applied locally and queued; other plan edits still
  require the server.
- Queued work survives app termination and reloads on the next launch.
- Replay preserves the original occurrence time.
- The app shows pending, offline and conflict states rather than claiming server acceptance.
- A workout with pending work cannot silently switch to another server address.
- Finish flushes pending execution events first.
- Unresolved work remains visible; it is not silently discarded or attached to another workout.
- If a workout was recorded offline but its plan can no longer be started on the server
  (for example it expired, or a newer plan replaced it), Today shows **Save this
  workout?** with a summary of the recorded work. **Save as manual workout** saves it as
  a manual workout; nothing is sent until you tap it. **Discard workout** removes only
  that workout's captured work. Until you choose, the workout's queued operations stay
  on the phone and are not sent.
- If the local recovery file cannot be read, Today shows **Offline recovery** with a retry action.
  Offline writes are paused and the file is preserved until you retry or explicitly discard it.
- If recovered work belongs to a different active workout, **Offline recovery conflict** asks you
  to keep the current workout and discard the recovered work, or use the recovered workout.
- A failed local capture write is shown as **Offline capture write failed**; it is not reported as
  a network error.
- If execution timing could not be recorded while recovery was unavailable, Today and the workout
  screen show **Execution timing** rather than silently dropping it.

Fresh prescription generation and server authority are not available offline. Offline records
are performed-work capture, not a new prescription.

## 6. History and execution timing

Completed sessions in **History** show:

- the session facts, sets and duration;
- a recorded execution section when execution events exist;
- active lifting, recorded rest, transition and total elapsed time;
- missing-timestamp indicators.

Older or imported sessions without execution events show that execution timing is unavailable.
The app does not invent starts, ends or rest periods. These are observations, not fatigue or
compliance scores.

Per-set durations, the prescribed-versus-actual rest comparison and the event-by-event timeline
are not shown in the iPhone app; the server's web UI **History → Details** remains the place to
inspect them.

**Critique Workout** sits in the same **Coaching report** section of a session. It writes a short
critique in three parts — how it went, what to adjust, and one priority for the next session —
from the server's facts for that workout. The words come from the model configured for Chat
(Settings → Chat): the on-device model sends nothing off the iPhone, while DeepSeek receives the
workout facts. The sheet names the model it used. The critique is guidance to read, not a training
decision: it never changes a load, set or plan, and it is not stored as a report.

When the on-device model writes the critique it also reads the session's own review facts: the
athlete's session and workout notes, post-lift form ratings (1 to 5) and any symptoms logged that
day, from the server's read-only session-review-facts route. Those health facts stay on the
iPhone. They are not fetched, and never sent, when DeepSeek is selected — the existing health
toggle covers cardio and VO₂max data and is not consent for notes or symptoms.

Below the critique, a chat box answers follow-up questions about that session. It uses the same
model and the same facts, and the answers are guidance to read, never applied. The conversation
is session-only: closing the sheet, or asking for a new critique, discards it.

Sessions can also be opened by link, which is how a widget, a watch complication or a future
report notification reaches the right screen: `strengthapp://today` opens Today,
`strengthapp://workout` opens the active workout (or Today when none is running),
`strengthapp://history/<sessionId>` opens that session, and adding `/report` opens it with the
coaching report showing. A link to a session the server no longer has lands on the History list,
and a malformed link is ignored.

## 7. Progress and Exercise Library

- **Progress** shows the server's descriptive dashboard: sRPE coverage, performance points,
  weekly volume, attendance and the current symptom reading for every region that has one —
  newest first, with a severity label. This is a current picture, not a history: a region drops
  out of the list once its latest reading is "None", and the section says "None logged." when no
  region is active.
- **Progress → Weekly review** shows the server's deterministic Monday–Sunday package: activity,
  adherence, sessions, main-lift progression, volume, programme state and up to two gated
  observations, with coverage and limitations. It is read-only and has no model; an empty
  week says so instead of showing zeros. The status line and the volume badge explain their own
  labels in place; attendance is target-based, with no planned-session calendar.
- **Settings → Exercises** provides a searchable catalogue, exercise configuration, server e1RM
  and paginated working-set history.
- Catalogue/configuration is cached for the app session; entering an exercise fetches e1RM and
  history, and explicit refresh controls are available.

Exercise configuration is read-only from Settings; setup notes are edited from the workout
screen and the web exercise editor. The training rules and prescription engine are unchanged.

### Siri and Shortcuts

Siri answers the app's read-only training questions — training overview, last workout, average
workout duration, weekly review and one exercise's progression — without opening the app. On the
phone, the same actions appear in the Shortcuts app, and each one returns the sentence it speaks
as its output, so a shortcut can pass the answer to a later action, display it, or branch on it.

Siri can also **write** the same server-backed record the app writes: accept/defer/dismiss a
scheduled deload, set plan preferences (session type, minimum session, top-set structure,
technique throttle), substitute or add an exercise during a workout,
log/correct/remove a set, rate form, and finish a workout. These requests open the app, where the
values are read back and confirmed before anything is sent; the server validates them exactly as
it validates the app's own writes, and a queued offline write is reported as queued rather than
confirmed. **Start Workout** starts a plan the phone has already requested, and **Finish Workout**
opens the running workout for sRPE and the finish action.

If a request is ambiguous or the phone is not paired, Siri says so or opens the relevant app form
instead of guessing. A model estimate is never turned into a load, set or plan decision (see
below).

## 8. HealthKit

HealthKit sync is one opt-in switch in Settings, off by default. Turning it on asks HealthKit for
bodyweight, the recorded-activity types and permission to save one workout; the sync then runs
automatically at most once per day when you open the app, and **Sync now** in Settings (or on the
Cardio screen) forces another run. There is no import button on Today. The full Health access
request is made only by the switch and **Sync now**; the automatic daily sync never prompts. The
finish path asks only for the workout write when HealthKit has no decision yet, so a session can
be saved even if the sync switch was never turned on. If the save is refused or fails, the session
report and **Settings → HealthKit** say why instead of failing silently.

The bodyweight half sends the newest eligible bodyweight sample, at most 30 days old, to the
server's existing bodyweight endpoint. The recorded-activity half sends the workouts, workout heart
rate, active energy, VO₂max estimates, steps per day and sitting time the app reads from Health.
It does not read or upload HRV or resting heart rate, and it does not import sleep. The same sample
is not re-posted once the server has it, and nothing is backfilled.

Steps and sitting travel as
**one value per completed calendar week (Monday to Sunday)**: the phone averages those seven days
and sends the mean, because both are periodic assessments rather than daily state. Sitting is derived as 24 hours
minus Apple Watch stand time, so it only exists for days a watch was worn — an iPhone-only athlete
records no sitting value at all, which is missing rather than zero. Neither value changes a load
or a prescription.

**Workout heart rate is read only on Apple Watch**, for the live session display. The watch also
reads your workouts, only to check whether this session's Health record already exists before
saving a second one. The device that actually recorded the session owns the HealthKit workout:
the watch saves its own record with the heart rate and active energy, including when you finish on
the phone, and the phone then does not write a second, sample-less one. The phone writes only when
the watch was not recording, or when it cannot hand the save to the watch. If the watch cannot
finish its save, it tells the phone, which writes a minimal record so the session is not missing
from Health. The watch briefly holds **Try again** while the phone's save is acknowledged, then
says **Saved on iPhone without heart rate** rather than **Saved to Health**. If both devices finish
independently before either knows, two records are possible; the app never deletes or merges them,
and training data still comes from the server's recorded sets.

Paused time is excluded from the saved Health workout on both paths: a watch-started session
pauses its HealthKit workout session with the workout, and a phone-saved workout carries the
pause/resume segments (including pauses captured offline or on the watch and replayed, when the
intervals reach the phone before the save), so its duration reflects active time like the
server's. Apple Health/Fitness may still display the session's start-to-end span in some views;
the workout's duration itself is the active time.

## 9. Settings and maintenance

- **Home/Away server** — addresses and preference.
- **Exercise Library** — catalogue and history.
- **Apple Watch** — pair, replace or revoke the watch credential; shows installed, reachable,
  the watch's reported build and whether the plan reached the watch, with a fix when the link
  needs attention.
- **HealthKit** — one opt-in sync for bodyweight and recorded activity, with Sync now.
- **Workout automation** — start and end Shortcuts and Home scenes, with an option to confirm a
  scene before it runs.
- **Daily reminder** — one nudge a day at a time you choose.
- **Today summary** — the two-part prose block at the top of Today.
- **Live Activities** — whether the Lock Screen and Dynamic Island workout card can start; when
  iOS has it off for Strength, the row links straight to the iOS setting.
- **Model estimates** — labelled model numbers beside the plan's values, on by default.
- **Diagnostics** — copies the build stamps, server route, watch-link state, sync state and
  HealthKit state as text for a bug report. It contains no tokens, pairing codes or health values.
- **Forget this device** — removes the local token and session identity; captured offline work is
  kept so it can sync after pairing the same server again. Use **Discard offline work** to delete
  that preserved work explicitly. The server-side device record is managed separately with the
  server CLI. While unpaired, **Pair this device** is available from Today or Settings.

### Today summary

The top of **Today** can carry a short block in two parts: **Where you stand**, a plain summary of
the session in front of you and your recent training, and **Nudge**, a line or two of direct
coaching from the server's coaching cue. It uses the same model you selected for Chat: Apple Intelligence on the
iPhone, or DeepSeek. The model writes the Nudge from the cue; when the model is unavailable, the cue
is shown as written. Once you finish a workout, the facts include the session you actually
completed — the working sets, tonnage, duration and main lifts from your server — so **Where you
stand** discusses that workout instead of a plan that has already been consumed.

With DeepSeek selected, loading the card sends the day's coaching cue and four-week training
facts to DeepSeek.
Plan details travel only while **Include plan and prescription data** is on. The footer under the card
always names the model that wrote it, so you can tell at a glance where the words came from. If the
selected model is unavailable — Apple Intelligence off, or no DeepSeek key saved — the card says so and
offers nothing else; it never quietly switches to the other model. **Refresh** rewrites it; otherwise it
is generated once per day and session and reused. Turn the whole block off under
**Settings → Today summary**.

The aerobic and fitness facts — the last completed week against the WHO band, this week's progress
and the latest VO₂max — are loaded from your server and shown without any model. With DeepSeek
selected they are sent only while **Include health measurements** is on; on-device generation needs
no consent. VO₂max is shown with its value, units, date, source and a **current**, **stale** or
**absent** state; a missing reading is not evidence of poor fitness. A week above 300
moderate-equivalent minutes is described as **above** the reference band, never as excessive. The
chat uses the same health consent: with it off, the model cannot receive or call the longevity tool.

### Model estimates

Chat, the explanations and the Today summary can show a labelled **Model estimates — not used for
your plan** block. It appears only when the model worked out a number of its own, such as a projected
e1RM or a load. Each row names the number, the model and the time; where the plan already has a
value, that value is shown first with the estimate beside it.

An estimate is never applied: it cannot change a load, a prescription or a plan selection, and it
is not saved as a training result. A number the model could not line up with the
facts is named under the explanation rather than presented as fact. Turn the block off under
**Settings → Model estimates**; the authoritative answer is unchanged.

Siri can make a fresh estimate only for an exercise's e1RM or today's server-planned load. It shows the authoritative value first, then labels the model estimate
**not used for your plan** with the model and generation time. Siri does not reuse an estimate from
chat or Today. StrengthApp opens to display estimate results; an unsupported estimate request is
handled in the app. A missing key, unavailable model, timeout, or offline model call leaves the
authoritative answer unchanged. DeepSeek uses the existing chat consent and the plan/health
consent appropriate to the facts.

### Daily reminder

Turn on **Settings → Daily reminder** and choose a time. At that time the app posts one local
notification that names a concrete fact from your record — for example a planned session and its
lead lift or a volume shortfall — and asks you to act. The wording is written on the iPhone from a
coaching cue chosen by your server: by Apple Intelligence when it is available, otherwise the cue
ships as written. The cue is computed from today's plan and your recent training; it is a
restatement of decisions the server has already made, not a new training rule. Your data stays on your own server and this iPhone; nothing
is sent to a third party.

The reminder is skipped on a day you have already trained. If you train on the watch only and never
open the phone, the phone cannot see the session, so the reminder may still arrive. Tapping the
notification opens the active workout if one is running, and Today otherwise — including when the
tap is what launches the app. If notifications are off for the app, the Settings row says so
instead of pretending the reminder is armed.

**Why the wording is sometimes plain.** The message is written by Apple Intelligence when it is
available. When it is not — Apple Intelligence off, the model still downloading, or a generation that
failed or ran long — the app sends your server's coaching cue instead of guessing. Settings shows a
**Last reminder** line saying which happened and why, so a plain message is never a mystery.

**How far a cue reaches.** A one-day cue is for today only. A training cue such as a volume
shortfall can stay valid through the end of the week, so the following days' reminders carry the
same fact until the week closes or the app re-arms with a newer cue.

**Mirroring to the watch.** The reminder is an iPhone notification, so the Apple Watch shows it only
under Apple's mirroring rules: the iPhone must be locked or asleep, and the watch unlocked and on your
wrist. If you are using the iPhone when it arrives, it stays on the iPhone. There is no per-app switch
in the app for this — it is Watch app → Notifications → Mirror my iPhone, plus the locked-phone rule.

### Apple Watch pairing

The watch uses the **Home Server** only. Set a valid Home Server before pairing; the watch never
follows the Away route.

1. Install and open Strength on the Apple Watch once, then keep both apps open.
2. On the iPhone, open **Settings → Apple Watch**.
3. Tap **Pair Apple Watch**. The status changes from *Waiting for Apple Watch* to *Paired* when
   the watch acknowledges the credential. Pairing also asks for notification permission, which
   lets a watch rest alert the phone when the app is not open.
4. If the status stays waiting, bring the watch near the phone, open both apps and try again.

The watch receives its own server device token. The iPhone keeps that token only until the watch
acknowledges it; the watch stores it in its own Keychain. **Replace Apple Watch** rotates the
credential. **Revoke Apple Watch** revokes it on the server, clears the watch, and suppresses
automatic re-pairing until you tap Pair again.

Changing the Home Server and tapping **Save server settings** increments the watch configuration
version. When the watch has no active session, it updates its Home address without receiving a new
token.

The watch runs its own session: fetch the pairing's plan, **Start set**, log load/reps/RIR.
A warm-up is an ordinary set: tap **Use** on a warm-up row to fill its load and reps, then log it
with RIR 6. RIR 6 is what records it as warm-up work, so it stays out of working-set volume, but
it opens the same rest as any other set. When the plan supplies a velocity target it appears beside RIR and in the
RIR sheet. Mean velocity is available for external-load work even when the plan has no target; the
watch records the measurement and the server owns calibration. Time-based exercises
show seconds (“30s”), not repetitions. The rest starts when you tap **End set**, so the RIR and
velocity entry happens during the rest, not inside the set. Rest — **+15s** extends it, **−15s**
shortens it, and a local notification fires when it ends if you allowed notifications — rate form
at **End exercise**, and finish with editable sRPE and optional productivity. Total elapsed time
and heart rate show at the top of the exercise screen; heart rate follows the latest HealthKit
sample and clears after 10 seconds without a new one. The watch saves one HealthKit workout for
the session and writes the session sRPE as the workout's Apple effort score.

Installing a new watch build replaces the watch app, and watchOS clears its Health permission.
Open Strength on the watch once after an install and answer the Health prompt there; it appears
when the app opens, before a workout is started. If it was denied, re-enable it under the watch's
**Settings → Health → Apps → Strength**.

A swap re-solves the replacement from its own history and calibration: load, warm-up ramps and
VBT target when available. It never copies the old lift's load. If no load can be derived, the
replacement shows **Load not set** rather than **bodyweight**, remains startable, and accepts a
manual load. VBT is optional for external-load work and is measured, not calibrated, by the watch. Capture is local-first: **End set** writes the set and starts the rest before any network
attempt, so a slow or unreachable iPhone never disables the set controls. The set shows as
**Saved on watch · N pending** and flushes when the iPhone is reachable again; only a real
server conflict is reported as an error.

If the server refuses a watch operation, the watch keeps it and shows **Review N unsaved**.
**Retry** sends the same operation again; **Discard** asks first and removes that unsaved item
(or restores the server's set for a refused correction or removal). Finishing and the phone's
settlement wait until the unsaved items are resolved, and the list survives a relaunch.

Requested a workout for the wrong target? The ready card on Today offers **Request another
workout**, which supersedes the pending plan; a watch only drops the old plan at its next refresh.

**Today on the watch.** The top line shows the server date and the plan state; the watch displays
those values and never computes them.

When there is nothing to start, the screen says why and what fixes it: **No workout today** (request
one on the iPhone), **Not paired** (open Strength on the iPhone to pair), or **Can't reach your
Home Server** with the host that was tried. The gear opens **Settings**.

**Home scenes on the watch.** The watch runs the start and end Home scene you chose under
**Settings → Workout automation** on the iPhone. The choice reaches the watch shortly after you pick
it.

**Confirming a scene.** A chosen scene asks **Run scene** or **Skip** before it runs, on the phone
and on the watch, by default. The switch is **Settings → Workout automation → Home scenes →
Confirm before running a scene**. The workout itself starts or finishes without waiting for the
answer; the scene, and the Shortcut that follows it, wait for your choice. Turning the switch off
runs the scene directly. **Watch Settings** (the gear on Today) lists the chosen start and end scene, the result of the
last run, and a **Test start scene** button. If a scene fails when a session starts, finishes or is
discarded, the watch names the case on that screen instead of failing silently: **No Home access on
Apple Watch** (allow Home access when the watch asks, or check the app's HomeKit entitlement),
**Home … not on watch**, **Scene … not in …**, or **HomeKit: …** with the system error.

Either device can log while a session is open: ownership is provenance, not permission. Use the
phone to edit the plan; the change is queued until the server accepts it, then reaches the watch at
its next idle point, never mid-set. If the watch has already logged sets for that exercise, the
server refuses the change and the workout screen says so; those sets stay recorded, and the phone
marks any set that could not be attached to its plan item.

If the server address changes, save the settings and let the app recheck. If you change to a
different server/database, pair again.

## 10. Troubleshooting

**The app cannot reach the server**

- Open the server's web UI from the phone, not only from the computer.
- For Tailscale, use the MagicDNS HTTPS hostname; do not use raw HTTP or a raw 100.x HTTPS
  address.
- Check Tailscale/VPN is active on the phone.
- Use valid HTTPS for remote access; plain HTTP is for the trusted LAN.
- Confirm the server process is current and shows the expected iOS routes.

**A workout action is pending or offline**

Open Today's pending/offline section. Do not switch servers while work is unresolved. Reconnect
and retry; if the server has completed or abandoned the workout, follow the recovery action shown
rather than creating a replacement.

**Notifications do not appear**

Allow notifications in iOS Settings. Check Focus/Silent settings and the phone's notification
sound/vibration settings. The in-app timer works without notification permission.

**The exercise timeline is unavailable**

That workout has no recorded execution events. Historical sessions are not backfilled. A newly
completed workout needs both set start and completion events for set durations; a completion
timestamp alone is not enough.

**A duration looks wrong**

The app records when you tapped Start set and when you saved the set. Time spent with the app
backgrounded or with a timer suspended can affect the measured interval. Missing events remain
missing rather than being estimated.

**The app stops opening, or says it cannot be verified**

The build's signing profile has lapsed. A personal team's profile lasts seven days from the day it
was issued, and reinstalling the app does not renew it: the phone trusts the date inside the
installed build, so another install of the same build carries the same date. Rebuild and reinstall
with `scripts/install-iphone.sh`; it prints the profile's expiry before and after the build and
rebuilds from clean when the profile is close to lapsing. If the date still does not move, the
profile itself has to be reissued (an expired profile, a device or entitlement change, or the
Xcode account settings) before a new install can carry a later date.

## 11. Privacy and safety

- The server is local/private; the web UI has no authentication and must not be exposed publicly.
- The iOS token is stored in the Keychain and is sent only to the configured server.
- The app does not send training data to a cloud analytics or LLM service.
- Nothing here changes the training methodology. Stop a set or session if it becomes unsafe;
  the app is a recorder, not medical advice.

## 12. Known limitations

- Pause and resume from the non-owning device need phone-to-watch connectivity; when the
  devices are disconnected, only the owning device can control pause. Time away from the app
  is not recorded as a pause unless you pause first.
- Offline set events use a local identity until replayed; the server set ID is attached when
  available online.
- Exercise completion is explicit on the phone (**End exercise**); on the watch it is the
  **End exercise** button or a switch to another exercise.
- No workout heart-rate observations.
- The session report is only available after the server has acknowledged completion. A queued
  offline finish shows no report until it syncs; open the session from History after that.
- Warm-up rows are a guide; only working sets count toward the plan's set completion. Tap
  **Use** on a row to fill the ordinary set controls, then record RIR 6 at End set.
- The notification/vibration path and all timing behaviour require physical-iPhone acceptance;
  simulator builds are not proof of those behaviours.

## Related documentation

- [Client README](README.md) — build, test and architecture details.
- Server USER-GUIDE.md — web/CLI workflow and training engine.
- Server docs/API.md — HTTP contracts.
- Server docs/DATA-MODEL.md — workout, set and execution-event schema.
