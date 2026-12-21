import XCTest

@testable import StrengthApp
import StrengthCore

/// A Today response carrying the active workout the drain composes with.
private func drainTodayPayload(activeWorkout: String?) -> Data {
    let active = activeWorkout ?? "null"
    return Data("{\"date\":\"2026-11-07\",\"active_workout\":\(active)}".utf8)
}

/// Direct tests for the A1c #31 offline drain coordinator.
///
/// The AppModel-level fault-matrix, recovery, Issue 16 and Phase 2 suites remain the parity
/// gates for the drain as a whole. These tests pin the coordinator's serialized ordering,
/// follow-up passes, start rejection, retry/discard actions and saving/session guards directly.
@MainActor
final class OfflineDrainCoordinatorTests: XCTestCase {
    /// Shared AppModel-owned host state for both the drain and replay coordinators.
    private final class FakeHost: OfflineDrainCoordinatorHosting, OfflineReplayCoordinatorHosting {
        var activeWorkout: WorkoutDetail?
        var executionView: ExecutionView?
        var workoutRefreshGrace = false
        var prescriptionState: AppModel.PrescriptionState = .idle
        var planExecutionID: String?
        var planIsFromCache = false
        var loadCatalogue: LoadCatalogue?
        var recoveryIssue: AppModel.RecoveryIssue?
        var healthKitWorkoutNotice: HealthKitWorkoutNotice?
        var session: IOSSession?
        var deviceID: String?
        var preservedCapturePairingID: String?
        var isSaving = false

        private(set) var refreshCount = 0
        private(set) var loadHistoryCount = 0
        private(set) var handledErrors = 0
        private(set) var clearCachedPlanCount = 0
        private(set) var ensureCardCount = 0
        private(set) var removedLocalExecutionChanges: [String] = []
        private(set) var acceptedExecutionChanges: [(execution: ExecutionView?, operationId: String)] = []
        private(set) var completedWorkoutIds: [String] = []
        private(set) var endedSessionWorkoutIds: [String] = []
        private(set) var markedExecutionChanges: [(operationId: String, state: String)] = []
        private(set) var retryScheduled = 0

        var replayHostActiveWorkout: WorkoutDetail? {
            get { activeWorkout }
            set { activeWorkout = newValue }
        }
        var replayHostExecutionView: ExecutionView? {
            get { executionView }
            set { executionView = newValue }
        }
        var replayHostWorkoutRefreshGrace: Bool {
            get { workoutRefreshGrace }
            set { workoutRefreshGrace = newValue }
        }
        var replayHostSession: IOSSession? { session }
        var replayHostDeviceID: String? { deviceID }
        var replayHostPreservedCapturePairingID: String? { preservedCapturePairingID }

        var drainHostActiveWorkout: WorkoutDetail? {
            get { activeWorkout }
            set { activeWorkout = newValue }
        }
        var drainHostPrescriptionState: AppModel.PrescriptionState {
            get { prescriptionState }
            set { prescriptionState = newValue }
        }
        var drainHostPlanExecutionID: String? {
            get { planExecutionID }
            set { planExecutionID = newValue }
        }
        var drainHostPlanIsFromCache: Bool {
            get { planIsFromCache }
            set { planIsFromCache = newValue }
        }
        var drainHostLoadCatalogue: LoadCatalogue? {
            get { loadCatalogue }
            set { loadCatalogue = newValue }
        }
        var drainHostRecoveryIssue: AppModel.RecoveryIssue? {
            get { recoveryIssue }
            set { recoveryIssue = newValue }
        }
        var drainHostHealthKitWorkoutNotice: HealthKitWorkoutNotice? {
            get { healthKitWorkoutNotice }
            set { healthKitWorkoutNotice = newValue }
        }
        var drainHostSession: IOSSession? { session }
        var drainHostIsSaving: Bool { isSaving }
        var drainHostPreservedCapturePairingID: String? { preservedCapturePairingID }

        func replayHostAcceptExecutionChange(_ execution: ExecutionView?, operationId: String) {
            acceptedExecutionChanges.append((execution, operationId))
            executionView = execution
            removedLocalExecutionChanges.append(operationId)
        }

        func replayHostHandle(_ error: Error) {
            handledErrors += 1
        }

