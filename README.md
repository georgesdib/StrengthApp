# StrengthApp — iOS client

[![iOS CI](https://github.com/georgesdib/StrengthApp/actions/workflows/ios-ci.yml/badge.svg)](https://github.com/georgesdib/StrengthApp/actions/workflows/ios-ci.yml)

**Status: Phase 1 complete 2026-11-07; Phase 2 complete and accepted 2026-11-07; Phase 3A
closed 2026-11-08** — Phase 3A is unit/simulator/live-server and physical-iPhone verified. Phase 4
offline capture and replay are closed 2026-11-08 (snapshot/outbox, add set/form/finish, ordered
sync, conflict handling and cancellation); physical offline acceptance was owner-confirmed.
R1-R5 and R7-R11 are closed (R11 was dropped 2026-11-14, reinstated 2026-11-17 and closed
2026-11-18). Phase 6.0-6.7 are complete: 6.0 shared watch core,
6.1 server watch contract, 6.2a-6.2c embedded watch target and CI, credential/config handoff,
phone-side Pair/Status/Revoke and read-only Today (closed 2026-11-10), 6.3-6.5 the watch
execution lifecycle, offline conflicts and heart rate with one HealthKit workout, and 6.6 the
phone mirror with plan-revision pushes, take-over, the active Set/Session/Plan destinations,
refresh/reconnect reconciliation, idle and ended-elsewhere messaging and the mirror form
controls. Physical Apple Watch acceptance was owner-confirmed 2026-11-14. The AFC-2i session
report is implemented.

The offline-execution and watch-relay workstreams are closed: unified offline execution §1–§22
(§1–§21 closed 2026-11-23; §22 closed by owner decision 2026-12-18 with its device pass waived),
offline-execution reliability WP0–WP6 (closed 2026-12-18; WP6 closed by owner decision without
itemised device scenario results), and the credential-wipe preservation, drain/correction residual,
watch relay error-fidelity/conflict and live-relay gating/revocation fixes (automated simulator
verification, 2026-12-19). See the [offline execution guide](docs/technical/OFFLINE-EXECUTION.md)
and the [device acceptance records](DEVICE-ACCEPTANCE.md).

Manual-workout recovery for a definitively refused offline start (umbrella issue #6) is
implemented on the iOS side: Today offers to save the captured group as a manual workout
or discard exactly that group, and nothing is sent until the save is confirmed. See the
[offline execution guide](docs/technical/OFFLINE-EXECUTION.md).

The A1c `AppModel` offline/sync coordinator decomposition (#22, #25–#31) is complete
(2026-12-19); `AppModel` remains the `ObservableObject` facade and state host, and the
structural budget guard runs in `scripts/ci.sh`.

Release versions match annotated `vMAJOR.MINOR` tags on `main`: `MARKETING_VERSION` is `2.3`
(the latest release, `v2.3`) and is raised to the next `X.Y` at release prep. Device installs keep
the scripted watch build number as `CFBundleVersion`. See
[docs/operations/RELEASING.md](docs/operations/RELEASING.md).

A small native SwiftUI client for the owner's local `strength-coach` server. Phase 2 adds the
online strength workflow: a server-issued prescription, start-by-id, active workout set logging
(including optional manual mean velocity), form ratings, completion/abandon and the Progress
screen. Phase 3A adds opt-in, read-only HealthKit bodyweight import; Python remains the sole
authority for prescriptions, loads, sets and training decisions, and the phone never supplies
plan content. The supported device targets are iPhone and Apple Watch (no iPad or visionOS); the
Apple Watch app is embedded in the iPhone app.

The shared iOS phase contracts and client plan are canonical in the portfolio repository; the
[client docs index](docs/README.md) lists the client-specific documentation. The Phase 6 watchOS
companion contract is
[`IOS-WATCH-CONTRACT.md`](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-WATCH-CONTRACT.md);
Phase 6.0–6.7 are complete: 6.2 closed 2026-11-10 (shared core, server contract, watch target,
credential handoff and read-only Today), 6.3–6.6 followed, and 6.7 physical acceptance was
owner-confirmed 2026-11-14 (W1–W12 and R). The client plan is
[the canonical iOS client phase plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md);
start with [`docs/README.md`](docs/README.md) for the client documentation map.

## Source documentation

Swift symbols use DocC-compatible `///` comments. The shared package catalogs are:

- `StrengthCore/Sources/StrengthCore/StrengthCore.docc/StrengthCore.md`
- `StrengthCore/Sources/StrengthIntents/StrengthIntents.docc/StrengthIntents.md`

The catalogs describe shared networking, server models, execution, watch relay,
intelligence, and App Intents boundaries. Build the static DocC reference with
`scripts/build-docs.sh` (Xcode 27.3 required; writes `build/docs/swift-api/`),
which the portfolio's combined documentation site links at `dist/swift-api/`.
Xcode's **Build Documentation** action or the Swift Package documentation plugin
can also preview the catalogs.

## Agent documentation

- [docs/README.md](docs/README.md) — client documentation index and repository ownership.
- [docs/agent/AGENT-WORKFLOWS.md](docs/agent/AGENT-WORKFLOWS.md) — build, test, CI and completion procedures.
- [docs/agent/AGENT-LIVE-TESTS.md](docs/agent/AGENT-LIVE-TESTS.md) — disposable live-server UI acceptance.
- [docs/agent/AGENT-CONTRACTS.md](docs/agent/AGENT-CONTRACTS.md) — server authority and API contract rules.
- [docs/operations/RELEASING.md](docs/operations/RELEASING.md) — version fields, release tags and the release procedure.
- [Canonical iOS client phase plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md) — phased plan, architecture invariants and rollback gates.

## User guide

See [USER-GUIDE.md](USER-GUIDE.md) for pairing, Home/Away routing, workout controls, rest
notifications, offline behaviour, History execution timing, HealthKit and troubleshooting.

## Requirements

- Xcode 27.3 and an iOS 27.3 or newer simulator or device.
- The server repository running `strength-coach web` on the same trusted home network.
- For a device build: the owner's personal team (7-day signing) and the owner's iPhone.
- No Wi-Fi/location permission is required. Home/Away routing uses a short reachability probe
  of Home Server, with Prefer Home Server as the manual override; both addresses should reach
  the same paired server.

## Run against the local server

1. Start the server on the machine the phone can reach:

   ```bash
   strength-coach --db /path/to/coach.db web --host 0.0.0.0 --port 8000
   ```

2. Mint a one-use code:

   ```bash
   strength-coach --db /path/to/coach.db ios pair --label "iPhone"
   ```

3. Build and run `StrengthApp` in Xcode on the iPhone 18 Pro simulator (Debug prefills
   `http://127.0.0.1:8000`) or on the owner's iPhone (enter the server's LAN address, for example
   `http://192.168.1.10:8000`).

4. Enter the 8-digit code and pair. The app stores only the token in the Keychain; the server
   stores only its SHA-256 digest.

## Screens

- **Pairing** — server URL, one-use code, optional device label, inline error, progress.
- **Today** — server date/time/time zone, the illness episode and active workout or "no active
  workout"; Request workout and Resume workout; a Recovery section when the server has a workout
  not represented locally, a local workout ended elsewhere, or a prescription is no longer usable;
  pull to refresh. HealthKit lives in Settings, not here.
- **Workout ready** — once the server finishes building, Today shows a ready card with the
  session type, date, exercise count, warnings and, when this screen watched the request build,
  how long generation took. **Review workout** opens the full plan, and
  **Start workout** on that screen starts by issued-plan id and opens the active workout directly;
  start is never offered before the exercises are visible. Request workout
  can ask for server-decided, top-set/back-off or straight-set main-lift structure and chooses
  **iPhone** or **Apple Watch** as the execution target. A watch-targeted plan shows a notice on
  the phone and is started on the watch; it never exposes the phone Start button.
- **Workout** — exercise-first list with an exercise detail screen, prepopulated planned sets,
  performed-set logging with load/reps/RIR, the plan's velocity target beside RIR when one is
  supplied, optional mean velocity for external-load work, optional per-rep velocity with
  comma/space-separated input, explicit Start set and set-completion timestamps, performed-set
  add/remove, outside-plan exercise logging through the authenticated catalogue, a working-set
  rest timer using the plan’s `rest_s` with prescribed/actual comparison, observable skip and
  extension, one app-level timer that stays visible above the tab bar on Today and every tab, a
  local notification at rest end with a **Done** action (and an in-app haptic/sound while active),
  warm-up rows including an empty-bar first set, an explicit prescription-item picker when the
  exercise appears more than once, a first-set-starts / **End exercise** lifecycle that offers the
  optional form rating and lets two exercises overlap as a superset, and a rest interval that
  survives relaunch with a Lock Screen/Dynamic Island countdown and a Control Center control,
  additive plan
  editing (add/swap/remove and set count), pause/resume from either device while connected
  (the device that started the workout owns the authoritative pause state and records the
  events; the other device requests the transition and mirrors the state; pausing freezes the
  elapsed clock, the rest timer,
  its notification and the Live Activity countdown, disables set logging, corrections and Finish
  until resume, persists across relaunch and works offline, emitting `workout_paused` /
  `workout_resumed` through the existing outbox/handoff/relay), finish with one sRPE picker
  (Not recorded or 1–10),
  optional productivity (Not recorded or 1–5), abandon with confirmation.
- **Session report** — after an acknowledged completion, the iPhone shows the AFC-2 completed-workout
  report: prescription adherence, VBT/velocity, session feedback, quality flags and evidence.
  History detail can reopen the same report for an app-tracked session; imported sessions without a
  workout record say so. The report is read-only and performs no client-side calculation. The
  summary read allows up to 60 seconds; other client reads keep their 10-second timeout.
- **History** — paginated sessions with sets, tonnage, duration, main lifts and review state;
  tap a session for a read-only outline, duration and set summary plus a recorded execution
  timeline, set/rest durations, prescribed-versus-actual rest and missing-data indicators; load
  more, empty and error states.
- **Progress** — the server dashboard: sRPE coverage, performance points, weekly volume, attendance
  and back-symptom summary over a 4/8/12/26/52-week window.
- **Settings** — Home Server, Away Server, Prefer Home Server, active route, Exercise Library,
  Apple Watch Pair/Status/Revoke, device id/label, app version, the opt-in HealthKit sync and its
  Sync now button, Forget
  this device (local token only), re-pair instructions. An `http://` address only loads on the
  local network (a private-network address, a `.local` name or a single-word host); anything
  else, including a tailnet or VPN address, needs `https://`. Saving an address that cannot
  load shows a warning instead of failing later.
- **Apple Watch** — credential status plus the Home server's watch-targeted work. A watch-targeted
  plan is started, logged and finished on the watch (working sets and warm-ups logged as ordinary
  RIR-6 sets,
  form rating, mean velocity for external-load work even without a target, rest with +15s/−15s
  and a local end-of-rest notification, pause/resume from either device while connected (a
  watch-owned pause pauses the HealthKit workout session with it; a phone-owned pause mirrors to
  the watch and the phone's Health save carries the pause/resume segments, so the saved Health
  duration excludes paused time either way), total elapsed time beside heart rate, one HealthKit
  workout, editable sRPE and optional productivity at finish, local-first outbox). A plan belongs
  to the iPhone/watch pairing; `owner_device_id` is provenance only, so the phone can log, rate
  form, substitute, add work and finish even when the watch started the session, including through
  Siri and Shortcuts intents. There is no take-over button and no read-only mirror mode. Watch
  execution writes commit through the phone.
- **Exercise Library** — searchable catalogue, read-only configuration, server-computed e1RM and
  paginated working-set history; the catalogue is cached on disk so browsing and exercise choice
  work offline, configuration is cached for the app session, e1RM/history are fetched on entry,
  with explicit refresh.

HealthKit sync is one opt-in switch, off by default, and runs at most once per server day when the
app opens; Sync now in Settings forces a run. It reads bodyweight plus workouts, workout heart
rate, active energy, VO₂max estimates, steps per day and sitting time (derived from Apple Watch
stand time) for the last completed calendar week. There is no sleep import, review/rubric or Apple Intelligence/PCC UI. All phone
execution mutations go through one local-first capture path; substitutions and additions are
queued optimistically with catalogue prefill, while other plan editing remains server-side.

## Deep links and notification routing

The app registers the `strengthapp` URL scheme (`Support/Info.plist`) and routes links and
notification taps through one coordinator (`DeepLinkRouter`, outside `AppModel`), so a widget,
watch complication or notification tap lands on the intended screen, including from a cold launch:

- `strengthapp://today` — the Today tab (the widget/complication target), even mid-workout.
- `strengthapp://workout` — the active workout / rest surface, or Today when no workout is running.
- `strengthapp://history` — the History list.
- `strengthapp://history/<sessionId>` — that session's detail.
- `strengthapp://history/<sessionId>/report` — that session with its coaching report open.

Notification taps carry the same target in `content.userInfo`: the daily reminder opens the
active workout when one exists and Today otherwise; the rest-end and watch-rest notifications open
the active workout / rest surface on a default tap, while the rest notification's **Done** action
still only records the rest, without navigating. A future offline-report notification stamps the
history-report target and lands on the session report. Notifications scheduled by an older build,
without target metadata, are routed by category.

A route that arrives before pairing or the first refresh completes is held (and persisted across a
process death, for up to an hour) and applied once the model is paired and settled; consumption is
idempotent. A stale target falls back cleanly — no active workout means Today, a history session
the server no longer has (404) means the History list — and a malformed URL is ignored. Routing
adds no server calls: the history detail/report reads are the ones those screens already make.

## Home Screen Today widget

A small/medium Home Screen widget shows the last Today state — no session yet, the issued
session and its exercise count, a workout in progress (including paused), trained today, or unavailable — with the
server coaching cue and an updated-at line, so stale data reads as stale. It is read-only: the
app publishes a small versioned snapshot (`TodayWidgetSnapshot`, schema v1) to the shared App
Group (`group.com.georgesdibpersonalteam.StrengthApp`) after a Today refresh, a plan
issue/consume, a workout start/finish/abandon and the illness/coaching changes that arrive
through refresh, then reloads the widget timeline; the widget makes no network or model call and
holds no illness, injury, health or credential data. Tapping it opens `strengthapp://today`.
Both the app and widget targets carry the App Group entitlement, so provisioning must enable
that group for both bundle ids (`com.georgesdibpersonalteam.StrengthApp` and
`com.georgesdibpersonalteam.StrengthApp.widgets`) before the widget can read the snapshot.

## Watch Today complication

Circular, rectangular and inline complications show the last watch Today status — not paired,
no plan, the issued session and its exercise count, a workout in progress (including paused), trained today, or
offline (with the saved plan's label when there is one) — with an updated-at line, so stale
data reads as stale; a ready/trained snapshot from an earlier day falls back to "Open
Strength". It is read-only: the watch app publishes a small versioned snapshot
(`WatchTodayWidgetSnapshot`, schema v1) to the shared App Group after a Today refresh, a
plan-cache application, credential loss and a workout start/finish/abandon, then reloads the
complication timeline; the extension makes no network call and holds no heart-rate, health,
credential or coaching data. Tapping it opens the watch app. The group id is the same one the
iPhone side uses, but the iOS and watchOS containers are separate per platform, so nothing
crosses between phone and watch through it; provisioning must enable that group for the watch
app and complication bundle ids (`com.georgesdibpersonalteam.StrengthApp.watchkitapp` and
`com.georgesdibpersonalteam.StrengthApp.watchkitapp.widgets`) before the complication can
read the snapshot.

## Storage and networking

- Token: `kSecClassGenericPassword`, service `com.georgesdibpersonalteam.StrengthApp`, account
  `api-token`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Deleted by Forget.
- Server URL and device id/label: UserDefaults (not secret). The token never goes to
  UserDefaults, a file, a log or a crash report.
- One `IOSAPIClient`: http/https base URL validation, `Authorization: Bearer`, JSON on POST,
  10-second timeout, strict decoding, bounded GET retries only, no automatic POST retries, no
  cookies, no redirects outside the paired origin (scheme, host and effective port), no background
  transfers.
- Every Phase 2 mutation sends a UUID `Idempotency-Key`; a retry reuses the key. The client keeps
  the key for a failed retry and does not claim a save it did not receive.
- R1 durable journal: attempted mutations are written to Application Support before sending,
  with the UUID, device/server, kind, target, route and exact encoded body. The file uses iOS
  data protection and is excluded from backup. It is capped at 16 entries, retained 30 days and
  replayed automatically for 28 days; conflicting or stale entries stop and require review/discard.
  It is not an offline queue: only attempted mutations are recorded, and new mutations are blocked
  while an unresolved one exists. R1 is closed 2026-11-07; verification is unit/simulator based
  and a separate physical R1 pass was not performed.
- **One local-first execution write path (WP3, 2026-12-17).** Start, add/correct/remove set, form
  rating, telemetry, phone-authored execution change, finish and abandon are appended to the
  durable `OfflineCapture` ledger, with their optimistic session view, before any network
  attempt. A serialized drain is the only code that calls the server; `knownOffline` now only
  short-circuits UI/read work. Server refusals stay in the outbox with their message instead of
  being discarded, and the capture schema remains version 3. Watch handoff operations share the
  same store append path.
- 401, or a 403 carrying `device_revoked`, clears the local pairing and returns to the pairing
  screen; other 403s are permission refusals that keep the pairing and queued work. Other 4xx show the server
  message/code; 5xx shows a generic failure.
- The watch has its own server device/token. The phone holds that token in memory only until the
  watch acknowledges it; the watch stores it in its own Keychain. Non-secret watch metadata
  (device id, epoch, configVersion, Home URL) is separate from the token. The watch never follows
  the phone's Away route.
- Plain HTTP on the trusted home LAN. No TLS, proxy, CA or remote access. No analytics, telemetry,
  advertising, cloud database or Internet fallback.

## Tests

The unit-test target (`StrengthAppTests`, 1088 tests) covers Keychain save/load/delete/replace, API
client decoding from fixtures, 401/403 mapping, bounded GET retries, no POST retry, base-URL/code/
label validation, the AppModel pairing/forget/auth-failure flows, the same-origin redirect policy
(cross-port, scheme-changing, host, userinfo and delegate rejection), Phase 2 request bodies and
idempotency headers, server conflict code/details decoding, progress decoding, the
issue/start/add-set/complete model flow, body-aware retry keys, unique-only plan-item attribution,
duplicate-tap guarding, ambiguous-failure classification, the durable journal's persistence,
scoping, cap, conflict/terminal handling and relaunch replay, repeated-exercise plan-item choices
with nil fallback, exercise catalogue/plan-edit decoding, durable offline snapshot/outbox ordering,
local set IDs, cancellation and retention, offline add/form/finish capture, cached-workout relaunch
pending-operation cancellation, unresolved retention, explicit 28-day expiry, ordered replay,
exercise-first workout navigation, working-set rest timer, performed-set add/remove, outside-plan
exercise logging, exercise-library detail/e1RM/history decoding, active-workout conflict blocking and
non-blocking form-rating failure, R5 server-active/ended-elsewhere/consumed-prescription recovery states, and
Phase 3A Apple Watch classification, bodyweight selection/freshness, eligible/missing/stale
states, coalesced authoritative refresh, import/refresh concurrency, bodyweight-only HealthKit
request encoding and indeterminate no-sample handling, plus optional per-rep velocity parsing and
the refresh gate before import. Watch tests cover credential payload validation,
epoch/configVersion ordering, stale/revoked re-ack, config-only refresh without a token, the
watch Keychain/metadata split, mint/list/revoke requests, the phone handoff state machine, a lost
acknowledgement, re-mint on missing credentials, deliberate revoke suppression, cross-device
revocation rejection, duplicate-revocation idempotence, tokenless-probe recovery from stale
metadata, credential-lineage replacement, Home-only watch API routing, configuration-version
re-baselining, and convergence to a fresh epoch or config without an acknowledgement loop. The
read-only watch Today tests cover plan-state mapping, strict target filtering (including
missing/unknown targets), plan item labels, bootstrap plus plan fetches over the supplied watch
session, and authentication failure. AppModel integration tests cover watch-coordinator startup
after initial pairing, existing-pair launch, re-pair reset, and execution-target forwarding. Offline
recovery tests cover active-workout clearing, preserved pending operations, unreadable/unsupported
capture files, retry, explicit discard, write failures, recovery conflicts, telemetry-drop
visibility, and ensuring a failed read is never overwritten.

Later suites add unified offline execution, the fault-injection matrix, credential-wipe
preservation, watch relay error fidelity/conflict settlement and live-relay gating,
training-intelligence coverage, and the AppModel coordinator suites (credential, offline
capture, pending mutation, watch handoff, replay and drain). `scripts/ci.sh` runs all 1088 tests
with 4 known simulator skips and zero compiler warnings.

### Building and testing from the command line

Prerequisites: Xcode 27.3, an iOS 27.3 or newer simulator runtime, and a watchOS 27.3 simulator
runtime. When the active `xcode-select` is not 27.3, set `DEVELOPER_DIR` to the 27.3 app's
`Contents/Developer`. Simulator runtimes are installed separately from Xcode, with
`xcodebuild -downloadPlatform iOS` (and `watchOS`).

The repository tracks `project.xcproj` rather than a `project.pbxproj`; Xcode 27 opens it and
`xcodebuild` reads it directly, so there is nothing to generate first.

```bash
# What exists: seven targets (StrengthApp, StrengthAppTests, StrengthAppUITests, StrengthWatch,
# StrengthWatchUITests, StrengthWidgets, StrengthWatchWidgets) and two shared schemes
# (StrengthApp, StrengthWatch).
xcodebuild -list -project StrengthApp.xcodeproj

Every command below reuses one shared derived-data path, `.build/DerivedData` (defined by
`scripts/derived-data.sh`, override with `DERIVED_DATA`). Keep it shared — a per-task path starts
cold and multiplies disk use. `./scripts/clean-build.sh` removes it.

# Build the app for a simulator. This also builds and embeds StrengthWatch.app.
xcodebuild -project StrengthApp.xcodeproj -scheme StrengthApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath .build/DerivedData build

# Build the watch app on its own (default watch simulator: Apple Watch Ultra 4 (49mm)).
xcodebuild -project StrengthApp.xcodeproj -scheme StrengthWatch \
  -destination 'platform=watchOS Simulator,name=Apple Watch Ultra 4 (49mm)' \
  -derivedDataPath .build/DerivedData build

# Run every unit test.
xcodebuild test -project StrengthApp.xcodeproj -scheme StrengthApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath .build/DerivedData -only-testing:StrengthAppTests

# Run one test while iterating.
xcodebuild test -project StrengthApp.xcodeproj -scheme StrengthApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath .build/DerivedData \
  -only-testing:StrengthAppTests/Phase2AppModelTests/testIssueStartSetAndCompleteFlow
```

`./scripts/ci.sh` wraps the watch build, the app build and the unit-test command above and is
what CI runs. The iPhone leg defaults to iPhone 18 Pro and the watch leg defaults to Apple Watch
Ultra 4 (49mm), falling back to the first available Apple Watch; override them with `DESTINATION`
and `WATCH_DESTINATION`.

Install and launch the built app by hand (the UI test does this itself when it is enabled):

```bash
xcrun simctl boot 'iPhone 18 Pro'
xcrun simctl install 'iPhone 18 Pro' .build/DerivedData/Build/Products/Debug-iphonesimulator/StrengthApp.app
xcrun simctl launch 'iPhone 18 Pro' com.georgesdibpersonalteam.StrengthApp
```

Install on the paired physical iPhone (device build plus CoreDevice):

```bash
./scripts/install-iphone.sh            # Release build for the connected iPhone, then install
./scripts/install-iphone.sh --launch   # also launch it
CONFIGURATION=Debug ./scripts/install-iphone.sh   # opt into an unoptimised build
DRY_RUN=1 ./scripts/install-iphone.sh  # print the device and profile expiry, build nothing
PROFILE_RESIGN_HOURS=0 ./scripts/install-iphone.sh   # never force the clean re-sign
./scripts/install-phone-and-watch.sh   # install only the phone, watch or both that changed
./scripts/install-phone-and-watch.sh --force   # reinstall both
```

The standard install is `./scripts/install-phone-and-watch.sh` with the phone unlocked and nearby
and the watch on its charger: it builds Release with the scripted build number and stamps, checks the
embedded profiles, and installs only the side whose identity changed. Do not install with an Xcode
Run — the project defaults produce build number 1 and stamp `dev`, a downgrade the phone's Watch app
ignores. After installing, check Settings → Apple Watch (Installed, Reachable, Watch build `w…`,
Plan push), the watch app's Settings → Build, and Today → Server. See `docs/SIGNING.md` for the
companion-registry rule, the free-profile limit on Watch-app installs, and the uninstall flag.

The script picks the paired physical iPhone from `xcrun devicectl list devices` (simulators are
ignored) and builds with its hardware UDID, the identifier `xcodebuild` matches; set
`IPHONE_UDID` to override. It prints the phone's connection state, because a paired phone that is
asleep or off the network is not a build destination or an install target. It is the phone
counterpart of
`scripts/install-watch.sh`, which builds the phone app and installs its embedded watch app on the
paired watch.

Four failure modes that are environmental rather than code:

- **The iPhone's Watch app will not install the watch app.** On a personal team the watch refuses
  the bundle as free-profile-signed (`MIInstallerErrorDomain` 111) and the phone shows only
  "Unable to Install … / Please try again later"; the upload still completes, so retrying looks
  plausible and never works. Use `./scripts/install-watch.sh` — `devicectl` accepts the
  free-profile bundle — and expect the Watch app to keep listing it as not installed. With a paid
  team the companion does install, but only when the phone embeds a **strictly newer** version
  than the wrist (or the wrist has no copy), and an Xcode Run (build number 1 / stamp `dev`) is a
  downgrade that registry ignores. `./scripts/install-watch.sh --uninstall` removes the wrist
  copy.
- **"Test crashed with signal kill before establishing connection"** means the simulator session
  is wedged, usually after a test run was killed. `xcrun simctl shutdown all` then boot the device
  again, or run on a different simulator. A clean device always works.
- **"No profiles for '…StrengthApp', '…watchkitapp' or '…widgets' were found"** means a development
  profile lapsed or was pruned on this Mac; nothing in the project needs changing.
  `scripts/install-iphone.sh` builds with `-allowProvisioningUpdates`, which reissues a lapsed
  profile from the portal, so re-run the script rather than editing signing settings. If
  xcodebuild also reports **"No Accounts"**, sign in under **Xcode → Settings → Accounts** first:
  a profile that has to be created, such as the widget extension's, cannot be issued without it.
  Run `scripts/signing-status.sh` to check the account, certificate, keychain and profiles at once
  and print the fix; see [`docs/operations/SIGNING.md`](docs/operations/SIGNING.md).
- **A non-interactive shell has no pseudo-terminal**, which `xcodebuild test` needs. Wrap the
  command: `script -q /dev/null xcodebuild test …` (macOS). The build alone does not need it.

A development profile keeps the date it was issued: it is written into the bundled
`embedded.mobileprovision` at signing time, so installing again — with this script or anything
else — only copies that date and never moves it. The phone app, the embedded watch app and the
widget extension each carry their own profile, and a personal team gets seven days per profile.
`install-iphone.sh` prints the expiry and remaining life of every profile in the build it installs,
and when the nearest one is within 48 hours it rebuilds from clean with
`-allowProvisioningUpdates` so signing runs again instead of being skipped as up to date
(`PROFILE_RESIGN_HOURS` overrides the window; `0` disables the rebuild). Re-signing is still not
renewal: when Xcode reuses the profile it already had, the script says the date has not moved. A
new profile is issued by the developer portal — a lapsed profile, a device or entitlement change,
or the Xcode account settings — and the next build picks it up. That weekly cycle, the three gates
that break it and the exact fix are documented in [`docs/operations/SIGNING.md`](docs/operations/SIGNING.md).

The physical-device Phase 3A checklist and rollback steps are indexed in
[`DEVICE-ACCEPTANCE.md`](DEVICE-ACCEPTANCE.md). The Phase 6.2 watch credential handshake,
read-only Today and revocation script is indexed in
[`WATCH-ACCEPTANCE.md`](WATCH-ACCEPTANCE.md); the 6.7 record is owner-confirmed 2026-11-14.
The server-side backup, migration and pairing-code runbook is in
[the canonical iOS client plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md) §13.3.

### Running the live UI tests

The optional UI smoke tests (`StrengthAppUITests`) drive the app against a real server: pairing,
Today, History, Settings, relaunch persistence and Forget, plus the full session flow (request
workout → settings sheet → Workout ready card → start → add a manual-VBT set →
force-quit/relaunch recovery → finish → Progress). They are skipped unless `StrengthAppUITests/LiveConfig.swift` is
generated with `enabled = true` and a fresh pairing code; the committed copy is disabled so the
normal gate needs no server. The shared scheme includes both test targets. The simulator test run
needs normal (ad-hoc) simulator signing so the Keychain is available; a plain app build may pass
`CODE_SIGNING_ALLOWED=NO`.

**Never point a live run at a server holding real training data.** Stand up a throwaway one on
another port:

```bash
# Throwaway server, separate database, non-default port (8000 may be the real one).
strength-coach --db /tmp/live/coach.db web --host 127.0.0.1 --port 8001

# A single-use code; it expires after five minutes, so mint it just before the run.
strength-coach --db /tmp/live/coach.db ios pair --label UITest
```

Write `LiveConfig.swift` with `enabled = true`, `serverURL = "http://127.0.0.1:8001"`,
`pairingCode` from the command above, and `expectedSessionDate` set to a date the History screen
will show — seed one by completing a workout through the API, or skip the History assertion by
using the pairing test instead.

**Point the app at the port with UserDefaults, not by typing.** XCUITest typing into the server
field is flaky, and more importantly the app's Debug default is `http://127.0.0.1:8000`, so a test
that only types when the field "looks wrong" will happily pair against the real server. Set the
value before launching instead:

```bash
xcrun simctl spawn 'iPhone 18 Pro' defaults write com.georgesdibpersonalteam.StrengthApp \
  ios.serverURL "http://127.0.0.1:8001"
```

The app keeps that value across launches (Forget clears the token, not the URL), so the run is
deterministic. The UI test also compares the field against `LiveConfig.serverURL` and types only
when they differ.

Restore `LiveConfig.swift` afterwards (`git checkout -- StrengthAppUITests/LiveConfig.swift`); a
filled copy carries a server address and a pairing code and must never be committed.

### Sandboxed or headless shells

Nothing here is needed when the build runs in an ordinary terminal or in Xcode; these are
workarounds for shells whose sandbox denies what the toolchain expects.

- **SwiftUI macros fail** with "external macro implementation type … could not be found" and
  `sandbox-exec: sandbox_apply: Operation not permitted`: the compiler sandboxes its macro plugin.
  Disable that nesting for the invocation:

  ```bash
  OTHER_SWIFT_FLAGS='-Xfrontend -disable-sandbox' \
  xcodebuild build -project StrengthApp.xcodeproj -scheme StrengthApp -destination '…'
  ```

  If the Clang module cache is also unwritable, point it inside the workspace as well:
  `-Xcc -fmodules-cache-path=$PWD/clang-module-cache`.
- **Tests need a pseudo-terminal** (`script -q /dev/null`), as noted above, and simulator access
  from the harness itself; a workspace-only file sandbox may block `simctl`, launching the test
  runner, or taking screenshots.

## Continuous integration

[`.github/workflows/ios-ci.yml`](.github/workflows/ios-ci.yml) runs on every push to `main` and to
release tags `v*`, on pull requests targeting `main`, and on manual dispatch. A GitHub-hosted `xcode-27` runner
selects Xcode 27.3, then builds the app and runs the `StrengthAppTests` unit-test target on a
simulator. It prefers iPhone 18 Pro and Apple Watch Ultra 4, falling back to the first available
iPhone/Apple Watch when those devices are absent. UI tests are excluded: they need a live server,
a one-use pairing code and seeded data, none of which belong in CI. The gate also runs
`scripts/version.sh --check`, so on a tagged commit the release tag must match `MARKETING_VERSION`.

The same work is one local command:

```bash
./scripts/ci.sh
```

It builds and runs the unit tests, and refuses to run if `StrengthAppUITests/LiveConfig.swift` is
filled in. Override the destination, test filter or derived-data path with
`DESTINATION=… ONLY_TESTING=… DERIVED_DATA=…`.

The workflow runs on pull requests as well as post-merge pushes, so the check is available to
PRs. The app targets iOS 27.3 (`IPHONEOS_DEPLOYMENT_TARGET`) for the Siri integration. CI requires
Xcode 27.3 with iOS 27.3 and watchOS 27.3 simulator runtimes.

## Real-device acceptance

Phase 1, Phase 2 and Phase 3A are complete, and the device-acceptance records are indexed in
[DEVICE-ACCEPTANCE.md](DEVICE-ACCEPTANCE.md). Phase 3B was retired on 2026-11-18; shared phase
status is in the [canonical iOS client plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md).
