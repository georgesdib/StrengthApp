import XCTest

@testable import StrengthApp
import StrengthCore

/// Regression coverage for issue #16: the drain merge window, body immutability, correction
/// identity, target resolution and conflict state.
@MainActor
final class OfflineIssue16Tests: XCTestCase {
    func testEventsMergedMidPassAreSentNotDeleted() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        server.offline = true
        _ = await phone.model.refresh()

        let add = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        let added = await phone.model.addSet(add, idempotencyKey: "mid-pass-add")
        XCTAssertTrue(added)
        let first = ExecutionEvent(
            eventId: "event-mid-1",
            eventType: .setCompleted,
            occurredAt: "2026-11-07T16:00:05.000Z",
            planItemIndex: 0,
            localSetId: "local-mid"
        )
        XCTAssertTrue(phone.model.recordExecutionEvent(first))
        await phone.model.syncOfflineCapture()
        XCTAssertEqual(phone.model.pendingOfflineOperations.map(\.kind), [.addSet, .executionEvents])

        server.offline = false
        server.gateKey = "mid-pass-add"
        let syncTask = Task { await phone.model.syncOfflineCapture() }
        try await AsyncDeadline.run(seconds: 4) {
            await server.gateArrived.wait()
        }
        XCTAssertTrue(server.gatedRequestArrived, "the add-set is in flight")

        let second = ExecutionEvent(
            eventId: "event-mid-2",
            eventType: .setCompleted,
            occurredAt: "2026-11-07T16:00:06.000Z",
            planItemIndex: 0,
            localSetId: "local-mid-two"
        )
        XCTAssertTrue(phone.model.recordExecutionEvent(second))
        let pendingBatch = try XCTUnwrap(
            phone.model.pendingOfflineOperations.first { $0.kind == .executionEvents }
        )
        guard case .executionEvents(let pendingEvents) = pendingBatch.body else {
            return XCTFail("expected the telemetry batch")
        }
        XCTAssertEqual(
            pendingEvents.map(\.eventId), ["event-mid-1", "event-mid-2"],
            "the mid-pass event merged into the batch in the snapshot"
        )

