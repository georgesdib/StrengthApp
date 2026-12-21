import Foundation

// MARK: - Pairing

/// A paired client device as reported by the server.
public struct DeviceSummary: Decodable, Equatable {
    public let deviceId: String
    public let label: String
}

/// The server response produced after a pairing code is accepted.
public struct PairResponse: Decodable {
    public let apiVersion: String
    public let device: DeviceSummary
    public let token: String
    /// The server's own identity: the client keys its caches on this, not on the address it used.
    /// Optional so a server built before it existed still pairs.
    public let serverId: String?
    public let serverDate: String
    public let serverTime: String
    public let utcOffsetMinutes: Int
    public let serverTimezone: String
}

// MARK: - Bootstrap

/// Initial identity, server time, and capability data loaded after pairing.
public struct BootstrapResponse: Codable, Equatable, Sendable {
    public let apiVersion: String
    /// The server's own identity, absent on a server built before it existed.
    public let serverId: String?
    public let serverDate: String
    public let serverTime: String
    public let utcOffsetMinutes: Int
    public let serverTimezone: String
    public let capabilities: Capabilities
}

/// Additive capability flags reported by the paired server.
///
/// Optional entries must remain optional because older servers may omit them.
public struct Capabilities: Codable, Equatable, Sendable {
    public let prescription: Bool
    public let workoutWrite: Bool
    public let healthkit: Bool
    /// The server's bodyweight-only HealthKit import capability. The wire name is unchanged
    /// (`healthkit_readiness`) because the server keeps that route for bodyweight.
    public let healthkitBodyweight: Bool?
    public let healthkitActivity: Bool?
    /// Whether the server accepts the unified offline execution contract (durable
    /// capture replay, merge and reconciliation). This is a feature gate, not server
    /// reachability; the client must not gate local capture on it because the value is
    /// only readable while the server is reachable.
    public let offline: Bool
    /// Additive INT-3 capability; nil on an older server that predates the route.
    public let intelligenceRead: Bool?
    /// How long the server keeps idempotency receipts (days). Nil on an older server.
    public let receiptRetentionDays: Int?
    /// How long a completed session accepts late events from another device (days).
    public let reconciliationWindowDays: Int?
    /// Lifetime of a watch-mint receipt, which temporarily retains the plaintext watch token.
    public let watchMintReceiptRetentionSeconds: Int?

    public init(
        prescription: Bool,
        workoutWrite: Bool,
        healthkit: Bool,
        offline: Bool,
        healthkitBodyweight: Bool? = nil,
        healthkitActivity: Bool? = nil,
        intelligenceRead: Bool? = nil,
        receiptRetentionDays: Int? = nil,
        reconciliationWindowDays: Int? = nil,
        watchMintReceiptRetentionSeconds: Int? = nil
    ) {
        self.prescription = prescription
        self.workoutWrite = workoutWrite
        self.healthkit = healthkit
        self.healthkitBodyweight = healthkitBodyweight
        self.healthkitActivity = healthkitActivity
        self.offline = offline
        self.intelligenceRead = intelligenceRead
        self.receiptRetentionDays = receiptRetentionDays
        self.reconciliationWindowDays = reconciliationWindowDays
        self.watchMintReceiptRetentionSeconds = watchMintReceiptRetentionSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case prescription
        case workoutWrite
        case healthkit
        case healthkitBodyweight = "healthkitReadiness"
        case healthkitActivity
        case offline
        case intelligenceRead
        case receiptRetentionDays
        case reconciliationWindowDays = "reconciliationWindowDays"
        case watchMintReceiptRetentionSeconds
    }
}

// MARK: - Today

/// Read-only programme context for Today (WP4). Every block is optional so an older server
/// or a profile without an anchor still decodes.
public struct ProgrammeHeader: Codable, Equatable, Sendable {
    public let trainedWeek: Int?
    public let dup: ProgrammeHeaderDUP?
    public let deload: ProgrammeHeaderDeload?
    public let competition: ProgrammeHeaderCompetition?
}

/// The DUP cycle block on the programme header: whether the cycle is on and which of its weeks the
/// training week maps to. Nil fields mean the server computed no DUP position.
public struct ProgrammeHeaderDUP: Codable, Equatable, Sendable {
    public let enabled: Bool?
    public let cycleWeeks: Int?
    public let cycleWeek: Int?
    public let mainScheme: String?
    public let accessoryScheme: String?
}

