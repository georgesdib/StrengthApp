#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

/// The newest watch rest the phone could not turn into a card yet. It is the fallback the Lock
/// Screen notification points at, and Control Center reads it to start the card without waiting
/// for a tap on that notification.
///
/// This lives in the iOS-only file on purpose: it is phone state, and keeping it out of shared
/// watch sources stops a phone-only edit from changing the watch bundle and clearing its Health
/// authorization on the next install.
public enum WatchRestPendingStore {
    public static let key = "watchRest.pendingMessage"

    public static func save(
        _ snapshot: WatchRestSnapshot,
        to defaults: UserDefaults = .standard
    ) {
        guard let message = snapshot.message else { return }
        defaults.set(message, forKey: key)
    }

    public static func load(from defaults: UserDefaults = .standard) -> WatchRestSnapshot? {
        guard let message = defaults.dictionary(forKey: key) else { return nil }
        return WatchRestSnapshot.decode(message)
    }

    public static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// The two controls the rest Live Activity offers. They are `LiveActivityIntent`s, so the system
/// runs them in the app's process without opening the app or unlocking the phone: the interval is
/// extended or closed at the tap, the widget re-renders from the persisted end date, and the
/// pending rest-end alert is moved to the new end or cancelled so it cannot fire at the old time.
@available(iOS 17.0, *)
public struct ExtendRestIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Add 15 seconds of rest"
    public static let isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        await RestActivityControls.extendRest()
        return .result()
    }
}

/// The Live Activity button that ends the current rest without finishing the workout.
@available(iOS 17.0, *)
public struct SkipRestIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Skip rest"
    public static let isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        await RestActivityControls.skipRest()
        return .result()
    }
}

/// The work behind the rest Live Activity controls, separated from the AppIntent wrappers so the
/// persisted interval, card update, and pending alert are testable without ActivityKit.
@available(iOS 17.0, *)
@MainActor
public enum RestActivityControls {
    /// Extends the persisted rest by 15 seconds, refreshes the card, moves the pending rest-end
    /// alert to the new end date, and tells a running app that the interval changed.
    ///
    /// - Parameters:
    ///   - defaults: The defaults holding the persisted interval and pending alert identifier.
    ///   - scheduler: The alert scheduler; the shared one is used when omitted.
    ///   - refreshCard: Refreshes the live card; tests replace it with a no-op.
    public static func extendRest(
        defaults: UserDefaults = .standard,
        scheduler: RestEndNotificationScheduler? = nil,
        refreshCard: (@MainActor (RestActivityState) async -> Void)? = nil
    ) async {
        guard let state = RestActivityStore.extend(by: 15, in: defaults) else { return }
        if let refreshCard {
            await refreshCard(state)
        } else {
            await WorkoutLiveActivity.refresh(with: state)
        }
        let remaining = Int(state.endsAt.timeIntervalSinceNow.rounded(.up))
        let target = scheduler ?? RestEndNotificationScheduler.shared
        await target.reschedule(after: max(1, remaining))
        NotificationCenter.default.post(name: .restActivityChangedExternally, object: nil)
    }

    /// Skips the persisted rest, moves the card to the workout's active state, cancels the pending
    /// rest-end alert, and tells a running app that the interval ended.
    ///
    /// - Parameters:
    ///   - defaults: The defaults holding the persisted interval and pending alert identifier.
    ///   - scheduler: The alert scheduler; the shared one is used when omitted.
    ///   - activateCard: Moves the live card to its active state; tests replace it with a no-op.
    public static func skipRest(
        defaults: UserDefaults = .standard,
        scheduler: RestEndNotificationScheduler? = nil,
        activateCard: (@MainActor (String?) async -> Void)? = nil
    ) async {
        guard let completion = RestActivityStore.skip(in: defaults) else { return }
        // The workout is still running, so the card moves to its active state instead of ending.
        if let activateCard {
            await activateCard(completion.workoutId)
        } else {
            await WorkoutLiveActivity.setActive(workoutId: completion.workoutId)
        }
        let target = scheduler ?? RestEndNotificationScheduler.shared
        target.cancel()
        NotificationCenter.default.post(name: .restActivityChangedExternally, object: nil)
    }
}

/// Why the workout card is not on screen, shared between the Control Center intent (which cannot
/// show an error) and the app (which can). A disabled system setting or a refused start is written
/// here instead of being swallowed, so the workout screen can name it.
public enum WorkoutCardDiagnostics {
    public static let key = "workoutCard.lastProblem"

    public static func record(_ problem: String, defaults: UserDefaults = .standard) {
        defaults.set(problem, forKey: key)
    }

    public static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }

    public static func load(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key)
    }
}

