import Foundation

/// The device that started — and therefore owns the authoritative record of — a workout's pause
/// state (#57).
///
/// Both devices can initiate Pause/Resume while they are connected: the non-owning device sends
/// a `PauseControlRequest` and the owner applies the transition, records the event and mirrors
/// the resulting state back. The owner is the only writer of pause intervals and server events.
public enum PauseOwner: String, Codable, Equatable, Sendable {
    case phone
    case watch
}

/// A best-effort request from the non-owning device asking the owner to pause or resume an active
/// workout (#57). The owner validates it against the current workout and own pause state before
/// applying the same transition it would apply for a local tap; a stale request is ignored.
public struct PauseControlRequest: Codable, Equatable, Sendable {
    /// The requested transition.
    public enum Action: String, Codable, Equatable, Sendable {
        case pause
        case resume
    }

    /// The `kind` value in the WatchConnectivity user-info message.
    public static let messageKind = "pause_control"

    public let requestId: String
    public let workoutId: String
    public let action: Action

    public init(
        requestId: String = UUID().uuidString.lowercased(),
        workoutId: String,
        action: Action
    ) {
        self.requestId = requestId
        self.workoutId = workoutId
        self.action = action
    }

    /// The queued WatchConnectivity user-info body. Direct primitive keys keep the message tiny
    /// and let either side decode it without sharing a JSON fixture.
    public var message: [String: Any] {
        [
            "kind": Self.messageKind,
            "request_id": requestId,
            "workout_id": workoutId,
            "action": action.rawValue,
        ]
    }

    /// Reads a request out of a user-info dictionary, returning nil for any other message or a
    /// malformed one.
    public static func decode(_ message: [String: Any]) -> PauseControlRequest? {
        guard (message["kind"] as? String) == messageKind,
              let requestId = message["request_id"] as? String,
              let workoutId = message["workout_id"] as? String,
              let actionRaw = message["action"] as? String,
              let action = Action(rawValue: actionRaw),
              !workoutId.isEmpty else { return nil }
        return PauseControlRequest(
            requestId: requestId, workoutId: workoutId, action: action
        )
    }
}

/// One pause interval. `endedAt` is nil while the pause is still open.
public struct PauseInterval: Codable, Equatable, Sendable {
    public var startedAt: Date
    public var endedAt: Date?

    public init(startedAt: Date, endedAt: Date? = nil) {
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    /// The interval's length, measured to `now` while it is still open.
    public func duration(at now: Date) -> TimeInterval {
        max(0, (endedAt ?? now).timeIntervalSince(startedAt))
    }

    /// How much of this interval falls inside `[from, to]`, measured to `now` while open.
    public func overlap(from: Date, to: Date, at now: Date) -> TimeInterval {
        let start = max(startedAt, from)
        let end = min(endedAt ?? now, to)
        return max(0, end.timeIntervalSince(start))
    }
}

/// The durable pause state of one workout, shared by the phone and the watch (#57).
///
/// The intervals are the truth: displayed elapsed time is wall-clock minus paused time, a rest
/// that was open across a pause keeps its remaining time, and the server subtracts the same
/// intervals (from the `workout_paused`/`workout_resumed` events) from its durations. The state
/// is persisted by whichever device holds it — the phone's `PauseCoordinator` store, the
/// watch's session record — so a relaunch while paused restores the pause, offline included.
/// `updatedAt` orders mirror deliveries: the non-owning device applies a state only when it is
/// newer than the one it already mirrors.
public struct WorkoutPauseState: Codable, Equatable, Sendable {
    public var workoutId: String
    public var owner: PauseOwner
    public var intervals: [PauseInterval]
    public var updatedAt: Date

    public init(
        workoutId: String,
        owner: PauseOwner,
        intervals: [PauseInterval] = [],
        updatedAt: Date = Date()
    ) {
        self.workoutId = workoutId
        self.owner = owner
        self.intervals = intervals
        self.updatedAt = updatedAt
    }

    public var isPaused: Bool {
        intervals.last?.endedAt == nil && !intervals.isEmpty
    }

    /// When the open pause began, or nil when the workout is not paused.
    public var pausedAt: Date? {
        guard isPaused else { return nil }
        return intervals.last?.startedAt
    }

    /// Total paused time up to `now`, including the open pause.
    public func pausedSeconds(at now: Date) -> TimeInterval {
        intervals.reduce(0) { $0 + $1.duration(at: now) }
    }

    /// Paused time inside `[from, to]`, so a set or rest that began after an earlier pause is
    /// only charged for the pauses it actually spanned.
    public func pausedSeconds(from: Date, to: Date, at now: Date) -> TimeInterval {
        intervals.reduce(0) { $0 + $1.overlap(from: from, to: to, at: now) }
    }

    /// Active (non-paused) elapsed time for a workout that started at `startedAt`. Frozen while
    /// paused, because the open interval grows at the same rate as the wall clock.
    public func activeElapsedSeconds(startedAt: Date, at now: Date) -> TimeInterval {
        max(0, now.timeIntervalSince(startedAt) - pausedSeconds(at: now))
    }

