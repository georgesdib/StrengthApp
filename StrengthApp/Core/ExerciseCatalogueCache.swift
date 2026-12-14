import Foundation
import StrengthCore

/// The exercise catalogue as persisted on disk, tagged with the server it came from so a
/// reconfigured client never shows another server's exercises.
struct CachedExerciseCatalogue: Codable, Equatable {
    /// The server identity, or the address when a server predates it.
    let scope: String
    let fetchedAt: Date
    let exercises: [ExerciseOption]
}

/// Disk cache for the exercise picker. The list is a naming/selection aid, never training
/// authority: an offline client may browse and choose an exercise, but plan edits still require
/// the server.
struct ExerciseCatalogueCache {
    let fileURL: URL

    init(fileURL: URL = ExerciseCatalogueCache.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthApp", isDirectory: true)
            .appendingPathComponent("exercise-catalogue.json")
    }

    func load(scope: String) -> CachedExerciseCatalogue? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cached = try? decoder.decode(CachedExerciseCatalogue.self, from: data),
              cached.scope == scope else {
            return nil
        }
        return cached
    }

    func save(
        scope: String,
        exercises: [ExerciseOption],
        fetchedAt: Date = Date()
    ) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(
            CachedExerciseCatalogue(
                scope: scope,
                fetchedAt: fetchedAt,
                exercises: exercises
            )
        )
        try data.write(to: fileURL, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
