import Foundation

/// One watch operation relayed through the phone, carrying the watch's original operation id so
/// a retry cannot duplicate a write.
public enum WatchRelayOperation: String, Codable, Sendable, Hashable {
    case bootstrap
    /// Authenticated Today snapshot used by the watch's collision-renumber fallback.
    case today
    case start
    case addSet
    case updateSet
    case removeSet
    case executionEvents
    case finish
    case abandon
    case rateForm
}

/// One watch operation relayed through the phone, carrying the watch's own operation id.
///
/// `baseURL` and `token` remain part of the wire format so mixed watch/phone builds keep
/// decoding each other, but the current phone ignores both: it always commits against its own
/// paired Home origin with its own credential, and only the bootstrap read still sends the watch
/// token for an older phone. Execution writes from a new watch carry an empty token.
public struct WatchRelayRequest: Codable, Sendable {
    public let requestId: String
    public let operation: WatchRelayOperation
    public let baseURL: String
    public let token: String
    public let deviceID: String?
    public let workoutId: String?
    public let issuedPlanId: String?
    public let idempotencyKey: String?
    /// The JSON-encoded request body, when the operation has one.
    public let payload: Data?

    public init(
        requestId: String = UUID().uuidString.lowercased(),
        operation: WatchRelayOperation,
        baseURL: String,
        token: String,
        deviceID: String?,
        workoutId: String? = nil,
        issuedPlanId: String? = nil,
        idempotencyKey: String? = nil,
        payload: Data? = nil
    ) {
        self.requestId = requestId
        self.operation = operation
        self.baseURL = baseURL
        self.token = token
        self.deviceID = deviceID
        self.workoutId = workoutId
        self.issuedPlanId = issuedPlanId
        self.idempotencyKey = idempotencyKey
        self.payload = payload
    }
}

/// The phone's reply to one relayed operation; `retryable` tells the watch to keep it queued.
public struct WatchRelayResponse: Codable, Sendable {
    public let requestId: String
    public let ok: Bool
    /// The JSON-encoded response body from the server.
    public let payload: Data?
    public let errorMessage: String?
    /// True when the phone could not reach the server or the attempt timed out, so the watch
    /// should keep the operation queued and retry instead of treating it as a server conflict.
    /// Optional so a response from an older phone build still decodes.
    public let retryable: Bool?
    /// True when the phone took durable ownership of the operation but has no result to return
    /// yet, so the watch keeps its local state instead of decoding a body. Optional so a reply
    /// from an older phone build still decodes.
    public let held: Bool?
    /// The server's error code when a relay or durable handoff refuses the operation. Optional so
    /// an older reply still decodes.
    public let errorCode: String?
    /// The HTTP status the server answered with. Optional so a reply from an older phone build
    /// still decodes and keeps the legacy `relay_failed` fallback.
    public let errorStatus: Int?
    /// The server's field-level validation messages, when it sent any.
    public let errorFields: [String: String]?
    /// The server's structured error details, when it sent any. Bounded by the handoff ack cap.
    public let errorDetails: [String: JSONValue]?

    public init(
        requestId: String,
        ok: Bool,
        payload: Data? = nil,
        errorMessage: String? = nil,
        retryable: Bool? = nil,
        held: Bool? = nil,
        errorCode: String? = nil,
        errorStatus: Int? = nil,
        errorFields: [String: String]? = nil,
        errorDetails: [String: JSONValue]? = nil
    ) {
        self.requestId = requestId
        self.ok = ok
        self.payload = payload
        self.errorMessage = errorMessage
        self.retryable = retryable
        self.held = held
        self.errorCode = errorCode
        self.errorStatus = errorStatus
        self.errorFields = errorFields
        self.errorDetails = errorDetails
    }
}

/// Reconstructs the watch's typed error from an error envelope a phone relayed.
///
/// A new phone forwards the server's status, code, fields and details. An older phone may send
/// only a code; the known recovery and permission codes are mapped back to their HTTP status so
/// the same handling still works until both devices are updated.
public enum WatchRemoteError {
    /// Builds the typed error for one refused relay or durable-handoff operation.
    ///
    /// - Parameters:
    ///   - status: The HTTP status when the phone knew it.
    ///   - code: The server's error code, or the phone's own rejection code.
    ///   - message: The server's or phone's human-readable message.
    ///   - fields: Field-level validation messages, when any.
    ///   - details: Structured error details, when any.
    ///   - fallbackCode: The synthetic code used when neither status nor code travelled.
    /// - Returns: The matching ``APIError``; a genuinely unknown envelope still becomes a
    ///   server conflict carrying `fallbackCode`, never a watch credential failure.
    public static func make(
        status: Int?,
        code: String?,
        message: String?,
        fields: [String: String]? = nil,
        details: [String: JSONValue]? = nil,
        fallbackCode: String = "relay_failed"
    ) -> APIError {
        let text = message ?? "The phone could not relay the request."
        if let status {
            if let code {
                return .server(
                    status: status, code: code, message: text,
                    fields: fields ?? [:], details: details ?? [:]
                )
            }
            if status == 401 { return .unauthorized }
            return .http(status: status, message: text, fields: fields ?? [:])
        }
        if let code {
            return .server(
                status: legacyStatus(for: code), code: code, message: text,
                fields: fields ?? [:], details: details ?? [:]
            )
        }
        return .server(
            status: 400, code: fallbackCode, message: text,
            fields: fields ?? [:], details: details ?? [:]
        )
    }

