import Foundation
import StrengthCore

/// One exercise's reference data as persisted on disk.
///
/// The two responses are stored decoded rather than as raw bytes so a corrupt or reshaped file
/// fails at load time, where the cache can discard it, instead of surfacing as a decode error on
/// the screen that asked for it.
struct CachedExerciseReference: Codable {
    let exerciseId: String
    let fetchedAt: Date
    let detail: ExerciseDetailResponse
    let history: ExerciseHistoryResponse
}

/// The whole reference bundle for one server.
///
/// Keyed by `serverURL` so a reconfigured client never shows another server's data, and versioned
/// so a future shape change can be discarded instead of puzzling over a decode failure.
struct CachedExerciseReferences: Codable {
    let serverURL: String
    let version: Int
    var updatedAt: Date
    var entries: [String: CachedExerciseReference]

    static func empty(serverURL: String, at date: Date = Date()) -> CachedExerciseReferences {
        CachedExerciseReferences(
            serverURL: serverURL,
            version: ExerciseReferenceCache.currentVersion,
            updatedAt: date,
            entries: [:]
        )
    }
}

/// Disk cache of exercise detail and history, captured while the plan was downloaded so the
/// workout screens work with no connection (plan §22.5 P0).
///
/// It is a display cache, never training authority: a missing or stale entry shows the empty
/// state, and the server remains the only source of truth. Entries are fetched incrementally —
/// one that is still inside `ttl` is not downloaded again — because a full library is a few
/// hundred requests and bandwidth is not the cost, round trips are.
struct ExerciseReferenceCache {
    /// Bump when the stored shape changes; an older bundle is discarded on load.
    static let currentVersion = 1

    /// How long one exercise's detail and history stay usable before the next capture re-reads
    /// them. A week keeps a plan issued on Monday useful on Friday without re-downloading the
    /// library every session.
    static let ttl: TimeInterval = 7 * 24 * 60 * 60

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

    /// Load the bundle for one server, or an empty bundle when there is none, it belongs to
    /// another server, or it cannot be read.
    func load(serverURL: String, now: Date = Date()) -> CachedExerciseReferences {
        guard let data = try? Data(contentsOf: fileURL) else {
            return .empty(serverURL: serverURL, at: now)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let bundle = try? decoder.decode(CachedExerciseReferences.self, from: data),
              bundle.serverURL == serverURL,
              bundle.version == Self.currentVersion else {
            return .empty(serverURL: serverURL, at: now)
        }
        return bundle
    }

    /// Write the bundle atomically and keep it out of iCloud/iTunes backups.
    ///
    /// The file is derived data that the next plan download can rebuild, and it holds exercise
    /// history; neither belongs in a backup the athlete may restore onto another phone.
    func save(_ bundle: CachedExerciseReferences) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(bundle)
        try data.write(to: fileURL, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = fileURL
        try? mutableURL.setResourceValues(values)
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Whether one entry still satisfies the capture without another round trip.
    static func isFresh(_ entry: CachedExerciseReference, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.fetchedAt) < ttl
    }
}
/// Where the plan-download reference capture is, for the one screen that shows it.
enum ReferenceCaptureState: Equatable {
    case idle
    case running(done: Int, total: Int)
    case finished(at: Date, failed: Int)
}
