import XCTest

@testable import StrengthApp
import StrengthCore

/// Direct tests for the A1c #28 offline capture/queue and recovery coordinator.
///
/// `OfflineRecoveryTests` and the fault-matrix suites remain the AppModel-level parity gates;
/// these tests pin the coordinator's own synchronous loading, store ownership, fresh outbox
/// reads, recovery/conflict transitions, owner stamping and published state with a fake host.
@MainActor
final class OfflineCaptureCoordinatorTests: XCTestCase {
    /// AppModel-owned workout and surface hooks the coordinator drives.
    private final class FakeHost: OfflineCaptureCoordinatorHosting {
        var captureHostActiveWorkout: WorkoutDetail?
        private(set) var restoreCalls: [(capture: OfflineCapture, quarantined: Bool)] = []
        private(set) var refreshCount = 0

        init(activeWorkout: WorkoutDetail? = nil) {
            captureHostActiveWorkout = activeWorkout
        }

        func restoreCaptureBackedSurfaces(_ capture: OfflineCapture, quarantined: Bool) {
            restoreCalls.append((capture, quarantined))
        }

        func refreshAfterOfflineRecovery() async {
            refreshCount += 1
        }
    }

    private func makeStore() -> (OfflineCaptureStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-coordinator-\(UUID().uuidString).json")
        return (OfflineCaptureStore(fileURL: url), url)
    }

    private func makePairedStore(
        serverId: String = "server-1"
    ) -> (PairedStore, UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.offline-coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.serverId = serverId
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        return (paired, defaults, suite)
    }

