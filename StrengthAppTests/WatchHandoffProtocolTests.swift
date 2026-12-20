import XCTest
import StrengthCore

/// Pins the shared durable handoff wire contract (OFFLINE-EXECUTION-RELIABILITY §5.2, D-R2/D-R4/D-R6).
final class WatchHandoffProtocolTests: XCTestCase {
    private let clock = ServerClock.parse("2026-11-07T16:00:00+00:00")!

    private func addSetOperation(
        id: String = "op-set-1",
        localSetId: Int? = -1,
        setIndex: Int = 1
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 150,
                reps: 3,
                rir: 1,
                velocityMps: 0.62,
                setIndex: setIndex,
                planItemIndex: 0,
                performedAt: "2026-11-07T16:05:00.000Z"
            )),
            createdAt: clock,
            localSetId: localSetId,
            deviceId: "watch-1",
            deviceSeq: 4,
            createdAtLocal: clock.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
    }

    func testAnOperationEnvelopeRoundTripsThroughUserInfo() throws {
        let operation = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(), fallbackDeviceId: "watch-1"
        ))
        let envelope = WatchHandoffEnvelope(watchDeviceId: "watch-1", operations: [operation])
        let message = try XCTUnwrap(envelope.message,
                                    "envelope should encode into a user info")
        let decoded = try XCTUnwrap(WatchHandoffEnvelope.decodeMessage(message))
        XCTAssertEqual(decoded, envelope)
        XCTAssertNil(WatchHandoffEnvelope.decodeMessage(["kind": "status"]))
    }

    func testAFileBatchRoundTripsThroughEncodedBytes() throws {
        let first = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-set-1"), fallbackDeviceId: "watch-1"
        ))
        let second = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-set-2", setIndex: 2), fallbackDeviceId: "watch-1"
        ))
        let envelope = WatchHandoffEnvelope(
            watchDeviceId: "watch-1", operations: [first, second]
        )
        let data = try XCTUnwrap(WatchHandoffCoding.encodeEnvelope(envelope))
        XCTAssertEqual(WatchHandoffEnvelope.decodeFile(data), envelope)
        XCTAssertEqual(envelope.fileMetadata["kind"] as? String,
                       WatchHandoffProtocol.Kind.file)
    }

    func testAnAckRoundTripsThroughUserInfo() throws {
        let ack = WatchHandoffAck(
            operationId: "op-set-1",
            status: .accepted,
            held: true,
            errorCode: nil,
            errorMessage: nil,
            result: nil,
            acknowledgedAt: ServerClock.encodedISO(clock)
        )
        let message = try XCTUnwrap(ack.message)
        XCTAssertEqual(WatchHandoffAck.decode(message), ack)
        XCTAssertNil(WatchHandoffAck.decode(["kind": "status"]))
    }

    func testARejectionAckCarriesCodeAndMessage() throws {
        let ack = WatchHandoffAck(
            operationId: "op-set-1",
            status: .rejected,
            errorCode: "late_event_rejected",
            errorMessage: "The set was removed."
        )
        let decoded = try XCTUnwrap(WatchHandoffAck.decode(try XCTUnwrap(ack.message)))
        XCTAssertEqual(decoded.status, .rejected)
        XCTAssertEqual(decoded.errorCode, "late_event_rejected")
        XCTAssertEqual(decoded.errorMessage, "The set was removed.")
    }

    func testARejectionAckCarriesStatusFieldsAndDetails() throws {
        let ack = WatchHandoffAck(
            operationId: "op-set-1",
            status: .rejected,
            errorCode: "workout_not_active",
            errorStatus: 409,
            errorFields: ["status": "required"],
            errorDetails: ["status": .string("completed")],
            errorMessage: "The workout already ended."
        )
        let decoded = try XCTUnwrap(WatchHandoffAck.decode(try XCTUnwrap(ack.message)))
        XCTAssertEqual(decoded.errorStatus, 409)
        XCTAssertEqual(decoded.errorFields, ["status": "required"])
        XCTAssertEqual(decoded.errorDetails?["status"], .string("completed"))
        XCTAssertEqual(decoded.errorCode, "workout_not_active")
    }

    func testCapabilityRoundTripsThroughUserInfo() throws {
        let capability = WatchHandoffCapability(
            supported: true,
            deviceId: "phone-1",
            operations: WatchHandoffOperationSupport.names(WatchHandoffOperationSupport.full)
        )
        let decoded = try XCTUnwrap(
            WatchHandoffCapability.decode(try XCTUnwrap(capability.message))
        )
        XCTAssertEqual(decoded, capability)
        XCTAssertEqual(
            WatchHandoffOperationSupport.operations(in: decoded),
            WatchHandoffOperationSupport.full
        )
        XCTAssertNil(WatchHandoffCapability.decode(["kind": "watch_status"]))
    }

    func testACapabilityWithoutAnOperationListMeansTheBaselineSet() {
        let legacy = WatchHandoffCapability(supported: true, deviceId: "phone-1")
        XCTAssertNil(legacy.operations)
        XCTAssertEqual(
            WatchHandoffOperationSupport.operations(in: legacy),
            WatchHandoffOperationSupport.baseline
        )
        XCTAssertFalse(WatchHandoffOperationSupport.baseline.contains(.updateSet))
        XCTAssertFalse(WatchHandoffOperationSupport.baseline.contains(.removeSet))
        XCTAssertFalse(WatchHandoffOperationSupport.baseline.contains(.abandon))
        XCTAssertTrue(
            WatchHandoffOperationSupport.full.isSuperset(
                of: WatchHandoffOperationSupport.baseline
            )
        )
        XCTAssertTrue(WatchHandoffOperationSupport.full.contains(.updateSet))
        XCTAssertTrue(WatchHandoffOperationSupport.full.contains(.removeSet))
        XCTAssertTrue(WatchHandoffOperationSupport.full.contains(.abandon))
    }

    func testSmallOperationsUsePerOperationUserInfoTransfers() throws {
        let first = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-set-1"), fallbackDeviceId: "watch-1"
        ))
        let second = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-set-2", setIndex: 2), fallbackDeviceId: "watch-1"
        ))
        let messages = WatchHandoffChunker.messages(
            for: [first, second], watchDeviceId: "watch-1"
        )
        XCTAssertEqual(messages.count, 2)
        for message in messages {
            guard case .userInfo(let envelope) = message else {
                return XCTFail("a small operation should travel as user info")
            }
            XCTAssertEqual(envelope.operations.count, 1)
        }
    }

    func testAnOversizeOperationSendsTheWholeOrderedBatchAsOneFile() throws {
        let heavyReps = (1...3_000).map {
            RepVelocity(repIndex: $0, velocityMps: 0.5 + Double($0) / 10_000)
        }
        let heavy = OfflineOperation(
            operationId: "op-heavy",
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 150,
                reps: 3,
                rir: 1,
                velocityMps: 0.62,
                setIndex: 1,
                planItemIndex: 0,
                repVelocities: heavyReps,
                performedAt: "2026-11-07T16:05:00.000Z"
            )),
            createdAt: clock,
            localSetId: -1
        )
        let first = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-first"), fallbackDeviceId: "watch-1"
        ))
        let big = try XCTUnwrap(WatchHandoffOperation.make(
            from: heavy, fallbackDeviceId: "watch-1"
        ))
        let last = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(id: "op-last", setIndex: 3), fallbackDeviceId: "watch-1"
        ))
        let messages = WatchHandoffChunker.messages(
            for: [first, big, last], watchDeviceId: "watch-1"
        )
        guard messages.count == 1, case .file(let envelope) = messages[0] else {
            return XCTFail("an oversize batch should travel as one file transfer")
        }
        XCTAssertEqual(envelope.operations.map(\.operationId),
                       ["op-first", "op-heavy", "op-last"])
        let data = try XCTUnwrap(WatchHandoffCoding.encodeEnvelope(envelope))
        let decoded = try XCTUnwrap(WatchHandoffEnvelope.decodeFile(data))
        XCTAssertEqual(decoded.operations.count, 3)
        let decodedHeavy = try XCTUnwrap(
            decoded.operations.first { $0.operationId == "op-heavy" }
        )
        guard let body = decodedHeavy.decodedBody(),
              case .addSet(let request) = body else {
            return XCTFail("the heavy set should decode after a file round trip")
        }
        XCTAssertEqual(request.repVelocities?.count, 3_000,
                       "file fallback must not truncate per-rep velocities")
    }

    func testMakeCarriesIdsTimestampsAndProvenance() throws {
        let operation = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(), fallbackDeviceId: "watch-1"
        ))
        XCTAssertEqual(operation.operationId, "op-set-1")
        XCTAssertEqual(operation.operation, .addSet)
        XCTAssertEqual(operation.deviceId, "watch-1")
        XCTAssertEqual(operation.deviceSeq, 4)
        XCTAssertEqual(operation.clockOffsetSeconds, 30)
        XCTAssertEqual(operation.planWatermark, 2)
        XCTAssertEqual(operation.createdAtLocal, ServerClock.encodedISO(clock.addingTimeInterval(-2)))
        XCTAssertEqual(ServerClock.parse(operation.createdAt), clock)
    }

    func testOutboxOperationPreservesTheWatchKeyAndStampsTheOrigin() throws {
        let wire = try XCTUnwrap(WatchHandoffOperation.make(
            from: addSetOperation(), fallbackDeviceId: "watch-1"
        ))
        let entry = try XCTUnwrap(wire.outboxOperation(
            localSetId: -9, fallbackCreatedAt: clock,
            stampingOriginDeviceId: "watch-1"
        ))
        XCTAssertEqual(entry.operationId, "op-set-1", "the idempotency key must survive")
        XCTAssertEqual(entry.workoutId, "workout-1")
        XCTAssertEqual(entry.deviceId, "watch-1")
        XCTAssertEqual(entry.deviceSeq, 4)
        XCTAssertEqual(entry.createdAt, clock)
        XCTAssertEqual(entry.clockOffsetSeconds, 30)
        XCTAssertEqual(entry.planWatermark, 2)
        XCTAssertEqual(entry.localSetId, -9)
        guard case .addSet(let body) = entry.body else {
            return XCTFail("expected an add-set body")
        }
        XCTAssertEqual(body.originDeviceId, "watch-1")
    }

    func testEventsTravelExactlyAsStored() throws {
        let event = ExecutionEvent(
            eventId: "event-1",
            eventType: .setCompleted,
            occurredAt: "2026-11-07T16:05:05.000Z",
            planItemIndex: 0,
            setId: 42,
            localSetId: "op-set-1"
        )
        let entry = OfflineOperation(
            operationId: "op-events-1",
            workoutId: "workout-1",
            body: .executionEvents([event]),
            createdAt: clock
        )
        let wire = try XCTUnwrap(WatchHandoffOperation.make(
            from: entry,
            fallbackDeviceId: "watch-1"
        ))
        XCTAssertEqual(wire.operation, .executionEvents)
        guard let decoded = wire.decodedBody(),
              case .executionEvents(let events) = decoded else {
            return XCTFail("expected an execution-events body")
        }
        XCTAssertEqual(events.first?.setId, 42)
        XCTAssertEqual(events.first?.localSetId, "op-set-1")
    }

    func testFinishAndStartMapToTheirRelayOperations() throws {
        let start = OfflineOperation(
            operationId: "op-start",
            workoutId: "exec-1",
            body: .start(StartWorkoutRequest(
                issuedPlanId: "plan-1", executionId: "exec-1",
                startedAt: "2026-11-07T16:00:00.000Z"
            )),
            createdAt: clock
        )
        let finish = OfflineOperation(
            operationId: "op-finish",
            workoutId: "exec-1",
            body: .completeWorkout(CompleteWorkoutRequest(
                sessionRpe: 8, notRecorded: false, durationMin: 42, notes: nil,
                endedAt: "2026-11-07T17:00:00.000Z"
            )),
            createdAt: clock
        )
        let wireStart = try XCTUnwrap(WatchHandoffOperation.make(
            from: start, fallbackDeviceId: "watch-1"
        ))
        let wireFinish = try XCTUnwrap(WatchHandoffOperation.make(
            from: finish, fallbackDeviceId: "watch-1"
        ))
        XCTAssertEqual(wireStart.operation, .start)
        XCTAssertEqual(wireStart.issuedPlanId, "plan-1")
        XCTAssertEqual(wireFinish.operation, .finish)
        guard let startBody = wireStart.decodedBody(),
              case .start(let startRequest) = startBody else {
            return XCTFail("expected a start body")
        }
        XCTAssertEqual(startRequest.executionId, "exec-1")
        guard let finishBody = wireFinish.decodedBody(),
              case .completeWorkout(let finishRequest) = finishBody else {
            return XCTFail("expected a finish body")
        }
        XCTAssertEqual(finishRequest.sessionRpe, 8)
        XCTAssertEqual(finishRequest.endedAt, "2026-11-07T17:00:00.000Z")
    }

    func testCorrectionRemovalAndAbandonMapThroughTheHandoff() throws {
        let updateBody = UpdateSetRequest(
            setId: 4, loadKg: 100, reps: 5, rir: 2, velocityMps: 0.5
        )
        let update = OfflineOperation(
            operationId: "op-update",
            workoutId: "workout-1",
            body: .updateSet(updateBody),
            createdAt: clock
        )
        let removal = OfflineOperation(
            operationId: "op-remove",
            workoutId: "workout-1",
            body: .removeSet(RemoveSetRequest(setId: 4)),
            createdAt: clock
        )
        let abandon = OfflineOperation(
            operationId: "op-abandon",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: clock
        )
        let wireUpdate = try XCTUnwrap(WatchHandoffOperation.make(
            from: update, fallbackDeviceId: "watch-1"
        ))
        let wireRemoval = try XCTUnwrap(WatchHandoffOperation.make(
            from: removal, fallbackDeviceId: "watch-1"
        ))
        let wireAbandon = try XCTUnwrap(WatchHandoffOperation.make(
            from: abandon, fallbackDeviceId: "watch-1"
        ))
        XCTAssertEqual(wireUpdate.operation, .updateSet)
        XCTAssertEqual(wireRemoval.operation, .removeSet)
        XCTAssertEqual(wireAbandon.operation, .abandon)
        XCTAssertNil(wireAbandon.payload)
        guard let decodedUpdate = wireUpdate.decodedBody(),
              case .updateSet(let updateRequest) = decodedUpdate else {
            return XCTFail("expected an update-set body")
        }
        XCTAssertEqual(updateRequest, updateBody)
        guard let decodedRemoval = wireRemoval.decodedBody(),
              case .removeSet(let removeRequest) = decodedRemoval else {
            return XCTFail("expected a remove-set body")
        }
        XCTAssertEqual(removeRequest.setId, 4)
        guard let abandonBody = wireAbandon.decodedBody(),
              case .abandon = abandonBody else {
            return XCTFail("expected an abandon body")
        }
        // The original identity and provenance survive the outbox round trip.
        let outbox = try XCTUnwrap(wireUpdate.outboxOperation(localSetId: nil))
        XCTAssertEqual(outbox.operationId, "op-update")
        XCTAssertEqual(outbox.kind, .updateSet)
    }

    func testExecutionChangeHasNoWatchHandoffRepresentation() {
        let change = OfflineOperation(
            operationId: "op-change",
            workoutId: "workout-1",
            body: .executionChange(ExecutionChangeRequest(
                eventId: "change-1",
                change: "addition",
                exerciseId: "bench_press",
                repsLow: 8,
                repsHigh: 12,
                rirTarget: 2
            )),
            createdAt: clock
        )
        XCTAssertNil(WatchHandoffOperation.make(from: change, fallbackDeviceId: "watch-1"))
    }
}
