# Releasing and versioning

**Status:** policy adopted 2026-12-19 (#24). Latest release tag: `v2.2` (2026-12-18).
`MARKETING_VERSION` on `development` is `2.2`; release prep raises it to the next `X.Y`.

`scripts/version.sh --check` runs in `scripts/ci.sh`; `scripts/test-version.sh` covers the
script.

## Version fields

| Field | Value | Set by | Purpose |
|---|---|---|---|
| `MARKETING_VERSION` (`CFBundleShortVersionString`) | `X.Y` | `project.xcproj`, bumped with `scripts/version.sh --bump X.Y` | User-visible release version; equals the release tag without `v` |
| `CURRENT_PROJECT_VERSION` (`CFBundleVersion`) | `1` default; `1.<n>` on device builds | `project.xcproj`; overridden by the installers | Monotonic compatibility/build field; never the release version |
| `STRENGTH_BUILD_STAMP` (phone) | UTC time + commit + optional `-dirty` | `scripts/install-iphone.sh` | Identifies the installed phone build |
| `STRENGTH_WATCH_STAMP` (watch) | `w<content hash>` | `scripts/watch-build-identity.sh` | Identifies the installed watch content |

- **Marketing version.** `MARKETING_VERSION` is the same on `StrengthApp`, `StrengthWatch` and
  `StrengthWidgets`. It is the release version: tag `v2.2` means `MARKETING_VERSION = 2.2`. It is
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

## Version scheme and tags

- Tags use `vMAJOR.MINOR` (`v2.2`, next `v2.3`). `scripts/version.sh --check` rejects any other
  `v*` tag format.
- A release tag is an annotated tag on the `main` merge commit that integrates `development`.
  Message: `StrengthApp vX.Y — iPhone and watchOS client`.
- Do not move, delete, re-point or re-create a release tag, and do not force-push `main`.
- `v1.0`, `v1.1`, `v1.2`, `v2.0` and `v2.2` predate this policy; those commits still carry
  `MARKETING_VERSION = 1.0` and stay untouched. The policy applies from the next release.
- Tags are the release record. There are no GitHub Release assets or uploaded signed builds; the
  tag and the CI run on it are the record, and device builds are local and personal-team signed.

## Prepare and publish a release

Start from a clean `development` synced with origin. Merging `development` into `main` and
pushing `main`/tags requires the owner's explicit instruction.

1. Update status or notes text that should ship with the release.
2. Raise the version on `development` with `./scripts/version.sh --bump X.Y`. This edits only
   `MARKETING_VERSION` on the three bundle targets. It refuses a dirty tree, a branch other than
   `development`, a tagged `HEAD`, a non-`X.Y` value, or a value that does not move forwards.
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
7. CI runs on the `main` push and on the tag push. On a tagged commit, `--check` fails if
   `MARKETING_VERSION` and the tag disagree.

`development` keeps the bumped version; commits after the release report `X.Y` until the next
release prep raises it.

## CI checks

`.github/workflows/ios-ci.yml` runs on pushes to `main` and release tags `v*`, pull requests
targeting `main`, and manual dispatch. Checkout uses full history and tags so the tag check can
see them. `scripts/ci.sh` runs `scripts/version.sh --check`, `scripts/test-version.sh` and
`scripts/test-watch-inputs.sh` before the builds.

## History

- Before 2026-12-19, `MARKETING_VERSION` was `1.0` on every commit while tags reached `v2.2`, and
  installed builds reported `1.0 (1.<watch build>)`.
- On 2026-12-19 `scripts/watch-build-identity.sh` was corrected to parse Xcode's JSON dialect
  (trailing commas) instead of silently hashing `missing-or-invalid`, and to exclude release
  version metadata. The content identity digest changes once at adoption: the next watch install
  replaces the watch app and asks for HealthKit authorisation once.