    private func workout(id: String = "workout-1") -> WorkoutDetail {
        WorkoutDetail(
            workoutId: id,
            prescriptionId: "rx-1",
            forDate: "2026-11-08",
            sessionType: "squat",
            status: "in_progress",
            plan: PrescriptionPlan(
                forDate: "2026-11-08",
                sessionType: "squat",
                sessionLabel: "Squat",
                items: [
                    PrescriptionItem(
                        orderIndex: 1,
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
            ),
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-08T10:00:00Z"
        )
    }

    private func addSetOperation(
        id: String = "op-add",
        workoutId: String = "workout-1"
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            )),
            createdAt: Date(),
            localSetId: -1,
            deviceId: "device-1"
        )
    }

    private func eventOperation(
        id: String = "op-events",
        workoutId: String = "workout-1"
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .executionEvents([ExecutionEvent(eventId: "event-1", eventType: .setStarted)]),
            createdAt: Date(),
            deviceId: "device-1"
        )
    }

    /// The synchronous initial load exposes active workout and queued work before any await.
    func testInitLoadsCaptureSynchronously() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(addSetOperation())
        let host = FakeHost()

        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )

        XCTAssertEqual(coordinator.capture?.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(coordinator.capture?.operations.map(\.operationId), ["op-add"])
        XCTAssertEqual(coordinator.pendingOperations.map(\.operationId), ["op-add"])
        XCTAssertEqual(coordinator.pendingCount, 1)
        XCTAssertTrue(coordinator.hasPendingCapture)
        XCTAssertTrue(coordinator.hasCaptureWork)
        XCTAssertNil(coordinator.recoveryError)
        XCTAssertFalse(coordinator.storageLocked)
        XCTAssertFalse(coordinator.isQuarantined)
        XCTAssertNil(host.captureHostActiveWorkout)
    }

    /// An empty store loads as a success without creating the capture file.
    func testInitOnEmptyStoreDoesNotCreateTheFile() {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        XCTAssertNotNil(coordinator.capture)
        XCTAssertTrue(coordinator.capture?.operations.isEmpty == true)
        XCTAssertNil(coordinator.recoveryError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// An unsupported capture version is surfaced without rewriting the file.
    func testInitSurfacesUnsupportedVersionWithoutOverwriting() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(OfflineCapture(version: 99))
        try data.write(to: url)
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        XCTAssertEqual(coordinator.recoveryError, .unsupportedVersion(99))
        XCTAssertNil(coordinator.capture)
        XCTAssertTrue(coordinator.recoveryUnavailable)
        XCTAssertNotNil(coordinator.recoveryMessage)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    /// A locked capture is temporary, not corrupt, and retries into the host after unlock.
    func testInitReportsLockedStorageAndRetryRecovers() throws {
        let (store, url) = makeStore()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            try? FileManager.default.removeItem(at: url)
        }
        _ = try store.setActiveWorkout(workout())
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: url.path
        )
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeHost()

        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )
        XCTAssertNil(coordinator.recoveryError)
        XCTAssertNil(coordinator.capture)
        XCTAssertTrue(coordinator.storageLocked)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
        XCTAssertTrue(coordinator.retryOfflineRecovery())
        XCTAssertFalse(coordinator.storageLocked)
        XCTAssertEqual(host.captureHostActiveWorkout?.workoutId, "workout-1")
        XCTAssertEqual(coordinator.capture?.activeWorkout?.workoutId, "workout-1")
    }

    /// A loaded capture that disagrees with the in-memory workout needs an explicit decision.
    func testRecoveryConflictAndKeepCurrentWorkout() async throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.setActiveWorkout(workout(id: "recovered"))
        _ = try store.record(addSetOperation(workoutId: "recovered"))
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeHost(activeWorkout: workout(id: "current"))
        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )

        XCTAssertTrue(coordinator.retryOfflineRecovery())
        let conflict = try XCTUnwrap(coordinator.recoveryConflict)
        XCTAssertEqual(conflict.currentWorkoutID, "current")
        XCTAssertEqual(conflict.recoveredWorkoutID, "recovered")
        XCTAssertEqual(conflict.pendingOperationCount, 1)
        XCTAssertEqual(host.captureHostActiveWorkout?.workoutId, "current")

        let resolved = await coordinator.keepCurrentWorkoutAndDiscardRecoveredWork()

        XCTAssertTrue(resolved)
        XCTAssertNil(coordinator.recoveryConflict)
        XCTAssertEqual(host.captureHostActiveWorkout?.workoutId, "current")
        XCTAssertEqual(host.refreshCount, 1)
        XCTAssertTrue(try store.load().operations.isEmpty)
        XCTAssertEqual(try store.load().activeWorkout?.workoutId, "current")
    }

    /// Adopting the recovered side makes its workout active and clears the conflict.
    func testUseRecoveredWorkoutAfterConflict() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.setActiveWorkout(workout(id: "recovered"))
        _ = try store.record(addSetOperation(workoutId: "recovered"))
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeHost(activeWorkout: workout(id: "current"))
        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )
        XCTAssertTrue(coordinator.retryOfflineRecovery())
        XCTAssertNotNil(coordinator.recoveryConflict)

        XCTAssertTrue(coordinator.useRecoveredWorkoutAfterConflict())

        XCTAssertEqual(host.captureHostActiveWorkout?.workoutId, "recovered")
        XCTAssertNil(coordinator.recoveryConflict)
        XCTAssertFalse(coordinator.useRecoveredWorkoutAfterConflict())
    }

    /// Persistence writes the host workout, and a locked write is replayed by the retry.
    func testPersistActiveWorkoutAndDeferredLockedWrite() throws {
        let (store, url) = makeStore()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            try? FileManager.default.removeItem(at: url)
        }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeHost(activeWorkout: workout(id: "first"))
        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )

        coordinator.persistActiveWorkout()
        XCTAssertEqual(try store.load().activeWorkout?.workoutId, "first")
        XCTAssertNil(coordinator.persistenceError)

        host.captureHostActiveWorkout = workout(id: "second")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: url.path
        )
        coordinator.persistActiveWorkout()
        XCTAssertTrue(coordinator.storageLocked)
        XCTAssertEqual(coordinator.capture?.activeWorkout?.workoutId, "first")

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
        XCTAssertTrue(coordinator.retryOfflineRecovery())
        XCTAssertFalse(coordinator.storageLocked)
        XCTAssertEqual(try store.load().activeWorkout?.workoutId, "second")
    }

    /// A handoff append from another writer is visible only through a fresh store read/reload.
    func testCurrentOutboxAndReloadSeeExternalAppend() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)

        let external = OfflineCaptureStore(fileURL: url)
        _ = try external.record(addSetOperation(id: "external-op"))

        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
        XCTAssertEqual(
            coordinator.currentOutboxOperations().map(\.operationId),
            ["external-op"]
        )
        coordinator.reloadOfflineCaptureFromStore()
        XCTAssertEqual(coordinator.pendingOperations.map(\.operationId), ["external-op"])
    }

    /// Owner stamping never overwrites another server's or pairing's work.
    func testStampCaptureOwnerRules() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        coordinator.stampCaptureOwner(serverId: "server-1", pairingDeviceId: "device-1")
        XCTAssertEqual(try store.load().serverId, "server-1")
        XCTAssertEqual(try store.load().pairingDeviceId, "device-1")

        coordinator.stampCaptureOwner(serverId: "server-1", pairingDeviceId: "device-2")
        XCTAssertEqual(try store.load().pairingDeviceId, "device-2")

        _ = try store.record(addSetOperation())
        coordinator.stampCaptureOwner(serverId: "server-1", pairingDeviceId: "device-3")
        XCTAssertEqual(try store.load().pairingDeviceId, "device-2")

        coordinator.stampCaptureOwner(serverId: "server-2", pairingDeviceId: "device-9")
        XCTAssertEqual(try store.load().serverId, "server-1")
        XCTAssertEqual(try store.load().pairingDeviceId, "device-2")

        try store.clear()
        coordinator.stampCaptureOwner(serverId: "server-2", pairingDeviceId: "device-9")
        XCTAssertEqual(try store.load().serverId, "server-2")
        XCTAssertEqual(try store.load().pairingDeviceId, "device-9")
    }

    /// Restore hands the capture and its quarantine decision to the AppModel host.
    func testRestoreOfflineStatePassesQuarantineToHost() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let workout = self.workout()
        _ = try store.perform { capture in
            capture.serverId = "server-2"
            capture.pairingDeviceId = "device-9"
            capture.activeWorkout = workout
        }
        let (paired, defaults, suite) = makePairedStore(serverId: "server-1")
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeHost()
        let coordinator = OfflineCaptureCoordinator(
            offlineStore: store, pairedStore: paired, host: host
        )

        coordinator.restoreOfflineStateFromCapture()

        XCTAssertEqual(host.restoreCalls.count, 1)
        XCTAssertEqual(host.restoreCalls.first?.capture.serverId, "server-2")
        XCTAssertEqual(host.restoreCalls.first?.quarantined, true)
        XCTAssertTrue(coordinator.isQuarantined)
    }

    /// A settled, empty capture adopts the current pairing identity; queued work does not.
    func testAdoptCurrentCaptureOwnerIfSettled() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.perform { capture in
            capture.serverId = "server-1"
            capture.pairingDeviceId = "device-1"
        }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)
        let session = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token",
            deviceID: "device-2"
        )

        coordinator.adoptCurrentCaptureOwnerIfSettled(session: session)
        XCTAssertEqual(try store.load().pairingDeviceId, "device-2")

        _ = try coordinator.record(addSetOperation())
        let later = IOSSession(
            baseURL: URL(string: "http://127.0.0.1:8000")!,
            token: "token",
            deviceID: "device-3"
        )
        coordinator.adoptCurrentCaptureOwnerIfSettled(session: later)
        XCTAssertEqual(try store.load().pairingDeviceId, "device-2")
    }

    /// Recovery completion clears the capture but keeps undelivered execution telemetry.
    func testClearAfterServerCompletionKeepsOwedTelemetry() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(addSetOperation())
        _ = try store.record(eventOperation())
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        coordinator.clearOfflineCaptureAfterServerCompletion(
            keepingExecutionEventsFor: "workout-1"
        )

        XCTAssertEqual(try store.load().operations.map(\.operationId), ["op-events"])
        XCTAssertNil(coordinator.capture?.activeWorkout)
        XCTAssertNil(coordinator.persistenceError)
    }

    /// Published state mutators drive the banner, errors and pending-correction markers.
    func testPublishedStateMutators() {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        coordinator.setOffline(true)
        coordinator.setSyncing(true)
        coordinator.setSyncError("sync")
        coordinator.setPersistenceError("persist")
        coordinator.setTelemetryError("telemetry")
        coordinator.setRecoveryError(.unsupportedVersion(1))
        coordinator.addPendingSetCorrection(4)
        XCTAssertTrue(coordinator.isOffline)
        XCTAssertTrue(coordinator.isSyncing)
        XCTAssertEqual(coordinator.syncError, "sync")
        XCTAssertEqual(coordinator.persistenceError, "persist")
        XCTAssertEqual(coordinator.telemetryError, "telemetry")
        XCTAssertEqual(coordinator.recoveryError, .unsupportedVersion(1))
        XCTAssertEqual(coordinator.pendingSetCorrections, [4])
        XCTAssertTrue(coordinator.captureActive)

        coordinator.removePendingSetCorrection(4)
        XCTAssertTrue(coordinator.pendingSetCorrections.isEmpty)
        coordinator.addPendingSetCorrection(5)
        coordinator.resetStatusAfterExplicitDiscard()
        XCTAssertFalse(coordinator.isOffline)
        XCTAssertNil(coordinator.syncError)
        XCTAssertNil(coordinator.persistenceError)
        XCTAssertNil(coordinator.telemetryError)
        XCTAssertNil(coordinator.recoveryError)
        XCTAssertNil(coordinator.recoveryConflict)
        XCTAssertTrue(coordinator.pendingSetCorrections.isEmpty)
    }

    /// A store transaction publishes its result and claimForSend marks the operation attempted.
    func testStoreTransactionsPublishMirror() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = OfflineCaptureCoordinator(offlineStore: store, pairedStore: paired)

        _ = try coordinator.record(addSetOperation())
        XCTAssertEqual(coordinator.pendingOperations.map(\.operationId), ["op-add"])

        let claimed = try coordinator.claimForSend("op-add")
        XCTAssertEqual(claimed.operation.operationId, "op-add")
        XCTAssertNotNil(coordinator.capture?.operations.first?.attemptedAt)

        _ = try coordinator.remove("op-add")
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
    }

    /// Facade reads on AppModel reflect the coordinator without duplicating its state.
    func testAppModelFacadesReadCoordinatorState() throws {
        let (store, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(addSetOperation())
        let (paired, defaults, suite) = makePairedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            tokens: InMemoryTokenStore(),
            store: paired,
            offlineStore: store,
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )

        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(model.offlineCapture?.operations.map(\.operationId), ["op-add"])
        XCTAssertEqual(model.offline.capture?.operations.map(\.operationId), ["op-add"])
        XCTAssertEqual(model.pendingOfflineOperations.map(\.operationId), ["op-add"])
        XCTAssertEqual(model.pendingOfflineCount, 1)
        XCTAssertTrue(model.hasPendingOfflineCapture)
        XCTAssertEqual(model.isOffline, model.offline.isOffline)
        XCTAssertEqual(model.offlineRecoveryError, model.offline.recoveryError)
        XCTAssertEqual(model.isOfflineCaptureQuarantined, model.offline.isQuarantined)
        XCTAssertEqual(model.offlineStorageLocked, model.offline.storageLocked)
        XCTAssertEqual(model.offlineSyncError, model.offline.syncError)
        XCTAssertEqual(model.offlineFinishPending, model.offline.finishPending)
        XCTAssertEqual(model.offlineCaptureActive, model.offline.captureActive)
        XCTAssertEqual(model.pendingSetCorrections, model.offline.pendingSetCorrections)
        XCTAssertTrue(model.offlineCaptureActive)
    }
}
