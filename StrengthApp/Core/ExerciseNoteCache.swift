import Foundation

/// The acknowledged exercise setup notes for one server.
struct CachedExerciseNotes: Codable {
    let serverId: String
    let notes: [String: String]
}

/// Disk cache for acknowledged exercise setup notes.
///
/// The reference bundle also carries notes, but its entries only exist after a full download. This
/// small cache keeps an acknowledged local note visible after a relaunch even when the bundle
/// has no entry for that exercise yet. Pending journal saves are overlaid by
/// `PendingMutationCoordinator` and are never written here until the server acknowledges them.
struct ExerciseNoteCache {
    let fileURL: URL

    init(fileURL: URL = ExerciseNoteCache.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthApp", isDirectory: true)
            .appendingPathComponent("exercise-notes.json")
    }

    /// The cached notes for one server, or an empty map when there is none or it belongs to a
    /// different server.
    func load(serverId: String) -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let cached = try? JSONDecoder().decode(CachedExerciseNotes.self, from: data),
              cached.serverId == serverId else { return [:] }
        return cached.notes
    }

    /// Write one server's notes atomically, excluding them from backups.
    func save(serverId: String, notes: [String: String]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(
            CachedExerciseNotes(serverId: serverId, notes: notes)
        )
        try data.write(to: fileURL, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = fileURL
        try? mutableURL.setResourceValues(values)
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