/// The deload block on the programme header: the calendar week, why the deload was triggered, and
/// the open scheduled event a decision addresses. The nested `scheduled` block is authoritative;
/// the flat copies exist only for payloads written before it was nested.
public struct ProgrammeHeaderDeload: Codable, Equatable, Sendable {
    public let calendarWeek: Int?
    public let status: String?
    public let trigger: String?
    public let reason: String?
    /// Top-level event id, kept for readers that only look here; the actionable copy is in
    /// `scheduled`.
    public let eventId: String?
    public let decision: String?
    /// Flat copies of the fields the server also nests under `scheduled`. They are never sent
    /// today; they keep an older payload decodable.
    public let decisionId: Int?
    public let pending: Bool?
    /// The open scheduled event. The server puts `pending` and `decision_id` here, so this is
    /// what the decision buttons must read (DEC-PROGRAMME-18/19).
    public let scheduled: ProgrammeHeaderScheduledDeload?

    /// Whether the open event still needs a decision. The flat copy is a fallback for payloads
    /// written before the server nested the block.
    public var isPendingDecision: Bool { (scheduled?.pending ?? pending) == true }

    /// The event id a decision or postponement addresses.
    public var scheduledEventId: String? { scheduled?.eventId ?? eventId }

    /// The decision id the server expects for optimistic concurrency.
    public var expectedDecisionId: Int? { scheduled?.decisionId ?? decisionId }
}

/// The scheduled deload event behind `ProgrammeHeaderDeload.scheduled`.
public struct ProgrammeHeaderScheduledDeload: Codable, Equatable, Sendable {
    public let eventId: String?
    public let windowStartsOn: String?
    public let windowEndsOn: String?
    public let decision: String?
    public let decisionId: Int?
    /// True while the event is open and no decision exists.
    public let pending: Bool?
}

/// The next competition on the programme header. Display only: the date and remaining days are
/// the server's, and nothing here feeds a training decision.
public struct ProgrammeHeaderCompetition: Codable, Equatable, Sendable {
    public let date: String?
    public let daysUntil: Int?
    public let window: String?
}

/// The one AFC-4 review nudge for Today (DEC-AFC-05, DEC-RESOLVER-26).
public struct NudgeEvidence: Decodable, Equatable, Sendable {
    public let evidenceId: String?
    public let source: String?
    public let method: String?
    public let gate: String?
    public let n: Int?
    public let limitations: [String]?
}

/// One server-selected review nudge for Today, carrying the evidence the gate allowed.
///
/// `key` identifies the card. The client renders the server's statement verbatim and never ranks,
/// filters or selects nudges itself.
public struct Nudge: Decodable, Equatable, Identifiable, Sendable {
    public let key: String
    public let family: String
    public let statement: String
    public let gate: String?
    public let n: Int?
    public let evidenceId: String?
    public let observationId: String?
    public let category: String?
    public let source: String?
    public let evidence: NudgeEvidence?

    public var id: String { key }
}

/// The nudges for one date. `all` is the ordered list every surface renders; a server that still
/// sends only the single legacy `nudge` yields one card rather than nothing.
public struct NudgeResponse: Decodable {
    public let onDate: String?
    /// The first review nudge. Kept for servers and callers that predate the list.
    public let nudge: Nudge?
    /// Every unsuppressed review nudge for the day, in server order.
    public let nudges: [Nudge]?

    /// The ordered list every surface should render. An older server that sends only
    /// `nudge` still yields one card rather than nothing.
    public var all: [Nudge] {
        if let nudges { return nudges }
        return nudge.map { [$0] } ?? []
    }
}

/// The server's one coaching cue for Today and the daily reminder. Read-only: the server chooses
/// it from the issued plan and attendance. The client renders it and never re-ranks it.
public struct CoachingCue: Codable, Equatable, Sendable {
    public let reasonCode: String?
    public let title: String
    public let body: String
    /// ISO date after which the cue must not be reused on a later day.
    public let validUntil: String?

    public init(
        reasonCode: String? = nil,
        title: String,
        body: String,
        validUntil: String? = nil
    ) {
        self.reasonCode = reasonCode
        self.title = title
        self.body = body
        self.validUntil = validUntil
    }
}