    /// The status an older phone's code-only refusal implies.
    private static func legacyStatus(for code: String) -> Int {
        switch code {
        case "workout_not_active", "workout_active", "reconciliation_window_closed",
             "late_event_rejected":
            return 409
        case "plan_consumed", "plan_superseded", "plan_expired":
            return 410
        case "workout_not_found", "not_found":
            return 404
        case "watch_disabled", "watch_read_only", "not_phone", "origin_not_in_pairing",
             "forbidden", "device_revoked":
            return 403
        default:
            return 400
        }
    }
}

/// A small status heartbeat from the watch. The phone uses it to name the watch in
/// `pending_devices` when it finishes, and to avoid leaving a reconciliation window open after
/// the watch has already sent everything.
public struct WatchWorkoutStatus: Codable, Equatable, Sendable {
    public let workoutId: String?
    public let sessionId: String?
    public let pendingCount: Int
    /// Unresolved conflicts that belong to this workout. Counted inside `pendingCount` as well
    /// for older phones; an explicit count lets a new phone tell a conflict from ordinary work.
    public let conflictCount: Int?
    public let phase: String
    /// True only when the server committed the finish. A phone-held finish is not acknowledged;
    /// its `phase` is already "finished", so the phone can tell held from pending without treating
    /// it as saved. Kept commit-only for compatibility with older phones.
    public let finishAcknowledged: Bool
    /// True when this watch has a live HealthKit workout session for the displayed workout, so it
    /// is the device that can save the watch's heart rate and energy. Optional: a watch built
    /// before the field existed omits it, and the phone then keeps its own save.
    public let healthKitActive: Bool?
    /// The watch app's build stamp. The Watch app's install handoff is silent, so without this
    /// the phone has no way to name the build actually installed on the wrist. Optional: a watch
    /// built before the stamp existed simply omits it.
    public let build: String?
    /// The watch's exercise-visit ledger, so the phone suppresses a start or end it already
    /// recorded for the same visit. Optional: a watch built before it existed omits it.
    public let visits: [ExerciseVisit]?
    /// The watch's form ratings, so the phone suppresses a second rating and names the value.
    public let ratings: [ExerciseFormRating]?
    /// The durable handoff protocol version this watch supports. Optional: a watch built before
    /// the handoff existed omits it, and the phone then keeps using the live relay.
    public let handoffVersion: Int?
    /// The workout's pause state (#57). The phone mirrors it when the watch owns the pause and
    /// ignores its own state echoed back. Optional: a watch built before pause existed omits it.
    public let pause: WorkoutPauseState?
    public let updatedAt: String

    public init(
        workoutId: String?,
        sessionId: String?,
        pendingCount: Int,
        conflictCount: Int? = nil,
        phase: String,
        finishAcknowledged: Bool,
        healthKitActive: Bool? = nil,
        build: String? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil,
        handoffVersion: Int? = nil,
        pause: WorkoutPauseState? = nil,
        updatedAt: String = ExecutionEvent.nowISO()
    ) {
        self.workoutId = workoutId
        self.sessionId = sessionId
        self.pendingCount = pendingCount
        self.conflictCount = conflictCount
        self.phase = phase
        self.finishAcknowledged = finishAcknowledged
        self.healthKitActive = healthKitActive
        self.build = build
        self.visits = visits
        self.ratings = ratings
        self.handoffVersion = handoffVersion
        self.pause = pause
        self.updatedAt = updatedAt
    }

    public var message: [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return ["watch_status": String(decoding: data, as: UTF8.self)]
    }

