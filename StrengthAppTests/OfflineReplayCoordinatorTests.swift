import XCTest

@testable import StrengthApp
import StrengthCore

/// Direct tests for the A1c #31 offline replay coordinator.
///
/// The AppModel-level fault-matrix, recovery, Issue 16 and Phase 2 suites remain the parity
/// gates for the drain as a whole. These tests pin the coordinator's per-operation replay,
/// add-set renumbering, conflict/retry policy and abandon settlement directly.
@MainActor
final class OfflineReplayCoordinatorTests: XCTestCase {
    /// AppModel-owned state and action hooks the coordinator drives.
    private final class FakeHost: OfflineReplayCoordinatorHosting {
        var replayHostActiveWorkout: WorkoutDetail?
        var replayHostExecutionView: ExecutionView?
        var replayHostWorkoutRefreshGrace = false
        var replayHostSession: IOSSession?
        var replayHostDeviceID: String?
        var replayHostPreservedCapturePairingID: String?

        private(set) var acceptedExecutionChanges: [
            (execution: ExecutionView?, operationId: String)
        ] = []
        private(set) var handledErrors = 0
        private(set) var completedWorkoutIds: [String] = []
        private(set) var endedSessionWorkoutIds: [String] = []
        private(set) var markedExecutionChanges: [(operationId: String, state: String)] = []
        private(set) var retryScheduled = 0

        func replayHostAcceptExecutionChange(
            _ execution: ExecutionView?, operationId: String
        ) {
            acceptedExecutionChanges.append((execution, operationId))
            replayHostExecutionView = execution
        }

        func replayHostHandle(_ error: Error) {
            handledErrors += 1
        }

        func replayHostFinishCompletedWorkout(workoutId: String) {
            completedWorkoutIds.append(workoutId)
            if replayHostActiveWorkout?.workoutId == workoutId {
                replayHostActiveWorkout = nil
            }
            replayHostWorkoutRefreshGrace = false
        }

        func replayHostEndCurrentSession(workoutId: String) async {
            endedSessionWorkoutIds.append(workoutId)
            replayHostActiveWorkout = nil
        }

        func replayHostMarkLocalExecutionChange(operationId: String, state: String) {
            markedExecutionChanges.append((operationId, state))
        }

        func replayHostScheduleOfflineRetry() {
            retryScheduled += 1
        }
    }

    @MainActor
    private final class Harness {
        let coordinator: OfflineReplayCoordinator
        let host: FakeHost
        let offline: OfflineCaptureCoordinator
        let mutations: PendingMutationCoordinator
        let watchPairing: WatchPairingCoordinator
        let watchHandoff: WatchHandoffCoordinator
        let transport: StubTransport
        let session: IOSSession
        private let captureURL: URL
        private let defaults: UserDefaults
        private let suite: String

        init(
            activeWorkout: WorkoutDetail? = nil,
            operations: [OfflineOperation] = [],
            handler: @escaping (URLRequest) throws -> (Int, Data) = {
                _ in (200, Data(Fixtures.workoutInProgress.utf8))
            }
        ) throws {
            let suite = "OfflineReplayCoordinatorTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            self.suite = suite
            self.defaults = defaults
            let pairedStore = PairedStore(defaults: defaults)
            pairedStore.serverURL = FaultTestData.baseURL
            pairedStore.homeServerURL = FaultTestData.baseURL
            pairedStore.serverId = "server-1"
            pairedStore.device = PairingDevice(deviceID: "device-1", label: "iPhone")
            let captureURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("offline-replay-\(UUID().uuidString).json")
            self.captureURL = captureURL
            let captureStore = OfflineCaptureStore(fileURL: captureURL)
            if let activeWorkout {
                _ = try captureStore.setActiveWorkout(activeWorkout)
            }
            for operation in operations {
                _ = try captureStore.record(operation)
            }
            let offline = OfflineCaptureCoordinator(
                offlineStore: captureStore, pairedStore: pairedStore
            )
            let transport = StubTransport(handler: handler)
            let client = IOSAPIClient(transport: transport)
            let watchPairing = WatchPairingCoordinator(
                client: client, store: pairedStore, connectivity: nil, defaults: defaults
            )
            let mutations = PendingMutationCoordinator(
                client: client,
                pairedStore: pairedStore,
                offline: offline,
                watchPairing: watchPairing
            )
            let watchHandoff = WatchHandoffCoordinator(
                client: client, offline: offline, watchPairing: watchPairing
            )
            let session = IOSSession(
                baseURL: URL(string: FaultTestData.baseURL)!,
                token: "token-abc",
                deviceID: "device-1"
            )
            let host = FakeHost()
            host.replayHostActiveWorkout = activeWorkout
            host.replayHostSession = session
            host.replayHostDeviceID = "device-1"
            let coordinator = OfflineReplayCoordinator(
                client: client,
                offline: offline,
                mutations: mutations,
                watchPairing: watchPairing,
                watchHandoff: watchHandoff,
                host: host
            )
            self.offline = offline
            self.mutations = mutations
            self.watchPairing = watchPairing
            self.watchHandoff = watchHandoff
            self.transport = transport
            self.session = session
            self.host = host
            self.coordinator = coordinator
        }

