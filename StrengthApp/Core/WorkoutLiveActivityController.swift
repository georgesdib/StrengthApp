import ActivityKit
import Combine
import Foundation
import StrengthCore
import UIKit
import os

/// Carries one ActivityKit handle into its async update/end call. The SDK's `Activity` class does
/// not declare `Sendable`; the controller still owns the activity on the main actor, and this box
/// only marks the narrow handoff to ActivityKit's nonisolated async operations. Keep it private to
/// this controller so the unchecked assertion cannot spread to other code.
private nonisolated struct LiveActivityHandle: @unchecked Sendable {
    let activity: Activity<WorkoutActivityAttributes>

    func update(_ content: ActivityContent<WorkoutActivityAttributes.ContentState>) async {
        await activity.update(content)
    }

    func end() async {
        await activity.end(nil, dismissalPolicy: .immediate)
    }
}

/// Owns the single workout Live Activity.
///
/// The card is scoped to the training session rather than to one rest: while a rest is open it
/// renders the system countdown, and between rests it shows the session's active state. That scope
/// exists because ActivityKit only allows an activity to be *started* in the foreground; updating
/// an existing one is allowed from the background, which is how a rest reported by the Apple Watch
/// keeps the same card current after the first foreground start.
///
/// Exactly one activity exists at a time. The origin decides who may update or close the resting
/// state: a rest started on the phone wins over a mirrored watch rest, and the wrist owns its own
/// interval.
@MainActor
final class WorkoutLiveActivityController: ObservableObject {
    static let shared = WorkoutLiveActivityController()

    /// Why the card is not on screen. A disabled per-app setting or a refused request left the
    /// session with no card and no explanation; the workout screen now names the cause.
    @Published private(set) var lastProblem: String? {
        didSet {
            if let lastProblem {
                defaults.set(lastProblem, forKey: WorkoutCardDiagnostics.key)
            } else {
                defaults.removeObject(forKey: WorkoutCardDiagnostics.key)
            }
        }
    }

    /// What this launch asked ActivityKit for and what ended a card. "absent" with no problem
    /// cannot be read without them: it means either no request was ever made or a card was made
    /// and then ended, and those need different fixes.
    private(set) var startRequests = 0
    private(set) var lastStartOutcome: String?
    private(set) var lastEnd: (text: String, at: Date)?

    private let defaults: UserDefaults
    private var stored: Activity<WorkoutActivityAttributes>?
    private var currentState: WorkoutActivityAttributes.ContentState?
    /// A state that arrived while the first request was still being created, such as a rest
    /// logged immediately after the workout started. It is applied once the request returns.
    private var pendingState: WorkoutActivityAttributes.ContentState?
    private var isStarting = false
    /// Set when a start was refused because the app was not active, or when ActivityKit threw.
    /// The next foreground activation retries it, so a rest logged during a transition does not
    /// lose its card for the rest of the session.
    private var retryPendingStart = false
    private let log = Logger(subsystem: "com.georgesdibpersonalteam.StrengthApp", category: "WorkoutActivity")

