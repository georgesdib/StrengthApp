import Foundation
import StrengthCore

/// The reference bundle as persisted on disk, tagged with the server identity it belongs to.
struct CachedReferenceBundle: Codable {
    let serverId: String
    let fetchedAt: Date
    let bundle: ReferenceBundle
}

/// Disk cache for the exercise-reference bundle (plan §22.5 P0c).
///
/// One bundle per server identity: the same server reached through Home or the remote address is
/// one download, not two. It is display data, never training authority, and it is excluded from
/// backups because the next download rebuilds it.
struct ExerciseReferenceCache {
    /// How long a bundle is used before a new download replaces it, when nothing else forces a
    /// refresh. The server also marks a bundle stale while it rebuilds; this is the client's own
    /// bound on silence between plan issues.
    static let ttl: TimeInterval = 6 * 60 * 60

    let fileURL: URL

    init(fileURL: URL = ExerciseReferenceCache.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("StrengthApp", isDirectory: true)
            .appendingPathComponent("exercise-references.json")
    }

    /// Load the bundle for one server, or nil when there is none, it belongs to another server,
    /// or an older file shape cannot be read.
    func load(serverId: String) -> CachedReferenceBundle? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cached = try? decoder.decode(CachedReferenceBundle.self, from: data),
              cached.serverId == serverId else {
            return nil
        }
        return cached
    }

    /// Write the bundle atomically, excluding it from backups.
    func save(_ bundle: ReferenceBundle, fetchedAt: Date = Date()) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(
            CachedReferenceBundle(
                serverId: bundle.serverId,
                fetchedAt: fetchedAt,
                bundle: bundle
            )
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

/// Where the reference download is, for the one screen that shows it.
enum ReferenceCaptureState: Equatable {
    case idle
    case running(done: Int, total: Int)
    case finished(at: Date, failed: Int)
}
