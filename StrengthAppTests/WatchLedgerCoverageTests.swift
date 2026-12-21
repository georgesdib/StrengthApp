import XCTest

@testable import StrengthApp
import StrengthCore

/// WP4: full watch ledger coverage (D-R8).
///
/// Exercises capability-aware handoff, correction and removal ledger entries, local-first start
/// from a persisted plan snapshot, and local-first abandon with preserve/drain/relaunch behaviour.
/// The engine is driven against a stub HTTP transport, a fake durable-handoff transport and a
/// stub phone relay, so every test is deterministic and no watch target or HealthKit is involved.
@MainActor
final class WatchLedgerCoverageTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-wp4-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    // MARK: - Capability-aware handoff

    func testBaselineHandoffPreservesAnUnsupportedCorrectionUntilCapabilityGainsIt() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.updateSet.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42]))
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("durable handoff must not touch the server")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()

        let stop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )

        XCTAssertTrue(stop.isRetryable, "the unsupported correction stays queued for later")
        let queued = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .updateSet })
        )
        XCTAssertEqual(queued.state, .pending)
        XCTAssertNil(queued.attemptedAt, "an unsupported operation is never marked attempted")
        XCTAssertTrue(engine.pending.contains { $0.operationId == queued.operationId })
        XCTAssertTrue(
            handoff.operations.filter { $0.operation == .updateSet }.isEmpty,
            "the older phone must not receive a body it cannot decode"
        )
        XCTAssertTrue(
            relay.requests.isEmpty,
            "a correction is handoff-only; the older phone relay is not a fallback"
        )
        XCTAssertTrue(transport.requests.isEmpty)

        // The phone updates and advertises the full operation set.
        handoff.supportedHandoffOperations = WatchHandoffOperationSupport.full
        engine.handoffPendingOperations(force: true)

        let sent = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .updateSet }))
        XCTAssertEqual(sent.operationId, queued.operationId)
        let refreshed = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == queued.operationId })
        )
        XCTAssertNotNil(refreshed.attemptedAt)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
    }

    func testBaselineCapabilityPreservesCorrectionAndRemovalUntilFullCapability() async throws {
        try seedConfirmedSet(sets: [42, 43], lastConfirmedSetId: 42, localKey: "local-1")
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let relay = CoverageRelay()
        let transport = AsyncStubTransport { _ in
            XCTFail("durable handoff must not touch the server")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()

        let correctionStop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        XCTAssertTrue(correctionStop.isRetryable)
        let removalStop = await engine.removeLastSet(session: session())
        XCTAssertTrue(removalStop.isRetryable)

        let capture = try store.load()
        let update = try XCTUnwrap(capture.operations.first(where: { $0.kind == .updateSet }))
        let removal = try XCTUnwrap(capture.operations.first(where: { $0.kind == .removeSet }))
        XCTAssertEqual(update.state, .pending)
        XCTAssertEqual(removal.state, .pending)
        XCTAssertNil(update.attemptedAt)
        XCTAssertNil(removal.attemptedAt)
        XCTAssertTrue(handoff.operations.filter {
            $0.operation == .updateSet || $0.operation == .removeSet
        }.isEmpty)
        XCTAssertTrue(relay.requests.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)

        handoff.supportedHandoffOperations = WatchHandoffOperationSupport.full
        engine.handoffPendingOperations(force: true)

        let sent = handoff.operations.filter {
            $0.operation == .updateSet || $0.operation == .removeSet
        }
        XCTAssertEqual(sent.map(\.operation), [.updateSet, .removeSet])
        XCTAssertEqual(sent.map(\.operationId), [update.operationId, removal.operationId])
    }

    // MARK: - Corrections and removals in the ledger

    func testCorrectionQueuesLedgerEntryAppliesOptimisticViewAndHandsOff() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let transport = AsyncStubTransport { _ in
            XCTFail("durable handoff must not touch the server")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff)
        try engine.restore()

        let stop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: 0.7, session: session()
        )

        XCTAssertEqual(stop, .allSent)
        let capture = try store.load()
        let queued = try XCTUnwrap(capture.operations.first(where: { $0.kind == .updateSet }))
        guard case .updateSet(let body) = queued.body else {
            return XCTFail("expected an update-set ledger entry")
        }
        XCTAssertEqual(body.setId, 42)
        XCTAssertEqual(body.loadKg, 145)
        XCTAssertEqual(body.reps, 3)
        XCTAssertEqual(body.rir, 1)
        XCTAssertEqual(body.velocityMps, 0.7)
        XCTAssertEqual(queued.state, .pending)
        XCTAssertNotNil(queued.attemptedAt, "handed-off work is marked attempted")
        XCTAssertEqual(queued.deviceId, "watch-1")
        XCTAssertEqual(queued.operationId.count, 36)

        let handed = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .updateSet }))
        XCTAssertEqual(handed.operationId, queued.operationId)
        let payload = try XCTUnwrap(handed.payload)
        let wireBody = try XCTUnwrap(
            WatchHandoffCoding.decodeSnakeCase(UpdateSetRequest.self, from: payload)
        )
        XCTAssertEqual(wireBody, body)

        // The optimistic row and the mapping are updated before any acknowledgement.
        let row = try XCTUnwrap(engine.workout?.sets?.first(where: { $0.setId == 42 }))
        XCTAssertEqual(row.loadKg, 145)
        XCTAssertEqual(row.reps, 3)
        XCTAssertEqual(row.rir, 1)
        XCTAssertEqual(row.velocity, 0.7)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?["local-1"], 42)
        XCTAssertEqual(engine.sessionRecord?.lastConfirmedLocalSetID, "local-1")
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRemovalQueuesLedgerEntryClearsOptimisticRowAndMapping() async throws {
        try seedConfirmedSet(sets: [42, 43], lastConfirmedSetId: 43, localKey: "local-2")
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let transport = AsyncStubTransport { _ in
            XCTFail("durable handoff must not touch the server")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff)
        try engine.restore()

        let stop = await engine.removeLastSet(session: session())

        XCTAssertEqual(stop, .allSent)
        let capture = try store.load()
        let queued = try XCTUnwrap(capture.operations.first(where: { $0.kind == .removeSet }))
        guard case .removeSet(let body) = queued.body else {
            return XCTFail("expected a remove-set ledger entry")
        }
        XCTAssertEqual(body.setId, 43)
        XCTAssertEqual(queued.state, .pending)
        XCTAssertEqual(queued.deviceId, "watch-1")
        let handed = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .removeSet }))
        XCTAssertEqual(handed.operationId, queued.operationId)
        let payload = try XCTUnwrap(handed.payload)
        XCTAssertEqual(
            try XCTUnwrap(WatchHandoffCoding.decodeSnakeCase(RemoveSetRequest.self, from: payload)).setId,
            43
        )

        // The removed row and its mapping clear immediately; the older confirmed set is untouched.
        XCTAssertEqual(engine.workout?.sets?.compactMap(\.setId), [42])
        XCTAssertNil(engine.lastConfirmedSetID)
        XCTAssertNil(engine.sessionRecord?.eventSetIDs?["local-2"])
        XCTAssertNil(engine.sessionRecord?.lastConfirmedLocalSetID)
        XCTAssertTrue(transport.requests.isEmpty)

        // No fallback to the older confirmed set: a second removal has no target.
        let second = await engine.removeLastSet(session: session())
        XCTAssertEqual(
            second,
            .conflict(code: "no_confirmed_set", message: "There is no confirmed set to remove.")
        )
        XCTAssertEqual(try store.load().operations.filter { $0.kind == .removeSet }.count, 1)
    }

    func testPendingSetIsNotACorrectionOrRemovalTargetAndIsNotRewritten() async throws {
        try seedPendingSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        let pendingBefore = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .addSet })
        )

        let correction = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        XCTAssertEqual(
            correction,
            .conflict(code: "no_confirmed_set", message: "There is no confirmed set to correct.")
        )
        let removal = await engine.removeLastSet(session: session())
        XCTAssertEqual(
            removal,
            .conflict(code: "no_confirmed_set", message: "There is no confirmed set to remove.")
        )

        // The pending set remains undo-only and untouched, and no correction or removal was queued.
        let capture = try store.load()
        XCTAssertEqual(capture.operations.map(\.kind), [.addSet])
        XCTAssertEqual(capture.operations.first?.body, pendingBefore.body)
        XCTAssertEqual(capture.operations.first?.operationId, pendingBefore.operationId)
        XCTAssertTrue(handoff.operations.filter {
            $0.operation == .updateSet || $0.operation == .removeSet
        }.isEmpty)
    }

    func testNoConfirmedMarkerDoesNotFallBackToAnOlderQueuedMapping() async throws {
        let workout = workoutFixture(setIds: [42, 43])
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0,
            eventSetIDs: ["local-1": 42, "local-2": 43],
            lastConfirmedLocalSetID: nil
        ))
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()

        let stop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )

        XCTAssertEqual(
            stop,
            .conflict(code: "no_confirmed_set", message: "There is no confirmed set to correct.")
        )
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testCorrectionOperationIDsAreUniquePerEditAndRetriesReuseThem() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()

        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        _ = await engine.correctLastSet(
            loadKg: 150, reps: 3, rir: 0, velocityMps: nil, session: session()
        )

        let updates = try store.load().operations.filter { $0.kind == .updateSet }
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(Set(updates.map(\.operationId)).count, 2, "unique per edit")
        XCTAssertEqual(updates[1].operationId.count, 36)
        XCTAssertEqual(engine.workout?.sets?.first?.loadKg, 150)

        // A retry keeps the queued row and its id: the resend uses the same operation id.
        let second = updates[1]
        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: second.operationId, status: .retry
        ))
        XCTAssertTrue(stop.isRetryable)
        let sendsBefore = handoff.operations.filter { $0.operationId == second.operationId }.count
        engine.handoffPendingOperations()
        let sendsAfter = handoff.operations.filter { $0.operationId == second.operationId }.count
        XCTAssertEqual(sendsAfter, sendsBefore + 1)
        XCTAssertEqual(
            try store.load().operations.first { $0.operationId == second.operationId }?.state,
            .pending
        )
    }

    func testCorrectionIsQueuedAfterEarlierLedgerOperations() async throws {
        try seedConfirmedSet()
        _ = try store.record(OfflineOperation(
            operationId: "op-earlier-add-set",
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0,
                performedAt: "2026-11-07T16:05:00.000Z"
            )),
            createdAt: clock,
            localSetId: -1
        ))
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()

        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )

        let capture = try store.load()
        XCTAssertEqual(capture.operations.map(\.kind), [.addSet, .updateSet])
        let handed = handoff.operations.map(\.operation)
        let addIndex = try XCTUnwrap(handed.firstIndex(of: .addSet))
        let updateIndex = try XCTUnwrap(handed.firstIndex(of: .updateSet))
        XCTAssertLessThan(addIndex, updateIndex, "the correction follows the set it addresses")
    }


    func testCorrectionIsQueuedAfterTheOperationsThatConfirmedTheTargetSet() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let captured = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil
        ))
        XCTAssertTrue(captured.persisted)
        let addSetHanded = try XCTUnwrap(
            handoff.operations.last(where: { $0.operation == .addSet })
        )
        // Acknowledge only the add-set with its committed row; its telemetry batch stays pending.
        let committed = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42]))
        )
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSetHanded.operationId,
            status: .accepted,
            held: false,
            result: committed
        ))
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertTrue(try store.load().operations.contains { $0.kind == .executionEvents })

        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )

        let capture = try store.load()
        let kinds = capture.operations.map(\.kind)
        let eventIndex = try XCTUnwrap(kinds.lastIndex(of: .executionEvents))
        let updateIndex = try XCTUnwrap(kinds.lastIndex(of: .updateSet))
        XCTAssertLessThan(eventIndex, updateIndex, "the correction is queued last")
        let handed = handoff.operations.map(\.operation)
        XCTAssertLessThan(
            try XCTUnwrap(handed.lastIndex(of: .executionEvents)),
            try XCTUnwrap(handed.lastIndex(of: .updateSet))
        )
    }

    func testAcceptedCorrectionAckRemovesTheOpAndMergesTheCommittedReceipt() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: 0.7, session: session()
        )
        let op = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .updateSet })
        )
        let correctedWorkout = workoutFixture(setIds: [42]).replacing(sets: [
            try XCTUnwrap(workoutFixture(setIds: [42]).sets?.first)
                .corrected(loadKg: 145, reps: 3, rir: 1, velocity: 0.7)
        ])
        let result = try XCTUnwrap(WatchHandoffCoding.encodeSnakeCase(correctedWorkout))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: op.operationId, status: .accepted, held: false, result: result
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertFalse(try store.load().operations.contains { $0.operationId == op.operationId })
        XCTAssertEqual(engine.workout?.sets?.first?.loadKg, 145)
        XCTAssertEqual(engine.workout?.sets?.first?.rir, 1)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?["local-1"], 42)
        XCTAssertEqual(engine.sessionRecord?.lastConfirmedLocalSetID, "local-1")
        XCTAssertNil(engine.lastError)
    }

    func testStaleCorrectionReceiptDoesNotRegressTheLocalCorrection() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        let op = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .updateSet })
        )
        // A re-sent operation can be answered from an older stored receipt that still carries
        // the original 140 kg / RIR 2 row.
        let staleResult = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42]))
        )

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: op.operationId, status: .accepted, held: false, result: staleResult
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.workout?.sets?.first?.loadKg, 145, "stale receipt must not regress")
        XCTAssertEqual(engine.workout?.sets?.first?.rir, 1)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
    }

    func testAcceptedRemovalAckDropsTheRowEvenWhenTheReceiptStillCarriesIt() async throws {
        try seedConfirmedSet(sets: [42, 43], lastConfirmedSetId: 43, localKey: "local-2")
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.removeLastSet(session: session())
        let op = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .removeSet })
        )
        let staleResult = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42, 43]))
        )

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: op.operationId, status: .accepted, held: false, result: staleResult
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.workout?.sets?.compactMap(\.setId), [42])
        XCTAssertNil(engine.lastConfirmedSetID)
        XCTAssertNil(engine.sessionRecord?.eventSetIDs?["local-2"])
        XCTAssertNil(engine.sessionRecord?.lastConfirmedLocalSetID)
        XCTAssertFalse(try store.load().operations.contains { $0.operationId == op.operationId })
    }

    func testRejectedCorrectionAckPreservesConflictAndSurfacesError() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        let op = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .updateSet })
        )

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: op.operationId,
            status: .rejected,
            errorCode: "late_event_rejected",
            errorMessage: "That set was removed."
        ))

        XCTAssertEqual(
            stop,
            .conflict(code: "late_event_rejected", message: "That set was removed.")
        )
        XCTAssertEqual(engine.lastError, "That set was removed. (late_event_rejected)")
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == op.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastError, "That set was removed.")
        XCTAssertEqual(engine.lastConfirmedSetID, 42, "the update keeps the confirmed mapping")
        // A rejected operation is preserved but never re-sent automatically.
        let sendsBefore = handoff.operations.filter { $0.operationId == op.operationId }.count
        engine.handoffPendingOperations(force: true)
        XCTAssertEqual(
            handoff.operations.filter { $0.operationId == op.operationId }.count,
            sendsBefore
        )
    }

    func testRejectedRemovalAckPreservesConflictAndSurfacesError() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.removeLastSet(session: session())
        let op = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .removeSet })
        )

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: op.operationId,
            status: .rejected,
            errorCode: "set_removed",
            errorMessage: "The set is already gone."
        ))

        XCTAssertEqual(stop, .conflict(code: "set_removed", message: "The set is already gone."))
        XCTAssertEqual(engine.lastError, "The set is already gone. (set_removed)")
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == op.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNil(engine.lastConfirmedSetID)
    }

    func testCorrectionSurvivesRelaunchWithTheSameIdentity() async throws {
        try seedConfirmedSet()
        let firstHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let first = makeEngine(handoff: firstHandoff)
        try first.restore()
        _ = await first.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        let sent = try XCTUnwrap(
            firstHandoff.operations.first(where: { $0.operation == .updateSet })
        )

        let secondHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let second = makeEngine(handoff: secondHandoff)
        try second.restore()

        XCTAssertEqual(second.phase, .active)
        XCTAssertEqual(second.pending.map(\.operationId), [sent.operationId])
        second.handoffPendingOperations(force: true)
        let resent = try XCTUnwrap(
            secondHandoff.operations.first(where: { $0.operation == .updateSet })
        )
        XCTAssertEqual(resent.operationId, sent.operationId)
        XCTAssertEqual(resent.payload, sent.payload)
    }

    func testMixedPairWithoutDurableHandoffSendsCorrectionsAndRemovalsThroughTheLiveRelay() async throws {
        try seedConfirmedSet(sets: [42, 43], lastConfirmedSetId: 42, localKey: "local-1")
        let handoff = CoverageHandoffTransport(
            supportsDurableHandoff: false, operations: WatchHandoffOperationSupport.baseline
        )
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.updateSet.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42, 43]))
        )
        relay.payloads[WatchRelayOperation.removeSet.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [43]))
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()

        let updateStop = await engine.correctLastSet(
            loadKg: 145, reps: 3, rir: 1, velocityMps: nil, session: session()
        )
        XCTAssertEqual(updateStop, .allSent)
        let removeStop = await engine.removeLastSet(session: session())
        XCTAssertEqual(removeStop, .allSent)

        XCTAssertEqual(relay.requests.map(\.operation), [.updateSet, .removeSet])
        XCTAssertTrue(handoff.userInfos.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertEqual(engine.workout?.sets?.compactMap(\.setId), [43])
        XCTAssertNil(engine.lastConfirmedSetID)
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    // MARK: - Online start local-first

    func testStartWithMatchingSnapshotIsLocalFirstAndHandsOffWithoutNetwork() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let transport = AsyncStubTransport { _ in
            XCTFail("local-first start must not call the server before local durability")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff)
        engine.cachedPlan = planCache()

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(started)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertEqual(engine.workout?.prescriptionId, "plan-1")
        XCTAssertEqual(engine.sessionRecord?.startedAt, clock)
        let capture = try store.load()
        let queued = try XCTUnwrap(capture.operations.first(where: { $0.kind == .start }))
        XCTAssertEqual(
            queued.operationId,
            OperationID.derived("start:plan-1:" + ServerClock.encodedISO(clock))
        )
        XCTAssertEqual(queued.state, .pending)
        XCTAssertNotNil(queued.attemptedAt)
        guard case .start(let body) = queued.body else {
            return XCTFail("expected a queued start")
        }
        XCTAssertEqual(body.executionId, "workout-1")
        XCTAssertEqual(body.issuedPlanId, "plan-1")
        XCTAssertEqual(body.startedAt, ServerClock.encodedISO(clock))
        let handed = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        XCTAssertEqual(handed.operationId, queued.operationId)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testStartWithProvidedClockRecordsTheServerOffset() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        let offsetClock = ServerClock(offset: -3_600)

        let started = await engine.start(
            issuedPlanID: "plan-1", session: session(), clock: offsetClock
        )

        XCTAssertTrue(started)
        let record = try XCTUnwrap(engine.sessionRecord)
        XCTAssertEqual(record.clockOffsetSeconds ?? 0, -3_600, accuracy: 1)
        XCTAssertEqual(
            record.startedAt.timeIntervalSince(clock.addingTimeInterval(-3_600)),
            0,
            accuracy: 1
        )
        let op = try XCTUnwrap(try store.load().operations.first(where: { $0.kind == .start }))
        guard case .start(let body) = op.body else {
            return XCTFail("expected a queued start")
        }
        XCTAssertEqual(body.startedAt, ServerClock.encodedISO(clock.addingTimeInterval(-3_600)))
    }

    func testAcceptedHeldStartKeepsTheLocalSession() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testAcceptedCommittedStartMergesTheReceiptAndKeepsTheSession() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        let committed = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42]))
        )

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: false, result: committed
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.sets?.compactMap(\.setId), [42])
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testRejectedStartAckClearsTheOptimisticSessionAndPreservesConflict() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        let sendsBefore = handoff.operations.filter { $0.operationId == start.operationId }.count

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .rejected,
            errorCode: "plan_consumed",
            errorMessage: "This plan was already started."
        ))

        XCTAssertEqual(
            stop,
            .conflict(
                code: "plan_consumed_details_required",
                message: "The server says this plan was already used but did not identify the "
                    + "workout. Update the Home Server before retrying; the start remains "
                    + "saved for review."
            )
        )
        XCTAssertEqual(engine.phase, .ready)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        let stored = try XCTUnwrap(
            capture.operations.first(where: { $0.operationId == start.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(
            stored.lastError,
            "The server says this plan was already used but did not identify the workout. "
                + "Update the Home Server before retrying; the start remains saved for review."
        )
        XCTAssertEqual(
            engine.lastError,
            "The server says this plan was already used but did not identify the workout. "
                + "Update the Home Server before retrying; the start remains saved for review. "
                + "(plan_consumed_details_required)"
        )
        engine.handoffPendingOperations(force: true)
        XCTAssertEqual(
            handoff.operations.filter { $0.operationId == start.operationId }.count,
            sendsBefore
        )
    }

    func testRejectedStartAckForAnOlderSessionDoesNotWipeANewerSession() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let firstStart = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = await engine.discard(session: session())
        // A second workout starts while the first start is still unacknowledged.
        engine.cachedPlan = planCache(issuedPlanId: "plan-2", executionId: "workout-2")
        let secondStarted = await engine.start(issuedPlanID: "plan-2", session: session())
        XCTAssertTrue(secondStarted)
        XCTAssertEqual(engine.workout?.workoutId, "workout-2")
        XCTAssertEqual(engine.phase, .active)

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: firstStart.operationId,
            status: .rejected,
            errorCode: "plan_consumed",
            errorMessage: "This plan was already started."
        ))

        XCTAssertEqual(
            stop,
            .conflict(
                code: "plan_consumed_details_required",
                message: "The server says this plan was already used but did not identify the "
                    + "workout. Update the Home Server before retrying; the start remains "
                    + "saved for review."
            )
        )
        XCTAssertEqual(engine.phase, .active, "the newer session stays live")
        XCTAssertEqual(engine.workout?.workoutId, "workout-2")
        XCTAssertNotNil(engine.sessionRecord)
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == firstStart.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
    }

    func testRelaunchResendsAQueuedStartWithTheSameIdentity() async throws {
        let firstHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let first = makeEngine(handoff: firstHandoff)
        first.cachedPlan = planCache()
        _ = await first.start(issuedPlanID: "plan-1", session: session())
        let sent = try XCTUnwrap(firstHandoff.operations.first(where: { $0.operation == .start }))

        let secondHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let second = makeEngine(handoff: secondHandoff)
        try second.restore()

        XCTAssertEqual(second.phase, .active)
        XCTAssertEqual(second.pending.map(\.operationId), [sent.operationId])
        second.handoffPendingOperations(force: true)
        let resent = try XCTUnwrap(
            secondHandoff.operations.first(where: { $0.operation == .start })
        )
        XCTAssertEqual(resent.operationId, sent.operationId)
        XCTAssertEqual(resent.payload, sent.payload)
    }

    func testStartWithoutMatchingSnapshotKeepsTheNetworkFirstFallback() async throws {
        let transport = AsyncStubTransport { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/workouts")
            return (200, Data(Fixtures.workoutInProgress.utf8))
        }
        let engine = makeEngine(transport: transport, requiresPhoneRelay: false)
        // A snapshot for a different issued plan is not a start input.
        engine.cachedPlan = WatchPlanCache(
            issuedPlanId: "plan-other",
            executionId: "workout-other",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan()
        )

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(started)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testExpiredSnapshotFallsBackToNetworkFirst() async throws {
        let transport = AsyncStubTransport { _ in throw APIError.transport("offline") }
        let engine = makeEngine(transport: transport, requiresPhoneRelay: false)
        engine.cachedPlan = planCache()
        clock = try XCTUnwrap(ServerClock.parse("2026-11-07T18:00:00+00:00"))

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertFalse(started)
        XCTAssertEqual(engine.phase, .ready)
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        XCTAssertTrue(capture.operations.isEmpty)
        XCTAssertEqual(transport.requests.count, 1, "the expired snapshot is not a start input")
    }

    func testLocalFirstStartDrainsThroughTheLiveRelayForAMixedPair() async throws {
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.start.rawValue] = Data(Fixtures.workoutInProgress.utf8)
        let handoff = CoverageHandoffTransport(
            supportsDurableHandoff: false, operations: WatchHandoffOperationSupport.baseline
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        engine.cachedPlan = planCache()

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(started)
        XCTAssertEqual(relay.requests.map(\.operation), [.start])
        XCTAssertTrue(handoff.userInfos.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testLiveRelayStartRejectionClearsTheOptimisticSession() async throws {
        let relay = CoverageRelay()
        relay.failures[WatchRelayOperation.start.rawValue] = APIError.server(
            status: 409,
            code: "workout_active",
            message: "Another workout is already active.",
            fields: [:],
            details: [:]
        )
        let handoff = CoverageHandoffTransport(
            supportsDurableHandoff: false, operations: WatchHandoffOperationSupport.baseline
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        engine.cachedPlan = planCache()

        let started = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertFalse(started)
        XCTAssertEqual(engine.phase, .ready)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        let stored = try XCTUnwrap(capture.operations.first(where: { $0.kind == .start }))
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(engine.lastError, "Another workout is already active. (workout_active)")
    }

    // MARK: - Abandon local-first

    func testDiscardQueuesAbandonLastAndPreservesPendingWork() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let transport = AsyncStubTransport { _ in
            XCTFail("durable handoff must not touch the server")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff)
        engine.cachedPlan = planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let captured = engine.recordSet(WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil
        ))
        XCTAssertTrue(captured.persisted)
        let before = try store.load().operations
        XCTAssertTrue(before.contains { $0.kind == .addSet })

        let stop = await engine.discard(session: session())

        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        XCTAssertEqual(capture.operations.map(\.kind).last, .abandon)
        XCTAssertEqual(
            capture.operations.dropLast().map(\.operationId),
            before.map(\.operationId),
            "earlier pending operations are preserved in order"
        )
        let abandon = try XCTUnwrap(capture.operations.last)
        XCTAssertEqual(abandon.state, .pending)
        XCTAssertEqual(abandon.operationId, OperationID.derived("abandon:workout-1"))
        XCTAssertEqual(abandon.deviceId, "watch-1")
        XCTAssertEqual(abandon.clockOffsetSeconds ?? 0, 0, accuracy: 1)
        XCTAssertEqual(stop, .allSent)
        XCTAssertTrue(handoff.operations.contains { $0.operation == .abandon })
        XCTAssertTrue(transport.requests.isEmpty)
        let handed = handoff.operations.map(\.operation)
        XCTAssertEqual(try XCTUnwrap(handed.lastIndex(of: .abandon)), handed.count - 1)
    }

    func testBaselinePhoneRelaysAbandonAndIgnoresItsReceipt() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.abandon.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42], status: "abandoned"))
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        engine.cachedPlan = planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))

        let stop = await engine.discard(session: session())

        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertTrue(
            handoff.operations.filter { $0.operation == .abandon }.isEmpty,
            "an older phone does not receive abandon over handoff"
        )
        XCTAssertEqual(relay.requests.map(\.operation), [.abandon])
        let capture = try store.load()
        XCTAssertNil(capture.activeWorkout, "an abandon receipt must not recreate the workout")
        XCTAssertNil(capture.session)
        XCTAssertTrue(capture.operations.isEmpty)
        XCTAssertEqual(stop, .allSent)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testMixedPairLiveRelayDiscardSendsAbandonAfterEarlierWork() async throws {
        _ = try store.setActiveWorkout(workoutFixture(setIds: []))
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0
        ))
        _ = try store.record(OfflineOperation(
            operationId: "op-add-set",
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0,
                performedAt: "2026-11-07T16:05:00.000Z"
            )),
            createdAt: clock,
            localSetId: -1
        ))
        let handoff = CoverageHandoffTransport(
            supportsDurableHandoff: false, operations: WatchHandoffOperationSupport.baseline
        )
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.addSet.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42]))
        )
        relay.payloads[WatchRelayOperation.abandon.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [42], status: "abandoned"))
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()

        let stop = await engine.discard(session: session())

        XCTAssertEqual(relay.requests.map(\.operation), [.addSet, .abandon])
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout, "an earlier receipt must not recreate the discarded workout")
        XCTAssertNil(engine.sessionRecord)
        XCTAssertTrue(try store.load().operations.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testAcceptedAbandonAckRemovesTheOpAndIgnoresItsReceipt() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))
        _ = await engine.discard(session: session())
        let abandon = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .abandon })
        )
        let receipt = try XCTUnwrap(WatchHandoffCoding.encodeSnakeCase(
            workoutFixture(setIds: [42], status: "abandoned")
        ))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: abandon.operationId,
            status: .accepted,
            held: false,
            result: receipt
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        let capture = try store.load()
        XCTAssertNil(capture.activeWorkout)
        XCTAssertNil(capture.session)
        XCTAssertTrue(capture.operations.isEmpty)
    }

    func testRejectedAbandonAckPreservesConflictAndSurfacesError() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))
        _ = await engine.discard(session: session())
        let abandon = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .abandon })
        )
        let sendsBefore = handoff.operations.filter {
            $0.operationId == abandon.operationId
        }.count

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: abandon.operationId,
            status: .rejected,
            errorCode: "abandon_rejected",
            errorMessage: "The iPhone refused to discard."
        ))

        XCTAssertEqual(
            stop,
            .conflict(code: "abandon_rejected", message: "The iPhone refused to discard.")
        )
        XCTAssertEqual(engine.lastError, "The iPhone refused to discard. (abandon_rejected)")
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == abandon.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        engine.handoffPendingOperations(force: true)
        XCTAssertEqual(
            handoff.operations.filter { $0.operationId == abandon.operationId }.count,
            sendsBefore
        )
    }

    func testAbandonRetryAckKeepsPendingAndResendsSameIdentity() async throws {
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let engine = makeEngine(handoff: handoff)
        engine.cachedPlan = planCache()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))
        _ = await engine.discard(session: session())
        let abandon = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .abandon })
        )
        let sendsBefore = handoff.operations.filter {
            $0.operationId == abandon.operationId
        }.count

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: abandon.operationId, status: .retry
        ))

        XCTAssertTrue(stop.isRetryable)
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == abandon.operationId })
        )
        XCTAssertEqual(stored.state, .pending)
        engine.handoffPendingOperations()
        let resent = handoff.operations.filter { $0.operationId == abandon.operationId }
        XCTAssertEqual(resent.count, sendsBefore + 1)
        XCTAssertEqual(resent.last?.operation, .abandon)
    }

    func testRelaunchRestoresPendingAbandonWithNoSessionAndHandsItOff() async throws {
        let firstHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let first = makeEngine(handoff: firstHandoff)
        first.cachedPlan = planCache()
        _ = await first.start(issuedPlanID: "plan-1", session: session())
        let start = try XCTUnwrap(firstHandoff.operations.first(where: { $0.operation == .start }))
        _ = first.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId, status: .accepted, held: true
        ))
        _ = await first.discard(session: session())
        XCTAssertEqual(first.phase, .abandoned)
        let storedAfterDiscard = try store.load()
        XCTAssertNil(storedAfterDiscard.session)
        XCTAssertNil(storedAfterDiscard.activeWorkout)
        XCTAssertEqual(storedAfterDiscard.operations.map(\.kind), [.abandon])
        let abandon = try XCTUnwrap(storedAfterDiscard.operations.first)

        let secondHandoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.full)
        let second = makeEngine(handoff: secondHandoff)
        try second.restore()

        XCTAssertEqual(second.phase, .ready)
        XCTAssertNil(second.workout)
        XCTAssertNil(second.sessionRecord)
        XCTAssertEqual(second.pending.map(\.operationId), [abandon.operationId])
        second.handoffPendingOperations(force: true)
        let handed = try XCTUnwrap(secondHandoff.operations.first(where: { $0.operation == .abandon }))
        XCTAssertEqual(handed.operationId, abandon.operationId)

        let stop = second.applyHandoffAck(WatchHandoffAck(
            operationId: abandon.operationId, status: .accepted, held: false
        ))
        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertTrue(try store.load().operations.isEmpty)
    }

    func testRelaunchedPendingAbandonDrainsThroughOldPhoneLiveRelay() async throws {
        _ = try store.record(OfflineOperation(
            operationId: "op-abandon",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: clock,
            deviceId: "watch-1"
        ))
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let relay = CoverageRelay()
        relay.payloads[WatchRelayOperation.abandon.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(workoutFixture(setIds: [], status: "abandoned"))
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()
        XCTAssertEqual(engine.phase, .ready)
        XCTAssertEqual(engine.pending.map(\.operationId), ["op-abandon"])

        let stop = await engine.flush(session: session())

        XCTAssertEqual(relay.requests.map(\.operation), [.abandon])
        XCTAssertEqual(stop, .allSent)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertTrue(try store.load().operations.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testUnreachableOldPhoneKeepsTheAbandonPendingAndRetryable() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let relay = CoverageRelay()
        relay.failures[WatchRelayOperation.abandon.rawValue] = APIError.transport(
            "Open the iPhone app to relay this operation."
        )
        let transport = AsyncStubTransport { _ in
            XCTFail("the watch must not call the server directly")
            throw APIError.transport("no network")
        }
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)
        try engine.restore()

        let stop = await engine.discard(session: session())

        XCTAssertTrue(stop.isRetryable)
        XCTAssertEqual(engine.phase, .abandoned)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertNotNil(engine.nextRetryAt)
        let capture = try store.load()
        XCTAssertEqual(capture.operations.map(\.kind), [.abandon])
        XCTAssertEqual(capture.operations.first?.state, .pending)
        XCTAssertNotNil(capture.operations.first?.attemptedAt)
        XCTAssertNil(engine.lastError, "a transport failure is a pending banner, not a red error")
    }

    func testClearingTheDiscardedViewKeepsThePendingAbandon() async throws {
        try seedConfirmedSet()
        let handoff = CoverageHandoffTransport(operations: WatchHandoffOperationSupport.baseline)
        let engine = makeEngine(handoff: handoff)
        try engine.restore()
        _ = await engine.discard(session: session())
        XCTAssertEqual(engine.pending.map(\.kind), [.abandon])

        engine.clearLocal()

        XCTAssertEqual(engine.phase, .ready)
        XCTAssertNil(engine.workout)
        XCTAssertNil(engine.sessionRecord)
        XCTAssertEqual(engine.pending.map(\.kind), [.abandon])
        let capture = try store.load()
        XCTAssertNil(capture.session)
        XCTAssertNil(capture.activeWorkout)
        XCTAssertEqual(capture.operations.map(\.kind), [.abandon])
    }

    /// A retried finish keeps the idempotency key and body its first attempt used; a new
    /// endedAt under the same key would turn an idempotent replay into a conflict.
    func testRetriedFinishKeepsTheOriginalOperationBody() async throws {
        try seedConfirmedSet()
        let engine = makeEngine()
        try engine.restore()

        let firstStop = await engine.finish(sessionRpe: 8, session: nil)
        XCTAssertEqual(firstStop, .credentialsMissing)
        let firstCapture = try store.load()
        let first = try XCTUnwrap(
            firstCapture.operations.first(where: { $0.kind == .completeWorkout })
        )
        guard case .completeWorkout(let firstBody) = first.body else {
            return XCTFail("expected the queued finish")
        }

        clock = clock.addingTimeInterval(120)
        let secondStop = await engine.finish(sessionRpe: 9, session: nil)
        XCTAssertEqual(secondStop, .credentialsMissing)
        let secondCapture = try store.load()
        let finishes = secondCapture.operations.filter { $0.kind == .completeWorkout }
        XCTAssertEqual(finishes.count, 1)
        XCTAssertEqual(finishes.first?.operationId, first.operationId)
        guard case .completeWorkout(let secondBody) = finishes.first?.body else {
            return XCTFail("expected the queued finish")
        }
        XCTAssertEqual(secondBody.endedAt, firstBody.endedAt)
        XCTAssertEqual(secondBody.sessionRpe, firstBody.sessionRpe)
    }

    // MARK: - Helpers

    private func makeEngine(
        transport: HTTPTransport? = nil,
        handoff: CoverageHandoffTransport? = nil,
        relay: CoverageRelay? = nil,
        requiresPhoneRelay: Bool = true
    ) -> WatchExecutionEngine {
        let network: HTTPTransport = transport ?? AsyncStubTransport { _ in
            throw APIError.transport("offline")
        }
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: network),
            store: store,
            relay: relay,
            requiresPhoneRelay: requiresPhoneRelay,
            now: { [unowned self] in self.clock }
        )
        engine.handoffTransport = handoff
        return engine
    }

    private func session() -> IOSSession {
        IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "token",
            deviceID: "watch-1"
        )
    }

    private func plan() -> PrescriptionPlan {
        PrescriptionPlan(
            forDate: "2026-11-07",
            sessionType: "squat",
            sessionLabel: "Squat",
            items: [
                PrescriptionItem(
                    orderIndex: 0,
                    exerciseId: "competition_squat",
                    sets: 3,
                    repsLow: 5,
                    repsHigh: 5,
                    loadKg: 140,
                    loadBasis: "external",
                    rirTarget: 2,
                    effortModel: "rir",
                    refs: nil,
                    restS: 180,
                    essential: true
                )
            ],
            warnings: nil,
            issues: nil
        )
    }

    private func planCache(
        issuedPlanId: String = "plan-1",
        executionId: String = "workout-1"
    ) -> WatchPlanCache {
        WatchPlanCache(
            issuedPlanId: issuedPlanId,
            executionId: executionId,
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan()
        )
    }

    private func workoutFixture(setIds: [Int], status: String = "in_progress") -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-1",
            prescriptionId: "plan-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            status: status,
            plan: plan(),
            sets: setIds.map { setId in
                WorkoutSet(
                    setId: setId,
                    exerciseId: "competition_squat",
                    setIndex: setId - 41,
                    planItemIndex: 0,
                    loadKg: 140,
                    reps: 3,
                    rir: 2,
                    velocity: 0.62,
                    source: "device",
                    repsDetail: nil,
                    repSummary: nil,
                    originDeviceId: "watch-1"
                )
            },
            forms: [],
            elapsedSeconds: 600,
            sessionRpe: status == "completed" ? 7.0 : nil,
            startedAt: "2026-11-07T16:00:00+00:00",
            ownerDeviceId: "watch-1",
            planRevision: 0
        )
    }

    @discardableResult
    private func seedConfirmedSet(
        sets: [Int] = [42],
        lastConfirmedSetId: Int = 42,
        localKey: String = "local-1"
    ) throws -> WorkoutDetail {
        let workout = workoutFixture(setIds: sets)
        _ = try store.setActiveWorkout(workout)
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0,
            eventSetIDs: [localKey: lastConfirmedSetId],
            lastConfirmedLocalSetID: localKey
        ))
        return workout
    }

    /// Seeds an active session with one pending, unacknowledged add-set, so no set is a
    /// confirmed correction target.
    private func seedPendingSet() throws {
        _ = try store.setActiveWorkout(workoutFixture(setIds: [42]))
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            planRevision: 0,
            clockOffsetSeconds: 0
        ))
        _ = try store.record(OfflineOperation(
            operationId: "op-add-set",
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0,
                performedAt: "2026-11-07T16:05:00.000Z"
            )),
            createdAt: clock,
            localSetId: -1
        ))
    }
}

