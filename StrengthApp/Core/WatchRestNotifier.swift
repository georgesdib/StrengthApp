import Foundation
import StrengthCore
import UserNotifications
import os

/// The notification-centre seam, so the asynchronous replacement race is testable without a real
/// notification centre.
@MainActor
protocol WatchRestCenter: AnyObject {
    func add(_ request: UNNotificationRequest) async throws
    func removePending(withIdentifiers identifiers: [String])
    func removeDelivered(withIdentifiers identifiers: [String])
}

@MainActor
final class LiveWatchRestCenter: WatchRestCenter {
    private let center = UNUserNotificationCenter.current()

    func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    func removePending(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func removeDelivered(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

/// The phone-side fallback for a watch rest that arrives while the app cannot start a Live
/// Activity. ActivityKit refuses a background start, so the phone posts a notification instead;
/// tapping it brings the app to the foreground, where the start is allowed.
///
/// The latest rest is persisted with the notification so a cold launch from the tap can still
/// start the card with the original absolute end date.
@MainActor
final class WatchRestNotifier {
    static let shared = WatchRestNotifier()
    static let categoryIdentifier = "watch-rest"
    static let showActionIdentifier = "watch-rest.show"
    /// Every generation posts under its own identifier. A single shared identifier let a slow add
    /// from an older rest remove the newer rest's notification when it finally completed; with a
    /// per-generation identifier a stale add can only ever remove its own request.
    private static let requestIdentifierPrefix = "watch-rest-"
    /// Builds before 2026-11-28 used one shared identifier; clear one left over from an upgrade.
    private static let legacyRequestIdentifier = "watch-rest"
    private static let pendingKey = "watchRest.pendingMessage"

    private let center: any WatchRestCenter
    private let defaults: UserDefaults
    private let authorizer: any NotificationAuthorizing
    private let log = Logger(
        subsystem: "com.georgesdibpersonalteam.StrengthApp",
        category: "WorkoutActivity"
    )
    /// Set when the person taps the notification, and consumed when the app is foreground.
    private var tapped = false
    /// Bumped by every notify() and cancel(). A posting task captures its value and re-checks it
    /// after every await, so it cannot post or clean up on behalf of a newer generation.
    private var generation = 0
    /// Identifiers this notifier owns: posted, or with an add still in flight. Each stale task
    /// removes only the identifier it created.
    private var identifiers: Set<String> = []

    // Defaults are built in the body: a default argument is evaluated outside the actor, which
    // cannot touch the shared notification centre or authorizer.
    init(
        defaults: UserDefaults = .standard,
        center: (any WatchRestCenter)? = nil,
        authorizer: (any NotificationAuthorizing)? = nil
    ) {
        self.defaults = defaults
        self.center = center ?? LiveWatchRestCenter()
        self.authorizer = authorizer ?? NotificationAuthorizer.shared
    }

    /// Posts the rest alert, replacing any earlier one so the Lock Screen never stacks a rest that
    /// has already been superseded. Notification authorization is never requested here: this runs
    /// in the background, and the explicit watch-pairing prompt owns the first request.
    func notify(_ snapshot: WatchRestSnapshot) {
        guard let endsAt = snapshot.endsAt, endsAt > Date() else { return }
        generation += 1
        let token = generation
        savePending(snapshot)
        let identifier = Self.requestIdentifierPrefix + UUID().uuidString.lowercased()
        identifiers.insert(identifier)
        let content = UNMutableNotificationContent()
        content.title = "Rest on Apple Watch"
        content.body = Self.body(for: snapshot, endsAt: endsAt)
        content.sound = .default
        content.categoryIdentifier = Self.categoryIdentifier
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = Self.categoryIdentifier
        content.userInfo = ["kind": "watch_rest"]
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        // Drop what this rest supersedes. The new identifier is unique, so a stale add that lands
        // later cannot remove it.
        removeRequests(except: identifier)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = await self.authorizer.status()
            // Authorization can suspend; a cancel may have landed while it was being read.
            guard token == self.generation else {
                self.discard(identifier)
                return
            }
            switch status {
            case .authorized, .provisional, .ephemeral:
                // Re-check immediately before adding, the last suspension point before the add.
                guard token == self.generation else {
                    self.discard(identifier)
                    return
                }
                do {
                    try await self.center.add(request)
                } catch {
                    self.log.error("Could not post the watch rest notification: \(error.localizedDescription, privacy: .public)")
                    self.discard(identifier)
                    return
                }
                // A newer rest or a cancel may have landed while the add was in flight. The
                // identifier belongs to this generation, so removing it cannot touch the newer
                // request.
                guard token == self.generation else {
                    self.discard(identifier)
                    return
                }
            default:
                self.log.error("Watch rest notification skipped: notifications are not authorized")
                self.discard(identifier)
            }
        }
    }

    func cancel() {
        generation += 1
        let owned = Array(identifiers)
        identifiers.removeAll()
        removeRequests(owned + [Self.legacyRequestIdentifier])
        defaults.removeObject(forKey: Self.pendingKey)
    }

    /// Drops one generation's request. Safe to call when its add is still in flight: the add's own
    /// completion performs the same cleanup again.
    private func discard(_ identifier: String) {
        identifiers.remove(identifier)
        removeRequests([identifier])
    }

    /// Removes every owned request except the generation that is about to be posted.
    private func removeRequests(except keep: String) {
        let stale = identifiers.filter { $0 != keep }
        identifiers.subtract(stale)
        removeRequests(Array(stale) + [Self.legacyRequestIdentifier])
    }

    private func removeRequests(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePending(withIdentifiers: identifiers)
        center.removeDelivered(withIdentifiers: identifiers)
    }

    /// Drops a stored rest whose interval has already elapsed, so an old notification prompt
    /// cannot be tapped into a countdown that has no time left.
    func clearIfExpired(now: Date = Date()) {
        guard let snapshot = loadPending(), let endsAt = snapshot.endsAt, endsAt <= now else {
            return
        }
        cancel()
    }

    func noteTap() {
        tapped = true
        center.removeDelivered(withIdentifiers: Array(identifiers) + [Self.legacyRequestIdentifier])
    }

    /// Consumes the tap exactly once, returning the rest it referred to.
    func takePendingTap() -> WatchRestSnapshot? {
        guard tapped else { return nil }
        tapped = false
        let snapshot = loadPending()
        defaults.removeObject(forKey: Self.pendingKey)
        return snapshot
    }

    private func savePending(_ snapshot: WatchRestSnapshot) {
        guard let message = snapshot.message else { return }
        defaults.set(message, forKey: Self.pendingKey)
    }

    private func loadPending() -> WatchRestSnapshot? {
        guard let message = defaults.dictionary(forKey: Self.pendingKey) else { return nil }
        return WatchRestSnapshot.decode(message)
    }

    private static func body(for snapshot: WatchRestSnapshot, endsAt: Date) -> String {
        let trimmed = snapshot.exerciseLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? "Rest" : trimmed
        let remaining = max(0, Int(endsAt.timeIntervalSinceNow.rounded(.up)))
        let clock = String(format: "%d:%02d", remaining / 60, remaining % 60)
        return name + " · " + clock + " remaining · Tap to show the countdown"
    }
}
