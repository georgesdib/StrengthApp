import Foundation

/// The watch's durable record for one execution session (contract §11).
///
/// Stored inside `OfflineCapture` so the session snapshot, its revision, the rest interval and
/// the finish intent survive suspension and relaunch alongside the operation queue. HealthKit
/// workout identity is the `sessionUUID`; the server never learns it.
public struct ActiveSet: Codable, Equatable, Sendable {
    /// Also the idempotency key of the add-set request and the `local_set_id` of its events.
    public var localSetID: String
    /// -1 for an addition, which has no plan slot.
    public var planItemIndex: Int
    /// The performed exercise; nil in older records, where the plan item was the exercise.
    public var exerciseId: String?
    public var setIndex: Int
    public var startedAt: Date
    /// The lifter's adjustments, persisted so a termination mid-set does not lose them.
    public var loadKg: Double?
    public var reps: Int?

    public init(
        localSetID: String,
        planItemIndex: Int,
        exerciseId: String? = nil,
        setIndex: Int,
        startedAt: Date,
        loadKg: Double? = nil,
        reps: Int? = nil
    ) {
        self.localSetID = localSetID
        self.planItemIndex = planItemIndex
        self.exerciseId = exerciseId
        self.setIndex = setIndex
        self.startedAt = startedAt
        self.loadKg = loadKg
        self.reps = reps
    }
}

/// Health finalisation for a session finished on the phone. The watch is the device holding the
/// heart-rate and energy samples, so it saves the workout even though it did not finish the
/// session; the record survives a relaunch so a failed save can be retried.
public struct RemoteHealthFinalization: Codable, Equatable, Sendable {
    public var endedAt: Date
    public var sessionRpe: Double?
    public var hkState: HealthKitSaveState
    public var hkAttempts: Int?
    public var effortState: EffortDeliveryState?
    public var effortAttempts: Int?
    public var noticeDismissed: Bool?
    /// The phone wrote its minimal fallback; the session is in Health without the watch's HR.
    public var savedByPhone: Bool?

    public init(
        endedAt: Date,
        sessionRpe: Double?,
        hkState: HealthKitSaveState = .pending,
        hkAttempts: Int? = 0,
        effortState: EffortDeliveryState? = nil,
        effortAttempts: Int? = 0,
        noticeDismissed: Bool? = false,
        savedByPhone: Bool? = nil
    ) {
        self.endedAt = endedAt
        self.sessionRpe = sessionRpe
        self.hkState = hkState
        self.hkAttempts = hkAttempts
        self.effortState = effortState
        self.effortAttempts = effortAttempts
        self.noticeDismissed = noticeDismissed
        self.savedByPhone = savedByPhone
    }
}

/// The watch's persisted record of the active session, written before anything reaches the server.
public struct WatchSessionRecord: Codable, Equatable, Sendable {
    public var sessionUUID: String
    /// The server device that owns this execution, as provenance for the ledger. Optional so a
    /// record written before the ledger still decodes.
    public var deviceId: String?
    public var startedAt: Date
    /// The plan revision the snapshot was built from. The watch never writes plan content.
    public var planRevision: Int?
    /// The derived server offset, persisted so a relaunch keeps honest timestamps.
    public var clockOffsetSeconds: TimeInterval?
    public var rest: RestInterval?
    public var finish: FinishIntent?
    /// The set the lifter explicitly began, before it is logged.
    public var activeSet: ActiveSet?
    /// The exercise the lifter selected from the list, persisted so a relaunch returns to it.
    public var selectedItemIndex: Int?
    /// Set when a set was preserved off-plan because the phone changed the item while offline.
    public var offPlanNoted: Bool?
    /// The plan item whose exercise is currently in progress, for exercise telemetry.
    public var exerciseItemIndex: Int?
    /// The shared exercise visits, so a start or end the phone already recorded is not repeated.
    public var exerciseVisits: [ExerciseVisit]?
    /// The shared form ratings, so the phone's rating is not repeated here and can be shown.
    public var formRatings: [ExerciseFormRating]?
    /// local set id -> server set id, learned when the add-set is acknowledged. Used to attach
    /// `set_id` to telemetry and to correct or remove the right confirmed set.
    public var eventSetIDs: [String: Int]?
    /// The most recently acknowledged local set, so the wrist can offer one correction target.
    public var lastConfirmedLocalSetID: String?
    /// The latest server-confirmed execution view. The watch merges it by watermark and never
    /// authors a substitution or addition (DEC-RESOLVER-23).
    public var execution: ExecutionView?
    /// Set when the phone said this session ended while the watch was running it (possibly
    /// offline). It keeps a relaunch from resuming a workout the phone already finished; the
    /// server's status replaces the reason when the watch next reconciles.
    public var remotelyEndedStatus: String?
    /// The Health save the watch owns for a phone-finished session. Independent of `finish`,
    /// which is the watch's own server finish.
    public var remoteHealth: RemoteHealthFinalization?
    /// The workout's pause state (#57), owned by the device that started the session and
    /// mirrored by the other. Optional so a record written before pause existed still decodes;
    /// the engine derives the owner for such a record on first use.
    public var pause: WorkoutPauseState?