/// A fake WatchConnectivity transport recording every handoff transfer and advertising the
/// operation set the phone can receive.
@MainActor
private final class CoverageHandoffTransport: WatchHandoffTransport {
    var supportsDurableHandoff: Bool
    var supportedHandoffOperations: Set<WatchRelayOperation>
    private(set) var userInfos: [[String: Any]] = []
    private(set) var files: [(data: Data, metadata: [String: Any])] = []

    init(
        supportsDurableHandoff: Bool = true,
        operations: Set<WatchRelayOperation> = WatchHandoffOperationSupport.baseline
    ) {
        self.supportsDurableHandoff = supportsDurableHandoff
        self.supportedHandoffOperations = operations
    }

    func sendHandoffUserInfo(_ userInfo: [String: Any]) {
        userInfos.append(userInfo)
    }

    func sendHandoffFile(_ data: Data, metadata: [String: Any]) {
        files.append((data: data, metadata: metadata))
    }

    var envelopes: [WatchHandoffEnvelope] {
        var result: [WatchHandoffEnvelope] = []
        for userInfo in userInfos {
            if let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) {
                result.append(envelope)
            }
        }
        for file in files {
            if let envelope = WatchHandoffEnvelope.decodeFile(file.data) {
                result.append(envelope)
            }
        }
        return result
    }

    var operations: [WatchHandoffOperation] {
        envelopes.flatMap(\.operations)
    }
}

/// A stub phone relay returning canned server payloads by operation kind, or a configured failure.
@MainActor
private final class CoverageRelay: WatchRelayTransport {
    var payloads: [String: Data] = [:]
    var failures: [String: APIError] = [:]
    private(set) var requests: [WatchRelayRequest] = []

    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        requests.append(request)
        if let failure = failures[request.operation.rawValue] {
            throw failure
        }
        guard let payload = payloads[request.operation.rawValue] else {
            throw APIError.transport("No stub relay response for \(request.operation.rawValue).")
        }
        return WatchRelayResponse(
            requestId: request.requestId,
            ok: true,
            payload: payload
        )
    }
}
