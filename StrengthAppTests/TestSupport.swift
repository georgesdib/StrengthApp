import Foundation
import Security
import XCTest

@testable import StrengthApp
import StrengthCore

@MainActor
final class StubTransport: HTTPTransport {
    var handler: (URLRequest) throws -> (Int, Data)
    private(set) var requests: [URLRequest] = []

    init(handler: @escaping (URLRequest) throws -> (Int, Data)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (status, data) = try handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}

@MainActor
final class AsyncStubTransport: HTTPTransport {
    var handler: (URLRequest) async throws -> (Int, Data)
    private(set) var requests: [URLRequest] = []

    init(handler: @escaping (URLRequest) async throws -> (Int, Data)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (status, data) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}

final class InMemoryTokenStore: TokenStoring {
    var token: String?

    init(token: String? = nil) {
        self.token = token
    }

    func save(_ token: String) throws {
        self.token = token
    }

    func load() -> String? {
        token
    }

    func delete() {
        token = nil
    }
}

/// Mimics the Keychain before the first unlock: the token exists, but a read returns nil. This is
/// how a background launch used to look like an unpaired device.
final class LockableTokenStore: TokenStoring {
    var token: String?
    var isLocked: Bool

    init(token: String? = nil, isLocked: Bool = false) {
        self.token = token
        self.isLocked = isLocked
    }

    func save(_ token: String) throws {
        guard !isLocked else {
            throw KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
        }
        self.token = token
    }

    func load() -> String? {
        isLocked ? nil : token
    }

