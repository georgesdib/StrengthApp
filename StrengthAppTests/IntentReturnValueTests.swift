import AppIntents
import XCTest

@testable import StrengthApp
import StrengthCore
import StrengthIntents

@MainActor
final class IntentReturnValueTests: XCTestCase {
    /// Every Shortcuts action exposes its answer as a String output, not only as a dialog.
    /// This is a compile-time guard: dropping `ReturnsValue<String>` from one of these intents
    /// breaks the corresponding line.
    func testPhoneIntentsReturnTheirAnswerAsText() {
        requireStringOutput(TrainingOverviewIntent())
        requireStringOutput(LastWorkoutIntent())
        requireStringOutput(AverageSessionDurationIntent())
        requireStringOutput(AverageSessionDuration12WeeksIntent())
        requireStringOutput(ExerciseProgressionIntent())
        requireStringOutput(WeeklyReviewIntent())
        requireStringOutput(StartWorkoutShortcutIntent())
        requireStringOutput(FinishWorkoutShortcutIntent())
        requireStringOutput(LogSetIntent())
        requireStringOutput(CorrectSetIntent())
        requireStringOutput(RemoveSetIntent())
        requireStringOutput(RecordFormIntent())
        requireStringOutput(FinishWorkoutIntent())
        requireStringOutput(ScheduledDeloadIntent())
        requireStringOutput(PlanSettingsIntent())
        requireStringOutput(SubstituteWorkoutExerciseIntent())
        requireStringOutput(AddWorkoutExerciseIntent())
    }

    func testSiriToolIntentTypesAreRegistered() throws {
        requireToolIntent(TrainingOverviewToolIntent())
        requireToolIntent(ModelEstimateIntent())
        requireToolIntent(LastWorkoutToolIntent())
        requireToolIntent(AverageSessionDurationToolIntent())
        requireToolIntent(ExerciseProgressionToolIntent())
        requireToolIntent(WeeklyReviewToolIntent())
        requireToolIntent(StartWorkoutShortcutIntent())
        requireToolIntent(FinishWorkoutShortcutIntent())
        requireToolIntent(LogSetIntent())
        requireToolIntent(CorrectSetIntent())
        requireToolIntent(RemoveSetIntent())
        requireToolIntent(RecordFormIntent())
        requireToolIntent(FinishWorkoutIntent())
        requireToolIntent(ScheduledDeloadIntent())
        requireToolIntent(PlanSettingsIntent())
        requireToolIntent(SubstituteWorkoutExerciseIntent())
        requireToolIntent(AddWorkoutExerciseIntent())
    }

    func testPlanSettingsIntentPreservesUnmentionedValues() throws {
        let current = PlanSettings(
            sessionType: "hinge",
            minimumSession: false,
            topSetIntent: .preferred,
            techniqueThrottle: true
        )

        let updated = try SiriPlanSettingsIntentSupport.updating(
            current,
            sessionType: nil,
            minimumSession: true,
            minimumTargetMinutes: 45,
            topSetStructure: nil,
            techniqueThrottle: nil
        )

        XCTAssertEqual(updated.sessionType, "hinge")
        XCTAssertTrue(updated.minimumSession)
        XCTAssertEqual(updated.minimumTargetMinutes, 45)
        XCTAssertEqual(updated.topSetIntent, .preferred)
        XCTAssertTrue(updated.techniqueThrottle)
    }

    func testPlanSettingsIntentRejectsUnconfiguredMinimumTargets() {
        XCTAssertThrowsError(
            try SiriPlanSettingsIntentSupport.updating(
                PlanSettings(),
                sessionType: nil,
                minimumSession: true,
                minimumTargetMinutes: 40,
                topSetStructure: nil,
                techniqueThrottle: nil
            )
        ) { error in
            XCTAssertEqual(error as? SiriPlanSettingsIntentError, .invalidMinimumTarget)
        }
    }

