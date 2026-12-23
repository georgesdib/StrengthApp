#if os(iOS)
import Foundation
import UserNotifications

/// The notification-centre seam for the rest-end alert, so replacement races are testable
/// without a real notification centre.
@MainActor
public protocol RestEndNotificationCenter: AnyObject {
    /// Whether the person already allowed alerts. The Live Activity intents run in the background,
    /// so they check this instead of prompting.
    func isAuthorized() async -> Bool
    /// Adds a scheduled request.
    func add(_ request: UNNotificationRequest) async throws
    /// Removes pending requests.
    func removePending(withIdentifiers identifiers: [String])
    /// Removes delivered notifications.
    func removeDelivered(withIdentifiers identifiers: [String])
}

/// The production notification centre backed by `UNUserNotificationCenter`.
@MainActor
public final class LiveRestEndNotificationCenter: RestEndNotificationCenter {
    private let center: UNUserNotificationCenter

    /// Creates the wrapper around `center`.
    public init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    public func isAuthorized() async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }

    public func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    public func removePending(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    public func removeDelivered(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

/// The local alert that announces the end of a rest, shared by the app's timer and the Live
/// Activity intents so both address the same pending request.
public enum RestEndNotification {
    /// The defaults key holding the identifier of the pending rest-end request.
    public static let identifierKey = "restNotificationIdentifier"
    /// The notification category carrying the Done action.
    public static let categoryIdentifier = "rest-end"
    /// The prefix every rest-end request identifier uses.
    private static let identifierPrefix = "rest-end-"

    /// Makes a fresh identifier for a new pending request.
    public static func newIdentifier() -> String {
        identifierPrefix + UUID().uuidString.lowercased()
    }

    /// Builds the alert that fires after `seconds`.
    ///
    /// - Parameters:
    ///   - identifier: The request identifier persisted under `identifierKey`.
    ///   - seconds: Seconds from now until the rest ends; the trigger waits at least one second.
    /// - Returns: A time-sensitive local notification request for the rest end.
    public static func request(identifier: String, after seconds: Int) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Rest complete"
        content.body = "Time for your next set."
        content.sound = .default
        // Time-sensitive so a Focus mode does not turn the end of a rest into a silent,
        // delayed banner. The Ring/Silent switch still governs the sound, as it must.
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = categoryIdentifier
        content.categoryIdentifier = categoryIdentifier
        var userInfo = ["kind": "rest_end"]
        userInfo.merge(AppRoute.workout.notificationUserInfo) { _, new in new }
        content.userInfo = userInfo
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: TimeInterval(max(1, seconds)),
            repeats: false
        )
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }
}

/// Reschedules or cancels the rest-end alert from a background Live Activity intent.
///
/// The app's `RestNotificationManager` schedules the same alert when a rest starts, so the
/// pending identifier lives in `UserDefaults` and both writers replace the same request. Each
/// schedule reserves a fresh identifier and checks it after every suspension point, so an add
/// that lands after a newer schedule or a cancel removes only its own request and the stale
/// alert can no longer fire.
@MainActor
public final class RestEndNotificationScheduler {
    /// The scheduler used by the Live Activity intents, which run in the app's process without
    /// access to the app's timer objects.
    public static let shared = RestEndNotificationScheduler()

    private let defaults: UserDefaults
    private let center: any RestEndNotificationCenter
    /// Bumped by every schedule and cancel; in-flight tasks capture it across awaits.
    private var generation = 0

    /// Creates a scheduler over the persisted interval and notification centre.
    public init(
        defaults: UserDefaults = .standard,
        center: (any RestEndNotificationCenter)? = nil
    ) {
        self.defaults = defaults
        self.center = center ?? LiveRestEndNotificationCenter()
    }

    private var identifier: String? {
        get { defaults.string(forKey: RestEndNotification.identifierKey) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: RestEndNotification.identifierKey)
            } else {
                defaults.removeObject(forKey: RestEndNotification.identifierKey)
            }
        }
    }

    /// Replaces the pending alert with one firing after `seconds`, without prompting for
    /// notification permission. A rest extended from the Lock Screen must move its alert to the
    /// new end date even when the app has been terminated.
    public func reschedule(after seconds: Int) async {
        guard seconds > 0 else { return }
        removeCurrentRequest()
        let id = RestEndNotification.newIdentifier()
        let token = nextGeneration()
        identifier = id
        let authorized = await center.isAuthorized()
        guard token == generation, identifier == id else { return }
        guard authorized else {
            identifier = nil
            return
        }
        do {
            try await center.add(RestEndNotification.request(identifier: id, after: seconds))
        } catch {
            if token == generation, identifier == id { identifier = nil }
            return
        }
        // A newer schedule or a cancel may have replaced this alert while the add was suspended.
        guard token == generation, identifier == id else {
            center.removePending(withIdentifiers: [id])
            center.removeDelivered(withIdentifiers: [id])
            return
        }
    }

    /// Cancels the pending and delivered rest-end alert. A skipped rest must not announce its
    /// old end after the app is gone.
    public func cancel() {
        _ = nextGeneration()
        guard let identifier else { return }
        self.identifier = nil
        center.removePending(withIdentifiers: [identifier])
        center.removeDelivered(withIdentifiers: [identifier])
    }

    /// Removes the previous pending request and its delivered banner before replacing it.
    private func removeCurrentRequest() {
        guard let identifier else { return }
        center.removePending(withIdentifiers: [identifier])
        center.removeDelivered(withIdentifiers: [identifier])
    }

    /// Advances and returns the generation token.
    @discardableResult
    private func nextGeneration() -> Int {
        generation &+= 1
        return generation
    }
}
#endif
