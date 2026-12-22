import Foundation

/// How a rest ended: run to completion or skipped by the lifter.
public enum RestOutcome: String, Codable, Sendable {
    case completed
    case skipped
}

/// A rest period stored as an end date rather than a countdown (contract §11.4), so it
/// survives a backgrounded app, a suspension or a relaunch without depending on the UI.
public struct RestInterval: Codable, Equatable, Sendable {
    public let startedAt: Date
    public let prescribedSeconds: Int
    public private(set) var endsAt: Date
    public private(set) var addedSeconds: Int
    public var endedAt: Date?
    public var outcome: RestOutcome?
    /// The plan item this rest followed, so the telemetry event can stay attributable.
    public var planItemIndex: Int?
    /// When the workout pause froze this rest, or nil while it is counting (#57). Optional so a
    /// record written before pause existed still decodes.
    public var pausedAt: Date?
    /// Paused time this rest has already spanned, excluded from its actual duration.
    public var pausedSeconds: Double?

    public init(
        startedAt: Date,
        prescribedSeconds: Int,
        endsAt: Date? = nil,
        planItemIndex: Int? = nil
    ) {
        self.startedAt = startedAt
        self.prescribedSeconds = max(0, prescribedSeconds)
        self.endsAt = endsAt ?? startedAt.addingTimeInterval(TimeInterval(max(0, prescribedSeconds)))
        self.addedSeconds = 0
        self.endedAt = nil
        self.outcome = nil
        self.planItemIndex = planItemIndex
    }

    public var prescribedEndsAt: Date {
        startedAt.addingTimeInterval(TimeInterval(prescribedSeconds))
    }

    /// Remaining rest. While the workout is paused the countdown is frozen at the value it had
    /// when the pause began, however much wall-clock time passes (#57).
    public func remaining(at date: Date) -> TimeInterval {
        max(0, endsAt.timeIntervalSince(pausedAt ?? date))
    }

    public func isComplete(at date: Date) -> Bool {
        pausedAt == nil && date >= endsAt
    }

    public var isPaused: Bool { pausedAt != nil }

    /// Freezes the countdown at `date`. A no-op when already frozen or already closed, so a
    /// duplicate pause tap moves nothing.
    @discardableResult
    public mutating func pause(at date: Date) -> Bool {
        guard isOpen, pausedAt == nil else { return false }
        pausedAt = date
        return true
    }

    /// Resumes the countdown at `date` with the remaining time it froze with: the end moves out
    /// by exactly the paused duration. A no-op when not frozen.
    @discardableResult
    public mutating func resume(at date: Date) -> Bool {
        guard let pausedAt else { return false }
        let frozen = max(0, date.timeIntervalSince(pausedAt))
        endsAt = endsAt.addingTimeInterval(frozen)
        pausedSeconds = (pausedSeconds ?? 0) + frozen
        self.pausedAt = nil
        return true
    }

    public var isOpen: Bool {
        endedAt == nil
    }

    /// Extends the rest and records the added time so the observation stays truthful.
    @discardableResult
    public mutating func extend(by seconds: Int) -> Date {
        let added = max(0, seconds)
        guard added > 0, pausedAt == nil else { return endsAt }
        addedSeconds += added
        endsAt = endsAt.addingTimeInterval(TimeInterval(added))
        endedAt = nil
        outcome = nil
        return endsAt
    }

    /// Shortens the open rest, never below its own start. No server event is emitted: the
    /// interval that the eventual completion records is simply shorter, which is the truth.
    @discardableResult
    public mutating func shorten(by seconds: Int, at date: Date) -> Date {
        let cut = max(0, seconds)
        guard cut > 0, pausedAt == nil else { return endsAt }
        // Never rewrite history: the shortened end stays inside [start, now, old end].
        endsAt = max(max(startedAt, date), endsAt.addingTimeInterval(-TimeInterval(cut)))
        return endsAt
    }

    /// Closes the rest and returns the observed interval, or nil when it was already closed.
    @discardableResult
    public mutating func finish(at date: Date, outcome: RestOutcome) -> RestInterval? {
        guard endedAt == nil else { return nil }
        endedAt = date
        self.outcome = outcome
        return self
    }

    /// Observed rest duration, excluding any paused time the interval spanned (#57).
    public var actualSeconds: TimeInterval? {
        guard let endedAt else { return nil }
        // A rest closed during an open pause (discard) also excludes that trailing pause.
        let openPause = pausedAt.map { max(0, endedAt.timeIntervalSince($0)) } ?? 0
        return max(
            0, endedAt.timeIntervalSince(startedAt) - (pausedSeconds ?? 0) - openPause
        )
    }
}
