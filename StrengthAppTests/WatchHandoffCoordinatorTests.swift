import XCTest

@testable import StrengthApp
import StrengthCore

/// Direct tests for the A1c #30 watch handoff coordinator.
///
/// The AppModel-level `WatchHandoffReceiverTests`, the fault-matrix suites and the relay gateway
/// tests remain the parity gates for the live WatchConnectivity boundary. These tests pin the
/// coordinator's durable hold paths, outbox helpers, background-writer reload seam, and watch
/// status/push glue directly.
@MainActor
final class WatchHandoffCoordinatorTests: XCTestCase {
    @MainActor
    private final class FakeHost: WatchHandoffCoordinatorHosting {
        var handoffHostActiveWorkout: WorkoutDetail?
        var handoffHostIsSaving = false
        var handoffHostIssuedPlan: IssuedPlanResponse?
        var handoffHostSession: IOSSession?

        private(set) var consumePreviewCount = 0
        private(set) var ensureCardCount = 0
        private(set) var recordedRatings: [(exerciseId: String, rating: Int)] = []
        private(set) var finishedWorkouts: [(workout: WorkoutDetail, body: CompleteWorkoutRequest)] = []
        private(set) var endedSessionWorkoutIds: [String] = []
        private(set) var observedVisits: [[ExerciseVisit]] = []
        private(set) var observedRatings: [[ExerciseFormRating]] = []
        private(set) var pushedWorkouts: [(workout: WorkoutDetail, removedSetIds: [Int]?)] = []
        var pendingMutations: [PendingMutation] = []
        var pushResult = true

        func handoffHostConsumeIssuedPreview() {
            consumePreviewCount += 1
        }

        func handoffHostEnsureWorkoutCard() {
            ensureCardCount += 1
        }

        func handoffHostRecordWatchFormRating(exerciseId: String, rating: Int) {
            recordedRatings.append((exerciseId, rating))
        }

        func handoffHostFinishHeldWatchWorkout(
            _ workout: WorkoutDetail,
            body: CompleteWorkoutRequest
        ) async {
            finishedWorkouts.append((workout, body))
        }

        func handoffHostEndCurrentSession(workoutId: String) async {
            endedSessionWorkoutIds.append(workoutId)
            handoffHostActiveWorkout = nil
        }

        func handoffHostObserveWatchStatus(
            visits: [ExerciseVisit]?,
            ratings: [ExerciseFormRating]?,
            pause: WorkoutPauseState?
        ) {
            observedVisits.append(visits ?? [])
            observedRatings.append(ratings ?? [])
        }

        func handoffHostPushExecution(workout: WorkoutDetail, removedSetIds: [Int]?) -> Bool {
            pushedWorkouts.append((workout, removedSetIds))
            return pushResult
        }

    }

    @MainActor
    private final class Harness {
        let coordinator: WatchHandoffCoordinator
        let offline: OfflineCaptureCoordinator
        let host: FakeHost
        let watchPairing: WatchPairingCoordinator
        let store: PairedStore
        let captureStore: OfflineCaptureStore
        let journal: MutationJournal
        let captureURL: URL
        private let journalURL: URL
        let transport: StubTransport
        private let defaults: UserDefaults
        private let suite: String

