import XCTest

@testable import StrengthApp
import StrengthCore

/// WP5 fault-injection matrix — lifecycle rows, including week-long absence.
@MainActor
final class OfflineFaultMatrixLifecycleTests: XCTestCase {
    func testWatchKilledAfterLocalWriteBeforeSendRestoresLedgerAndSends() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let first = watch.makeEngine(handoff: nil)
        try await watch.startLocal(first)
        watch.bind(first, to: connectivity)
        try watch.recordIsolatedSet(first)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )
        XCTAssertTrue(connectivity.sentOperations.isEmpty, "nothing was sent before the kill")
        XCTAssertEqual(first.pendingSetCount, 1)

        let resumed = watch.makeEngine(handoff: connectivity)
        try resumed.restore()
        XCTAssertEqual(resumed.pendingSetCount, 1, "the ledger restores across a relaunch")
        watch.bind(resumed, to: connectivity)
        resumed.handoffPendingOperations(force: true)
        let acks = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertEqual(acks.last?.operationId, operation.operationId)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(resumed.pendingSetCount, 0)
    }

    func testWatchKilledAfterSendBeforeAckRestoresAndResendsSameIdentity() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let first = watch.makeEngine(handoff: nil)
        try await watch.startLocal(first)
        watch.bind(first, to: connectivity)
        try watch.recordIsolatedSet(first)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        var dropped = false
        connectivity.shouldDropAck = { ack in
            guard !dropped, ack.operationId == operation.operationId else { return false }
            dropped = true
            return true
        }
        first.handoffTransport = connectivity
        first.handoffPendingOperations(force: true)
        _ = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertTrue(dropped)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(first.pendingSetCount, 1)

        let resumed = watch.makeEngine(handoff: connectivity)
        try resumed.restore()
        XCTAssertEqual(resumed.pendingSetCount, 1)
        watch.bind(resumed, to: connectivity)
        connectivity.shouldDropAck = nil
        resumed.handoffPendingOperations(force: true)
        let acks = await awaitFaultAcks(connectivity, count: 2)
        XCTAssertEqual(acks.last?.operationId, operation.operationId)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(resumed.pendingSetCount, 0)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one commit")
        XCTAssertEqual(
            server.postKeys.filter { $0 == operation.operationId }.count, 2,
            "the relaunch re-sent the same idempotency key"
        )
    }

    func testPhoneKilledAfterReceiveBeforeAckRestoresOutboxAndAbsorbsResend() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        connectivity.deliversAcksToWatch = false
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        server.offlinePosts = true
        phone.connectivity.receiveUserInfo(message)
        let firstAcks = await awaitFaultAcks(phone.connectivity, count: 1)
        let held = try XCTUnwrap(firstAcks.last)
        XCTAssertEqual(held.status, .accepted)
        XCTAssertEqual(held.held, true)
        XCTAssertTrue(connectivity.deliveredAcks.isEmpty, "the phone died before the ack arrived")
        XCTAssertEqual(
            phone.model.pendingOfflineOperations.map(\.operationId), [operation.operationId]
        )

        let relaunched = phone.relaunch()
        await relaunched.onLaunch()
        let nextConnectivity = phone.connectivity
        nextConnectivity.receiveUserInfo(message)
        let resendAcks = await awaitFaultAcks(nextConnectivity, count: 1)
        XCTAssertEqual(resendAcks.last?.status, .accepted)
        XCTAssertEqual(resendAcks.last?.held, true, "the restored outbox absorbs the re-send")
        XCTAssertEqual(
            relaunched.pendingOfflineOperations.map(\.operationId), [operation.operationId]
        )

        server.offlinePosts = false
        await relaunched.syncOfflineCapture()
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testPhoneKilledAfterCommitBeforeAckAbsorbsResend() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        connectivity.deliversAcksToWatch = false
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        phone.connectivity.receiveUserInfo(message)
        let acks = await awaitFaultAcks(phone.connectivity, count: 1)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(acks.last?.held, false)
        XCTAssertTrue(connectivity.deliveredAcks.isEmpty)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)

        let relaunched = phone.relaunch()
        await relaunched.onLaunch()
        let nextConnectivity = phone.connectivity
        nextConnectivity.receiveUserInfo(message)
        let resendAcks = await awaitFaultAcks(nextConnectivity, count: 1)
        XCTAssertEqual(resendAcks.last?.status, .accepted)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one commit")
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
    }

    func testWeekLongAbsenceKeepsOperationsAndAppliesOpenLateWindow() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()
        try await finishPhoneSession(phone)

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let first = watch.makeEngine(handoff: nil)
        try await watch.startLocal(first)
        watch.bind(first, to: connectivity)
        try watch.recordIsolatedSet(first)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        clock.advance(by: 6 * 24 * 60 * 60)
        let resumed = watch.makeEngine(handoff: connectivity)
        try resumed.restore()
        XCTAssertEqual(resumed.pendingSetCount, 1, "operations persist across the absence")
        watch.bind(resumed, to: connectivity)
        resumed.handoffPendingOperations(force: true)

        let acks = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertEqual(acks.last?.operationId, operation.operationId)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertTrue(server.committedKeys.contains(operation.operationId))
        XCTAssertEqual(server.completedWorkout?.sets?.count, 1)
        XCTAssertTrue(server.refusedLateSetBodies.isEmpty)
        XCTAssertEqual(resumed.pendingSetCount, 0)
    }

    func testWeekLongAbsenceKeepsOperationsAndPreservesClosedWindowRejection() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()
        try await finishPhoneSession(phone)
        let completedSets = server.completedWorkout?.sets?.count ?? 0

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let first = watch.makeEngine(handoff: nil)
        try await watch.startLocal(first)
        watch.bind(first, to: connectivity)
        try watch.recordIsolatedSet(first)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        clock.advance(by: 8 * 24 * 60 * 60)
        let resumed = watch.makeEngine(handoff: connectivity)
        try resumed.restore()
        XCTAssertEqual(resumed.pendingSetCount, 1, "operations persist across the absence")
        watch.bind(resumed, to: connectivity)
        resumed.handoffPendingOperations(force: true)

        let acks = await awaitFaultAcks(connectivity, count: 1)
        let ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, operation.operationId)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "reconciliation_window_closed")
        XCTAssertFalse(server.committedKeys.contains(operation.operationId))
        XCTAssertEqual(server.refusedLateSetBodies.count, 1)
        XCTAssertEqual(server.completedWorkout?.sets?.count, completedSets)
        let preserved = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.operationId == operation.operationId }
        )
        XCTAssertEqual(preserved.state, .conflict)
        XCTAssertEqual(preserved.lastError, "The reconciliation window has closed.")
    }

    func testWeekLongPhoneOutboxPersistsAndCommitsAfterReconnect() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        server.offlinePosts = true

        let saved = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "week-phone"
        )
        XCTAssertTrue(saved)
        await phone.model.syncOfflineCapture()
        XCTAssertEqual(phone.model.pendingOfflineOperations.map(\.operationId), ["week-phone"])

        clock.advance(by: 8 * 24 * 60 * 60)
        XCTAssertTrue(try phone.capture.store.load().operations.contains {
            $0.operationId == "week-phone"
        })
        server.offlinePosts = false
        let relaunched = phone.relaunch()
        await relaunched.onLaunch()
        await relaunched.syncOfflineCapture()
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(server.committedKeys, ["week-phone"])
    }

    private func finishPhoneSession(_ phone: FaultPhoneEnvironment) async throws {
        let outcome = await phone.model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "phone-finish-window"
        )
        XCTAssertNotNil(outcome)
        await phone.model.syncOfflineCapture()
        XCTAssertNil(phone.model.activeWorkout)
        XCTAssertNotNil(phone.server.completedAt)
    }
}
