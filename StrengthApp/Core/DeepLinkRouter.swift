import Combine
import Foundation
import StrengthCore
import UserNotifications

/// Where a route lands once the app knows what still exists. Resolution is separate from the
/// route itself because "open the active workout" can only be decided at apply time: a workout
/// that was running when a reminder fired may have finished before the tap, and the clean answer
/// then is Today, not an empty workout screen.
nonisolated enum DeepLinkDestination: Equatable {
    case today
    case activeWorkout
    case historyList
    case history(sessionID: String, report: Bool)

    /// Resolves a route against the workout state at apply time.
    nonisolated static func resolve(_ route: AppRoute, hasActiveWorkout: Bool) -> DeepLinkDestination {
        switch route {
        case .today:
            return .today
        case .reminder, .workout:
            return hasActiveWorkout ? .activeWorkout : .today
        case .historyList:
            return .historyList
        case .history(let sessionID, let report):
            return .history(sessionID: sessionID, report: report)
        }
    }
}

/// One programmatic History navigation the router asked for. `destination == nil` means "pop back
/// to the list". The id makes consumption idempotent: History applies each request once and the
/// router only clears the request it still holds.
nonisolated struct HistoryNavigationRequest: Equatable {
    let id: Int
    let destination: HistoryDestination?
}

/// A history session History should push, and whether its report opens with it.
nonisolated struct HistoryDestination: Equatable, Hashable {
    let sessionID: String
    let openReport: Bool
}

/// Coordinates deep links and notification taps outside `AppModel`.
///
/// A route can arrive before the model can honour it — a notification tap cold-launches the app,
/// the delegate runs before the SwiftUI scene exists, and pairing or the first refresh may still
/// be in flight. The router therefore holds one pending route, persists it so a process death
/// during launch does not lose the tap, and lets the root view apply it once the model is paired
/// and settled. Consumption clears the pending route before navigating, so applying twice (a
/// phase change racing a scene-phase change, say) is a no-op the second time.
///
/// A persisted route expires after ``pendingLifetime``: long enough to finish pairing by hand,
/// short enough that a route abandoned days ago cannot hijack an ordinary launch.
@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()

    /// The category a future offline-report-ready notification posts under. No producer exists
    /// yet; registering the category and routing its target metadata now means that notification
    /// only has to be scheduled, with `AppRoute.history(sessionID:report:)` metadata, to land on
    /// the session report.
    static let offlineReportCategoryIdentifier = "offline-report"

    /// How long a pending route survives waiting for pairing/model readiness.
    static let pendingLifetime: TimeInterval = 60 * 60

    private static let pendingRouteKey = "deepLink.pendingRoute.v1"
    private static let pendingSinceKey = "deepLink.pendingRouteSince.v1"

    /// The route waiting for the model to be ready, if any.
    @Published private(set) var pendingRoute: AppRoute?
    /// The History navigation waiting for History to apply it, if any.
    @Published private(set) var historyRequest: HistoryNavigationRequest?

    private let defaults: UserDefaults
    private let now: () -> Date
    private var nextHistoryRequestID = 0

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        // Restore a route a cold launch persisted before the process died, unless it has expired
        // or no longer parses; either way the stale record is cleared so it cannot resurface.
        if let raw = defaults.string(forKey: Self.pendingRouteKey),
           let route = AppRoute(storageValue: raw),
           let since = defaults.object(forKey: Self.pendingSinceKey) as? Date,
           now().timeIntervalSince(since) <= Self.pendingLifetime {
            pendingRoute = route
        } else {
            defaults.removeObject(forKey: Self.pendingRouteKey)
            defaults.removeObject(forKey: Self.pendingSinceKey)
        }
    }

    /// Records a route to apply as soon as the model is ready. A newer route replaces an
    /// unapplied older one: the latest tap is the person's current intent.
    func request(_ route: AppRoute) {
        pendingRoute = route
        defaults.set(route.storageValue, forKey: Self.pendingRouteKey)
        defaults.set(now(), forKey: Self.pendingSinceKey)
    }

    /// Records the route a URL names, ignoring a malformed URL entirely.
    ///
    /// - Returns: whether the URL named a route.
    @discardableResult
    func request(url: URL) -> Bool {
        guard let route = AppRoute(url: url) else { return false }
        request(route)
        return true
    }

    /// Takes the pending route if the model is ready for it, clearing it first so consumption is
    /// idempotent. Returns `nil` when there is nothing pending or the model is not ready yet, in
    /// which case the route stays pending (and persisted) for the next readiness change.
    func consumePendingIfReady(_ isReady: Bool) -> AppRoute? {
        guard isReady, let route = pendingRoute else { return nil }
        pendingRoute = nil
        defaults.removeObject(forKey: Self.pendingRouteKey)
        defaults.removeObject(forKey: Self.pendingSinceKey)
        return route
    }

    /// Applies the pending route to the model once it is paired and no refresh is in flight.
    ///
    /// Waiting for the refresh matters on a cold launch: the phase becomes `.paired` before the
    /// first refresh reveals a server-side active workout, and a reminder or rest tap must open
    /// that workout rather than settling for Today. The root view calls this on every readiness
    /// change, so a route that arrives early is applied by whichever change makes the model ready.
    func applyPending(to model: AppModel) {
        guard let route = consumePendingIfReady(model.phase == .paired && !model.isRefreshing)
        else { return }
        switch DeepLinkDestination.resolve(route, hasActiveWorkout: model.activeWorkout != nil) {
        case .today:
            model.selectedTab = .today
        case .activeWorkout:
            model.selectedTab = .today
            model.requestOpenActiveWorkout()
        case .historyList:
            model.selectedTab = .history
            requestHistory(nil)
        case .history(let sessionID, let report):
            model.selectedTab = .history
            requestHistory(HistoryDestination(sessionID: sessionID, openReport: report))
        }
    }

    /// Asks History to push a destination, or pop to the list when `destination` is `nil`. The
    /// request is held until History applies it, because the tab may not have been created yet
    /// when the route was applied.
    func requestHistory(_ destination: HistoryDestination?) {
        nextHistoryRequestID += 1
        historyRequest = HistoryNavigationRequest(id: nextHistoryRequestID, destination: destination)
    }

    /// Clears a History request History has applied. A stale id — a newer request replaced this
    /// one before History saw it — leaves the newer request in place.
    func consumeHistoryRequest(id: Int) {
        guard historyRequest?.id == id else { return }
        historyRequest = nil
    }

    /// Whether a failed history-detail load means the named session is gone, as opposed to a
    /// transient failure worth showing with a retry. Only a server 404 is a stale target.
    nonisolated static func isStaleHistoryTarget(_ error: Error) -> Bool {
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .http(let status, _, _), .server(let status, _, _, _, _):
            return status == 404
        default:
            return false
        }
    }
}