        init(
            link: PairedWatch? = FaultTestData.watchLink(),
            issuedPlan: IssuedPlanResponse? = nil,
            handler: ((URLRequest) throws -> (Int, Data))? = nil
        ) throws {
            let suite = "WatchHandoffCoordinatorTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let store = PairedStore(defaults: defaults)
            store.homeServerURL = FaultTestData.baseURL
            store.serverURL = FaultTestData.baseURL
            store.serverId = "server-1"
            store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
            store.watchLink = link
            let captureURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("watch-handoff-coordinator-\(UUID().uuidString).json")
            let journalURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("watch-handoff-journal-\(UUID().uuidString).json")
            let captureStore = OfflineCaptureStore(fileURL: captureURL)
            let offline = OfflineCaptureCoordinator(
                offlineStore: captureStore, pairedStore: store
            )
            let transport = StubTransport(handler: handler ?? { _ in (200, Data("{}".utf8)) })
            let journal = MutationJournal(fileURL: journalURL)
            let client = IOSAPIClient(transport: transport, journal: journal)
            let watchPairing = WatchPairingCoordinator(
                client: client, store: store, connectivity: nil, defaults: defaults
            )
            let host = FakeHost()
            host.handoffHostIssuedPlan = issuedPlan
            host.handoffHostSession = IOSSession(
                baseURL: URL(string: FaultTestData.baseURL)!,
                token: "token-abc",
                deviceID: "device-1"
            )
            let coordinator = WatchHandoffCoordinator(
                client: client,
                offline: offline,
                watchPairing: watchPairing,
                host: host
            )
            self.coordinator = coordinator
            self.offline = offline
            self.host = host
            self.watchPairing = watchPairing
            self.store = store
            self.captureStore = captureStore
            self.journal = journal
            self.captureURL = captureURL
            self.journalURL = journalURL
            self.transport = transport
            self.defaults = defaults
            self.suite = suite
        }

