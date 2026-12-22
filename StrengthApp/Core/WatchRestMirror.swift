import Foundation
import StrengthCore

/// The phone's side of a rest mirrored from the Apple Watch.
///
/// WatchConnectivity delivers user info on a queued channel that survives an unreachable phone
/// and wakes this app in the background, which is exactly what a rest interval needs: the watch
/// owns the session and the phone only renders it. The presenter decides whether that becomes an
/// update to an existing workout card, a foreground start, or a tap-able notification.
@MainActor
protocol WatchRestPresenting: AnyObject {
    /// True when a rest started on the phone owns the card, so a watch rest must not replace it.
    var isShowingPhoneRest: Bool { get }
    /// True when this phone is already mirroring a watch rest.
    var isShowingWatchRest: Bool { get }
    /// Shows or refreshes the mirrored rest, falling back to a notification when no card can start.
    func showWatchRest(_ snapshot: WatchRestSnapshot, endDate: Date, label: String)
    /// Holds the mirrored card still while the watch workout is paused (#57).
    func showWatchPaused(_ snapshot: WatchRestSnapshot, remainingSeconds: Int?, label: String)
    /// Ends the mirrored resting state and returns the card to its between-rests state.
    func endWatchRest()
}

/// Mirrors a rest that the watch owns onto the phone, deduplicating queued deliveries by launch
/// id and sequence so a background wake renders one interval exactly once.
@MainActor
final class WatchRestMirror {
    static let shared = WatchRestMirror()

    private let presenter: WatchRestPresenting
    private var lastLaunchId: String?
    private var lastSequence = 0
    /// The end of the interval currently mirrored, so the phone can move the card to its active
    /// state when it wakes up after the rest has already finished. The system renders the
    /// countdown; this only decides when the resting state stops applying.
    private var scheduledEnd: Date?
    private var endTask: Task<Void, Never>?
    /// What the presenter was last asked for. A start completes asynchronously, so a rest that
    /// ends in that window must still update the card it just asked for.
    private var watchRestRequested = false

    /// The presenter is resolved inside the initialiser: a default argument naming a main-actor
    /// singleton would be evaluated outside the actor.
    init(presenter: WatchRestPresenting? = nil) {
        self.presenter = presenter ?? WatchRestPresenter.shared
    }

    /// Handles one user-info message. Returns true when it was a rest delivery, so the caller can
    /// keep the relay and profile channels separate.
    @discardableResult
    func handle(_ message: [String: Any], now: Date = Date()) -> Bool {
        guard let snapshot = WatchRestSnapshot.decode(message) else { return false }
        apply(snapshot, now: now)
        return true
    }

    /// Applies one decoded rest delivery. `WatchRestMirrorPolicy` makes the decision so it can be
    /// tested without a presenter; this type only records the accepted delivery and performs the
    /// resulting state change on the card.
    func apply(_ snapshot: WatchRestSnapshot, now: Date = Date()) {
        let decision = WatchRestMirrorPolicy.decide(
            snapshot,
            lastLaunchId: lastLaunchId,
            lastSequence: lastSequence,
            phoneOwnsActivity: presenter.isShowingPhoneRest,
            watchActivityShowing: watchRestRequested || presenter.isShowingWatchRest,
            now: now
        )
        recordSequenceIfNeeded(decision, snapshot: snapshot)
        perform(decision.action, snapshot: snapshot)
    }

    /// Remembers the delivery the policy accepted, so a re-delivered message is recognised on the
    /// next wake. A delivery the policy did not accept leaves the watermark untouched.
    private func recordSequenceIfNeeded(
        _ decision: WatchRestMirrorPolicy.Decision,
        snapshot: WatchRestSnapshot
    ) {
        guard decision.recordSequence else { return }
        lastLaunchId = snapshot.launchId
        lastSequence = snapshot.sequence
    }

    /// Carries out the policy's action: mirror the interval on the card, end the mirror, or do
    /// nothing. `watchRestRequested` tracks a start that has not completed yet, so an end that
    /// arrives in that window still updates the card that was just requested.
    private func perform(
        _ action: WatchRestMirrorPolicy.Action,
        snapshot: WatchRestSnapshot
    ) {
        switch action {
        case .show(let endDate, let label):
            watchRestRequested = true
            presenter.showWatchRest(snapshot, endDate: endDate, label: label)
            scheduleEnd(at: endDate)
        case .paused(let remainingSeconds, let label):
            watchRestRequested = true
            clearEnd()
            presenter.showWatchPaused(
                snapshot, remainingSeconds: remainingSeconds, label: label
            )
        case .dismiss:
            watchRestRequested = false
            clearEnd()
            presenter.endWatchRest()
        case .ignore:
            break
        }
    }

    /// Ends the mirrored resting state once its interval is over. A phone that was suspended
    /// during the rest does this on its next wake, so a finished rest never stays as a countdown
    /// at zero; the workout card itself remains in its active state.
    func dismissIfElapsed(now: Date = Date()) {
        let showing = watchRestRequested || presenter.isShowingWatchRest
        guard let scheduledEnd, scheduledEnd <= now, showing else { return }
        watchRestRequested = false
        clearEnd()
        presenter.endWatchRest()
    }

    /// Schedules the mirror to end at the rest's end date on this device's clock. Replacing an
    /// earlier task keeps one timer for one mirrored interval.
    private func scheduleEnd(at date: Date) {
        scheduledEnd = date
        endTask?.cancel()
        endTask = Task { [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismissIfElapsed()
        }
    }

    /// Drops the scheduled end and its task. The presenter is not touched; callers decide whether
    /// the resting state also needs to be ended.
    private func clearEnd() {
        scheduledEnd = nil
        endTask?.cancel()
        endTask = nil
    }

    /// Forgets the delivery history, for example when the watch is unpaired or revoked.
    func reset() {
        lastLaunchId = nil
        lastSequence = 0
        watchRestRequested = false
        clearEnd()
    }
}
