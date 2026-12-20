import XCTest
import ActivityKit
import UserNotifications
import StrengthCore
@testable import StrengthApp

/// A card handed out by the fake ActivityKit system.
@MainActor
private final class FakeWorkoutCard: WorkoutCardHandle {
    let id: String
    private(set) var state: WorkoutActivityAttributes.ContentState
    private(set) var updates: [WorkoutActivityAttributes.ContentState] = []
    private(set) var endCount = 0

    init(id: String, state: WorkoutActivityAttributes.ContentState) {
        self.id = id
        self.state = state
    }

    func update(_ content: ActivityContent<WorkoutActivityAttributes.ContentState>) async {
        state = content.state
        updates.append(content.state)
    }

    func end() async {
        endCount += 1
    }
}

/// The ActivityKit surface with gates so a start can be paused while an end lands.
@MainActor
private final class FakeWorkoutCardSystem: WorkoutCardSystem {
    var areActivitiesEnabled = true
    var isApplicationActive = true
    private(set) var cards: [FakeWorkoutCard] = []
    private(set) var requestCount = 0
    private(set) var closeAllCount = 0
    private(set) var requestStarted = false
    private(set) var closeAllStarted = false
    var requestGate: TestGate?
    var closeAllGate: TestGate?

    func listedCards() -> [any WorkoutCardHandle] {
        cards.filter { $0.endCount == 0 }.map { $0 as any WorkoutCardHandle }
    }

    func requestCard(
        content: ActivityContent<WorkoutActivityAttributes.ContentState>
    ) async throws -> any WorkoutCardHandle {
        requestCount += 1
        requestStarted = true
        if let gate = requestGate {
            requestGate = nil
            await gate.wait()
        }
        let card = FakeWorkoutCard(id: "card-\(requestCount)", state: content.state)
        cards.append(card)
        return card
    }

    func closeAll() async {
        closeAllCount += 1
        closeAllStarted = true
        if let gate = closeAllGate {
            closeAllGate = nil
            await gate.wait()
        }
        for card in cards where card.endCount == 0 {
            await card.end()
        }
    }
}

/// The notification centre with optional gated adds, so replacement races are deterministic.
@MainActor
private final class FakeRestNotificationCenter: RestEndNotificationCenter {
    private(set) var added: [UNNotificationRequest] = []
    private(set) var pending: [String: UNNotificationRequest] = [:]
    var delivered: Set<String> = []
    var authorized = true
    var gateAdds = false
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]

    func isAuthorized() async -> Bool {
        authorized
    }

    func add(_ request: UNNotificationRequest) async throws {
        added.append(request)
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

    /// Resumes the gated add for `identifier`.
    func release(_ identifier: String) {
        gates.removeValue(forKey: identifier)?.resume()
    }
}

/// Holds a value written by an injected closure without capturing a mutable local across actors.
@MainActor
private final class ValueBox<Value> {
    var value: Value?
}