    func delete() {
        token = nil
    }
}



actor TestGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func openGate() {
        open = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class FakeHealthKitReadinessProvider: HealthKitReadinessProviding {
    var isAvailable = true
    var needsWorkoutWriteAuthorization = false
    var authorizationRequests = 0
    var selectionCalls = 0
    var selection = HealthKitReadinessSelection(hrv: nil, rhr: nil, staleFields: [])
    var error: Error?

    func requestAuthorization() async throws {
        authorizationRequests += 1
        if let error { throw error }
    }

    func selectSamples(serverDate: String, now: Date) async throws -> HealthKitReadinessSelection {
        selectionCalls += 1
        if let error { throw error }
        return selection
    }
}

enum Fixtures {
    static let bootstrap = #"""
    {
      "api_version": "1",
      "server_date": "2026-11-07",
      "server_time": "2026-11-07T16:00:00+00:00",
      "utc_offset_minutes": 0,
      "server_timezone": "GMT",
      "capabilities": {
        "readiness": true,
        "prescription": false,
        "workout_write": false,
        "healthkit": false,
        "offline": false
      }
    }
    """#

    static let today = #"""
    {
      "date": "2026-11-07",
      "readiness": {
        "on_date": "2026-11-07",
        "known": true,
        "registry_version": 3,
        "score": {
          "on_date": "2026-11-07",
          "status": "ready",
          "score": 0.82,
          "basis": "5 core fields",
          "components": [
            {"field": "sleep", "value": 4, "normalised": 0.75, "weight": 1}
          ],
          "context_flags": ["travel"],
          "device_suppressed": false
        },
        "override": {"value": 0.9, "reason": "felt good"},
        "context_flags": ["travel"],
        "illness": {"active": true, "started_on": "2026-11-05", "day_count": 3}
      },
      "readiness_score": {
        "on_date": "2026-11-07",
        "status": "ready",
        "score": 0.82,
        "basis": "5 core fields",
        "components": [],
        "context_flags": ["travel"],
        "device_suppressed": false
      },
      "active_workout": null
    }
    """#

    static let history = #"""
    {
      "total": 2,
      "limit": 50,
      "offset": 0,
      "sessions": [
        {
          "session_id": "s2",
          "occurred_on": "2026-11-06",
          "session_type": "squat",
          "workout_label": "Squat",
          "set_count": 12,
          "working_set_count": 9,
          "tonnage_kg": 3450.5,
          "main_lifts": ["Competition Squat"],
          "needs_review": 0
        },
        {
          "session_id": "s1",
          "occurred_on": "2026-11-04",
          "session_type": "hinge",
          "workout_label": "Hinge",
          "set_count": 10,
          "working_set_count": 8,
          "tonnage_kg": 4200.0,
          "main_lifts": ["Competition Deadlift"],
          "needs_review": 1
        }
      ]
    }
    """#

    static let pair = #"""
    {
      "api_version": "1",
      "device": {"device_id": "device-1", "label": "iPhone"},
      "token": "token-abc",
      "server_date": "2026-11-07",
      "server_time": "2026-11-07T16:00:00+00:00",
      "utc_offset_minutes": 0,
      "server_timezone": "GMT"
    }
    """#

    static let bootstrapPhase2 = #"""
    {
      "api_version": "1",
      "server_date": "2026-11-07",
      "server_time": "2026-11-07T16:00:00+00:00",
      "utc_offset_minutes": 0,
      "server_timezone": "GMT",
      "capabilities": {
        "readiness": true,
        "readiness_write": true,
        "prescription": true,
        "workout_write": true,
        "healthkit": false,
        "healthkit_readiness": true,
        "offline": false
      }
    }
    """#

    static let readinessWrite = #"""
    {
      "on_date": "2026-11-07",
      "known": true,
      "score": {
        "on_date": "2026-11-07",
        "status": "ready",
        "score": 0.82,
        "basis": "weighted subjective core",
        "context_flags": []
      },
      "override": null
    }
    """#

    static let planAck = #"""
    {
      "issued_plan_id": "plan-1",
      "status": "queued",
      "for_date": "2026-11-07",
      "request_expires_at": "2026-11-07T16:15:00+00:00",
      "plan_expires_at": null,
      "retry_after_ms": 1000,
      "settings": {"session_type": "auto", "minimum_session": false}
    }
    """#

    /// The authoritative ready read, reusing the legacy fixture's plan body. Built with
    /// JSONSerialization so the embedded plan cannot be corrupted by string escaping.
    static let plansReady: String = {
        guard let data = issuedPlan.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let plan = object["plan"] else {
            return #"{"status":"none"}"#
        }
        let payload: [String: Any] = [
            "status": "ready",
            "issued_plan_id": "plan-1",
            "for_date": "2026-11-07",
            "elapsed_seconds": 3,
            "request_expires_at": "2026-11-07T16:15:00+00:00",
            "plan_expires_at": "2026-11-07T17:00:00+00:00",
            "retry_after_ms": 0,
            "settings": ["session_type": "auto", "minimum_session": false],
            "session_type": "squat",
            "plan": plan,
            "readiness": NSNull(),
            "warnings": [],
            "error": NSNull(),
        ]
        guard let out = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: out, encoding: .utf8) else {
            return #"{"status":"none"}"#
        }
        return text
    }()

    static let issuedPlan = #"""
    {
      "issued_plan_id": "plan-1",
      "prescription_id": "prescription-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "expires_at": "2026-11-07T17:00:00+00:00",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "session_label": "Squat",
        "items": [
          {
            "order_index": 0,
            "exercise_id": "competition_squat",
            "sets": 3,
            "reps_low": 3,
            "reps_high": 5,
            "load_kg": 140.0,
            "load_basis": "e1rm",
            "rir_target": 2,
            "effort_model": "rir",
            "refs": ["PRG-RIR-001"]
          }
        ],
        "warnings": [],
        "issues": []
      },
      "readiness": {
        "status": "ready",
        "score": 0.82,
        "basis": "weighted subjective core",
        "override": null,
        "context_flags": []
      },
      "warnings": []
    }
    """#

    /// The same session owned by the watch: the phone must mirror it, not log into it (6.6).
    static var watchOwnedWorkout: String {
        workoutInProgress.replacingOccurrences(
            of: #""owner_device_id": "device-1""#,
            with: #""owner_device_id": "watch-1""#
        )
    }

    static let workoutInProgress = #"""
    {
      "workout_id": "workout-1",
      "prescription_id": "prescription-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "status": "in_progress",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
           "reps_low": 3, "reps_high": 5, "load_kg": 140.0, "rir_target": 2}
        ]
      },
      "sets": [],
      "forms": [],
      "elapsed_seconds": 600,
      "owner_device_id": "device-1",
      "started_at": "2026-11-07T16:00:00+00:00"
    }
    """#

    static let workoutWithSet = #"""
    {
      "workout_id": "workout-1",
      "prescription_id": "prescription-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "status": "in_progress",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
           "reps_low": 3, "reps_high": 5, "load_kg": 140.0, "rir_target": 2}
        ]
      },
      "sets": [
        {"set_id": 1, "exercise_id": "competition_squat", "set_index": 1,
         "load_kg": 140.0, "reps": 3, "rir": 2, "velocity": 0.62, "source": "manual"}
      ],
      "forms": [
        {"form_id": 1, "workout_id": "workout-1", "exercise_id": "competition_squat",
         "rating": 4, "note": null}
      ],
      "elapsed_seconds": 660,
      "owner_device_id": "device-1",
      "started_at": "2026-11-07T16:00:00+00:00"
    }
    """#

    static let workoutCompleted = #"""
    {
      "workout_id": "workout-1",
      "prescription_id": "prescription-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "status": "completed",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
           "reps_low": 3, "reps_high": 5, "load_kg": 140.0, "rir_target": 2}
        ]
      },
      "sets": [
        {"set_id": 1, "exercise_id": "competition_squat", "set_index": 1,
         "load_kg": 140.0, "reps": 3, "rir": 2, "velocity": 0.62, "source": "manual"}
      ],
      "forms": [],
      "elapsed_seconds": 2700,
      "session_rpe": 7.0,
      "owner_device_id": "device-1",
      "started_at": "2026-11-07T16:00:00+00:00"
    }
    """#

    static let progress = #"""
    {
      "on_date": "2026-11-07",
      "coverage": {"sessions": 2, "with_srpe": 1, "pct": 50.0},
      "performance": {"points": [], "latest": null, "median_ratio": null, "n": 0},
      "volume": [{"pattern": "squat", "average": 4.0, "status": "under", "mrv": 14.0},
                 {"pattern": "power_jump", "average": 1.0, "status": "untargeted", "mrv": null}],
      "back": {"level": null, "date": null},
      "attendance": {"weeks": 8, "from": "2026-09-12", "to": "2026-11-07",
                     "completed": 2, "target": null, "pct": null,
                     "note": "descriptive attendance"},
      "note": "Descriptive monitoring only; no prescription change."
    }
    """#

    static let serverError = #"""
    {
      "error": "readiness is not score-ready; acknowledge starting without a score",
      "code": "readiness_required",
      "details": {
        "status": "unknown",
        "score": null,
        "basis": "no readiness entry",
        "can_acknowledge": true
      }
    }
    """#

    /// The illness endpoint's acknowledgement, matching the server's `_ios_illness` body.
    static let illnessStarted = #"""
    {
      "illness": {
        "active": true,
        "started_on": "2026-12-04",
        "day_count": 3
      }
    }
    """#

    /// The prescription refusal the server returns while an episode is active and undecided.
    static let illnessDecisionRequired = #"""
    {
      "error": "an illness episode is active; choose a recovery session or confirm training",
      "code": "illness_decision_required",
      "details": {
        "illness": {"active": true, "started_on": "2026-12-04", "day_count": 3},
        "can_recover": true,
        "can_train": true
      }
    }
    """#
}
