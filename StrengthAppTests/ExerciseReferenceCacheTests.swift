import XCTest
@testable import StrengthApp
import StrengthCore

/// The reference bundle is what makes exercise detail and history readable offline. Its rules are
/// small but load-bearing: one server's bundle must never appear under another, and a stored
/// bundle must survive a round trip intact.
@MainActor
final class ExerciseReferenceCacheTests: XCTestCase {
    private var fileURL: URL!
    private var cache: ExerciseReferenceCache!

    override func setUp() async throws {
        try await super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("reference-cache-\(UUID().uuidString).json")
        cache = ExerciseReferenceCache(fileURL: fileURL)
    }

    override func tearDown() async throws {
        cache.clear()
        try await super.tearDown()
    }

    func testBundleRoundTripsForItsOwnServer() throws {
        try cache.save(try ReferenceFixture.bundle(serverId: "server-a"))

        let loaded = try XCTUnwrap(cache.load(serverId: "server-a"))

        XCTAssertEqual(loaded.serverId, "server-a")
        XCTAssertEqual(loaded.bundle.entries.count, 1)
        let entry = try XCTUnwrap(loaded.bundle.entries["competition_squat"])
        XCTAssertEqual(entry.detail.exercise.id, "competition_squat")
        XCTAssertEqual(entry.history.sessions.count, 1)
    }

    func testAnotherServersBundleIsNotReused() throws {
        try cache.save(try ReferenceFixture.bundle(serverId: "server-a"))

        XCTAssertNil(cache.load(serverId: "server-b"))
    }

    func testClearRemovesTheBundle() throws {
        try cache.save(try ReferenceFixture.bundle(serverId: "server-a"))

        cache.clear()

        XCTAssertNil(cache.load(serverId: "server-a"))
    }

    func testExerciseNoteCacheRoundTripsAndIsScopedToItsServer() throws {
        let noteURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("exercise-notes-\(UUID().uuidString).json")
        let noteCache = ExerciseNoteCache(fileURL: noteURL)
        defer { noteCache.clear() }

        try noteCache.save(
            serverId: "server-a",
            notes: ["competition_squat": "rack pin 7"]
        )

        XCTAssertEqual(
            noteCache.load(serverId: "server-a"),
            ["competition_squat": "rack pin 7"]
        )
        XCTAssertEqual(noteCache.load(serverId: "server-b"), [:])
    }
}

/// The JSON the app decodes for these endpoints, built once here so the cache tests and the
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

    static func bundle(serverId: String = "server-a") throws -> ReferenceBundle {
        let detail = try decoder().decode(
            ExerciseDetailResponse.self, from: Data(detailJSON(id: "competition_squat").utf8)
        )
        let history = try decoder().decode(
            ExerciseHistoryResponse.self, from: Data(historyJSON(id: "competition_squat").utf8)
        )
        return ReferenceBundle(
            bundleVersion: "reference-bundle/v1",
            serverId: serverId,
            asOf: "2026-12-14T08:00:00+00:00",
            entries: [
                "competition_squat": ReferenceBundleEntry(detail: detail, history: history)
            ]
        )
    }
}