    /// The Control Center intent runs before this object exists, so its recorded reason is adopted
    /// here. A stored reason from an earlier session is only a hint; a started card clears it.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lastProblem = WorkoutCardDiagnostics.load(defaults: defaults)
    }

    /// The activity the system still lists. An activity ended outside this object — for example by
    /// the Live Activity's Skip button or by the person dismissing it — must not keep the next
    /// rest from showing.
    private var activity: Activity<WorkoutActivityAttributes>? {
        guard let stored else { return nil }
        guard Activity<WorkoutActivityAttributes>.activities.contains(where: { $0.id == stored.id })
        else { return nil }
        return stored
    }

    var hasActivity: Bool { activity != nil }
    /// A request is in flight. A caller that wants to start a different state must leave the
    /// in-flight start alone; the controller applies the latest state when the request returns.
    var isStartingCard: Bool { isStarting }
    var isShowingPhoneRest: Bool {
        activity != nil && currentState?.phase == .resting && currentState?.source == .phone
    }
    var isShowingWatchRest: Bool {
        activity != nil && currentState?.phase == .resting && currentState?.source == .watch
    }

    /// The workout the current card was last told about.
    var workoutId: String? {
        let value = currentState?.workoutId ?? ""
        return value.isEmpty ? nil : value
    }

    /// Re-reads the card the system holds, picking up a change an intent made in this process
    /// while the controller was suspended.
    func refreshFromActivity() {
        guard let current = activity else {
            currentState = nil
            return
        }
        currentState = current.content.state
    }

    /// Picks up a card this object did not create, which happens after a relaunch or when a
    /// notification tap started the activity in an earlier process. A rest that ended while the
    /// app was gone is moved to the active state instead of lingering as a countdown at zero.
    func adoptExisting() {
        guard stored == nil else { return }
        let activities = Activity<WorkoutActivityAttributes>.activities
        guard let first = activities.first else { return }
        stored = first
        currentState = first.content.state
        retryPendingStart = false
        // A card the system still lists means the last recorded reason is stale.
        lastProblem = nil
        for extra in activities.dropFirst() {
            let handle = LiveActivityHandle(activity: extra)
            Task { @MainActor in await handle.end() }
        }
        if let state = currentState, state.phase == .resting,
           let end = state.endDate, end <= Date() {
            setActive(source: state.source, workoutId: state.workoutId)
        }
    }

    // MARK: - Resting

    /// Starts or refreshes a rest. Returns false when the card does not exist and the process is
    /// not in the foreground: the caller then falls back to a notification the person can tap.
    @discardableResult
    func startRest(
        source: WorkoutActivityAttributes.Source,
        endDate: Date,
        exerciseLabel: String,
        workoutId: String
    ) -> Bool {
        show(
            WorkoutActivityAttributes.ContentState(
                phase: .resting,
                source: source,
                workoutId: workoutId,
                endDate: endDate,
                exerciseLabel: exerciseLabel
            )
        )
    }

    /// Starts the card in its active state, or refreshes an existing one. Used when a workout is
    /// started in the foreground or when the app opens during a watch session; a background call
    /// without an existing card is a no-op so no notification is lost.
    @discardableResult
    func startActive(source: WorkoutActivityAttributes.Source, workoutId: String) -> Bool {
        guard !workoutId.isEmpty else { return false }
        return show(
            WorkoutActivityAttributes.ContentState(
                phase: .active,
                source: source,
                workoutId: workoutId
            )
        )
    }

    /// Starts the card in `state`, refreshes an existing card, or records why neither happened.
    /// Returns false only when no card exists and one cannot be requested now, which lets the
    /// caller fall back to a notification the person can tap. A state that arrives while a start
    /// is in flight is retained and applied when ActivityKit returns the activity.
    private func show(_ state: WorkoutActivityAttributes.ContentState) -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return refuseDisabledCard()
        }
        if stored == nil { adoptExisting() }
        if let current = activity {
            return updateExistingCard(current, with: state)
        }
        // Starting is foreground-only; a background start is refused by ActivityKit and must be
        // replaced by the notification fallback instead of failing silently.
        guard UIApplication.shared.applicationState == .active else {
            return deferStart(state)
        }
        WatchRestNotifier.shared.cancel()
        guard !isStarting else {
            return coalesceStart(state)
        }
        return beginStart(state)
    }

    /// Records a start the Live Activities setting forbade. The refusal is not permanent: the
    /// setting can change in iOS Settings while the app is parked, and a later foreground
    /// activation re-checks it instead of writing the rest off.
    private func refuseDisabledCard() -> Bool {
        retryPendingStart = true
        startRequests += 1
        lastStartOutcome = "refused: Live Activities are off"
        lastProblem = "Live Activities are off for Strength. Turn them on in Settings → "
            + "Strength → Live Activities."
        log.error("Live Activities are disabled for Strength")
        return false
    }

    /// Refreshes the card the system already holds. A card that exists supersedes any watch-rest
    /// notification still waiting for a tap, so that prompt is cancelled here.
    private func updateExistingCard(
        _ current: Activity<WorkoutActivityAttributes>,
        with state: WorkoutActivityAttributes.ContentState
    ) -> Bool {
        WatchRestNotifier.shared.cancel()
        currentState = state
        retryPendingStart = false
        lastProblem = nil
        let content = content(for: state)
        let handle = LiveActivityHandle(activity: current)
        Task { @MainActor in await handle.update(content) }
        return true
    }

    /// Keeps the latest state for a start the foreground-only rule defers, then asks the next
    /// foreground activation to retry it. This is the case where a rest is logged just as an
    /// alert, Control Centre or the app switcher takes the scene out of the active state.
    private func deferStart(_ state: WorkoutActivityAttributes.ContentState) -> Bool {
        currentState = state
        pendingState = state
        retryPendingStart = true
        startRequests += 1
        lastStartOutcome = "deferred: Strength was not in the foreground"
        lastProblem = "The workout card starts when Strength is in the foreground."
        log.debug("Workout card start deferred: the app is not active")
        return false
    }

    /// Keeps the newest state while the first start request is still in flight. A rest can be
    /// logged while the workout-start request is still completing; it is applied when the activity
    /// exists instead of being dropped.
    private func coalesceStart(_ state: WorkoutActivityAttributes.ContentState) -> Bool {
        pendingState = state
        return true
    }

    /// Requests the card from ActivityKit with `state` as its first content. The request is
    /// asynchronous, so the state is recorded first; a state that arrived in between is applied to
    /// the new activity before this returns.
    private func beginStart(_ state: WorkoutActivityAttributes.ContentState) -> Bool {
        isStarting = true
        pendingState = nil
        currentState = state
        startRequests += 1
        lastStartOutcome = "requested"
        let content = content(for: state)
        Task { @MainActor [weak self] in
            await Self.closeAll()
            do {
                let requested = try Activity.request(
                    attributes: WorkoutActivityAttributes(),
                    content: content
                )
                guard let self else {
                    let handle = LiveActivityHandle(activity: requested)
                    await handle.end()
                    return
                }
                self.stored = requested
                self.isStarting = false
                self.retryPendingStart = false
                self.lastProblem = nil
                self.lastStartOutcome = "started"
                self.log.info(
                    "Started workout Live Activity for \(state.workoutId, privacy: .public)"
                )
                if let pending = self.pendingState {
                    self.pendingState = nil
                    self.currentState = pending
                    let handle = LiveActivityHandle(activity: requested)
                    await handle.update(self.content(for: pending))
                } else {
                    self.currentState = state
                }
            } catch {
                self?.stored = nil
                self?.isStarting = false
                self?.retryPendingStart = true
                self?.lastProblem = "The workout card could not start: " + error.localizedDescription
                self?.lastStartOutcome = "failed: " + error.localizedDescription
                self?.log.error("Could not start the workout Live Activity: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    /// Retries a start that was deferred while the scene was inactive or that ActivityKit
    /// refused. Called on every foreground activation. A missing card is the only case that
    /// retries; an existing card is already current.
    func retryPendingStartIfNeeded() {
        guard retryPendingStart, !isStarting, activity == nil, let state = currentState else {
            return
        }
        retryPendingStart = false
        _ = show(state)
    }

    // MARK: - Active

    /// Moves the card between rests (or from a phone-owned rest after Skip). Never starts a card:
    /// a background wake may only update one that already exists.
    func setActive(source: WorkoutActivityAttributes.Source, workoutId: String? = nil) {
        if stored == nil { adoptExisting() }
        guard let current = activity else { return }
        let state = WorkoutActivityAttributes.ContentState(
            phase: .active,
            source: source,
            workoutId: workoutId ?? currentState?.workoutId ?? ""
        )
        currentState = state
        let content = content(for: state)
        let handle = LiveActivityHandle(activity: current)
        Task { @MainActor in await handle.update(content) }
    }

    // MARK: - Ending

    /// Ends the card when the workout it represents is over. A workout id mismatch leaves the
    /// card alone so a late finish from the previous session cannot close the next one.
    func endWorkout(_ workoutId: String) {
        if stored == nil { adoptExisting() }
        guard let current = activity else {
            stored = nil
            currentState = nil
            return
        }
        let showing = currentState?.workoutId ?? ""
        guard workoutId.isEmpty || showing.isEmpty || showing == workoutId else { return }
        stored = nil
        currentState = nil
        retryPendingStart = false
        lastEnd = ("workout \(workoutId)", Date())
        let handle = LiveActivityHandle(activity: current)
        Task { @MainActor in await handle.end() }
    }

    func endAll() {
        stored = nil
        currentState = nil
        retryPendingStart = false
        lastEnd = ("all activities", Date())
        Task { await Self.closeAll() }
    }

    // MARK: - Shared

    private func content(
        for state: WorkoutActivityAttributes.ContentState
    ) -> ActivityContent<WorkoutActivityAttributes.ContentState> {
        let staleDate: Date
        switch state.phase {
        case .resting:
            staleDate = (state.endDate ?? Date()).addingTimeInterval(600)
        case .active:
            staleDate = Date().addingTimeInterval(8 * 60 * 60)
        }
        return ActivityContent(state: state, staleDate: staleDate)
    }

    private static func closeAll() async {
        for activity in Activity<WorkoutActivityAttributes>.activities {
            let handle = LiveActivityHandle(activity: activity)
            await handle.end()
        }
    }

    static func label(forExerciseId exerciseId: String?) -> String {
        guard let exerciseId, !exerciseId.isEmpty else { return "Rest" }
        return exerciseId
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
