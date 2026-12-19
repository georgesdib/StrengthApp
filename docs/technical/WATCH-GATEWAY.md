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
    "token": "watch token",
    "deviceID": "watch device id",
    "workoutId": "optional",
    "issuedPlanId": "optional",
    "idempotencyKey": "original operation id",
    "payload": "base64 JSON request body"
  }
}
```

Phone → watch reply: `{"kind":"relay_reply","response":"<encoded WatchRelayResponse>"}`.

The phone executes the existing API with the watch token and the original idempotency key. It
does not journal, retry or reinterpret the operation. The watch treats an operation as pending
until the phone returns an `ok: true` response; a transport failure, timeout or non-ok response
leaves it queued.

## Operations

| Operation | Phone call |
|---|---|
| bootstrap | `GET /api/ios/v1/bootstrap` |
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
the server reports the workout as completed. A relayed 403 remains a permission failure that keeps
the queued operation. A relayed 401 for an execution write is the phone's credential failure: the
phone handles its own re-auth and returns a retryable reply, while the watch keeps its own
credential; only the relayed bootstrap read uses the watch token. Retired legacy codes
(`plan_consumed`, `plan_item_mismatch`) now stop as visible, resolvable watch conflicts rather than
being silently rewritten.

## Security and identity

- The watch token travels only over the encrypted WatchConnectivity session; the phone uses it
  transiently and does not persist it.
- The server sees the watch as the execution device; `(device_id, operation_id)` receipts
  deduplicate a relayed operation against a later direct retry.
- The watch never authors substitutions or additions; those remain phone-authored execution
  events.

## Availability

The plan push carries the frozen plan and the current execution view. If the phone is
unreachable, the watch shows the waiting/timeout copy and keeps its queued work; it does not
start a session offline. Offline-on-both-devices remains a documented limitation.

When a phone-authored execution change was queued while offline, the phone replays it on the
next foreground and pushes the accepted execution view to the watch after the replay. The active
workout shows the change as pending until then, and shows a terminal explanation when the server
refuses it (for example, because the watch already logged sets for that exercise).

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

- `WatchRelayTests`: transport fallback preserves token/device/idempotency; direct success does
  not touch the relay.
- `WatchRelayGatewayTests`: the phone executes a relayed bootstrap with the watch token and
  returns a decodable response.
- `scripts/ci.sh` builds both apps and runs the unit tests.
