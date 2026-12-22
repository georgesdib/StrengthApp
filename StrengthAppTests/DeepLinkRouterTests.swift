import XCTest
import UserNotifications
@testable import StrengthApp
import StrengthCore

@MainActor
final class DeepLinkRouterTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "deep-link.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - URL parsing

    func testParsesCanonicalRoutes() {
        XCTAssertEqual(route("strengthapp://today"), .today)
        XCTAssertEqual(route("strengthapp://workout"), .workout)
        XCTAssertEqual(route("strengthapp://history"), .historyList)
        XCTAssertEqual(
            route("strengthapp://history/session-1"),
            .history(sessionID: "session-1", report: false)
        )
        XCTAssertEqual(
            route("strengthapp://history/session-1/report"),
            .history(sessionID: "session-1", report: true)
        )
    }

    func testParsingToleratesCaseTrailingSlashAndPathOnlySpelling() {
        XCTAssertEqual(route("StrengthApp://TODAY"), .today)
        XCTAssertEqual(route("strengthapp://today/"), .today)
        XCTAssertEqual(route("strengthapp:///workout"), .workout)
        XCTAssertEqual(
            route("strengthapp://history/session-1/REPORT"),
            .history(sessionID: "session-1", report: true)
        )
    }

    func testMalformedURLsAreRejected() {
        for raw in [
            "https://today",
            "strengthapp://settings",
            "strengthapp://reminder",
            "strengthapp://today/extra",
            "strengthapp://workout/session-1",
            "strengthapp://history/session-1/extra",
            "strengthapp://history/session-1/reports",
            "strengthapp://history//report",
            "strengthapp://today?source=widget",
            "strengthapp://today#top",
            "strengthapp://user@today",
            "strengthapp://today:8080",
            "strengthapp://history/has%20space",
            "strengthapp://history/encoded%2Fslash",
            "strengthapp://",
            "strengthapp:",
        ] {
            XCTAssertNil(route(raw), raw)
        }
    }

    func testRouteURLsRoundTrip() {
        let routes: [AppRoute] = [
            .today, .workout, .historyList,
            .history(sessionID: "session-1", report: false),
            .history(sessionID: "session-1", report: true),
            .history(sessionID: "id:with:colons", report: true),
        ]
        for expected in routes {
            let url = expected.url
            XCTAssertNotNil(url, "\(expected)")
            XCTAssertEqual(url.flatMap(AppRoute.init(url:)), expected)
        }
        XCTAssertEqual(AppRoute.today.url?.absoluteString, "strengthapp://today")
        XCTAssertEqual(AppRoute.workout.url?.absoluteString, "strengthapp://workout")
        XCTAssertEqual(
            AppRoute.history(sessionID: "session-1", report: true).url?.absoluteString,
            "strengthapp://history/session-1/report"
        )
        // The reminder target is notification-only and deliberately has no URL.
        XCTAssertNil(AppRoute.reminder.url)
    }

    // MARK: - Notification metadata

    func testNotificationMetadataRoundTrips() {
        let routes: [AppRoute] = [
            .today, .reminder, .workout, .historyList,
            .history(sessionID: "session-1", report: false),
            .history(sessionID: "session-1", report: true),
        ]
        for expected in routes {
            XCTAssertEqual(
                AppRoute(notificationUserInfo: expected.notificationUserInfo),
                expected
            )
        }
    }

    func testMalformedNotificationMetadataIsRejected() {
        XCTAssertNil(AppRoute(notificationUserInfo: [:]))
        XCTAssertNil(AppRoute(notificationUserInfo: ["kind": "nudge"]))
        XCTAssertNil(AppRoute(notificationUserInfo: [AppRoute.notificationRouteKey: "bogus"]))
        XCTAssertNil(AppRoute(notificationUserInfo: [AppRoute.notificationRouteKey: "history"]))
        XCTAssertNil(AppRoute(notificationUserInfo: [
            AppRoute.notificationRouteKey: "history_report",
            AppRoute.notificationSessionIDKey: "has space",
        ]))
        XCTAssertNil(AppRoute(notificationUserInfo: [
            AppRoute.notificationRouteKey: 42,
        ]))
    }

    func testRestEndNotificationCarriesWorkoutTarget() {
        let request = RestEndNotification.request(identifier: "rest-end-test", after: 60)
        XCTAssertEqual(request.content.userInfo["kind"] as? String, "rest_end")
        XCTAssertEqual(
            AppRoute(notificationUserInfo: request.content.userInfo),
            .workout
        )
    }

    // MARK: - Persisted form

    func testStorageValueRoundTrips() {
        let routes: [AppRoute] = [
            .today, .reminder, .workout, .historyList,
            .history(sessionID: "session-1", report: false),
            .history(sessionID: "id:with:colons", report: true),
        ]
        for expected in routes {
            XCTAssertEqual(AppRoute(storageValue: expected.storageValue), expected)
        }
        XCTAssertNil(AppRoute(storageValue: "bogus"))
        XCTAssertNil(AppRoute(storageValue: "history:"))
        XCTAssertNil(AppRoute(storageValue: "history:has space"))
    }

    // MARK: - Notification-to-route mapping

    func testReminderTapRoutesToReminderWithOrWithoutMetadata() {
        XCTAssertEqual(
            map(category: NudgeScheduler.categoryIdentifier, action: UNNotificationDefaultActionIdentifier),
            .reminder
        )
        XCTAssertEqual(
            map(
                category: NudgeScheduler.categoryIdentifier,
                action: UNNotificationDefaultActionIdentifier,
                userInfo: AppRoute.reminder.notificationUserInfo
            ),
            .reminder
        )
        XCTAssertNil(map(
            category: NudgeScheduler.categoryIdentifier,
            action: UNNotificationDismissActionIdentifier
        ))
    }

    func testRestDefaultTapRoutesToWorkoutButDoneDoesNotNavigate() {
        XCTAssertEqual(
            map(
                category: RestEndNotification.categoryIdentifier,
                action: UNNotificationDefaultActionIdentifier,
                userInfo: AppRoute.workout.notificationUserInfo
            ),
            .workout
        )
        // A rest alert delivered by an older build carries no metadata; the category decides.
        XCTAssertEqual(
            map(
                category: RestEndNotification.categoryIdentifier,
                action: UNNotificationDefaultActionIdentifier
            ),
            .workout
        )
        XCTAssertNil(map(
            category: RestEndNotification.categoryIdentifier,
            action: RestNotificationManager.doneActionIdentifier,
            userInfo: AppRoute.workout.notificationUserInfo
        ))
        XCTAssertNil(map(
            category: RestEndNotification.categoryIdentifier,
            action: UNNotificationDismissActionIdentifier
        ))
    }

    func testWatchRestTapAndShowActionRouteToWorkout() {
        XCTAssertEqual(
            map(
                category: WatchRestNotifier.categoryIdentifier,
                action: UNNotificationDefaultActionIdentifier
            ),
            .workout
        )
        XCTAssertEqual(
            map(
                category: WatchRestNotifier.categoryIdentifier,
                action: WatchRestNotifier.showActionIdentifier,
                userInfo: AppRoute.workout.notificationUserInfo
            ),
            .workout
        )
        XCTAssertNil(map(
            category: WatchRestNotifier.categoryIdentifier,
            action: "watch-rest.bogus"
        ))
    }

    func testOfflineReportTapRoutesToHistoryReport() {
        let target = AppRoute.history(sessionID: "session-9", report: true)
        XCTAssertEqual(
            map(
                category: DeepLinkRouter.offlineReportCategoryIdentifier,
                action: UNNotificationDefaultActionIdentifier,
                userInfo: target.notificationUserInfo
            ),
            target
        )
        // Missing or malformed session metadata falls back to the History list.
        XCTAssertEqual(
            map(
                category: DeepLinkRouter.offlineReportCategoryIdentifier,
                action: UNNotificationDefaultActionIdentifier
            ),
            .historyList
        )
    }

    func testUnknownCategoryRoutesOnlyWithMetadataOnDefaultTap() {
        XCTAssertEqual(
            map(
                category: "future-thing",
                action: UNNotificationDefaultActionIdentifier,
                userInfo: AppRoute.today.notificationUserInfo
            ),
            .today
        )
        XCTAssertNil(map(
            category: "future-thing",
            action: UNNotificationDefaultActionIdentifier
        ))
        XCTAssertNil(map(
            category: "future-thing",
            action: "future-thing.action",
            userInfo: AppRoute.today.notificationUserInfo
        ))
    }

    // MARK: - Destination resolution and missing-target fallback

    func testReminderAndWorkoutResolveAgainstActiveWorkout() {
        XCTAssertEqual(
            DeepLinkDestination.resolve(.reminder, hasActiveWorkout: true),
            .activeWorkout
        )
        XCTAssertEqual(
            DeepLinkDestination.resolve(.reminder, hasActiveWorkout: false),
            .today
        )
        XCTAssertEqual(
            DeepLinkDestination.resolve(.workout, hasActiveWorkout: true),
            .activeWorkout
        )
        // A finished-elsewhere workout falls back cleanly to Today.
        XCTAssertEqual(
            DeepLinkDestination.resolve(.workout, hasActiveWorkout: false),
            .today
        )
        // The widget's Today route stays on Today even mid-workout.
        XCTAssertEqual(
            DeepLinkDestination.resolve(.today, hasActiveWorkout: true),
            .today
        )
        XCTAssertEqual(
            DeepLinkDestination.resolve(.historyList, hasActiveWorkout: true),
            .historyList
        )
        XCTAssertEqual(
            DeepLinkDestination.resolve(
                .history(sessionID: "session-1", report: true),
                hasActiveWorkout: false
            ),
            .history(sessionID: "session-1", report: true)
        )
    }

    func testOnlyA404IsAStaleHistoryTarget() {
        XCTAssertTrue(DeepLinkRouter.isStaleHistoryTarget(
            APIError.http(status: 404, message: "not found", fields: [:])
        ))
        XCTAssertTrue(DeepLinkRouter.isStaleHistoryTarget(
            APIError.server(status: 404, code: "not_found", message: "gone", fields: [:], details: [:])
        ))
        XCTAssertFalse(DeepLinkRouter.isStaleHistoryTarget(
            APIError.http(status: 500, message: "boom", fields: [:])
        ))
        XCTAssertFalse(DeepLinkRouter.isStaleHistoryTarget(APIError.transport("offline")))
        XCTAssertFalse(DeepLinkRouter.isStaleHistoryTarget(
            NSError(domain: "test", code: 404)
        ))
    }

    // MARK: - Pending route: cold launch, warm tap, idempotent consumption

    func testPendingRouteWaitsForReadinessAndConsumesOnce() {
        let router = DeepLinkRouter(defaults: defaults)
        router.request(.reminder)
        XCTAssertEqual(router.pendingRoute, .reminder)
        // Not paired / still refreshing: the route stays pending.
        XCTAssertNil(router.consumePendingIfReady(false))
        XCTAssertEqual(router.pendingRoute, .reminder)
        XCTAssertEqual(router.consumePendingIfReady(true), .reminder)
        XCTAssertNil(router.pendingRoute)
        // Idempotent: a second readiness change finds nothing to apply again.
        XCTAssertNil(router.consumePendingIfReady(true))
    }

    func testPendingRouteSurvivesRelaunchUntilConsumed() {
        let first = DeepLinkRouter(defaults: defaults)
        first.request(.history(sessionID: "session-1", report: true))
        // A new process (a fresh router over the same defaults) restores the held route.
        let relaunched = DeepLinkRouter(defaults: defaults)
        XCTAssertEqual(
            relaunched.pendingRoute,
            .history(sessionID: "session-1", report: true)
        )
        XCTAssertEqual(
            relaunched.consumePendingIfReady(true),
            .history(sessionID: "session-1", report: true)
        )
        // Consumption cleared the persisted record, so the next launch does not replay it.
        XCTAssertNil(DeepLinkRouter(defaults: defaults).pendingRoute)
    }

    func testExpiredPendingRouteIsDropped() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(start)
        let router = DeepLinkRouter(defaults: defaults, now: clock.provider)
        router.request(.workout)
        clock.set(start.addingTimeInterval(DeepLinkRouter.pendingLifetime - 1))
        XCTAssertEqual(
            DeepLinkRouter(defaults: defaults, now: clock.provider).pendingRoute,
            .workout
        )
        clock.set(start.addingTimeInterval(DeepLinkRouter.pendingLifetime + 1))
        XCTAssertNil(DeepLinkRouter(defaults: defaults, now: clock.provider).pendingRoute)
        // The expired record was cleared, not merely ignored for this launch.
        clock.set(start)
        XCTAssertNil(DeepLinkRouter(defaults: defaults, now: clock.provider).pendingRoute)
    }

    func testNewerRouteReplacesUnappliedOlderRoute() {
        let router = DeepLinkRouter(defaults: defaults)
        router.request(.today)
        router.request(.workout)
        XCTAssertEqual(router.consumePendingIfReady(true), .workout)
    }

    func testMalformedURLRequestChangesNothing() {
        let router = DeepLinkRouter(defaults: defaults)
        XCTAssertFalse(router.request(url: URL(string: "strengthapp://bogus")!))
        XCTAssertFalse(router.request(url: URL(string: "https://example.com/today")!))
        XCTAssertNil(router.pendingRoute)
        XCTAssertTrue(router.request(url: URL(string: "strengthapp://today")!))
        XCTAssertEqual(router.pendingRoute, .today)
        // A malformed link does not displace a route already waiting.
        XCTAssertFalse(router.request(url: URL(string: "strengthapp://history/a/b/c")!))
        XCTAssertEqual(router.pendingRoute, .today)
    }

    func testHistoryRequestConsumptionIsIdempotent() {
        let router = DeepLinkRouter(defaults: defaults)
        router.requestHistory(HistoryDestination(sessionID: "session-1", openReport: true))
        let first = router.historyRequest
        XCTAssertEqual(first?.destination?.sessionID, "session-1")
        XCTAssertEqual(first?.destination?.openReport, true)
        // A newer request replaces the held one; consuming the stale id must not clear it.
        router.requestHistory(nil)
        let second = router.historyRequest
        XCTAssertNotEqual(first?.id, second?.id)
        XCTAssertNil(second?.destination)
        router.consumeHistoryRequest(id: first!.id)
        XCTAssertEqual(router.historyRequest, second)
        router.consumeHistoryRequest(id: second!.id)
        XCTAssertNil(router.historyRequest)
        router.consumeHistoryRequest(id: second!.id)
        XCTAssertNil(router.historyRequest)
    }

    // MARK: - Helpers

    private func route(_ raw: String) -> AppRoute? {
        URL(string: raw).flatMap(AppRoute.init(url:))
    }

    private func map(
        category: String,
        action: String,
        userInfo: [AnyHashable: Any] = [:]
    ) -> AppRoute? {
        NotificationRouteMapper.route(
            categoryIdentifier: category,
            actionIdentifier: action,
            userInfo: userInfo
        )
    }
}
