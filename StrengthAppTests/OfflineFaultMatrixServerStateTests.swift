import XCTest

@testable import StrengthApp
import StrengthCore

/// WP5 fault-injection matrix — server faults, concurrency and local-state rows.
@MainActor
final class OfflineFaultMatrixServerStateTests: XCTestCase {
    func testTransportFailureHoldsWatchSetAndRetriesOnce() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let fault = FaultHTTPTransport(base: server)
        fault.schedulePersistent(
            .transport(URLError(.notConnectedToInternet)), when: isSetPost
        )
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, transport: fault
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        phone.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await awaitFaultAcks(phone.connectivity, count: 1)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(acks.last?.held, true, "the phone owns the watch work")
        XCTAssertTrue(server.committedKeys.isEmpty)
        XCTAssertEqual(
            phone.model.pendingOfflineOperations.map(\.operationId), [operation.operationId]
        )

        fault.removeAllFaults()
        await phone.model.syncOfflineCapture()
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func test5xxHoldsWatchSetAndRetriesOnce() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let fault = FaultHTTPTransport(base: server)
        fault.schedulePersistent(
            .status(503, Data(#"{"error":"server unavailable"}"#.utf8)),
            when: isSetPost
        )
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, transport: fault
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        phone.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await awaitFaultAcks(phone.connectivity, count: 1)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(acks.last?.held, true)
        XCTAssertTrue(server.committedKeys.isEmpty)
        XCTAssertEqual(
            phone.model.pendingOfflineOperations.map(\.operationId), [operation.operationId]
        )

        fault.removeAllFaults()
        await phone.model.syncOfflineCapture()
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func test4xxConflictIsPreservedWithoutRetry() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let fault = FaultHTTPTransport(base: server)
        fault.schedule(
            .status(
                409,
                Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8)
            ),
            when: isSetPost
        )
        let connectivity = FaultWatchConnectivity()
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, transport: fault, connectivity: connectivity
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

        let acks = await awaitFaultAcks(connectivity, count: 1)
        let ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "late_event_rejected")
        XCTAssertTrue(server.committedKeys.isEmpty)
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
        let preserved = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.operationId == operation.operationId }
        )
        XCTAssertEqual(preserved.state, .conflict)
        XCTAssertTrue(preserved.lastError?.contains("removed") == true)
        XCTAssertTrue(engine.lastError?.contains("late_event_rejected") == true)

        await phone.model.syncOfflineCapture()
        XCTAssertTrue(server.committedKeys.isEmpty, "a definitive refusal is never retried")
    }

    func testIdempotentReplayAbsorbsResendAfterLostResponse() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let fault = FaultHTTPTransport(base: server)
        fault.schedule(
            .forwardThenTransport(URLError(.networkConnectionLost)), when: isSetPost
        )
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, transport: fault
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        phone.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await awaitFaultAcks(phone.connectivity, count: 1)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(acks.last?.held, true, "the response was lost after the server committed")
        XCTAssertEqual(server.committedKeys, [operation.operationId])

        await phone.model.syncOfflineCapture()
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one commit")
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(
            server.postKeys.filter { $0 == operation.operationId }.count, 2,
            "the retry repeated the same idempotency key"
        )
    }

    func testPhoneAndWatchLogSameExerciseAndPhoneFinishesFirst() async throws {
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

        let phoneSaved = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: 0.62,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-set"
        )
        XCTAssertTrue(phoneSaved)
        await phone.model.syncOfflineCapture()
        let finish = await phone.model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "phone-finish"
        )
        XCTAssertNotNil(finish)
        await phone.model.syncOfflineCapture()
        XCTAssertNil(phone.model.activeWorkout)
        XCTAssertEqual(server.completedWorkout?.sets?.count, 1)

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        watch.bind(engine, to: connectivity)
        try watch.recordIsolatedSet(engine, entry: WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 2,
            loadKg: 150,
            reps: 5,
            rir: 1,
            velocityMps: 0.55
        ))
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )
        engine.handoffTransport = connectivity
        engine.handoffPendingOperations(force: true)

        let acks = await awaitFaultAcks(connectivity, count: 1)
        XCTAssertEqual(acks.last?.operationId, operation.operationId)
        XCTAssertEqual(acks.last?.status, .accepted)
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertTrue(server.refusedLateSetBodies.isEmpty)
        XCTAssertEqual(server.completedWorkout?.sets?.count, 2)
        XCTAssertEqual(
            server.completedWorkout?.sets?.filter { $0.exerciseId == "competition_squat" }.count,
            2
        )
        XCTAssertNil(phone.model.activeWorkout, "late work does not reopen the finished session")
    }

    func testPhoneFinishesFirstAndClosedWindowPreservesWatchRejection() async throws {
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

        let phoneSaved = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: 0.62,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-closed-set"
        )
        XCTAssertTrue(phoneSaved)
        await phone.model.syncOfflineCapture()
        let finish = await phone.model.completeWorkoutWithOutcome(
            CompleteWorkoutRequest(
                sessionRpe: 7, notRecorded: false, durationMin: 45, notes: nil
            ),
            idempotencyKey: "phone-closed-finish"
        )
        XCTAssertNotNil(finish)
        await phone.model.syncOfflineCapture()

        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        watch.bind(engine, to: connectivity)
        try watch.recordIsolatedSet(engine, entry: WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 2,
            loadKg: 150,
            reps: 5,
            rir: 1,
            velocityMps: 0.55
        ))
        let operation = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.kind == .addSet }
        )
        clock.advance(by: 8 * 24 * 60 * 60)
        engine.handoffTransport = connectivity
        engine.handoffPendingOperations(force: true)

        let acks = await awaitFaultAcks(connectivity, count: 1)
        let ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, operation.operationId)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "reconciliation_window_closed")
        XCTAssertEqual(server.completedWorkout?.sets?.count, 1)
        XCTAssertEqual(server.refusedLateSetBodies.count, 1)
        let preserved = try XCTUnwrap(
            try watch.capture.store.load().operations.first { $0.operationId == operation.operationId }
        )
        XCTAssertEqual(preserved.state, .conflict)
    }

    func testPhoneQueueFullRefusesWithVisibleMessageAndPreservesWork() async throws {
        let clock = TestClock(FaultTestData.clock)
        let capture = try CaptureStoreHarness(clock: clock, prefix: "fault-phone-full")
        let workout = FaultServerTransport.decodeWorkout(Fixtures.workoutInProgress)
        try capture.saturate(with: workout)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        server.offlinePosts = true
        let phone = try FaultPhoneEnvironment(
            server: server, clock: clock, capture: capture
        )
        defer { phone.cleanUp() }
        await phone.launch()
        let before = try capture.store.load().operations.map(\.operationId)

        let saved = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 60,
                planItemIndex: 0
            ),
            idempotencyKey: "set-when-full"
        )

        XCTAssertFalse(saved)
        XCTAssertTrue(
            phone.model.mutationError?.lowercased().contains("queue is full") == true,
            "the refusal is visible: \(phone.model.mutationError ?? "none")"
        )
        XCTAssertEqual(phone.model.pendingOfflineOperations.count, OfflineCaptureStore.maxOperations)
        XCTAssertEqual(try capture.store.load().operations.map(\.operationId), before)
    }

    func testPhoneStorageWriteFailureRefusesWithVisibleMessageAndPreservesWork() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        server.offlinePosts = true
        let existing = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "existing-phone"
        )
        XCTAssertTrue(existing)
        await phone.model.syncOfflineCapture()

        try phone.capture.failWrites()
        defer { try? phone.capture.restoreWrites() }
        let saved = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 145,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0
            ),
            idempotencyKey: "new-phone"
        )

        XCTAssertFalse(saved)
        XCTAssertTrue(
            phone.model.mutationError?.lowercased().contains("storage failed") == true
                || phone.model.mutationError?.lowercased().contains("locked") == true,
            "the refusal is visible: \(phone.model.mutationError ?? "none")"
        )
        XCTAssertEqual(
            phone.model.pendingOfflineOperations.map(\.operationId), ["existing-phone"]
        )
        XCTAssertEqual(
            try phone.capture.store.load().operations.map(\.operationId), ["existing-phone"]
        )
    }

    func testWatchQueueFullRefusesWithVisibleMessageAndPreservesWork() async throws {
        let clock = TestClock(FaultTestData.clock)
        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        try watch.acceptOperations(engine, kind: .executionEvents)
        try watch.capture.fillQueue(workoutId: "workout-1")
        let before = try watch.capture.store.load().operations.map(\.operationId)
        XCTAssertEqual(before.count, OfflineCaptureStore.maxOperations)

        let result = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62
        ))

        XCTAssertFalse(result.persisted)
        guard case .storage(let message) = result.stop else {
            return XCTFail("expected a storage refusal")
        }
        XCTAssertTrue(message.lowercased().contains("queue is full"))
        XCTAssertTrue(engine.lastError?.lowercased().contains("queue is full") == true)
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertEqual(try watch.capture.store.load().operations.map(\.operationId), before)
    }

    func testWatchStorageWriteFailureRefusesWithVisibleMessageAndPreservesWork() async throws {
        let clock = TestClock(FaultTestData.clock)
        let watch = try FaultWatchEnvironment(clock: clock)
        defer { watch.cleanUp() }
        let engine = watch.makeEngine(handoff: nil)
        try await watch.startLocal(engine)
        try watch.recordIsolatedSet(engine)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 145, reps: 3)
        try watch.acceptOperations(engine, kind: .executionEvents)
        let before = try watch.capture.store.load().operations.map(\.operationId)
        XCTAssertEqual(before.count, 1)
        try watch.capture.failWrites()
        defer { try? watch.capture.restoreWrites() }
        let result = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 2,
            loadKg: 145,
            reps: 3,
            rir: 2,
            velocityMps: 0.60
        ))

        XCTAssertFalse(result.persisted)
        guard case .storage(let message) = result.stop else {
            return XCTFail("expected a storage refusal")
        }
        XCTAssertTrue(
            message.lowercased().contains("storage failed")
                || message.lowercased().contains("locked")
        )
        XCTAssertTrue(
            engine.lastError?.lowercased().contains("storage failed") == true
                || engine.lastError?.lowercased().contains("locked") == true
        )
        XCTAssertEqual(engine.pendingSetCount, 1)
        XCTAssertEqual(try watch.capture.store.load().operations.map(\.operationId), before)
    }
}

/// True for a mutation to the active workout's set collection.
private func isSetPost(_ request: URLRequest) -> Bool {
    request.httpMethod == "POST" && (request.url?.path.hasSuffix("/sets") ?? false)
}
