# StrengthCore

StrengthCore contains the shared client-side contracts, decoding models, offline
execution primitives, and Apple-platform services used by the iPhone, watch,
widgets, and Siri integrations.

The server remains authoritative for readiness, prescriptions, loads, sets,
progression, and scoring. StrengthCore decodes those decisions and records the
owner's performed work; it does not replace server policy with client-side
training calculations.

## Networking

Use ``IOSAPIClient`` for pairing, authenticated requests, and server mutations.
``URLSessionTransport`` performs HTTP transport while ``RedirectPolicy`` ensures
bearer credentials never follow a cross-origin redirect.

## Server models

The types in the Models namespace represent server-owned JSON. Additive server
fields should remain optional in Swift, and unknown fields should continue to
decode unless a contract explicitly closes the response.

## Execution and offline replay

``ExecutionView``, ``ExecutionRow``, ``MutationJournal``, and ``OfflineCapture``
describe device-coordinated workout changes and their durable replay state.
Execution events are append-only observations; workout sets remain canonical.

## Watch communication

Watch models and relays mirror the server's plan and execution state between the
phone and watch. ``WatchExecutionEngine`` owns watch-side session control and
preserves the server's operation identities.

## Intelligence

Intelligence types decode read-only server envelopes and generate presentation
text. They must not calculate training decisions, gates, evidence identifiers,
or percentages from fact blocks.

## Topics

### Networking

- ``IOSSession``
- ``APIError``
- ``HTTPTransport``
- ``URLSessionTransport``
- ``RedirectPolicy``
- ``ServerProbeResult``
- ``IOSAPIClient``

### Execution

- ``ExecutionView``
- ``ExecutionRow``
- ``WatchExecutionEngine``
- ``MutationJournal``
- ``OfflineCapture``
- ``WatchRelayTransport``

### Models

- ``BootstrapResponse``
- ``TodayResponse``
- ``PrescriptionPlan``
- ``WorkoutDetail``
- ``WorkoutSummaryEnvelope``
- ``ReadinessSchema``

### Intelligence

- ``IntelligenceEnvelope``
- ``NudgeMessage``
- ``TodaySummary``
- ``WeeklyReviewViewModel``
- ``ModelEstimateBlock``
