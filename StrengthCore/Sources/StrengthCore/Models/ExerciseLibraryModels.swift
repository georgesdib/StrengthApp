import Foundation

/// One exercise's catalogue detail: its properties, whether e1RM applies, and the e1RM series when
/// it does. `e1rmReason` explains an inapplicable or unavailable estimate.
public struct ExerciseDetailResponse: Codable {
    public let exercise: ExerciseDetailSummary
    /// The athlete's persistent setup note for this exercise, when the server has one. Older
    /// servers omit the field; an empty or nil value means no note.
    public let note: String?
    public let properties: [String: JSONValue]
    public let e1rmApplicable: Bool
    public let e1rm: ExerciseE1RMResponse?
    public let e1rmReason: String?

    /// A copy carrying a locally saved note while the server acknowledges it.
    public func withNote(_ note: String?) -> ExerciseDetailResponse {
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ExerciseDetailResponse(
            exercise: exercise,
            note: trimmed.isEmpty ? nil : trimmed,
            properties: properties,
            e1rmApplicable: e1rmApplicable,
            e1rm: e1rm,
            e1rmReason: e1rmReason
        )
    }
}

/// A phone-authored setup note update for one exercise.
public struct ExerciseNoteRequest: Codable, Equatable, Sendable {
    public let note: String

    public init(note: String) {
        self.note = note
    }
}

/// The server's answer after storing or clearing one setup note.
public struct ExerciseNoteResponse: Codable, Equatable, Sendable {
    public let exerciseId: String
    public let note: String
    public let updatedAt: String?

    public init(exerciseId: String, note: String, updatedAt: String?) {
        self.exerciseId = exerciseId
        self.note = note
        self.updatedAt = updatedAt
    }
}

/// The exercise identity carried by a detail response.
public struct ExerciseDetailSummary: Codable, Equatable {
    public let id: String
    public let display: String
    public let pattern: String?
    public let source: String?
}

/// The server's e1RM series for one exercise, with the basis, decay and calibration it was
/// computed under, plus its points, degraded points and breaks.
public struct ExerciseE1RMResponse: Codable {
    public let exerciseId: String
    public let from: String
    public let to: String
    public let basis: String
    public let decay: String
    public let calibration: String
    public let points: [ExerciseE1RMPoint]
    public let degraded: [ExerciseE1RMDegraded]
    public let breaks: [ExerciseE1RMBreak]
    public let summary: ExerciseE1RMSummary
}

/// One dated e1RM estimate with the rolling median and window size behind it.
public struct ExerciseE1RMPoint: Codable, Identifiable {
    public let date: String
    public let kg: Double
    public let rollingMedianKg: Double
    public let nWindow: Int

    public var id: String { date }
}

/// An e1RM estimate the server marked as degraded, with its quality level and the reason.
public struct ExerciseE1RMDegraded: Codable, Identifiable {
    public let date: String
    public let kg: Double
    public let quality: String
    public let reason: String

    public var id: String { "\(date)-\(quality)" }
}

/// A gap in the e1RM series, with the reason the server recorded for it.
public struct ExerciseE1RMBreak: Codable, Identifiable {
    public let date: String
    public let reason: String

    public var id: String { "\(date)-\(reason)" }
}

/// The server's summary of an e1RM series: latest and best values, the recent median and the trend
/// statement. Nil values mean the server had no qualifying data, not zero.
public struct ExerciseE1RMSummary: Codable {
    public let n: Int
    public let status: String
    public let latest: ExerciseE1RMValue?
    public let best: ExerciseE1RMValue?
    public let recentMedianKg: Double?
    public let changeFromMedianKg: Double?
    public let trendStatement: String?
}

/// One dated e1RM value used as a reference point, such as the latest or the best.
public struct ExerciseE1RMValue: Codable, Equatable {
    public let date: String
    public let kg: Double
}

/// A page of history for one exercise, including the exercises folded into it and the paging
/// envelope (`total`, `limit`, `offset`, `hasMore`).
public struct ExerciseHistoryResponse: Codable {
    public let exerciseId: String
    public let includedExercises: [ExerciseHistoryIncluded]
    public let limit: Int
    public let offset: Int
    public let total: Int
    public let hasMore: Bool
    public let start: String?
    public let end: String?
    public let sessions: [ExerciseHistorySession]
}

/// An exercise whose sets are folded into this history, for example a substituted variant.
public struct ExerciseHistoryIncluded: Codable, Identifiable, Equatable {
    public let id: String
    public let display: String
}

/// One session's sets for the requested exercise, grouped under the session they belong to.
public struct ExerciseHistorySession: Codable, Identifiable, Equatable {
    public let sessionId: String
    public let occurredOn: String
    public let sessionType: String?
    public let sets: [ExerciseHistorySet]

    public var id: String { sessionId }
}

/// One performed set in an exercise history row, formatted for display. A nil load renders as
/// bodyweight.
public struct ExerciseHistorySet: Codable, Identifiable, Equatable {
    public let setIndex: Int
    public let loadKg: Double?
    public let loadBasis: String?
    public let reps: Int?
    public let repsUnit: String?
    public let rir: Int?
    public let tonnageKg: Double?

    public var id: Int { setIndex }

    public var summary: String {
        let load = loadKg.map { "\(String(format: "%.1f", $0)) kg" } ?? "bodyweight"
        let reps = reps.map(String.init) ?? "?"
        var parts = ["\(load) × \(reps)"]
        if let rir { parts.append("RIR \(rir)") }
        if let loadBasis, loadBasis != "external" { parts.append(loadBasis) }
        return parts.joined(separator: " · ")
    }
}