        await server.gateRelease.openGate()
        await syncTask.value

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var delivered = Set<String>()
        for request in server.requests where request.url?.path.hasSuffix("/execution-events") == true {
            guard let body = request.httpBody,
                  let requestBody = try? decoder.decode(ExecutionEventsRequest.self, from: body) else {
                continue
            }
            delivered.formUnion(requestBody.events.map(\.eventId))
        }
        XCTAssertTrue(delivered.contains("event-mid-1"))
        XCTAssertTrue(delivered.contains("event-mid-2"), "the mid-pass event must be sent, not deleted")
        XCTAssertTrue(phone.model.pendingOfflineOperations.isEmpty)
    }

    func testClaimIncludesMergedEventsAndLaterEventsBecomeANewOperation() throws {
        let clock = TestClock(FaultTestData.clock)
        let harness = try CaptureStoreHarness(clock: clock)
        defer { harness.cleanUp() }
        let first = ExecutionEvent(eventId: "e-1", eventType: .setCompleted)
        let second = ExecutionEvent(eventId: "e-2", eventType: .setCompleted)
        let third = ExecutionEvent(eventId: "e-3", eventType: .setCompleted)
        _ = try harness.store.recordMutation(OfflineMutation(
            operationId: nil,
            workoutId: "workout-1",
            body: .executionEvents([first])
        ))
        let batchId = try XCTUnwrap(try harness.store.load().operations.first?.operationId)
        _ = try harness.store.recordMutation(OfflineMutation(
            operationId: nil,
            workoutId: "workout-1",
            body: .executionEvents([second])
        ))
        XCTAssertEqual(try harness.store.load().operations.count, 1)

        let claimed = try harness.store.claimForSend(batchId)
        guard case .executionEvents(let sent) = claimed.operation.body else {
            return XCTFail("expected an execution-events claim")
        }
        XCTAssertEqual(sent.map(\.eventId), ["e-1", "e-2"])
        XCTAssertNotNil(claimed.operation.attemptedAt)

        _ = try harness.store.recordMutation(OfflineMutation(
            operationId: nil,
            workoutId: "workout-1",
            body: .executionEvents([third])
        ))
        let operations = try harness.store.load().operations
        XCTAssertEqual(operations.count, 2)
        XCTAssertEqual(operations[0].operationId, batchId)
        guard case .executionEvents(let frozen) = operations[0].body else {
            return XCTFail("the claimed body must stay frozen")
        }
        XCTAssertEqual(frozen.map(\.eventId), ["e-1", "e-2"])
        guard case .executionEvents(let later) = operations[1].body else {
            return XCTFail("expected a new telemetry batch")
        }
        XCTAssertEqual(later.map(\.eventId), ["e-3"])
        XCTAssertNil(operations[1].attemptedAt)
    }

    func testAttemptedBodyCannotBeRewritten() throws {
        let clock = TestClock(FaultTestData.clock)
        let harness = try CaptureStoreHarness(clock: clock)
        defer { harness.cleanUp() }
        let workout = try Self.decodeWorkout(Fixtures.workoutInProgress)
        _ = try harness.store.setActiveWorkout(workout)
        let original = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        _ = try harness.store.record(OfflineOperation(
            operationId: "op-attempted",
            workoutId: "workout-1",
            body: .addSet(original),
            createdAt: clock.now,
            localSetId: -1
        ))
        _ = try harness.store.markAttempted("op-attempted")
        let before = try XCTUnwrap(try harness.store.load().operations.first).body

        XCTAssertThrowsError(
            try harness.store.replaceAddSetIndex(operationId: "op-attempted", setIndex: 4)
        )
        XCTAssertThrowsError(try harness.store.recordMutation(OfflineMutation(
            operationId: "op-attempted",
            workoutId: "workout-1",
            body: .updateSet(UpdateSetRequest(
                setId: -1, loadKg: 150, reps: 2, rir: 1, velocityMps: nil
            )),
            deviceId: "device-1"
        )))
        XCTAssertThrowsError(try harness.store.perform { capture in
            capture.operations[0].body = .addSet(original.withSetIndex(5))
        })
        XCTAssertEqual(try XCTUnwrap(try harness.store.load().operations.first).body, before)
    }

    func testSameKeyDifferentBodyConflictIsPreserved() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        let workout = try Self.decodeWorkout(Fixtures.workoutInProgress)
        _ = try phone.capture.store.setActiveWorkout(workout)

        let committed = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0,
            originDeviceId: "device-1"
        )
        var request = URLRequest(
            url: URL(string: server.baseURL + "/api/ios/v1/workouts/workout-1/sets")!
        )
        request.httpMethod = "POST"
        request.setValue("same-key", forHTTPHeaderField: "Idempotency-Key")
        request.setValue("Bearer token-abc", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        request.httpBody = try encoder.encode(committed)
        let (_, committedResponse) = try await server.data(for: request)
        XCTAssertEqual(committedResponse.statusCode, 200)

        let changed = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 142,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0,
            originDeviceId: "device-1"
        )
        _ = try phone.capture.store.record(OfflineOperation(
            operationId: "same-key",
            workoutId: "workout-1",
            body: .addSet(changed),
            createdAt: clock.now,
            localSetId: -1,
            attemptedAt: clock.now
        ))

        await phone.launch()
        let preserved = try XCTUnwrap(phone.model.pendingOfflineOperations.first)
        XCTAssertEqual(preserved.state, .conflict)
        XCTAssertTrue(preserved.lastError?.contains("Idempotency-Key") == true)
        XCTAssertEqual(server.committedKeys, ["same-key"])
        XCTAssertTrue(phone.model.isOffline)
    }

    func testConflictSurvivesANoOpSyncPass() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 409,
            body: Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8)
        )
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
            idempotencyKey: "conflict-keep"
        )
        XCTAssertTrue(saved)
        await phone.model.syncOfflineCapture()
        let conflict = try XCTUnwrap(phone.model.pendingOfflineOperations.first)
        XCTAssertEqual(conflict.state, .conflict)
        let summary = try XCTUnwrap(phone.model.offlineSyncError)
        XCTAssertTrue(phone.model.isOffline)

        server.forcedPostResponse = nil
        await phone.model.syncOfflineCapture()
        XCTAssertEqual(phone.model.pendingOfflineOperations.first?.state, .conflict)
        XCTAssertTrue(phone.model.isOffline, "a pass that skips the conflict stays offline")
        XCTAssertEqual(phone.model.offlineSyncError, summary, "the refusal summary survives")

        _ = await phone.model.refresh()
        XCTAssertTrue(phone.model.isOffline, "a successful read does not hide refused work")
    }

    func testPhoneEditsWithFreshKeysApplyAThenBThenA() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutWithSet, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        let edits: [(String, Double)] = [("key-a", 145), ("key-b", 150), ("key-a-again", 145)]
        for (key, load) in edits {
            let saved = await phone.model.updateSet(
                workoutId: "workout-1",
                body: UpdateSetRequest(setId: 1, loadKg: load, reps: 3, rir: 2, velocityMps: nil),
                idempotencyKey: key
            )
            XCTAssertTrue(saved)
            await phone.model.syncOfflineCapture()
        }
        let keys = server.requests
            .filter { $0.url?.path.hasSuffix("/update-set") == true }
            .compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(keys, ["key-a", "key-b", "key-a-again"])
        XCTAssertEqual(Set(keys).count, 3, "the final A is a new operation, not A's receipt")
        XCTAssertEqual(server.activeWorkout?.sets?.first?.loadKg, 145)
    }

    func testAcknowledgedLocalSetRecordsItsServerIdentity() async throws {
        let clock = TestClock(FaultTestData.clock)
        let server = FaultServerTransport(
            activeWorkoutJSON: Fixtures.workoutInProgress, now: clock.provider
        )
        let phone = try FaultPhoneEnvironment(server: server, clock: clock)
        defer { phone.cleanUp() }
        await phone.launch()
        let added = await phone.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "map-add"
        )
        XCTAssertTrue(added)
        let localSetId = try XCTUnwrap(phone.model.activeWorkout?.sets?.last?.setId)
        XCTAssertLessThan(localSetId, 0)
        await phone.model.syncOfflineCapture()
        let serverSetId = try XCTUnwrap(server.activeWorkout?.sets?.last?.setId)
        XCTAssertEqual(
            phone.model.serverSetId(forLocalSetId: localSetId, deviceId: nil),
            serverSetId
        )
        XCTAssertEqual(
            try phone.capture.store.load().localSetMappings?[String(localSetId)],
            serverSetId,
            "the explicit target mapping survives in the capture"
        )
    }

    func testTargetResolverDoesNotGuessBetweenIdenticalSets() throws {
        let base = try Self.decodeWorkout(Fixtures.workoutInProgress)
        func set(_ id: Int, index: Int) -> WorkoutSet {
            WorkoutSet(
                setId: id,
                exerciseId: "competition_squat",
                setIndex: index,
                planItemIndex: 0,
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocity: 0.62,
                source: "manual",
                repsDetail: nil,
                repSummary: nil,
                originDeviceId: "watch-1"
            )
        }
        let workout = base.replacing(sets: [set(10, index: 1), set(11, index: 2)])
        let request = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62,
            setIndex: 2,
            planItemIndex: 0
        )
        XCTAssertEqual(
            AddSetTargetResolver.serverSetID(
                for: request,
                originDeviceId: "watch-1",
                in: workout,
                knownServerSetIDs: []
            ),
            11,
            "the sent index selects the intended set"
        )
        let noIndex = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: 0.62,
            setIndex: nil,
            planItemIndex: 0
        )
        XCTAssertNil(
            AddSetTargetResolver.serverSetID(
                for: noIndex,
                originDeviceId: "watch-1",
                in: workout,
                knownServerSetIDs: []
            ),
            "two equally valid targets must not be guessed"
        )
    }

    private static func decodeWorkout(_ json: String) throws -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
    }
}
