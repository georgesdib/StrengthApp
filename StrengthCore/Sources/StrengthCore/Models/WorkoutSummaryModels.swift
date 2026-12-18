import Foundation

/// AFC-2i: the completed-workout summary envelope returned by the iOS facade. Every value here
/// is displayed from the server payload; the client never derives a ratio or judgement.
public struct WorkoutSummaryEnvelope: Decodable {
    public let summary: WorkoutSummary

    public init(summary: WorkoutSummary) {
        self.summary = summary
    }
}

/// The completed-workout report for one session. Every value is displayed from the server payload;
/// the client never derives a ratio or a judgement of its own.
public struct WorkoutSummary: Decodable {
    public let workoutId: String?
    public let sessionId: String?
    public let forDate: String?
    public let sessionType: String?
    public let status: String?
    public let adherence: WorkoutAdherence?
    public let vbt: WorkoutVBT?
    public let feedback: WorkoutFeedback?
    public let quality: WorkoutSummaryQuality?
    public let evidence: [WorkoutEvidence]?
    /// AFC-2i: at most one deterministic per-workout observation. Nil means the server found
    /// nothing that qualified; the report must not substitute its own.
    public let observation: WorkoutObservation?
    /// Late-reconciliation state (D8). While `open`, the finished session is not final: another
    /// device's events are still expected and the totals may grow.
    public let reconciliation: WorkoutReconciliation?
}

/// Late-reconciliation state for a finished session. While `state` is `open` the totals are not
/// final: another device's events are still expected and the session may still grow.
public struct WorkoutReconciliation: Decodable, Equatable {
    public let state: String
    public let pendingDevices: [String]
    public let closesAt: String?

    private enum CodingKeys: String, CodingKey {
        case state
        case pendingDevices
        case closesAt
    }

    public init(state: String, pendingDevices: [String] = [], closesAt: String? = nil) {
        self.state = state
        self.pendingDevices = pendingDevices
        self.closesAt = closesAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(String.self, forKey: .state)
        pendingDevices = try container.decodeIfPresent([String].self, forKey: .pendingDevices) ?? []
        closesAt = try container.decodeIfPresent(String.self, forKey: .closesAt)
    }

    public var isOpen: Bool { state == "open" }

    public var pendingLabel: String {
        guard !pendingDevices.isEmpty else { return "Apple Watch data pending" }
        return "Apple Watch data pending"
    }
}

/// At most one deterministic per-workout observation from the server. Its absence means nothing
/// qualified; the report must not substitute an observation of its own.
public struct WorkoutObservation: Decodable {
    public let family: String?
    public let text: String
    public let gate: String?
    public let n: Int?
    public let evidenceId: String?
    public let limitations: [String]?
    public let basis: String?
}

/// The server's adherence verdict for a completed workout, covering both the original plan and the
/// plan as finally executed.
public struct WorkoutAdherence: Decodable {
    /// The server sends a number here; declaring it String made every report undecodable.
    public let version: Int?
    public let status: String
    public let reason: String?
    public let original: AdherenceView?
    public let finalPlan: AdherenceView?
    public let changes: AdherenceChanges?
    public let quality: AdherenceQuality?

    enum CodingKeys: String, CodingKey {
        case version, status, reason, original, changes, quality
        case finalPlan = "finalPlan"
    }
}

/// One adherence view, for either the original or the final plan: set completion plus rep, load and
/// RIR attainment with the per-exercise rows.
public struct AdherenceView: Decodable {
    public let view: String?
    public let status: String
    public let prescribedSets: Int?
    public let performedSets: Int?
    public let matchedSets: Int?
    public let missingSets: Int?
    public let extraSets: Int?
    public let unattributablePlannedSets: Int?
    public let warmUpSetsExcluded: Int?
    public let setCompletion: AdherenceRatio?
    public let reps: AdherenceAttainment?
    public let load: AdherenceAttainment?
    public let rir: AdherenceAttainment?
    public let exercises: [AdherenceExercise]?
    public let quality: AdherenceViewQuality?
}

/// A server-computed ratio with its numerator and denominator, so a reader never re-derives the
/// fraction.
public struct AdherenceRatio: Decodable {
    public let numerator: Int?
    public let denominator: Int?
    public let ratio: Double?
}

/// Attainment of one target, such as reps, load or RIR, with its deviation measures and the counts
/// that could not be evaluated.
public struct AdherenceAttainment: Decodable {
    public let attainment: AdherenceRatio?
    public let evaluatedSets: Int?
    public let withinTarget: Int?
    public let belowTarget: Int?
    public let aboveTarget: Int?
    public let atTarget: Int?
    public let unavailableSets: Int?
    public let meanAbsoluteDeviationKg: Double?
    public let meanDeviation: Double?
}

/// One exercise's adherence row within an adherence view.
public struct AdherenceExercise: Decodable, Identifiable {
    public let exerciseId: String
    public let exerciseName: String?
    public let plannedSets: Int?
    public let performedSets: Int?
    public let matchedSets: Int?
    public let missingSets: Int?
    public let extraSets: Int?
    public let setCompletion: AdherenceRatio?
    public let reps: AdherenceAttainment?
    public let load: AdherenceAttainment?
    public let rir: AdherenceAttainment?
    public let status: String?
    public let attributable: Bool?
    public let limitations: [String]?