        func cleanUp() {
            watchPairing.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: captureURL)
        }
    }

    private func workout(_ fixture: String = Fixtures.workoutInProgress) -> WorkoutDetail {
        FaultServerTransport.decodeWorkout(fixture)
    }

    private func addSetOperation(
        id: String = "op-add",
        localSetId: Int = -7,
        setIndex: Int = 1
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: setIndex,
                planItemIndex: 0
            )),
            createdAt: Date(),
            localSetId: localSetId,
            deviceId: "device-1"
        )
    }

    private func executionChangeOperation(
        id: String = "op-change"
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .executionChange(ExecutionChangeRequest(
                eventId: "change-1",
                change: "substitution",
                planItemIndex: 0,
                exerciseId: "competition_bench_press"
            )),
            createdAt: Date(),
            deviceId: "device-1"
        )
    }

    private func localSetWorkout(exerciseId: String = "competition_squat") -> WorkoutDetail {
        let set = WorkoutSet(
            setId: -7,
            exerciseId: exerciseId,
            setIndex: 1,
            planItemIndex: 0,
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocity: nil,
            source: "manual",
            repsDetail: nil,
            repSummary: nil,
            originDeviceId: "device-1"
        )
        return workout().replacing(sets: [set])
    }

    /// A successful add-set acknowledgement removes the operation, learns the local set mapping
    /// and publishes the projected server snapshot through the host.
    func testAddSetAcknowledgementPublishesProjectedWorkout() async throws {
        let operation = addSetOperation()
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [operation],
            handler: { _ in (200, Data(Fixtures.workoutWithSet.utf8)) }
        )
        defer { harness.cleanUp() }

        let completed = try await harness.coordinator.applyOfflineOperation(
            operation, session: harness.session
        )

        XCTAssertFalse(completed)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertEqual(harness.offline.capture?.localSetMappings?["-7"], 1)
        XCTAssertEqual(harness.host.replayHostActiveWorkout?.sets?.map(\.setIndex), [1])
        XCTAssertTrue(harness.host.replayHostWorkoutRefreshGrace)
        XCTAssertEqual(harness.transport.requests.count, 1)
        XCTAssertTrue(harness.transport.requests[0].url?.path.hasSuffix("/sets") == true)
        XCTAssertEqual(
            harness.transport.requests[0].value(forHTTPHeaderField: "Idempotency-Key"),
            "op-add"
        )
    }

    /// A definitive execution-change refusal preserves the conflict, marks the optimistic row
    /// rejected and raises the mutation rejection without stopping later work.
    func testExecutionChangeRefusalPreservesConflictAndRejection() async throws {
        let operation = executionChangeOperation()
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [operation],
            handler: { _ in
                (400, Data(#"{"error":"cannot substitute","code":"validation_failed"}"#.utf8))
            }
        )
        defer { harness.cleanUp() }

        var refusal: Error?
        do {
            _ = try await harness.coordinator.applyOfflineOperation(
                operation, session: harness.session
            )
        } catch {
            refusal = error
        }
        let error = try XCTUnwrap(refusal)

        XCTAssertFalse(
            harness.coordinator.handleReplayFailure(error, operation: operation),
            "a definitive refusal lets the next entry run"
        )
        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastError, "cannot substitute")
        XCTAssertEqual(harness.host.markedExecutionChanges.count, 1)
        XCTAssertEqual(harness.host.markedExecutionChanges[0].operationId, "op-change")
        XCTAssertEqual(harness.host.markedExecutionChanges[0].state, "rejected")
        XCTAssertEqual(harness.mutations.executionChangeRejection?.workoutID, "workout-1")
        XCTAssertEqual(harness.mutations.mutationError, "cannot substitute")
        XCTAssertEqual(harness.offline.syncError, "cannot substitute")
        XCTAssertEqual(harness.host.retryScheduled, 0)
    }

    /// A transient send failure leaves the entry pending, raises the offline state and asks for
    /// the bounded retry schedule.
    func testTransientFailureKeepsPendingAndSchedulesRetry() async throws {
        let operation = addSetOperation()
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [operation],
            handler: { _ in throw URLError(.notConnectedToInternet) }
        )
        defer { harness.cleanUp() }

        var failure: Error?
        do {
            _ = try await harness.coordinator.applyOfflineOperation(
                operation, session: harness.session
            )
        } catch {
            failure = error
        }
        let error = try XCTUnwrap(failure)

        XCTAssertTrue(harness.coordinator.handleReplayFailure(error, operation: operation))
        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .pending)
        XCTAssertNotNil(stored.lastError)
        XCTAssertTrue(harness.offline.isOffline)
        XCTAssertNotNil(harness.offline.syncError)
        XCTAssertEqual(harness.host.retryScheduled, 1)
        XCTAssertTrue(harness.host.markedExecutionChanges.isEmpty)
    }

    /// A late removal refusal keeps the operation-specific audit message and does not schedule
    /// a retry.
    func testLateRemovalRefusalUsesKindSpecificMessage() throws {
        let operation = OfflineOperation(
            operationId: "op-remove",
            workoutId: "workout-1",
            body: .removeSet(RemoveSetRequest(setId: 1)),
            createdAt: Date(),
            deviceId: "device-1"
        )
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [operation]
        )
        defer { harness.cleanUp() }
        let error = APIError.server(
            status: 400,
            code: "late_event_rejected",
            message: "This set was removed.",
            fields: [:],
            details: [:]
        )

        XCTAssertFalse(harness.coordinator.handleReplayFailure(error, operation: operation))
        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertTrue(
            harness.offline.syncError?.contains("refused the change") == true
        )
        XCTAssertEqual(harness.host.retryScheduled, 0)
    }

    /// A successful abandon settles the operation, clears the captured session and tears down
    /// the AppModel-owned session surfaces through the host.
    func testAbandonSettlementClearsCurrentSession() async throws {
        let operation = OfflineOperation(
            operationId: "op-abandon",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: Date(),
            deviceId: "device-1"
        )
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [operation],
            handler: { _ in (200, Data(Fixtures.workoutCompleted.utf8)) }
        )
        defer { harness.cleanUp() }

        let completed = try await harness.coordinator.applyOfflineOperation(
            operation, session: harness.session
        )

        XCTAssertTrue(completed)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertNil(harness.offline.capture?.activeWorkout)
        XCTAssertNil(harness.host.replayHostActiveWorkout)
        XCTAssertEqual(harness.host.endedSessionWorkoutIds, ["workout-1"])
        XCTAssertTrue(harness.transport.requests[0].url?.path.hasSuffix("/abandon") == true)
    }

    /// A colliding never-attempted watch add-set is renumbered in the outbox and the optimistic
    /// row together before its first send.
    func testReplayAddSetRenumberingPersistsBothSides() throws {
        let operation = addSetOperation(setIndex: 1)
        let active = localSetWorkout()
        let harness = try Harness(activeWorkout: active, operations: [operation])
        defer { harness.cleanUp() }
        let serverWorkout = workout(Fixtures.workoutWithSet)

        let plan = harness.coordinator.planReplayAddSet(
            operation, serverWorkout: serverWorkout, earlierAddSetIds: []
        )

        XCTAssertTrue(plan.bodyChanged)
        XCTAssertEqual(plan.setIndex, 2)
        try harness.coordinator.persistReplayAddSet(plan, operation: operation)
        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        guard case .addSet(let storedBody) = stored.body else {
            return XCTFail("expected the add-set body")
        }
        XCTAssertEqual(storedBody.setIndex, 2)
        XCTAssertEqual(harness.host.replayHostActiveWorkout?.sets?.first?.setIndex, 2)
        XCTAssertEqual(harness.offline.capture?.activeWorkout?.sets?.first?.setIndex, 2)
    }

    /// Watch-captured entries are told apart from this phone's own writes by the host and the
    /// capture's preserved pairing identity.
    func testWatchCapturedOperationUsesPairingIdentity() throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let watchOperation = OfflineOperation(
            operationId: "watch-op",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: Date(),
            deviceId: "watch-1"
        )
        let phoneOperation = OfflineOperation(
            operationId: "phone-op",
            workoutId: "workout-1",
            body: .abandon,
            createdAt: Date(),
            deviceId: "device-1"
        )

        XCTAssertTrue(harness.coordinator.isWatchCapturedOperation(watchOperation))
        XCTAssertFalse(harness.coordinator.isWatchCapturedOperation(phoneOperation))
    }
}
