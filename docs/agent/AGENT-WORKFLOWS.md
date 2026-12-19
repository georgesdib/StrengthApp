# Agent workflows — StrengthApp

Detailed procedures for the native iPhone client. The lean entry point is ../AGENTS.md;
workspace-wide rules are in ../../AGENTS.md.

## 1. Branch

- Work on development; main is integration-only.
- Merge development into main with a merge commit, never squash. Squash is for short-lived
  feature branches only.
- Do not merge or push an integration branch until the owner explicitly says so.
- Keep the CI workflow aligned with main; scripts/ci.sh is the single entry point.
- Release versions and tags follow docs/operations/RELEASING.md: bump `MARKETING_VERSION` with
  `scripts/version.sh --bump X.Y` on development before merging to main and tagging `vX.Y`.

## 2. Toolchain

The iPhone app, its extensions and the watch app require iOS 27.3 and watchOS 27.3 and Xcode 27.3 for
the Siri integration. Use an iOS 27.3 or newer simulator for app tests; do not lower
the iPhone deployment target to support older SDKs.

Use Xcode 27.3 for build/test commands. When the active `xcode-select` is not 27.3, point
`DEVELOPER_DIR` at the 27.3 app:

    export DEVELOPER_DIR="/path/to/Xcode-27.3.app/Contents/Developer"
    export PATH="$DEVELOPER_DIR/usr/bin:$PATH"

On this MacBook `/Applications/Xcode.app` is the 27.3 release candidate and already the active
`xcode-select` toolchain, so no export is needed there. Confirm with `xcodebuild -version`.

Simulator runtimes ship separately from Xcode. A newly installed Xcode has none, so every
simulator device reports unavailable until `xcodebuild -downloadPlatform iOS` (and `watchOS`)
has run.

The client build, install and simulator scripts validate Xcode 27.3 before using `xcodebuild` or
`xcrun`. They honor `DEVELOPER_DIR`; when it is unset, they accept the active `xcode-select`
directory only if its version is 27.3, otherwise they fail with instructions to set `DEVELOPER_DIR`.
No machine-specific Xcode path is hardcoded in these scripts.

xcodebuild test needs pseudo-terminal access. Under the sandbox it fails with
IDEPseudoTerminalDomain code 7; request danger-full-access for that invocation, do not keep
retrying under workspace-write. Do not run sudo xcode-select -s.

Every script and command builds into one shared derived-data path, `.build/DerivedData`, resolved
by `scripts/derived-data.sh`. Reuse it: a per-task path (`.build/agent-fix`, `.build/DerivedData-live`, ...)
starts cold and multiplies disk use — that pattern filled the disk on 2026-12-05. Override
`DERIVED_DATA` only for a throwaway path (CI runners use an ephemeral temp directory). For a clean
gate, remove the shared path with `scripts/clean-build.sh` instead of inventing another one.

Disable macro sandbox nesting when needed:

    OTHER_SWIFT_FLAGS='-disable-sandbox -Xcc -fmodules-cache-path=.build/DerivedData/clang-module-cache'

## 3. Build and test lanes

CI:

    scripts/ci.sh

It builds StrengthWatch on Apple Watch Ultra 4 (falling back to the first available Apple Watch),
builds StrengthApp (including the embedded Watch/StrengthWatch.app), and runs StrengthAppTests on
the iPhone 18 Pro simulator. Override the destinations with DESTINATION or WATCH_DESTINATION; the
CI workflow selects iPhone 18 Pro when present and otherwise falls back to the first available
iPhone. It refuses to run if LiveConfig.swift is filled. UI tests are excluded because they need
a live server and pairing data.

