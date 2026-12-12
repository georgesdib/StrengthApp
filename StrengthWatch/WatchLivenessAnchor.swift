import Foundation

enum LivenessAuthorization: Equatable {
    case notDetermined
    case authorized
    case denied
    case unavailable
}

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
}

extension WatchLivenessAnchor {
    /// A double or foreground-only anchor reports no detail rather than pretending both grants.
    var authorizationDetail: WatchHealthKitAuthorizationStatus { .unavailable }
}

@MainActor
final class NoopLivenessAnchor: WatchLivenessAnchor {
    private(set) var isRunning = false

    func authorizationStatus() async -> LivenessAuthorization { .unavailable }
    func requestAuthorization() async -> LivenessAuthorization { .unavailable }

    func begin(at date: Date) async throws {
        isRunning = true
    }

    func end(at date: Date) async {
        isRunning = false
    }
}