/// Starts the workout card from Control Center or the Action button without opening the app.
///
/// It first looks for a rest still running in the persisted interval, which is the case where a
/// set was logged and the app went to the background before ActivityKit could start the card. It
/// then checks the newest rest reported by the watch but not yet shown, which is the case where
/// the phone app was closed when the set ended. Otherwise it uses the active workout in the
/// persisted capture: the card needs a real workout id, and inventing one would leave a card that
/// cannot be matched to a session. A tap with neither a running rest nor an active workout does
/// nothing.
@available(iOS 17.0, *)
public struct StartWorkoutCardIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Show workout card"
    public static let isDiscoverable: Bool = false

    public init() {}

    /// Starts a card from a Control Center or Action button tap.
    ///
    /// It first heals a card the system is no longer drawing, then resolves a start from a rest
    /// still running in the persisted interval, a watch rest not yet shown, or the persisted
    /// active workout, in that order. A tap with none of these records why nothing started.
    public func perform() async throws -> some IntentResult {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            recordDisabledSetting()
            return .result()
        }
        if await healVisibleActivity() { return .result() }
        if startFromPersistedRest() { return .result() }
        if startFromWatchRest() { return .result() }
        startFromActiveWorkout()
        return .result()
    }

    /// Records the disabled per-app setting so the workout screen can name the fix instead of the
    /// control doing nothing.
    private func recordDisabledSetting() {
        WorkoutCardDiagnostics.record(
            "Live Activities are off for Strength. Turn them on in Settings → Strength → Live Activities."
        )
    }

    /// Re-publishes a card that is still listed after the system stopped drawing it.
    ///
    /// A card can stay listed past its stale date: it is retired from the Lock Screen and the
    /// Island but is not ended. Re-publishing it with a fresh stale date is the only recovery
    /// from the control; a resting card keeps its countdown.
    ///
    /// - Returns: `true` when a card was already listed, whether or not it was healed.
    private func healVisibleActivity() async -> Bool {
        guard Activity<WorkoutActivityAttributes>.activities.isEmpty else {
            var healed = false
            for activity in Activity<WorkoutActivityAttributes>.activities {
                guard activity.content.state.phase != .resting else { continue }
                await activity.update(ActivityContent(
                    state: activity.content.state,
                    staleDate: Date().addingTimeInterval(8 * 60 * 60)
                ))
                healed = true
            }
            if healed { WorkoutCardDiagnostics.clear() }
            return true
        }
        return false
    }

    /// Starts the countdown card for a rest still running in the persisted interval.
    ///
    /// The persisted interval, not the app's in-memory timer, is the source of truth while the
    /// app is closed.
    ///
    /// - Returns: Whether a running rest was found and a card started.
    private func startFromPersistedRest() -> Bool {
        guard let rest = RestActivityStore.load(), !rest.isComplete(at: Date()) else {
            return false
        }
        Self.start(Self.content(for: rest))
        return true
    }

    /// Starts the countdown card for a rest the watch reported but the phone has not shown.
    ///
    /// - Returns: Whether an unshown watch rest was found and a card started.
    private func startFromWatchRest() -> Bool {
        guard let watchRest = WatchRestPendingStore.load(),
              let endsAt = watchRest.endsAt, endsAt > Date() else {
            return false
        }
        Self.start(Self.content(for: watchRest, endsAt: endsAt))
        return true
    }

    /// Starts the active card for the workout in the persisted capture.
    ///
    /// The card needs a real workout id, and inventing one would leave a card that cannot be
    /// matched to a session, so a tap with no active workout records why nothing started.
    private func startFromActiveWorkout() {
        guard let workout = (try? OfflineCaptureStore().load())?.activeWorkout,
              !workout.workoutId.isEmpty else {
            // Nothing is knowable from a blank Today screen; say so rather than appearing broken.
            WorkoutCardDiagnostics.record(
                "The workout card needs an active workout on this phone. Open Strength once so a watch session is adopted."
            )
            return
        }
        Self.start(Self.activeContent(for: workout))
    }

    /// Builds the resting content for a phone-owned rest from the persisted interval, or the
    /// paused content when the workout pause froze it (#57): the card must not count down.
    ///
    /// - Parameter rest: The persisted rest interval.
    /// - Returns: The card content, with the rest's workout identifier when it has one.
    private static func content(
        for rest: RestActivityState
    ) -> ActivityContent<WorkoutActivityAttributes.ContentState> {
        if rest.pausedAt != nil {
            return ActivityContent(
                state: WorkoutActivityAttributes.ContentState(
                    phase: .paused,
                    source: .phone,
                    workoutId: rest.workoutId ?? "",
                    exerciseLabel: rest.exerciseLabel,
                    pausedRemainingSeconds: Int(rest.remaining(at: Date()).rounded(.up))
                ),
                staleDate: Date().addingTimeInterval(8 * 60 * 60)
            )
        }
        return ActivityContent(
            state: WorkoutActivityAttributes.ContentState(
                phase: .resting,
                source: .phone,
                workoutId: rest.workoutId ?? "",
                endDate: rest.endsAt,
                exerciseLabel: rest.exerciseLabel
            ),
            staleDate: rest.endsAt.addingTimeInterval(600)
        )
    }

    /// Builds the resting content for a rest the watch reported and the phone has not shown.
    ///
    /// - Parameters:
    ///   - watchRest: The snapshot the watch persisted for the phone.
    ///   - endsAt: The rest's end date.
    /// - Returns: The card content, labelled `Rest` when the watch reported no usable label.
    private static func content(
        for watchRest: WatchRestSnapshot,
        endsAt: Date
    ) -> ActivityContent<WorkoutActivityAttributes.ContentState> {
        let label = watchRest.exerciseLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ActivityContent(
            state: WorkoutActivityAttributes.ContentState(
                phase: .resting,
                source: .watch,
                workoutId: watchRest.workoutId ?? watchRest.sessionId,
                endDate: endsAt,
                exerciseLabel: label.isEmpty ? "Rest" : label
            ),
            staleDate: endsAt.addingTimeInterval(600)
        )
    }

    /// Builds the active content for the persisted workout.
    ///
    /// - Parameter workout: The workout the card names.
    /// - Returns: The card content, with the workout's ownership as its source.
    private static func activeContent(
        for workout: WorkoutDetail
    ) -> ActivityContent<WorkoutActivityAttributes.ContentState> {
        ActivityContent(
            state: WorkoutActivityAttributes.ContentState(
                phase: .active,
                source: source(for: workout),
                workoutId: workout.workoutId
            ),
            staleDate: Date().addingTimeInterval(8 * 60 * 60)
        )
    }

    /// Starts the card and records the reason when ActivityKit refuses, which is otherwise an
    /// invisible no-op from the Control Center button.
    private static func start(
        _ content: ActivityContent<WorkoutActivityAttributes.ContentState>
    ) {
        do {
            _ = try Activity.request(
                attributes: WorkoutActivityAttributes(),
                content: content
            )
            WorkoutCardDiagnostics.clear()
        } catch {
            WorkoutCardDiagnostics.record(
                "The workout card was refused: " + error.localizedDescription
            )
        }
    }

    /// Ownership is provenance after S5, so the workout's owner tells the card which device to
    /// name. The watch link is the same on-device metadata the app writes.
    private static func source(
        for workout: WorkoutDetail
    ) -> WorkoutActivityAttributes.Source {
        guard let watchDevice = watchDeviceID(),
              workout.ownerDeviceId == watchDevice else { return .phone }
        return .watch
    }

    private static func watchDeviceID() -> String? {
        /// The persisted watch link; an unreadable or revoked link yields no watch device id.
        struct Link: Decodable {
            let deviceID: String
            let revoked: Bool?
        }
        guard let data = UserDefaults.standard.data(forKey: SharedDefaultsKeys.watchLink),
              let link = try? JSONDecoder().decode(Link.self, from: data),
              link.revoked != true else { return nil }
        return link.deviceID
    }
}

