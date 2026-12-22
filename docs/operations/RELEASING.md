# Releasing and versioning

**Status:** policy adopted 2026-12-19 (#24). Latest release tag: `v2.3` (2026-12-22).
`MARKETING_VERSION` on `development` is `2.3`; release prep raises it to the next `X.Y`.

`scripts/version.sh --check` runs in `scripts/ci.sh`; `scripts/test-version.sh` covers the
script. Release tags are annotated `vX.Y` tags on `main`; `--check` enforces the annotated form
and, when a `main` ref is present, that the tagged commit is on `main`.

## Version fields

| Field | Value | Set by | Purpose |
|---|---|---|---|
| `MARKETING_VERSION` (`CFBundleShortVersionString`) | `X.Y` | `project.xcproj`, bumped with `scripts/version.sh --bump X.Y` | User-visible release version; equals the release tag without `v` |
| `CURRENT_PROJECT_VERSION` (`CFBundleVersion`) | `1` default; `1.<n>` on device builds | `project.xcproj`; overridden by the installers | Monotonic compatibility/build field; never the release version |
| `STRENGTH_BUILD_STAMP` (phone) | UTC time + commit + optional `-dirty` | `scripts/install-iphone.sh` | Identifies the installed phone build |
| `STRENGTH_WATCH_STAMP` (watch) | `w<content hash>` | `scripts/watch-build-identity.sh` | Identifies the installed watch content |

- **Marketing version.** `MARKETING_VERSION` is the same on `StrengthApp`, `StrengthWatch`,
  `StrengthWidgets` and `StrengthWatchWidgets`. It is the release version: tag `v2.2` means
  `MARKETING_VERSION = 2.2`. It is
  shown in Settings -> App version and in the diagnostics summary.
- **Build number.** The project default stays `1`. `scripts/install-iphone.sh` and
  `scripts/install-watch.sh` pass `1.<commits touching watch paths>` from
  `scripts/watch-build-number.sh`, so the phone and the embedded watch agree and the number only
  moves when watch inputs move. A release or phone-only change must not bump it; never lower it.
  At adoption it was `1.241`.
- **Version metadata is not watch content.** `scripts/watch-build-identity.sh` hashes the watch
  target settings but excludes `MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` and the build
  stamps. `scripts/install-watch.sh` skips on the installed build number and the recorded content
  identity, not the marketing version, so a version-only bump does not replace the watch app and
  clear its HealthKit authorisation. The wrist copy shows its build stamp; its marketing version
  catches up at the next watch-content install.
- **Watch inputs.** Only `StrengthWatch`, the watch-linked `StrengthCore` and `StrengthIntents`
  sources, `StrengthCore/Package.swift`/`Package.resolved`, `Support/WatchInfo.plist` and the watch
  entitlements are watch inputs. `StrengthIntelligence` is iPhone-only and never part of the watch
  identity, build counter or staleness scan; the two iOS-only `StrengthCore` files listed in the
  scripts are excluded from the identity and counter for the same reason.

## Version scheme and tags

- Tags use `vMAJOR.MINOR` (`v2.3`, next `v2.4`). `scripts/version.sh --check` rejects any other
  `v*` tag format.
- A release tag is an annotated tag on the `main` merge commit that integrates `development`.
  Message: `StrengthApp vX.Y — iPhone and watchOS client`. `--check` rejects a lightweight tag and
  a tag whose commit is not on `main` when a `main` ref is available; it also refuses a shallow
  clone so a missing tag cannot pass silently.
- Do not move, delete, re-point or re-create a release tag, and do not force-push `main`.
- `v1.0`, `v1.1`, `v1.2`, `v2.0` and `v2.2` predate this policy; those commits still carry
  `MARKETING_VERSION = 1.0` and stay untouched. The policy applies from the next release.
- Tags are the release record. There are no GitHub Release assets or uploaded signed builds; the
  tag and the CI run on it are the record, and device builds are local and personal-team signed.

## Prepare and publish a release

Start from a clean `development` synced with origin. Merging `development` into `main` and
pushing `main`/tags requires the owner's explicit instruction.

1. Raise the version on `development` with `./scripts/version.sh --bump X.Y`. This edits only
   `MARKETING_VERSION` on the three bundle targets. It refuses a dirty tree, a branch other than
   `development`, a tagged `HEAD`, a malformed existing tag, a value at or below the current
   version or any existing release tag, and a non-`X.Y` value.
2. Update the release text that should ship: the current-version references in `README.md` and
   this file (Status and History), any changed status/notes, and any shared-plan record if a phase
   closed.
3. Run the full local gate: `./scripts/ci.sh`. It runs `scripts/version.sh --check`,
   `scripts/test-version.sh`, `scripts/test-watch-inputs.sh`, builds both schemes with warnings as
   errors and runs `StrengthAppTests`.
4. Review and commit the release-prep change on `development` (for example
   `release: StrengthApp vX.Y`), then `git push origin development`.
5. Merge into `main` with a merge commit, then tag and verify before pushing:

       git switch main
       git pull --ff-only
       git merge --no-ff development -m "Merge development into main for vX.Y"
       git tag -a vX.Y -m "StrengthApp vX.Y — iPhone and watchOS client"
       ./scripts/version.sh --check

6. Push `main` and the tag: `git push origin main vX.Y`.
7. Additional pushes to `development` keep the bumped version; commits after the release report
   `X.Y` until the next release prep raises it.

## CI checks

`.github/workflows/ios-ci.yml` runs on pushes to `main` and release tags `v*`, pull requests
targeting `main`, and manual dispatch. Checkout uses full history and tags (`fetch-depth: 0`) so
the tag check can see them. `scripts/ci.sh` runs `scripts/version.sh --check`,
`scripts/test-version.sh` and `scripts/test-watch-inputs.sh` before the builds. On a tagged
commit, `--check` fails if the tag is lightweight, not on `main`, or disagrees with
`MARKETING_VERSION`.

## History

- Before 2026-12-19, `MARKETING_VERSION` was `1.0` on every commit while tags reached `v2.2`, and
  installed builds reported `1.0 (1.<watch build>)`.
- On 2026-12-19 `scripts/watch-build-identity.sh` was corrected to parse Xcode's JSON dialect
  (trailing commas) instead of silently hashing `missing-or-invalid`, to exclude release version
  metadata, and to hash only the watch-linked `StrengthCore` and `StrengthIntents` modules. The
  two stale `StrengthCore/.../Intelligence/TodaySummary*.swift` exclusions were removed (those
  files moved to the iPhone-only `StrengthIntelligence` target). `scripts/watch-build-number.sh`
  narrowed to the same watch paths and kept its fixed offset at `2` so the counter stays
  `1.241` for this commit; a phone-only `StrengthIntelligence` commit no longer moves it.
- The watch content identity digest changes once at adoption (`w37f644591c27` ->
  `w580c3851bae1`); the next watch install replaces the app and asks for HealthKit authorisation
  once.