/// Live Activity orphan-race and rest notification regressions (issue #34 item 11).
@MainActor
final class Issue34LiveActivityTests: XCTestCase {
    private func makeDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "Issue34LiveActivityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeController(
        system: FakeWorkoutCardSystem,
        defaults: UserDefaults
    ) -> WorkoutLiveActivityController {
        WorkoutLiveActivityController(defaults: defaults, system: system)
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

    /// Lets a task that was just released run to completion without waiting on a condition.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    // MARK: - Live Activity start/end race

    func testEndAllDuringAnInFlightStartEndsTheRequestedCardInsteadOfStoringIt() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let system = FakeWorkoutCardSystem()
        let gate = TestGate()
        system.requestGate = gate
        let controller = makeController(system: system, defaults: fixture.defaults)

        XCTAssertTrue(controller.startActive(source: .phone, workoutId: "w1"))
        await waitUntil { system.requestStarted }
        XCTAssertTrue(controller.isStartingCard)

        controller.endAll()
        XCTAssertFalse(controller.isStartingCard)

        await gate.openGate()
        await waitUntil { system.cards.first?.endCount == 1 }

        XCTAssertEqual(system.cards.count, 1)
        XCTAssertEqual(system.cards.first?.endCount, 1, "the late card is ended, not stored")
        XCTAssertFalse(controller.hasActivity, "the ended card is not resurrected")
    }

    func testEndAllWhileThePreviousCardsAreClosingPreventsANewRequest() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let system = FakeWorkoutCardSystem()
        let gate = TestGate()
        system.closeAllGate = gate
        let controller = makeController(system: system, defaults: fixture.defaults)

        XCTAssertTrue(controller.startActive(source: .phone, workoutId: "w1"))
        await waitUntil { system.closeAllStarted }

        controller.endAll()
        await gate.openGate()
        await settle()

        XCTAssertEqual(system.requestCount, 0, "no request is made after the end invalidated the start")
        XCTAssertFalse(controller.isStartingCard)
        XCTAssertFalse(controller.hasActivity)
    }

    func testEndWorkoutDuringAnInFlightStartEndsTheRequestedCard() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let system = FakeWorkoutCardSystem()
        let gate = TestGate()
        system.requestGate = gate
        let controller = makeController(system: system, defaults: fixture.defaults)

        XCTAssertTrue(controller.startRest(
            source: .phone,
            endDate: Date().addingTimeInterval(120),
            exerciseLabel: "Squat",
            workoutId: "w1"
        ))
        await waitUntil { system.requestStarted }

        controller.endWorkout("w1")
        XCTAssertFalse(controller.isStartingCard)

        await gate.openGate()
        await waitUntil { system.cards.first?.endCount == 1 }

        XCTAssertEqual(system.cards.count, 1)
        XCTAssertEqual(system.cards.first?.endCount, 1)
        XCTAssertFalse(controller.hasActivity)
    }

    func testEndWorkoutForAnotherWorkoutDoesNotCancelAnInFlightStart() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let system = FakeWorkoutCardSystem()
        let gate = TestGate()
        system.requestGate = gate
        let controller = makeController(system: system, defaults: fixture.defaults)

        XCTAssertTrue(controller.startRest(
            source: .phone,
            endDate: Date().addingTimeInterval(120),
            exerciseLabel: "Squat",
            workoutId: "w1"
        ))
        await waitUntil { system.requestStarted }

        controller.endWorkout("w2")
        XCTAssertTrue(controller.isStartingCard)

        await gate.openGate()
        await waitUntil { controller.hasActivity }

        XCTAssertEqual(system.cards.count, 1)
        XCTAssertEqual(system.cards.first?.endCount, 0)
        XCTAssertEqual(controller.workoutId, "w1")
    }

    // MARK: - Skip and +15 s notification rescheduling

    func testExtendControlMovesThePendingRestAlertToTheNewEnd() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let center = FakeRestNotificationCenter()
        let scheduler = RestEndNotificationScheduler(
            defaults: fixture.defaults,
            center: center
        )
        RestActivityStore.save(
            RestActivityState(
                workoutId: "w1",
                startedAt: Date().addingTimeInterval(-10),
                prescribedSeconds: 120,
                exerciseId: "bench_press"
            ),
            to: fixture.defaults
        )
        await scheduler.reschedule(after: 110)
        guard let oldID = fixture.defaults.string(
            forKey: RestEndNotification.identifierKey
        ) else {
            XCTFail("the initial rest alert was not recorded")
            return
        }
        XCTAssertNotNil(center.pending[oldID])

        let refreshed = ValueBox<RestActivityState>()
        await RestActivityControls.extendRest(
            defaults: fixture.defaults,
            scheduler: scheduler
        ) { state in
            refreshed.value = state
        }

        guard let newID = fixture.defaults.string(
            forKey: RestEndNotification.identifierKey
        ) else {
            XCTFail("the extended rest alert was not recorded")
            return
        }
        XCTAssertNotEqual(newID, oldID)
        XCTAssertNil(center.pending[oldID], "the alert at the old end is cancelled")
        XCTAssertNotNil(center.pending[newID])
        let trigger = center.pending[newID]?.trigger as? UNTimeIntervalNotificationTrigger
        XCTAssertEqual(trigger?.repeats, false)
        XCTAssertTrue(
            (123.0...128.0).contains(trigger?.timeInterval ?? 0),
            "\(trigger?.timeInterval ?? 0)"
        )
        XCTAssertEqual(refreshed.value?.addedSeconds, 15)
        XCTAssertEqual(RestActivityStore.load(from: fixture.defaults)?.addedSeconds, 15)
    }

    func testSkipControlCancelsThePendingRestAlert() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let center = FakeRestNotificationCenter()
        let scheduler = RestEndNotificationScheduler(
            defaults: fixture.defaults,
            center: center
        )
        RestActivityStore.save(
            RestActivityState(
                workoutId: "w1",
                startedAt: Date().addingTimeInterval(-10),
                prescribedSeconds: 120
            ),
            to: fixture.defaults
        )
        await scheduler.reschedule(after: 100)
        guard let oldID = fixture.defaults.string(
            forKey: RestEndNotification.identifierKey
        ) else {
            XCTFail("the rest alert was not recorded")
            return
        }
        center.delivered.insert(oldID)

        let activated = ValueBox<String>()
        await RestActivityControls.skipRest(
            defaults: fixture.defaults,
            scheduler: scheduler
        ) { workoutId in
            activated.value = workoutId
        }

        XCTAssertNil(fixture.defaults.string(forKey: RestEndNotification.identifierKey))
        XCTAssertTrue(center.pending.isEmpty, "no alert remains pending")
        XCTAssertTrue(center.delivered.isEmpty, "the delivered alert is cleared")
        XCTAssertEqual(activated.value, "w1")
        let completion = RestActivityStore.takeCompletion(from: fixture.defaults)
        XCTAssertEqual(completion?.outcome, "skipped")
        XCTAssertEqual(completion?.workoutId, "w1")
    }

    func testStaleAlertAddCannotReplaceANewerSchedule() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let center = FakeRestNotificationCenter()
        center.gateAdds = true
        let scheduler = RestEndNotificationScheduler(
            defaults: fixture.defaults,
            center: center
        )

        let first = Task { await scheduler.reschedule(after: 100) }
        await waitUntil { center.added.count == 1 }
        let firstID = center.added[0].identifier

        let second = Task { await scheduler.reschedule(after: 200) }
        await waitUntil { center.added.count == 2 }
        let secondID = center.added[1].identifier
        XCTAssertEqual(
            fixture.defaults.string(forKey: RestEndNotification.identifierKey),
            secondID
        )

        center.release(secondID)
        await second.value
        await waitUntil { center.pending[secondID] != nil }
        center.release(firstID)
        await first.value
        await waitUntil { center.pending[firstID] == nil }

        XCTAssertNil(center.pending[firstID])
        XCTAssertNotNil(center.pending[secondID])
        XCTAssertEqual(center.pending.count, 1)
    }

    func testCancelDuringAnInFlightAlertAddRemovesTheRequest() async {
        let fixture = makeDefaults()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let center = FakeRestNotificationCenter()
        center.gateAdds = true
        let scheduler = RestEndNotificationScheduler(
            defaults: fixture.defaults,
            center: center
        )

        let task = Task { await scheduler.reschedule(after: 100) }
        await waitUntil { center.added.count == 1 }
        let identifier = center.added[0].identifier

        scheduler.cancel()
        XCTAssertNil(fixture.defaults.string(forKey: RestEndNotification.identifierKey))

        center.release(identifier)
        await task.value

        XCTAssertTrue(center.pending.isEmpty)
    }
}