/// Updates the running activity from the persisted interval. Enumerating the activities keeps the
/// intent independent of the app's controller instance, which a background launch may not have.
@available(iOS 16.2, *)
public enum WorkoutLiveActivity {
    public static func refresh(with state: RestActivityState) async {
        for activity in Activity<WorkoutActivityAttributes>.activities {
            // Controls only ever belong to a phone-owned rest; do not rewrite a watch rest.
            guard activity.content.state.source == .phone else { continue }
            let content = ActivityContent(
                state: WorkoutActivityAttributes.ContentState(
                    phase: .resting,
                    source: .phone,
                    workoutId: state.workoutId ?? activity.content.state.workoutId,
                    endDate: state.endsAt,
                    exerciseLabel: state.exerciseLabel
                ),
                staleDate: state.endsAt.addingTimeInterval(600)
            )
            await activity.update(content)
        }
    }

    /// Moves a phone-owned rest card to the workout's active state. The rest was ended by the
    /// activity's Skip button; the app records the completion on its next activation.
    public static func setActive(workoutId: String?) async {
        for activity in Activity<WorkoutActivityAttributes>.activities {
            guard activity.content.state.source == .phone,
                  activity.content.state.phase == .resting else { continue }
            let content = ActivityContent(
                state: WorkoutActivityAttributes.ContentState(
                    phase: .active,
                    source: .phone,
                    workoutId: workoutId ?? activity.content.state.workoutId
                ),
                staleDate: Date().addingTimeInterval(8 * 60 * 60)
            )
            await activity.update(content)
        }
    }

    public static func end() async {
        for activity in Activity<WorkoutActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
