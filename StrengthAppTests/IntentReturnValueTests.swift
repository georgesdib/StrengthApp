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
    }

    func testSiriToolIntentTypesAreRegistered() throws {
        guard #available(iOS 27.3, *) else {
            throw XCTSkip("ToolIntent conformance requires iOS 27.3 or later.")
        }
        requireToolIntent(TrainingOverviewIntent())
        requireToolIntent(LastWorkoutIntent())
        requireToolIntent(AverageSessionDurationIntent())
        requireToolIntent(ExerciseProgressionIntent())
        requireToolIntent(WeeklyReviewIntent())
        requireToolIntent(StartWorkoutShortcutIntent())
        requireToolIntent(FinishWorkoutShortcutIntent())
        requireToolIntent(LogSetIntent())
        requireToolIntent(CorrectSetIntent())
        requireToolIntent(RemoveSetIntent())
        requireToolIntent(RecordFormIntent())
        requireToolIntent(FinishWorkoutIntent())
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

    func testExerciseProgressionWithoutAResolvedExerciseAsksForClarification() async throws {
        let provider = StubIntentProvider()
        IntentServices.register(provider)

        let result = try await ExerciseProgressionIntent().perform()

        XCTAssertEqual(result.value, "Name an exercise, for example your main lift.")
        XCTAssertTrue(provider.progressionCalls.isEmpty)
    }

    private func requireStringOutput<I: AppIntent>(_: I) where I.PerformResult: ReturnsValue<String> {}

    private func decodeWorkout(_ json: String) throws -> WorkoutDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(WorkoutDetail.self, from: Data(json.utf8))
    }

    @available(iOS 27.3, *)
    private func requireToolIntent<I: ToolIntent>(_: I) {}
}
