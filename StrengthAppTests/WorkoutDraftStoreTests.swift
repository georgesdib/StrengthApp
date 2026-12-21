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

    func testExpiredWorkoutDraftKeysArePrunedOnStoreCreation() throws {
        let suite = "WorkoutDraftStoreTests-\\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        struct Persisted: Encodable {
            let workoutId: String
            let drafts: [String: WorkoutDraftStore.Draft]
            let updatedAt: Date
        }
        let expiredKey = "workoutDrafts-expired"
        let storageKey = "workoutDrafts.workout-old"
        let payload = Persisted(
            workoutId: "workout-old",
            drafts: ["squat|0": sampleDraft()],
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        defaults.set(try JSONEncoder().encode(payload), forKey: storageKey)

        _ = WorkoutDraftStore(workoutId: "workout-new", defaults: defaults)

        XCTAssertNil(defaults.object(forKey: storageKey))
        XCTAssertNil(defaults.object(forKey: expiredKey))
    }

    func testDraftStoreCapsAbandonedWorkoutKeys() throws {
        let suite = "WorkoutDraftStoreTests-\\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        struct Persisted: Encodable {
            let workoutId: String
            let drafts: [String: WorkoutDraftStore.Draft]
            let updatedAt: Date
        }
        let now = Date()
        for index in 0..<40 {
            let workoutId = "workout-\\(index)"
            let payload = Persisted(
                workoutId: workoutId,
                drafts: ["squat|0": sampleDraft()],
                updatedAt: now.addingTimeInterval(Double(index))
            )
            defaults.set(
                try JSONEncoder().encode(payload),
                forKey: "workoutDrafts.\\(workoutId)"
            )
        }

        _ = WorkoutDraftStore(workoutId: "workout-current", defaults: defaults)

        let remaining = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix("workoutDrafts.")
        }
        XCTAssertLessThanOrEqual(remaining.count, 32)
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
