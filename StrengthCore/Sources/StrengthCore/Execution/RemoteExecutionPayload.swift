import Foundation

/// The payload the phone pushes over WatchConnectivity after a plan edit or a phone-started
/// workout. It is a nudge with content: the watch applies it only when it is newer and only at an
/// idle point (contract §10.2), and adopts it as its own session only when it has none.
public struct RemoteExecutionPayload: Codable, Sendable {
    public static let schemaVersion = 2

    public let schema: Int
    public let workoutId: String
    public let status: String
    public let planRevision: Int
    public let ownerDeviceId: String?
    /// The server's start instant, so a watch that adopts a phone-started workout measures
    /// elapsed time from the real start rather than from the push. Missing on older payloads.
    public let startedAt: String?
    public let plan: PrescriptionPlan
    /// The server-confirmed execution view at push time. The watch applies it only when the
    /// watermark is at least as new as its own (DEC-RESOLVER-23).
    public let execution: ExecutionView?
    /// The phone's server-confirmed sets at push time. The execution view carries plan changes,
    /// not performed work, so without this a watch running a phone-started session shows the plan
    /// and its own sets but never the sets logged on the phone. Missing on older payloads.
    public let sets: [WorkoutSet]?
    /// The shared exercise-visit ledger. The watch uses it to suppress a start or end the phone
    /// already recorded for the same visit. Missing on older payloads.
    public let visits: [ExerciseVisit]?
    /// The shared form ratings. The watch uses them to suppress a second rating for the same
    /// exercise and to name the value recorded on the phone. Missing on older payloads.
    public let ratings: [ExerciseFormRating]?
    /// Server set ids the phone removed from this workout. A union cannot express a deletion, so
    /// the phone names the rows and the watch drops exactly those (review P2). Optional and
    /// additive: an older phone sends none, and an older watch ignores the key.
    public let removedSetIds: [Int]?
    /// The workout's pause state (#57). The watch mirrors it when the phone owns the pause and
    /// ignores its own state echoed back. Optional and additive: an older phone sends none,
    /// and an older watch ignores the key.
    public let pause: WorkoutPauseState?

    public init(
        workoutId: String,
        status: String,
        planRevision: Int,
        ownerDeviceId: String?,
        plan: PrescriptionPlan,
        startedAt: String? = nil,
        execution: ExecutionView? = nil,
        sets: [WorkoutSet]? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil,
        removedSetIds: [Int]? = nil,
        pause: WorkoutPauseState? = nil
    ) {
        self.schema = Self.schemaVersion
        self.workoutId = workoutId
        self.status = status
        self.planRevision = planRevision
        self.ownerDeviceId = ownerDeviceId
        self.plan = plan
        self.startedAt = startedAt
        self.execution = execution
        self.sets = sets
        self.visits = visits
        self.ratings = ratings
        self.removedSetIds = removedSetIds
        self.pause = pause
    }

    public init?(
        workout: WorkoutDetail,
        revision: Int,
        execution: ExecutionView? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil,
        removedSetIds: [Int]? = nil,
        pause: WorkoutPauseState? = nil
    ) {
        guard let plan = workout.plan else { return nil }
        self.init(
            workoutId: workout.workoutId,
            status: workout.status,
            planRevision: revision,
            ownerDeviceId: workout.ownerDeviceId,
            plan: plan,
            startedAt: workout.startedAt,
            execution: execution,
            // Local-only rows have no server identity yet; the watch must never treat one as
            // recorded work.
            sets: workout.sets?.filter { !$0.isPendingLocal },
            visits: visits,
            ratings: ratings,
            removedSetIds: removedSetIds,
            pause: pause
        )
    }

    public func encodedString() -> String? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(_ string: String) -> RemoteExecutionPayload? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let data = string.data(using: .utf8),
              let payload = try? decoder.decode(RemoteExecutionPayload.self, from: data),
              payload.schema == schemaVersion else {
            return nil
        }
        return payload
    }
}
