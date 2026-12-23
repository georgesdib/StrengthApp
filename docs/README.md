# StrengthApp documentation index

Entry point for the native iPhone client repository. The server remains authoritative for
training policy, prescriptions, loads, sets and scoring; client docs describe how the
app presents and records that authority.

## Shelves

| Shelf | Directory | Question it answers |
|---|---|---|
| User guides | `../USER-GUIDE.md`, `../DEVICE-ACCEPTANCE.md`, `../WATCH-ACCEPTANCE.md` | How do I use the app, pair it and run an acceptance pass? |
| Technical | `technical/` | How does the client work? |
| Operations | `operations/` | How do I sign, build and ship it? |
| Plans and follow-ups | `plans/` | What is planned or gated? |
| Historical work | `acceptance/` | What was verified on real devices, and when? |
| Agent instructions | `agent/`, [`AGENTS.md`](../AGENTS.md) | How should an agent work here? |

Shared plans and contracts stay canonical in the portfolio repository; the client keeps
implementation detail and acceptance evidence. Do not duplicate a shared plan here.

A new document goes in its shelf directory. [`scripts/check-docs-taxonomy.sh`](../scripts/check-docs-taxonomy.sh)
(run by `scripts/ci.sh`) fails on a `docs/*.md` outside a shelf; only this index and the
`IOS-CLIENT-PLAN.md` compatibility pointer may sit at the root.

## Start here

- [README.md](../README.md) — project overview, requirements, build recipe and screens.
- [USER-GUIDE.md](../USER-GUIDE.md) — owner-facing pairing, workout, HealthKit and troubleshooting guide.
- [DEVICE-ACCEPTANCE.md](../DEVICE-ACCEPTANCE.md) — index of physical iPhone acceptance records,
  split by phase under [`acceptance/device/`](acceptance/device/).
- [WATCH-ACCEPTANCE.md](../WATCH-ACCEPTANCE.md) — index of owner-run watch acceptance records
  (6.2b–6.7) under [`acceptance/watch/`](acceptance/watch/); the 6.7 record is owner-confirmed
  2026-11-14 (W1–W12 and R).
- `acceptance/` — per-record files linked from those two indexes; read only the relevant record.

## Technical

- [FAQ.md](technical/FAQ.md) — which model writes Today and reminder text, the exact prompts,
  how the model and fallback are chosen, and how the server's review nudge and coaching cue
  are determined. Add new answers of this kind there.
- [HEALTHKIT.md](technical/HEALTHKIT.md) — what the phone and watch read from and write to HealthKit
  today, the exactly-once workout save rule and the privacy limits (denied read is indistinguishable
  from no data) that constrain every future import. Read it before changing any HealthKit code.
- [OFFLINE-EXECUTION.md](technical/OFFLINE-EXECUTION.md) — what C1/C2 changed in the app, the
  plan-only watch cache, the ledger, merge rules, the follow-up findings and the WP5
  fault-injection harness.