        func cleanUp() {
            watchPairing.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: captureURL)
            try? FileManager.default.removeItem(at: journalURL)
        }
    }

    private func workout(_ fixture: String = Fixtures.workoutInProgress) -> WorkoutDetail {
        FaultServerTransport.decodeWorkout(fixture)
    }

    private func completedStatus(
        workoutId: String? = "workout-1",
        pendingCount: Int = 0,
        conflictCount: Int = 0,
        finishAcknowledged: Bool = true,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil
    ) -> WatchWorkoutStatus {
        WatchWorkoutStatus(
            workoutId: workoutId,
            sessionId: "session-1",
            pendingCount: pendingCount,
            conflictCount: conflictCount,
            phase: "finished",
            finishAcknowledged: finishAcknowledged,
            visits: visits,
            ratings: ratings
        )
    }

    private func heldWorkout(
        _ reply: WatchPairingCoordinator.HeldReply,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> WorkoutDetail? {
        guard case .held(let workout) = reply else {
            XCTFail("expected the handoff to be held", file: file, line: line)
            return nil
        }
        return workout
    }

    // MARK: Durable hold paths

    func testHeldWatchStartUsesIssuedPlanAndKeepsWatchIdentity() async throws {
        let harness = try Harness(issuedPlan: FaultTestData.cachedPlan().issued)
        defer { harness.cleanUp() }
        let operation = FaultTestData.startOperation(
            id: "start-1", workoutId: "workout-1", issuedPlanId: "plan-1"
        )

        let reply = await harness.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        let held = try XCTUnwrap(heldWorkout(reply))
        XCTAssertEqual(held.workoutId, "workout-1")
        XCTAssertEqual(held.ownerDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(harness.host.handoffHostActiveWorkout?.workoutId, "workout-1")
        XCTAssertEqual(harness.host.consumePreviewCount, 1)
        XCTAssertEqual(harness.host.ensureCardCount, 1)
        XCTAssertTrue(harness.offline.isOffline)

        let operations = harness.offline.capture?.operations ?? []
        XCTAssertEqual(operations.map(\.operationId), ["start-1"])
        let stored = try XCTUnwrap(operations.first)
        XCTAssertEqual(stored.deviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(stored.deviceSeq, operation.deviceSeq)
        XCTAssertEqual(stored.clockOffsetSeconds, operation.clockOffsetSeconds)
        XCTAssertEqual(stored.planWatermark, operation.planWatermark)
    }

    func testHeldStartWithoutPhonePlanIsOwnedDurably() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let operation = FaultTestData.startOperation(
            id: "start-2", workoutId: "workout-2", issuedPlanId: "unknown-plan"
        )

        let reply = await harness.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        XCTAssertNil(heldWorkout(reply))
        XCTAssertNil(harness.host.handoffHostActiveWorkout)
        XCTAssertEqual(harness.host.consumePreviewCount, 0)
        XCTAssertEqual(harness.host.ensureCardCount, 0)
        XCTAssertEqual(harness.offline.capture?.operations.map(\.operationId), ["start-2"])
    }

    func testHeldStartDeclinesWhenAnotherWorkoutIsActive() async throws {
        let harness = try Harness(issuedPlan: FaultTestData.cachedPlan().issued)
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout("""
        {
          "workout_id": "other-workout",
          "status": "in_progress",
          "sets": [],
          "forms": []
        }
        """)
        let operation = FaultTestData.startOperation(id: "start-3", workoutId: "workout-1")

        let reply = await harness.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        guard case .declined = reply else {
            return XCTFail("another active workout must decline a held start")
        }
        XCTAssertEqual(harness.host.handoffHostActiveWorkout?.workoutId, "other-workout")
        XCTAssertTrue(harness.offline.capture?.operations.isEmpty ?? true)
    }

    func testHeldAddSetMintsLocalRowAndPreservesWatchProvenance() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutInProgress)
        let operation = FaultTestData.addSetOperation(
            id: "add-1", workoutId: "workout-1", loadKg: 150, reps: 3
        )

        let reply = await harness.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        let held = try XCTUnwrap(heldWorkout(reply))
        let set = try XCTUnwrap(held.sets?.first)
        XCTAssertLessThan(set.setId ?? 0, 0)
        XCTAssertEqual(set.originDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(harness.host.handoffHostActiveWorkout?.sets?.count, 1)

        let stored = try XCTUnwrap(harness.offline.capture?.operations.first)
        XCTAssertEqual(stored.operationId, "add-1")
        XCTAssertEqual(stored.localSetId, set.setId)
        XCTAssertEqual(stored.deviceId, FaultTestData.watchDeviceID)
        guard case .addSet(let body) = stored.body else {
            return XCTFail("expected an add-set outbox entry")
        }
        XCTAssertEqual(body.originDeviceId, FaultTestData.watchDeviceID)
        XCTAssertEqual(body.loadKg, 150)
    }

    func testHeldFormUpdatesLocalFormAndRatingLedger() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutInProgress)
        let operation = FaultTestData.formOperation(id: "form-1")

        let reply = await harness.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        let held = try XCTUnwrap(heldWorkout(reply))
        let form = try XCTUnwrap(held.forms?.first)
        XCTAssertLessThan(form.formId ?? 0, 0)
        XCTAssertEqual(form.rating, 4)
        XCTAssertEqual(harness.host.recordedRatings.map(\.exerciseId), ["competition_squat"])
        XCTAssertEqual(harness.host.recordedRatings.map(\.rating), [4])
        let stored = try XCTUnwrap(harness.offline.capture?.operations.first)
        XCTAssertEqual(stored.localFormId, form.formId)
        XCTAssertEqual(stored.operationId, "form-1")
    }

    func testHeldFinishRunsHostFinishOnceAndDeclinesADuplicateFinish() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutInProgress)
        let first = FaultTestData.finishOperation(id: "finish-1")

        let reply = await harness.coordinator.holdHandoffOperation(
            first, watchDeviceID: FaultTestData.watchDeviceID
        )
        let held = try XCTUnwrap(heldWorkout(reply))
        XCTAssertEqual(held.workoutId, "workout-1")
        XCTAssertEqual(harness.host.finishedWorkouts.count, 1)
        XCTAssertEqual(harness.host.finishedWorkouts.first?.workout.workoutId, "workout-1")
        XCTAssertEqual(harness.host.finishedWorkouts.first?.body.sessionRpe, 8)
        XCTAssertEqual(harness.offline.capture?.operations.map(\.operationId), ["finish-1"])

        let duplicate = FaultTestData.finishOperation(id: "finish-2")
        let duplicateReply = await harness.coordinator.holdHandoffOperation(
            duplicate, watchDeviceID: FaultTestData.watchDeviceID
        )
        guard case .declined = duplicateReply else {
            return XCTFail("a queued pending finish must decline a second finish")
        }
        XCTAssertEqual(harness.host.finishedWorkouts.count, 1)
        XCTAssertEqual(harness.offline.capture?.operations.map(\.operationId), ["finish-1"])
    }

    func testHeldAbandonKeepsEarlierQueuedWorkAndClearsEndedSession() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let active = workout(Fixtures.workoutInProgress)
        harness.host.handoffHostActiveWorkout = active
        let add = FaultTestData.addSetOperation(id: "add-earlier", workoutId: "workout-1")
        let addReply = await harness.coordinator.holdHandoffOperation(
            add, watchDeviceID: FaultTestData.watchDeviceID
        )
        _ = try XCTUnwrap(heldWorkout(addReply))
        let abandon = FaultTestData.abandonOperation(id: "abandon-1", workoutId: "workout-1")

        let reply = await harness.coordinator.holdHandoffOperation(
            abandon, watchDeviceID: FaultTestData.watchDeviceID
        )
        XCTAssertNil(heldWorkout(reply))
        XCTAssertNil(harness.host.handoffHostActiveWorkout)
        XCTAssertEqual(harness.host.endedSessionWorkoutIds, ["workout-1"])
        XCTAssertEqual(
            harness.offline.capture?.operations.map(\.operationId),
            ["add-earlier", "abandon-1"]
        )
        XCTAssertNil(harness.offline.capture?.activeWorkout)
    }

    func testHeldUpdateAndRemoveSetApplyOptimisticRows() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutWithSet)
        let update = FaultTestData.updateSetOperation(
            id: "update-1", setId: 1, loadKg: 155, reps: 5
        )

        let updateReply = await harness.coordinator.holdHandoffOperation(
            update, watchDeviceID: FaultTestData.watchDeviceID
        )
        let updated = try XCTUnwrap(heldWorkout(updateReply))
        let set = try XCTUnwrap(updated.sets?.first)
        XCTAssertEqual(set.loadKg, 155)
        XCTAssertEqual(set.reps, 5)
        XCTAssertTrue(harness.offline.pendingSetCorrections.contains(1))

        let remove = FaultTestData.removeSetOperation(id: "remove-1", setId: 1)
        let removeReply = await harness.coordinator.holdHandoffOperation(
            remove, watchDeviceID: FaultTestData.watchDeviceID
        )
        let removed = try XCTUnwrap(heldWorkout(removeReply))
        XCTAssertEqual(removed.sets?.count, 0)
        XCTAssertFalse(harness.offline.pendingSetCorrections.contains(1))
        XCTAssertEqual(
            harness.offline.capture?.operations.map(\.operationId),
            ["update-1", "remove-1"]
        )
    }

    // MARK: Gating, background writer and outbox helpers

    func testHoldDeclinesRevokedMismatchedOrBusyPhone() async throws {
        let revoked = try Harness(link: FaultTestData.watchLink(revoked: true))
        defer { revoked.cleanUp() }
        let operation = FaultTestData.addSetOperation(id: "add-revoked")
        let revokedReply = await revoked.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        guard case .declined = revokedReply else {
            return XCTFail("a revoked watch link must decline the handoff")
        }
        XCTAssertTrue(revoked.offline.capture?.operations.isEmpty ?? true)

        let mismatched = try Harness()
        defer { mismatched.cleanUp() }
        let mismatchReply = await mismatched.coordinator.holdHandoffOperation(
            operation, watchDeviceID: "other-watch"
        )
        guard case .declined = mismatchReply else {
            return XCTFail("a mismatched watch device id must decline the handoff")
        }
        XCTAssertTrue(mismatched.offline.capture?.operations.isEmpty ?? true)

        let busy = try Harness()
        defer { busy.cleanUp() }
        busy.host.handoffHostIsSaving = true
        let busyReply = await busy.coordinator.holdHandoffOperation(
            operation, watchDeviceID: FaultTestData.watchDeviceID
        )
        guard case .declined = busyReply else {
            return XCTFail("a phone mutation in flight must decline the handoff")
        }
        XCTAssertTrue(busy.offline.capture?.operations.isEmpty ?? true)
    }

    func testQuarantineSeesBackgroundAppendedOutboxEntries() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        // A separate store instance models WatchHandoffInbox appending to the shared capture file
        // before this coordinator's published mirror has reloaded it.
        let backgroundWriter = OfflineCaptureStore(fileURL: harness.captureURL)
        let operation = FaultTestData.addSetOperation(id: "background-add")
        let entry = try XCTUnwrap(operation.outboxOperation(localSetId: -5))
        _ = try backgroundWriter.record(entry)

        harness.coordinator.quarantineWatchOperations(from: FaultTestData.watchDeviceID)

        let stored = try XCTUnwrap(harness.offline.capture?.operations.first)
        XCTAssertEqual(stored.operationId, "background-add")
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.ackState, .conflict)
        XCTAssertEqual(stored.lastErrorStatus, 403)
        XCTAssertEqual(stored.lastErrorCode, "watch_revoked")
        XCTAssertTrue(harness.offline.syncError?.contains("were stopped") ?? false)
        XCTAssertFalse(harness.offline.isSyncing)
    }

    func testMarkHandedOffOperationAttemptedSeesBackgroundWriterAppend() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let backgroundWriter = OfflineCaptureStore(fileURL: harness.captureURL)
        let operation = FaultTestData.addSetOperation(id: "sent-add")
        let entry = try XCTUnwrap(operation.outboxOperation(localSetId: -5))
        _ = try backgroundWriter.record(entry)

        XCTAssertTrue(harness.coordinator.markHandedOffOperationAttempted("sent-add"))

        let stored = try XCTUnwrap(backgroundWriter.load().operations.first)
        XCTAssertEqual(stored.operationId, "sent-add")
        XCTAssertNotNil(stored.attemptedAt)
    }

    // MARK: Watch status, reconciliation and push

    func testPendingWatchDevicesReportsThePairedWatchUntilItIsSynced() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        XCTAssertEqual(
            harness.coordinator.pendingWatchDevices(for: "workout-1"),
            [FaultTestData.watchDeviceID]
        )

        let unpaired = try Harness(link: nil)
        defer { unpaired.cleanUp() }
        XCTAssertNil(unpaired.coordinator.pendingWatchDevices(for: "workout-1"))
    }

    func testPushExecutionForwardsTheRemovedSetIdsAndActiveWorkout() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutInProgress)
        _ = try harness.offline.perform { capture in
            capture.removedServerSetIds = [3]
        }

        let pushed = harness.coordinator.pushExecutionToWatch(addingRemovedSetIds: [7, 3])

        XCTAssertTrue(pushed)
        XCTAssertEqual(harness.host.pushedWorkouts.count, 1)
        XCTAssertEqual(harness.host.pushedWorkouts.first?.workout.workoutId, "workout-1")
        XCTAssertEqual(harness.host.pushedWorkouts.first?.removedSetIds, [3, 7])

        harness.host.handoffHostActiveWorkout = nil
        XCTAssertFalse(harness.coordinator.pushExecutionToWatch())
        XCTAssertEqual(harness.host.pushedWorkouts.count, 1)
    }

    func testSettleWatchReconciliationObservesLedgersAndSettlesSyncedCompletion() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutCompleted)
        let visit = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 2_000)
        )
        let rating = ExerciseFormRating(
            exerciseId: "competition_squat", rating: 4, source: .watch
        )
        let synced = completedStatus(visits: [visit], ratings: [rating])

        await harness.coordinator.settleWatchReconciliation(synced)

        XCTAssertEqual(harness.host.observedVisits.last?.map(\.exerciseId), ["competition_squat"])
        XCTAssertEqual(harness.host.observedRatings.last?.map(\.rating), [4])
        XCTAssertEqual(harness.transport.requests.count, 1)
        XCTAssertEqual(
            harness.transport.requests.first?.url?.path,
            "/api/ios/v1/workouts/workout-1/reconciliation"
        )

        let withConflict = completedStatus(conflictCount: 1)
        await harness.coordinator.settleWatchReconciliation(withConflict)
        XCTAssertEqual(harness.transport.requests.count, 1)
    }

    func testHeldOrUnacknowledgedStatusCannotSettleReconciliation() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutCompleted)

        // Dismissing the summary after a phone-held finish publishes nil/0/0.
        await harness.coordinator.settleWatchReconciliation(
            completedStatus(workoutId: nil, finishAcknowledged: false)
        )
        XCTAssertTrue(harness.transport.requests.isEmpty)

        // An unacknowledged finish for this workout is still not a server commit.
        await harness.coordinator.settleWatchReconciliation(
            completedStatus(finishAcknowledged: false)
        )
        XCTAssertTrue(harness.transport.requests.isEmpty)

        // Even an odd no-workout status with the flag set names no completed finish to settle.
        await harness.coordinator.settleWatchReconciliation(
            completedStatus(workoutId: nil, finishAcknowledged: true)
        )
        XCTAssertTrue(harness.transport.requests.isEmpty)
    }

    func testPhoneOutboxFinishBlocksWatchReconciliationSettlement() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutCompleted)
        _ = try harness.offline.record(OfflineOperation(
            operationId: "phone-finish-1",
            workoutId: "workout-1",
            body: .completeWorkout(CompleteWorkoutRequest(
                sessionRpe: 8, notRecorded: false, durationMin: 45, notes: nil
            )),
            createdAt: Date()
        ))

        await harness.coordinator.settleWatchReconciliation(completedStatus())

        XCTAssertTrue(
            harness.transport.requests.isEmpty,
            "the phone still owns the finish in its outbox"
        )
    }

    func testPhoneJournalEntryBlocksWatchReconciliationSettlement() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.host.handoffHostActiveWorkout = workout(Fixtures.workoutCompleted)
        try harness.journal.record(PendingMutation(
            operationId: "journal-1",
            deviceId: "device-1",
            serverURL: FaultTestData.baseURL,
            kind: .executionChange,
            targetId: "workout-1",
            path: "api/ios/v1/workouts/workout-1/execution",
            bodyData: Data("{}".utf8),
            createdAt: Date(),
            state: .conflict
        ))

        await harness.coordinator.settleWatchReconciliation(completedStatus())
        XCTAssertTrue(
            harness.transport.requests.isEmpty,
            "an unresolved journal entry for the workout gates settlement"
        )

        try harness.journal.remove(operationId: "journal-1")
        await harness.coordinator.settleWatchReconciliation(completedStatus())
        XCTAssertEqual(harness.transport.requests.count, 1)
    }

    /// A handoff start the server definitively refused is held as a conflict carrying
    /// the refusal's code and status (issue #6); the watch's finish then joins the gated
    /// group, and the attempted marker cannot flip the conflict back to pending.
    func testRefusedHandoffStartHeldAsConflictAndFinishJoinsGroup() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let start = FaultTestData.startOperation(
            id: "start-refused", workoutId: "workout-1", issuedPlanId: "plan-1"
        )

        let reply = await harness.coordinator.holdHandoffOperation(
            start,
            watchDeviceID: FaultTestData.watchDeviceID,
            refusal: ManualRecoveryRefusal(
                code: "plan_expired", status: 410, message: "expired", verified: false
            )
        )
        XCTAssertNil(heldWorkout(reply))
        let stored = try XCTUnwrap(harness.offline.capture?.operations.first)
        XCTAssertEqual(stored.state, .conflict)
        XCTAssertEqual(stored.lastErrorStatus, 410)
        XCTAssertEqual(stored.lastErrorCode, "plan_expired")
        XCTAssertNotNil(stored.attemptedAt)
        XCTAssertTrue(
            ManualRecoveryPolicy.gatedWorkoutIds(
                in: harness.offline.capture?.operations ?? []
            ).contains("workout-1")
        )

        harness.coordinator.markHandedOffOperationAttempted("start-refused")
        XCTAssertEqual(
            harness.offline.capture?.operations.first?.state, .conflict
        )
        XCTAssertEqual(
            harness.offline.capture?.operations.first?.lastErrorCode, "plan_expired"
        )

        let finish = FaultTestData.finishOperation(id: "finish-refused")
        let finishReply = await harness.coordinator.holdHandoffOperation(
            finish, watchDeviceID: FaultTestData.watchDeviceID
        )
        XCTAssertNil(heldWorkout(finishReply))
        XCTAssertEqual(
            harness.offline.capture?.operations.map(\.operationId),
            ["start-refused", "finish-refused"]
        )
    }
}
