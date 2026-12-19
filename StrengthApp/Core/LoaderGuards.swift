import Foundation

/// One authenticated read's ticket: the session it started under and the latest request for that
/// loader key.
struct LoaderTicket: Equatable, Sendable {
    let key: String
    let request: Int
    let session: Int
}

/// Tracks session generations and latest-request tokens for authenticated loaders.
///
/// A loader captures a ticket when it starts and only applies its result, error, loading flag or
/// credential invalidation while that ticket is still current. A newer request for the same key,
/// or any pairing/session replacement, makes the older ticket stale.
@MainActor
final class LoaderGuards {
    private var sessionGeneration = 0
    private var latest: [String: Int] = [:]

    /// Starts a new session generation, invalidating every loader ticket.
    func sessionChanged() {
        sessionGeneration &+= 1
    }

    /// Starts a new request for one loader key, superseding its previous request.
    func begin(_ key: String) -> LoaderTicket {
        let request = (latest[key] ?? 0) &+ 1
        latest[key] = request
        return LoaderTicket(key: key, request: request, session: sessionGeneration)
    }

    /// Whether a request is still the latest for its key in the current session.
    func isCurrent(_ ticket: LoaderTicket) -> Bool {
        ticket.session == sessionGeneration && latest[ticket.key] == ticket.request
    }
}