    public static func decode(_ userInfo: [String: Any]) -> WatchWorkoutStatus? {
        guard let value = userInfo["watch_status"] as? String,
              let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchWorkoutStatus.self, from: data)
    }

    /// True once the watch's session is over on the server, so the phone may close its workout
    /// card. A watch that is still finishing or flushing sets keeps the card alive.
    public var sessionEnded: Bool {
        guard workoutId != nil else { return false }
        if finishAcknowledged { return true }
        let value = phase.lowercased()
        return value == "finished" || value == "abandoned" || value.hasPrefix("ended")
    }

    /// True when this watch still has unresolved conflicts for the session it reports.
    public var hasUnresolvedConflicts: Bool { (conflictCount ?? 0) > 0 }

    /// True while this watch could still have unsent work for the given workout.
    ///
    /// A phone-held finish has already left the watch's ledger, so it is not pending watch work
    /// even though it is not server-committed; a pending finish keeps the phase "finishing" and
    /// still counts.
    public func hasPendingWork(for workoutId: String?) -> Bool {
        guard let workoutId, self.workoutId == workoutId else { return false }
        if finishAcknowledged && pendingCount == 0 && !hasUnresolvedConflicts { return false }
        return pendingCount > 0 || hasUnresolvedConflicts
            || phase == "active" || phase == "finishing"
    }
}

/// A local, queued end-of-session message from the phone to the watch. It travels over
/// WatchConnectivity, so it works with no home server. `saveHealth` asks the watch to finish the
/// Health workout it owns (heart rate and energy are on the wrist); the phone then skips its own
/// sample-less save.
public struct WatchSessionEnd: Equatable, Sendable {
    public let workoutID: String
    public let status: String
    public let endedAt: Date?
    public let sessionRpe: Double?
    public let saveHealth: Bool

    public init(
        workoutID: String,
        status: String,
        endedAt: Date? = nil,
        sessionRpe: Double? = nil,
        saveHealth: Bool = false
    ) {
        self.workoutID = workoutID
        self.status = status
        self.endedAt = endedAt
        self.sessionRpe = sessionRpe
        self.saveHealth = saveHealth
    }

    public var message: [String: Any] {
        var message: [String: Any] = [
            "kind": "session_end",
            "workout_id": workoutID,
            "status": status,
            "save_health": saveHealth,
        ]
        if let endedAt {
            message["ended_at"] = ServerClock.encodedISO(endedAt)
        }
        if let sessionRpe {
            message["session_rpe"] = sessionRpe
        }
        return message
    }

    public static func decode(_ message: [String: Any]) -> WatchSessionEnd? {
        guard (message["kind"] as? String) == "session_end",
              let workoutID = message["workout_id"] as? String,
              !workoutID.isEmpty else {
            return nil
        }
        let endedAt = (message["ended_at"] as? String).flatMap(ServerClock.parse)
        return WatchSessionEnd(
            workoutID: workoutID,
            status: message["status"] as? String ?? "completed",
            endedAt: endedAt,
            sessionRpe: (message["session_rpe"] as? NSNumber)?.doubleValue,
            saveHealth: message["save_health"] as? Bool ?? false
        )
    }
}

/// A watch-owned Health save that ended in `unsaved`, sent to the phone once so the phone can
/// write a minimal fallback record. It travels over WatchConnectivity and needs no home server.
public struct WatchHealthUnsaved: Codable, Equatable, Sendable {
    public let workoutID: String
    public let sessionID: String?
    public let startedAt: String
    public let endedAt: String
    public let failure: String?
    /// The session's pause intervals, so the phone fallback save carries the pause/resume
    /// segments (#57). Optional: an older watch omits them.
    public let pauseIntervals: [PauseInterval]?

    public init(
        workoutID: String,
        sessionID: String?,
        startedAt: String,
        endedAt: String,
        failure: String?,
        pauseIntervals: [PauseInterval]? = nil
    ) {
        self.workoutID = workoutID
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.failure = failure
        self.pauseIntervals = pauseIntervals
    }

    /// The HealthKit external UUID this report's fallback must use. It is the watch session's
    /// UUID so the watch's own existence check can recognise the phone's record; the server
    /// workout id is the fallback only for a report without a session id.
    public var healthKitExternalUUID: String {
        if let sessionID, !sessionID.isEmpty { return sessionID }
        return workoutID
    }

    public var message: [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return ["watch_health_unsaved": String(decoding: data, as: UTF8.self)]
    }

    public static func decode(_ userInfo: [String: Any]) -> WatchHealthUnsaved? {
        guard let value = userInfo["watch_health_unsaved"] as? String,
              let data = value.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(WatchHealthUnsaved.self, from: data)
    }
}

/// The phone-side transport that forwards a relayed request to the server.
public protocol WatchRelayTransport: AnyObject, Sendable {
    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse
}

/// JSON string coding for relay messages, because the underlying channel carries text.
public enum WatchRelayCoding {
    public static func encodeRequest(_ request: WatchRelayRequest) -> String? {
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decodeRequest(_ value: String) -> WatchRelayRequest? {
        guard let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchRelayRequest.self, from: data)
    }

    public static func encodeResponse(_ response: WatchRelayResponse) -> String? {
        guard let data = try? JSONEncoder().encode(response) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decodeResponse(_ value: String) -> WatchRelayResponse? {
        guard let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchRelayResponse.self, from: data)
    }
}
