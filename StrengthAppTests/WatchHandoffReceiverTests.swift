import XCTest
import WatchConnectivity
@testable import StrengthApp
import StrengthCore



// MARK: - Harnesses and waiting

@MainActor
private final class HandoffCoordinatorHarness {
    let defaults: UserDefaults
    let suite: String
    let store: PairedStore
    let server: FaultServerTransport
    let connectivity: FaultWatchConnectivity
    let coordinator: WatchPairingCoordinator

    init(
        server: FaultServerTransport,
        link: PairedWatch? = FaultTestData.watchLink(),
        connectivity: FaultWatchConnectivity? = nil
    ) {
        let connectivity = connectivity ?? FaultWatchConnectivity()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = server.baseURL
        store.serverURL = server.baseURL
        store.watchLink = link
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: server),
            store: store,
            connectivity: connectivity,
            defaults: defaults
        )
        self.suite = suite
        self.defaults = defaults
        self.store = store
        self.server = server
        self.connectivity = connectivity
        self.coordinator = coordinator
        coordinator.start(
            session: IOSSession(
                baseURL: URL(string: server.baseURL)!,
                token: "token-abc",
                deviceID: FaultTestData.phoneDeviceID
            ),
            homeBaseURL: server.baseURL
        )
    }

    func cleanUp() {
        coordinator.stop()
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class HandoffModelHarness {
    let defaults: UserDefaults
    let suite: String
    let settings: UserDefaults
    let settingsSuite: String
    let store: PairedStore
    let captureStore: OfflineCaptureStore
    let captureURL: URL
    let server: FaultServerTransport
    let connectivity: FaultWatchConnectivity
    let model: AppModel

    init(
        server: FaultServerTransport,
        cachedPlan: CachedIssuedPlan? = nil,
        link: PairedWatch = FaultTestData.watchLink(),
        connectivity: FaultWatchConnectivity? = nil
    ) throws {
        let connectivity = connectivity ?? FaultWatchConnectivity()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let settingsSuite = "WatchHandoffReceiverSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = UserDefaults(suiteName: settingsSuite)!
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = server.baseURL
        store.homeServerURL = server.baseURL
        store.serverId = "server-handoff"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = link
        // The app persists its open-exercise session and remembered handoff indexes in the
        // standard defaults; clear leftovers from an earlier test so runs stay independent.
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-\(UUID().uuidString).json")
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        if let cachedPlan {
            _ = try captureStore.setCachedPlan(cachedPlan)
        }
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: store,
            healthKitDefaults: settings,
            offlineStore: captureStore,
            watchConnectivity: connectivity,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        self.suite = suite
        self.defaults = defaults
        self.settingsSuite = settingsSuite
        self.settings = settings
        self.store = store
        self.captureStore = captureStore
        self.captureURL = captureURL
        self.server = server
        self.connectivity = connectivity
        self.model = model
    }

    func launch() async {
        await model.onLaunch()
    }

    func cleanUp() {
        model.watchPairing.stop()
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        UserDefaults.standard.removeObject(forKey: "watch.handoff.addSetIndexes.v1")
        try? FileManager.default.removeItem(at: captureURL)
    }
}

/// Builds a fresh `AppModel` over an existing pairing defaults suite and capture file, as a phone
/// relaunch does. Used by the kill-after-commit and kill-after-receive tests.
@MainActor
private func makeRelaunchModel(
    server: FaultServerTransport,
    harness: HandoffModelHarness,
    connectivity: FaultWatchConnectivity? = nil
) -> AppModel {
    let connectivity = connectivity ?? FaultWatchConnectivity()
    let store = PairedStore(defaults: harness.defaults)
    return AppModel(
        client: IOSAPIClient(transport: server),
        tokens: InMemoryTokenStore(token: "token-abc"),
        store: store,
        healthKitDefaults: harness.settings,
        offlineStore: harness.captureStore,
        watchConnectivity: connectivity,
        phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
    )
}

@MainActor
private func waitForAcks(
    _ connectivity: FaultWatchConnectivity,
    count: Int,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> [WatchHandoffAck] {
    let deadline = Date().addingTimeInterval(timeout)
    while connectivity.acks.count < count && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    let acks = connectivity.acks
    XCTAssertGreaterThanOrEqual(
        acks.count, count, "timed out waiting for \(count) acknowledgement(s)", file: file, line: line
    )
    return acks
}

@MainActor
private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

private func decodeWorkout(_ data: Data) throws -> WorkoutDetail {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(WorkoutDetail.self, from: data)
}

private func decodeAddSet(_ data: Data) throws -> AddSetRequest {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(AddSetRequest.self, from: data)
}

// MARK: - Tests

@MainActor
final class WatchHandoffReceiverTests: XCTestCase {
    // MARK: Capability and existing channel handling

    func testCapabilityIsSentOnActivationWithoutWatchAppInstalled() throws {
        let server = FaultServerTransport()
        let connectivity = FaultWatchConnectivity()
        connectivity.activationState = .notActivated
        let harness = HandoffCoordinatorHarness(server: server, connectivity: connectivity)
        defer { harness.cleanUp() }

        XCTAssertFalse(connectivity.isWatchAppInstalled)
        let capability = try XCTUnwrap(connectivity.capabilities.last)
        XCTAssertTrue(capability.supported)
        XCTAssertEqual(capability.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(
            capability.operations,
            WatchHandoffOperationSupport.names(WatchHandoffOperationSupport.full)
        )
        XCTAssertEqual(
            WatchHandoffOperationSupport.operations(in: capability),
            WatchHandoffOperationSupport.full
        )
        XCTAssertTrue(server.requests.isEmpty, "capability is local and needs no server call")
    }

    func testStatusAndHealthHandlingStillWorksAlongsideHandoff() throws {
        let server = FaultServerTransport()
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var receivedStatus: WatchWorkoutStatus?
        var receivedHealth: WatchHealthUnsaved?
        harness.coordinator.onWatchStatus = { receivedStatus = $0 }
        harness.coordinator.onHealthUnsaved = { receivedHealth = $0 }

        let status = WatchWorkoutStatus(
            workoutId: "workout-1",
            sessionId: "session-1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            build: "abc1234",
            handoffVersion: nil
        )
        harness.connectivity.receiveUserInfo(try XCTUnwrap(status.message))
        XCTAssertEqual(receivedStatus, status)
        XCTAssertEqual(harness.coordinator.watchBuild, "abc1234")
        // A watch that reports no handoff version gets the capability again.
        XCTAssertGreaterThanOrEqual(harness.connectivity.capabilities.count, 2)

        let report = WatchHealthUnsaved(
            workoutID: "workout-1",
            sessionID: "session-1",
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: "HealthKit refused"
        )
        harness.connectivity.receiveUserInfo(try XCTUnwrap(report.message))
        XCTAssertEqual(receivedHealth, report)
    }

    // MARK: Coordinator commit, rejection and file paths

    func testCommittedSetIsAcknowledgedWithItsWorkout() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let operation = FaultTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.operationId, operation.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        let detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.workoutId, "workout-1")
        XCTAssertEqual(detail.sets?.last?.originDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testRevocationDuringABatchStopsTheRemainingOperations() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let first = FaultTestData.addSetOperation(id: "batch-first", setIndex: 2)
        let second = FaultTestData.addSetOperation(id: "batch-second", setIndex: 3)
        server.gateKey = first.operationId

        harness.connectivity.receiveUserInfo(FaultTestData.message([first, second]))
        await waitUntil(timeout: 5) { server.gatedRequestArrived }
        XCTAssertTrue(server.gatedRequestArrived, "the first operation is in flight")

        await harness.coordinator.revoke()
        await server.gateRelease.openGate()
        await waitUntil(timeout: 5) { server.committedKeys == [first.operationId] }
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(harness.coordinator.phase, .revoked)
        XCTAssertEqual(server.committedKeys, [first.operationId])
        XCTAssertTrue(harness.connectivity.acks.isEmpty)
    }

    func testFileDeliveredEnvelopeIsProcessedInOrder() async throws {
        let server = FaultServerTransport()
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let start = FaultTestData.startOperation(workoutId: "workout-2")
        let set = FaultTestData.addSetOperation(workoutId: "workout-2", setIndex: 1)
        let file = try FaultTestData.file([start, set])
        defer { try? FileManager.default.removeItem(at: file.url) }

        harness.connectivity.receiveFile(file.url, metadata: file.metadata)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.operationId), [start.operationId, set.operationId])
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertNotNil(acks[0].result)
        XCTAssertNotNil(acks[1].result)
        XCTAssertEqual(server.committedKeys, [start.operationId, set.operationId])
    }

    func testStaleRevokedAndMissingSenderEnvelopesAreDropped() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var holdCalls = 0
        harness.coordinator.holdHandoffOperation = { _, _, _ in
            holdCalls += 1
            return .declined
        }
        let operation = FaultTestData.addSetOperation()
        let newOperations = [
            FaultTestData.updateSetOperation(),
            FaultTestData.removeSetOperation(),
            FaultTestData.abandonOperation(),
        ]

        harness.connectivity.receiveUserInfo(
            FaultTestData.message([operation], deviceID: "watch-stale")
        )
        harness.connectivity.receiveUserInfo(
            FaultTestData.message([operation], deviceID: nil)
        )
        harness.connectivity.receiveUserInfo(
            FaultTestData.message(newOperations, deviceID: "watch-stale")
        )
        harness.connectivity.receiveUserInfo(
            FaultTestData.message(newOperations, deviceID: nil)
        )
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(harness.connectivity.acks.isEmpty)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(holdCalls, 0)

        let revokedServer = FaultServerTransport()
        let revoked = HandoffCoordinatorHarness(
            server: revokedServer, link: FaultTestData.watchLink(revoked: true)
        )
        defer { revoked.cleanUp() }
        revoked.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        revoked.connectivity.receiveUserInfo(FaultTestData.message(newOperations))
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(revoked.connectivity.acks.isEmpty)
        XCTAssertTrue(revokedServer.requests.isEmpty)
    }

    func testADefinitive4xxRejectionIsNotHeldAndCarriesCodeAndMessage() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 409,
            body: Data(#"{"error":"The reconciliation window has closed.","code":"reconciliation_window_closed"}"#.utf8)
        )
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        var holdCalls = 0
        harness.coordinator.holdHandoffOperation = { _, _, _ in
            holdCalls += 1
            return .declined
        }
        let operation = FaultTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "reconciliation_window_closed")
        XCTAssertTrue(ack.errorMessage?.contains("reconciliation window") == true)
        XCTAssertNil(ack.held)
        XCTAssertEqual(holdCalls, 0, "a deterministic refusal is never held")
        XCTAssertTrue(server.committed.isEmpty)
    }

    // MARK: AppModel: hold, provenance, recovery and duplicates

    func testHeldWatchSetKeepsOriginalProvenanceAndReplaysOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.workoutId, "workout-1")
        XCTAssertEqual(queued.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 9)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertEqual(queued.createdAt.timeIntervalSince1970, FaultTestData.clock.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(
            queued.createdAtLocal?.timeIntervalSince1970 ?? 0,
            FaultTestData.clock.addingTimeInterval(-2).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(queued.localSetId, -1, "the phone mints its own negative id")
        guard case .addSet(let queuedBody) = queued.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(queuedBody.originDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(queuedBody.performedAt, "2026-11-07T16:05:00.000Z")
        XCTAssertEqual(
            harness.model.activeWorkout?.sets?.last?.setId, -1,
            "the optimistic phone row uses the phone-local id"
        )
        XCTAssertEqual(
            harness.model.activeWorkout?.sets?.last?.originDeviceId,
            FaultTestData.watchDeviceID
        )
        XCTAssertTrue(server.committed.isEmpty, "nothing was committed while the server was unavailable")

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: operation.operationId)?.originDeviceId,
            FaultTestData.watchDeviceID
        )
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testRevocationQuarantinesHeldWatchWorkAndStopsReplay() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.addSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(acks.first?.status, .accepted)
        XCTAssertEqual(harness.model.pendingOfflineOperations.first?.state, .pending)

        harness.connectivity.receiveApplicationContext(WatchAcknowledgement(
            ackEpoch: 1,
            configVersion: 1,
            deviceID: FaultTestData.watchDeviceID,
            status: .revoked
        ).dictionary)

        XCTAssertEqual(harness.model.watchPairing.phase, .revoked)
        let quarantined = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(quarantined.state, .conflict)
        XCTAssertEqual(quarantined.lastErrorStatus, 403)
        XCTAssertEqual(quarantined.lastErrorCode, "watch_revoked")
        XCTAssertTrue(harness.model.hasPendingOfflineCapture)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        XCTAssertTrue(server.committedKeys.isEmpty, "quarantined watch work is never replayed")
        XCTAssertEqual(harness.model.pendingOfflineOperations.first?.state, .conflict)
    }

    func testWatchStartSetsAndFinishReplayInOrder() async throws {
        let server = FaultServerTransport()
        let harness = try HandoffModelHarness(server: server, cachedPlan: FaultTestData.cachedPlan())
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let start = FaultTestData.startOperation(workoutId: "workout-1")
        let first = FaultTestData.addSetOperation(setIndex: 1, deviceSeq: 2)
        let second = FaultTestData.addSetOperation(setIndex: 2, deviceSeq: 3)
        let finish = FaultTestData.finishOperation(deviceSeq: 4)

        for operation in [start, first, second, finish] {
            harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
            _ = await waitForAcks(harness.connectivity, count: harness.connectivity.acks.count + 1)
        }
        let acks = harness.connectivity.acks
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted, .accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true, true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [start.operationId, first.operationId, second.operationId, finish.operationId]
        )
        XCTAssertEqual(harness.model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(harness.model.activeWorkout?.ownerDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.map(\.setId), [-1, -2])
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [start.operationId, first.operationId, second.operationId, finish.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts",
                "/api/ios/v1/workouts/workout-1/sets",
                "/api/ios/v1/workouts/workout-1/sets",
                "/api/ios/v1/workouts/workout-1/complete",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testWatchStartWithoutAPlanIsHeldAndReplayed() async throws {
        let server = FaultServerTransport()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        XCTAssertNil(harness.model.activeWorkout)
        server.offlinePosts = true
        let start = FaultTestData.startOperation(workoutId: "workout-3")
        let set = FaultTestData.addSetOperation(workoutId: "workout-3", setIndex: 1)
        let finish = FaultTestData.finishOperation(workoutId: "workout-3")

        for operation in [start, set, finish] {
            harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
            _ = await waitForAcks(harness.connectivity, count: harness.connectivity.acks.count + 1)
        }
        XCTAssertNil(harness.model.activeWorkout, "no plan means no optimistic workout")
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [start.operationId, set.operationId, finish.operationId]
        )
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.kind), [.start, .addSet, .completeWorkout])

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [start.operationId, set.operationId, finish.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts",
                "/api/ios/v1/workouts/workout-3/sets",
                "/api/ios/v1/workouts/workout-3/complete",
            ]
        )
    }

    func testPhoneQueuedSetCommitsBeforeAHeldWatchSet() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-set-1"
        )
        XCTAssertTrue(phoneSaved)
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.operationId), ["phone-set-1"])

        let watchSet = FaultTestData.addSetOperation(setIndex: 2)
        harness.connectivity.receiveUserInfo(FaultTestData.message([watchSet]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-set-1", watchSet.operationId]
        )

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, ["phone-set-1", watchSet.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: watchSet.operationId)?.originDeviceId,
            FaultTestData.watchDeviceID
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: "phone-set-1")?.originDeviceId,
            "device-1"
        )
    }

    func testDuplicateWatchDeliveryIsAppliedOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testLostAckResendIsAbsorbedByTheServerReceipt() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        // The watch never saw that acknowledgement; it resends the same operation.
        harness.connectivity.clearMessages()
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertNotNil(ack.result)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "the receipt absorbed the resend")
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 1)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testPhoneKilledAfterCommitBeforeAckStillCommitsOnce() async throws {
        // One set already at index 1 makes the watch's index-1 set collide, exercising the phone's
        // remembered merge index across a relaunch so the resent body still matches the receipt.
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        let firstAcks = await waitForAcks(harness.connectivity, count: 1)
        let firstAck = try XCTUnwrap(firstAcks.first)
        XCTAssertEqual(firstAck.status, .accepted)
        let firstDetail = try decodeWorkout(try XCTUnwrap(firstAck.result))
        XCTAssertEqual(firstDetail.sets?.last?.setIndex, 2, "the colliding index was merged")
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)

        // The phone dies before that acknowledgement reaches the watch. A fresh model over the
        // same capture file and pairing sees the watch resend the same operation.
        let relaunchedConnectivity = FaultWatchConnectivity()
        let relaunched = makeRelaunchModel(
            server: server, harness: harness, connectivity: relaunchedConnectivity
        )
        await relaunched.onLaunch()
        relaunchedConnectivity.receiveUserInfo(message)
        let relaunchedAcks = await waitForAcks(relaunchedConnectivity, count: 1)
        let ack = try XCTUnwrap(relaunchedAcks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "one committed operation")
        XCTAssertEqual(relaunched.activeWorkout?.sets?.count, 2)
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        relaunched.watchPairing.stop()
    }

    func testPhoneKilledAfterReceiveBeforeCommitReplaysOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let heldAcks = await waitForAcks(harness.connectivity, count: 1)
        let heldAck = try XCTUnwrap(heldAcks.first)
        XCTAssertEqual(heldAck.status, .accepted)
        XCTAssertEqual(heldAck.held, true)
        XCTAssertEqual(harness.model.pendingOfflineOperations.map(\.operationId), [operation.operationId])
        // Let the hold-triggered offline replay attempt settle before the phone dies and the server
        // recovers, so the relaunch is what commits the operation.
        try? await Task.sleep(nanoseconds: 120_000_000)

        server.offlinePosts = false
        let relaunched = makeRelaunchModel(server: server, harness: harness)
        await relaunched.onLaunch()
        await waitUntil { relaunched.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertTrue(relaunched.pendingOfflineOperations.isEmpty)
        relaunched.watchPairing.stop()
    }

    func testHeldOperationAcceptedDuringInFlightSyncIsDrainedByFollowUp() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-sync"
        )
        XCTAssertTrue(phoneSaved)
        server.offline = false
        server.gateKey = "phone-sync"
        let syncTask = Task { await harness.model.syncOfflineCapture() }
        await waitUntil { server.gatedRequestArrived }
        XCTAssertTrue(server.gatedRequestArrived, "the phone's own set is in flight")

        let watchSet = FaultTestData.addSetOperation(setIndex: 2)
        harness.connectivity.receiveUserInfo(FaultTestData.message([watchSet]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-sync", watchSet.operationId]
        )

        await server.gateRelease.openGate()
        await syncTask.value
        // No explicit second sync: the follow-up pass requested while the first was in flight must
        // drain the watch operation.
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, ["phone-sync", watchSet.operationId])
    }

    func testDefinitiveRejectionLeavesNoOutboxEntry() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 409,
            body: Data(#"{"error":"This set was removed.","code":"late_event_rejected"}"#.utf8)
        )
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .rejected)
        XCTAssertEqual(ack.errorCode, "late_event_rejected")
        XCTAssertTrue(ack.errorMessage?.contains("removed") == true)
        XCTAssertNil(ack.held)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(server.committed.isEmpty)
    }

    func testWatchFormAndTelemetryKeepOriginalOperationData() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let events = FaultTestData.eventsOperation()
        let form = FaultTestData.formOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([events, form]))
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        let queued = harness.model.pendingOfflineOperations
        XCTAssertEqual(queued.map(\.operationId), [events.operationId, form.operationId])
        guard case .executionEvents(let queuedEvents) = queued[0].body else {
            return XCTFail("expected execution events")
        }
        XCTAssertEqual(queuedEvents.map(\.eventId), ["event-1"])
        XCTAssertEqual(queuedEvents.first?.occurredAt, "2026-11-07T16:05:05.000Z")
        XCTAssertEqual(queued[1].localFormId, -1, "the phone mints its own negative form id")
        XCTAssertEqual(harness.model.activeWorkout?.formRating(for: "competition_squat")?.rating, 4)
        XCTAssertEqual(harness.model.formRating(forExerciseId: "competition_squat")?.source, .watch)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [events.operationId, form.operationId])
    }

    func testHeldWatchSetCompletionCarriesTheCommittedServerSetId() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let addSet = FaultTestData.addSetOperation(id: "watch-set-1", setIndex: 1)
        let events = linkedEventsOperation(addSetID: addSet.operationId)

        harness.connectivity.receiveUserInfo(FaultTestData.message([addSet, events]))
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }

        let body = try XCTUnwrap(server.body(forKey: events.operationId))
        let sent = try XCTUnwrap(
            WatchHandoffCoding.decodeSnakeCase(ExecutionEventsRequest.self, from: body)
        )
        XCTAssertEqual(sent.events.first?.setId, 1)
        XCTAssertEqual(sent.events.first?.localSetId, addSet.operationId)
    }

    func testDirectWatchSetCompletionCarriesTheCommittedServerSetId() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let addSet = FaultTestData.addSetOperation(id: "watch-set-direct", setIndex: 1)
        let events = linkedEventsOperation(addSetID: addSet.operationId)

        harness.connectivity.receiveUserInfo(FaultTestData.message([addSet, events]))
        _ = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(server.committedKeys, [addSet.operationId, events.operationId])

        let body = try XCTUnwrap(server.body(forKey: events.operationId))
        let sent = try XCTUnwrap(
            WatchHandoffCoding.decodeSnakeCase(ExecutionEventsRequest.self, from: body)
        )
        XCTAssertEqual(sent.events.first?.setId, 1)
        XCTAssertEqual(sent.events.first?.localSetId, addSet.operationId)
    }

    func testDuplicateWithinOneEnvelopeIsProcessedOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = HandoffCoordinatorHarness(server: server)
        defer { harness.cleanUp() }
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation, operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(acks.map(\.operationId), [operation.operationId])
        XCTAssertEqual(harness.connectivity.acks.count, 1)
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testDuplicateDeliveryWhileHeldIsStoredOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        let firstAcks = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(firstAcks.first?.status, .accepted)
        XCTAssertEqual(firstAcks.first?.held, true)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
    }

    func testA5xxHoldsTheWatchSetAndAcksAcceptedHeld() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        server.forcedPostResponse = (
            pathContains: "/sets",
            status: 503,
            body: Data(#"{"error":"the server is unavailable"}"#.utf8)
        )
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        XCTAssertEqual(acks.first?.status, .accepted)
        XCTAssertEqual(acks.first?.held, true)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertTrue(server.committed.isEmpty)
    }
    // MARK: Replay-time add-set renumbering

    func testColdBackgroundInboxCollisionIsRenumberedOnReplay() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            FaultServerTransport.decodeWorkout(Fixtures.workoutWithSet)
        )
        let inboxConnectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        inbox.handleUserInfo(FaultTestData.message([operation]))
        let heldAck = try XCTUnwrap(inboxConnectivity.acks.first)
        XCTAssertEqual(heldAck.status, .accepted)
        XCTAssertEqual(heldAck.held, true)
        let stored = try XCTUnwrap(harness.captureStore.load().operations.first)
        guard case .addSet(let storedBody) = stored.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(storedBody.setIndex, 1, "the inbox keeps the watch's raw index")

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedSetRequest(forKey: operation.operationId)?.setIndex, 2,
            "the replay merged the colliding index before the first send"
        )
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testRenumberedReplayAcceptsDuplicateHandoffResend() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            FaultServerTransport.decodeWorkout(Fixtures.workoutWithSet)
        )
        let inboxConnectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let operation = FaultTestData.addSetOperation(setIndex: 1)
        let message = FaultTestData.message([operation])
        inbox.handleUserInfo(message)
        XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(server.committedSetRequest(forKey: operation.operationId)?.setIndex, 2)

        // The watch resends the same operation after a lost acknowledgement. The remembered
        // renumbered index must make the body identical to the committed receipt.
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        XCTAssertNotNil(ack.result)
        XCTAssertEqual(server.committedKeys, [operation.operationId], "the receipt absorbed the resend")
        XCTAssertEqual(server.receipts.count, 1)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
    }

    func testQueuedPhoneSetAndInboxSetSharingAnIndexBothCommit() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutInProgress)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let inboxConnectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let watchSet = FaultTestData.addSetOperation(setIndex: 1)
        inbox.handleUserInfo(FaultTestData.message([watchSet]))
        XCTAssertEqual(inboxConnectivity.acks.first?.held, true)

        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-replay-collision"
        )
        XCTAssertTrue(phoneSaved)
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [watchSet.operationId, "phone-replay-collision"]
        )

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [watchSet.operationId, "phone-replay-collision"]
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: watchSet.operationId)?.setIndex, 2,
            "the watch set moves past the phone set already in its optimistic view"
        )
        XCTAssertEqual(
            server.committedSetRequest(forKey: "phone-replay-collision")?.setIndex, 1,
            "the phone set keeps the free index"
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.count, 2)
    }
    // MARK: Background inbox

    func testBackgroundInboxStoresAcksAndRelaunchReplaysOnce() async throws {
        let server = FaultServerTransport()
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let settingsSuite = "WatchHandoffReceiverSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = UserDefaults(suiteName: settingsSuite)!
        defaults.removePersistentDomain(forName: suite)
        settings.removePersistentDomain(forName: settingsSuite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = server.baseURL
        store.homeServerURL = server.baseURL
        store.serverId = "server-handoff"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = FaultTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        defer {
            defaults.removePersistentDomain(forName: suite)
            settings.removePersistentDomain(forName: settingsSuite)
            try? FileManager.default.removeItem(at: captureURL)
        }
        let operation = FaultTestData.addSetOperation(setIndex: 1)

        inbox.handleUserInfo(FaultTestData.message([operation]))
        let ack = try XCTUnwrap(connectivity.acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertEqual(connectivity.acks.count, 1)
        let stored = try XCTUnwrap(captureStore.load().operations.first)
        XCTAssertEqual(stored.operationId, operation.operationId)
        XCTAssertEqual(stored.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(stored.localSetId, -1)
        guard case .addSet(let storedBody) = stored.body else {
            return XCTFail("expected a queued add-set")
        }
        XCTAssertEqual(storedBody.originDeviceId, FaultTestData.watchDeviceID)

        // A fresh AppModel over the same stores drains the inbox-written outbox once.
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: PairedStore(defaults: defaults),
            healthKitDefaults: settings,
            offlineStore: captureStore,
            watchConnectivity: FaultWatchConnectivity(),
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        await model.onLaunch()
        await waitUntil { model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        model.watchPairing.stop()
    }

    func testBackgroundInboxDuplicateDeliveryIsStoredOnce() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = FaultTestData.baseURL
        store.watchLink = FaultTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = FaultTestData.addSetOperation()
        let message = FaultTestData.message([operation])

        inbox.handleUserInfo(message)
        inbox.handleUserInfo(message)
        XCTAssertEqual(try captureStore.load().operations.count, 1)
        let acks = connectivity.acks
        XCTAssertEqual(acks.count, 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
    }

    func testBackgroundInboxFileDeliveryIsStored() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = FaultTestData.baseURL
        store.watchLink = FaultTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = FaultTestData.addSetOperation()
        let file = try FaultTestData.file([operation])
        defer { try? FileManager.default.removeItem(at: file.url) }

        inbox.handleFile(file.url, metadata: file.metadata)
        XCTAssertEqual(try captureStore.load().operations.map(\.operationId), [operation.operationId])
        XCTAssertEqual(connectivity.acks.count, 1)
        XCTAssertEqual(connectivity.acks.first?.status, .accepted)
        XCTAssertEqual(connectivity.acks.first?.held, true)
    }

    func testBackgroundInboxStorageFailureReturnsRetryNeverAccepted() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = FaultTestData.baseURL
        store.watchLink = FaultTestData.watchLink()
        let blockedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-blocked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: blockedURL) }
        let captureStore = OfflineCaptureStore(fileURL: blockedURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operations = [
            FaultTestData.addSetOperation(setIndex: 1),
            FaultTestData.addSetOperation(setIndex: 2),
        ]

        inbox.handleUserInfo(FaultTestData.message(operations))
        let acks = connectivity.acks
        XCTAssertEqual(acks.map(\.operationId), operations.map(\.operationId))
        XCTAssertEqual(acks.map(\.status), [.retry, .retry])
        XCTAssertFalse(acks.contains { $0.status == .accepted })
    }

    func testBackgroundInboxDropsStaleRevokedAndMissingSenders() throws {
        let suite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairedStore(defaults: defaults)
        store.homeServerURL = FaultTestData.baseURL
        store.watchLink = FaultTestData.watchLink()
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: captureURL) }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: store, captureStore: captureStore, connectivity: connectivity
        )
        let operation = FaultTestData.addSetOperation()
        let newOperations = [
            FaultTestData.updateSetOperation(),
            FaultTestData.removeSetOperation(),
            FaultTestData.abandonOperation(),
        ]

        inbox.handleUserInfo(FaultTestData.message([operation], deviceID: "watch-stale"))
        inbox.handleUserInfo(FaultTestData.message([operation], deviceID: nil))
        inbox.handleUserInfo(FaultTestData.message(newOperations, deviceID: "watch-stale"))
        inbox.handleUserInfo(FaultTestData.message(newOperations, deviceID: nil))
        XCTAssertTrue(connectivity.acks.isEmpty)
        XCTAssertTrue(try captureStore.load().operations.isEmpty)

        let revokedDefaultsSuite = "WatchHandoffReceiverTests-\(UUID().uuidString)"
        let revokedDefaults = UserDefaults(suiteName: revokedDefaultsSuite)!
        revokedDefaults.removePersistentDomain(forName: revokedDefaultsSuite)
        defer { revokedDefaults.removePersistentDomain(forName: revokedDefaultsSuite) }
        let revokedStore = PairedStore(defaults: revokedDefaults)
        revokedStore.homeServerURL = FaultTestData.baseURL
        revokedStore.watchLink = FaultTestData.watchLink(revoked: true)
        let revokedConnectivity = FaultWatchConnectivity()
        let revokedInbox = WatchHandoffInbox(
            store: revokedStore, captureStore: captureStore, connectivity: revokedConnectivity
        )
        revokedInbox.handleUserInfo(FaultTestData.message([operation]))
        revokedInbox.handleUserInfo(FaultTestData.message(newOperations))
        XCTAssertTrue(revokedConnectivity.acks.isEmpty)
        XCTAssertTrue(try captureStore.load().operations.isEmpty)
    }

    // MARK: Corrections, removals and abandon (WP4, D-R8)

    func testCommittedCorrectionRemovalAndAbandonThroughHandoffCarryResults() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([update]))
        var acks = await waitForAcks(harness.connectivity, count: 1)
        var ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.operationId, update.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        var detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.sets?.first?.loadKg, 155)
        XCTAssertEqual(detail.sets?.first?.reps, 5)
        XCTAssertEqual(detail.sets?.first?.rir, 1)
        XCTAssertEqual(detail.sets?.first?.velocity, 0.7)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(server.committedKeys, [update.operationId])
        XCTAssertEqual(
            server.committedUpdateSetRequest(forKey: update.operationId)?.setId, 1
        )

        harness.connectivity.receiveUserInfo(FaultTestData.message([removal]))
        acks = await waitForAcks(harness.connectivity, count: 2)
        ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, removal.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertTrue((detail.sets ?? []).isEmpty)
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertEqual(server.committedKeys, [update.operationId, removal.operationId])
        XCTAssertEqual(
            server.committedRemoveSetRequest(forKey: removal.operationId)?.setId, 1
        )

        harness.connectivity.receiveUserInfo(FaultTestData.message([abandon]))
        acks = await waitForAcks(harness.connectivity, count: 3)
        ack = try XCTUnwrap(acks.last)
        XCTAssertEqual(ack.operationId, abandon.operationId)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, false)
        detail = try decodeWorkout(try XCTUnwrap(ack.result))
        XCTAssertEqual(detail.status, "abandoned")
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts/workout-1/update-set",
                "/api/ios/v1/workouts/workout-1/remove-set",
                "/api/ios/v1/workouts/workout-1/abandon",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        await waitUntil { harness.model.today?.activeWorkout == nil }
    }

    func testHeldWatchCorrectionKeepsProvenanceAndReplaysOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.updateSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.kind, .updateSet)
        XCTAssertEqual(queued.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 10)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertEqual(
            queued.createdAt.timeIntervalSince1970,
            FaultTestData.clock.addingTimeInterval(300).timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(
            queued.createdAtLocal?.timeIntervalSince1970 ?? 0,
            FaultTestData.clock.addingTimeInterval(298).timeIntervalSince1970,
            accuracy: 0.001
        )
        guard case .updateSet(let queuedBody) = queued.body else {
            return XCTFail("expected a queued correction")
        }
        XCTAssertEqual(queuedBody.setId, 1)
        XCTAssertEqual(queuedBody.loadKg, 155)
        XCTAssertEqual(queuedBody.reps, 5)
        XCTAssertEqual(queuedBody.rir, 1)
        XCTAssertEqual(queuedBody.velocityMps, 0.7)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.reps, 5)
        XCTAssertTrue(harness.model.pendingSetCorrections.contains(1))
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedUpdateSetRequest(forKey: operation.operationId)?.loadKg, 155
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertFalse(harness.model.pendingSetCorrections.contains(1))
    }

    func testHeldWatchRemovalReplaysAndPushesRemovedSetId() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let connectivity = FaultWatchConnectivity()
        connectivity.isWatchAppInstalled = true
        let harness = try HandoffModelHarness(server: server, connectivity: connectivity)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.removeSetOperation()

        harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
        let acks = await waitForAcks(harness.connectivity, count: 1)
        let ack = try XCTUnwrap(acks.first)
        XCTAssertEqual(ack.status, .accepted)
        XCTAssertEqual(ack.held, true)
        XCTAssertNil(ack.result)

        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.operationId, operation.operationId)
        XCTAssertEqual(queued.kind, .removeSet)
        XCTAssertEqual(queued.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(queued.deviceSeq, 11)
        XCTAssertEqual(queued.clockOffsetSeconds, 30)
        XCTAssertEqual(queued.planWatermark, 2)
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertNil(
            harness.model.offlineCapture?.removedServerSetIds,
            "an uncommitted removal must not tell the watch to drop the row"
        )
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(server.committedKeys, [operation.operationId])
        XCTAssertEqual(
            server.committedRemoveSetRequest(forKey: operation.operationId)?.setId, 1
        )
        XCTAssertTrue((harness.model.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertEqual(harness.model.offlineCapture?.removedServerSetIds, [1])
        let pushed = harness.connectivity.userInfos
            .compactMap { $0["execution"] as? String }
            .compactMap(RemoteExecutionPayload.decode)
            .last { $0.removedSetIds?.contains(1) == true }
        XCTAssertNotNil(pushed, "the acknowledged removal must reach the watch")
    }

    func testHeldUpdateRemovalAndAbandonKeepOrderAndReplayOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()

        for (index, operation) in [update, removal, abandon].enumerated() {
            harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
            let acks = await waitForAcks(harness.connectivity, count: index + 1)
            XCTAssertEqual(acks[index].operationId, operation.operationId)
            XCTAssertEqual(acks[index].status, .accepted)
            XCTAssertEqual(acks[index].held, true)
            XCTAssertNil(acks[index].result)
        }

        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.kind),
            [.updateSet, .removeSet, .abandon]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        XCTAssertTrue(server.committed.isEmpty)

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(
            server.committed.map(\.path),
            [
                "/api/ios/v1/workouts/workout-1/update-set",
                "/api/ios/v1/workouts/workout-1/remove-set",
                "/api/ios/v1/workouts/workout-1/abandon",
            ]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
    }

    func testPhoneQueuedWorkCommitsBeforeWatchCorrectionRemovalAndAbandon() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offline = true
        _ = await harness.model.refresh()
        let phoneSaved = await harness.model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 5,
                rir: 2,
                velocityMps: nil,
                setIndex: 2,
                planItemIndex: 0
            ),
            idempotencyKey: "phone-set-1"
        )
        XCTAssertTrue(phoneSaved)
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()

        for operation in [update, removal, abandon] {
            harness.connectivity.receiveUserInfo(FaultTestData.message([operation]))
            let acks = await waitForAcks(
                harness.connectivity, count: harness.connectivity.acks.count + 1
            )
            XCTAssertEqual(acks.last?.operationId, operation.operationId)
            XCTAssertEqual(acks.last?.status, .accepted)
            XCTAssertEqual(acks.last?.held, true)
        }
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            ["phone-set-1", update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertTrue(server.committed.isEmpty)

        server.offline = false
        await harness.model.syncOfflineCapture()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            ["phone-set-1", update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testDuplicateAndLostAckResendsForUpdateRemovalAndAbandonAreAbsorbed() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()
        let messages = [
            (update, FaultTestData.message([update])),
            (removal, FaultTestData.message([removal])),
            (abandon, FaultTestData.message([abandon])),
        ]

        for (operation, message) in messages {
            harness.connectivity.receiveUserInfo(message)
            var acks = await waitForAcks(harness.connectivity, count: 1)
            XCTAssertEqual(acks.first?.status, .accepted)
            XCTAssertEqual(acks.first?.held, false)
            XCTAssertNotNil(acks.first?.result)
            // The watch never saw that acknowledgement and resends the same operation.
            harness.connectivity.clearMessages()
            harness.connectivity.receiveUserInfo(message)
            acks = await waitForAcks(harness.connectivity, count: 1)
            let ack = try XCTUnwrap(acks.first)
            XCTAssertEqual(ack.operationId, operation.operationId)
            XCTAssertEqual(ack.status, .accepted)
            XCTAssertEqual(ack.held, false)
            XCTAssertNotNil(ack.result)
            harness.connectivity.clearMessages()
        }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertEqual(server.receipts.count, 3)
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        await waitUntil { harness.model.today?.activeWorkout == nil }
    }

    func testDuplicateHeldUpdateIsStoredOnce() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let operation = FaultTestData.updateSetOperation()
        let message = FaultTestData.message([operation])

        harness.connectivity.receiveUserInfo(message)
        _ = await waitForAcks(harness.connectivity, count: 1)
        harness.connectivity.receiveUserInfo(message)
        let acks = await waitForAcks(harness.connectivity, count: 2)
        XCTAssertEqual(acks.map(\.status), [.accepted, .accepted])
        XCTAssertEqual(acks.map(\.held), [true, true])
        XCTAssertEqual(
            harness.model.pendingOfflineOperations.map(\.operationId),
            [operation.operationId]
        )
        XCTAssertEqual(harness.model.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertTrue(server.committed.isEmpty)
    }

    func testAbandonWithNoActiveWorkoutSettlesWithoutSending() async throws {
        let server = FaultServerTransport()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let inboxConnectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: inboxConnectivity
        )
        let abandon = FaultTestData.abandonOperation()
        inbox.handleUserInfo(FaultTestData.message([abandon]))
        XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)
        XCTAssertEqual(inboxConnectivity.acks.first?.held, true)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(harness.model.activeWorkout)
        XCTAssertNil(harness.model.offlineSyncError)
        XCTAssertNil(try harness.captureStore.load().activeWorkout)
        XCTAssertTrue(
            server.postPaths.isEmpty,
            "the pre-check settled the abandon without sending it"
        )
    }

    func testAbandonReplaySettlesWhenServerSaysNotActiveOrNotFound() async throws {
        let cases = [
            (code: "workout_not_active", status: 409),
            (code: "workout_not_found", status: 404),
        ]
        for testCase in cases {
            let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
            let harness = try HandoffModelHarness(server: server)
            defer { harness.cleanUp() }
            let inboxConnectivity = FaultWatchConnectivity()
            let inbox = WatchHandoffInbox(
                store: harness.store,
                captureStore: harness.captureStore,
                connectivity: inboxConnectivity
            )
            let abandon = FaultTestData.abandonOperation()
            inbox.handleUserInfo(FaultTestData.message([abandon]))
            XCTAssertEqual(inboxConnectivity.acks.first?.status, .accepted)
            server.forcedPostResponse = (
                pathContains: "/abandon",
                status: testCase.status,
                body: Data(
                    #"{"error":"ended","code":"\#(testCase.code)"}"#.utf8
                )
            )
            server.onForcedPostResponse = { [weak server] in
                // The refusal means the session already ended elsewhere: the next read must
                // reflect that rather than advertising the ended workout as active.
                server?.activeWorkout = nil
            }

            await harness.launch()
            await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
            XCTAssertTrue(
                harness.model.pendingOfflineOperations.isEmpty,
                "\(testCase.code) should settle the abandon"
            )
            XCTAssertNil(harness.model.activeWorkout)
            XCTAssertNil(harness.model.offlineSyncError)
            XCTAssertNil(try harness.captureStore.load().activeWorkout)
            XCTAssertTrue(server.committed.isEmpty)
        }
    }

    func testBackgroundInboxAppliesUpdateRemovalAndAbandonOptimistically() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            FaultServerTransport.decodeWorkout(Fixtures.workoutWithSet)
        )
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: connectivity
        )
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()

        inbox.handleUserInfo(FaultTestData.message([update]))
        var capture = try harness.captureStore.load()
        let stored = try XCTUnwrap(capture.operations.last)
        XCTAssertEqual(stored.operationId, update.operationId)
        XCTAssertEqual(stored.kind, .updateSet)
        XCTAssertEqual(stored.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(stored.deviceSeq, 10)
        XCTAssertEqual(capture.activeWorkout?.sets?.first?.loadKg, 155)
        XCTAssertEqual(capture.activeWorkout?.sets?.first?.reps, 5)

        inbox.handleUserInfo(FaultTestData.message([removal]))
        capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId]
        )
        XCTAssertTrue((capture.activeWorkout?.sets ?? []).isEmpty)
        XCTAssertNil(capture.removedServerSetIds)

        inbox.handleUserInfo(FaultTestData.message([abandon]))
        capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(
            capture.activeWorkout,
            "abandon clears the session while keeping earlier queued work"
        )
        XCTAssertNil(capture.removedServerSetIds)
        XCTAssertEqual(connectivity.acks.count, 3)
        XCTAssertEqual(connectivity.acks.map(\.status), [.accepted, .accepted, .accepted])
        XCTAssertEqual(connectivity.acks.map(\.held), [true, true, true])
        XCTAssertTrue(server.committed.isEmpty)

        await harness.launch()
        await waitUntil { harness.model.pendingOfflineOperations.isEmpty }
        XCTAssertEqual(
            server.committedKeys,
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testBackgroundInboxDuplicateUpdateRemovalAndAbandonStoredOnce() throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        _ = try harness.captureStore.setActiveWorkout(
            FaultServerTransport.decodeWorkout(Fixtures.workoutWithSet)
        )
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store,
            captureStore: harness.captureStore,
            connectivity: connectivity
        )
        let update = FaultTestData.updateSetOperation()
        let removal = FaultTestData.removeSetOperation()
        let abandon = FaultTestData.abandonOperation()
        for operation in [update, removal, abandon] {
            let message = FaultTestData.message([operation])
            inbox.handleUserInfo(message)
            inbox.handleUserInfo(message)
        }
        let capture = try harness.captureStore.load()
        XCTAssertEqual(
            capture.operations.map(\.operationId),
            [update.operationId, removal.operationId, abandon.operationId]
        )
        XCTAssertNil(capture.activeWorkout)
        XCTAssertEqual(connectivity.acks.count, 6)
        XCTAssertEqual(
            connectivity.acks.map(\.status),
            Array(repeating: WatchHandoffAckStatus.accepted, count: 6)
        )
        XCTAssertEqual(
            connectivity.acks.map(\.held),
            Array(repeating: true, count: 6)
        )
    }

    func testBackgroundInboxStorageFailureForUpdateRemovalAndAbandonReturnsRetry() throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let blockedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-handoff-blocked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: blockedURL) }
        let blockedStore = OfflineCaptureStore(fileURL: blockedURL)
        let connectivity = FaultWatchConnectivity()
        let inbox = WatchHandoffInbox(
            store: harness.store, captureStore: blockedStore, connectivity: connectivity
        )
        let operations = [
            FaultTestData.updateSetOperation(),
            FaultTestData.removeSetOperation(),
            FaultTestData.abandonOperation(),
        ]

        inbox.handleUserInfo(FaultTestData.message(operations))
        let acks = connectivity.acks
        XCTAssertEqual(acks.map(\.operationId), operations.map(\.operationId))
        XCTAssertEqual(acks.map(\.status), [.retry, .retry, .retry])
        XCTAssertFalse(acks.contains { $0.status == .accepted })
    }

    func testPendingAbandonCannotBeCancelled() async throws {
        let server = FaultServerTransport()
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let abandon = FaultTestData.abandonOperation()
        let entry = try XCTUnwrap(
            abandon.outboxOperation(stampingOriginDeviceId: FaultTestData.watchDeviceID)
        )
        _ = try harness.captureStore.record(entry)
        let model = AppModel(
            client: IOSAPIClient(transport: server),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: PairedStore(defaults: harness.defaults),
            healthKitDefaults: harness.settings,
            offlineStore: harness.captureStore,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )

        let cancelled = await model.cancelOfflineOperation(abandon.operationId)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(
            model.mutationError,
            "The watch already ended this workout. The iPhone must finish discarding it."
        )
        XCTAssertEqual(
            try harness.captureStore.load().operations.map(\.operationId),
            [abandon.operationId]
        )
    }

    func testConflictedAbandonCanBeDiscarded() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        let abandon = FaultTestData.abandonOperation()
        let entry = try XCTUnwrap(
            abandon.outboxOperation(stampingOriginDeviceId: FaultTestData.watchDeviceID)
        )
        _ = try harness.captureStore.record(entry)
        server.forcedPostResponse = (
            pathContains: "/abandon",
            status: 400,
            body: Data(#"{"error":"invalid abandon","code":"validation_failed"}"#.utf8)
        )

        await harness.launch()
        let queued = try XCTUnwrap(harness.model.pendingOfflineOperations.first)
        XCTAssertEqual(queued.kind, .abandon)
        XCTAssertEqual(queued.state, .conflict)
        XCTAssertNotNil(harness.model.offlineSyncError)
        XCTAssertNil(harness.model.activeWorkout)

        let discarded = await harness.model.discardOfflineOperation(abandon.operationId)
        XCTAssertTrue(discarded)
        XCTAssertTrue(harness.model.pendingOfflineOperations.isEmpty)
        XCTAssertNil(harness.model.offlineSyncError)
        XCTAssertNil(harness.model.activeWorkout)
    }

    func testHeldLiveRelaySetKeepsTheRenumberedBodyAndAttemptedState() async throws {
        let server = FaultServerTransport(activeWorkoutJSON: Fixtures.workoutWithSet)
        let harness = try HandoffModelHarness(server: server)
        defer { harness.cleanUp() }
        await harness.launch()
        server.offlinePosts = true
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let id = "watch-live-held-\(UUID().uuidString)"
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 150,
            reps: 3,
            rir: 1,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        let request = WatchRelayRequest(
            operation: .addSet,
            baseURL: server.baseURL,
            token: "watch-token",
            deviceID: FaultTestData.watchDeviceID,
            workoutId: "workout-1",
            idempotencyKey: id,
            payload: try encoder.encode(body)
        )
        let encoded = try XCTUnwrap(WatchRelayCoding.encodeRequest(request))
        let reply = expectation(description: "relay reply")
        var response: WatchRelayResponse?
        harness.model.watchPairing.watchConnectivityDidReceiveMessage(
            ["kind": "relay", "request": encoded]
        ) { dictionary in
            response = (dictionary["response"] as? String)
                .flatMap(WatchRelayCoding.decodeResponse)
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 5)

        let held = try XCTUnwrap(response)
        XCTAssertTrue(held.ok)
        XCTAssertEqual(held.held, true)
        let queued = try XCTUnwrap(
            harness.model.pendingOfflineOperations.first { $0.operationId == id }
        )
        guard case .addSet(let stored) = queued.body else {
            return XCTFail("the held entry must be an add-set")
        }
        XCTAssertEqual(stored.setIndex, 2, "the held body is the renumbered body that was sent")
        XCTAssertNotNil(queued.attemptedAt, "the failed live attempt already reached the wire")

        server.offlinePosts = false
        await harness.model.syncOfflineCapture()
        XCTAssertEqual(server.committedKeys, [id])
        XCTAssertEqual(server.committedSetRequest(forKey: id)?.setIndex, 2)
    }

    func testAnOversizeRejectionKeepsStructuredDetailsOverFieldMessages() throws {
        var fields: [String: String] = [:]
        for index in 0..<400 {
            fields["field-\(index)"] = String(repeating: "x", count: 80)
        }
        let ack = WatchHandoffAck(
            operationId: "finish-conflict",
            status: .rejected,
            errorCode: "workout_not_active",
            errorStatus: 409,
            errorFields: fields,
            errorDetails: ["status": .string("completed")],
            errorMessage: String(repeating: "long server message ", count: 100)
        )

        let message = try XCTUnwrap(WatchHandoffAckFactory.message(for: ack))
        let decoded = try XCTUnwrap(WatchHandoffAck.decode(message))

        XCTAssertEqual(decoded.errorDetails?["status"], .string("completed"))
        XCTAssertNil(
            decoded.errorFields,
            "field messages yield before the status needed to settle a finish"
        )
        XCTAssertEqual(decoded.errorStatus, 409)
        XCTAssertEqual(decoded.errorCode, "workout_not_active")
    }

    /// One watch telemetry operation whose set completion names the add-set operation it describes.
    private func linkedEventsOperation(addSetID: String) -> WatchHandoffOperation {
        let createdAt = FaultTestData.clock.addingTimeInterval(120)
        let entry = OfflineOperation(
            operationId: "watch-events-\(addSetID)",
            workoutId: "workout-1",
            body: .executionEvents([
                ExecutionEvent(
                    eventId: "event-\(addSetID)",
                    eventType: .setCompleted,
                    occurredAt: "2026-11-07T16:05:05.000Z",
                    planItemIndex: 0,
                    localSetId: addSetID
                )
            ]),
            createdAt: createdAt,
            deviceId: FaultTestData.watchDeviceID,
            deviceSeq: 7,
            createdAtLocal: createdAt.addingTimeInterval(-2),
            clockOffsetSeconds: 30,
            planWatermark: 2
        )
        return WatchHandoffOperation.make(
            from: entry, fallbackDeviceId: FaultTestData.watchDeviceID
        )!
    }
}
