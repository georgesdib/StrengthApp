import Foundation

/// Whether the watch may keep a workout running in the background.
enum LivenessAuthorization: Equatable {
    case notDetermined
    case authorized
    case denied
    case unavailable
}

/// A liveness failure: Health access is unavailable, or the workout could not be kept running.
enum LivenessError: LocalizedError {
    case unavailable
    case notRunning

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Health access is unavailable, so the watch cannot keep this session alive. Log on the iPhone instead."
        case .notRunning:
            return "The watch could not keep a workout running. Try again, or log this workout on the iPhone."
        }
    }
}

/// Keeps the app alive during a session (contract §11.2). HealthKit is required for a watch
/// session; the simulator runs with the no-op implementation so the state machine is testable.
@MainActor
protocol WatchLivenessAnchor {
    /// Workout write is the required grant for liveness.
    func authorizationStatus() async -> LivenessAuthorization
    func requestAuthorization() async -> LivenessAuthorization
    /// Workout and effort write separately, so a partial grant is never reported as full access.
    var authorizationDetail: WatchHealthKitAuthorizationStatus { get }
    func begin(at date: Date) async throws
    func end(at date: Date) async
    /// Pauses/resumes the HealthKit workout session with a watch-owned workout pause (#57),
    /// so the saved workout excludes paused time. A phone-owned mirrored pause never calls
    /// these: the phone save carries the segments instead.
    func pauseSession()
    func resumeSession()
    var isSessionPaused: Bool { get }
}

extension WatchLivenessAnchor {
    /// A double or foreground-only anchor reports no detail rather than pretending both grants.
    var authorizationDetail: WatchHealthKitAuthorizationStatus { .unavailable }
}

/// The foreground-only anchor used by the simulator and tests: it tracks running state but cannot
/// keep a session alive in the background.
@MainActor
final class NoopLivenessAnchor: WatchLivenessAnchor {
    private(set) var isRunning = false
    private(set) var isSessionPaused = false

    func authorizationStatus() async -> LivenessAuthorization { .unavailable }
    func requestAuthorization() async -> LivenessAuthorization { .unavailable }

    func begin(at date: Date) async throws {
        isRunning = true
    }

    func end(at date: Date) async {
        isRunning = false
        isSessionPaused = false
    }

    func pauseSession() {
        if isRunning { isSessionPaused = true }
    }

    func resumeSession() {
        isSessionPaused = false
    }
}
