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
/// extended or closed at the tap, and the widget re-renders from the persisted end date.
@available(iOS 17.0, *)
public struct ExtendRestIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "Add 15 seconds of rest"
    public static var isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        guard let state = RestActivityStore.extend(by: 15) else { return .result() }
        await WorkoutLiveActivity.refresh(with: state)
        NotificationCenter.default.post(name: .restActivityChangedExternally, object: nil)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct SkipRestIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "Skip rest"
    public static var isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        guard let completion = RestActivityStore.skip() else { return .result() }
        // The workout is still running, so the card moves to its active state instead of ending.
        await WorkoutLiveActivity.setActive(workoutId: completion.workoutId)
        NotificationCenter.default.post(name: .restActivityChangedExternally, object: nil)
        return .result()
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
    public static var title: LocalizedStringResource = "Show workout card"
    public static var isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            // The card cannot start from any surface while the per-app setting is off; record it
            // so the workout screen can name the fix instead of the control doing nothing.
            WorkoutCardDiagnostics.record(
                "Live Activities are off for Strength. Turn them on in Settings → Strength → Live Activities."
            )
            return .result()
        }
        guard Activity<WorkoutActivityAttributes>.activities.isEmpty else {
            // A card can stay listed after the system stopped drawing it: once its stale date has
            // passed it is retired from the Lock Screen and the Island but is not ended. Returning
            // here made the control do nothing at the one moment it was needed. Re-publish an
            // active card with a fresh stale date; a resting card keeps its countdown.
            var healed = false
            for activity in Activity<WorkoutActivityAttributes>.activities {
                guard activity.content.state.phase == .active else { continue }
                await activity.update(ActivityContent(
                    state: activity.content.state,
                    staleDate: Date().addingTimeInterval(8 * 60 * 60)
                ))
                healed = true
            }
            if healed { WorkoutCardDiagnostics.clear() }
            return .result()
        }
        // A rest can be running while the app is closed, and the persisted interval is the
        // source of truth for it. Start the countdown card from that record rather than showing
        // the generic active card (or nothing, when the capture has not been refreshed yet).
        if let rest = RestActivityStore.load(), !rest.isComplete(at: Date()) {
            let state = WorkoutActivityAttributes.ContentState(
                phase: .resting,
                source: .phone,
                workoutId: rest.workoutId ?? "",
                endDate: rest.endsAt,
                exerciseLabel: rest.exerciseLabel
            )
            let content = ActivityContent(
                state: state,
                staleDate: rest.endsAt.addingTimeInterval(600)
            )
            Self.start(content)
            return .result()
        }
        // A rest running on the wrist is stored here when the background start was refused and a
        // notification was posted. Starting it from the control is the same recovery as tapping
        // that notification, without requiring the phone app to have been opened first.
        if let watchRest = WatchRestPendingStore.load(),
           let endsAt = watchRest.endsAt, endsAt > Date() {
            let label = watchRest.exerciseLabel?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let state = WorkoutActivityAttributes.ContentState(
                phase: .resting,
                source: .watch,
                workoutId: watchRest.workoutId ?? watchRest.sessionId,
                endDate: endsAt,
                exerciseLabel: label.isEmpty ? "Rest" : label
            )
            let content = ActivityContent(
                state: state,
                staleDate: endsAt.addingTimeInterval(600)
            )
            Self.start(content)
            return .result()
        }
        guard let workout = (try? OfflineCaptureStore().load())?.activeWorkout,
              !workout.workoutId.isEmpty else {
            // Nothing is knowable from a blank Today screen; say so rather than appearing broken.
            WorkoutCardDiagnostics.record(
                "The workout card needs an active workout on this phone. Open Strength once so a watch session is adopted."
            )
            return .result()
        }
        let state = WorkoutActivityAttributes.ContentState(
            phase: .active,
            source: Self.source(for: workout),
            workoutId: workout.workoutId
        )
        let content = ActivityContent(
            state: state,
            staleDate: Date().addingTimeInterval(8 * 60 * 60)
        )
        Self.start(content)
        return .result()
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