- [APPMODEL-COORDINATORS.md](technical/APPMODEL-COORDINATORS.md) — the A1c decision record for
  coordinator-owned state, offline capture-store ownership, view observation and Swift 6 isolation
  (issues #22, #26, #29 and #30).
- [WATCH-GATEWAY.md](technical/WATCH-GATEWAY.md) — WP8 relay envelope, direct-first fallback,
  identity, idempotency and waiting states.
- [SIRI-EVALUATIONS.md](technical/SIRI-EVALUATIONS.md) — the INT-9 case matrix: read-only, write,
  9b-2 and 9c cases with their fixtures and pass criteria. The UI-test target compiles in simulator
  CI; the read-only suite now runs on the physical iPhone (canonical gate 6/6 on 2026-12-05) and the
  manual and Siri-spoken matrices are owner-confirmed. See
  [17-int-9-siri-ai.md](acceptance/device/17-int-9-siri-ai.md).

## Plans and follow-ups

- [iOS client plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/IOS-CLIENT-PLAN.md)
  — phased iPhone implementation plan, architecture invariants, rollback gates and completion
  records. Canonical copy lives in the portfolio; [`IOS-CLIENT-PLAN.md`](IOS-CLIENT-PLAN.md) here is a
  compatibility pointer.
- [Training Intelligence plan](https://github.com/georgesdib/strength-app/blob/main/docs/plans/TRAINING-INTELLIGENCE.md)
  — the delivered cross-repository plan for the read-only intelligence capability layer, the standalone
  MCP server and the native Apple adapters. Delivered 2026-11-15: read-only Siri/Shortcuts intents,
  workout automation (Shortcuts and HomeKit scenes), the Action button, watch Siri and the Shortcuts
  start/finish pair. INT-9 (the Siri AI Developer Preview adoption pass) has an implementation plan
  drafted 2026-11-29 in [`SIRI-AI-27.3-PLAN.md`](plans/SIRI-AI-27.3-PLAN.md); Xcode 27.3/iOS 27.3
  simulator CI passed on 2026-12-04 and the owner accepted portfolio ADR-INT-024. Siri is implemented
  and device-accepted (owner-confirmed 2026-12-05), the watchOS 27.3 uplift is applied and installed,
  and INT-9 is closed on `development`. PCC (INT-4c) was withdrawn on 2026-11-24; the app has no
  Private Cloud path.
- [Siri AI 27.3 implementation plan](plans/SIRI-AI-27.3-PLAN.md) — accepted client build, write-intent,
  skills, Spotlight, evaluation and device-acceptance plan for INT-9 (closed 2026-12-05).
  The canonical scope and gates are in the portfolio Training Intelligence plan; this file owns the
  client implementation detail.
- [Swift 6 migration plan](plans/SWIFT-6-MIGRATION.md) — A1d spike findings and completed migration (2026-12-19): per-target diagnostic counts, concurrency boundaries and follow-ups now that every target uses Swift 6 language mode (issue #23).
- [Model estimates](plans/MODEL-ESTIMATES.md) — Phase 0 (INT-14) client plan for the labelled,
  never-applied model-estimate channel: shape, display rules, surfaces, tests and privacy. The
  server/web half and the decision are in the portfolio plan and ADR-INT-025.
- [Watch 6.3 execution-lifecycle slice plan](plans/WATCH-6.3-PLAN.md) — client-side slices, files and
  tests for Phase 6.3; the contract above stays authoritative.
- [Watch 6.6 active-session plan](plans/WATCH-6.6-PLAN.md) — client-side destinations, refresh/reconnect,
  ownership corrections and acceptance pointers; the contract above stays authoritative.
- [Cardio stage plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/CARDIO-STAGE.md)
  — proposed cross-repository plan for HealthKit workout ingestion, canonical backend cardio data and
  cardiovascular monitoring. Nothing is implemented: C0 is a local data audit and C1–C7 are gated on its
  decision record. The wider HealthKit read authorisation, historical backfill, reconciliation queue and
  cardio dashboards it describes are **not** current client behaviour.
- [Training Intelligence contract](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/TRAINING-INTELLIGENCE-CONTRACT.md)
  — response envelope, MCP tool/resource catalogue and the native iOS adapter rules (five-tool cap,
  no Swift calculation).
- Shared server/client phase contracts are canonical in the portfolio
  [`docs/contracts/`](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/README.md)
  directory: [Phase 1](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-PHASE-1-CONTRACT.md),
  [Phase 2](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-PHASE-2-CONTRACT.md),
  [Phase 3A](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-PHASE-3A-CONTRACT.md),
  [Phase 4](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-PHASE-4-CONTRACT.md),
  [R7](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-R7-CONTRACT.md),
  [R8](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-R8-CONTRACT.md),
  [watchOS Phase 6](https://github.com/georgesdib/strength-app/blob/main/docs/contracts/IOS-WATCH-CONTRACT.md).
  The server API contract is
  [`strength-training-app/docs/API.md`](https://github.com/georgesdib/strength-training-app/blob/development/docs/technical/reference/API.md).

## Operations

- [RELEASING.md](operations/RELEASING.md) — version fields, the `vX.Y` release tag rule and the
  release procedure.
- [SIGNING.md](operations/SIGNING.md) — development signing, the weekly renewal and the exact fix for
  lapsed or broken signing.
- [AGENT-WORKFLOWS.md](agent/AGENT-WORKFLOWS.md) — build, test, CI, toolchain and completion procedure.
- [AGENT-LIVE-TESTS.md](agent/AGENT-LIVE-TESTS.md) — disposable-server live UI setup and cleanup.
- [AGENT-CONTRACTS.md](agent/AGENT-CONTRACTS.md) — API authority and additive client/server contract rules.

## Historical work

- [DEVICE-ACCEPTANCE.md](../DEVICE-ACCEPTANCE.md) and [WATCH-ACCEPTANCE.md](../WATCH-ACCEPTANCE.md) —
  indexes of dated, per-device acceptance records under [`acceptance/`](acceptance/). Treat a record
  as evidence of what was verified on that date, not as current guidance.

## Repository ownership

- Shared phase plans and server/client contracts → [portfolio canonical docs](https://github.com/georgesdib/strength-app/blob/main/docs/README.md).
- Client UI/UX implementation, iPhone user guide, device acceptance, client build/test/live-test guidance → this repository.
- Server API/data-model implementation, schema/migrations, server web UI and backend operations → sibling `strength-training-app` repository.
- Portfolio routing and documentation policy → [portfolio ownership rules](https://github.com/georgesdib/strength-app/blob/main/docs/DOCUMENTATION.md).

When adding a document, pick its shelf, put it in the repository that owns the subject and link
across repositories with absolute GitHub URLs.
