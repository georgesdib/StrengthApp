import XCTest

@testable import StrengthApp
import StrengthCore

/// WP1: the watch durable handoff sender. Exercises the engine seam, acknowledgement
/// semantics, the file fallback and the mixed-pair rollback with a fake WatchConnectivity
/// transport and a stub relay/direct transport.
@MainActor
final class WatchHandoffSenderTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    // MARK: - Transport and acknowledgement

    func testRecordedSetIsHandedOffWithoutLiveRelayOrServer() async throws {
        var networkRequests = 0
        let transport = AsyncStubTransport { _ in
            networkRequests += 1
            throw APIError.transport("offline")
        }
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(transport: transport, handoff: handoff)

        let started = await startOffline(engine)
        XCTAssertTrue(started)
        XCTAssertEqual(networkRequests, 0)
        try acceptStart(engine, in: handoff)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)

        let result = engine.recordSet(defaultEntry())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertEqual(engine.pendingSetCount, 1)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(networkRequests, 0)

        let addSet = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .addSet }))
        let ledger = try XCTUnwrap(try store.load().operations.first(where: { $0.kind == .addSet }))
        XCTAssertEqual(addSet.operationId, ledger.operationId)
        XCTAssertEqual(addSet.workoutId, "workout-1")
        XCTAssertEqual(addSet.deviceId, "watch-1")
        let payload = try XCTUnwrap(addSet.payload)
        let body = try XCTUnwrap(WatchHandoffCoding.decodeSnakeCase(AddSetRequest.self, from: payload))
        XCTAssertEqual(body.exerciseId, "competition_squat")
        XCTAssertEqual(body.loadKg, 140)
        XCTAssertEqual(body.reps, 3)
        XCTAssertEqual(body.setIndex, 1)
        XCTAssertEqual(body.planItemIndex, 0)

        // A flush reports the work handed off, keeps the ledger intact and does not re-queue.
        let sentBefore = handoff.userInfos.count
        let stop = await engine.flush(session: session())
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(handoff.userInfos.count, sentBefore)
        XCTAssertTrue(try store.replayable().contains { $0.operationId == addSet.operationId })
        XCTAssertEqual(networkRequests, 0)
        XCTAssertEqual(engine.pendingCount, 1)
    }

    func testRelaunchResendsUnacknowledgedOperationsWithTheSameIdentity() async throws {
        let first = FakeHandoffTransport()
        let engine = makeEngine(handoff: first)
        let addSet = try await recordHandedSet(engine, handoff: first)

        // The watch is killed after a send or the acknowledgement is lost: a new engine over
        // the same store restores the ledger and re-sends the same operation id and payload.
        let second = FakeHandoffTransport()
        let relaunched = makeEngine(handoff: second)
        try relaunched.restore()
        let stop = await relaunched.flush(session: session())
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(relaunched.pendingSetCount, 1)

        let resent = try XCTUnwrap(second.operations.first(where: { $0.operation == .addSet }))
        XCTAssertEqual(resent.operationId, addSet.operationId)
        XCTAssertEqual(resent.payload, addSet.payload)
        XCTAssertEqual(resent.createdAt, addSet.createdAt)
        XCTAssertEqual(resent.deviceId, addSet.deviceId)
        XCTAssertEqual(resent.deviceSeq, addSet.deviceSeq)
        // Compare the decoded request bodies as well, so the expectation survives coding changes.
        let resentBody = try XCTUnwrap(WatchHandoffCoding.decodeSnakeCase(
            AddSetRequest.self, from: try XCTUnwrap(resent.payload)
        ))
        let originalBody = try XCTUnwrap(WatchHandoffCoding.decodeSnakeCase(
            AddSetRequest.self, from: try XCTUnwrap(addSet.payload)
        ))
        XCTAssertEqual(resentBody, originalBody)

        let acceptedStop = relaunched.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(acceptedStop, .nothingToSend)
        XCTAssertEqual(relaunched.pendingSetCount, 0)
        XCTAssertFalse(try store.load().operations.contains { $0.operationId == addSet.operationId })

        // A duplicate acknowledgement is idempotent and ignored.
        let duplicate = relaunched.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(duplicate, .nothingToSend)
        XCTAssertEqual(relaunched.pendingSetCount, 0)
    }

    func testEventsAfterASentBatchUseANewOperationID() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        _ = engine.recordSet(defaultEntry())
        let setBatch = try XCTUnwrap(
            handoff.operations.last(where: { $0.operation == .executionEvents })
        )
        // Every handed-off operation is marked attempted, so it can no longer be cancelled or
        // absorb later events under the same idempotency key.
        XCTAssertFalse(engine.canUndoLastSet)
        XCTAssertTrue(try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == setBatch.operationId })
        ).attemptedAt != nil)
        let sendsBefore = handoff.userInfos.count

        // startRest appends rest_started. Because the earlier set-completed batch was attempted,
        // the store mints a fresh batch and a fresh idempotency key; the old body never changes.
        try engine.startRest(seconds: 120, planItemIndex: 0)
        XCTAssertEqual(handoff.userInfos.count, sendsBefore + 1)
        let restEnvelope = try XCTUnwrap(
            WatchHandoffEnvelope.decodeMessage(try XCTUnwrap(handoff.userInfos.last))
        )
        XCTAssertEqual(restEnvelope.operations.count, 1)
        let restBatch = try XCTUnwrap(restEnvelope.operations.first)
        XCTAssertNotEqual(restBatch.operationId, setBatch.operationId)
        XCTAssertEqual(try events(in: restBatch).map { $0.eventType }, [.restStarted])
        let sendsAfterRest = handoff.userInfos.count

        // endRest also gets its own batch; the previously sent batches are not re-sent.
        try engine.endRest()
        XCTAssertEqual(handoff.userInfos.count, sendsAfterRest + 1)
        let endEnvelope = try XCTUnwrap(
            WatchHandoffEnvelope.decodeMessage(try XCTUnwrap(handoff.userInfos.last))
        )
        XCTAssertEqual(endEnvelope.operations.count, 1)
        let endBatch = try XCTUnwrap(endEnvelope.operations.first)
        XCTAssertNotEqual(endBatch.operationId, restBatch.operationId)
        XCTAssertNotEqual(endBatch.operationId, setBatch.operationId)
        XCTAssertEqual(try events(in: endBatch).map { $0.eventType }, [.restCompleted])

        // The earlier operations kept their original bodies and were not sent again.
        XCTAssertEqual(handoff.operations.filter { $0.operation == .addSet }.count, 1)
        let sentEvents = handoff.operations.filter { $0.operation == .executionEvents }
        XCTAssertEqual(sentEvents.filter { $0.operationId == setBatch.operationId }.count, 1)
        XCTAssertEqual(try events(in: setBatch).map { $0.eventType }, [.setCompleted])
        let capture = try store.load()
        let queuedEventIds = capture.operations
            .filter { $0.kind == .executionEvents }
            .map { $0.operationId }
        XCTAssertTrue(queuedEventIds.contains(setBatch.operationId))
        XCTAssertTrue(queuedEventIds.contains(restBatch.operationId))
        XCTAssertTrue(queuedEventIds.contains(endBatch.operationId))
        XCTAssertTrue(capture.operations.allSatisfy { $0.attemptedAt != nil })
    }

    func testStaleReceiptDoesNotDropNewerAcceptedSets() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        try engine.selectItem(0)

        // Set 1 is sent, but its acknowledgement is lost.
        try engine.beginSet(loadKg: 140, reps: 3)
        _ = engine.recordSet(defaultEntry(setIndex: 1))
        acceptEventBatches(engine)
        let setOne = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .addSet }))

        // Set 2 is logged and acknowledged with a snapshot carrying both server rows.
        try engine.beginSet(loadKg: 140, reps: 3)
        let secondSetIndex = engine.nextSetIndex(exerciseId: "competition_squat", rir: 2)
        XCTAssertEqual(secondSetIndex, 2)
        _ = engine.recordSet(defaultEntry(setIndex: secondSetIndex))
        acceptEventBatches(engine)
        let setTwo = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .addSet }))
        let bothResult = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(committedWorkout(setIds: [42, 43]))
        )
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: setTwo.operationId,
            status: .accepted,
            held: false,
            result: bothResult
        ))
        XCTAssertEqual(engine.workout?.sets?.map { $0.setId }, [42, 43])

        // Set 1 is re-sent and the phone answers from the server's stored receipt, which only
        // carries set 1. The watch must not regress to [42].
        let staleResult = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(committedWorkout(setIds: [42]))
        )
        let staleStop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: setOne.operationId,
            status: .accepted,
            held: false,
            result: staleResult
        ))
        XCTAssertEqual(staleStop, .nothingToSend)
        XCTAssertEqual(engine.workout?.sets?.map { $0.setId }, [42, 43])
        XCTAssertEqual(engine.completedSetCount, 2)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?[setOne.operationId], 42)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?[setTwo.operationId], 43)
    }

    func testOversizeVelocityPayloadUsesTheFileFallbackWithoutTruncation() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let repCount = 2_000
        let entry = WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: 1,
            loadKg: 140,
            reps: repCount,
            rir: 2,
            repVelocities: (1...repCount).map { index in
                RepVelocity(repIndex: index, velocityMps: 0.5 + Double(index) * 0.0001)
            }
        )

        let addSet = try await recordHandedSet(engine, handoff: handoff, entry: entry)

        XCTAssertEqual(handoff.files.count, 1)
        let file = try XCTUnwrap(handoff.files.last)
        XCTAssertEqual(file.metadata["kind"] as? String, WatchHandoffProtocol.Kind.file)
        XCTAssertGreaterThan(file.data.count, WatchHandoffProtocol.maximumUserInfoBytes)

        let envelope = try XCTUnwrap(WatchHandoffEnvelope.decodeFile(file.data))
        let handedAddSet = try XCTUnwrap(envelope.operations.first(where: { $0.operation == .addSet }))
        XCTAssertEqual(handedAddSet.operationId, addSet.operationId)
        XCTAssertEqual(try XCTUnwrap(envelope.operations.first).operation, .executionEvents)
        let payload = try XCTUnwrap(handedAddSet.payload)
        let body = try XCTUnwrap(WatchHandoffCoding.decodeSnakeCase(AddSetRequest.self, from: payload))
        XCTAssertEqual(body.repVelocities?.count, repCount)
        XCTAssertEqual(body.repVelocities?.map { $0.repIndex }, Array(1...repCount))
        let lastVelocity = try XCTUnwrap(body.repVelocities?.last?.velocityMps)
        XCTAssertEqual(lastVelocity, 0.5 + Double(repCount) * 0.0001, accuracy: 0.000001)
    }

    func testCommittedAcceptedAddSetAdoptsTheSnapshotAndMapsTheSetID() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let addSet = try await recordHandedSet(engine, handoff: handoff)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)

        let detail = committedWorkout(setId: 42)
        let result = try XCTUnwrap(WatchHandoffCoding.encodeSnakeCase(detail))
        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .accepted,
            held: false,
            result: result
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.sets?.map { $0.setId }, [42])
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)
        XCTAssertEqual(engine.nextSetIndex(exerciseId: "competition_squat", rir: 2), 2)
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertTrue(engine.pending.isEmpty)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?[addSet.operationId], 42)
        XCTAssertEqual(engine.sessionRecord?.lastConfirmedLocalSetID, addSet.operationId)
        XCTAssertFalse(try store.load().operations.contains { $0.operationId == addSet.operationId })

        // An acknowledgement for an operation that is not in the ledger is ignored.
        let unknown = engine.applyHandoffAck(WatchHandoffAck(
            operationId: "not-a-ledger-operation",
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(unknown, .nothingToSend)
    }

    func testHeldAcceptedAddSetKeepsCountsStableAndALaterSnapshotReplacesIt() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let addSet = try await recordHandedSet(engine, handoff: handoff)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)
        XCTAssertEqual(engine.nextSetIndex(exerciseId: "competition_squat", rir: 2), 2)

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .accepted,
            held: true
        ))

        XCTAssertEqual(stop, .nothingToSend)
        let placeholder = try XCTUnwrap(engine.workout?.sets?.first)
        XCTAssertTrue(placeholder.isPendingLocal)
        XCTAssertEqual(placeholder.originDeviceId, "watch-1")
        XCTAssertEqual(placeholder.exerciseId, "competition_squat")
        XCTAssertEqual(placeholder.setIndex, 1)
        XCTAssertEqual(placeholder.planItemIndex, 0)
        XCTAssertEqual(placeholder.loadKg, 140)
        XCTAssertEqual(placeholder.reps, 3)
        XCTAssertEqual(placeholder.rir, 2)
        XCTAssertEqual(placeholder.velocity, 0.62)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)
        XCTAssertEqual(engine.nextSetIndex(exerciseId: "competition_squat", rir: 2), 2)
        XCTAssertEqual(engine.pendingSetCount, 0)
        XCTAssertEqual(engine.pendingLocalSetCount, 1)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertTrue(engine.pending.isEmpty)
        XCTAssertNil(engine.lastConfirmedSetID)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?[addSet.operationId], placeholder.setId)

        // The phone commits later: its server-confirmed snapshot replaces the placeholder
        // one-for-one, learns the server set id and clears the pending count.
        let snapshot = RemoteExecutionPayload(
            workoutId: "workout-1",
            status: "in_progress",
            planRevision: 0,
            ownerDeviceId: "watch-1",
            plan: plan(),
            sets: [committedSet(setId: 42)]
        )
        XCTAssertTrue(engine.applyRemote(snapshot, deviceID: "watch-1"))
        XCTAssertEqual(engine.workout?.sets?.count, 1)
        XCTAssertEqual(engine.workout?.sets?.first?.setId, 42)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)
        XCTAssertEqual(engine.nextSetIndex(exerciseId: "competition_squat", rir: 2), 2)
        XCTAssertEqual(engine.pendingLocalSetCount, 0)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertEqual(engine.lastConfirmedSetID, 42)
        XCTAssertEqual(engine.sessionRecord?.eventSetIDs?[addSet.operationId], 42)
        XCTAssertEqual(engine.sessionRecord?.lastConfirmedLocalSetID, addSet.operationId)
        XCTAssertFalse(engine.applyRemote(snapshot, deviceID: "watch-1"))
    }

    func testAcceptedAddSetWithoutBodyKeepsAnOptimisticRowEvenWhenCommitted() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let addSet = try await recordHandedSet(engine, handoff: handoff)

        // The phone caps acknowledgement bodies: a committed set may arrive without its body,
        // so the watch keeps the optimistic row and learns the server id on the next snapshot.
        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .accepted,
            held: false,
            result: nil
        ))

        XCTAssertEqual(stop, .nothingToSend)
        let row = try XCTUnwrap(engine.workout?.sets?.first)
        XCTAssertTrue(row.isPendingLocal)
        XCTAssertEqual(engine.pendingLocalSetCount, 1)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 1)
        XCTAssertNil(engine.lastConfirmedSetID)
    }

    func testAcceptedHeldFinishMarksTheSessionPhoneHeldNotCommitted() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)

        let stop = await engine.finish(sessionRpe: 8, session: session())
        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.phase, .finishing)
        XCTAssertEqual(engine.pendingCount, 1)
        let finish = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .finish }))
        XCTAssertEqual(finish.operationId, engine.sessionRecord?.sessionUUID)
        let queued = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .completeWorkout })
        )
        XCTAssertEqual(queued.operationId, finish.operationId)

        let ackStop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: finish.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(ackStop, .nothingToSend)
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .phoneHeld)
        XCTAssertEqual(engine.sessionRecord?.finish?.isServerCommitted, false)
        XCTAssertTrue(engine.isFinishAwaitingServerCommit)
        XCTAssertEqual(try store.load().session?.finish?.deliveryState, .phoneHeld)
        XCTAssertFalse(try store.load().operations.contains { $0.kind == .completeWorkout })
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertTrue(engine.pending.isEmpty)
    }

    func testAcceptedCommittedFinishAdoptsTheCompletedSnapshot() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        _ = await engine.finish(sessionRpe: 7, session: session())
        let finish = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .finish }))
        let completed = committedWorkout(setId: 42, status: "completed")
        let result = try XCTUnwrap(WatchHandoffCoding.encodeSnakeCase(completed))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: finish.operationId,
            status: .accepted,
            held: false,
            result: result
        ))

        XCTAssertEqual(stop, .nothingToSend)
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertEqual(engine.workout?.status, "completed")
        XCTAssertEqual(engine.workout?.sets?.map { $0.setId }, [42])
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.sessionRecord?.finish?.isServerCommitted, true)
        XCTAssertFalse(engine.isFinishAwaitingServerCommit)
        XCTAssertEqual(try store.load().session?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.pendingCount, 0)
    }

    func testPhoneHeldFinishRestoresAsFinishedAndReconcilesToServerCommitted() async throws {
        var serverCompleted = false
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                let status = serverCompleted ? "completed" : "in_progress"
                return (200, Data(Self.executionPayload(status: status).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(transport: transport, handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        _ = await engine.finish(sessionRpe: 8, session: session())
        let finish = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .finish }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: finish.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .phoneHeld)

        // Relaunch: a held finish restores as locally finished, never as committed.
        let relaunchedHandoff = FakeHandoffTransport()
        let relaunched = makeEngine(transport: transport, handoff: relaunchedHandoff)
        try relaunched.restore()
        XCTAssertEqual(relaunched.phase, .finished)
        XCTAssertEqual(relaunched.sessionRecord?.finish?.deliveryState, .phoneHeld)
        XCTAssertTrue(relaunched.isFinishAwaitingServerCommit)
        XCTAssertEqual(try store.load().operations.filter { $0.kind == .completeWorkout }.count, 0)

        // While the phone has not committed, the server still says in progress: the finish stays
        // phone-held and is neither resent nor reported as saved.
        let inProgressStop = await relaunched.reconcile(session: session())
        XCTAssertEqual(inProgressStop, .allSent)
        XCTAssertEqual(relaunched.phase, .finished)
        XCTAssertEqual(relaunched.sessionRecord?.finish?.deliveryState, .phoneHeld)
        XCTAssertFalse(relaunched.sessionRecord?.finish?.isServerCommitted ?? true)
        XCTAssertTrue(relaunchedHandoff.userInfos.isEmpty, "the watch never resends a held finish")

        // Once the phone commits, the authoritative completed status transitions the finish.
        serverCompleted = true
        let committedStop = await relaunched.reconcile(session: session())
        XCTAssertEqual(committedStop, .allSent)
        XCTAssertEqual(relaunched.phase, .finished)
        XCTAssertEqual(relaunched.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(try store.load().session?.finish?.deliveryState, .serverCommitted)
        XCTAssertFalse(relaunched.isFinishAwaitingServerCommit)
        XCTAssertEqual(relaunched.pendingCount, 0)
        XCTAssertTrue(relaunchedHandoff.userInfos.isEmpty)
    }

    func testCompletedPushAfterAHeldFinishMarksItServerCommitted() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        _ = await engine.finish(sessionRpe: 8, session: session())
        let finish = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .finish }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: finish.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertTrue(engine.isFinishAwaitingServerCommit)

        let payload = try XCTUnwrap(RemoteExecutionPayload(
            workout: committedWorkout(setId: 42, status: "completed"), revision: 10
        ))
        XCTAssertTrue(engine.applyRemote(payload, deviceID: "watch-1"))

        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertFalse(engine.isFinishAwaitingServerCommit)
        XCTAssertEqual(try store.load().session?.finish?.deliveryState, .serverCommitted)
    }

    func testAuthoritativeCompletionClearsAPendingFinishRowInsteadOfResendingIt() async throws {
        var serverCompleted = false
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/execution") == true {
                let status = serverCompleted ? "completed" : "in_progress"
                return (200, Data(Self.executionPayload(status: status).utf8))
            }
            return (200, Data(Self.watchWorkout.utf8))
        }
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(transport: transport, handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        _ = await engine.finish(sessionRpe: 8, session: session())
        // The phone finished the session before the watch's finish acknowledgement arrived, so
        // the finish row is still queued when the server reports completed.
        let queuedFinish = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .completeWorkout })
        )
        XCTAssertEqual(queuedFinish.state, .pending)
        serverCompleted = true

        let stop = await engine.reconcile(session: session())

        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertFalse(try store.load().operations.contains { $0.kind == .completeWorkout })
        XCTAssertEqual(engine.pendingCount, 0)
        // The old phone ack arriving late cannot regress the committed state.
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: queuedFinish.operationId,
            status: .accepted,
            held: true
        ))
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
    }

    func testRejectedAckPreservesTheOperationAsConflictAndSurfacesCodeAndMessage() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let addSet = try await recordHandedSet(engine, handoff: handoff)
        let sendsBefore = handoff.userInfos.count

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .rejected,
            errorCode: "set_index_conflict",
            errorMessage: "The set index moved."
        ))

        XCTAssertEqual(
            stop,
            .conflict(code: "set_index_conflict", message: "The set index moved.")
        )
        XCTAssertEqual(engine.lastError, "The set index moved. (set_index_conflict)")
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == addSet.operationId })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastError, "The set index moved.")
        XCTAssertFalse(stored.isReplayable)
        XCTAssertTrue(engine.pending.isEmpty)
        XCTAssertEqual(engine.pendingCount, 1, "the preserved conflict still blocks settlement")

        // Rejected work is preserved but never re-sent automatically, even by a forced handoff.
        engine.handoffPendingOperations(force: true)
        XCTAssertEqual(handoff.userInfos.count, sendsBefore)
        XCTAssertTrue(handoff.files.isEmpty)
        XCTAssertEqual(try store.load().operations.filter { $0.state == .conflict }.count, 1)
    }

    func testRetryAckKeepsTheOperationAndAllowsAResend() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let addSet = try await recordHandedSet(engine, handoff: handoff)
        let sendsAfterRecord = handoff.userInfos.count

        // Already handed off in this process: a plain trigger does not queue it again.
        engine.handoffPendingOperations()
        XCTAssertEqual(handoff.userInfos.count, sendsAfterRecord)

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .retry
        ))
        guard case .retry(let date) = stop else {
            return XCTFail("expected a retry stop")
        }
        XCTAssertTrue(stop.isRetryable)
        XCTAssertGreaterThan(date, clock)
        XCTAssertEqual(engine.pendingSetCount, 1)
        XCTAssertEqual(engine.pendingCount, 1)
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.operationId == addSet.operationId })
        )
        XCTAssertEqual(stored.state, .pending)

        // The retry cleared the sent mark, so the next trigger re-sends the same operation.
        engine.handoffPendingOperations()
        XCTAssertEqual(handoff.userInfos.count, sendsAfterRecord + 1)
        let resent = try XCTUnwrap(WatchHandoffEnvelope.decodeMessage(try XCTUnwrap(handoff.userInfos.last)))
        XCTAssertEqual(resent.operations.map { $0.operationId }, [addSet.operationId])
        XCTAssertEqual(try XCTUnwrap(resent.operations.first).operation, .addSet)
    }

    func testRejectedFinishStaysFinishingAndKeepsTheOperation() async throws {
        let handoff = FakeHandoffTransport()
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        _ = await engine.finish(sessionRpe: 8, session: session())
        let finish = try XCTUnwrap(handoff.operations.last(where: { $0.operation == .finish }))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: finish.operationId,
            status: .rejected,
            errorCode: "workout_not_active",
            errorMessage: "The workout already ended."
        ))

        XCTAssertEqual(
            stop,
            .conflict(code: "workout_not_active", message: "The workout already ended.")
        )
        XCTAssertEqual(engine.phase, .finishing)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .pending)
        XCTAssertFalse(engine.isFinishAwaitingServerCommit)
        let stored = try XCTUnwrap(
            try store.load().operations.first(where: { $0.kind == .completeWorkout })
        )
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastError, "The workout already ended.")
    }

    func testUnsupportedHandoffTransportLeavesWorkInTheLedgerWithoutSending() async throws {
        let handoff = FakeHandoffTransport(supportsDurableHandoff: false)
        let engine = makeEngine(handoff: handoff)
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.pendingCount, 1)
        XCTAssertTrue(handoff.userInfos.isEmpty)
        engine.handoffPendingOperations(force: true)
        XCTAssertTrue(handoff.userInfos.isEmpty)
        XCTAssertEqual(try store.replayable().map { $0.kind }, [.start])
    }

    // MARK: - Mixed pair (rollback)

    func testMixedPairWithoutDurableHandoffKeepsTheLiveRelayPath() async throws {
        var directRequests = 0
        let transport = AsyncStubTransport { _ in
            directRequests += 1
            throw APIError.transport("direct path must not be used")
        }
        let relay = HandoffStubRelay()
        relay.payloads[WatchRelayOperation.start.rawValue] = Data(Self.watchWorkout.utf8)
        relay.payloads[WatchRelayOperation.addSet.rawValue] = try XCTUnwrap(
            WatchHandoffCoding.encodeSnakeCase(committedWorkout(setId: 42))
        )
        relay.payloads[WatchRelayOperation.executionEvents.rawValue] = Data(Self.eventsAccepted.utf8)
        let handoff = FakeHandoffTransport(supportsDurableHandoff: false)
        let engine = makeEngine(
            transport: transport,
            handoff: handoff,
            relay: relay
        )

        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let result = await engine.logSet(defaultEntry(), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertTrue(handoff.userInfos.isEmpty)
        XCTAssertTrue(handoff.files.isEmpty)
        XCTAssertEqual(directRequests, 0)
        XCTAssertEqual(
            relay.requests.map { $0.operation },
            [.start, .executionEvents, .addSet, .executionEvents]
        )
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.workout?.sets?.map { $0.setId }, [42])
    }

    func testLiveRelayHeldFinishMarksPhoneHeldAndIsNotResent() async throws {
        var directRequests = 0
        let transport = AsyncStubTransport { _ in
            directRequests += 1
            throw APIError.transport("direct path must not be used")
        }
        let relay = HandoffStubRelay()
        relay.payloads[WatchRelayOperation.start.rawValue] = Data(Self.watchWorkout.utf8)
        relay.payloads[WatchRelayOperation.executionEvents.rawValue] = Data(Self.eventsAccepted.utf8)
        relay.heldOperations = [.finish]
        let handoff = FakeHandoffTransport(supportsDurableHandoff: false)
        let engine = makeEngine(transport: transport, handoff: handoff, relay: relay)

        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        let stop = await engine.finish(sessionRpe: 8, session: session())

        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .phoneHeld)
        XCTAssertFalse(engine.sessionRecord?.finish?.isServerCommitted ?? true)
        XCTAssertTrue(engine.isFinishAwaitingServerCommit)
        XCTAssertEqual(try store.load().session?.finish?.deliveryState, .phoneHeld)
        XCTAssertEqual(engine.pendingCount, 0)
        XCTAssertFalse(try store.load().operations.contains { $0.kind == .completeWorkout })
        XCTAssertTrue(handoff.userInfos.isEmpty, "the durable handoff path is not in use")
        XCTAssertEqual(directRequests, 0, "the watch never writes to the server directly")
        XCTAssertEqual(relay.requests.map(\.operation).filter { $0 == .finish }.count, 1)

        // A manual retry must not resend the finish the phone already owns.
        let flushStop = await engine.flush(session: session())
        XCTAssertEqual(flushStop, .nothingToSend)
        XCTAssertEqual(
            relay.requests.map(\.operation).filter { $0 == .finish }.count, 1,
            "a phone-held finish is not resent or duplicated by the watch"
        )
    }

    // MARK: - Helpers

    private func makeEngine(
        transport: HTTPTransport? = nil,
        handoff: FakeHandoffTransport? = nil,
        relay: (any WatchRelayTransport)? = nil,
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

    private func startOffline(_ engine: WatchExecutionEngine) async -> Bool {
        engine.cachedPlan = planCache()
        return await engine.start(issuedPlanID: "plan-1", session: session())
    }

    private func acceptStart(
        _ engine: WatchExecutionEngine,
        in handoff: FakeHandoffTransport
    ) throws {
        let start = try XCTUnwrap(handoff.operations.first(where: { $0.operation == .start }))
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .accepted,
            held: false
        ))
    }

    private func acceptEventBatches(_ engine: WatchExecutionEngine) {
        guard let capture = try? store.load() else { return }
        for operation in capture.operations where operation.kind == .executionEvents {
            _ = engine.applyHandoffAck(WatchHandoffAck(
                operationId: operation.operationId,
                status: .accepted,
                held: false
            ))
        }
    }

    /// Starts offline, acknowledges the start, logs one set and acknowledges its telemetry, so
    /// only the add-set remains unacknowledged in the ledger.
    private func recordHandedSet(
        _ engine: WatchExecutionEngine,
        handoff: FakeHandoffTransport,
        entry: WatchExecutionEngine.SetEntry? = nil
    ) async throws -> WatchHandoffOperation {
        let started = await startOffline(engine)
        XCTAssertTrue(started)
        try acceptStart(engine, in: handoff)
        try engine.selectItem(0)
        try engine.beginSet(loadKg: 140, reps: 3)
        let result = engine.recordSet(entry ?? defaultEntry())
        XCTAssertTrue(result.persisted)
        acceptEventBatches(engine)
        return try XCTUnwrap(handoff.operations.last(where: { $0.operation == .addSet }))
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

    private func planCache() -> WatchPlanCache {
        WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: plan()
        )
    }

    private func defaultEntry(
        setIndex: Int = 1,
        reps: Int = 3,
        repVelocities: [RepVelocity]? = nil
    ) -> WatchExecutionEngine.SetEntry {
        WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: setIndex,
            loadKg: 140,
            reps: reps,
            rir: 2,
            velocityMps: 0.62,
            repVelocities: repVelocities
        )
    }

    private func events(in operation: WatchHandoffOperation) throws -> [ExecutionEvent] {
        guard operation.operation == .executionEvents, let payload = operation.payload else {
            XCTFail("expected an execution-events handoff operation")
            return []
        }
        let request = try XCTUnwrap(
            WatchHandoffCoding.decodeSnakeCase(ExecutionEventsRequest.self, from: payload)
        )
        return request.events
    }

    private func committedSet(setId: Int, setIndex: Int = 1) -> WorkoutSet {
        WorkoutSet(
            setId: setId,
            exerciseId: "competition_squat",
            setIndex: setIndex,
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
    }

    private func committedWorkout(
        setId: Int,
        status: String = "in_progress"
    ) -> WorkoutDetail {
        committedWorkout(setIds: [setId], status: status)
    }

    private func committedWorkout(
        setIds: [Int],
        status: String = "in_progress"
    ) -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-1",
            prescriptionId: "plan-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            status: status,
            plan: plan(),
            sets: setIds.enumerated().map { offset, setId in
                committedSet(setId: setId, setIndex: offset + 1)
            },
            forms: [],
            elapsedSeconds: 600,
            sessionRpe: status == "completed" ? 7.0 : nil,
            startedAt: "2026-11-07T16:00:00+00:00",
            ownerDeviceId: "watch-1",
            planRevision: 0
        )
    }

    private static let watchWorkout = #"""
    {
      "workout_id": "workout-1",
      "prescription_id": "plan-1",
      "for_date": "2026-11-07",
      "session_type": "squat",
      "status": "in_progress",
      "plan": {
        "for_date": "2026-11-07",
        "session_type": "squat",
        "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
           "reps_low": 5, "reps_high": 5, "load_kg": 140.0, "rir_target": 2}
        ]
      },
      "sets": [],
      "forms": [],
      "elapsed_seconds": 0,
      "owner_device_id": "watch-1",
      "plan_revision": 0,
      "started_at": "2026-11-07T16:00:00+00:00"
    }
    """#

    private static let eventsAccepted = #"""
    {"workout_id":"workout-1","accepted":[],"duplicates":[],
     "received_at":"2026-11-07T16:00:01+00:00"}
    """#

    private static func executionPayload(status: String) -> String {
        let endedJSON = status == "in_progress" ? "null" : "\"2026-11-07T17:00:00+00:00\""
        return """
        {"workout_id":"workout-1","status":"\(status)",
         "started_at":"2026-11-07T16:00:00+00:00","ended_at":\(endedJSON),
         "total_elapsed_s":0,"events":[],"sets":[],"rests":[],"exercises":[],
         "summary":{"active_lifting_s":0,"recorded_recovery_s":0,
           "exercise_transition_s":0,"unclassified_s":0,"total_elapsed_s":0},
         "data_quality":{"event_count":0,"sets_with_duration":0,
           "rests_with_actual":0,"rests_without_prescribed":0,"workout_has_end":false},
         "owner_device_id":"watch-1","plan_revision":0,
         "last_activity_at":"2026-11-07T16:00:00+00:00","stale":false,
         "plan":{"for_date":"2026-11-07","session_type":"squat",
           "items":[{"order_index":0,"exercise_id":"competition_squat","sets":3,
             "reps_low":5,"load_kg":140,"rir_target":2}]}}
        """
    }
}

/// A fake WatchConnectivity transport recording every handoff user-info and file transfer.
@MainActor
private final class FakeHandoffTransport: WatchHandoffTransport {
    var supportsDurableHandoff: Bool
    private(set) var userInfos: [[String: Any]] = []
    private(set) var files: [(data: Data, metadata: [String: Any])] = []

    init(supportsDurableHandoff: Bool = true) {
        self.supportsDurableHandoff = supportsDurableHandoff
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
        envelopes.flatMap { $0.operations }
    }
}

/// A stub phone relay returning canned server payloads by operation kind, for the mixed-pair path.
@MainActor
private final class HandoffStubRelay: WatchRelayTransport {
    var payloads: [String: Data] = [:]
    /// Operations the phone takes durable ownership of instead of committing, as a held reply.
    var heldOperations: Set<WatchRelayOperation> = []
    private(set) var requests: [WatchRelayRequest] = []

    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        requests.append(request)
        if heldOperations.contains(request.operation) {
            return WatchRelayResponse(requestId: request.requestId, ok: true, held: true)
        }
        guard let payload = payloads[request.operation.rawValue] else {
            throw APIError.transport("No stub relay response for this operation.")
        }
        return WatchRelayResponse(
            requestId: request.requestId,
            ok: true,
            payload: payload
        )
    }
}
