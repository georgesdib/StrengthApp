import XCTest

@testable import StrengthApp
import StrengthCore

@MainActor
final class OfflineRecoveryTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.offline-recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeStore() -> (OfflineCaptureStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-recovery-\(UUID().uuidString).json")
        return (OfflineCaptureStore(fileURL: url), url)
    }

    private func completionEvents(in store: OfflineCaptureStore) throws -> [ExecutionEvent] {
        try store.load().operations.flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.filter { $0.eventType == .exerciseCompleted }
        }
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

    private func operation(
        workoutId: String = "workout-1",
        id: String = "op-add"
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: workoutId,
            body: .addSet(
                AddSetRequest(
                    exerciseId: "competition_squat",
                    loadKg: 140,
                    reps: 3,
                    rir: 2,
                    velocityMps: nil,
                    setIndex: 1,
                    planItemIndex: 1
                )
            ),
            createdAt: Date(),
            localSetId: -1
        )
    }

    private func activeToday() -> String {
        Fixtures.today.replacingOccurrences(
            of: "\"active_workout\": null",
            with: "\"active_workout\": " + Fixtures.workoutInProgress
        )
    }

    private func activeTodayTransport() -> StubTransport {
        StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(self.activeToday().utf8))
            default:
                return (404, Data())
            }
        }
    }

    private func makeModel(
        captureStore: OfflineCaptureStore,
        pairedStore: PairedStore,
        transport: HTTPTransport? = nil,
        tokens: TokenStoring = InMemoryTokenStore()
    ) -> AppModel {
        let transport = transport ?? StubTransport { _ in (500, Data()) }
        return AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: tokens,
            store: pairedStore,
            offlineStore: captureStore
        )
    }

    func testValidEmptyCaptureLoadsAsSuccess() {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNotNil(model.offlineCapture)
        XCTAssertNil(model.activeWorkout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCaptureWithActiveWorkoutAndPendingOperationsLoads() throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try captureStore.setActiveWorkout(workout())
        _ = try captureStore.record(operation())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(model.pendingOfflineOperations.count, 1)
    }

    func testClearingRecoveryPersistsNilAndPreservesPendingOperations() throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try captureStore.setActiveWorkout(workout())
        _ = try captureStore.record(operation())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        XCTAssertNotNil(model.activeWorkout)

        model.clearWorkoutRecovery()

        XCTAssertNil(model.activeWorkout)
        let persisted = try captureStore.load()
        XCTAssertNil(persisted.activeWorkout)
        XCTAssertEqual(persisted.operations.count, 1)

        let reloaded = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        XCTAssertNil(reloaded.activeWorkout)
        XCTAssertEqual(reloaded.pendingOfflineOperations.count, 1)
    }

    func testNoCaptureAndNoWorkoutDoesNotCreateACapture() {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        XCTAssertNotNil(model.offlineCapture)
        XCTAssertNil(model.offlineRecoveryError)
        model.clearWorkoutRecovery()

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(model.offlineRecoveryError)
    }

    func testServerActiveWorkoutIsPersistedWhenNoCaptureExists() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let today = Fixtures.today.replacingOccurrences(
            of: "\"active_workout\": null",
            with: "\"active_workout\": " + Fixtures.workoutInProgress
        )
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: transport,
            tokens: InMemoryTokenStore(token: "token-abc")
        )

        await model.onLaunch()

        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(try captureStore.load().activeWorkout?.workoutId, "workout-1")
    }

    func testWriteFailureIsSurfacedSeparatelyFromRecoveryReadFailure() async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-recovery-parent-\(UUID().uuidString)")
        try Data("not-a-directory".utf8).write(to: parent)
        defer { try? FileManager.default.removeItem(at: parent) }
        let captureStore = OfflineCaptureStore(
            fileURL: parent.appendingPathComponent("capture.json")
        )
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: activeTodayTransport(),
            tokens: InMemoryTokenStore(token: "token-abc")
        )

        await model.onLaunch()

        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNotNil(model.offlinePersistenceError)
    }

    func testRecoveryConflictRequiresExplicitResolution() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not-json".utf8).write(to: url)
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: activeTodayTransport(),
            tokens: InMemoryTokenStore(token: "token-abc")
        )
        await model.onLaunch()
        XCTAssertNotNil(model.offlineRecoveryError)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")

        try FileManager.default.removeItem(at: url)
        let repaired = OfflineCaptureStore(fileURL: url)
        _ = try repaired.setActiveWorkout(workout(id: "workout-2"))
        _ = try repaired.record(operation(workoutId: "workout-2"))

        XCTAssertTrue(model.retryOfflineRecovery())
        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNotNil(model.offlineRecoveryConflict)
        XCTAssertEqual(model.offlineCapture?.operations.count, 1)

        let resolved = await model.keepCurrentWorkoutAndDiscardRecoveredWork()

        XCTAssertTrue(resolved)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertNil(model.offlineRecoveryConflict)
        XCTAssertEqual(try repaired.load().activeWorkout?.workoutId, "workout-1")
        XCTAssertTrue(try repaired.load().operations.isEmpty)
    }

    func testTelemetryDropIsSurfacedWhileRecoveryIsUnavailable() throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not-json".utf8).write(to: url)
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        model.recordExecutionEvents([])

        XCTAssertNotNil(model.offlineTelemetryError)
    }

    func testExternalCompletionDoesNotResurrectCachedWorkout() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try captureStore.setActiveWorkout(workout())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(Fixtures.today.utf8))
            default:
                return (404, Data())
            }
        }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: transport,
            tokens: InMemoryTokenStore(token: "token-abc")
        )

        await model.onLaunch()

        XCTAssertNil(model.activeWorkout)
        XCTAssertNil(try captureStore.load().activeWorkout)
        guard let issue = model.recoveryIssue,
              case .workoutEndedElsewhere = issue else {
            return XCTFail("expected an externally ended recovery state")
        }
    }

    func testUnsupportedCaptureVersionIsSurfacedAndNotOverwritten() throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(OfflineCapture(version: 99))
        try data.write(to: url)
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        XCTAssertEqual(model.offlineRecoveryError, .unsupportedVersion(99))
        XCTAssertNil(model.offlineCapture)

        model.clearWorkoutRecovery()
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testExplicitDiscardResolvesUnreadableRecovery() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not-json".utf8).write(to: url)
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        XCTAssertNotNil(model.offlineRecoveryError)

        let discarded = await model.discardAllOfflineCapture()

        XCTAssertTrue(discarded)
        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNotNil(model.offlineCapture)
        XCTAssertNil(try captureStore.load().activeWorkout)
    }

    func testEndingAnExerciseKeepsItOpenWhenTheCompletionCannotBePersisted() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exercise-telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captureURL = directory.appendingPathComponent("capture.json")
        // A previous test may have left an open exercise session in the shared defaults; this
        // test needs a clean ledger so its starts and ends are its own.
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        _ = try captureStore.setActiveWorkout(workout())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        model.startExercise(planItemIndex: 1, exerciseId: "competition_squat")
        XCTAssertTrue(model.isExerciseActive(planItemIndex: 1, exerciseId: "competition_squat"))

        // The capture directory becomes unwritable: the completion write fails while the visit
        // and the active exercise are otherwise safe to commit.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: directory.path
        )
        XCTAssertFalse(model.endExercise(planItemIndex: 1, exerciseId: "competition_squat"))
        XCTAssertTrue(
            model.isExerciseActive(planItemIndex: 1, exerciseId: "competition_squat"),
            "a completion that was not durably recorded must not close the exercise"
        )

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: directory.path
        )
        XCTAssertTrue(model.endExercise(planItemIndex: 1, exerciseId: "competition_squat"))
        XCTAssertFalse(model.isExerciseActive(planItemIndex: 1, exerciseId: "competition_squat"))
        XCTAssertEqual(try completionEvents(in: captureStore).count, 1)
    }

    func testEndAllExercisesKeepsUnrecordedExercisesOpen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exercise-telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captureURL = directory.appendingPathComponent("capture.json")
        // A previous test may have left an open exercise session in the shared defaults; this
        // test needs a clean ledger so its starts and ends are its own.
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        _ = try captureStore.setActiveWorkout(workout())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        model.startExercise(planItemIndex: 1, exerciseId: "competition_squat")
        model.startExercise(planItemIndex: nil, exerciseId: "bench_press")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: directory.path
        )
        XCTAssertFalse(model.endAllExercises())
        XCTAssertTrue(model.isExerciseActive(planItemIndex: 1, exerciseId: "competition_squat"))
        XCTAssertTrue(model.isExerciseActive(planItemIndex: nil, exerciseId: "bench_press"))

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: directory.path
        )
        XCTAssertTrue(model.endAllExercises())
        XCTAssertFalse(model.isExerciseActive(planItemIndex: 1, exerciseId: "competition_squat"))
        XCTAssertFalse(model.isExerciseActive(planItemIndex: nil, exerciseId: "bench_press"))
        XCTAssertEqual(try completionEvents(in: captureStore).count, 2)
    }

    /// A finish that cannot record its completions still ends the session, but it owes them and
    /// queues them against the finished workout afterwards. The capture is cleared by the finish,
    /// so the events must survive that clear and reach the outbox.
    func testACompletionTheFinishCouldNotRecordIsQueuedAfterTheSessionEnds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exercise-telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captureURL = directory.appendingPathComponent("capture.json")
        UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: "workout.activeExercises")
        }
        let captureStore = OfflineCaptureStore(fileURL: captureURL)
        _ = try captureStore.setActiveWorkout(workout())
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        model.startExercise(planItemIndex: 1, exerciseId: "competition_squat")
        model.startExercise(planItemIndex: nil, exerciseId: "bench_press")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: directory.path
        )
        XCTAssertFalse(model.endAllExercises())
        let owed = model.unrecordedCompletionEvents(at: Date())
        XCTAssertEqual(owed.count, 2, "both open exercises still owe their completion")

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: directory.path
        )
        // The finish clears the capture before the owed batch is queued.
        _ = try captureStore.clear(keepingExecutionEventsFor: "workout-1")
        XCTAssertTrue(model.queueCompletionsAfterFinish(owed, workoutId: "workout-1"))
        XCTAssertEqual(try completionEvents(in: captureStore).count, 2)

        // A second finish cannot duplicate the batch: the ids are derived from the visit.
        XCTAssertTrue(model.queueCompletionsAfterFinish(owed, workoutId: "workout-1"))
        XCTAssertEqual(try completionEvents(in: captureStore).count, 2)
    }

    func testStorageReadFailureIsSurfacedAndRetryRecovers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-recovery-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let captureStore = OfflineCaptureStore(fileURL: directory)
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )
        guard let error = model.offlineRecoveryError,
              case .io = error else {
            return XCTFail("expected an I/O recovery error")
        }

        try FileManager.default.removeItem(at: directory)
        try captureStore.clear()
        XCTAssertTrue(model.retryOfflineRecovery())
        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNotNil(model.offlineCapture)
    }

    func testALockedCaptureIsTemporaryNotCorruptAndRecoversAfterUnlock() throws {
        let (captureStore, url) = makeStore()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
            try? FileManager.default.removeItem(at: url)
        }
        _ = try captureStore.setActiveWorkout(workout())
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: url.path
        )
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = makeModel(
            captureStore: captureStore,
            pairedStore: PairedStore(defaults: defaults)
        )

        // A locked phone is not a corrupt file: no recovery error and no destructive discard
        // prompt, and the in-memory model simply waits for the next unlock.
        XCTAssertNil(model.offlineRecoveryError)
        XCTAssertNil(model.offlineRecoveryMessage)
        XCTAssertTrue(model.offlineStorageLocked)
        XCTAssertNil(model.activeWorkout)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
        XCTAssertTrue(model.retryOfflineRecovery())
        XCTAssertFalse(model.offlineStorageLocked)
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
    }

    /// A capture appended by the background handoff inbox after launch is re-read before the next
    /// drain decides there is nothing to send.
    func testPostLaunchExternalAppendIsReloadedBeforeDrain() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        let today = activeToday()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return (200, Data(Fixtures.workoutWithSet.utf8))
            default:
                return (404, Data())
            }
        }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: transport,
            tokens: InMemoryTokenStore(token: "token-abc")
        )
        await model.onLaunch()
        XCTAssertEqual(model.activeWorkout?.workoutId, "workout-1")
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)

        // Another writer appends after launch; the published mirror is stale until re-read.
        let external = OfflineCaptureStore(fileURL: url)
        _ = try external.record(operation(workoutId: "workout-1", id: "external-op"))
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)

        await model.syncOfflineCapture()

        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        })
    }

    /// The isSaving true-to-false transition schedules the drain that commits queued capture work
    /// without a caller invoking syncOfflineCapture explicitly.
    func testIsSavingDrainTriggerReplaysQueuedWork() async throws {
        let (captureStore, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paired = PairedStore(defaults: defaults)
        paired.serverURL = "http://127.0.0.1:8000"
        paired.homeServerURL = "http://127.0.0.1:8000"
        paired.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        var setsOnline = false
        let today = activeToday()
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrap.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            case "/api/ios/v1/illness":
                return (200, Data(Fixtures.illnessStarted.utf8))
            case "/api/ios/v1/workouts/workout-1/sets":
                return setsOnline
                    ? (200, Data(Fixtures.workoutWithSet.utf8))
                    : (500, Data())
            default:
                return (404, Data())
            }
        }
        let model = makeModel(
            captureStore: captureStore,
            pairedStore: paired,
            transport: transport,
            tokens: InMemoryTokenStore(token: "token-abc")
        )
        await model.onLaunch()
        XCTAssertNotNil(model.activeWorkout)
        let queued = await model.addSet(
            AddSetRequest(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                planItemIndex: 0
            ),
            idempotencyKey: "queued-set"
        )
        XCTAssertTrue(queued)
        await model.syncOfflineCapture()
        XCTAssertEqual(model.pendingOfflineCount, 1)

        setsOnline = true
        await model.recordIllness("start", idempotencyKey: "illness-1")
        XCTAssertFalse(model.isSaving)
        // The isSaving didSet schedules the drain; poll for that async pass without calling sync.
        let deadline = Date().addingTimeInterval(5)
        while !model.pendingOfflineOperations.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(model.pendingOfflineOperations.isEmpty)
        XCTAssertTrue(transport.requests.contains {
            $0.url?.path == "/api/ios/v1/workouts/workout-1/sets"
        })
    }
}
