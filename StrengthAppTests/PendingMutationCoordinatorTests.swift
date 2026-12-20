import XCTest

@testable import StrengthApp
import StrengthCore

/// Direct tests for the A1c #29 pending-mutation coordinator.
///
/// The Phase2ClientTests and AppModel parity suites remain the model-level gates; these tests pin
/// the coordinator's journal replay, conflict/retry policy, local-first queueing and state.
@MainActor
final class PendingMutationCoordinatorTests: XCTestCase {
    @MainActor
    private final class FakeHost: PendingMutationCoordinatorHosting {
        var pendingHostActiveWorkout: WorkoutDetail?
        var pendingHostIsSaving = false
        var pendingHostExecutionView: ExecutionView?
        var pendingHostWorkoutRefreshGrace = false
        var pendingHostSession: IOSSession?
        var pendingHostCaptureDeviceID: String? = "device-1"
        var pendingHostLateSessionWorkoutId: String?

        weak var coordinator: PendingMutationCoordinator?
        private(set) var appliedEvents: [SessionEvent] = []
        private(set) var refreshCount = 0
        private(set) var reconcileCount = 0
        private(set) var refreshedExecutionWorkouts: [String] = []
        private(set) var pushCount = 0
        private(set) var scheduleDrainCount = 0
        private(set) var persistedLocalChanges: [[ExecutionChange]] = []
        private(set) var markedChanges: [(operationId: String, state: String)] = []
        private(set) var removedChanges: [String] = []
        var pushResult = true

        func pendingHostApply(_ event: SessionEvent) -> [SessionEffect] {
            appliedEvents.append(event)
            let current = SessionState(
                activeWorkout: pendingHostActiveWorkout,
                isSaving: pendingHostIsSaving,
                mutationError: coordinator?.mutationError,
                mutationFailureAmbiguous: coordinator?.mutationFailureAmbiguous ?? false
            )
            let (next, effects) = SessionReducer.reduce(current, event)
            pendingHostActiveWorkout = next.activeWorkout
            pendingHostIsSaving = next.isSaving
            coordinator?.setMutationError(next.mutationError)
            coordinator?.setMutationFailureAmbiguous(next.mutationFailureAmbiguous)
            return effects
        }

        func pendingHostRefresh() async { refreshCount += 1 }
        func pendingHostReconcilePlanState() async { reconcileCount += 1 }
        func pendingHostRefreshExecutionView(workoutId: String) async {
            refreshedExecutionWorkouts.append(workoutId)
        }
        @discardableResult
        func pendingHostPushExecutionToWatch() -> Bool {
            pushCount += 1
            return pushResult
        }
        func pendingHostScheduleOfflineDrain() { scheduleDrainCount += 1 }
        func pendingHostPersistLocalExecutionChanges(_ changes: [ExecutionChange]) {
            persistedLocalChanges.append(changes)
        }
        func pendingHostMarkLocalExecutionChange(operationId: String, state: String) {
            markedChanges.append((operationId, state))
        }
        func pendingHostRemoveLocalExecutionChange(operationId: String) {
            removedChanges.append(operationId)
        }
    }

    @MainActor
    private final class Harness {
        let coordinator: PendingMutationCoordinator
        let offline: OfflineCaptureCoordinator
        let host: FakeHost
        let journal: MutationJournal
        let client: IOSAPIClient
        private let defaults: UserDefaults
        private let suite: String
        private let offlineURL: URL
        private let journalURL: URL

