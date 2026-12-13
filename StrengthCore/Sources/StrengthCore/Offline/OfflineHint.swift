import Foundation

/// Short-lived evidence that the home server cannot be reached, so the next action can take its
/// durable local path instead of paying a request timeout first.
///
/// The app already learns that the network is down whenever a read or write fails. Without this
/// record the next action still tries the server, waits out the timeout, and only then falls back
/// to the same local copy it could have used immediately — in the gym that is the difference
/// between a start and a ten-second stare at the screen.
///
/// It is deliberately only a hint. It decides whether to try the network *first*; it never
/// changes what is recorded, where it is stored, or how it is replayed. An explicit user refresh
/// bypasses it, because the athlete pressing refresh usually knows the network came back before
/// the app does.
///
/// The window is short for the same reason: a stale hint costs a delayed sync, while a slow
/// request costs the athlete time. The next successful refresh clears it outright.
public struct OfflineHint: Equatable, Sendable {
    /// How long one transport failure keeps the app on the local-first path.
    ///
    /// It comfortably contains the client's own retry budget (2 s, 5 s, 10 s, 30 s of backoff for
    /// a queued operation), so a momentary blip does not keep the app on the local path for long.
    public static let window: TimeInterval = 60

    /// When the most recent unreachable-server failure happened, if it is still relevant.
    public private(set) var lastTransportFailure: Date?

    public init(lastTransportFailure: Date? = nil) {
        self.lastTransportFailure = lastTransportFailure
    }

    /// Record that a request could not reach the server at all.
    ///
    /// A 4xx, a 5xx or a decoding failure is deliberately not recorded: the server answered, so
    /// the network is working and the next request deserves a real attempt.
    public mutating func noteTransportFailure(at date: Date = Date()) {
        lastTransportFailure = date
    }

    /// Record a server response; the next action may try the network first again.
    public mutating func noteSuccess() {
        lastTransportFailure = nil
    }

    /// Whether the last transport failure is recent enough to prefer the local path.
    public func isRecent(now: Date = Date()) -> Bool {
        guard let lastTransportFailure else { return false }
        return now.timeIntervalSince(lastTransportFailure) < Self.window
    }
}
