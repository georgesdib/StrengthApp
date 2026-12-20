import XCTest
@testable import StrengthApp

/// Persistence of an in-progress set draft across a simulated app termination.
@MainActor
final class WorkoutDraftStoreTests: XCTestCase {
    func testDraftSurvivesRelaunch() {
        let suite = "WorkoutDraftStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "bench_press|0"
        let draft = sampleDraft()

        let store = WorkoutDraftStore(workoutId: "workout-1", defaults: defaults)
        store.drafts[key] = draft

        let relaunched = WorkoutDraftStore(workoutId: "workout-1", defaults: defaults)
        XCTAssertEqual(relaunched.draft(for: key), draft)
    }

    func testDraftsAreScopedToTheirWorkout() {
        let suite = "WorkoutDraftStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "squat|1"
        let draft = sampleDraft()

        let store = WorkoutDraftStore(defaults: defaults)
        store.bind(workoutId: "workout-1")
        store.set(draft, for: key)
        store.bind(workoutId: "workout-2")
        XCTAssertNil(store.draft(for: key))

        store.bind(workoutId: "workout-1")
        XCTAssertEqual(store.draft(for: key), draft)
    }

    func testClearRemovesThePersistedDrafts() {
        let suite = "WorkoutDraftStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "deadlift|0"

        let store = WorkoutDraftStore(workoutId: "workout-1", defaults: defaults)
        store.set(sampleDraft(), for: key)
        store.clear()

        let relaunched = WorkoutDraftStore(workoutId: "workout-1", defaults: defaults)
        XCTAssertNil(relaunched.draft(for: key))
    }

    /// A draft with every captured field set, including the rep-velocity disclosure.
    private func sampleDraft() -> WorkoutDraftStore.Draft {
        WorkoutDraftStore.Draft(
            loadText: "82.5",
            repsText: "5",
            rirText: "2",
            velocityText: "0.62",
            repVelocityText: "0.64, 0.61",
            showingRepVelocity: true,
            planSetIndex: 2
        )
    }
}
