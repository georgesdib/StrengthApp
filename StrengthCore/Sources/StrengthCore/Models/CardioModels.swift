import Foundation

/// Payload for the authenticated cardio overview (C6b).
public struct CardioWeek: Decodable, Identifiable, Equatable {
    public var id: String { isoWeek }
    public let isoWeek: String
    public let workouts: Int
    public let totalMinutes: Double
    public let equivalentMinutes: Double
    public let moderateMinutes: Double
    public let vigorousMinutes: Double
    public let resistanceMinutes: Double
    public let unclassifiedMinutes: Double
}

/// Rolling cardio totals for one window key, already classified by the server into moderate,
/// vigorous and equivalent minutes.
public struct CardioRolling: Decodable, Equatable {
    public let totalMinutes: Double
    public let equivalentMinutes: Double
    public let moderateMinutes: Double
    public let vigorousMinutes: Double
    public let unclassifiedMinutes: Double
}

/// One recent cardio workout as the server lists it. `hidden` marks an activity the owner excluded
/// from the totals.
public struct CardioRecentWorkout: Decodable, Identifiable, Equatable {
    public let id: String
    public let activity: String
    public let startedAt: String
    public let minutes: Int
    public let source: String?
    public let hidden: Bool
}

/// The cardio summary: recent weeks, rolling windows keyed by window length, and the timestamp of
/// the latest imported workout.
public struct CardioSummaryBody: Decodable, Equatable {
    public let weeks: [CardioWeek]
    public let rolling: [String: CardioRolling]
    public let latestWorkoutAt: String?
}

/// The server's time-in-zone assessment for the cardio window.
///
/// The minute values are the server's integrated figures. The coverage fields are optional so an
/// older payload still decodes; they describe how much workout time the samples actually observed.
public struct CardioTimeInZone: Decodable, Equatable {
    public let eligibleWorkouts: Int
    public let coverageShare: Double
    public let moderateMinutes: Double
    public let vigorousMinutes: Double
    public let equivalentMinutes: Double
    public let windowDays: Int
    /// Elapsed time represented by the integrated samples, and the workout time it is drawn from.
    /// Optional so older payloads still decode; the current server always sends them.
    public let coveredMinutes: Double?
    public let workoutMinutes: Double?
    public let unobservedMinutes: Double?
    public let temporalCoverageShare: Double?

    private struct Minutes: Decodable {
        let moderate: Double
        let vigorous: Double
    }

    private struct Window: Decodable {
        let days: Int
    }

    private enum CodingKeys: String, CodingKey {
        case eligibleWorkouts, coverageShare, equivalentMinutes, minutes, window
        case coveredMinutes, workoutMinutes, unobservedMinutes, temporalCoverageShare
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eligibleWorkouts = try container.decode(Int.self, forKey: .eligibleWorkouts)
        coverageShare = try container.decode(Double.self, forKey: .coverageShare)
        equivalentMinutes = try container.decode(Double.self, forKey: .equivalentMinutes)
        let minutes = try container.decode(Minutes.self, forKey: .minutes)
        moderateMinutes = minutes.moderate
        vigorousMinutes = minutes.vigorous
        windowDays = try container.decode(Window.self, forKey: .window).days
        coveredMinutes = try container.decodeIfPresent(Double.self, forKey: .coveredMinutes)
        workoutMinutes = try container.decodeIfPresent(Double.self, forKey: .workoutMinutes)
        unobservedMinutes = try container.decodeIfPresent(Double.self, forKey: .unobservedMinutes)
        temporalCoverageShare = try container.decodeIfPresent(
            Double.self, forKey: .temporalCoverageShare
        )
    }
}

/// The optional assessment block on the cardio payload. It declares no coding keys, so the shared
/// snake-case strategy is what matches `timeInZone`.
public struct CardioAssessment: Decodable, Equatable {
    // No CodingKeys: the client decodes with .convertFromSnakeCase, so an explicit
    // "time_in_zone" key would never match the converted "timeInZone" and the optional would
    // silently decode as nil (the bug this fixes).
    public let timeInZone: CardioTimeInZone?
}

/// The full cardio overview payload: the summary, the recent workout list, and the assessment when
/// the server has enough data to compute one.
public struct CardioActivityPayload: Decodable, Equatable {
    public let summary: CardioSummaryBody
    public let recent: [CardioRecentWorkout]
    public let assessment: CardioAssessment?
}
