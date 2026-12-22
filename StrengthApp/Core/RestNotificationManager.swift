import Foundation
import UIKit
import UserNotifications
import StrengthCore
import StrengthIntents

extension Notification.Name {
    static let restNotificationDone = Notification.Name("restNotificationDone")
}

/// Owns the single local notification that announces the end of a rest, including its Done action
/// and the cleanup of a notification the athlete already handled in the app.
@MainActor
final class RestNotificationManager {
    static let shared = RestNotificationManager()
    static let categoryIdentifier = RestEndNotification.categoryIdentifier
    static let doneActionIdentifier = "rest-end.done"

    private let center = UNUserNotificationCenter.current()
    private let defaults: UserDefaults
    private var generation = UUID()
    private let authorizer = NotificationAuthorizer.shared

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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

    func registerCategory() {
        let done = UNNotificationAction(
            identifier: Self.doneActionIdentifier,
            title: "Done",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [done],
            intentIdentifiers: [],
            options: []
        )
        let nudge = UNNotificationCategory(
            identifier: NudgeScheduler.categoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        let watchRest = UNNotificationCategory(
            identifier: WatchRestNotifier.categoryIdentifier,
            actions: [
                UNNotificationAction(
                    identifier: WatchRestNotifier.showActionIdentifier,
                    title: "Show countdown",
                    options: [.foreground]
                ),
            ],
            intentIdentifiers: [],
            options: []
        )
        // No producer posts this yet; registering it now means the future offline-report
        // notification only has to stamp its history target metadata to route correctly.
        let offlineReport = UNNotificationCategory(
            identifier: DeepLinkRouter.offlineReportCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category, nudge, watchRest, offlineReport])
    }

    func requestAuthorizationIfNeeded() {
        Task { @MainActor [weak self] in
            _ = await self?.authorizer.ensureAuthorized()
        }
    }

    func scheduleRestEnd(after seconds: Int) {
        guard seconds > 0 else { return }
        if let previous = identifier {
            center.removePendingNotificationRequests(withIdentifiers: [previous])
            center.removeDeliveredNotifications(withIdentifiers: [previous])
        }
        let id = RestEndNotification.newIdentifier()
        let token = UUID()
        identifier = id
        generation = token
        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.authorizer.ensureAuthorized()
            guard granted, self.generation == token, self.identifier == id else { return }
            let request = RestEndNotification.request(identifier: id, after: seconds)
            do {
                try await self.center.add(request)
            } catch {
                return
            }
            // A Live Activity intent, or a newer schedule, may have replaced this alert while the
            // add was suspended. Remove the request that lost the race.
            guard self.generation == token, self.identifier == id else {
                self.center.removePendingNotificationRequests(withIdentifiers: [id])
                self.center.removeDeliveredNotifications(withIdentifiers: [id])
                return
            }
        }
    }

    func cancel() {
        generation = UUID()
        guard let identifier else { return }
        self.identifier = nil
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    /// Records a rest that ended by itself, on the ticker, rather than one the person ended.
    ///
    /// The delivered notification is deliberately left alone. The system presents it on the very
    /// tick the ticker fires, so removing it here made the banner appear and vanish in the same
    /// instant; it now stays in Notification Center until the person taps it, the next rest
    /// replaces it, or an explicit skip/finish cancels it. Only a still-pending request is dropped,
    /// which can happen when the tick lands just before the trigger.
    func completeNaturally() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        // The in-app chime is independent of the notification grant: a rest that ends with the
        // app open must be audible even when notifications were denied.
        RestSoundPlayer.shared.playCompletion()
        if let identifier {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
        }
    }

    func acknowledgeDelivered() {
        guard let identifier else { return }
        self.identifier = nil
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

/// The UIKit delegate entry point. It registers the notification category and starts background
/// services before the SwiftUI scene exists so a queued watch delivery is never missed.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { @MainActor in
            RestNotificationManager.shared.registerCategory()
            // Activate WatchConnectivity before the scene exists: a queued watch transfer can
            // launch the app in the background, and the rest mirror must be listening for it.
            WatchBackgroundBridge.start()
            // Belt and braces: an intent can run before SwiftUI's App.init on a background launch.
            IntentServices.register(LiveIntentDataProvider())
        }
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // A rest that ends with the app open is announced by the app's own chime, so the banner is
        // shown without the notification's sound; everywhere else the system sound is kept.
        if notification.request.content.categoryIdentifier
            == RestNotificationManager.categoryIdentifier {
            completionHandler([.banner, .list])
            return
        }
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        let action = response.actionIdentifier
        Task { @MainActor in
            // Side effects first, exactly as before routing existed: a watch-rest tap still
            // starts the workout card, and the rest alert's Done action (and its default tap)
            // still records the rest as done. Routing is added on top, never instead.
            if category == WatchRestNotifier.categoryIdentifier {
                WatchRestReceiver.shared.noteNotificationTapped()
            }
            if category == RestNotificationManager.categoryIdentifier,
               action == RestNotificationManager.doneActionIdentifier
                   || action == UNNotificationDefaultActionIdentifier {
                RestNotificationManager.shared.acknowledgeDelivered()
                NotificationCenter.default.post(name: .restNotificationDone, object: nil)
            }
            // The router holds the route until the model is paired and settled, so a tap that
            // cold-launches the app is applied once the scene and first refresh are ready. The
            // rest Done action maps to no route and stays non-navigating.
            if let route = NotificationRouteMapper.route(
                categoryIdentifier: category,
                actionIdentifier: action,
                userInfo: content.userInfo
            ) {
                DeepLinkRouter.shared.request(route)
            }
        }
        completionHandler()
    }
}
