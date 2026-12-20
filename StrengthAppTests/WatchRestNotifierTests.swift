import XCTest
import UserNotifications
import StrengthCore
@testable import StrengthApp

@MainActor
private final class FakeWatchRestCenter: WatchRestCenter {
    private(set) var started: [UNNotificationRequest] = []
    private(set) var pending: [String: UNNotificationRequest] = [:]
    private(set) var delivered: Set<String> = []
    var gateAdds = false
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]

    func add(_ request: UNNotificationRequest) async throws {
        started.append(request)
        if gateAdds {
            await withCheckedContinuation { continuation in
                gates[request.identifier] = continuation
            }
        }
        pending[request.identifier] = request
    }

    func removePending(withIdentifiers identifiers: [String]) {
        for identifier in identifiers {
            pending.removeValue(forKey: identifier)
        }
    }

    func removeDelivered(withIdentifiers identifiers: [String]) {
        delivered.subtract(identifiers)
    }

    func release(_ identifier: String) {
        gates.removeValue(forKey: identifier)?.resume()
    }
}

@MainActor
private final class AuthorizedWatchRestStub: NotificationAuthorizing {
    func status() async -> UNAuthorizationStatus { .authorized }
    func ensureAuthorized() async -> Bool { true }
}

@MainActor
final class WatchRestNotifierTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "watch-rest.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    private func makeNotifier(center: FakeWatchRestCenter) -> WatchRestNotifier {
        WatchRestNotifier(
            defaults: defaults,
            center: center,
            authorizer: AuthorizedWatchRestStub()
        )
    }

    private func snapshot(seconds: TimeInterval, label: String = "Squat") -> WatchRestSnapshot {
        WatchRestSnapshot(
            launchId: "launch-1",
            sequence: 1,
            sessionId: "session-1",
            endsAt: Date().addingTimeInterval(seconds),
            exerciseLabel: label
        )
    }

    /// The older rest's add finishes after the newer rest's, which used to make its cleanup
    /// remove the newer notification because both shared the identifier `watch-rest`.
    func testStaleAddCannotRemoveTheNewestRest() async {
        let center = FakeWatchRestCenter()
        center.gateAdds = true
        let notifier = makeNotifier(center: center)

        notifier.notify(snapshot(seconds: 120, label: "Squat"))
        await waitUntil { center.started.count == 1 }
        let oldID = center.started[0].identifier

        notifier.notify(snapshot(seconds: 90, label: "Bench"))
        await waitUntil { center.started.count == 2 }
        let newID = center.started[1].identifier
        XCTAssertNotEqual(oldID, newID)

        // Let the newer request land first, then the older one.
        center.release(newID)
        await waitUntil { center.pending[newID] != nil }
        center.release(oldID)
        await waitUntil { center.pending[oldID] == nil }

        XCTAssertNil(center.pending[oldID])
        XCTAssertNotNil(center.pending[newID])
        XCTAssertEqual(center.pending.count, 1)
    }

    /// A cancel that lands while an add is in flight must win when the add completes.
    func testCancelRemovesAnAddThatLandsAfterwards() async {
        let center = FakeWatchRestCenter()
        center.gateAdds = true
        let notifier = makeNotifier(center: center)

        notifier.notify(snapshot(seconds: 120))
        await waitUntil { center.started.count == 1 }
        let identifier = center.started[0].identifier

        notifier.cancel()
        center.release(identifier)
        await waitUntil { center.pending[identifier] == nil }

        XCTAssertTrue(center.pending.isEmpty)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        timeout: TimeInterval = 2
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("condition was not met within \(timeout)s")
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