    func testPlanSettingsIntentRequiresATargetWhenEnablingMinimumSession() {
        XCTAssertThrowsError(
            try SiriPlanSettingsIntentSupport.updating(
                PlanSettings(),
                sessionType: nil,
                minimumSession: true,
                minimumTargetMinutes: nil,
                topSetStructure: nil,
                techniqueThrottle: nil
            )
        ) { error in
            XCTAssertEqual(error as? SiriPlanSettingsIntentError, .minimumTargetRequired)
        }
    }

    func testPlanSettingsIntentUsesTheExistingSessionAndTopSetValues() throws {
        let updated = try SiriPlanSettingsIntentSupport.updating(
            PlanSettings(),
            sessionType: .benchAndHinge,
            minimumSession: nil,
            minimumTargetMinutes: nil,
            topSetStructure: .straightSets,
            techniqueThrottle: false
        )

        XCTAssertEqual(updated.sessionType, "bench_hinge")
        XCTAssertEqual(updated.topSetIntent, .off)
        XCTAssertFalse(updated.techniqueThrottle)
        XCTAssertEqual(SiriDeloadChoice.deferDecision.rawValue, "defer")
    }

    func testExecutionIntentKeepsRepeatedPlannedRowsAmbiguous() {
        let rows = [
            executionRow(kind: .planned, planItemIndex: 0, exerciseId: "bench_press"),
            executionRow(kind: .planned, planItemIndex: 1, exerciseId: "bench_press"),
            executionRow(kind: .added, planItemIndex: nil, exerciseId: "bench_press"),
        ]

        let matches = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: "bench_press",
            in: rows
        )

        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.compactMap(\.planItemIndex), [0, 1])
    }

    func testSharedAnswerUsesTheTextAsItsOutput() {
        let answer = IntentAnswer.text("Workout started.")

        XCTAssertEqual(answer.value, "Workout started.")
    }

    func testSetResolutionUsesOnlyTheServerIssuedSetFromTheExistingFixture() throws {
        let workout = try decodeWorkout(Fixtures.workoutWithSet)
        let recorded = try XCTUnwrap(workout.sets?.first)
        let serverSetID = try XCTUnwrap(recorded.setId)

        let matches = WorkoutWriteIntentSupport.matchingServerSets(
            in: workout,
            exerciseId: recorded.exerciseId,
            loadKg: recorded.loadKg,
            reps: recorded.reps,
            rir: recorded.rir
        )

        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.setId, serverSetID)
        XCTAssertGreaterThan(serverSetID, 0)
    }

    func testCorrectionRequestPreservesUnchangedFixtureValuesAndVelocity() throws {
        let workout = try decodeWorkout(Fixtures.workoutWithSet)
        let recorded = try XCTUnwrap(workout.sets?.first)
        let serverSetID = try XCTUnwrap(recorded.setId)

        let correction = try XCTUnwrap(
            WorkoutWriteIntentSupport.correctionRequest(
                for: recorded,
                loadKg: recorded.loadKg,
                reps: nil,
                rir: nil
            )
        )

        XCTAssertEqual(correction.setId, serverSetID)
        XCTAssertEqual(correction.loadKg, recorded.loadKg)
        XCTAssertEqual(correction.reps, recorded.reps)
        XCTAssertEqual(correction.rir, recorded.rir)
        XCTAssertEqual(correction.velocityMps, recorded.velocity)
    }

    func testSharedWritePathAcceptsAWorkoutStartedByThePairedWatch() async throws {
        let (model, defaults, suite) = await pairedModel(
            workout: Fixtures.watchOwnedWorkout,
            watchLink: watchLink(revoked: false)
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )

        XCTAssertEqual(workout.workoutId, "workout-1")
        XCTAssertEqual(workout.ownerDeviceId, "watch-1")
    }

    func testSharedWritePathRejectsAWorkoutFromOutsideTheCurrentPairing() async throws {
        let foreignWorkout = Fixtures.workoutInProgress.replacingOccurrences(
            of: #""owner_device_id": "device-1""#,
            with: #""owner_device_id": "foreign-device""#
        )
        let (model, defaults, suite) = await pairedModel(
            workout: foreignWorkout,
            watchLink: watchLink(revoked: false)
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        do {
            _ = try await WorkoutWriteIntentSupport.activeWorkout(
                model: model,
                allowDurableOfflineCapture: false
            )
            XCTFail("A workout started by a device outside the pairing must be rejected.")
        } catch let error as IntentServiceError {
            XCTAssertEqual(
                error,
                .requestFailed(
                    "This workout is not part of the currently paired iPhone and Apple Watch. Nothing was changed."
                )
            )
        }
    }

    func testSharedWritePathAcceptsAWorkoutStartedByAnEarlierRevokedWatch() async throws {
        let (model, defaults, suite) = await pairedModel(
            workout: Fixtures.watchOwnedWorkout,
            watchLink: watchLink(revoked: true)
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )

        XCTAssertEqual(workout.ownerDeviceId, "watch-1")
    }

    func testExerciseProgressionWithoutAResolvedExerciseAsksForClarification() async throws {
        let provider = StubIntentProvider()
        IntentServices.register(provider)

        let result = try await ExerciseProgressionIntent().perform()

        XCTAssertEqual(result.value, "Name an exercise, for example your main lift.")
        XCTAssertTrue(provider.progressionCalls.isEmpty)
    }

    private func requireStringOutput<I: AppIntent>(_: I) where I.PerformResult: ReturnsValue<String> {}

    private func requireDigestCardOutput<I: AppIntent>(_: I)
    where I.PerformResult: ReturnsValue<TrainingDigestCard> {}

    private func executionRow(
        kind: ExecutionRow.Kind,
        planItemIndex: Int?,
        exerciseId: String
    ) -> ExecutionRow {
        ExecutionRow(
            id: "\(kind.rawValue)-\(planItemIndex ?? -1)",
            kind: kind,
            planItemIndex: planItemIndex,
            afterItemIndex: nil,
            exerciseId: exerciseId,
            plannedExerciseId: nil,
            sets: nil,
            loadKg: nil,
            repsLow: nil,
            repsHigh: nil,
            rirTarget: nil,
            groups: [],
            change: nil
        )
    }

    private func decodeWorkout(_ json: String) throws -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
    }

    private func requireToolIntent<I: ToolIntent>(_: I) {}

    private func pairedModel(
        workout: String,
        watchLink: PairedWatch
    ) async -> (model: AppModel, defaults: UserDefaults, suite: String) {
        let suite = "com.georgesdibpersonalteam.StrengthApp.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = PairedStore(defaults: defaults)
        store.serverURL = "http://127.0.0.1:8000"
        store.device = PairingDevice(deviceID: "device-1", label: "iPhone")
        store.watchLink = watchLink
        let today = #"{"date":"2026-11-07","active_workout":\#(workout)}"#
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/bootstrap":
                return (200, Data(Fixtures.bootstrapPhase2.utf8))
            case "/api/ios/v1/today":
                return (200, Data(today.utf8))
            default:
                return (404, Data())
            }
        }
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-pairing-capture-\(UUID().uuidString).json")
        let model = AppModel(
            client: IOSAPIClient(transport: transport),
            tokens: InMemoryTokenStore(token: "token-abc"),
            store: store,
            healthKitDefaults: defaults,
            offlineStore: OfflineCaptureStore(fileURL: captureURL),
            phoneHealthKitWriter: FakePhoneHealthKitWorkoutWriter()
        )
        await model.onLaunch()
        XCTAssertEqual(model.phase, .paired)
        return (model, defaults, suite)
    }

    private func watchLink(revoked: Bool) -> PairedWatch {
        PairedWatch(
            deviceID: "watch-1",
            label: "Apple Watch",
            epoch: 1,
            ackEpoch: 1,
            configVersion: 1,
            revoked: revoked,
            lastAckAt: nil
        )
    }

    func testReadOnlyToolIntentsReturnDigestCards() {
        requireDigestCardOutput(TrainingOverviewToolIntent())
        requireDigestCardOutput(ModelEstimateIntent())
        requireDigestCardOutput(LastWorkoutToolIntent())
        requireDigestCardOutput(AverageSessionDurationToolIntent())
        requireDigestCardOutput(ExerciseProgressionToolIntent())
        requireDigestCardOutput(WeeklyReviewToolIntent())
    }
}
