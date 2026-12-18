import Foundation

/// One visit to an exercise: the window from its first start to its first end.
///
/// Both devices capture their own exercise starts and ends, and each one used to upload its own
/// pair, so an exercise touched on both devices produced two windows and two completions. A visit
/// is shared state now: the earliest start wins and the earliest end wins, whichever device
/// reported it, so the report sees one window while the sets from both devices still count.
///
/// The key is the plan slot when there is one and the exercise otherwise, which matches how the
/// phone identifies an open exercise.
public struct ExerciseVisit: Codable, Equatable, Sendable {
    public let planItemIndex: Int?
    public let exerciseId: String
    public let startedAt: Date
    public var endedAt: Date?

    public init(
        planItemIndex: Int?,
        exerciseId: String,
        startedAt: Date,
        endedAt: Date? = nil
    ) {
        self.planItemIndex = planItemIndex
        self.exerciseId = exerciseId
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    public var key: String {
        Self.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
    }

    public static func key(planItemIndex: Int?, exerciseId: String) -> String {
        if let planItemIndex { return "item:\(planItemIndex)" }
        return "exercise:\(exerciseId)"
    }
}

/// The shared visit ledger. One visit per exercise key: the earliest start and the earliest end.
///
/// The ledger answers two questions for the device that owns an event: should this start be
/// recorded, and should this end be recorded. "First wins" makes the answer the same on both
/// devices in the normal connected case, so one exercise produces one start and one completion
/// even when the lifter opens it on the phone and finishes it on the watch.
///
/// A start after a visit has ended opens a new visit, which is how going back to an exercise is
/// recorded as its own window. Two devices that both go offline and both end a visit can still
/// upload two completions; that requires no connection between them and is accepted.
public struct ExerciseVisitLedger: Codable, Equatable, Sendable {
    public private(set) var visits: [String: ExerciseVisit]

    public init(visits: [String: ExerciseVisit] = [:]) {
        self.visits = visits
    }

    public func visit(planItemIndex: Int?, exerciseId: String) -> ExerciseVisit? {
        visits[ExerciseVisit.key(planItemIndex: planItemIndex, exerciseId: exerciseId)]
    }

    /// The latest visit per exercise, in a stable order for transport.
    public var all: [ExerciseVisit] {
        visits.values.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.key < rhs.key
        }
    }

    /// True when this device should record the exercise start at `date`.
    ///
    /// The first start owns the visit. A start while the visit is open is the other device
    /// describing the same window, and a start at or before an already-recorded end belongs to
    /// that window rather than to a new one.
    @discardableResult
    public mutating func start(
        planItemIndex: Int?,
        exerciseId: String,
        at date: Date
    ) -> Bool {
        let key = ExerciseVisit.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
        if let existing = visits[key] {
            if let endedAt = existing.endedAt {
                guard date > endedAt else { return false }
            } else {
                return false
            }
        }
        visits[key] = ExerciseVisit(
            planItemIndex: planItemIndex,
            exerciseId: exerciseId,
            startedAt: date
        )
        return true
    }

    /// True when this device should record the exercise end at `date`.
    ///
    /// The first end wins. A later end is the other device closing the same window and is
    /// suppressed; when no visit is known yet the end still records one, because this device is
    /// then the only source and dropping it would lose the window entirely.
    @discardableResult
    public mutating func end(
        planItemIndex: Int?,
        exerciseId: String,
        at date: Date,
        startedAt fallbackStart: Date
    ) -> Bool {
        let key = ExerciseVisit.key(planItemIndex: planItemIndex, exerciseId: exerciseId)
        guard let existing = visits[key] else {
            visits[key] = ExerciseVisit(
                planItemIndex: planItemIndex,
                exerciseId: exerciseId,
                startedAt: min(fallbackStart, date),
                endedAt: max(fallbackStart, date)
            )
            return true
        }
        guard existing.endedAt == nil else { return false }
        visits[key] = ExerciseVisit(
            planItemIndex: existing.planItemIndex,
            exerciseId: existing.exerciseId,
            startedAt: existing.startedAt,
            endedAt: max(date, existing.startedAt)
        )
        return true
    }

    /// Merges a visit reported by the other device: earliest start, earliest end.
    ///
    /// A start later than the recorded end is the other device going back to the exercise, so it
    /// replaces the record. Anything else describes the same window and only contributes its end.
    public mutating func observe(_ remote: ExerciseVisit) {
        let key = remote.key
        guard let existing = visits[key] else {
            visits[key] = remote
            return
        }
        if remote.startedAt > existing.startedAt {
            if let endedAt = existing.endedAt, remote.startedAt > endedAt {
                visits[key] = remote
                return
            }
            visits[key] = ExerciseVisit(
                planItemIndex: existing.planItemIndex,
                exerciseId: existing.exerciseId,
                startedAt: existing.startedAt,
                endedAt: earliestEnd(existing.endedAt, remote.endedAt)
            )
            return
        }
        // The remote start is earlier, or identical: it owns the window's start. Keep an end only
        // when it does not precede that start.
        let start = remote.startedAt
        let end = earliestEnd(existing.endedAt, remote.endedAt)
        visits[key] = ExerciseVisit(
            planItemIndex: remote.planItemIndex,
            exerciseId: remote.exerciseId,
            startedAt: start,
            endedAt: end.flatMap { $0 >= start ? $0 : nil }
        )
    }

    public mutating func observe(_ remotes: [ExerciseVisit]) {
        for visit in remotes { observe(visit) }
    }

    public mutating func clear() {
        visits.removeAll()
    }

    private func earliestEnd(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (left?, right?): return min(left, right)
        case let (left?, nil): return left
        case let (nil, right?): return right
        case (nil, nil): return nil
        }
    }
}