/// The Today read for one date: any active workout, the programme header, and the server's
/// coaching cue and illness episode state. Every block except `date` is optional so that an older
/// server or an unanchored profile still decodes.
public struct TodayResponse: Codable, Sendable {
    public let date: String
    /// The server's illness episode state for the day, when it sends one.
    public let illness: IllnessState?
    public let activeWorkout: WorkoutDetail?
    public let programmeHeader: ProgrammeHeader?
    public let coaching: CoachingCue?

    private struct LegacyIllnessEnvelope: Decodable {
        let illness: IllnessState?
    }

    /// The server now sends `illness` at the top level. Older servers nested it under a
    /// readiness object; only that episode is read, never a readiness score or entry.
    private enum CodingKeys: String, CodingKey {
        case date
        case illness
        case activeWorkout
        case programmeHeader
        case coaching
        case legacyReadiness = "readiness"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(String.self, forKey: .date)
        activeWorkout = try container.decodeIfPresent(WorkoutDetail.self, forKey: .activeWorkout)
        programmeHeader = try container.decodeIfPresent(
            ProgrammeHeader.self, forKey: .programmeHeader
        )
        coaching = try container.decodeIfPresent(CoachingCue.self, forKey: .coaching)
        if let topLevel = try container.decodeIfPresent(IllnessState.self, forKey: .illness) {
            illness = topLevel
        } else {
            illness = try container.decodeIfPresent(
                LegacyIllnessEnvelope.self, forKey: .legacyReadiness
            )?.illness
        }
    }

    /// Encodes only the current top-level shape; the legacy `readiness` envelope is accepted on
    /// decode but never emitted.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(date, forKey: .date)
        try container.encodeIfPresent(illness, forKey: .illness)
        try container.encodeIfPresent(activeWorkout, forKey: .activeWorkout)
        try container.encodeIfPresent(programmeHeader, forKey: .programmeHeader)
        try container.encodeIfPresent(coaching, forKey: .coaching)
    }
}

/// The server's illness episode state for a date. A start survives days; only "I'm better" ends it.
public struct IllnessState: Codable, Equatable, Sendable {
    public let active: Bool
    public let startedOn: String?
    public let dayCount: Int?

    public init(active: Bool, startedOn: String?, dayCount: Int?) {
        self.active = active
        self.startedOn = startedOn
        self.dayCount = dayCount
    }
}

// MARK: - History

/// A page of completed-session summaries. `total`, `limit` and `offset` echo the request, so the
/// client pages from server counts instead of deriving them.
public struct HistoryResponse: Decodable, Sendable {
    public let total: Int
    public let limit: Int
    public let offset: Int
    public let sessions: [HistorySession]
}

/// One completed session in full: its totals, per-set rows and the Apple heart-rate observations
/// linked to it. Display only: every training judgement stays on the server.
public struct HistoryDetail: Decodable {
    public let sessionId: String
    public let workoutId: String?
    public let occurredOn: String
    public let workoutLabel: String?
    public let sessionType: String?
    public let dayGuess: String?
    public let setCount: Int?
    public let workingSetCount: Int?
    public let exerciseCount: Int?
    public let mainLifts: [String]?
    public let tonnageKg: Double?
    public let durationMin: Double?
    public let durationBasis: String?
    public let sets: [HistoryDetailSet]?
    /// Apple's own average and peak for the workout linked to this session; nil when no workout
    /// is linked, so "not recorded" never renders as a zero.
    public let heartRate: HistoryHeartRate?
    /// Average and peak during each exercise's block, from the workout's heart-rate samples.
    /// Display only: it includes rest between the exercise's sets and never feeds training.
    public let exerciseHeartRates: [HistoryExerciseHeartRate]?
    /// Display-only recovery values. They track effort rather than recovery capacity, so the
    /// caveat travels with them and nothing reads them back.
    public let hrRecovery: HistoryRecovery?
}

/// Recovery values measured after the final set. They track effort rather than recovery capacity,
/// so the server's `caveat` must travel with them; nothing reads them back.
public struct HistoryRecovery: Decodable {
    public let setsWithValue: Int?
    public let caveat: String?
    public let finalSet: HistoryFinalSetRecovery?
}

/// Heart-rate recovery at 60 s and 120 s after the final set. Either horizon may be missing; a nil
/// value means "not recorded", never zero.
public struct HistoryFinalSetRecovery: Decodable {
    public let hrEndBpm: Int?
    public let hrr60Bpm: Int?
    public let hrr120Bpm: Int?