        init(
            transport: HTTPTransport,
            seed: ((OfflineCaptureStore) throws -> Void)? = nil
        ) throws {
            let suite = "com.georgesdibpersonalteam.StrengthApp.pending-coordinator.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let store = PairedStore(defaults: defaults)
            store.serverURL = "http://127.0.0.1:8000"
            store.serverId = "server-1"
            store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
            let offlineURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("pending-offline-\(UUID().uuidString).json")
            let journalURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("pending-journal-\(UUID().uuidString).json")
            let offlineStore = OfflineCaptureStore(fileURL: offlineURL)
            if let seed { try seed(offlineStore) }
            let offline = OfflineCaptureCoordinator(
                offlineStore: offlineStore, pairedStore: store
            )
            let journal = MutationJournal(fileURL: journalURL)
            let client = IOSAPIClient(transport: transport, journal: journal)
            let watchPairing = WatchPairingCoordinator(
                client: client, store: store, connectivity: nil, defaults: defaults
            )
            let host = FakeHost()
            host.pendingHostSession = IOSSession(
                baseURL: URL(string: "http://127.0.0.1:8000")!,
                token: "token-abc",
                deviceID: "device-1"
            )
            let coordinator = PendingMutationCoordinator(
                client: client,
                pairedStore: store,
                offline: offline,
                watchPairing: watchPairing,
                host: host
            )
            host.coordinator = coordinator
            self.coordinator = coordinator
            self.offline = offline
            self.host = host
            self.journal = journal
            self.client = client
            self.defaults = defaults
            self.suite = suite
            self.offlineURL = offlineURL
            self.journalURL = journalURL
        }

