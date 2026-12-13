import XCTest
@testable import StrengthApp
import StrengthCore

/// The reference bundle is what makes exercise detail and history readable offline. Its rules are
/// small but load-bearing: one server's data must never appear under another, and an entry older
/// than the TTL must not pretend to be current.
final class ExerciseReferenceCacheTests: XCTestCase {
    private var fileURL: URL!
    private var cache: ExerciseReferenceCache!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-cache-\(UUID().uuidString).json")
        cache = ExerciseReferenceCache(fileURL: fileURL)
    }

    override func tearDown() {
        cache.clear()
        super.tearDown()
    }

    func testBundleRoundTripsForItsOwnServer() throws {
        let entry = try ReferenceFixture.entry(exerciseId: "competition_squat")
        var bundle = CachedExerciseReferences.empty(serverURL: "http://127.0.0.1:8000")
        bundle.entries["competition_squat"] = entry
        try cache.save(bundle)

        let loaded = cache.load(serverURL: "http://127.0.0.1:8000")

        XCTAssertEqual(loaded.serverURL, "http://127.0.0.1:8000")
        XCTAssertEqual(loaded.version, ExerciseReferenceCache.currentVersion)
        let restored = try XCTUnwrap(loaded.entries["competition_squat"])
        XCTAssertEqual(restored.exerciseId, "competition_squat")
        XCTAssertEqual(restored.history.sessions.count, 1)
        XCTAssertEqual(restored.detail.exercise.id, "competition_squat")
    }

    func testAnotherServersBundleIsDiscardedInsteadOfShown() throws {
        var bundle = CachedExerciseReferences.empty(serverURL: "http://home:8000")
        bundle.entries["competition_squat"] = try ReferenceFixture.entry(
            exerciseId: "competition_squat"
        )
        try cache.save(bundle)

        let loaded = cache.load(serverURL: "http://away:8000")

        XCTAssertTrue(loaded.entries.isEmpty)
        XCTAssertEqual(loaded.serverURL, "http://away:8000")
    }

    func testAnEntryInsideTheWindowIsFreshAndAnOlderOneIsNot() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = try ReferenceFixture.entry(
            exerciseId: "competition_squat",
            fetchedAt: now.addingTimeInterval(-60)
        )
        let stale = try ReferenceFixture.entry(
            exerciseId: "competition_squat",
            fetchedAt: now.addingTimeInterval(-(ExerciseReferenceCache.ttl + 60))
        )

        XCTAssertTrue(ExerciseReferenceCache.isFresh(fresh, now: now))
        XCTAssertFalse(ExerciseReferenceCache.isFresh(stale, now: now))
    }

    func testClearRemovesTheBundle() throws {
        var bundle = CachedExerciseReferences.empty(serverURL: "http://127.0.0.1:8000")
        bundle.entries["competition_squat"] = try ReferenceFixture.entry(
            exerciseId: "competition_squat"
        )
        try cache.save(bundle)

        cache.clear()

        XCTAssertTrue(cache.load(serverURL: "http://127.0.0.1:8000").entries.isEmpty)
    }
}

/// The JSON the app decodes for these two endpoints, built once here so the cache tests and the
/// model tests read the same shape.
enum ReferenceFixture {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    static func detailJSON(id: String) -> String {
        #"{"exercise":{"id":"\#(id)","display":"\#(id)","pattern":null,"source":null},"properties":{},"e1rm_applicable":false,"e1rm":null,"e1rm_reason":null}"#
    }

    static func historyJSON(id: String, sessions: Int = 1) -> String {
        let body = sessions > 0
            ? #"[{"session_id":"session-1","occurred_on":"2026-12-01","session_type":"squat","sets":[{"set_index":1,"load_kg":140,"reps":3,"rir":2}]}]"#
            : "[]"
        return #"{"exercise_id":"\#(id)","included_exercises":[],"limit":20,"offset":0,"total":\#(sessions),"has_more":false,"start":null,"end":null,"sessions":\#(body)}"#
    }

    static func entry(
        exerciseId: String,
        fetchedAt: Date = Date()
    ) throws -> CachedExerciseReference {
        let detail = try decoder().decode(
            ExerciseDetailResponse.self, from: Data(detailJSON(id: exerciseId).utf8)
        )
        let history = try decoder().decode(
            ExerciseHistoryResponse.self, from: Data(historyJSON(id: exerciseId).utf8)
        )
        return CachedExerciseReference(
            exerciseId: exerciseId,
            fetchedAt: fetchedAt,
            detail: detail,
            history: history
        )
    }
}
