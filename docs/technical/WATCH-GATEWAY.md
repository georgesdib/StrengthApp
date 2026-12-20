# Watch phone gateway (WP8)

> **Superseded 2026-11-23.** Execution writes are now phone-committed: the watch sends start, sets,
> corrections, removals, form, telemetry and finish to the phone, which commits with its own
> credential. The watch token is read-only for execution. This document remains the historical WP8
> record of the relay envelope and its failure handling.

> **Follow-up 2026-12-17.** Execution operations also travel by durable, acknowledged
> WatchConnectivity handoff when both apps advertise it (WP1/WP2 of the
> [offline execution reliability plan](https://github.com/georgesdib/strength-app/blob/development/docs/plans/OFFLINE-EXECUTION-RELIABILITY.md)).
> The live relay documented here remains the fast path and the mixed-pair fallback; the durable path
> is described in [OFFLINE-EXECUTION.md](OFFLINE-EXECUTION.md#durable-watch-handoff-and-phone-receiver-2026-12-17-wp1wp2).
> WP4 extends the same path to watch corrections, removals, online start and abandon (D-R8); the
> relay also carries update-set and remove-set for a new phone whose capability advertisement has
> not arrived yet. An older phone that cannot receive those handoff operations leaves them queued
> on the watch until it is updated.

> **Follow-up 2026-12-19 (issue #15).** The live relay is authorised against the current live,
> non-revoked watch link and its device id, the relayed bootstrap uses the phone's pinned Home
> session instead of a watch-supplied origin and token, and execution writes from a new watch no
> longer carry the watch token. A revoked watch stops sending on both channels, and held watch
> work left in the phone's outbox is quarantined. The paragraphs below describe the current
> behaviour; the original WP8 protocol is otherwise unchanged.

The watch normally talks to the Home Server directly for reads. When an execution write is made on
the watch, an active, reachable iPhone commits it over WatchConnectivity; the watch token is not
used for that write.

## Protocol

Watch → phone:

```json
{
  "kind": "relay",
  "request": {
    "requestId": "uuid",
    "operation": "bootstrap|start|addSet|executionEvents|finish|abandon|rateForm",
    "baseURL": "http://home.local:8000",
    "token": "empty on writes; legacy bootstrap may carry the watch token",
    "deviceID": "watch device id",
    "workoutId": "optional",
    "issuedPlanId": "optional",
    "idempotencyKey": "original operation id",
    "payload": "base64 JSON request body"
  }
}
```

Phone → watch reply: `{"kind":"relay_reply","response":"<encoded WatchRelayResponse>"}`.

The phone executes the existing API with its own credential, against its paired Home origin, and
with the original idempotency key. It ignores the watch-supplied `baseURL` and token for every
operation, including bootstrap. It does not journal, retry or reinterpret the operation. The
watch treats an operation as pending until the phone returns an `ok: true` response; a transport
failure, timeout or non-ok response leaves it queued unless the phone rejects it as not
authorised (403, non-retryable).

Liveness and identity are checked at the receive boundary: the message must come from the
current, non-revoked watch link and its device id must match that link. A missing, stale or
revoked device id is rejected with `watch_not_authorized`. Every watch build that can use the
live relay has sent its device id since the relay was introduced, so a missing id is treated as
unauthorised rather than trusted.

## Operations

| Operation | Phone call |
|---|---|
| bootstrap | `GET /api/ios/v1/bootstrap` (phone credential; watch origin/token ignored) |
| start | `POST /api/ios/v1/workouts` |
| addSet | `POST /api/ios/v1/workouts/<id>/sets` |
| executionEvents | `POST /api/ios/v1/workouts/<id>/execution-events` |
| finish | `POST /api/ios/v1/workouts/<id>/complete` |
| abandon | `POST /api/ios/v1/workouts/<id>/abandon` |
| rateForm | `POST /api/ios/v1/workouts/<id>/form` |

## Direct-first rule

`IOSAPIClient` attempts the HTTP request first. Only an `APIError.transport` failure falls back
to the relay; a 4xx/5xx response is surfaced unchanged and never retried through the phone. This
keeps the phone a transport, not a second authority.

## Error fidelity (2026-12-19)

The phone now forwards the server's HTTP status, code, message, field errors and structured
details in its relay and durable-handoff replies, and the watch reconstructs the typed `APIError`.
The live relay and handoff rejection paths therefore share the watch's recovery rules: a
`set_index_conflict` is renumbered and resent, and a 409 finish is treated as committed only when
the server reports the workout as completed. The server's finish 409 carries `details.status`;
the ack factory drops field messages before details so that status survives the ack size cap. The
server sends the conflict as
`400 set_index_conflict`; the watch also accepts the legacy `400 validation_failed` envelope
whose message starts with `set_index_conflict`. A relayed 403 `device_revoked` is the phone's
credential failure, as is a relayed 401 for an execution write: the phone handles its own re-auth
and returns a retryable reply, while the watch keeps its own credential. Any other relayed 403
remains a permission failure that keeps the queued operation. A relayed bootstrap 401 is the same
phone-credential failure, because the phone
uses its own session for that read as well; the watch still sends its token on bootstrap only so
an older phone can keep using it. The legacy `409 plan_item_mismatch` fallback remains for a
replayed older plan: the set is rewritten off-plan once, preserving it and its original index; the
server no longer emits that refusal for new plans. A `410 plan_consumed` whose details name this
start's execution acknowledges the start and keeps its queued sets; other plan refusals stay
visible, resolvable conflicts. A refused start retried after the refusal cleared its session is
recreated from a later success receipt (or a bodyless held acknowledgement, from the cached plan
and ledger), and Health liveness restarts for an active session.

## Relay body stability (2026-12-19)

The phone pins an add-set's merged set index by the watch operation id and persists it, for live
relay as well as durable handoff. A retry after a lost acknowledgement sends the same renumbered
body under the same idempotency key; a holdable failure queues that effective body and marks the
outbox entry attempted so the drain does not renumber it again. An `ok: true` relay reply with a
nil payload (for example the phone could not encode its response) is a retryable decode failure
for start, correction, removal, execution events, abandon and bootstrap, never a
`relay_failed` conflict that preserves committed work as refused.

Every relayed execution write runs with journaling off and drops any stale journal entry for its
key, so the watch ledger (or the phone outbox after a held ack) is the only replay authority for
that operation.

## Security and identity

- Execution writes from a new watch carry no token. Only the bootstrap read may still carry the
  watch token, for an older phone; the current phone ignores it, uses its own session, and does
  not persist the token.
- The phone never makes a request to a watch-supplied URL. It always uses its paired Home origin,
  so a relay message cannot turn the phone into a proxy or forward a watch-chosen credential.
- Relayed writes are committed with the phone credential; the watch's device id is carried as the
  operation's origin provenance, and `(device_id, operation_id)` receipts deduplicate a relayed
  operation against a later direct retry.
- A revoked watch stops sending on both the durable handoff and the live relay. The phone rejects
  live relay from a revoked/stale link and quarantines held watch work in its outbox as a conflict
  instead of replaying it with the phone credential.
- Re-pairing mints a new watch device id. Never-attempted watch entries adopt the current identity
  before their first send; attempted entries keep their captured origin and idempotency key, so a
  replay never changes a body under an existing key.
- The watch never authors substitutions or additions; those remain phone-authored execution
  events.

## Availability

The plan push carries the frozen plan and the current execution view. If the phone is
unreachable, the watch keeps its queued work and can continue a preserved active workout or start
from a still-valid cached server-issued plan while unpaired or revoked. Capture is local-first and
syncs when a usable credential returns. Offline-on-both-devices remains a documented limitation.

When a phone-authored execution change was queued while offline, the phone replays it on the
next foreground and pushes the accepted execution view to the watch after the replay. The active
workout shows the change as pending until then, and shows a terminal explanation when the server
refuses it (for example, because the watch already logged sets for that exercise).

## Watch status and settlement (2026-12-19)

The phone ignores a watch heartbeat whose `updatedAt` is older than the latest one it holds. It
settles the workout's reconciliation window only when the status names that workout,
`finishAcknowledged` is true, the watch has no pending work or unresolved conflict, and the
phone's own outbox and journal hold nothing for that workout or its issued plan. A nil-workout
`0/0` status no longer settles. The watch suppresses its status while its saved ledger fails to
restore and retries the restore when it becomes active again.

## Swift 6 callback isolation (2026-12-20)

`WCSession.sendMessage` invokes its reply and error handlers on a background queue. Under the
app targets' default `MainActor` isolation, an unannotated closure literal created in a
`@MainActor` context inherits that isolation and traps at runtime when WatchConnectivity calls it
off-main. That crashed the watch on **Test connection** (`WatchSessionController.testConnectivity`)
and could do the same for the live relay's relay-reply handlers. Both targets now mark those
handler closures `@Sendable`, extract only `Sendable` values, and hop to `@MainActor` inside a
`Task` before touching UI state. The same rule applies to any future `WCSession` completion
handler: keep the boundary closure nonisolated, or wrap it in a `Sendable` carrier as
`LiveWatchConnectivitySession` does on the phone for incoming messages.

## Code map

- `StrengthCore/Execution/WatchRelayModels.swift` — envelope and coding.
- `StrengthCore/Networking/IOSAPIClient.swift` — direct-first fallback.
- `StrengthCore/Execution/WatchExecutionEngine.swift` — installs the relay transport.
- `StrengthApp/Core/WatchPairing.swift` — phone gateway handler.
- `StrengthWatch/WatchSessionController.swift` — WCSession transport, request/reply.
- `StrengthWatch/StrengthWatchApp.swift` — injects the watch session as the relay.

## Acceptance

The physical run on 2026-11-21 started a watch-owned workout with the watch unable to reach
the server, relayed the set, form and finish through the phone, and the server recorded one set
with no duplicate. The owner accepted WP8 with no follow-ups.

## Tests

- `WatchRelayTests`: transport fallback carries no watch token on writes, keeps it on the legacy
  bootstrap read, and preserves device/idempotency; direct success does not touch the relay.
- `WatchRelayGatewayTests`: the phone executes a relayed bootstrap with its pinned origin and
  phone credential, rejects a revoked, stale, unknown or missing-device sender non-retryably, and
  keeps a phone-credential failure retryable.
- `scripts/ci.sh` builds both apps and runs the unit tests.
