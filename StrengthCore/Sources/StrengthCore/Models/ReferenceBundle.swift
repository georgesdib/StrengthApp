import Foundation

/// The whole exercise-reference bundle: one server-built download for the library.
///
/// The phone used to fetch detail and history per exercise, which was bound by round trips and
/// ran again whenever the same server was reached through another address. The server now
/// assembles this once, keyed by its own identity (plan §22.5 P0c).
public struct ReferenceBundle: Codable {
    public let bundleVersion: String
    public let serverId: String
    public let asOf: String
    public var entries: [String: ReferenceBundleEntry]
    /// Set by the server when it is serving a bundle it is already rebuilding. The data is still
    /// usable; it is simply one session behind.
    public let stale: Bool?
    /// True when the response carries only the entries that changed since the caller as_of,
    /// so the client merges instead of replacing.
    public let delta: Bool?
    /// Exercise ids the server no longer has, dropped when a delta is merged.
    public let removed: [String]?

    public init(
        bundleVersion: String,
        serverId: String,
        asOf: String,
        entries: [String: ReferenceBundleEntry],
        stale: Bool? = nil,
        delta: Bool? = nil,
        removed: [String]? = nil
    ) {
        self.bundleVersion = bundleVersion
        self.serverId = serverId
        self.asOf = asOf
        self.entries = entries
        self.stale = stale
        self.delta = delta
        self.removed = removed
    }
}

/// One exercise's reference data inside the bundle.
public struct ReferenceBundleEntry: Codable {
    public let detail: ExerciseDetailResponse
    public let history: ExerciseHistoryResponse

    public init(detail: ExerciseDetailResponse, history: ExerciseHistoryResponse) {
        self.detail = detail
        self.history = history
    }
}
