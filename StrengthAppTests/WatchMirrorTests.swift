import XCTest
import WatchConnectivity

@testable import StrengthApp
import StrengthCore

/// Phase 6.6: the phone mirror, the plan-revision push, the take-over handshake and the watch's
/// form-rating/VBT capture, exercised without a watch or WatchConnectivity runtime (contract
/// §10, §16).
@MainActor
final class WatchMirrorTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-mirror-\(UUID().uuidString).json")
        clock = ServerClock.parse("2026-11-08T10:00:00+00:00")!
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await super.tearDown()
    }

    // MARK: - Payload

    func testExecutionPayloadRoundTripsAndRejectsAnotherSchema() throws {
        let payload = try XCTUnwrap(RemoteExecutionPayload(
            workout: try workout(owner: "watch-1", revision: 3),
            revision: 3
        ))
        let json = try XCTUnwrap(payload.encodedString())
        XCTAssertTrue(json.contains(#""plan_revision":3"#), json)

        let decoded = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(decoded.planRevision, 3)
        XCTAssertEqual(decoded.ownerDeviceId, "watch-1")
        XCTAssertEqual(decoded.plan.items.first?.loadKg, 140)

        let schemaVersion = RemoteExecutionPayload.schemaVersion
        let futureSchema = json.replacingOccurrences(
            of: "\"schema\":" + String(schemaVersion),
            with: "\"schema\":" + String(schemaVersion + 1)
        )
        XCTAssertNil(RemoteExecutionPayload.decode(futureSchema))
        XCTAssertNil(RemoteExecutionPayload.decode("not json"))
    }

    // MARK: - Applying a push

    func testApplyRemoteAppliesOnlyNewerRevisionsForThisWorkout() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertEqual(engine.phase, .active)

        XCTAssertTrue(engine.applyRemote(try push(revision: 2, loadKg: 150), deviceID: "watch-1"))
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
        XCTAssertEqual(engine.sessionRecord?.planRevision, 2)
        // The plan swap must not drop ownership; the watch would otherwise forget who may write.
        XCTAssertEqual(engine.workout?.ownerDeviceId, "watch-1")

        XCTAssertFalse(engine.applyRemote(try push(revision: 1, loadKg: 160), deviceID: "watch-1"))
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)

        XCTAssertFalse(engine.applyRemote(
            try push(revision: 5, loadKg: 170, workoutId: "workout-2"),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
    }

    func testApplyRemoteMergesTheExecutionViewByWatermark() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertEqual(engine.phase, .active)
        XCTAssertTrue(engine.executionRows.allSatisfy { $0.kind == .planned })

        func change(_ exerciseId: String, eventId: Int) -> ExecutionChange {
            ExecutionChange(
                eventId: eventId,
                kind: "substitution",
                planItemIndex: 0,
                exerciseId: exerciseId,
                repsLow: 3,
                repsHigh: 5,
                rirTarget: 2,
                prefillLoadKg: 95
            )
        }
        func push(watermark: Int, change: ExecutionChange) throws -> RemoteExecutionPayload {
            RemoteExecutionPayload(
                workoutId: "workout-1",
                status: "in_progress",
                planRevision: 2,
                ownerDeviceId: "watch-1",
                plan: try plan(loadKg: 140),
                execution: ExecutionView(
                    workoutId: "workout-1",
                    watermark: watermark,
                    substitutions: [change],
                    additions: []
                )
            )
        }

        // A newer watermark replaces the rendered slot with the phone-authored substitute.
        XCTAssertTrue(engine.applyRemote(
            try push(watermark: 5, change: change("front_squat", eventId: 5)),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.sessionRecord?.execution?.watermark, 5)
        XCTAssertEqual(engine.executionRows.first?.kind, .substituted)
        XCTAssertEqual(engine.executionRows.first?.exerciseId, "front_squat")
        XCTAssertEqual(engine.executionRows.first?.loadKg, 95)

        // A delayed replay with an older watermark never moves the view backwards.
        XCTAssertFalse(engine.applyRemote(
            try push(watermark: 4, change: change("back_squat", eventId: 4)),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.executionRows.first?.exerciseId, "front_squat")

        // The same view at the same watermark is a no-op, not a second write.
        XCTAssertFalse(engine.applyRemote(
            try push(watermark: 5, change: change("front_squat", eventId: 5)),
            deviceID: "watch-1"
        ))
    }

    func testPlanPushIsDeferredWhileASetIsInProgress() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)
        try engine.beginSet()
        XCTAssertNotNil(engine.activeSet)

        XCTAssertTrue(engine.applyRemote(try push(revision: 2, loadKg: 150), deviceID: "watch-1"))
        XCTAssertTrue(engine.planUpdated)
        XCTAssertEqual(
            engine.workout?.plan?.items.first?.loadKg,
            140,
            "the prescribed target must not move under the lifter's fingers"
        )

        try engine.doneWithExercise()

        XCTAssertNil(engine.activeSet)
        XCTAssertFalse(engine.planUpdated)
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
    }

    // MARK: - Phone-started workout

    func testAnIdleWatchAdoptsAPhoneStartedWorkout() throws {
        let engine = makeEngine()
        XCTAssertEqual(engine.phase, .ready)

        let payload = try XCTUnwrap(RemoteExecutionPayload(
            workout: try workout(owner: "phone-1", revision: 0),
            revision: 0
        ))
        XCTAssertTrue(engine.applyRemote(payload, deviceID: "watch-1"))

        XCTAssertEqual(engine.phase, .active)
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertEqual(engine.workout?.ownerDeviceId, "phone-1")
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140)
        XCTAssertEqual(engine.sessionRecord?.planRevision, 0)
        XCTAssertEqual(engine.sessionRecord?.startedAt, clock)
    }

    func testAnAdoptingWatchStartsWithThePhonesRecordedSets() throws {
        let engine = makeEngine()
        XCTAssertEqual(engine.completedSetCount, 0)

        let payload = RemoteExecutionPayload(
            workoutId: "workout-1",
            status: "in_progress",
            planRevision: 0,
            ownerDeviceId: "phone-1",
            plan: try plan(loadKg: 140),
            sets: [recordedSet(1, loadKg: 150), recordedSet(2, loadKg: 145)]
        )
        XCTAssertTrue(engine.applyRemote(payload, deviceID: "watch-1"))

        // Joining mid-session must show the work already logged on the phone, not an empty row.
        XCTAssertEqual(engine.workout?.sets?.map(\.setId), [1, 2])
        XCTAssertEqual(engine.completedSetCount, 2)
        XCTAssertEqual(engine.setsDone(planItemIndex: 0), 2)
    }

    func testTheExecutionPayloadRoundTripsExerciseVisits() throws {
        let visit = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: clock,
            endedAt: clock.addingTimeInterval(300)
        )
        let payload = RemoteExecutionPayload(
            workoutId: "workout-1",
            status: "in_progress",
            planRevision: 1,
            ownerDeviceId: "watch-1",
            plan: try plan(loadKg: 140),
            visits: [visit],
            ratings: [ExerciseFormRating(
                exerciseId: "competition_squat", rating: 4, source: .phone
            )]
        )
        let json = try XCTUnwrap(payload.encodedString())
        let decoded = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(decoded.visits, [visit])
        XCTAssertEqual(decoded.ratings?.first?.rating, 4)
        XCTAssertEqual(decoded.ratings?.first?.source, .phone)
    }

    func testTheExecutionPayloadRoundTripsRecordedSets() throws {
        let workout = WorkoutDetail(
            workoutId: "workout-1",
            prescriptionId: nil,
            forDate: nil,
            sessionType: nil,
            status: "in_progress",
            plan: try plan(loadKg: 140),
            sets: [recordedSet(3, loadKg: 120)],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-11-08T10:00:00+00:00",
            ownerDeviceId: "phone-1",
            planRevision: 2
        )
        let payload = try XCTUnwrap(RemoteExecutionPayload(workout: workout, revision: 2))
        let json = try XCTUnwrap(payload.encodedString())
        let decoded = try XCTUnwrap(RemoteExecutionPayload.decode(json))

        XCTAssertEqual(decoded.sets?.count, 1)
        XCTAssertEqual(decoded.sets?.first?.setId, 3)
        XCTAssertEqual(decoded.sets?.first?.loadKg, 120)
        XCTAssertEqual(decoded.sets?.first?.exerciseId, "competition_squat")
    }

    func testAPhoneSetPushMergesSetsWithoutMovingThePlanBackwards() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertEqual(engine.sessionRecord?.planRevision, 0)
        XCTAssertEqual(engine.completedSetCount, 0)

        XCTAssertTrue(engine.applyRemote(
            try push(revision: 2, loadKg: 150, sets: [recordedSet(1, loadKg: 150)]),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.completedSetCount, 1)
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)

        // A stale plan revision is still fresh work: the recorded sets must arrive even when the
        // plan in the payload is older than the one on the wrist.
        XCTAssertTrue(engine.applyRemote(
            try push(
                revision: 1,
                loadKg: 140,
                sets: [recordedSet(1, loadKg: 150), recordedSet(2, loadKg: 145)]
            ),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.completedSetCount, 2)
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 150)
    }

    func testASetPushKeepsASetOnlyTheWatchHasSeen() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [recordedSet(1), recordedSet(2)]),
            deviceID: "watch-1"
        ))
        // The phone's snapshot lags behind a set the wrist already committed: a union never lets
        // the stale snapshot erase recorded work.
        XCTAssertFalse(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [recordedSet(1)]),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.completedSetCount, 2)
    }

    func testAPhoneCorrectionToAnExistingSetReachesTheWatch() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [recordedSet(7, loadKg: 100, reps: 5)]),
            deviceID: "watch-1"
        ))
        // A correction keeps the server set id and changes only the values, so a payload the wrist
        // already holds a row for must still replace that row.
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [recordedSet(7, loadKg: 90, reps: 4)]),
            deviceID: "watch-1"
        ))

        let set = try XCTUnwrap(engine.workout?.sets?.first)
        XCTAssertEqual(set.setId, 7)
        XCTAssertEqual(set.loadKg, 90)
        XCTAssertEqual(set.reps, 4)
        XCTAssertEqual(engine.completedSetCount, 1)
    }

    func testAnUnchangedSetSnapshotIsNotRewritten() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let sets = [recordedSet(1), recordedSet(2)]

        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: sets),
            deviceID: "watch-1"
        ))
        // A redundant push of rows the wrist already shows must not touch storage.
        XCTAssertFalse(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: sets),
            deviceID: "watch-1"
        ))
    }

    func testAPhoneStartedVisitSuppressesTheWatchesDuplicateStart() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let phoneStart = clock.addingTimeInterval(-120)
        let visit = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: phoneStart
        )
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, visits: [visit]),
            deviceID: "watch-1"
        ))

        try engine.beginSet(exerciseId: "competition_squat", planItemIndex: 0)

        XCTAssertEqual(try exerciseEvents(), [], "the phone already started this visit")
        XCTAssertEqual(engine.sessionRecord?.exerciseVisits, [visit])
    }

    func testTheWatchClosesAVisitThePhoneLeftOpen() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let visit = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: clock.addingTimeInterval(-120)
        )
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, visits: [visit]),
            deviceID: "watch-1"
        ))

        try engine.beginSet(exerciseId: "competition_squat", planItemIndex: 0)
        try engine.doneWithExercise()

        // The first end wins: the wrist's end closes the phone's window and is the only one
        // recorded, so the phone's later end is the one that gets suppressed.
        XCTAssertEqual(try exerciseEvents(), ["exercise_completed:0"])
        XCTAssertEqual(
            engine.sessionRecord?.exerciseVisits?.first?.endedAt,
            clock,
            "the watch's End exercise closes the visit the phone opened"
        )
    }

    func testASetAfterARemoteCloseOpensTheWatchesOwnVisit() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let closed = ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: clock.addingTimeInterval(-300),
            endedAt: clock.addingTimeInterval(-120)
        )
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, visits: [closed]),
            deviceID: "watch-1"
        ))

        try engine.beginSet(exerciseId: "competition_squat", planItemIndex: 0)

        // Going back after a finish is a new window, not a duplicate.
        XCTAssertEqual(try exerciseEvents(), ["exercise_started:0"])
        XCTAssertEqual(engine.sessionRecord?.exerciseVisits?.first?.startedAt, clock)
        XCTAssertNil(engine.sessionRecord?.exerciseVisits?.first?.endedAt)
    }

    func testAFinishedPhoneSessionEndsTheWatchWithoutSaving() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertEqual(engine.phase, .active)

        XCTAssertTrue(engine.endRemotely(workoutID: "workout-1", status: "completed"))
        guard case .ended(.completed) = engine.phase else {
            return XCTFail("the phone's finish must end the watch session")
        }
        XCTAssertFalse(engine.endRemotely(workoutID: "another", status: "completed"))
        XCTAssertNil(engine.sessionRecord?.finish, "the watch must not write its own finish")

        // The marker is persisted: a relaunch must not resume a workout the phone finished.
        let restored = makeEngine()
        try restored.restore()
        guard case .ended(.completed) = restored.phase else {
            return XCTFail("a relaunched watch must not resume the finished session")
        }
    }

    func testTheWatchOwnsTheHealthSaveWhenThePhoneFinishes() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let ended = clock.addingTimeInterval(1_800)

        XCTAssertTrue(engine.prepareRemoteHealthFinalization(
            endedAt: ended, sessionRpe: 8
        ))
        let input = try XCTUnwrap(engine.healthKitInput())
        XCTAssertEqual(input.endedAt, ended)
        XCTAssertEqual(input.effort, 8)
        XCTAssertEqual(input.state, .pending)
        XCTAssertTrue(engine.hasPendingHealthKitFinalisation)

        engine.applyHealthKitOutcome(HealthKitFinalizationOutcome(
            state: .saved,
            attempts: 1,
            failure: nil,
            effortState: .saved,
            effortAttempts: 1
        ))
        XCTAssertFalse(engine.hasPendingHealthKitFinalisation)
        XCTAssertEqual(engine.sessionRecord?.remoteHealth?.hkState, .saved)
        XCTAssertNil(
            engine.sessionRecord?.finish,
            "a phone finish is not the watch's own server finish"
        )
    }

    func testAHealthUnsavedReportReachesThePhoneCallback() throws {
        let suite = "WatchMirrorTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairedStore = PairedStore(defaults: defaults)
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            store: pairedStore,
            connectivity: RecordingConnectivity()
        )
        var received: WatchHealthUnsaved?
        coordinator.onHealthUnsaved = { received = $0 }

        let report = WatchHealthUnsaved(
            workoutID: "workout-1",
            sessionID: "session-1",
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: "HealthKit refused"
        )
        coordinator.watchConnectivityDidReceiveUserInfo(
            try XCTUnwrap(report.message)
        )
        XCTAssertEqual(received, report)
    }

    func testThePhoneFallbackMarksTheWatchHealthSaved() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertTrue(engine.prepareRemoteHealthFinalization(
            endedAt: clock.addingTimeInterval(1_800), sessionRpe: 8
        ))
        engine.applyHealthKitOutcome(HealthKitFinalizationOutcome(
            state: .unsaved, attempts: 5, failure: "HealthKit refused"
        ))
        XCTAssertTrue(engine.hasPendingHealthKitFinalisation == false)

        XCTAssertTrue(engine.applyRemoteHealthFallbackSaved(workoutID: "workout-1"))
        XCTAssertEqual(engine.sessionRecord?.remoteHealth?.hkState, .saved)
        XCTAssertEqual(engine.sessionRecord?.remoteHealth?.savedByPhone, true)
        XCTAssertNil(engine.healthKitFailure)
    }

    func testThePhoneFallbackUsesTheWatchSessionUUID() {
        let report = WatchHealthUnsaved(
            workoutID: "workout-1",
            sessionID: "session-1",
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: nil
        )
        XCTAssertEqual(report.healthKitExternalUUID, "session-1")
        XCTAssertEqual(report.workoutID, "workout-1")

        let legacy = WatchHealthUnsaved(
            workoutID: "workout-2",
            sessionID: nil,
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: nil
        )
        XCTAssertEqual(legacy.healthKitExternalUUID, "workout-2")
    }

    func testSessionEndMessageRoundTrips() throws {
        let end = WatchSessionEnd(
            workoutID: "workout-1",
            status: "completed",
            endedAt: clock,
            sessionRpe: 7.5,
            saveHealth: true
        )
        XCTAssertEqual(WatchSessionEnd.decode(end.message), end)
        XCTAssertNil(WatchSessionEnd.decode(["kind": "relay"]))
    }

    func testAdoptionNeverReplacesALiveSession() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        XCTAssertEqual(engine.phase, .active)

        let other = RemoteExecutionPayload(
            workoutId: "workout-2",
            status: "in_progress",
            planRevision: 0,
            ownerDeviceId: "phone-1",
            plan: try plan(loadKg: 100)
        )
        XCTAssertFalse(engine.applyRemote(other, deviceID: "watch-1"))
        XCTAssertEqual(engine.workout?.workoutId, "workout-1")
        XCTAssertEqual(engine.workout?.plan?.items.first?.loadKg, 140)
    }

    // MARK: - Push transport

    func testExecutionPayloadIsQueuedToTheWatch() throws {
        let suite = "WatchMirrorTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairedStore = PairedStore(defaults: defaults)
        pairedStore.homeServerURL = "http://home.local:8000"
        let connectivity = RecordingConnectivity()
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            store: pairedStore,
            connectivity: connectivity
        )
        coordinator.start(
            session: session(deviceID: "phone-1"),
            homeBaseURL: "http://home.local:8000"
        )

        XCTAssertTrue(coordinator.pushExecution(try workout(owner: "watch-1", revision: 4)))

        let userInfo = try XCTUnwrap(connectivity.userInfos.last)
        let json = try XCTUnwrap(userInfo["execution"] as? String)
        let payload = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(payload.planRevision, 4)
        XCTAssertEqual(payload.workoutId, "workout-1")

        // A workout the server did not stamp with a revision is still pushed for its recorded
        // sets: the zero revision is ignored by the watch's plan guard, so the plan cannot move
        // backwards.
        XCTAssertTrue(coordinator.pushExecution(try workout(owner: "watch-1", revision: nil)))
        let unrevisioned = try XCTUnwrap(
            RemoteExecutionPayload.decode(
                try XCTUnwrap(connectivity.userInfos.last?["execution"] as? String)
            )
        )
        XCTAssertEqual(unrevisioned.planRevision, 0)
    }

    func testARemovalIsQueuedWithTheSetSnapshot() throws {
        let suite = "WatchMirrorTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairedStore = PairedStore(defaults: defaults)
        pairedStore.homeServerURL = "http://home.local:8000"
        let connectivity = RecordingConnectivity()
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            store: pairedStore,
            connectivity: connectivity
        )
        coordinator.start(
            session: session(deviceID: "phone-1"),
            homeBaseURL: "http://home.local:8000"
        )

        XCTAssertTrue(
            coordinator.pushExecution(
                try workout(owner: "watch-1", revision: 4), removedSetIds: [5]
            )
        )
        let payload = try XCTUnwrap(
            RemoteExecutionPayload.decode(
                try XCTUnwrap(connectivity.userInfos.last?["execution"] as? String)
            )
        )
        XCTAssertEqual(payload.removedSetIds, [5])
    }

    func testAPhoneStartedWorkoutIsQueuedEvenWithoutARevision() throws {
        let suite = "WatchMirrorTests-(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairedStore = PairedStore(defaults: defaults)
        pairedStore.homeServerURL = "http://home.local:8000"
        let connectivity = RecordingConnectivity()
        let coordinator = WatchPairingCoordinator(
            client: IOSAPIClient(transport: StubTransport { _ in (500, Data()) }),
            store: pairedStore,
            connectivity: connectivity
        )
        coordinator.start(
            session: session(deviceID: "phone-1"),
            homeBaseURL: "http://home.local:8000"
        )

        XCTAssertTrue(coordinator.pushStartedWorkout(try workout(owner: "phone-1", revision: nil)))

        let userInfo = try XCTUnwrap(connectivity.userInfos.last)
        let json = try XCTUnwrap(userInfo["execution"] as? String)
        let payload = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(payload.workoutId, "workout-1")
        XCTAssertEqual(payload.planRevision, 0)
        XCTAssertEqual(payload.startedAt, "2026-11-08T10:00:00+00:00")
        XCTAssertEqual(payload.ownerDeviceId, "phone-1")
    }

    // MARK: - Watch capture

    func testWatchSetCarriesMeanVelocityIntoTheQueuedOperation() async throws {
        let json = workoutJSON(owner: "watch-1")
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(json.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            now: { [unowned self] in self.clock }
        )
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        try engine.selectItem(0)

        let result = await engine.logSet(
            WatchExecutionEngine.SetEntry(
                exerciseId: "competition_squat",
                planItemIndex: 0,
                setIndex: 1,
                loadKg: 140,
                reps: 3,
                rir: 2,
                velocityMps: 0.62
            ),
            session: session()
        )

        XCTAssertTrue(result.persisted)
        let capture = try store.load()
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .addSet })
        guard case .addSet(let body) = operation.body else {
            return XCTFail("expected an add-set operation, got (operation.kind)")
        }
        XCTAssertEqual(body.velocityMps, 0.62)
    }


    func testAPhoneRemovalDropsTheSetFromTheWatch() async throws {
        let engine = makeEngine()
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [recordedSet(1), recordedSet(2)]),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.workout?.sets?.map(\.setId), [1, 2])
        XCTAssertEqual(engine.completedSetCount, 2)

        // The snapshot still carries the row the phone removed; the explicit id must win over the
        // union (review P2: a union cannot express a deletion).
        XCTAssertTrue(engine.applyRemote(
            try push(
                revision: 0, loadKg: 140,
                sets: [recordedSet(1), recordedSet(2)],
                removedSetIds: [1]
            ),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.workout?.sets?.map(\.setId), [2])
        XCTAssertEqual(engine.completedSetCount, 1)

        // Removing the last set works with an empty snapshot, which the union guard used to refuse.
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, sets: [], removedSetIds: [2]),
            deviceID: "watch-1"
        ))
        XCTAssertEqual(engine.workout?.sets?.isEmpty, true)
        XCTAssertEqual(engine.completedSetCount, 0)
    }

    func testTheExecutionPayloadRoundTripsRemovedSetIds() throws {
        let payload = RemoteExecutionPayload(
            workoutId: "workout-1",
            status: "in_progress",
            planRevision: 1,
            ownerDeviceId: "phone-1",
            plan: try plan(loadKg: 140),
            removedSetIds: [3, 4]
        )
        let json = try XCTUnwrap(payload.encodedString())
        let decoded = try XCTUnwrap(RemoteExecutionPayload.decode(json))
        XCTAssertEqual(decoded.removedSetIds, [3, 4])

        // A payload from a phone that sends no removals decodes as none, so the field is additive
        // without a schema bump.
        let older = RemoteExecutionPayload(
            workoutId: "workout-1",
            status: "in_progress",
            planRevision: 1,
            ownerDeviceId: "phone-1",
            plan: try plan(loadKg: 140)
        )
        XCTAssertNil(
            RemoteExecutionPayload.decode(try XCTUnwrap(older.encodedString()))?.removedSetIds
        )
    }

    func testAPhoneRatingSuppressesTheWatchesOwnRating() async throws {
        let json = workoutJSON(owner: "watch-1")
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(json.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            now: { [unowned self] in self.clock }
        )
        _ = await engine.start(issuedPlanID: "plan-1", session: session())
        let phoneRating = ExerciseFormRating(
            exerciseId: "competition_squat", rating: 4, source: .phone
        )
        XCTAssertTrue(engine.applyRemote(
            try push(revision: 0, loadKg: 140, ratings: [phoneRating]),
            deviceID: "watch-1"
        ))

        _ = await engine.rateForm(
            exerciseId: "competition_squat",
            rating: 2,
            session: session()
        )

        XCTAssertNil(
            try store.load().operations.first { $0.kind == .rateForm },
            "the wrist must not append a competing rating"
        )
        XCTAssertEqual(engine.formRating(exerciseId: "competition_squat")?.rating, 4)
        XCTAssertEqual(engine.formRating(exerciseId: "competition_squat")?.source, .phone)
    }

    func testWatchFormRatingIsQueuedAndReplayedLikeASet() async throws {
        let json = workoutJSON(owner: "watch-1")
        let transport = AsyncStubTransport { request in
            if request.url?.path.hasSuffix("/workouts") == true {
                return (200, Data(json.utf8))
            }
            throw APIError.transport("offline")
        }
        let engine = WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            now: { [unowned self] in self.clock }
        )
        _ = await engine.start(issuedPlanID: "plan-1", session: session())

        let stop = await engine.rateForm(
            exerciseId: "competition_squat",
            rating: 4,
            session: session()
        )

        XCTAssertTrue(stop.isRetryable)
        let capture = try store.load()
        let operation = try XCTUnwrap(capture.operations.first { $0.kind == .rateForm })
        guard case .rateForm(let body) = operation.body else {
            return XCTFail("expected a form-rating operation, got (operation.kind)")
        }
        XCTAssertEqual(body.rating, 4)
        XCTAssertEqual(body.exerciseId, "competition_squat")
        XCTAssertEqual(engine.formRating(exerciseId: "competition_squat")?.source, .watch)
    }

    // MARK: - Helpers

    private func session(deviceID: String = "watch-1") -> IOSSession {
        IOSSession(
            baseURL: URL(string: "http://home.local:8000")!,
            token: "token",
            deviceID: deviceID
        )
    }

    private func makeEngine() -> WatchExecutionEngine {
        let json = workoutJSON(owner: "watch-1")
        let transport = AsyncStubTransport { _ in (200, Data(json.utf8)) }
        return WatchExecutionEngine(
            client: IOSAPIClient(transport: transport),
            store: store,
            now: { [unowned self] in self.clock }
        )
    }

    private func push(
        revision: Int,
        loadKg: Double,
        owner: String = "watch-1",
        workoutId: String = "workout-1",
        sets: [WorkoutSet]? = nil,
        removedSetIds: [Int]? = nil,
        visits: [ExerciseVisit]? = nil,
        ratings: [ExerciseFormRating]? = nil
    ) throws -> RemoteExecutionPayload {
        RemoteExecutionPayload(
            workoutId: workoutId,
            status: "in_progress",
            planRevision: revision,
            ownerDeviceId: owner,
            plan: try plan(loadKg: loadKg),
            sets: sets,
            visits: visits,
            ratings: ratings,
            removedSetIds: removedSetIds
        )
    }

    /// The exercise start/end events this watch has queued, as "type:planIndex".
    private func exerciseEvents() throws -> [String] {
        let capture = try store.load()
        return capture.operations.flatMap { operation -> [String] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events.compactMap { event in
                guard event.eventType == .exerciseStarted
                        || event.eventType == .exerciseCompleted else { return nil }
                return event.eventType.rawValue + ":" + String(event.planItemIndex ?? -1)
            }
        }
    }

    /// A server-confirmed set as the phone's own read returns it.
    private func recordedSet(
        _ setId: Int,
        loadKg: Double = 140,
        reps: Int = 3,
        rir: Int = 2
    ) -> WorkoutSet {
        WorkoutSet(
            setId: setId,
            exerciseId: "competition_squat",
            setIndex: setId,
            planItemIndex: 0,
            loadKg: loadKg,
            reps: reps,
            rir: rir,
            velocity: nil,
            source: "device",
            repsDetail: nil,
            repSummary: nil
        )
    }

    private func plan(loadKg: Double) throws -> PrescriptionPlan {
        let json = """
        {"for_date": "2026-11-08", "session_type": "squat", "items": [
          {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
           "reps_low": 3, "reps_high": 5, "load_kg": \(loadKg), "rir_target": 2}
        ]}
        """
        return try decoder().decode(PrescriptionPlan.self, from: Data(json.utf8))
    }

    private func workout(owner: String?, revision: Int?) throws -> WorkoutDetail {
        try decoder().decode(
            WorkoutDetail.self,
            from: Data(workoutJSON(owner: owner, revision: revision).utf8)
        )
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private func workoutJSON(owner: String?, revision: Int? = 0) -> String {
        let ownerJSON = owner.map { #""\#($0)""# } ?? "null"
        let revisionJSON = revision.map(String.init) ?? "null"
        return """
        {
          "workout_id": "workout-1",
          "prescription_id": "prescription-1",
          "for_date": "2026-11-08",
          "session_type": "squat",
          "status": "in_progress",
          "plan": {
            "for_date": "2026-11-08",
            "session_type": "squat",
            "items": [
              {"order_index": 0, "exercise_id": "competition_squat", "sets": 3,
               "reps_low": 3, "reps_high": 5, "load_kg": 140.0, "rir_target": 2}
            ]
          },
          "sets": [],
          "forms": [],
          "owner_device_id": \(ownerJSON),
          "plan_revision": \(revisionJSON),
          "started_at": "2026-11-08T10:00:00+00:00"
        }
        """
    }
}

@MainActor
private final class RecordingConnectivity: WatchConnectivitySession {
    weak var delegate: WatchConnectivitySessionDelegate?
    var isSupported = true
    var isPaired = true
    var isWatchAppInstalled = true
    var isReachable = true
    var activationState: WCSessionActivationState = .activated
    var receivedApplicationContext: [String: Any] = [:]
    private(set) var userInfos: [[String: Any]] = []
    private(set) var fileTransfers: [(URL, [String: Any])] = []

    func activate() {
        activationState = .activated
        delegate?.watchConnectivityDidChange()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {}

    func transferUserInfo(_ userInfo: [String: Any]) {
        userInfos.append(userInfo)
    }

    func transferFile(_ fileURL: URL, metadata: [String: Any]) {
        fileTransfers.append((fileURL, metadata))
    }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        replyHandler?([
            "kind": "spike_reply",
            "request_id": message["request_id"] as? String ?? "",
        ])
    }
}