        func cleanup() {
            coordinator.resetMutationRetry()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: offlineURL)
            try? FileManager.default.removeItem(at: journalURL)
        }
    }

    private func workout(id: String = "workout-1") -> WorkoutDetail {
        WorkoutDetail(
            workoutId: id,
            prescriptionId: nil,
            forDate: nil,
            sessionType: nil,
            status: "in_progress",
            plan: nil,
            sets: nil,
            forms: nil,
            elapsedSeconds: nil,
            sessionRpe: nil,
            startedAt: nil
        )
    }

    private func addSetRequest(loadKg: Double = 140, reps: Int = 3) -> AddSetRequest {
        AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: loadKg,
            reps: reps,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
    }

    private func pendingAddSet(
        id: String = "pending-set",
        state: PendingMutation.State = .pending
    ) -> PendingMutation {
        PendingMutation(
            operationId: id,
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .addSet,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/sets",
            bodyData: Data(#"{"exercise_id":"competition_squat","load_kg":140,"reps":3,"rir":2,"velocity_mps":0.62,"set_index":1,"plan_item_index":0}"#.utf8),
            createdAt: Date(),
            state: state
        )
    }

    private func pendingExecutionChange(
        id: String = "change-1",
        targetId: String = "workout-1"
    ) -> PendingMutation {
        PendingMutation(
            operationId: id,
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .executionChange,
            targetId: targetId,
            path: "api/ios/v1/workouts/\(targetId)/execution-change",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .pending
        )
    }

    func testRecoverPendingMutationsReplaysEntryAndRefreshes() async throws {
        let transport = StubTransport { request in
            guard request.url?.path == "/api/ios/v1/workouts/workout-1/sets" else {
                return (404, Data())
            }
            return (200, Data(Fixtures.workoutWithSet.utf8))
        }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        try harness.journal.record(pendingAddSet())

        await harness.coordinator.recoverPendingMutations()

        XCTAssertEqual(harness.host.refreshCount, 1)
        XCTAssertEqual(harness.host.pendingHostActiveWorkout?.workoutId, "workout-1")
        XCTAssertTrue(harness.host.pendingHostWorkoutRefreshGrace)
        XCTAssertEqual(harness.host.pushCount, 1)
        XCTAssertTrue(harness.coordinator.pendingMutations.isEmpty)
        XCTAssertNil(harness.coordinator.recoveryMessage)
        XCTAssertTrue(
            harness.journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").isEmpty
        )
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(
            transport.requests.first?.value(forHTTPHeaderField: "Idempotency-Key"),
            "pending-set"
        )
    }

    func testRecoverPendingMutationsKeepsIdempotencyConflict() async throws {
        let transport = StubTransport { _ in
            (409, Data(#"{"error":"operation conflict","code":"idempotency_conflict"}"#.utf8))
        }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        try harness.journal.record(pendingAddSet())

        await harness.coordinator.recoverPendingMutations()

        XCTAssertEqual(harness.coordinator.pendingMutations.count, 1)
        XCTAssertEqual(harness.coordinator.pendingMutations.first?.state, .conflict)
        XCTAssertEqual(
            harness.coordinator.recoveryMessage,
            "A pending add set conflicts with a previous request. Discard it and refresh."
        )
        XCTAssertEqual(harness.host.refreshCount, 1)
    }

    func testRecoverPendingMutationsStopsOnAmbiguousTransportFailure() async throws {
        let transport = StubTransport { _ in
            throw URLError(.timedOut)
        }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        try harness.journal.record(pendingAddSet())

        await harness.coordinator.recoverPendingMutations()

        XCTAssertNotNil(harness.coordinator.recoveryMessage)
        XCTAssertEqual(harness.coordinator.pendingMutations.count, 1)
        XCTAssertEqual(harness.coordinator.pendingMutations.first?.state, .pending)
        XCTAssertEqual(harness.host.refreshCount, 1)
    }

    func testRecoverMarksDefinitiveExecutionChangeRejection() async throws {
        let transport = StubTransport { _ in
            (400, Data(#"{"error":"cannot substitute","code":"invalid_change"}"#.utf8))
        }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        try harness.journal.record(pendingExecutionChange())

        await harness.coordinator.recoverPendingMutations()

        XCTAssertEqual(harness.host.markedChanges.first?.operationId, "change-1")
        XCTAssertEqual(harness.host.markedChanges.first?.state, "rejected")
        XCTAssertEqual(harness.coordinator.executionChangeRejection?.workoutID, "workout-1")
        XCTAssertTrue(
            harness.coordinator.executionChangeRejection?.message.contains("cannot substitute") == true
        )
        XCTAssertEqual(harness.coordinator.pendingMutations.count, 1)
        XCTAssertEqual(harness.coordinator.pendingMutations.first?.operationId, "change-1")
        XCTAssertEqual(harness.coordinator.pendingMutations.first?.state, .conflict)
        XCTAssertTrue(harness.coordinator.recoveryMessage?.contains("cannot substitute") == true)
    }

    func testQueueAddSetRecordsOperationAndSchedulesDrain() throws {
        let workout = workout()
        let harness = try Harness(
            transport: StubTransport { _ in (404, Data()) },
            seed: { store in _ = try store.setActiveWorkout(workout) }
        )
        defer { harness.cleanup() }
        harness.host.pendingHostActiveWorkout = workout

        let queued = harness.coordinator.queueAddSet(
            addSetRequest(), idempotencyKey: "op-add", workout: workout
        )

        XCTAssertTrue(queued)
        XCTAssertEqual(harness.offline.pendingOperations.map(\.operationId), ["op-add"])
        XCTAssertEqual(harness.offline.pendingOperations.first?.kind, .addSet)
        XCTAssertEqual(harness.offline.pendingOperations.first?.deviceId, "device-1")
        XCTAssertTrue(harness.offline.isOffline)
        XCTAssertEqual(harness.host.scheduleDrainCount, 1)
        XCTAssertEqual(harness.host.appliedEvents.count, 1)
        if case .operationQueued = harness.host.appliedEvents.first {} else {
            XCTFail("expected an operationQueued transition")
        }
        XCTAssertEqual(harness.host.pendingHostActiveWorkout?.workoutId, "workout-1")
    }

    func testCorrectPendingSetRewritesUnattemptedAddOnly() throws {
        let workout = workout()
        let harness = try Harness(
            transport: StubTransport { _ in (404, Data()) },
            seed: { store in _ = try store.setActiveWorkout(workout) }
        )
        defer { harness.cleanup() }
        harness.host.pendingHostActiveWorkout = workout
        XCTAssertTrue(
            harness.coordinator.queueAddSet(
                addSetRequest(), idempotencyKey: "op-add", workout: workout
            )
        )
        let queued = try XCTUnwrap(harness.offline.pendingOperations.first)
        let localSetId = try XCTUnwrap(queued.localSetId)

        let corrected = harness.coordinator.correctPendingSet(
            localSetId: localSetId,
            body: UpdateSetRequest(setId: localSetId, loadKg: 165, reps: 5, rir: 1)
        )

        XCTAssertTrue(corrected)
        XCTAssertEqual(harness.offline.pendingOperations.count, 1)
        guard case .addSet(let body)? = harness.offline.pendingOperations.first?.body else {
            return XCTFail("expected the queued add to be rewritten")
        }
        XCTAssertEqual(body.loadKg, 165)
        XCTAssertEqual(body.reps, 5)
        XCTAssertEqual(body.rir ?? 0, 1)
        XCTAssertEqual(harness.host.scheduleDrainCount, 2)

        _ = try harness.offline.markAttempted(queued.operationId)
        let refused = harness.coordinator.correctPendingSet(
            localSetId: localSetId,
            body: UpdateSetRequest(setId: localSetId, loadKg: 170, reps: 5, rir: 1)
        )
        XCTAssertFalse(refused)
        XCTAssertTrue(
            harness.coordinator.mutationError?.contains("already been sent") == true
        )
        XCTAssertEqual(harness.offline.pendingOperations.count, 1)
    }

    func testQueueRefusedWhileRecoveryCaptureIsQuarantined() throws {
        let workout = workout()
        let harness = try Harness(
            transport: StubTransport { _ in (404, Data()) },
            seed: { store in
                _ = try store.setActiveWorkout(workout)
                _ = try store.perform { $0.serverId = "other-server" }
            }
        )
        defer { harness.cleanup() }
        harness.host.pendingHostActiveWorkout = workout
        XCTAssertTrue(harness.offline.isQuarantined)

        let queued = harness.coordinator.queueAddSet(
            addSetRequest(), idempotencyKey: "op-add", workout: workout
        )

        XCTAssertFalse(queued)
        XCTAssertTrue(harness.coordinator.mutationError?.contains("different server") == true)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertEqual(harness.host.scheduleDrainCount, 0)
    }

    func testDiscardPendingMutationsClearsJournalAndPresentationState() throws {
        let transport = StubTransport { _ in (404, Data()) }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        try harness.journal.record(pendingAddSet())
        harness.coordinator.refreshPendingMutations()
        XCTAssertEqual(harness.coordinator.pendingMutations.count, 1)
        harness.coordinator.setMutationError("old")
        harness.coordinator.setMutationFailureAmbiguous(true)
        harness.coordinator.setRecoveryMessage("old message")

        harness.coordinator.discardPendingMutations()

        XCTAssertTrue(harness.coordinator.pendingMutations.isEmpty)
        XCTAssertNil(harness.coordinator.mutationError)
        XCTAssertFalse(harness.coordinator.mutationFailureAmbiguous)
        XCTAssertNil(harness.coordinator.recoveryMessage)
        XCTAssertTrue(
            harness.journal.all(for: "device-1", serverURL: "http://127.0.0.1:8000").isEmpty
        )
    }

    func testRejectAndDismissExecutionChangeRejection() throws {
        XCTAssertTrue(
            PendingMutationCoordinator.isAmbiguous(APIError.transport("unreachable"))
        )
        let transport = StubTransport { _ in (404, Data()) }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        harness.coordinator.rejectExecutionChange(workoutID: "workout-1", message: "refused")
        XCTAssertEqual(harness.coordinator.executionChangeRejection?.message, "refused")
        harness.coordinator.clearExecutionChangeRejection(forWorkoutID: "other")
        XCTAssertNotNil(harness.coordinator.executionChangeRejection)
        harness.coordinator.dismissExecutionChangeRejection()
        XCTAssertNil(harness.coordinator.executionChangeRejection)
    }

    /// Recorded-activity imports are cursor-driven and idempotent. A legacy activity journal
    /// entry is discarded on recovery rather than replayed or left consuming bounded space.
    func testRecoveryDiscardsLegacyHealthActivityJournalEntries() async throws {
        var requests = 0
        let transport = StubTransport { _ in
            requests += 1
            return (200, Data("{}".utf8))
        }
        let harness = try Harness(transport: transport)
        defer { harness.cleanup() }
        let legacy = PendingMutation(
            operationId: "legacy-activity",
            deviceId: "device-1",
            serverURL: "http://127.0.0.1:8000",
            kind: .healthkitActivity,
            targetId: nil,
            path: "api/ios/v1/healthkit/workouts",
            bodyData: Data("{\"workouts\":[]}".utf8),
            createdAt: Date()
        )
        try harness.journal.record(legacy)
        harness.coordinator.refreshPendingMutations()

        await harness.coordinator.recoverPendingMutations()

        XCTAssertEqual(requests, 0)
        XCTAssertTrue(harness.coordinator.pendingMutations.isEmpty)
        XCTAssertTrue(
            harness.client.pendingMutations(for: harness.host.pendingHostSession!).isEmpty
        )
    }
}
