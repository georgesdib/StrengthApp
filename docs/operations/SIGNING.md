# Development signing and the weekly renewal

A personal team issues **seven-day** development profiles: the phone app, the embedded watch app
and the widget extension each get their own. Signing therefore lapses about once a week. Nothing in
the project is wrong and no signing setting needs changing — a device build that runs with
`-allowProvisioningUpdates` reissues a lapsed or missing profile from the portal **while Xcode is
signed in**.

Version numbers and release tags are documented in [RELEASING.md](RELEASING.md).

## First response

Run the status script before debugging anything else:

```bash
scripts/signing-status.sh
```

It reports each gate and a verdict:

```
session:  Aqua
account:  signed in (1 Apple ID)
identity: Apple Development: … (XXXXXXXXXX)
keychain: usable
profiles:
  valid*   2026-12-02 06:39 (1d 10h left) …StrengthApp.widgets
  valid    2026-12-07 19:42 (6d 23h left) …StrengthApp
  (* expires within 48h)
renewal:  automatic while Xcode stays signed in

verdict:  READY
```

`NOT READY` lists the exact fix. The gates:

| Gate | Symptom | Fix |
|---|---|---|
| Xcode account | `No Accounts: Add a new account in Accounts settings` | **Xcode → Settings → Accounts → + → Apple ID**; sign in, finish 2FA. |
| Signing certificate | no "Apple Development" identity | **Xcode → Settings → Accounts → Manage Certificates… → + → Apple Development**. |
| Login keychain / session | `errSecInternalComponent`, `CSSMERR_CSP_NO_USER_INTERACTION` | Unlock the login keychain and run the build from **Terminal.app**; approve the key prompt with **Always Allow**. A background launchd/agent session cannot show that prompt. |
| Lapsed profile | `No profiles for '…StrengthApp' … were found` | With the account signed in, re-run the installer; it passes `-allowProvisioningUpdates`. |

## What renews profiles, and when

`scripts/install-iphone.sh` and `scripts/install-watch.sh` build with `-allowProvisioningUpdates`
and print the expiry of every profile they carry. When the nearest embedded profile is within
`PROFILE_RESIGN_HOURS` (default 48) they rebuild from clean so signing actually runs rather than
being skipped as up to date. Xcode reuses a profile that is still valid; a renewed date arrives
once the old one lapses or is pruned. The scripts say so when the date has not moved.

## Failure signatures

- **`No profiles for '…' were found`** — the profile lapsed and was pruned. Re-run with the
  account signed in.
- **`No Accounts`** — Xcode has no Apple ID, so it cannot issue anything.
- **`errSecInternalComponent` / `CSSMERR_CSP_NO_USER_INTERACTION`** — codesign cannot use the
  signing key: the keychain is locked, or the process runs in a session that cannot prompt.
- **`Unable to find a destination matching … id:…`** — that id is not an Xcode destination id.
  The installers resolve the hardware UDID; a hand-written command must use it too.

## Repairing the companion link

**On a personal team this path cannot work.** The watch validates the bundle without the
free-profile allowance that Xcode and `devicectl` request
(`allowingFreeProfileValidation: NO`), so `installd` refuses anything authorised by a seven-day
profile, whatever its version:

    IXUserPresentableErrorDomain Code=1 "Unable to Install “Strength”"
    NSLocalizedFailureReason=Please try again later.
    MIInstallerErrorDomain Code=111 "…is authorized by a free provisioning profile, but apps
    validated by those are not allowed to be installed from this source."

The phone records that under process `appconduitd` once the upload completes (observed
2026-12-09). "Please try again later" is misleading: the refusal is a policy decision, and
retrying cannot succeed. On a personal team, put the watch app on the wrist with
`scripts/install-watch.sh` instead — `devicectl` allows free-profile validation — and accept that
the Watch app then shows it as not installed.

Everything below applies only with a paid Apple Developer Program membership.

The iPhone's Watch app — not `devicectl` — is what registers the watch app. It installs or updates
it only when the watch app embedded in the **installed phone bundle** is strictly newer than the
one on the wrist, or when the wrist has no copy. Two things break that:

- `install-watch.sh` pushes the app straight to the watch with `devicectl`, which bypasses the
  registry. The app runs, but the Watch app says "not installed" and never offers an update.
- An Xcode Run builds with the project defaults (`CFBundleVersion` 1, stamp `dev`). That is a
  downgrade the registry ignores, and it replaces the scripted build on the wrist.

Install both apps with the combined script — phone unlocked and nearby, watch on its charger,
unlocked:

    ./scripts/install-phone-and-watch.sh

It builds Release with the scripted build number and stamps, checks the embedded profiles, and
installs only the side whose identity changed. Afterwards check, in order: phone Settings →
Apple Watch (Installed Yes, Reachable Yes, Watch build `w…`, recent Plan push); the watch app's
Settings → Build for the same stamp; Today → Server for the route, last refresh and sync line.

See what is actually on the wrist without building anything:

    BUILD=0 DRY_RUN=1 ./scripts/install-watch.sh

It asks CoreDevice what is installed, prints the bundle, build and stamp, and stops before any
install. For the Watch app to offer an update the version must be strictly newer;
`1.196 == 1.196` leaves the Watch app with nothing to install, even though the phone carries the
right bundle.

Repair, in order (paid team only):

1. If the phone is behind the watch (`phone < watch`, the Xcode-Run symptom), install the scripted
   build: `scripts/install-iphone.sh`.
2. If there is no delta, remove the wrist copy so the companion performs a first install:
   `./scripts/install-watch.sh --uninstall`, then tap **Install** in the Watch app.
3. With a delta, open the Watch app and install/update Strength.
4. Keep the watch on the charger, unlocked, near the phone, with the phone unlocked — the handoff
   silently gives up otherwise.

On a personal team steps 2–4 cannot work: the Watch app rejects the install whatever its version,
and no amount of retrying changes that. `scripts/install-watch.sh` is then the only way onto the
wrist; when watch content changed it replaces the app, so the watch asks for HealthKit authorisation
again (an already-installed matching content stamp is skipped).

After the install the phone's Settings shows `Watch build: w…` (not `dev`) and the watch app
reports the same build. Removing the wrist copy can clear its stored credential; the phone re-sends
it when WatchConnectivity next activates, otherwise re-pair the watch.

Never install the watch app with an Xcode Run: the scripts are the only path that stamps the
monotonic build number and the real build identity.

## Automation

A build launched by an agent, daemon or background launchd session signs only when no keychain
prompt is needed, which cannot be guaranteed. For an unattended run, execute the installer in the
logged-in GUI session — for example a one-shot `RunAtLoad` LaunchAgent bootstrapped into
`gui/$(id -u)` — or from Terminal.app. `launchctl asuser` needs root, and `sudo` in a background
session cannot prompt for its password.

## Keeping the week from being lost

- Stay signed in to Xcode; the account is what makes renewal possible at all.
- Run `scripts/signing-status.sh` before a device run when signing is near expiry.
- A simulator build needs no profile, so it is not a signing test.
- The widget and watch profiles lapse independently of the app's; the status script lists all
  three and marks the nearest one.
