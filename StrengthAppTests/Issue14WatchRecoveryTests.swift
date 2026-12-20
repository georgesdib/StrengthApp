import XCTest
@testable import StrengthApp
import StrengthCore

/// Issue 14: faithful relay/handoff errors, live recoveries through the relay path, and the
/// watch conflict lifecycle (counted, persisted, blocking finish/settlement, resolvable).
@MainActor
final class Issue14WatchRecoveryTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue14-watch-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    // MARK: - Relay path recoveries

    func testRelayedSetIndexConflictRenumbersAndResends() async throws {
        let attempts = AttemptCounter()
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return try self.relaySuccess(request, workout: try self.workout())
            case .addSet:
                attempts.value += 1
                if attempts.value == 1 {
                    return WatchRelayResponse(
                        requestId: request.requestId,
                        ok: false,
                        errorMessage: "set_index_conflict: a different set already uses this exercise and index",
                        retryable: false,
                        errorCode: "set_index_conflict",
                        errorStatus: 400
                    )
                }
                return try self.relaySuccess(
                    request,
                    workout: try self.workout(sets: [try self.set(id: 2, index: 2)])
                )
            case .executionEvents:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Self.eventsAccepted.utf8)
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/today" {
                return (200, try self.todayData(workout: try self.workout(sets: [try self.set(id: 1, index: 1)])))
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertEqual(engine.pendingCount, 0, "the renumbered set and its telemetry are acknowledged")
        let addSetRequests = relay.requests.filter { $0.operation == .addSet }
        XCTAssertEqual(addSetRequests.count, 2, "the collision is repaired through the live relay")
        let retried = try JSONDecoder.snakeCase.decode(
            AddSetRequest.self, from: try XCTUnwrap(addSetRequests.last?.payload)
        )
        XCTAssertEqual(retried.setIndex, 2)
    }

    func testLegacyValidationFailedSetIndexConflictAlsoRenumbersAndResends() async throws {
        let attempts = AttemptCounter()
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return try self.relaySuccess(request, workout: try self.workout())
            case .addSet:
                attempts.value += 1
                if attempts.value == 1 {
                    return WatchRelayResponse(
                        requestId: request.requestId,
                        ok: false,
                        errorMessage: "set_index_conflict: a different set already uses this exercise and index",
                        retryable: false,
                        errorCode: "validation_failed",
                        errorStatus: 400
                    )
                }
                return try self.relaySuccess(
                    request,
                    workout: try self.workout(sets: [try self.set(id: 2, index: 2)])
                )
            case .executionEvents:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Self.eventsAccepted.utf8)
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/today" {
                return (
                    200,
                    try self.todayData(
                        workout: try self.workout(sets: [try self.set(id: 1, index: 1)])
                    )
                )
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertEqual(engine.pendingCount, 0)
        let addSetRequests = relay.requests.filter { $0.operation == .addSet }
        XCTAssertEqual(addSetRequests.count, 2, "the legacy shape is still recovered")
        let retried = try JSONDecoder.snakeCase.decode(
            AddSetRequest.self, from: try XCTUnwrap(addSetRequests.last?.payload)
        )
        XCTAssertEqual(retried.setIndex, 2)
    }

    func testRelayedLegacyPlanItemMismatchRewritesOffPlanAndResends() async throws {
        let attempts = AttemptCounter()
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return try self.relaySuccess(request, workout: try self.workout())
            case .addSet:
                attempts.value += 1
                if attempts.value == 1 {
                    return WatchRelayResponse(
                        requestId: request.requestId,
                        ok: false,
                        errorMessage: "the plan item changed",
                        retryable: false,
                        errorCode: "plan_item_mismatch",
                        errorStatus: 409
                    )
                }
                return try self.relaySuccess(
                    request,
                    workout: try self.workout(sets: [try self.set(id: 2, index: 2)])
                )
            case .executionEvents:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Self.eventsAccepted.utf8)
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertEqual(engine.sessionRecord?.offPlanNoted, true)
        XCTAssertEqual(engine.pendingCount, 0)
        let addSetRequests = relay.requests.filter { $0.operation == .addSet }
        XCTAssertEqual(addSetRequests.count, 2, "the legacy fallback retries once")
        let retried = try JSONDecoder.snakeCase.decode(
            AddSetRequest.self, from: try XCTUnwrap(addSetRequests.last?.payload)
        )
        XCTAssertNil(retried.planItemIndex, "the retried set is off-plan")
        XCTAssertEqual(retried.exerciseId, "competition_squat")
    }

    func testRelayedConsumedStartKeepsTheSessionAndDrainsSets() async throws {
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: false,
                    errorMessage: "issued plan has already been used",
                    retryable: false,
                    errorCode: "plan_consumed",
                    errorStatus: 410,
                    errorDetails: [
                        "workout_id": .string("workout-1"),
                        "status": .string("completed")
                    ]
                )
            case .addSet:
                return try self.relaySuccess(
                    request,
                    workout: try self.workout(sets: [try self.set(id: 2, index: 2)])
                )
            case .executionEvents:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: true,
                    payload: Data(Self.eventsAccepted.utf8)
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        XCTAssertEqual(result.stop, .allSent)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertEqual(engine.workout?.sets?.count, 1)
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertEqual(relay.requests.filter { $0.operation == .start }.count, 1)
        XCTAssertEqual(relay.requests.filter { $0.operation == .addSet }.count, 1)
    }

    func testRelayedFinishConflictForACompletedWorkoutSettlesAsCommitted() async throws {
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return try self.relaySuccess(request, workout: try self.workout())
            case .finish:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: false,
                    errorMessage: "workout is not in progress",
                    retryable: false,
                    errorCode: "workout_not_active",
                    errorStatus: 409,
                    errorDetails: ["status": .string("completed")]
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)

        let stop = await engine.finish(sessionRpe: 7, session: session())

        XCTAssertTrue(stop == .allSent || stop == .nothingToSend, "stop=\(stop)")
        XCTAssertEqual(engine.phase, .finished)
        XCTAssertEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testRelayedFinishConflictForAnAbandonedWorkoutStaysUncommitted() async throws {
        let relay = RecordingRelay()
        relay.handler = { request in
            switch request.operation {
            case .start:
                return try self.relaySuccess(request, workout: try self.workout())
            case .finish:
                return WatchRelayResponse(
                    requestId: request.requestId,
                    ok: false,
                    errorMessage: "workout is not in progress",
                    retryable: false,
                    errorCode: "workout_not_active",
                    errorStatus: 409,
                    errorDetails: ["status": .string("abandoned")]
                )
            default:
                throw APIError.transport("unexpected relay operation \(request.operation)")
            }
        }
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, relay: relay)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)

        let stop = await engine.finish(sessionRpe: 7, session: session())

        guard case .conflict(let code, _) = stop, code == "workout_not_active" else {
            return XCTFail("expected a terminal finish conflict, got \(stop)")
        }
        XCTAssertNotEqual(engine.sessionRecord?.finish?.deliveryState, .serverCommitted)
        XCTAssertEqual(engine.conflictCount, 1)
        XCTAssertGreaterThan(engine.pendingCount, 0)
    }

    // MARK: - Relay errors and the watch's own credential

    func testARelayed401ForAPhoneCommittedWriteStaysRetryable() async throws {
        let relay = RecordingRelay()
        relay.handler = { request in
            WatchRelayResponse(
                requestId: request.requestId,
                ok: false,
                errorMessage: "The Home Server rejected this iPhone's credential.",
                retryable: false,
                errorStatus: 401
            )
        }
        let client = IOSAPIClient(transport: StubTransport { _ in (200, Data()) })
        client.relay = relay
        client.requiresPhoneRelay = true
        do {
            _ = try await client.addSetHeld(
                workoutId: "workout-1",
                body: AddSetRequest(
                    exerciseId: "competition_squat",
                    loadKg: 140,
                    reps: 3,
                    rir: 2,
                    velocityMps: nil,
                    setIndex: 1,
                    planItemIndex: 0
                ),
                session: session(),
                idempotencyKey: "set-1"
            )
            XCTFail("expected the relayed 401 to throw")
        } catch let error as APIError {
            guard case .transport = error else {
                return XCTFail("a phone credential failure must stay retryable, got \(error)")
            }
        }
    }

    // MARK: - Conflict lifecycle

    func testConflictSurvivesRelaunchIsCountedAndCanBeRetriedOrDiscarded() async throws {
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/workouts":
                return (200, try Self.encoder.encode(try self.workout()))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (
                    409,
                    Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8)
                )
            case "/api/ios/v1/workouts/workout-1/execution-events":
                return (200, Data(Self.eventsAccepted.utf8))
            default:
                return (404, Data())
            }
        }
        let engine = makeEngine(transport: transport)
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)

        let result = await engine.logSet(entry(setIndex: 1), session: session())

        XCTAssertTrue(result.persisted)
        guard case .conflict(let code, _) = result.stop, code == "late_event_rejected" else {
            let paths = transport.requests.map { request in
                "\(request.httpMethod ?? "?") \(request.url?.path ?? "?")"
            }
            let operations = (try? store.load().operations.map { operation in
                "\(operation.kind.rawValue):\(operation.state.rawValue)"
            }) ?? []
            return XCTFail(
                "expected a terminal set conflict, got \(result.stop); requests=\(paths); operations=\(operations)"
            )
        }
        XCTAssertEqual(engine.conflictCount, 1)
        XCTAssertEqual(engine.blockingConflictCount, 1)
        XCTAssertEqual(engine.pendingCount, 1)
        let conflict = try XCTUnwrap(engine.conflicts.first)
        XCTAssertEqual(conflict.lastErrorStatus, 409)
        XCTAssertEqual(conflict.lastErrorCode, "late_event_rejected")

        let finishStop = await engine.finish(sessionRpe: 7, session: session())
        XCTAssertEqual(
            finishStop,
            .conflict(
                code: "unresolved_conflicts",
                message: "Resolve the unsaved items before finishing."
            )
        )
        XCTAssertFalse(try store.load().operations.contains { $0.kind == .completeWorkout })

        let relaunched = makeEngine(transport: transport)
        try relaunched.restore()
        XCTAssertEqual(relaunched.conflictCount, 1)
        XCTAssertEqual(relaunched.blockingConflictCount, 1)
        XCTAssertEqual(relaunched.pendingCount, 1)
        XCTAssertTrue(relaunched.lastError?.contains("late_event_rejected") == true)

        XCTAssertTrue(relaunched.retryConflict(conflict.operationId))
        XCTAssertTrue(relaunched.conflicts.isEmpty)
        XCTAssertTrue(relaunched.pending.contains { $0.operationId == conflict.operationId })
        _ = await relaunched.flush(session: session())
        XCTAssertEqual(relaunched.conflictCount, 1)

        XCTAssertTrue(relaunched.discardConflict(conflict.operationId))
        XCTAssertTrue(relaunched.conflicts.isEmpty)
        XCTAssertEqual(relaunched.pendingCount, 0)
        XCTAssertTrue(try store.load().operations.isEmpty, "the set and its queued telemetry are gone")
    }

    // MARK: - Durable handoff

    func testHandoffSetIndexRejectionIsRenumberedAndResent() async throws {
        let handoff = RecordingHandoffTransport()
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/today" {
                return (200, try self.todayData(workout: try self.workout(sets: [try self.set(id: 1, index: 1)])))
            }
            return (404, Data())
        }
        let engine = makeEngine(transport: transport, handoff: handoff)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        let addSet = try XCTUnwrap(try store.load().operations.first { $0.kind == .addSet })

        let stop = await engine.applyHandoffAck(
            WatchHandoffAck(
                operationId: addSet.operationId,
                status: .rejected,
                errorCode: "set_index_conflict",
                errorStatus: 400,
                errorMessage: "That set index is already taken."
            ),
            session: session()
        )

        guard case .retry = stop else {
            return XCTFail("expected the collision to be repaired, got \(stop)")
        }
        let after = try store.load()
        let renumbered = try XCTUnwrap(after.operations.first { $0.kind == .addSet })
        guard case .addSet(let body) = renumbered.body else {
            return XCTFail("expected the rewritten operation to remain an add-set")
        }
        XCTAssertEqual(body.setIndex, 2)
        XCTAssertNotEqual(renumbered.operationId, addSet.operationId)
        XCTAssertEqual(renumbered.state, .pending)
        XCTAssertTrue(engine.conflicts.isEmpty)
        XCTAssertTrue(after.operations.filter { $0.state == .conflict }.isEmpty)
    }

    func testHandoffPermissionRejectionKeepsTheOperationPending() async throws {
        let handoff = RecordingHandoffTransport()
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, handoff: handoff)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        let addSet = try XCTUnwrap(try store.load().operations.first { $0.kind == .addSet })

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: addSet.operationId,
            status: .rejected,
            errorCode: "watch_read_only",
            errorStatus: 403,
            errorMessage: "This watch is read-only."
        ))

        guard case .permission(let code, _) = stop, code == "watch_read_only" else {
            return XCTFail("a permission refusal must not become a conflict, got \(stop)")
        }
        let stored = try XCTUnwrap(
            try store.load().operations.first { $0.operationId == addSet.operationId }
        )
        XCTAssertEqual(stored.state, .pending)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testHandoffConsumedStartRejectionKeepsTheSession() async throws {
        let handoff = RecordingHandoffTransport()
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, handoff: handoff)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        let start = try XCTUnwrap(try store.load().operations.first { $0.kind == .start })

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .rejected,
            errorCode: "plan_consumed",
            errorStatus: 410,
            errorDetails: [
                "workout_id": .string("workout-1"),
                "status": .string("completed")
            ],
            errorMessage: "issued plan has already been used"
        ))

        XCTAssertEqual(stop, .allSent)
        XCTAssertTrue(try store.load().operations.filter { $0.kind == .start }.isEmpty)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertNotNil(engine.workout)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testHandoffLegacyPlanItemMismatchRewritesOffPlan() async throws {
        let handoff = RecordingHandoffTransport()
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, handoff: handoff)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        let start = try XCTUnwrap(try store.load().operations.first { $0.kind == .start })
        _ = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .accepted,
            held: false
        ))
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        let addSet = try XCTUnwrap(try store.load().operations.first { $0.kind == .addSet })

        let stop = await engine.applyHandoffAck(
            WatchHandoffAck(
                operationId: addSet.operationId,
                status: .rejected,
                errorCode: "plan_item_mismatch",
                errorStatus: 409,
                errorMessage: "the plan item changed"
            ),
            session: session()
        )

        guard case .retry = stop else {
            return XCTFail("expected the off-plan rewrite to be scheduled, got \(stop)")
        }
        let after = try store.load()
        let rewritten = try XCTUnwrap(after.operations.first { $0.kind == .addSet })
        guard case .addSet(let body) = rewritten.body else {
            return XCTFail("expected the rewritten operation to remain an add-set")
        }
        XCTAssertNil(body.planItemIndex)
        XCTAssertNotEqual(rewritten.operationId, addSet.operationId)
        XCTAssertEqual(rewritten.state, .pending)
        XCTAssertEqual(engine.sessionRecord?.offPlanNoted, true)
        XCTAssertTrue(engine.conflicts.isEmpty)
    }

    func testHandoffHeldStartRetryRecreatesTheSessionWithQueuedSets() async throws {
        let handoff = RecordingHandoffTransport()
        let engine = makeEngine(transport: StubTransport { _ in (404, Data()) }, handoff: handoff)
        engine.cachedPlan = try planCache()
        let started = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(started)
        try engine.selectItem(0)
        _ = await engine.logSet(entry(setIndex: 1), session: session())
        let start = try XCTUnwrap(try store.load().operations.first { $0.kind == .start })
        let rejected = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .rejected,
            errorCode: "plan_expired",
            errorStatus: 410,
            errorMessage: "issued plan expired"
        ))
        guard case .conflict(let code, _) = rejected, code == "plan_expired" else {
            return XCTFail("expected the refused start to be a conflict, got \(rejected)")
        }
        XCTAssertNil(engine.sessionRecord)
        XCTAssertNil(engine.workout)
        XCTAssertTrue(engine.retryConflict(start.operationId))

        let stop = engine.applyHandoffAck(WatchHandoffAck(
            operationId: start.operationId,
            status: .accepted,
            held: true
        ))

        XCTAssertEqual(stop, .allSent)
        XCTAssertEqual(engine.phase, .active)
        XCTAssertNotNil(engine.sessionRecord)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertEqual(engine.workout?.sets?.count, 1, "the queued add-set is visible")
        let after = try store.load()
        XCTAssertTrue(after.operations.filter { $0.kind == .start }.isEmpty)
        XCTAssertEqual(after.operations.filter { $0.kind == .addSet }.count, 1)
    }

    // MARK: - Helpers

    private func makeEngine(
        transport: HTTPTransport,
        relay: RecordingRelay? = nil,
        handoff: RecordingHandoffTransport? = nil
    ) -> WatchExecutionEngine {
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            relay: relay,
            requiresPhoneRelay: relay != nil,
            now: { [unowned self] in self.clock }
        )
        engine.handoffTransport = handoff
        return engine
    }

    private func relaySuccess(
        _ request: WatchRelayRequest,
        workout: WorkoutDetail
    ) throws -> WatchRelayResponse {
        WatchRelayResponse(
            requestId: request.requestId,
            ok: true,
            payload: try Self.encoder.encode(workout),
            held: false
        )
    }

    private func todayData(workout: WorkoutDetail) throws -> Data {
        let encoded = try Self.encoder.encode(workout)
        let object = try JSONSerialization.jsonObject(with: encoded)
        return try JSONSerialization.data(withJSONObject: [
            "date": "2026-11-07",
            "active_workout": object,
        ])
    }

    private func session() -> IOSSession {
        IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "token",
            deviceID: "watch-1"
        )
    }

    private func planCache() throws -> WatchPlanCache {
        WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            expiresAt: "2026-11-07T17:00:00Z",
            plan: try plan()
        )
    }

    private func plan() throws -> PrescriptionPlan {
        let planJSON = #"""
        {
          "for_date": "2026-11-07",
          "session_type": "squat",
          "items": [
            {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
             "reps_low": 5, "reps_high": 5, "load_kg": 140.0, "load_basis": "external",
             "rir_target": 2, "effort_model": "rir", "rest_s": 120, "essential": true}
          ]
        }
        """#
        return try JSONDecoder.snakeCase.decode(
            PrescriptionPlan.self, from: Data(planJSON.utf8)
        )
    }

    private func workout(
        sets: [WorkoutSet] = [],
        status: String = "in_progress"
    ) throws -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-1",
            prescriptionId: "plan-1",
            forDate: "2026-11-07",
            sessionType: "squat",
            status: status,
            plan: try plan(),
            sets: sets,
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-07T16:00:00+00:00",
            ownerDeviceId: "watch-1",
            planRevision: 0
        )
    }

    private func set(id: Int, index: Int) throws -> WorkoutSet {
        WorkoutSet(
            setId: id,
            exerciseId: "competition_squat",
            setIndex: index,
            planItemIndex: 0,
            loadKg: 140,
            reps: 5,
            rir: 2,
            velocity: nil,
            source: "manual",
            repsDetail: nil,
            repSummary: nil
        )
    }

    private func entry(setIndex: Int) -> WatchExecutionEngine.SetEntry {
        WatchExecutionEngine.SetEntry(
            exerciseId: "competition_squat",
            planItemIndex: 0,
            setIndex: setIndex,
            loadKg: 140,
            reps: 3,
            rir: 2
        )
    }

    private static let eventsAccepted = #"""
    {"workout_id":"workout-1","accepted":[],"duplicates":[],"received_at":"2026-11-07T16:05:00+00:00"}
    """#

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

private extension JSONDecoder {
    static var snakeCase: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

private final class AttemptCounter {
    var value = 0
}

@MainActor
private final class RecordingRelay: WatchRelayTransport {
    var handler: (WatchRelayRequest) async throws -> WatchRelayResponse = { _ in
        throw APIError.transport("no relay handler")
    }
    private(set) var requests: [WatchRelayRequest] = []

    func send(_ request: WatchRelayRequest) async throws -> WatchRelayResponse {
        requests.append(request)
        return try await handler(request)
    }
}

private final class RecordingHandoffTransport: WatchHandoffTransport {
    var supportsDurableHandoff = true
    var supportedHandoffOperations: Set<WatchRelayOperation> = WatchHandoffOperationSupport.full
    private(set) var operations: [WatchHandoffOperation] = []

    func sendHandoffUserInfo(_ userInfo: [String: Any]) {
        if let envelope = WatchHandoffEnvelope.decodeMessage(userInfo) {
            operations.append(contentsOf: envelope.operations)
        }
    }

    func sendHandoffFile(_ data: Data, metadata: [String: Any]) {
        if let envelope = WatchHandoffEnvelope.decodeFile(data) {
            operations.append(contentsOf: envelope.operations)
        }
    }
}
