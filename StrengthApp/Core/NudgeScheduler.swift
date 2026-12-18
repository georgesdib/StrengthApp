import Foundation
import UserNotifications
import StrengthCore
import StrengthIntelligence

/// The notification centre seam, so scheduling is testable without a real centre.
///
/// Adding reports failure deliberately. A rejected request that is recorded as scheduled is a
/// reminder the athlete never receives and the app never retries.
@MainActor
protocol NudgeCenter: AnyObject {
    func add(_ request: UNNotificationRequest) async throws
    func removePending(withIdentifiers identifiers: [String])
    func pendingIdentifiers() async -> [String]
}

/// The production nudge centre, backed by the system notification centre.
@MainActor
final class LiveNudgeCenter: NudgeCenter {
    private let center = UNUserNotificationCenter.current()

    func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    func removePending(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func pendingIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }
}

/// Schedules the daily reminder.
///
/// A local notification's text is frozen when it is scheduled, so the app renders the message while
/// it is in the foreground and schedules the next occurrences. Rebuilding is idempotent: the horizon
/// is only replaced when the rendered schedule differs, which is why re-arming on every refresh
/// cannot duplicate a notification.
@MainActor
final class NudgeScheduler {
    static let shared = NudgeScheduler()

    static let categoryIdentifier = "nudge"
    static let identifierPrefix = "nudge."
    static let horizon = 7

    private static let lastCompletedKey = "nudge.lastSessionCompletedAt"
    private static let signatureKey = "nudge.scheduleSignature"
    private static let lastOutcomeKey = "nudge.lastComposition"

    private let center: any NudgeCenter
    private let defaults: UserDefaults
    private let generator: any NudgeGenerating
    private let authorizer: any NotificationAuthorizing
    private let calendar: Calendar

    // Defaults are built in the body: a default argument is evaluated outside the actor, which
    // cannot touch the notification centre or the shared authorizer.
    init(
        center: (any NudgeCenter)? = nil,
        defaults: UserDefaults = .standard,
        generator: (any NudgeGenerating)? = nil,
        authorizer: (any NotificationAuthorizing)? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        self.center = center ?? LiveNudgeCenter()
        self.defaults = defaults
        self.generator = generator ?? FoundationNudgeGenerator()
        self.authorizer = authorizer ?? NotificationAuthorizer.shared
        self.calendar = calendar
    }

    var isAuthorized: Bool {
        get async {
            let status = await authorizer.status()
            return status == .authorized || status == .provisional || status == .ephemeral
        }
    }

    func requestAuthorization() async -> Bool {
        await authorizer.ensureAuthorized()
    }

    /// Rebuilds the horizon when the time, the day set, the rendered message or the installed
    /// requests changed.
    ///
    /// The ordering is deliberate and idempotent:
    ///
    /// 1. Authorization gates everything. Without it the existing horizon is cleared and the
    ///    signature forgotten, so a revoked permission cannot leave ghost reminders behind.
    /// 2. Occurrences are rendered and suppression resolved before any system call. Only the
    ///    nearest occurrence that lands today may compose a model message; later days use a live
    ///    cue or the generic copy.
    /// 3. The centre's actual pending identifiers are compared with the intended set. A matching
    ///    signature alone is not enough: requests can disappear after an interrupted rebuild or a
    ///    system-side rejection.
    /// 4. The replacement is installed *before* the old horizon is removed, so a failure leaves
    ///    the previous schedule intact.
    /// 5. The signature is saved last, only after the centre is observed to hold the horizon.
    ///
    /// Every early failure removes only the requests this pass newly installed and returns
    /// without saving the signature; the next refresh therefore retries instead of believing it
    /// is done.
    ///
    /// - Parameters:
    ///   - enabled: The owner's reminder switch.
    ///   - hour: Preferred hour of day in ``calendar``.
    ///   - minute: Preferred minute of the hour.
    ///   - facts: Today's server facts used for suppression, cues and the composed message.
    ///   - now: The reference instant for occurrences and suppression.
    func refresh(enabled: Bool, hour: Int, minute: Int, facts: NudgeFacts?, now: Date = Date()) async {
        // Clearing also forgets the signature, so a later re-enable rebuilds from scratch.
        guard enabled, await isAuthorized else {
            await clear()
            return
        }
        // Ask for extra days because suppression can skip some; the loop stops at the horizon.
        let occurrences = NudgeSchedule.occurrences(
            hour: hour, minute: minute, count: Self.horizon + 3, now: now, calendar: calendar
        )
        var planned: [(date: Date, message: NudgeMessage)] = []
        for date in occurrences where planned.count < Self.horizon {
            if isSuppressed(date, facts: facts, now: now) { continue }
            let message: NudgeMessage
            if planned.isEmpty, let facts, calendar.isDate(date, inSameDayAs: now) {
                // Only the nearest occurrence on today's date may use the model: it is the one
                // whose message is still true when it fires.
                let composition = await NudgeComposer.compose(facts: facts, generator: generator)
                message = composition.message
                record(composition)
            } else if let facts, let cue = facts.cue, cueApplies(cue, to: date, now: now) {
                // A weekly training cue stays true across the days it covers; a one-day cue
                // expires today. This is what keeps later reminders from falling back to the
                // generic "Training check-in" while the week's fact still stands.
                message = NudgeMessage(title: cue.title, body: cue.body, origin: .server)
            } else {
                // Any other day would be quoting facts that are already stale by then.
                message = NudgeCopy.generic()
            }
            planned.append((date, message))
        }

        let signature = signature(hour: hour, minute: minute, planned: planned)
        let expected = Set(planned.map { identifier(for: $0.date) })
        let existing = Set(
            await center.pendingIdentifiers().filter { $0.hasPrefix(Self.identifierPrefix) }
        )
        // A matching signature is not enough: a request can be missing after an interrupted
        // rebuild or a system-side rejection. The horizon counts as complete only when the
        // centre actually holds it.
        if signature == defaults.string(forKey: Self.signatureKey), existing == expected {
            return
        }

        // Add before removing: if the replacement fails, the previous horizon is still there.
        var installed: [String] = []
        do {
            for entry in planned {
                let identifier = identifier(for: entry.date)
                try await center.add(request(for: entry.date, message: entry.message))
                installed.append(identifier)
            }
        } catch {
            // Leave the old schedule in place and do not claim success. Requests that did not
            // exist before are rolled back so the next refresh starts from a known state.
            center.removePending(withIdentifiers: installed.filter { !existing.contains($0) })
            return
        }
        let pending = Set(
            await center.pendingIdentifiers().filter { $0.hasPrefix(Self.identifierPrefix) }
        )
        guard expected.isSubset(of: pending) else {
            // The centre accepted the calls but does not hold the horizon. Retry next time
            // rather than saving a signature that would suppress the rebuild.
            center.removePending(withIdentifiers: installed.filter { !existing.contains($0) })
            return
        }
        // Only now cancel what the new horizon does not want; the centre's pending set decides
        // what is removed, never the intended dates that were not installed.
        center.removePending(withIdentifiers: Array(existing.subtracting(expected)))
        // Saved last: an interrupted rebuild above has already returned without writing this, so
        // the next refresh re-runs instead of trusting a horizon that is not installed.
        defaults.set(signature, forKey: Self.signatureKey)
    }

