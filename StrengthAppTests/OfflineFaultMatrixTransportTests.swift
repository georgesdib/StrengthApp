import XCTest

@testable import StrengthApp
import StrengthCore

/// WP5 fault-injection matrix — transport rows.
@MainActor
final class OfflineFaultMatrixTransportTests: XCTestCase {
    func testPhoneUnreachableWhenWatchSendsDeliversLaterAndKeepsLedgerUntilAck() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let connectivity = FaultWatchConnectivity()
        connectivity.deliversToPhone = false
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, connectivity: connectivity
        )
        defer { phone.cleanUp() }
        await phone.launch()

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        watch.bind(engine, to: connectivity)
        try watch.recordIsolatedSet(engine)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        engine.handoffTransport = connectivity
        engine.handoffPendingOperations(force: true)

        XCTAssertEqual(
            connectivity.sentOperations.filter { $0.operation == .addSet }.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertTrue(connectivity.acks.isEmpty, "the unreachable phone has not acknowledged")
        XCTAssertTrue(server.committedKeys.isEmpty, "nothing reached the server yet")
        XCTAssertEqual(engine.pendingSetCount, 1, "the operation stays in the watch ledger")
        XCTAssertTrue(try watch.capture.store.load().operations.contains {
            $0.operationId == operation.operationId
        })

        connectivity.deliversToPhone = true
        connectivity.deliverQueuedHandoffsToPhone()
        let acks = await awaitFaultAcks(connectivity, count: 1)
        let ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, operation.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertEqual(server.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(try watch.capture.store.load().operations.isEmpty)
    }

    func testDuplicateDeliveryAppliesHandoffOnce() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        phone.connectivity.receiveUserInfo(message)
        let first = await awaitFaultAcks(phone.connectivity, count: 1)
        XCTAssertEqual(first.map(\.status), [.accepted])
        phone.connectivity.receiveUserInfo(message)
        let second = await awaitFaultAcks(phone.connectivity, count: 2)
        XCTAssertEqual(second.map(\.status), [.accepted, .accepted])

        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(phone.model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
    }

    func testLostAcknowledgementResendsSameIdentityAndCommitsOnce() async throws {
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
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        watch.bind(engine, to: connectivity)
        try watch.recordIsolatedSet(engine)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        var dropped = false
        connectivity.shouldDropAck = { ack in
            guard !dropped, ack.operationId == operation.operationId else { return false }
            dropped = true
            return true
        }
        engine.handoffTransport = connectivity
        engine.handoffPendingOperations(force: true)
        let firstAcks = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertTrue(dropped)
        XCTAssertEqual(firstAcks.first?.operationId, operation.operationId)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(engine.pendingSetCount, 1, "the lost ack left the work pending")

        connectivity.shouldDropAck = nil
        engine.handoffPendingOperations(force: true)
        let secondAcks = await awaitFaultAcks(connectivity, count: 2)
        XCTAssertEqual(secondAcks.last?.status, .accepted)
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one commit")
        XCTAssertEqual(
            server.postKeys.filter { $0 == operation.operationId }.count, 2,
            "the resend repeated the same idempotency key"
        )
    }

    func testOversizePayloadUsesFileFallbackWithoutTruncation() async throws {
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
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        watch.bind(engine, to: connectivity)
        let repCount = 2_000
        let entry = WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: repCount,
            rir: 2,
            velocityMps: 0.62,
            repVelocities: (1...repCount).map { index in
                RepVelocity(repIndex: index, velocityMps: 0.5 + Double(index) * 0.0001)
            }
        )
        try watch.recordIsolatedSet(engine, entry: entry)
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )

        engine.handoffTransport = connectivity
        engine.handoffPendingOperations(force: true)

        let file = try XCTUnwrap(connectivity.sentFiles.last)
        XCTAssertEqual(connectivity.sentFiles.count, 1)
        XCTAssertEqual(file.metadata["kind"] as? String, WatchHandoffProtocol.Kind.file)
        XCTAssertGreaterThan(file.data.count, WatchHandoffProtocol.maximumUserInfoBytes)
        let envelope = try XCTUnwrap(WatchHandoffEnvelope.decodeFile(file.data))
        let handed = try XCTUnwrap(envelope.operations.first { $0.operation == .addSet })
        XCTAssertEqual(handed.operationId, operation.operationId)
        let payload = try XCTUnwrap(handed.payload)
        let body = try XCTUnwrap(
            WatchHandoffCoding.decodeSnakeCase(AddSetRequest.self, from: payload)
        )
        XCTAssertEqual(body.repVelocities?.count, repCount)
        XCTAssertEqual(body.repVelocities?.last?.repIndex, repCount)
        let lastVelocity = try XCTUnwrap(body.repVelocities?.last?.velocityMps)
        XCTAssertEqual(lastVelocity, 0.5 + Double(repCount) * 0.0001, accuracy: 0.000001)

        let acks = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(engine.pendingSetCount, 0)
        let committed = try XCTUnwrap(
            server.committedSetRequest(forKey: operation.operationId)
        )
        XCTAssertEqual(committed.repVelocities?.count, repCount)
        XCTAssertEqual(committed.repVelocities?.last?.velocityMps ?? 0, lastVelocity, accuracy: 0.000001)
    }
}