    /// Opens a pause at `date`. Returns false — a no-op — when already paused, so a duplicate
    /// tap emits no second event and moves nothing.
    @discardableResult
    public mutating func pause(at date: Date) -> Bool {
        guard !isPaused else { return false }
        intervals.append(PauseInterval(startedAt: date))
        updatedAt = date
        return true
    }

    /// Closes the open pause at `date`. Returns false — a no-op — when not paused.
    @discardableResult
    public mutating func resume(at date: Date) -> Bool {
        guard isPaused, var open = intervals.last else { return false }
        open.endedAt = max(date, open.startedAt)
        intervals[intervals.count - 1] = open
        updatedAt = date
        return true
    }

    /// The execution event for a transition that just happened at `date`. The event id is minted
    /// once here and then preserved by the outbox/handoff/relay, which is what makes replay
    /// idempotent: the server reports a repeat as a duplicate instead of applying it twice.
    public func event(paused: Bool, at date: Date) -> ExecutionEvent {
        ExecutionEvent(
            eventType: paused ? .workoutPaused : .workoutResumed,
            occurredAt: ServerClock.encodedISO(date),
            payload: ["owner": .string(owner.rawValue)]
        )
    }

    /// Whether `other` should replace this state as a mirror delivery: same workout, owned by
    /// the other device, and strictly newer. The owning device never takes its own state back
    /// from a mirror, and a stale or duplicate delivery changes nothing.
    public func shouldMirror(_ other: WorkoutPauseState, as device: PauseOwner) -> Bool {
        other.workoutId == workoutId
            && other.owner != device
            && other.updatedAt > updatedAt
    }
}

/// One pause/resume marker for a HealthKit workout builder (#57).
///
/// The phone saves a finished session with `HKWorkoutBuilder`, which has no live session to
/// pause; the pause/resume `HKWorkoutEvent`s are how the saved workout carries its segments,
/// so its HealthKit duration reflects active time excluding pauses, matching the server's
/// active-time semantics as closely as HealthKit allows. This pure plan is the mapping both
/// the phone writer and the watch's minimal save use, so it is testable without HealthKit.
public struct HealthKitPauseEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case pause
        case resume
    }

    public let kind: Kind
    public let date: Date

    public init(kind: Kind, date: Date) {
        self.kind = kind
        self.date = date
    }
}

/// Builds the HealthKit pause/resume events for one saved workout from its pause intervals.
public enum HealthKitPauseEventPlan {
    /// The merged, clipped pause intervals inside `[startedAt, endedAt]`. Overlapping or
    /// touching intervals merge, an open (trailing) pause runs to the workout's end, and
    /// anything outside the workout is clipped away rather than handed to HealthKit, which
    /// refuses events outside the collection interval.
    public static func mergedIntervals(
        _ intervals: [PauseInterval],
        startedAt: Date,
        endedAt: Date
    ) -> [PauseInterval] {
        guard endedAt > startedAt else { return [] }
        let clipped = intervals.compactMap { interval -> PauseInterval? in
            let start = max(interval.startedAt, startedAt)
            let end = min(interval.endedAt ?? endedAt, endedAt)
            guard end > start else { return nil }
            return PauseInterval(startedAt: start, endedAt: end)
        }.sorted { $0.startedAt < $1.startedAt }
        var merged: [PauseInterval] = []
        for interval in clipped {
            if var last = merged.last, let lastEnd = last.endedAt,
               interval.startedAt <= lastEnd {
                last.endedAt = max(lastEnd, interval.endedAt ?? lastEnd)
                merged[merged.count - 1] = last
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// Pause/resume events in order. A pause that runs to the workout's end (a trailing open
    /// pause, or a resume exactly at the finish) emits no resume: the workout ended paused,
    /// and HealthKit needs no marker at the end instant to exclude that time. With no pauses
    /// the plan is empty and the save is exactly the legacy wall-clock save.
    public static func events(
        intervals: [PauseInterval],
        startedAt: Date,
        endedAt: Date
    ) -> [HealthKitPauseEvent] {
        mergedIntervals(intervals, startedAt: startedAt, endedAt: endedAt).flatMap { interval in
            var events = [HealthKitPauseEvent(kind: .pause, date: interval.startedAt)]
            if let end = interval.endedAt, end < endedAt {
                events.append(HealthKitPauseEvent(kind: .resume, date: end))
            }
            return events
        }
    }

    /// Active time the saved workout should report: wall-clock minus merged paused time.
    public static func activeSeconds(
        intervals: [PauseInterval],
        startedAt: Date,
        endedAt: Date
    ) -> TimeInterval {
        let paused = mergedIntervals(intervals, startedAt: startedAt, endedAt: endedAt)
            .reduce(0) { $0 + $1.duration(at: endedAt) }
        return max(0, endedAt.timeIntervalSince(startedAt) - paused)
    }
}