        func replayHostFinishCompletedWorkout(workoutId: String) {
            completedWorkoutIds.append(workoutId)
            if activeWorkout?.workoutId == workoutId { activeWorkout = nil }
            workoutRefreshGrace = false
        }

        func replayHostEndCurrentSession(workoutId: String) async {
            endedSessionWorkoutIds.append(workoutId)
            activeWorkout = nil
        }

        func replayHostMarkLocalExecutionChange(operationId: String, state: String) {
            markedExecutionChanges.append((operationId, state))
        }

        func replayHostScheduleOfflineRetry() {
            retryScheduled += 1
        }

        func drainHostRefresh() async {
            refreshCount += 1
        }

        func drainHostLoadHistory() async {
            loadHistoryCount += 1
        }

        func drainHostHandle(_ error: Error) {
            handledErrors += 1
        }

        func drainHostClearCachedPlan() {
            clearCachedPlanCount += 1
        }

        func drainHostEnsureWorkoutCard() {
            ensureCardCount += 1
        }

        func drainHostRemoveLocalExecutionChange(operationId: String) {
            removedLocalExecutionChanges.append(operationId)
        }
    }

    /// A mutable box for values a transport handler needs to update while a drain runs.
    @MainActor
    private final class Box {
        var captureStore: OfflineCaptureStore?
        var setCalls = 0
    }

    @MainActor
    private final class Harness {
        let coordinator: OfflineDrainCoordinator
        let replay: OfflineReplayCoordinator
        let host: FakeHost
        let offline: OfflineCaptureCoordinator
        let mutations: PendingMutationCoordinator
        let watchPairing: WatchPairingCoordinator
        let watchHandoff: WatchHandoffCoordinator
        let captureStore: OfflineCaptureStore
        let transport: StubTransport
        let session: IOSSession
        private let captureURL: URL
        private let defaults: UserDefaults
        private let suite: String

        init(
            activeWorkout: WorkoutDetail? = nil,
            operations: [OfflineOperation] = [],
            journal: MutationJournal? = nil,
            handler: ((URLRequest) throws -> (Int, Data))? = nil
        ) throws {
            let suite = "OfflineDrainCoordinatorTests-\(UUID().uuidString)"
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
                .appendingPathComponent("offline-drain-\(UUID().uuidString).json")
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
            let transport = StubTransport(handler: handler ?? Self.defaultHandler)
            let client = IOSAPIClient(transport: transport, journal: journal)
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
            host.activeWorkout = activeWorkout
            host.session = session
            host.deviceID = "device-1"
            let replay = OfflineReplayCoordinator(
                client: client,
                offline: offline,
                mutations: mutations,
                watchPairing: watchPairing,
                watchHandoff: watchHandoff,
                host: host
            )
            let coordinator = OfflineDrainCoordinator(
                client: client,
                offline: offline,
                mutations: mutations,
                watchPairing: watchPairing,
                replay: replay,
                host: host
            )
            self.captureStore = captureStore
            self.offline = offline
            self.mutations = mutations
            self.watchPairing = watchPairing
            self.watchHandoff = watchHandoff
            self.transport = transport
            self.session = session
            self.host = host
            self.replay = replay
            self.coordinator = coordinator
        }

        static func defaultHandler(_ request: URLRequest) throws -> (Int, Data) {
            let path = request.url?.path ?? ""
            if path.hasSuffix("/today") {
                return (200, drainTodayPayload(activeWorkout: Fixtures.workoutInProgress))
            }
            if path.hasSuffix("/sets") {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if path.hasSuffix("/complete") {
                return (200, Data(Fixtures.workoutCompleted.utf8))
            }
            if path.hasSuffix("/abandon") {
                return (200, Data(Fixtures.workoutCompleted.utf8))
            }
            if path.hasSuffix("/workouts") {
                return (200, Data(Fixtures.workoutInProgress.utf8))
            }
            return (200, Data("{}".utf8))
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

    private func newerWorkout() -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-2",
            prescriptionId: "prescription-2",
            forDate: "2026-11-07",
            sessionType: "squat",
            status: "in_progress",
            plan: nil,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-07T17:00:00+00:00",
            ownerDeviceId: "device-1"
        )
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

    private func startOperation(id: String = "op-start") -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .start(StartWorkoutRequest(
                issuedPlanId: "plan-1",
                executionId: "workout-1",
                startedAt: "2026-11-07T16:00:00.000Z"
            )),
            createdAt: Date(),
            deviceId: "device-1"
        )
    }