CI also enforces the AppModel structure budget from the portfolio A1c decomposition (#22):
`scripts/check-appmodel-budget.sh` pins comment/blank-free code lines, `@Published`
declarations and `func` declarations, rejects `extension AppModel` outside
`StrengthApp/Core/AppModel.swift`, rejects `objectWillChange.send()` calls anywhere in the
repository, and reports
`.shared` references without gating on them. `scripts/test-appmodel-budget.sh` self-tests the
comment/string-aware counting. Lower the budget constants in the same change that shrinks the
file; never raise them.

CI also enforces the Swift 6 language-mode ratchet from #23: `scripts/check-swift6-invariants.sh`
fails unless every Xcode target sets `SWIFT_VERSION = 6.0` and every StrengthCore SwiftPM target
resolves to Swift 6. It also rejects `@preconcurrency`, `nonisolated(unsafe)`, and new
`@unchecked Sendable` declarations outside the script's reviewed allowlist, and
`scripts/test-swift6-invariants.sh` self-tests the guard. Retiring an unchecked conformance is
welcome (remove its allowlist entry too); adding one requires review and an allowlist edit.

Tests must never reach live HealthKit. A model built with the live
`PhoneHealthKitWorkoutWriter` asks for workout-write authorisation when a workout finishes; the
simulator shows a sheet nothing dismisses, the HealthKit client queue blocks, and every later
HealthKit call in the suite hangs with `xcodebuild` at 0% CPU and no failure line. `pairedModel`
injects `FakePhoneHealthKitWorkoutWriter` for that reason — keep a writer fake when you add a
model helper. If the suite stalls anyway, `sample` the test host before changing tests.

Focused unit run:

    xcodebuild test -project StrengthApp.xcodeproj -scheme StrengthApp \
      -destination 'platform=iOS Simulator,id=<simulator-id>' \
      -derivedDataPath .build/DerivedData -only-testing:StrengthAppTests \
      OTHER_SWIFT_FLAGS='-disable-sandbox -Xcc -fmodules-cache-path=.build/DerivedData/clang-module-cache'

Watch-only build:

    xcodebuild -project StrengthApp.xcodeproj -scheme StrengthWatch \
      -destination 'platform=watchOS Simulator,name=Apple Watch Ultra 4 (49mm)' \
      -derivedDataPath .build/DerivedData build

Install the watch app on a paired physical watch:

    ./scripts/install-watch.sh              # builds Release, then installs
    BUILD=0 ./scripts/install-watch.sh      # install the existing bundle (staleness checked)

Install whichever side is out of date:

    ./scripts/install-phone-and-watch.sh            # phone, watch, or both
    ./scripts/install-phone-and-watch.sh --force    # reinstall both
    ./scripts/install-phone-and-watch.sh --dry-run  # print the decision only

**Standard install (both apps).** From `StrengthApp/`, with the phone unlocked and nearby and the
watch on its charger, unlocked:

    ./scripts/install-phone-and-watch.sh

It builds Release through the same path as the single-side installers — scripted
`CFBundleVersion` and build stamps, `-allowProvisioningUpdates`, and the embedded watch-profile
preflight — and installs only the side whose identity changed. Do **not** install with an Xcode
Run: the project defaults produce build number 1 and stamp `dev`, a downgrade the phone's Watch app
ignores (see `docs/SIGNING.md`).

Verify after installing, in this order:

1. Phone Settings → Apple Watch: **Installed** Yes, **Reachable** Yes, **Watch build** `w…`, and
   a recent **Plan** push.
2. The watch app's own Settings → Build matches the same `w…` stamp.
3. Today → Server: route, last refresh and sync line look right.

**The Watch app cannot install a personal-team build.** It hands the bundle to the watch, which
refuses anything signed by a seven-day profile (`MIInstallerErrorDomain` 111, surfaced as
"Unable to Install … / Please try again later"), so "not installed" or a spinner returning to
Install is expected here and is not a version, registry or reachability problem. Install the
watch app with `scripts/install-watch.sh`: it is the only path that works on a personal team,
because `devicectl` requests the free-profile validation the Watch app does not. On a paid team
the Watch app does register the app, but only when the embedded phone bundle is **strictly
newer** than the wrist copy or the wrist has no copy; `docs/SIGNING.md` has the full rule.

The iPhone must be unlocked during a device-targeted build so Xcode can enable development
services. If it is locked, unlock it and retry; this is a device-availability issue, not a signing
failure.

The combined script records the installed iPhone commit in
`.build/installed-iphone.state` and reuses the watch content stamp written by
`install-watch.sh`. A dirty working tree always reinstalls the phone; a phone-only change does not
change the watch identity, so the watch is left alone. Use `--force` when the phone app was
uninstalled outside these scripts.

It builds the phone app and its embedded Watch/StrengthWatch.app, then pushes that bundle straight to the watch with devicectl. Use it when the Watch app's install does not reach the wrist: on a personal team it never can, and with a paid team the handoff also gives up quietly when the watch is asleep or off its charger. This prints the actual result. Override with WATCH_UDID, IPHONE_UDID or APP_PATH.

**A phone installed through `install-iphone.sh` does not gain a working Watch-app handoff.**
Reproduced on 2026-11-28, with the watch app fully uninstalled first so the version, arch,
provisioning and existing-install explanations could all be excluded: after a CoreDevice install
the iPhone's Watch app spins and returns to "Install" for the embedded watch app, with no error
on either side, while the same embedded `StrengthWatch.app` installs in seconds with
`xcrun devicectl device install app`. The cause found on 2026-12-09 is the free-profile refusal
above: the handoff is not something to repair on a personal team, and the wrist copy does not
need removing for it. Push the watch app with `scripts/install-watch.sh` and expect the Watch app
to keep listing it as not installed. An Xcode Run is still worth avoiding: it installs build number 1
/ stamp `dev`, a downgrade a paid-team registry ignores.

It refuses to install a bundle older than the watch sources (StrengthWatch, the watch-linked
StrengthCore and StrengthIntents sources, Package.swift, WatchInfo.plist, the project) unless
FORCE=1 is set: an install that silently pushed a stale bundle looks exactly like "the fix did not work".

It also skips a bundle whose watch content identity is already verified as installed (FORCE=1
overrides). Every actual install replaces the watch app, and a replacement clears its HealthKit
authorisation, so re-pushing unchanged content costs a re-grant for nothing. The watch bundle
carries a content stamp — a hash of the watch inputs, not the clock, so the same tree produces the
same bundle — which the watch's Settings screen shows and which the watch sends to the phone with
its status heartbeat. That answers "did the install actually reach the wrist?", which the iPhone's
Watch app handoff cannot: on a personal team it always refuses, and with a paid team it pushes
silently whenever the watch is reachable.

Both installers pass the same `CFBundleVersion` (`scripts/watch-build-number.sh`) to the app and its
embedded watch app: `1.<commits touching watch-relevant paths>`, excluding the explicit phone-only
files. The watch paths are StrengthWatch, the watch-linked StrengthCore and StrengthIntents sources,
Package.swift and the watch support files; StrengthIntelligence is iPhone-only and not counted.
The build-number default stays `1`, so a plain Xcode build is unchanged. The number moves only when
watch source or support files move; the whole Xcode project is deliberately excluded from the
counter, because it contains every target and an iPhone-only project edit must not bump the watch
build number.

The authoritative content identity is `scripts/watch-build-identity.sh`. It hashes the watch
sources, the watch-linked StrengthCore and StrengthIntents sources and package files,
`WatchInfo.plist`, the watch entitlements, the `StrengthWatch` target settings (parsed from
Xcode's trailing-comma JSON dialect; project-level watch settings included) and the build
configuration. StrengthIntelligence is iPhone-only and not a watch input. Release metadata
(`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` and the build stamps) is excluded, so a release
version bump never looks like watch content. It contains no commit id and no clock, so the same
watch inputs always produce the same `STRENGTH_WATCH_STAMP`; an iPhone-only change cannot move it.
The working tree is hashed directly, so a dirty watch edit changes the identity without a generic
`-dirty` suffix. The two iOS-only StrengthCore files excluded from both the identity and the
counter are listed in the script; keep the two lists in step when another iOS-only StrengthCore
file is added.

`CFBundleVersion` remains a monotonic compatibility field derived from `HEAD`; uncommitted watch
work is pushed with `install-watch.sh`, which needs no version delta. Stamping
`CFBundleVersion` from a build phase does not work here: `ProcessInfoPlistFile` runs after every
script phase and overwrites it, and rewriting the already-signed embedded copy invalidates it.

`install-watch.sh` no longer treats its local state file as proof of installation. Before skipping,
it calls `xcrun devicectl device info apps`, checks the installed bundle identifier and build
number (the marketing version is not part of the skip decision), and skips only when the build
matches and the recorded watch content stamp also matches. A missing app, a different build, a
failed query or an installed app with no reliable build identity installs rather than skipping;
`FORCE=1` still forces an install. The stamp deliberately ignores phone-only files (including the
iPhone-only StrengthIntelligence target) and version metadata, so a phone-only or version-only
rebuild can reuse the installed watch app instead of replacing it and clearing its HealthKit
authorisation. `scripts/test-watch-inputs.sh` checks the identity invariant (including iOS-only,
StrengthIntelligence, mixed and version-metadata commits), the installed-state parser and the build
counter; `scripts/ci.sh` runs it before either scheme is built.

Release versions: `MARKETING_VERSION` (CFBundleShortVersionString) is the release version, the same
on StrengthApp, StrengthWatch and StrengthWidgets, and equals the annotated `vX.Y` tag on main. It
is raised on development with `scripts/version.sh --bump X.Y` before the release merge;
`scripts/version.sh --check` runs in `scripts/ci.sh` and verifies the tag at HEAD. See
`docs/operations/RELEASING.md`. The build number above is separate and stays the scripted watch
value on device installs.

Device signing lapses about weekly: a personal team's development profiles last seven days. Before
a device build or install, run `scripts/signing-status.sh`; it names the failing gate (Xcode
account, certificate, keychain/session, lapsed profile) and the fix. See `docs/operations/SIGNING.md`.

Simulator smoke test (on demand, not a CI gate):

    ./scripts/watch-smoke.sh

It starts a disposable server, mints a watch credential, seeds the watch app through a Debug-only launch argument, and runs StrengthWatchUITests on a watch simulator: fetch → start → log → finish. Known rough edges: the test runner sometimes fails to attach, and a watch simulator booted outside Xcode can lose its network path; rerun before treating a failure as a product bug.

Release compile:

    xcodebuild -project StrengthApp.xcodeproj -scheme StrengthApp \
      -configuration Release -destination 'platform=iOS Simulator,id=<simulator-id>' \
      -derivedDataPath .build/DerivedData build CODE_SIGNING_ALLOWED=NO

**Warnings are defects.** Both schemes must build with zero compiler warnings. Confirm with a
clean build of each scheme, or rely on `scripts/ci.sh`, which passes
`SWIFT_TREAT_WARNINGS_AS_ERRORS=YES` and `GCC_TREAT_WARNINGS_AS_ERRORS=YES` to the watch build,
the app build and the test build. Fix the cause; never suppress it with `@preconcurrency`,
`-suppress-warnings` or an unused import added only to quiet a tool.

The single allowed notice is not a compiler warning: `appintentsmetadataprocessor` prints
"Metadata extraction skipped, no AppIntents.framework dependency found" for
`StrengthAppUITests` because that bundle links no AppIntents. It is expected (see
`private/quirks/app-intents.md`); do not link a framework the target does not use to hide it.

Run only the tests the change requires unless the owner asks for a full run. Do not repeat
the full suite to watch it. Live UI tests use docs/agent/AGENT-LIVE-TESTS.md.

## 4. Completion checks

1. The narrowest relevant unit/UI tests pass.
2. The app and the watch target build under the current minimums, the app contains
   Watch/StrengthWatch.app, and both schemes build with zero compiler warnings.
3. LiveConfig.swift is disabled and git status is clean.
4. UI changes are checked in portrait and landscape where relevant.
5. User-visible changes update README/USER-GUIDE or relevant contract docs.
6. Physical-only behaviour is not claimed from simulator evidence.

## 5. CI rules

.github/workflows/ios-ci.yml runs on pushes to main and release tags `v*`, PRs targeting main, and
manual dispatch. It selects Xcode 27.3 and calls scripts/ci.sh, which builds both schemes. Change the script, not the workflow. Keep the workflow trigger and documentation in sync.
`scripts/ci.sh` also runs `scripts/version.sh --check`, so on a tagged commit the tag must match
`MARKETING_VERSION`.

The script refuses a filled LiveConfig.swift. A filled config carries a server address and a one-use pairing code.

## 6. Build/test quirks

Standing owner rule: anything that surprises you and costs a retry gets a dated row in the
matching `private/quirks/` topic file in the same turn. Read the index
(`private/BUILD-TEST-QUIRKS.md`) and the topic file for the run before a build/test run.

- Append, do not rewrite. A superseding fix gets a new row.
- It may name local paths/ports/simulators but never pairing codes, tokens, real server
  addresses, live DB paths or personal training data.
- Durable fixes are promoted into README.md; the raw row stays private.
- The rule covers Python and iOS loops, including optional test layers.

## 7. Documentation

- README.md — build/test/architecture.
- USER-GUIDE.md — owner-facing iPhone use.
- DEVICE-ACCEPTANCE.md — index of physical acceptance records under `docs/acceptance/device/`.
- WATCH-ACCEPTANCE.md — index of owner-run watch acceptance records under `docs/acceptance/watch/`.
- docs/README.md — client documentation index and repository ownership.
- https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md — phased client plan, invariants and rollback gates.
- docs/agent/AGENT-LIVE-TESTS.md — disposable live server/UI acceptance.
- docs/agent/AGENT-CONTRACTS.md — server authority and additive client/server changes.

Put client-owned documents in this repository and link to server contracts rather than copying them. The portfolio placement policy is
[`docs/DOCUMENTATION.md`](https://github.com/georgesdib/strength-app/blob/main/docs/DOCUMENTATION.md).
Do not duplicate live-test secrets or real server values in tracked files.

## 8. Reporting

Report only:
- task and changed files;
- decisions/assumptions;
- test status, including whether the run was focused/full/live;
- open risks, especially anything not physically validated;
- next action.
