import XCTest

@testable import StrengthApp
@testable import StrengthCore

final class OfflineCaptureTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-capture-\(UUID().uuidString).json")
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private func workout() -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-1",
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
            sets: [
                WorkoutSet(
                    setId: 1,
                    exerciseId: "competition_squat",
                    setIndex: 1,
                    planItemIndex: 1,
                    loadKg: 140,
                    reps: 3,
                    rir: 2,
                    velocity: 0.62,
                    source: "manual",
                    repsDetail: nil,
                    repSummary: nil
                )
            ],
            forms: [WorkoutForm(formId: 1, workoutId: "workout-1", exerciseId: "competition_squat", rating: 4, note: nil)],
            elapsedSeconds: 120,
            sessionRpe: nil,
            startedAt: "2026-11-08T10:00:00Z"
        )
    }

    private func addOperation(localSetId: Int = -1, id: String = "op-add") -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "workout-1",
            body: .addSet(
                AddSetRequest(
                    exerciseId: "competition_squat",
                    loadKg: 140,
                    reps: 3,
                    rir: 2,
                    velocityMps: 0.62,
                    setIndex: 2,
                    planItemIndex: 1,
                    repVelocities: [RepVelocity(repIndex: 1, velocityMps: 0.62)],
                    performedAt: "2026-11-08T10:02:00Z"
                )
            ),
            createdAt: clock,
            localSetId: localSetId
        )
    }

    func testActiveWorkoutAndOrderedOperationsRoundTrip() throws {
        _ = try store.setActiveWorkout(workout())
        let form = OfflineOperation(
            operationId: "op-form",
            workoutId: "workout-1",
            body: .rateForm(FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil)),
            createdAt: clock.addingTimeInterval(1)
        )
        let finish = OfflineOperation(
            operationId: "op-finish",
            workoutId: "workout-1",
            body: .completeWorkout(
                CompleteWorkoutRequest(
                    sessionRpe: 7,
                    notRecorded: false,
                    durationMin: 42,
                    notes: "offline finish",
                    endedAt: "2026-11-08T10:42:00Z"
                )
            ),
            createdAt: clock.addingTimeInterval(2)
        )
        _ = try store.record(addOperation())
        _ = try store.record(form)
        _ = try store.record(finish)

        let loaded = try store.load()
        XCTAssertEqual(loaded.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(loaded.activeWorkout?.plan?.items.first?.exerciseId, "competition_squat")
        XCTAssertEqual(loaded.activeWorkout?.sets?.first?.planItemIndex, 1)
        XCTAssertEqual(loaded.operations.map(\.operationId), ["op-add", "op-form", "op-finish"])
        XCTAssertEqual(loaded.operations[0].localSetId, -1)
        guard case .addSet(let body) = loaded.operations[0].body else {
            return XCTFail("expected add-set body")
        }
        XCTAssertEqual(body.performedAt, "2026-11-08T10:02:00Z")
        guard case .completeWorkout(let finishBody) = loaded.operations[2].body else {
            return XCTFail("expected finish body")
        }
        XCTAssertEqual(finishBody.endedAt, "2026-11-08T10:42:00Z")
    }

    /// #42 item 6: draining an old held finish must not clear a newer active workout.
    func testAcknowledgeCompletionForOlderWorkoutKeepsNewerActiveWorkout() throws {
        let newer = WorkoutDetail(
            workoutId: "workout-2",
            prescriptionId: nil,
            forDate: "2026-11-09",
            sessionType: "bench",
            status: "in_progress",
            plan: nil,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-09T10:00:00Z"
        )
        let staleFinish = OfflineOperation(
            operationId: "op-stale-finish",
            workoutId: "workout-1",
            body: .completeWorkout(
                CompleteWorkoutRequest(
                    sessionRpe: 7, notRecorded: false, durationMin: 42, notes: nil
                )
            ),
            createdAt: clock
        )
        try store.save(OfflineCapture(
            activeWorkout: newer,
            operations: [staleFinish],
            updatedAt: clock,
            removedServerSetIds: [9],
            localSetMappings: ["-1": 9]
        ))

        let loaded = try store.acknowledgeCompletion("op-stale-finish")

        XCTAssertTrue(loaded.operations.isEmpty, "the acknowledged finish is removed")
        XCTAssertEqual(
            loaded.activeWorkout?.workoutId, "workout-2",
            "the newer active workout snapshot survives the stale finish drain"
        )
        XCTAssertEqual(loaded.removedServerSetIds, [9])
        XCTAssertEqual(loaded.localSetMappings, ["-1": 9])
    }

    func testAcknowledgeCompletionForActiveWorkoutStillClearsIt() throws {
        let finish = OfflineOperation(
            operationId: "op-finish",
            workoutId: "workout-1",
            body: .completeWorkout(
                CompleteWorkoutRequest(
                    sessionRpe: 7, notRecorded: false, durationMin: 42, notes: nil
                )
            ),
            createdAt: clock
        )
        try store.save(OfflineCapture(
            activeWorkout: workout(),
            operations: [finish],
            updatedAt: clock,
            removedServerSetIds: [9],
            localSetMappings: ["-1": 9]
        ))

        let loaded = try store.acknowledgeCompletion("op-finish")

        XCTAssertTrue(loaded.operations.isEmpty)
        XCTAssertNil(loaded.activeWorkout)
        XCTAssertNil(loaded.removedServerSetIds)
        XCTAssertNil(loaded.localSetMappings)
    }

    func testCannotSwitchActiveWorkoutWithQueuedOperations() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(addOperation(id: "op-queued"))
        let other = WorkoutDetail(
            workoutId: "workout-2",
            prescriptionId: nil,
            forDate: "2026-11-09",
            sessionType: "bench",
            status: "in_progress",
            plan: nil,
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-09T10:00:00Z"
        )
        XCTAssertThrowsError(try store.setActiveWorkout(other)) { error in
            guard case OfflineCaptureStoreError.invalidOperation = error else {
                return XCTFail("expected active-workout switch rejection")
            }
        }
    }

    func testCancellationIsOnlyAllowedBeforeTheFirstSend() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(addOperation(id: "op-cancel"))
        _ = try store.cancel("op-cancel")
        XCTAssertTrue(try store.load().operations.isEmpty)

        _ = try store.record(addOperation(id: "op-sent"))
        _ = try store.markAttempted("op-sent")
        XCTAssertThrowsError(try store.cancel("op-sent")) { error in
            guard case OfflineCaptureStoreError.invalidOperation = error else {
                return XCTFail("expected invalid operation, got \(error)")
            }
        }
    }

    func testLocalSetIDsAreNegativeAndUnique() throws {
        _ = try store.setActiveWorkout(workout())
        XCTAssertEqual(try store.nextLocalSetId(), -1)
        _ = try store.record(addOperation(localSetId: -1, id: "op-1"))
        XCTAssertEqual(try store.nextLocalSetId(), -2)
        XCTAssertThrowsError(try store.record(addOperation(localSetId: -1, id: "op-2"))) { error in
            guard case OfflineCaptureStoreError.invalidOperation = error else {
                return XCTFail("expected duplicate local id rejection")
            }
        }
    }

    func testQueueCapAndNoAgeOut() throws {
        _ = try store.setActiveWorkout(workout())
        for index in 0..<OfflineCaptureStore.maxOperations {
            _ = try store.record(addOperation(localSetId: -(index + 1), id: "op-\(index)"))
        }
        XCTAssertThrowsError(
            try store.record(addOperation(localSetId: -999, id: "op-overflow"))
        ) { error in
            XCTAssertEqual(error as? OfflineCaptureStoreError, .full)
        }

        let old = OfflineOperation(
            operationId: "op-old",
            workoutId: "workout-1",
            body: .rateForm(FormRatingRequest(exerciseId: "competition_squat", rating: 4, note: nil)),
            createdAt: clock
        )
        let cleanupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-capture-old-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cleanupURL) }
        var now = clock!
        let cleanupStore = OfflineCaptureStore(fileURL: cleanupURL, now: { now })
        _ = try cleanupStore.setActiveWorkout(workout())
        _ = try cleanupStore.record(old)
        now = clock.addingTimeInterval(365 * 24 * 60 * 60)
        let retained = try cleanupStore.load().operations
        XCTAssertEqual(retained.count, 1)
        // Ledger semantics: unsent work is never aged out before acknowledgement.
        XCTAssertEqual(retained.first?.state, .pending)
        XCTAssertEqual(try cleanupStore.replayable().count, 1)
    }

    func testUnsupportedVersionIsRejected() throws {
        let unsupported = OfflineCapture(version: 99, updatedAt: clock)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(unsupported).write(to: fileURL)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? OfflineCaptureStoreError, .unsupportedVersion(99))
        }
    }

    func testOldEntryStaysReplayableUntilAcknowledged() throws {
        _ = try store.setActiveWorkout(workout())
        var old = addOperation(id: "op-replay")
        old = OfflineOperation(
            operationId: old.operationId,
            workoutId: old.workoutId,
            body: old.body,
            createdAt: clock.addingTimeInterval(-(365 * 24 * 60 * 60)),
            localSetId: old.localSetId
        )
        _ = try store.record(old)
        XCTAssertEqual(try store.replayable().count, 1)

        _ = try store.updateState(operationId: "op-replay", state: .conflict, error: "ended elsewhere")
        let operation = try store.load().operations.first
        XCTAssertEqual(operation?.state, .conflict)
        XCTAssertEqual(operation?.lastError, "ended elsewhere")
    }

    // MARK: - File protection while the phone is locked

    func testStoreWritesWithTheBackgroundAccessibleProtectionOption() throws {
        // The policy itself is platform-independent and is the part that regressed: the complete
        // class is unreadable while the phone is locked, and a watch relay can wake the app then.
        XCTAssertEqual(DurableFileProtection.type, .completeUntilFirstUserAuthentication)
        XCTAssertTrue(
            DurableFileProtection.writingOptions
                .contains(.completeFileProtectionUntilFirstUserAuthentication)
        )
        XCTAssertFalse(
            DurableFileProtection.writingOptions.contains(.completeFileProtection)
        )

        _ = try store.setActiveWorkout(workout())
        guard let reported = DurableFileProtection.currentType(at: fileURL) else {
            throw XCTSkip("the simulator does not apply file protection classes")
        }
        XCTAssertEqual(reported, .completeUntilFirstUserAuthentication)
    }

    func testALegacyCompleteProtectedFileIsMigratedOnTheNextRead() throws {
        _ = try store.setActiveWorkout(workout())
        let capture = try Data(contentsOf: fileURL)
        try capture.write(to: fileURL, options: [.atomic, .completeFileProtection])
        guard DurableFileProtection.currentType(at: fileURL) == .complete else {
            throw XCTSkip("this platform does not report a file protection class")
        }

        let loaded = try store.load()

        XCTAssertEqual(loaded.activeWorkout?.workoutId, "workout-1")
        XCTAssertEqual(
            DurableFileProtection.currentType(at: fileURL),
            .completeUntilFirstUserAuthentication
        )
    }

    func testAnUnreadableCaptureIsReportedAsLockedAndNeverOverwritten() throws {
        _ = try store.setActiveWorkout(workout())
        let original = try Data(contentsOf: fileURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: fileURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: fileURL.path
            )
        }

        // A locked read must not look like a corrupt file: the error says it is temporary and
        // the capture is left byte-for-byte intact for the next unlock.
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? OfflineCaptureStoreError, .deviceLocked)
        }
        XCTAssertThrowsError(try store.setActiveWorkout(nil)) { error in
            XCTAssertEqual(error as? OfflineCaptureStoreError, .deviceLocked)
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: fileURL.path
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try store.load().activeWorkout?.workoutId, "workout-1")
    }
    func testAFailedReplacementKeepsTheOriginalOperation() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("atomic-replace-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = OfflineCaptureStore(fileURL: url)
        let body = AddSetRequest(
            exerciseId: "competition_squat",
            loadKg: 140,
            reps: 3,
            rir: 2,
            velocityMps: nil,
            setIndex: 1,
            planItemIndex: 0
        )
        _ = try store.record(OfflineOperation(
            operationId: "keep-me",
            workoutId: "workout-1",
            body: .addSet(body),
            createdAt: Date(),
            localSetId: -1
        ))
        _ = try store.record(OfflineOperation(
            operationId: "to-replace",
            workoutId: "workout-1",
            body: .addSet(body),
            createdAt: Date(),
            localSetId: -2
        ))
        // The replacement reuses a local set id another queued operation still holds, so
        // validation refuses it. The whole write must fail without removing "to-replace".
        let invalid = OfflineOperation(
            operationId: "replacement",
            workoutId: "workout-1",
            body: .addSet(body),
            createdAt: Date(),
            localSetId: -1
        )

        XCTAssertThrowsError(
            try store.replace(
                invalid,
                removing: { $0.operationId == "to-replace" },
                activeWorkout: nil
            )
        )

        XCTAssertEqual(
            try store.load().operations.map(\.operationId),
            ["keep-me", "to-replace"],
            "a failed replacement leaves the original operation exactly where it was"
        )
    }

    /// A manual-completion operation and a refused start's manual-recovery fields
    /// round-trip through the capture file (issue #6).
    func testManualCompletionOperationRoundTrips() throws {
        let request = ManualRecoveryRequest(
            issuedPlanId: "plan-1",
            executionId: "workout-1",
            refusalCode: "plan_expired",
            startedAt: "2026-11-07T16:00:00.000Z",
            endedAt: "2026-11-07T17:00:00.000Z",
            sessionType: "squat",
            forDate: "2026-11-07",
            notRecorded: true,
            sourceOperationIds: ["op-start", "op-add"],
            sets: [ManualRecoverySet(
                exerciseId: "competition_squat",
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: nil,
                setIndex: 1,
                originDeviceId: "watch-1",
                sourceOperationId: "op-add"
            )],
            formRatings: [],
            executionEvents: [],
            executionChanges: []
        )
        let manual = OfflineOperation(
            operationId: "op-manual",
            workoutId: "workout-1",
            body: .manualCompletion(request),
            createdAt: clock,
            deviceId: "phone-1"
        )
        let refusedStart = OfflineOperation(
            operationId: "op-start",
            workoutId: "workout-1",
            body: .start(StartWorkoutRequest(
                issuedPlanId: "plan-1",
                executionId: "workout-1",
                startedAt: "2026-11-07T16:00:00.000Z"
            )),
            createdAt: clock,
            state: .conflict,
            lastError: "expired",
            lastErrorStatus: 410,
            lastErrorCode: "plan_expired",
            deviceId: "phone-1",
            manualRecoveryVerified: true,
            manualRecoverySessionType: "squat",
            manualRecoveryForDate: "2026-11-07"
        )
        try store.save(OfflineCapture(
            operations: [refusedStart, manual], updatedAt: clock
        ))

        let loaded = try store.load()
        XCTAssertEqual(loaded.operations, [refusedStart, manual])
        XCTAssertEqual(loaded.operations.last?.kind, .manualCompletion)
        XCTAssertEqual(loaded.operations.first?.manualRecoveryVerified, true)
        XCTAssertEqual(loaded.operations.first?.manualRecoverySessionType, "squat")
    }

    /// A capture written before manual recovery existed — no manual-completion body, no
    /// refusal or verification fields on its operations — still decodes, with the new
    /// fields nil.
    func testCaptureWrittenBeforeManualRecoveryStillDecodes() throws {
        let legacy = """
        {"version":3,"operations":[
          {"operationId":"op-start","workoutId":"workout-1",
           "body":{"start":{"_0":{"issuedPlanId":"plan-1","executionId":"workout-1",
             "startedAt":"2026-11-07T16:00:00.000Z"}}},
           "createdAt":"2026-11-07T16:00:00Z","state":"conflict",
           "lastError":"expired"},
          {"operationId":"op-add","workoutId":"workout-1",
           "body":{"addSet":{"_0":{"exerciseId":"competition_squat","loadKg":140,
             "reps":3,"rir":2,"setIndex":1,"planItemIndex":0}}},
           "createdAt":"2026-11-07T16:10:00Z","localSetId":-1,"state":"pending"}
        ],"updatedAt":"2026-11-07T16:10:00Z"}
        """
        try Data(legacy.utf8).write(to: fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.operations.map(\.operationId), ["op-start", "op-add"])
        XCTAssertEqual(loaded.operations.first?.state, .conflict)
        XCTAssertNil(loaded.operations.first?.lastErrorCode)
        XCTAssertNil(loaded.operations.first?.lastErrorStatus)
        XCTAssertNil(loaded.operations.first?.manualRecoveryVerified)
        XCTAssertNil(loaded.operations.first?.manualRecoverySessionType)
        XCTAssertNil(loaded.operations.first?.manualRecoveryForDate)
    }
}