    private func completeOperation(id: String = "op-finish") -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .completeWorkout(CompleteWorkoutRequest(
                sessionRpe: 8,
                notRecorded: false,
                durationMin: 42,
                notes: nil,
                endedAt: "2026-11-07T17:00:00.000Z"
            )),
            createdAt: Date(),
            deviceId: "device-1"
        )
    }

    private func executionChangeOperation(id: String = "op-change") -> OfflineOperation {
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

    private func localSetWorkout() -> WorkoutDetail {
        let set = WorkoutSet(
            setId: -7,
            exerciseId: "competition_squat",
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

    /// One serialized sync reads Today, sends the pending operation and settles the outbox.
    func testSyncOfflineCaptureFlushesPendingAddSet() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()]
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        let paths = harness.transport.requests.compactMap(\.url?.path)
        XCTAssertEqual(paths.count, 2)
        XCTAssertTrue(paths[0].hasSuffix("/today"))
        XCTAssertTrue(paths[1].hasSuffix("/sets"))
        XCTAssertEqual(harness.host.activeWorkout?.sets?.map(\.setIndex), [1])
    }

    /// Work appended while the first send is awaiting is picked up by a follow-up pass.
    func testFollowUpPassSendsOperationAppendedDuringPass() async throws {
        let box = Box()
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()],
            handler: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/today") {
                    return (200, drainTodayPayload(activeWorkout: Fixtures.workoutInProgress))
                }
                if path.hasSuffix("/sets") {
                    box.setCalls += 1
                    if box.setCalls == 1 {
                        _ = try box.captureStore?.record(
                            self.addSetOperation(id: "op-add-2", localSetId: -8, setIndex: 2)
                        )
                    }
                    return (200, Data(Fixtures.workoutWithSet.utf8))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }
        box.captureStore = harness.captureStore

        await harness.coordinator.syncOfflineCapture()

        XCTAssertEqual(box.setCalls, 2)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
    }

    /// A completed workout refreshes Today and history before the drain finishes.
    func testCompletedWorkoutRefreshesTodayThenHistory() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [completeOperation()]
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertEqual(harness.host.completedWorkoutIds, ["workout-1"])
        XCTAssertEqual(harness.host.refreshCount, 1)
        XCTAssertEqual(harness.host.loadHistoryCount, 1)
        XCTAssertTrue(
            harness.transport.requests.contains { $0.url?.path.hasSuffix("/complete") == true }
        )
    }

    /// A phone-held finish is still sent when the server reports no active workout. The server
    /// resolves a same-pairing double finish idempotently instead of the client assuming it is
    /// no longer needed and discarding the captured finish.
    func testHeldFinishIsSentWhenTheServerReportsNoActiveWorkout() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [completeOperation()],
            handler: { request in
                if request.url?.path.hasSuffix("/today") == true {
                    return (200, drainTodayPayload(activeWorkout: nil))
                }
                if request.url?.path.hasSuffix("/complete") == true {
                    return (200, Data(Fixtures.workoutCompleted.utf8))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(
            harness.transport.requests.contains {
                $0.url?.path.hasSuffix("/complete") == true
            },
            "a held finish must reach the server's double-finish semantics"
        )
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertEqual(harness.host.completedWorkoutIds, ["workout-1"])
    }

    /// A revoked credential on the drain's first read keeps all queued work pending and reaches
    /// the app's authentication handling instead of looking like an ordinary offline error.
    func testRevokedCredentialAtDrainReadKeepsWorkPendingAndReportsAuthFailure() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()],
            handler: { request in
                if request.url?.path.hasSuffix("/today") == true {
                    return (403, Data(
                        #"{"error":"device revoked","code":"device_revoked"}"#.utf8
                    ))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertEqual(harness.host.handledErrors, 1)
        XCTAssertEqual(
            harness.offline.pendingOperations.map(\.operationId), ["op-add"]
        )
        XCTAssertEqual(harness.offline.pendingOperations.first?.state, .pending)
    }

    /// A device-revoked 403 on a drain POST keeps the operation replayable, not a terminal
    /// conflict; the app drops the dead credential and the preserved pass retries after re-pair.
    func testRevokedCredentialOnDrainPostKeepsOperationPending() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()],
            handler: { request in
                if request.url?.path.hasSuffix("/today") == true {
                    return (200, drainTodayPayload(activeWorkout: Fixtures.workoutInProgress))
                }
                if request.url?.path.hasSuffix("/sets") == true {
                    return (403, Data(
                        #"{"error":"device revoked","code":"device_revoked"}"#.utf8
                    ))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertGreaterThanOrEqual(harness.host.handledErrors, 1)
        XCTAssertEqual(harness.offline.pendingOperations.first?.state, .pending)
    }

    /// A refused offline start retires the plan, clears the local session and preserves the
    /// conflict entry with its message.
    func testStartRejectionRetiresPlanAndClearsActiveWorkout() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation()],
            handler: { request in
                if request.httpMethod == "POST", request.url?.path.hasSuffix("/workouts") == true {
                    return (400, Data(#"{"error":"plan is not bindable","code":"plan_not_bindable"}"#.utf8))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }
        harness.host.prescriptionState = .failed("stale plan")

        await harness.coordinator.syncOfflineCapture()

        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastErrorStatus, 400)
        XCTAssertEqual(stored.lastErrorCode, "plan_not_bindable")
        XCTAssertNil(harness.host.activeWorkout)
        XCTAssertEqual(harness.host.clearCachedPlanCount, 1)
        if case .idle = harness.host.prescriptionState {
        } else {
            XCTFail("a refused start returns the prescription surface to idle")
        }
        // Issue #6: an eligible refusal derives the manual-save offer and suppresses the
        // duplicate prescription-unavailable recovery section.
        XCTAssertEqual(harness.coordinator.manualSaveOffer?.refusalCode, "plan_not_bindable")
        XCTAssertNil(harness.host.recoveryIssue)
        XCTAssertNotNil(harness.offline.syncError)
        XCTAssertNotNil(harness.mutations.mutationError)
    }

    /// Expired work is refused; retrying a conflicted operation returns it to pending and drains.
    func testRetryOfflineOperationExpiredThenConflict() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()]
        )
        defer { harness.cleanUp() }
        _ = try harness.offline.updateState(
            operationId: "op-add", state: .expired, error: "expired"
        )

        let expired = await harness.coordinator.retryOfflineOperation("op-add")

        XCTAssertFalse(expired)
        XCTAssertEqual(
            harness.mutations.mutationError,
            "Expired offline work cannot be replayed; reconcile or discard it."
        )
        _ = try harness.offline.updateState(
            operationId: "op-add", state: .conflict, error: "refused"
        )

        let retried = await harness.coordinator.retryOfflineOperation("op-add")

        XCTAssertTrue(retried)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertTrue(
            harness.transport.requests.contains { $0.url?.path.hasSuffix("/sets") == true }
        )
    }

    /// A manually retried old start may settle its server receipt, but must not replace the newer
    /// workout the athlete already has open on the phone.
    func testRetriedOldStartReceiptDoesNotReplaceNewerActiveWorkout() async throws {
        let harness = try Harness(
            operations: [startOperation()],
            handler: { request in
                if request.httpMethod == "POST",
                   request.url?.path.hasSuffix("/workouts") == true {
                    return (200, Data(Fixtures.workoutInProgress.utf8))
                }
                if request.url?.path.hasSuffix("/today") == true {
                    return (200, drainTodayPayload(activeWorkout: Fixtures.workoutInProgress))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }
        _ = try harness.offline.updateState(
            operationId: "op-start", state: .conflict, error: "stale start"
        )
        let newer = newerWorkout()
        _ = try harness.offline.setActiveWorkout(newer)
        harness.host.activeWorkout = newer
        harness.host.planExecutionID = "execution-2"
        harness.host.planIsFromCache = true

        let retried = await harness.coordinator.retryOfflineOperation("op-start")

        XCTAssertTrue(retried)
        XCTAssertTrue(harness.transport.requests.contains {
            $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/workouts") == true
        })
        XCTAssertEqual(harness.host.activeWorkout?.workoutId, "workout-2")
        XCTAssertEqual(harness.offline.capture?.activeWorkout?.workoutId, "workout-2")
        XCTAssertEqual(harness.host.planExecutionID, "execution-2")
        XCTAssertTrue(harness.host.planIsFromCache)
        XCTAssertFalse(harness.offline.pendingOperations.contains {
            $0.operationId == "op-start"
        })
    }

    /// A live workout's queued work is protected, while its plan changes can be discarded.
    func testDiscardOfflineOperationGatesLiveWorkoutWork() async throws {
        let add = addSetOperation()
        let change = executionChangeOperation()
        let harness = try Harness(
            activeWorkout: localSetWorkout(),
            operations: [add, change]
        )
        defer { harness.cleanUp() }

        let refused = await harness.coordinator.discardOfflineOperation(add.operationId)

        XCTAssertFalse(refused)
        XCTAssertTrue(
            harness.offline.syncError?.contains("belongs to the workout on this phone") == true
        )
        XCTAssertEqual(
            harness.offline.pendingOperations.map(\.operationId),
            [add.operationId, change.operationId]
        )

        let discardedChange = await harness.coordinator.discardOfflineOperation(change.operationId)

        XCTAssertTrue(discardedChange)
        XCTAssertEqual(harness.offline.pendingOperations.map(\.operationId), [add.operationId])
        XCTAssertEqual(harness.host.removedLocalExecutionChanges, [change.operationId])

        harness.host.activeWorkout = nil
        let discardedSet = await harness.coordinator.discardOfflineOperation(add.operationId)
        XCTAssertTrue(discardedSet)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
    }

    /// The drain waits for the save lock and a live session before touching the network.
    func testDrainSkipsWhileSavingOrWithoutSession() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [addSetOperation()]
        )
        defer { harness.cleanUp() }
        harness.host.isSaving = true

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(harness.transport.requests.isEmpty)
        XCTAssertEqual(harness.offline.pendingOperations.count, 1)
        harness.host.isSaving = false
        harness.host.session = nil

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(harness.transport.requests.isEmpty)
        XCTAssertEqual(harness.offline.pendingOperations.count, 1)
        harness.host.session = harness.session

        await harness.coordinator.syncOfflineCapture()

        XCTAssertFalse(harness.transport.requests.isEmpty)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
    }

    // MARK: Manual-save recovery (issue #6)

    /// A handler refusing the start with the given status and body, serving Today and
    /// accepting sets and the manual save.
    private func startRefusalHandler(
        status: Int,
        body: String,
        executionStatus: Int = 404
    ) -> (URLRequest) throws -> (Int, Data) {
        { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path.hasSuffix("/workouts") {
                return (status, Data(body.utf8))
            }
            if path.hasSuffix("/execution") {
                if executionStatus == 200 {
                    return (200, Data(Self.executionPayload.utf8))
                }
                return (executionStatus, Data(
                    #"{"error":"not found","code":"workout_not_found"}"#.utf8
                ))
            }
            if path.hasSuffix("/today") {
                return (200, drainTodayPayload(activeWorkout: Fixtures.workoutInProgress))
            }
            if path.hasSuffix("/sets") {
                return (200, Data(Fixtures.workoutWithSet.utf8))
            }
            if path.hasSuffix("/manual-recovery") {
                return (200, Data(Fixtures.workoutCompleted.utf8))
            }
            if path.hasSuffix("/complete") {
                return (200, Data(Fixtures.workoutCompleted.utf8))
            }
            return (200, Data("{}".utf8))
        }
    }

    private static let executionPayload = """
    {"workout_id":"workout-1","status":"in_progress",
     "started_at":"2026-11-07T16:00:00+00:00","total_elapsed_s":600,
     "events":[],"sets":[],"rests":[],"exercises":[],
     "summary":{"active_lifting_s":0,"recorded_recovery_s":0,
       "exercise_transition_s":0,"unclassified_s":600,"total_elapsed_s":600},
     "data_quality":{"event_count":0,"sets_with_duration":0,"rests_with_actual":0,
       "rests_without_prescribed":0,"workout_has_end":false}}
    """

    /// Every eligible refusal code persists its status and code, derives the offer, and
    /// gates the group's dependents pristine: no dependent request is sent.
    func testEligibleStartRefusalsOfferAndGateDependents() async throws {
        for code in ManualRecoveryPolicy.eligibleCodes {
            let harness = try Harness(
                activeWorkout: workout(),
                operations: [startOperation(), addSetOperation(), completeOperation()],
                handler: startRefusalHandler(
                    status: 410,
                    body: "{\"error\":\"refused\",\"code\":\"\(code)\"}"
                )
            )
            defer { harness.cleanUp() }

            await harness.coordinator.syncOfflineCapture()

            let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
            XCTAssertEqual(stored.state, .conflict, code)
            XCTAssertEqual(stored.lastErrorStatus, 410, code)
            XCTAssertEqual(stored.lastErrorCode, code)
            XCTAssertEqual(harness.coordinator.manualSaveOffer?.refusalCode, code)
            XCTAssertNil(harness.host.recoveryIssue, code)
            let dependents = harness.offline.pendingOperations.dropFirst()
            XCTAssertTrue(
                dependents.allSatisfy { $0.state == .pending && $0.attemptedAt == nil },
                code
            )
            XCTAssertFalse(
                harness.transport.requests.contains {
                    $0.url?.path.hasSuffix("/sets") == true
                        || $0.url?.path.hasSuffix("/complete") == true
                },
                code
            )
            // A second pass still gates them; nothing is sent until the athlete decides.
            await harness.coordinator.syncOfflineCapture()
            XCTAssertFalse(
                harness.transport.requests.contains {
                    $0.url?.path.hasSuffix("/sets") == true
                },
                code
            )
        }
    }

    /// An ineligible definitive refusal preserves the conflict with its code, offers
    /// nothing, and does not gate the dependents.
    func testIneligibleStartRefusalOffersNothing() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(
                status: 409,
                body: #"{"error":"active","code":"workout_active"}"#
            )
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastErrorStatus, 409)
        XCTAssertEqual(stored.lastErrorCode, "workout_active")
        XCTAssertNil(harness.coordinator.manualSaveOffer)

        await harness.coordinator.syncOfflineCapture()
        XCTAssertTrue(
            harness.transport.requests.contains {
                $0.url?.path.hasSuffix("/sets") == true
            }
        )
    }

    /// A 408/429 refusal keeps the start pending with its status and code, and never offers.
    func testRetryableStartRefusalsKeepStartPending() async throws {
        let cases: [(Int, String)] = [
            (408, #"{"error":"timeout","code":"request_timeout"}"#),
            (429, #"{"error":"slow down","code":"rate_limited"}"#),
        ]
        for (status, body) in cases {
            let harness = try Harness(
                activeWorkout: workout(),
                operations: [startOperation(), addSetOperation()],
                handler: startRefusalHandler(status: status, body: body)
            )
            defer { harness.cleanUp() }

            await harness.coordinator.syncOfflineCapture()

            let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
            XCTAssertEqual(stored.state, .pending, "\(status)")
            XCTAssertEqual(stored.lastErrorStatus, status)
            XCTAssertNotNil(stored.lastErrorCode, "\(status)")
            XCTAssertNil(harness.coordinator.manualSaveOffer, "\(status)")
        }
    }

    /// A permission refusal (403) keeps the start as a visible conflict with its status and
    /// code and never offers a manual save.
    func testPermissionStartRefusalConflictsWithoutOffer() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(
                status: 403, body: #"{"error":"not phone","code":"not_phone"}"#
            )
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        let stored = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastErrorStatus, 403)
        XCTAssertEqual(stored.lastErrorCode, "not_phone")
        XCTAssertNil(harness.coordinator.manualSaveOffer)
    }

    /// `plan_consumed` naming this execution settles the start; dependents replay
    /// normally and no offer is derived.
    func testConsumedByThisExecutionSettlesStart() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(
                status: 410,
                body: #"{"error":"used","code":"plan_consumed","details":{"workout_id":"workout-1"}}"#
            )
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertNil(harness.coordinator.manualSaveOffer)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        XCTAssertTrue(
            harness.transport.requests.contains {
                $0.url?.path.hasSuffix("/sets") == true
            }
        )
    }

    /// `plan_consumed` naming a different workout offers the manual save and gates the
    /// dependents.
    func testConsumedByOtherWorkoutOffers() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(
                status: 410,
                body: #"{"error":"used","code":"plan_consumed","details":{"workout_id":"workout-2"}}"#
            )
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()

        XCTAssertEqual(
            harness.coordinator.manualSaveOffer?.refusalCode, "plan_consumed"
        )
        XCTAssertEqual(
            harness.offline.pendingOperations.first?.manualRecoveryVerified, true
        )
        XCTAssertFalse(
            harness.transport.requests.contains {
                $0.url?.path.hasSuffix("/sets") == true
            }
        )
    }

    /// `plan_consumed` without details verifies against the execution read: 404 offers,
    /// 200 settles, and an inconclusive answer offers nothing until a later recheck.
    func testConsumedWithoutDetailsVerifies() async throws {
        let body = #"{"error":"used","code":"plan_consumed"}"#

        let notFound = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(status: 410, body: body, executionStatus: 404)
        )
        defer { notFound.cleanUp() }
        await notFound.coordinator.syncOfflineCapture()
        XCTAssertEqual(
            notFound.coordinator.manualSaveOffer?.refusalCode, "plan_consumed"
        )
        XCTAssertFalse(
            notFound.transport.requests.contains {
                $0.url?.path.hasSuffix("/sets") == true
            }
        )

        let exists = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: startRefusalHandler(status: 410, body: body, executionStatus: 200)
        )
        defer { exists.cleanUp() }
        await exists.coordinator.syncOfflineCapture()
        XCTAssertNil(exists.coordinator.manualSaveOffer)
        XCTAssertTrue(exists.offline.pendingOperations.isEmpty)
        XCTAssertTrue(
            exists.transport.requests.contains {
                $0.url?.path.hasSuffix("/sets") == true
            }
        )

        let box = Box()
        let inconclusive = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: { request in
                let path = request.url?.path ?? ""
                if request.httpMethod == "POST", path.hasSuffix("/workouts") {
                    return (410, Data(body.utf8))
                }
                if path.hasSuffix("/execution") {
                    box.setCalls += 1
                    if box.setCalls == 1 {
                        return (500, Data(#"{"error":"boom"}"#.utf8))
                    }
                    return (404, Data(
                        #"{"error":"not found","code":"workout_not_found"}"#.utf8
                    ))
                }
                if path.hasSuffix("/today") {
                    return (200, drainTodayPayload(
                        activeWorkout: Fixtures.workoutInProgress
                    ))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { inconclusive.cleanUp() }
        await inconclusive.coordinator.syncOfflineCapture()
        XCTAssertNil(inconclusive.coordinator.manualSaveOffer)
        XCTAssertEqual(
            inconclusive.offline.pendingOperations.first?.state, .conflict
        )
        // The next pass rechecks and the 404 derives the offer.
        await inconclusive.coordinator.syncOfflineCapture()
        XCTAssertEqual(
            inconclusive.coordinator.manualSaveOffer?.refusalCode, "plan_consumed"
        )
    }

    /// Confirming transforms the group into one pending manual-completion operation
    /// under the deterministic derived id, then the drain sends it with that idempotency
    /// key and the preserved-pairing header; the acknowledgement removes it and refreshes.
    func testConfirmManualSaveTransformsAndDrains() async throws {
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation(), completeOperation()],
            handler: startRefusalHandler(
                status: 410,
                body: #"{"error":"expired","code":"plan_expired"}"#
            )
        )
        defer { harness.cleanUp() }
        harness.host.preservedCapturePairingID = "old-phone-1"

        await harness.coordinator.syncOfflineCapture()
        XCTAssertNotNil(harness.coordinator.manualSaveOffer)
        XCTAssertFalse(
            harness.transport.requests.contains {
                $0.url?.path.hasSuffix("/manual-recovery") == true
            },
            "nothing is sent before confirmation"
        )

        let confirmed = await harness.coordinator.confirmManualSave()
        XCTAssertTrue(confirmed)
        let queued = harness.offline.pendingOperations
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.kind, .manualCompletion)
        XCTAssertEqual(
            queued.first?.operationId,
            ManualRecoveryPolicy.manualOperationId(forStartOperationId: "op-start")
        )
        XCTAssertEqual(queued.first?.state, .pending)
        XCTAssertNil(harness.coordinator.manualSaveOffer)

        await harness.coordinator.syncOfflineCapture()

        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
        let manual = try XCTUnwrap(harness.transport.requests.first {
            $0.url?.path.hasSuffix("/manual-recovery") == true
        })
        XCTAssertEqual(
            manual.value(forHTTPHeaderField: "Idempotency-Key"),
            ManualRecoveryPolicy.manualOperationId(forStartOperationId: "op-start")
        )
        XCTAssertEqual(
            manual.value(forHTTPHeaderField: "X-Preserved-Pairing"), "old-phone-1"
        )
        let sentBody = try XCTUnwrap(manual.httpBody)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: sentBody) as? [String: Any]
        )
        XCTAssertEqual(json["refusal_code"] as? String, "plan_expired")
        XCTAssertEqual(json["execution_id"] as? String, "workout-1")
        XCTAssertEqual((json["sets"] as? [[String: Any]])?.count, 1)
        XCTAssertGreaterThanOrEqual(harness.host.refreshCount, 1)
        XCTAssertGreaterThanOrEqual(harness.host.loadHistoryCount, 1)
    }

    /// A transient manual-save failure keeps the operation pending; a definitive refusal
    /// leaves a visible conflict the ordinary retry can drain.
    func testManualSaveFailureStates() async throws {
        let box = Box()
        let harness = try Harness(
            activeWorkout: workout(),
            operations: [startOperation(), addSetOperation()],
            handler: { request in
                let path = request.url?.path ?? ""
                if request.httpMethod == "POST", path.hasSuffix("/workouts") {
                    return (410, Data(
                        #"{"error":"expired","code":"plan_expired"}"#.utf8
                    ))
                }
                if path.hasSuffix("/manual-recovery") {
                    box.setCalls += 1
                    switch box.setCalls {
                    case 1:
                        return (500, Data(#"{"error":"boom"}"#.utf8))
                    case 2:
                        return (409, Data(
                            #"{"error":"refused","code":"manual_recovery_refused"}"#.utf8
                        ))
                    default:
                        return (200, Data(Fixtures.workoutCompleted.utf8))
                    }
                }
                if path.hasSuffix("/today") {
                    return (200, drainTodayPayload(
                        activeWorkout: Fixtures.workoutInProgress
                    ))
                }
                return (200, Data("{}".utf8))
            }
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()
        // Hold the confirm-scheduled drain until the explicit sync below, so each sync
        // is exactly one manual-save attempt rather than a join plus a follow-up pass.
        harness.host.isSaving = true
        let confirmed = await harness.coordinator.confirmManualSave()
        XCTAssertTrue(confirmed)
        harness.host.isSaving = false
        await harness.coordinator.syncOfflineCapture()
        XCTAssertEqual(harness.offline.pendingOperations.first?.state, .pending)

        await harness.coordinator.syncOfflineCapture()
        let conflicted = try XCTUnwrap(harness.offline.pendingOperations.first)
        XCTAssertEqual(conflicted.state, .conflict)
        XCTAssertEqual(conflicted.lastErrorCode, "manual_recovery_refused")
        XCTAssertEqual(conflicted.lastErrorStatus, 409)

        let retried = await harness.coordinator.retryOfflineOperation(
            conflicted.operationId
        )
        XCTAssertTrue(retried)
        XCTAssertTrue(harness.offline.pendingOperations.isEmpty)
    }

    /// Declining discards exactly the refused group; unrelated queued work is untouched.
    func testDeclineManualSaveDiscardsOnlyTheGroup() async throws {
        let unrelated = OfflineOperation(
            operationId: "op-unrelated",
            workoutId: "workout-2",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_bench_press",
                loadKg: 100,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            )),
            createdAt: Date(),
            localSetId: -9,
            deviceId: "device-1"
        )
        let harness = try Harness(
            operations: [
                startOperation(), addSetOperation(), completeOperation(), unrelated,
            ],
            handler: startRefusalHandler(
                status: 410,
                body: #"{"error":"expired","code":"plan_expired"}"#
            )
        )
        defer { harness.cleanUp() }

        await harness.coordinator.syncOfflineCapture()
        XCTAssertNotNil(harness.coordinator.manualSaveOffer)

        let declined = await harness.coordinator.declineManualSave()
        XCTAssertTrue(declined)
        XCTAssertEqual(
            harness.offline.pendingOperations.map(\.operationId), ["op-unrelated"]
        )
        XCTAssertNil(harness.coordinator.manualSaveOffer)
    }
}