/// Maps a notification response to the route it should open, if any.
///
/// Target metadata in `userInfo` wins; the category is the fallback for notifications scheduled
/// by a build that did not stamp metadata, so an already-delivered reminder or rest alert still
/// lands correctly after an upgrade. The rest notification's Done action and any dismissal never
/// navigate: Done keeps its record-only behaviour in the delegate.
enum NotificationRouteMapper {
    static func route(
        categoryIdentifier: String,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> AppRoute? {
        guard actionIdentifier != UNNotificationDismissActionIdentifier else { return nil }
        let isDefaultTap = actionIdentifier == UNNotificationDefaultActionIdentifier
        switch categoryIdentifier {
        case NudgeScheduler.categoryIdentifier:
            guard isDefaultTap else { return nil }
            return AppRoute(notificationUserInfo: userInfo) ?? .reminder
        case RestEndNotification.categoryIdentifier:
            // Done records without navigating; only the default tap opens the workout.
            guard isDefaultTap else { return nil }
            return AppRoute(notificationUserInfo: userInfo) ?? .workout
        case WatchRestNotifier.categoryIdentifier:
            guard isDefaultTap || actionIdentifier == WatchRestNotifier.showActionIdentifier
            else { return nil }
            return AppRoute(notificationUserInfo: userInfo) ?? .workout
        case DeepLinkRouter.offlineReportCategoryIdentifier:
            guard isDefaultTap else { return nil }
            // A report notification whose session metadata is missing or malformed still lands
            // somewhere sensible: the History list.
            return AppRoute(notificationUserInfo: userInfo) ?? .historyList
        default:
            // A future notification type that stamps route metadata routes through the same
            // coordinator without a delegate change; one that does not is left alone.
            guard isDefaultTap else { return nil }
            return AppRoute(notificationUserInfo: userInfo)
        }
    }
}
