import Foundation

/// The execution-journal event kinds the client appends locally and replays to the server.
public enum ExecutionEventType: String, Codable, CaseIterable, Sendable {
    case setStarted = "set_started"
    case setCompleted = "set_completed"
    case restStarted = "rest_started"
    case restCompleted = "rest_completed"
    case restSkipped = "rest_skipped"
    case restExtended = "rest_extended"
    case exerciseStarted = "exercise_started"
    case exerciseCompleted = "exercise_completed"
    case workoutPaused = "workout_paused"
    case workoutResumed = "workout_resumed"
}

/// One append-only execution-journal event. `eventId` is minted by the client and is what makes
/// replay idempotent: the server reports a repeat as a duplicate instead of applying it twice.
public struct ExecutionEvent: Codable, Equatable, Identifiable, Sendable {
    public let eventId: String
    public let eventType: ExecutionEventType
    public let occurredAt: String
    public let planItemIndex: Int?
    public let setId: Int?
    public let localSetId: String?
    public let payload: [String: JSONValue]?

    public var id: String { eventId }

    public init(
        eventId: String = UUID().uuidString.lowercased(),
        eventType: ExecutionEventType,
        occurredAt: String = ExecutionEvent.nowISO(),
        planItemIndex: Int? = nil,
        setId: Int? = nil,
        localSetId: String? = nil,
        payload: [String: JSONValue]? = nil
    ) {
        self.eventId = eventId
        self.eventType = eventType
        self.occurredAt = occurredAt
        self.planItemIndex = planItemIndex
        self.setId = setId
        self.localSetId = localSetId
        self.payload = payload
    }

    public static func nowISO() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// Returns a copy carrying the resolved server set id on a set completion. Other events and
    /// a completion that already carries an id are returned unchanged.
    public func attaching(setId: Int?) -> ExecutionEvent {
        guard eventType == .setCompleted, self.setId == nil, let setId, setId > 0 else {
            return self
        }
        return ExecutionEvent(
            eventId: eventId,
            eventType: eventType,
            occurredAt: occurredAt,
            planItemIndex: planItemIndex,
            setId: setId,
            localSetId: localSetId,
            payload: payload
        )
    }
}

/// A batch of journalled events replayed to the server in one call.
public struct ExecutionEventsRequest: Codable {
    public let events: [ExecutionEvent]

    public init(events: [ExecutionEvent]) {
        self.events = events
    }
}

/// The server's receipt for a replayed batch, splitting the submitted ids into accepted and
/// duplicate.
public struct ExecutionEventsResponse: Codable {
    public let workoutId: String
    public let accepted: [String]
    public let duplicates: [String]
    public let receivedAt: String
}

/// The server's analytics read for one workout: the plan it executed, its event log, and the
/// derived set, rest and exercise timings. The optional envelope fields are absent on an older
/// server, where reconciliation degrades to status-only.
public struct ExecutionAnalyticsResponse: Decodable {
    public let workoutId: String
    public let status: String
    public let startedAt: String
    public let endedAt: String?
    /// Session envelope (contract §14): who owns the workout, its plan revision, and whether it
    /// has gone stale. Older servers omit these, so reconciliation degrades to status-only.
    public let ownerDeviceId: String?
    public let planRevision: Int?
    public let lastActivityAt: String?
    public let stale: Bool?
    public let plan: PrescriptionPlan?
    /// The current substitutions and additions with their watermark (DEC-RESOLVER-23).
    public let execution: ExecutionView?
    public let totalElapsedS: Double
    public let events: [ExecutionAnalyticsEvent]
    public let sets: [ExecutionAnalyticsSet]
    public let rests: [ExecutionAnalyticsRest]
    public let exercises: [ExecutionAnalyticsExercise]
    public let summary: ExecutionAnalyticsSummary
    public let dataQuality: ExecutionAnalyticsQuality
}

/// One raw execution event inside an analytics read.
public struct ExecutionAnalyticsEvent: Decodable, Identifiable {
    public let eventId: String
    public let eventType: String
    public let occurredAt: String
    public let planItemIndex: Int?
    public let setId: Int?
    public let localSetId: String?
    public let payload: [String: JSONValue]?

    public var id: String { eventId }
}

/// A set's server-computed start, completion and duration. Identity prefers `localSetId` because a
/// set may not carry a server id yet.
public struct ExecutionAnalyticsSet: Decodable, Identifiable {
    public let setId: Int?
    public let localSetId: String?
    public let planItemIndex: Int?
    public let startedAt: String
    public let completedAt: String
    public let durationS: Double

    public var id: String { localSetId ?? "set-\(setId ?? 0)" }
}

/// A rest interval with its prescribed and actual duration. `deviationS` is nil when the plan
/// prescribed no rest to compare against.
public struct ExecutionAnalyticsRest: Decodable, Identifiable {
    public let startedAt: String
    public let endedAt: String
    public let prescribedRestS: Double?
    public let actualRestS: Double
    public let outcome: String
    public let deviationS: Double?
    public let deviationPct: Double?
    public let planItemIndex: Int?

    public var id: String { "\(startedAt)-\(endedAt)" }
}

/// The elapsed time one planned exercise occupied, including its sets and rests.
public struct ExecutionAnalyticsExercise: Decodable, Identifiable {
    public let planItemIndex: Int?
    public let startedAt: String
    public let endedAt: String
    public let durationS: Double

    public var id: String { "\(startedAt)-\(endedAt)" }
}

/// The server's partition of workout time into active lifting, recorded recovery, exercise
/// transitions and unclassified time.
public struct ExecutionAnalyticsSummary: Decodable {
    public let activeLiftingS: Double
    public let recordedRecoveryS: Double
    public let exerciseTransitionS: Double
    public let unclassifiedS: Double
    public let totalElapsedS: Double
}

/// Event counts the server used to judge how complete the analytics are. The per-event-type counts
/// are absent on older servers.
public struct ExecutionAnalyticsQuality: Decodable {
    public let eventCount: Int
    public let setsWithDuration: Int
    public let restsWithActual: Int
    public let restsWithoutPrescribed: Int
    public let workoutHasEnd: Bool
    public let setStartedEvents: Int?
    public let setCompletedEvents: Int?
    public let restStartedEvents: Int?
    public let restEndedEvents: Int?
}
