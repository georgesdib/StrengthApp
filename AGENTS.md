# AGENTS.md — StrengthApp (iOS client)

Lean entry point for agents editing the native iPhone client. Read the canonical portfolio shared-doc index at https://github.com/georgesdib/strength-app/blob/main/docs/README.md first (a sibling workspace checkout is not assumed), then the topic document for the task:

- `docs/README.md` — client documentation index and repository ownership.
- `docs/agent/AGENT-WORKFLOWS.md` — build, test, CI, toolchain, branch and completion procedure.
- `docs/agent/AGENT-LIVE-TESTS.md` — disposable-server live UI setup and cleanup.
- `docs/agent/AGENT-CONTRACTS.md` — API authority and client/server contract rules.
- https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md — phased client plan, architecture invariants and rollback gates.

Client documentation lives on the shelves listed in `docs/README.md` (agent, plans, technical, operations, acceptance). Put a new document in its shelf directory; `scripts/check-docs-taxonomy.sh`, run by `scripts/ci.sh`, fails on a stray `docs/*.md` other than the index and the `IOS-CLIENT-PLAN.md` pointer.

`README.md` remains the project overview and build recipe. Client build/test/UI/live-test and device-acceptance docs stay here. Shared phase plans and server/client contracts are canonical in the portfolio docs; server API/data-model implementation docs stay in the sibling strength-training-app repository. Do not duplicate shared plans or contracts.

## Branch

- Development happens on development, not main.
- main is integration-only; merge development into main with a merge commit, never squash.
- Do not merge or push an integration branch without the owner's explicit instruction.

Output discipline and high-risk approval rules are in the canonical portfolio `AGENTS.md`: https://github.com/georgesdib/strength-app/blob/main/AGENTS.md .

## Contract authority

The server is authoritative for training policy, prescriptions, loads, sets, progression and
scoring. The client displays and records; it must not invent plan content or compute training decisions. Contract changes are additive unless an explicit migration is agreed. See `docs/agent/AGENT-CONTRACTS.md`.

## Guardrails

- Never commit a filled `StrengthAppUITests/LiveConfig.swift`; restore it after a live run.
- Never read, commit or transmit `private/`, `data/`, real training exports, health data, tokens or pairing codes.
- Record every build/test surprise that costs a retry in the matching file under `private/quirks/` in the same turn; read `private/BUILD-TEST-QUIRKS.md` plus the topic file for the run before an iOS build/test run.
- Keep notification/live behaviour honest: simulator success is not physical-device proof.
- Do not add a Watch app or change scientific training rules without explicit approval.
- iPhone-only intelligence (chat, narratives, nudges, model estimates, weekly review and the
  Critique Workout facts/generators) lives in the `StrengthIntelligence` SwiftPM target, which
  only the app links. Do not add it back to `StrengthCore`, which watchOS and the widgets also
  compile.
- Questions about which model/prompt produces client-generated text (Today summary, daily
  reminder, review nudges) are answered and maintained in `docs/technical/FAQ.md`. Add or
  update the entry there in the same change as the answer.

## Build warnings

- **Zero compiler warnings.** A build of `StrengthApp` or `StrengthWatch` that prints a
  `warning:` from our Swift/C sources is a failing build. Fix the cause; never suppress it
  (`@preconcurrency`, `-suppress-warnings`, `SWIFT_TREAT_WARNINGS_AS_ERRORS=NO`, or an unused
  import added only to silence a tool).
- Verify with a clean build of both schemes. `scripts/ci.sh` compiles with
  `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES` and `GCC_TREAT_WARNINGS_AS_ERRORS=YES`, so a new warning
  fails CI.
- One known **non-compiler** notice is allowed: Xcode's `appintentsmetadataprocessor` prints
  "Metadata extraction skipped, no AppIntents.framework dependency found" for the
  `StrengthAppUITests` bundle. It is tool output because the UI-test bundle links no AppIntents;
  do not link a framework the target does not use, or add a fake import, to hide it.

## Definition of done — short form

1. Narrowest relevant tests pass.
2. Both schemes build with zero compiler warnings (see Build warnings).
3. scripts/ci.sh stays the single CI entry point; LiveConfig remains disabled.
4. UI changes are checked in portrait and landscape where relevant.
5. Documentation is updated for user-visible behaviour.
6. Report only task, files, decisions, test status, risks and next action.

Detailed commands and CI rules are in docs/agent/AGENT-WORKFLOWS.md. Live-test setup is in
`docs/agent/AGENT-LIVE-TESTS.md`.


## Shared documentation changes

Do not maintain shared plan/contract copies in this repository. Read and update the portfolio canonical plan/contract when client implementation affects cross-repository requirements; retain client-specific UI/build/test and device acceptance documentation here. Commit client implementation changes on the iOS task branch and shared docs changes in the portfolio repository branch. Update local references and do not update portfolio submodule pointers unless explicitly requested.
