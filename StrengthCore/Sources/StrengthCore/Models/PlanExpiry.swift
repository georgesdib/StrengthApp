import Foundation

/// The start window of an issued plan, and the countdown the phone shows for it.
///
/// The server stamps every ready plan with `plan_expires_at`: the later of one hour after
/// it became ready and 22:00 Europe/London on its `for_date` (strength-app#5), so a plan
/// pre-generated at 02:00 lasts the day and a late-evening plan may run past midnight. The
/// server refuses a start recorded outside that window with `410 plan_expired`. The phone
/// keeps no TTL of its own: it shows the time left against the server's stamp and retires
/// the plan when it runs out, instead of leaving a Start affordance the server will reject.
public enum PlanExpiry {
    /// How much time left starts warning the athlete, in seconds.
    public static let warningThreshold: TimeInterval = 15 * 60

    /// Parse the server's ISO-8601 timestamp with or without fractional seconds, accepting
    /// both the `Z` and `+00:00` forms.
    public static func date(from iso: String) -> Date? {
        ServerClock.parse(iso)
    }

    /// Seconds left before the window closes, or nil when the timestamp cannot be read.
    public static func remaining(until iso: String, now: Date = Date()) -> TimeInterval? {
        guard let expiry = date(from: iso) else { return nil }
        return expiry.timeIntervalSince(now)
    }

    /// A compact countdown: `3 h 12 m`, `12 m`, `48 s`; anything at or below zero is `0 s`.
    public static func text(for remaining: TimeInterval) -> String {
        let seconds = max(0, Int(remaining.rounded(.down)))
        if seconds >= 3600 {
            let hours = seconds / 3600
            let minutes = (seconds % 3600) / 60
            return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) m"
        }
        if seconds >= 60 {
            return "\(seconds / 60) m"
        }
        return "\(seconds) s"
    }
}
