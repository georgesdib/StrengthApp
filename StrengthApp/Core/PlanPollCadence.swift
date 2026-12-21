/// Poll cadence for a prescription request that is still building on the server.
///
/// The server's `retry_after_ms` guidance is treated as a floor: a longer backoff is
/// honoured, a shorter one never speeds polling past the client cadence, and an absurd
/// value is clamped so the progress card cannot appear stuck.
enum PlanPollCadence {
    /// Poll interval in milliseconds for a request that has been in flight for `elapsedSeconds`.
    ///
    /// - Parameters:
    ///   - elapsedSeconds: Whole seconds since the request started.
    ///   - retryAfterMs: Optional server guidance from the acknowledgement or plan state.
    /// - Returns: The poll interval in milliseconds.
    static func intervalMs(elapsedSeconds: Int, retryAfterMs: Int? = nil) -> Int {
        let cadence: Int
        if elapsedSeconds < 10 { cadence = 1_000 }
        else if elapsedSeconds < 60 { cadence = 2_000 }
        else if elapsedSeconds < 300 { cadence = 5_000 }
        else { cadence = 10_000 }
        guard let retryAfterMs else { return cadence }
        return min(max(cadence, retryAfterMs), 30_000)
    }
}
