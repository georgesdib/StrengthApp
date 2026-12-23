import XCTest
@testable import StrengthApp
import StrengthCore

/// The Home Screen Today widget snapshot (#55): state mapping, the no-sensitive-fields
/// guarantee, encoding/versioning, the shared-store round trip and the coordinator's publish
/// behaviour. The widget view itself is verified on a physical iPhone.
@MainActor
final class TodayWidgetSnapshotTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let updatedAt = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T08:00:00Z

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "today-widget.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - State mapping

    func testNoTodayDataIsUnavailable() {
        let snapshot = make(TodayWidgetSnapshotInputs())
        XCTAssertEqual(snapshot.state, .unavailable)
        XCTAssertNil(snapshot.serverDate)
        XCTAssertNil(snapshot.sessionLabel)
    }

    func testFetchedTodayWithNothingIssuedIsNoSession() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            coaching: CoachingCue(title: "Rest is training too", body: "No session is due.")
        ))
        XCTAssertEqual(snapshot.state, .noSession)
        XCTAssertEqual(snapshot.coachingTitle, "Rest is training too")
        XCTAssertEqual(snapshot.coachingBody, "No session is due.")
        XCTAssertNil(snapshot.exerciseCount)
    }

    func testIssuedPlanIsReadyWithLabelAndCount() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            plannedLabel: "  Squat  ",
            plannedExerciseCount: 5
        ))
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.sessionLabel, "Squat")
        XCTAssertEqual(snapshot.exerciseCount, 5)
    }

    func testRunningWorkoutWinsOverPlanAndTrained() {
        let started = updatedAt.addingTimeInterval(-1800)
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            plannedLabel: "Bench",
            plannedExerciseCount: 4,
            activeWorkoutLabel: "Squat",
            activeWorkoutStartedAt: started,
            hasActiveWorkout: true,
            trainedLabel: "Deadlift",
            hasTrainedToday: true
        ))
        XCTAssertEqual(snapshot.state, .inProgress)
        XCTAssertEqual(snapshot.activeWorkoutLabel, "Squat")
        XCTAssertEqual(snapshot.activeWorkoutStartedAt, started)
        XCTAssertNil(snapshot.sessionLabel)
        XCTAssertNil(snapshot.exerciseCount)
    }

    func testUnlabelledRunningWorkoutIsStillInProgress() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            hasActiveWorkout: true
        ))
        XCTAssertEqual(snapshot.state, .inProgress)
        XCTAssertNil(snapshot.activeWorkoutLabel)
    }

    func testPausedRunningWorkoutCarriesPausedFlag() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            activeWorkoutLabel: "Squat",
            hasActiveWorkout: true,
            isPaused: true
        ))
        XCTAssertEqual(snapshot.state, .inProgress)
        XCTAssertEqual(snapshot.isPaused, true)
        XCTAssertEqual(snapshot.activeWorkoutLabel, "Squat")
    }

    func testReadyWinsOverTrainedAndTrainedAloneMaps() {
        let both = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            plannedLabel: "Bench",
            plannedExerciseCount: 4,
            trainedLabel: "Squat",
            hasTrainedToday: true
        ))
        XCTAssertEqual(both.state, .ready)

        let trained = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            trainedLabel: "Squat",
            hasTrainedToday: true
        ))
        XCTAssertEqual(trained.state, .trained)
        XCTAssertEqual(trained.sessionLabel, "Squat")
    }

    func testBlankCopyAndNonPositiveCountsAreDropped() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            coaching: CoachingCue(title: "  ", body: ""),
            plannedLabel: " ",
            plannedExerciseCount: 0
        ))
        XCTAssertEqual(snapshot.state, .noSession)
        XCTAssertNil(snapshot.coachingTitle)
        XCTAssertNil(snapshot.coachingBody)
    }

    // MARK: - No sensitive fields

    func testEncodedSnapshotCarriesOnlyTheDisplayFields() throws {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            coaching: CoachingCue(
                reasonCode: "illness_recovery",
                title: "Ease back in",
                body: "Keep the session as written."
            ),
            plannedLabel: "Squat",
            plannedExerciseCount: 5,
            activeWorkoutLabel: "Squat",
            activeWorkoutStartedAt: updatedAt,
            hasActiveWorkout: true
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let allowedKeys: Set<String> = [
            "schemaVersion", "updatedAt", "serverDate", "state", "sessionLabel",
            "exerciseCount", "coachingTitle", "coachingBody", "activeWorkoutLabel",
            "activeWorkoutStartedAt", "isPaused",
        ]
        XCTAssertTrue(Set(object.keys).isSubset(of: allowedKeys))
        // The cue's reason code never crosses into the shared store, and neither does any
        // illness, injury, health or credential vocabulary.
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["illness", "injury", "health", "token", "credential", "reason"] {
            XCTAssertFalse(text.contains(forbidden), "snapshot leaked \(forbidden)")
        }
    }

    // MARK: - Encoding and versioning

    func testStoreRoundTrip() {
        let snapshot = make(TodayWidgetSnapshotInputs(
            serverDate: "2026-12-22",
            coaching: CoachingCue(title: "Title", body: "Body"),
            plannedLabel: "Squat",
            plannedExerciseCount: 5
        ))
        TodayWidgetSnapshotStore.save(snapshot, to: defaults)
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults), snapshot)
        TodayWidgetSnapshotStore.clear(from: defaults)
        XCTAssertNil(TodayWidgetSnapshotStore.load(from: defaults))
    }

    func testFutureSchemaVersionIsTreatedAsAbsent() throws {
        let future = TodayWidgetSnapshot(
            schemaVersion: TodayWidgetSnapshot.currentSchemaVersion + 1,
            updatedAt: updatedAt,
            serverDate: "2026-12-22",
            state: .ready,
            sessionLabel: "Squat",
            exerciseCount: 5,
            coachingTitle: nil,
            coachingBody: nil,
            activeWorkoutLabel: nil,
            activeWorkoutStartedAt: nil
        )
        TodayWidgetSnapshotStore.save(future, to: defaults)
        XCTAssertNil(TodayWidgetSnapshotStore.load(from: defaults))
    }

    func testCorruptPayloadIsTreatedAsAbsent() {
        defaults.set(Data("not json".utf8), forKey: SharedDefaultsKeys.todayWidgetSnapshot)
        XCTAssertNil(TodayWidgetSnapshotStore.load(from: defaults))
    }

    func testVersionOneFixtureDecodes() throws {
        let json = """
        {"schemaVersion":1,"updatedAt":"2026-12-22T08:00:00Z","serverDate":"2026-12-22",\
        "state":"ready","sessionLabel":"Squat","exerciseCount":5,\
        "coachingTitle":"Title","coachingBody":"Body"}
        """
        defaults.set(Data(json.utf8), forKey: SharedDefaultsKeys.todayWidgetSnapshot)
        let snapshot = try XCTUnwrap(TodayWidgetSnapshotStore.load(from: defaults))
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.sessionLabel, "Squat")
        XCTAssertNil(snapshot.activeWorkoutLabel)
        XCTAssertNil(snapshot.isPaused)
    }

    // MARK: - Coordinator

    func testCoordinatorPublishesAndReloads() {
        var reloads = 0
        let coordinator = makeCoordinator(reloads: { reloads += 1 })
        coordinator.publish(TodayWidgetPublishState(
            serverDate: "2026-12-22",
            coaching: CoachingCue(title: "Title", body: "Body"),
            plannedLabel: "Squat",
            plannedExerciseCount: 5,
            plannedForDate: "2026-12-22"
        ))
        let snapshot = TodayWidgetSnapshotStore.load(from: defaults)
        XCTAssertEqual(snapshot?.state, .ready)
        XCTAssertEqual(snapshot?.updatedAt, updatedAt)
        XCTAssertEqual(reloads, 1)
    }

    func testCoordinatorDropsAPlanForAnotherDate() {
        let coordinator = makeCoordinator(reloads: {})
        coordinator.publish(TodayWidgetPublishState(
            serverDate: "2026-12-22",
            plannedLabel: "Squat",
            plannedExerciseCount: 5,
            plannedForDate: "2026-12-21"
        ))
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.state, .noSession)
    }

    func testCoordinatorSkipsUnchangedRepublishThenRefreshesStamp() {
        var reloads = 0
        var clock = updatedAt
        let coordinator = TodayWidgetCoordinator(
            defaults: defaults,
            reloadTimelines: { reloads += 1 },
            now: { clock }
        )
        let state = TodayWidgetPublishState(serverDate: "2026-12-22")
        coordinator.publish(state)
        clock = updatedAt.addingTimeInterval(60)
        coordinator.publish(state)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.updatedAt, updatedAt)
        clock = updatedAt.addingTimeInterval(3600)
        coordinator.publish(state)
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.updatedAt, clock)
    }

    func testFinishedWorkoutReadsTrainedAndSurvivesRefreshBeforeHistoryCatchesUp() {
        let coordinator = makeCoordinator(reloads: {})
        coordinator.publish(TodayWidgetPublishState(
            serverDate: "2026-12-22",
            finishedWorkout: workout(status: "completed")
        ))
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.state, .trained)
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.sessionLabel, "Squat")
        // A refresh with no plan, no active workout and history not yet loaded keeps trained
        // for the same server date instead of flipping back to no session.
        coordinator.publish(TodayWidgetPublishState(serverDate: "2026-12-22"))
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.state, .trained)
        // The next server date starts clean.
        coordinator.publish(TodayWidgetPublishState(serverDate: "2026-12-23"))
        XCTAssertEqual(TodayWidgetSnapshotStore.load(from: defaults)?.state, .noSession)
    }

    func testActiveWorkoutPublishesLabelAndStart() {
        let coordinator = makeCoordinator(reloads: {})
        coordinator.publish(TodayWidgetPublishState(
            serverDate: "2026-12-22",
            activeWorkout: workout(status: "in_progress")
        ))
        let snapshot = TodayWidgetSnapshotStore.load(from: defaults)
        XCTAssertEqual(snapshot?.state, .inProgress)
        XCTAssertEqual(snapshot?.activeWorkoutLabel, "Squat")
        XCTAssertEqual(
            snapshot?.activeWorkoutStartedAt,
            ServerClock.parse("2026-12-22T07:30:00Z")
        )
    }

    func testPausedActiveWorkoutPublishesPausedFlag() {
        let coordinator = makeCoordinator(reloads: {})
        coordinator.publish(TodayWidgetPublishState(
            serverDate: "2026-12-22",
            activeWorkout: workout(status: "in_progress"),
            isPaused: true
        ))
        let snapshot = TodayWidgetSnapshotStore.load(from: defaults)
        XCTAssertEqual(snapshot?.state, .inProgress)
        XCTAssertEqual(snapshot?.isPaused, true)
    }

    func testClearDropsTheSnapshotAndReloads() {
        var reloads = 0
        let coordinator = makeCoordinator(reloads: { reloads += 1 })
        coordinator.publish(TodayWidgetPublishState(serverDate: "2026-12-22"))
        coordinator.clear()
        XCTAssertNil(TodayWidgetSnapshotStore.load(from: defaults))
        XCTAssertEqual(reloads, 2)
    }

    func testMissingAppGroupDefaultsIsANoOp() {
        var reloads = 0
        let coordinator = TodayWidgetCoordinator(
            defaults: nil,
            reloadTimelines: { reloads += 1 },
            now: { self.updatedAt }
        )
        coordinator.publish(TodayWidgetPublishState(serverDate: "2026-12-22"))
        XCTAssertEqual(reloads, 0)
    }

    // MARK: - Helpers

    private func make(_ inputs: TodayWidgetSnapshotInputs) -> TodayWidgetSnapshot {
        TodayWidgetSnapshot.make(inputs: inputs, updatedAt: updatedAt)
    }

    private func makeCoordinator(reloads: @escaping () -> Void) -> TodayWidgetCoordinator {
        TodayWidgetCoordinator(
            defaults: defaults,
            reloadTimelines: reloads,
            now: { self.updatedAt }
        )
    }

    private func workout(status: String) -> WorkoutDetail {
        WorkoutDetail(
            workoutId: "workout-1",
            prescriptionId: "plan-1",
            forDate: "2026-12-22",
            sessionType: "squat",
            status: status,
            plan: PrescriptionPlan(
                forDate: "2026-12-22",
                sessionType: "squat",
                sessionLabel: "Squat",
                items: [],
                warnings: [],
                issues: []
            ),
            sets: [],
            forms: [],
            elapsedSeconds: 0,
            sessionRpe: nil,
            startedAt: "2026-12-22T07:30:00Z"
        )
    }
}