    /// "−22 bpm at 1 min, −31 at 2 min · from the final set"; nil when neither horizon exists.
    public var summary: String? {
        var parts: [String] = []
        if let hrr60Bpm { parts.append(Self.phrase(hrr60Bpm, minutes: 1)) }
        if let hrr120Bpm { parts.append(Self.phrase(hrr120Bpm, minutes: 2)) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + " · from the final set"
    }

    private static func phrase(_ value: Int, minutes: Int) -> String {
        let signed = "\(value > 0 ? "−" : "")\(abs(value)) bpm"
        return "\(signed) at \(minutes) min"
    }
}

/// Apple's average and peak heart rate for the workout linked to a session. Nil when no workout is
/// linked, so "not recorded" never renders as a zero.
public struct HistoryHeartRate: Decodable {
    public let avgBpm: Int?
    public let maxBpm: Int?
    public let activityType: String?
    public let source: String?

    /// "128 avg / 165 max bpm", or whichever half Apple recorded; nil when neither exists.
    public var summary: String? {
        switch (avgBpm, maxBpm) {
        case let (avg?, max?): return "\(avg) avg / \(max) max bpm"
        case let (avg?, nil): return "\(avg) avg bpm"
        case let (nil, max?): return "\(max) max bpm"
        case (nil, nil): return nil
        }
    }
}

/// The average and peak heart rate during one exercise's block, from the linked workout's samples.
/// It includes rest between the exercise's sets and never feeds training.
public struct HistoryExerciseHeartRate: Decodable, Identifiable {
    public let exerciseId: String
    public let avgBpm: Int?
    public let maxBpm: Int?
    public let samples: Int?

    public var id: String { exerciseId }

    /// "132 avg / 158 max bpm", or whichever half the samples support; nil when neither exists.
    public var summary: String? {
        switch (avgBpm, maxBpm) {
        case let (avg?, max?): return "\(avg) avg / \(max) max bpm"
        case let (avg?, nil): return "\(avg) avg bpm"
        case let (nil, max?): return "\(max) max bpm"
        case (nil, nil): return nil
        }
    }
}

/// One performed set inside a history detail, formatted for display. A nil `loadKg` renders as
/// bodyweight, and heart-rate recovery stays a descriptive value only.
public struct HistoryDetailSet: Decodable, Identifiable {
    public let setId: Int?
    public let exerciseId: String
    public let loadKg: Double?
    public let reps: Int?
    public let rir: Int?
    public let velocityMps: Double?
    /// Heart-rate drop 60 s after this set. Display only: it tracks effort, not recovery, which
    /// is why the label carries the caveat instead of a rating.
    public let hrr60Bpm: Int?

    public var id: String { "\(setId ?? 0)-\(exerciseId)" }

    public var summary: String {
        let load = loadKg.map { String(format: "%.1f kg", $0) } ?? "bodyweight"
        let reps = reps.map(String.init) ?? "?"
        var value = "\(load) × \(reps)"
        if let rir { value += " · RIR \(rir)" }
        if let velocityMps, velocityMps > 0 {
            value += " · \(String(format: "%.2f", velocityMps)) m/s"
        }
        if let hrr60Bpm {
            value += " · HRR \(hrr60Bpm > 0 ? "−" : "") \(abs(hrr60Bpm)) bpm"
        }
        return value
    }
}

/// One completed session's summary row in the history list.
public struct HistorySession: Decodable, Identifiable, Sendable {
    public let sessionId: String
    public let occurredOn: String
    public let sessionType: String?
    public let workoutLabel: String?
    public let setCount: Int?
    public let workingSetCount: Int?
    public let tonnageKg: Double?
    public let durationMin: Double?
    public let durationBasis: String?
    public let mainLifts: [String]?
    // SQLite stores this as 0/1 and the server passes it through as an integer.
    public let needsReview: Int?

    public var id: String { sessionId }
}

// MARK: - Server error envelope

/// The server's error envelope. `code` is the stable machine-readable reason, while `fields` and
/// `details` carry per-field validation text and extra conflict context when the server has them.
public struct ServerErrorBody: Decodable {
    public let error: String
    public let code: String?
    public let fields: [String: String]?
    public let details: [String: JSONValue]?
}