    /// A completed session silences that day, so a workout at 17:00 does not get nudged at 19:00.
    func recordSessionCompleted(at date: Date = Date()) {
        defaults.set(date, forKey: Self.lastCompletedKey)
    }

    var lastSessionCompletedAt: Date? {
        defaults.object(forKey: Self.lastCompletedKey) as? Date
    }

    /// Why the last reminder said what it said: the model, or the template and the reason.
    var lastOutcomeSummary: String? {
        defaults.string(forKey: Self.lastOutcomeKey)
    }

    private func record(_ composition: NudgeComposition) {
        defaults.set(composition.summary, forKey: Self.lastOutcomeKey)
    }

    func clear() async {
        let existing = await center.pendingIdentifiers().filter { $0.hasPrefix(Self.identifierPrefix) }
        if !existing.isEmpty {
            center.removePending(withIdentifiers: existing)
        }
        defaults.removeObject(forKey: Self.signatureKey)
    }

    // MARK: - Internals

    private func cueApplies(_ cue: CoachingCue, to date: Date, now: Date) -> Bool {
        guard let raw = cue.validUntil, let valid = isoDay(raw) else {
            return calendar.isDate(date, inSameDayAs: now)
        }
        return calendar.startOfDay(for: date) <= calendar.startOfDay(for: valid)
    }

    private func isoDay(_ value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private func isSuppressed(_ date: Date, facts: NudgeFacts?, now: Date) -> Bool {
        if let facts, facts.sessionInProgress, calendar.isDate(date, inSameDayAs: now) {
            return true
        }
        guard let last = lastSessionCompletedAt else { return false }
        return calendar.isDate(date, inSameDayAs: last)
    }

    private func signature(
        hour: Int,
        minute: Int,
        planned: [(date: Date, message: NudgeMessage)]
    ) -> String {
        var parts = ["\(hour):\(minute)"]
        for entry in planned {
            parts.append(dayKey(entry.date) + "|" + entry.message.title + "|" + entry.message.body)
        }
        return parts.joined(separator: "\n")
    }

    private func request(for date: Date, message: NudgeMessage) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        content.sound = .default
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = ["kind": "nudge"]
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: date
        )
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(
            identifier: identifier(for: date),
            content: content,
            trigger: trigger
        )
    }

    private func identifier(for date: Date) -> String {
        Self.identifierPrefix + dayKey(date)
    }

    private func dayKey(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0
        )
    }
}

/// Carries a tap from the notification delegate to the model, including a cold launch where the
/// delegate runs before the SwiftUI hierarchy exists.
@MainActor
final class NudgeRouter {
    static let shared = NudgeRouter()
    static let tapped = Notification.Name("nudgeTapped")

    private var pending = false

    func requestToday() {
        pending = true
        NotificationCenter.default.post(name: Self.tapped, object: nil)
    }

    func consume() -> Bool {
        defer { pending = false }
        return pending
    }
}