    public var id: String { exerciseId }
}

/// The plan changes the server detected between the original plan and the executed session.
public struct AdherenceChanges: Decodable {
    public let swapped: [AdherenceChange]?
    public let added: [AdherenceChange]?
    public let removed: [AdherenceChange]?
    public let setCountChanged: [AdherenceChange]?
    public let targetsChanged: [AdherenceChange]?
}

/// One recorded plan change. Which fields are populated depends on the kind of change: swap, add,
/// removal, set-count change or target change.
public struct AdherenceChange: Decodable, Identifiable {
    public let planItemIndex: Int?
    public let exerciseId: String?
    public let fromExerciseId: String?
    public let toExerciseId: String?
    public let sets: Int?

    public var id: String {
        [String(planItemIndex ?? -1), exerciseId ?? "", fromExerciseId ?? "", toExerciseId ?? ""]
            .joined(separator: "-")
    }
}

/// Quality flags for the adherence computation, such as a modified plan or sets that could not be
/// attributed to a slot.
public struct AdherenceQuality: Decodable {
    public let planModified: Bool?
    public let legacyPlanWithoutOrderIndex: Bool?
    public let warmUpSetsExcluded: Int?
    public let ambiguousStatusSets: Int?
    public let setsWithoutRir: Int?
    public let unmatchedSets: AdherenceQualityPair?
    public let ambiguousAttribution: AdherenceQualityPair?
    public let unattributablePlannedSets: AdherenceQualityPair?
    public let unavailableMetrics: [String]?
}

/// A quality count broken out by original and final plan.
public struct AdherenceQualityPair: Decodable {
    public let original: Int?
    public let finalPlan: Int?
}

/// Quality counts scoped to a single adherence view.
public struct AdherenceViewQuality: Decodable {
    public let unmatchedSets: Int?
    public let ambiguousAttribution: Int?
    public let mismatchedAttribution: Int?
    public let staleAttribution: Int?
    public let addedExerciseSets: Int?
    public let removedExerciseSets: Int?
    public let unattributableItems: Int?
    public let unavailableMetrics: [String]?
}

/// The server's velocity-based-training assessment for a workout, with its status, reason and the
/// per-exercise detail when the assessment applies.
public struct WorkoutVBT: Decodable {
    public let status: String
    public let reason: String?
    public let exercises: [VBTExercise]?
    public let quality: VBTQuality?
}

/// One exercise's velocity adherence: signed deltas from the prescribed targets, within-band
/// counts, and mean actual versus prescribed RIR.
public struct VBTExercise: Decodable, Identifiable {
    public let exerciseId: String
    public let sets: Int?
    public let comparableSets: Int?
    public let excludedSets: Int?
    public let meanSignedDeltaMps: Double?
    public let medianSignedDeltaMps: Double?
    public let meanAbsoluteErrorMps: Double?
    public let withinCalibrationBand: AdherenceRatio?
    public let aboveTarget: AdherenceRatio?
    public let belowTarget: AdherenceRatio?
    public let atTarget: AdherenceRatio?
    public let meanActualRir: Double?
    public let meanPrescribedRir: Double?

    public var id: String { exerciseId }
}

/// Coverage counts for the VBT assessment, showing which sets had usable velocity and why the rest
/// were excluded.
public struct VBTQuality: Decodable {
    public let loggedSets: Int?
    public let workingSets: Int?
    public let setsWithVelocity: Int?
    public let setsWithValidVelocity: Int?
    public let targetSets: Int?
    public let comparableSets: Int?
    public let excludedSets: Int?
    public let extraSets: Int?
    public let targetMetadata: [String: Int]?
    public let reasons: [String: Int]?
}

/// The owner's post-session feedback and the server's derived session load.
public struct WorkoutFeedback: Decodable {
    public let srpe: Double?
    public let durationMin: Double?
    public let durationSource: String?
    public let sessionLoadAu: Double?
    public let sessionLoadStatus: JSONValue?
    public let productivity: Int?
}

/// The report's quality flags and coverage percentages, so a reader can see how complete the data
/// behind it was.
public struct WorkoutSummaryQuality: Decodable {
    public let flags: [WorkoutQualityFlag]?
    public let coverage: WorkoutQualityCoverage?
}

/// One quality flag on a summary: a stable code with an optional human detail.
public struct WorkoutQualityFlag: Decodable, Identifiable {
    public let code: String
    public let detail: String?

    public var id: String { code }
}

/// The share of the session that carried RIR and e1RM data.
public struct WorkoutQualityCoverage: Decodable {
    public let rir: Double?
    public let e1rm: Double?
}

/// One piece of server evidence cited by the report, with its window, sample size and limitations.
public struct WorkoutEvidence: Decodable, Identifiable {
    public let evidenceId: String
    public let source: String
    public let sourceIds: [String]?
    public let window: WorkoutEvidenceWindow?
    public let unit: String?
    public let n: Int?
    public let comparability: String?
    public let gate: String?
    public let qualityFlags: [String]?
    public let limitations: [String]?

    public var id: String { evidenceId }
}

/// The time window an evidence item was drawn from.
public struct WorkoutEvidenceWindow: Decodable {
    public let start: String?
    public let end: String?
}