    public init(
        sessionUUID: String,
        deviceId: String? = nil,
        startedAt: Date,
        planRevision: Int? = nil,
        clockOffsetSeconds: TimeInterval? = nil,
        rest: RestInterval? = nil,
        finish: FinishIntent? = nil,
        activeSet: ActiveSet? = nil,
        eventSetIDs: [String: Int]? = nil,
        lastConfirmedLocalSetID: String? = nil,
        selectedItemIndex: Int? = nil,
        exerciseItemIndex: Int? = nil,
        offPlanNoted: Bool? = nil,
        execution: ExecutionView? = nil,
        exerciseVisits: [ExerciseVisit]? = nil,
        formRatings: [ExerciseFormRating]? = nil,
        remotelyEndedStatus: String? = nil,
        remoteHealth: RemoteHealthFinalization? = nil,
        pause: WorkoutPauseState? = nil
    ) {
        self.sessionUUID = sessionUUID
        self.deviceId = deviceId
        self.startedAt = startedAt
        self.planRevision = planRevision
        self.clockOffsetSeconds = clockOffsetSeconds
        self.rest = rest
        self.finish = finish
        self.activeSet = activeSet
        self.eventSetIDs = eventSetIDs
        self.lastConfirmedLocalSetID = lastConfirmedLocalSetID
        self.selectedItemIndex = selectedItemIndex
        self.exerciseItemIndex = exerciseItemIndex
        self.exerciseVisits = exerciseVisits
        self.formRatings = formRatings
        self.offPlanNoted = offPlanNoted
        self.execution = execution
        self.remotelyEndedStatus = remotelyEndedStatus
        self.remoteHealth = remoteHealth
        self.pause = pause
    }

    public var clock: ServerClock? {
        clockOffsetSeconds.map(ServerClock.init(offset:))
    }

    /// The session's clock domain: every timestamp stored for this session was captured in
    /// server-adjusted terms, so all durations must be measured with this now.
    public func serverNow(at local: Date) -> Date {
        clock?.serverNow(from: local) ?? local
    }

    /// Elapsed session time measured in server-adjusted terms, so a fast or slow watch clock
    /// cannot distort it (contract §8), and excluding paused time (#57): the clock freezes
    /// while the workout is paused.
    public func elapsedSeconds(at local: Date) -> TimeInterval {
        let now = serverNow(at: local)
        guard let pause else { return max(0, now.timeIntervalSince(startedAt)) }
        return pause.activeElapsedSeconds(startedAt: startedAt, at: now)
    }

    /// Duration of the set in progress, in the same clock domain as its `startedAt`, excluding
    /// any pause the set spanned (#57).
    public func setDuration(setStartedAt: Date, at local: Date) -> TimeInterval {
        let now = serverNow(at: local)
        let paused = pause?.pausedSeconds(from: setStartedAt, to: now, at: now) ?? 0
        return max(0, now.timeIntervalSince(setStartedAt) - paused)
    }

    /// Remaining rest, measured against a server-adjusted now so a non-zero offset cannot finish
    /// a rest early or extend it.
    public func restRemaining(at local: Date) -> TimeInterval? {
        guard let rest, rest.isOpen else { return nil }
        return rest.remaining(at: serverNow(at: local))
    }

    public func restIsComplete(at local: Date) -> Bool {
        guard let rest, rest.isOpen else { return false }
        return rest.isComplete(at: serverNow(at: local))
    }
}
