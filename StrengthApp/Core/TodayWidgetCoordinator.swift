import Foundation
import StrengthCore
import WidgetKit

/// The plain Today facts one widget publish is built from. `AppModel` extracts them; tests
/// construct them directly. Nothing sensitive is carried: no illness, injury, health or
/// credential value has a field here.
struct TodayWidgetPublishState {
    /// The server date from the last Today fetch; nil when Today was never fetched.
    var serverDate: String? = nil
    /// The server coaching cue from the last Today fetch, when it sent one.
    var coaching: CoachingCue? = nil
    /// The issued plan's label and exercise count, with the date the plan is for. A plan for a
    /// different server date is stale and never published as ready.
    var plannedLabel: String? = nil
    var plannedExerciseCount: Int? = nil
    var plannedForDate: String? = nil
    /// The running workout, when one is running.
    var activeWorkout: WorkoutDetail? = nil
    /// True when the active workout is paused (#57).
    var isPaused: Bool = false
    /// The label of a session already trained on the server date, when history knows one.
    var trainedLabel: String? = nil
    /// Whether history knows a session trained on the server date, label or not.
    var hasTrainedToday = false
    /// A workout that just finished, before history has caught up with it.
    var finishedWorkout: WorkoutDetail? = nil
}

/// Publishes the Home Screen Today widget snapshot (#55) and reloads its timeline.
///
/// The coordinator lives outside `AppModel` (whose structural budget has no room for a new
/// function): `AppModel` calls `publish(from:)` after a Today refresh, a plan issue/consume, a
/// workout start/finish/abandon and the illness/coaching changes that arrive through refresh.
/// The widget itself only reads the shared snapshot — no network, no model, no training decision.
@MainActor
final class TodayWidgetCoordinator {
    private let defaults: UserDefaults?
    private let reloadTimelines: () -> Void
    private let now: () -> Date

    /// - Parameters:
    ///   - defaults: the App Group defaults. Nil when the entitlement is not provisioned, in
    ///     which case publishing is a no-op and the widget shows its unavailable state.
    ///   - reloadTimelines: asks WidgetKit to re-read the snapshot. Injected for tests.
    ///   - now: the publish clock. Injected for tests.
    init(
        defaults: UserDefaults? = TodayWidgetSnapshotStore.appGroupDefaults,
        reloadTimelines: @escaping () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: TodayWidgetSnapshot.widgetKind)
        },
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.reloadTimelines = reloadTimelines
        self.now = now
    }

    /// Extract the publishable facts from the model and publish them. `finishedWorkout` is the
    /// session a finish just queued, so the widget reads trained before history catches up.
    func publish(from model: AppModel, finishedWorkout: WorkoutDetail? = nil) {
        var state = TodayWidgetPublishState(
            serverDate: model.today?.date,
            coaching: model.today?.coaching,
            activeWorkout: model.activeWorkout,
            isPaused: model.pause.isPaused,
            finishedWorkout: finishedWorkout
        )
        if case .issued(let issued) = model.prescriptionState {
            state.plannedLabel = issued.plan.sessionLabel ?? Self.humanised(issued.sessionType)
            state.plannedExerciseCount = issued.plan.items.count
            state.plannedForDate = issued.forDate
        }
        if let serverDate = model.today?.date,
           let trained = model.sessions.first(where: { $0.occurredOn == serverDate }) {
            state.trainedLabel = trained.workoutLabel ?? trained.sessionType.map(Self.humanised)
            state.hasTrainedToday = true
        }
        publish(state)
    }

    /// Publish only when a workout is running. Used after an offline/restored launch, where a
    /// failed refresh must not overwrite the last honest snapshot with `unavailable`, but a
    /// restored in-progress workout should still reach the widget.
    func publishIfActive(from model: AppModel) {
        guard model.activeWorkout?.status == "in_progress" else { return }
        publish(from: model)
    }

    /// Drop the snapshot (unpairing) so the widget stops showing the old pairing's Today.
    func clear() {
        if let defaults {
            TodayWidgetSnapshotStore.clear(from: defaults)
        }
        reloadTimelines()
    }

    /// Build, store and reload one snapshot. An unchanged republish inside five minutes is
    /// skipped so plan polling cannot spam timeline reloads; after that the updated-at stamp is
    /// refreshed even when the content is the same, because the app did re-check Today.
    func publish(_ state: TodayWidgetPublishState) {
        guard let defaults else { return }
        let snapshot = TodayWidgetSnapshot.make(
            inputs: inputs(from: state, defaults: defaults),
            updatedAt: now()
        )
        if let previous = TodayWidgetSnapshotStore.load(from: defaults),
           previous == snapshot.withUpdatedAt(previous.updatedAt),
           snapshot.updatedAt.timeIntervalSince(previous.updatedAt) < 300 {
            return
        }
        TodayWidgetSnapshotStore.save(snapshot, to: defaults)
        reloadTimelines()
    }

    private func inputs(
        from state: TodayWidgetPublishState,
        defaults: UserDefaults
    ) -> TodayWidgetSnapshotInputs {
        var inputs = TodayWidgetSnapshotInputs(
            serverDate: state.serverDate,
            coaching: state.coaching
        )
        // A plan is only ready for its own server date. Before the first Today fetch the cached
        // plan's date is all there is, so it may still publish.
        if state.plannedForDate == nil || state.serverDate == nil
            || state.plannedForDate == state.serverDate {
            inputs.plannedLabel = state.plannedLabel
            inputs.plannedExerciseCount = state.plannedExerciseCount
        }
        if let active = state.activeWorkout, active.status == "in_progress" {
            inputs.hasActiveWorkout = true
            inputs.isPaused = state.isPaused
            inputs.activeWorkoutLabel = active.plan?.sessionLabel
                ?? active.sessionType.map(Self.humanised)
            inputs.activeWorkoutStartedAt = active.startedAt.flatMap(ServerClock.parse)
        }
        if let finished = state.finishedWorkout {
            inputs.hasTrainedToday = true
            inputs.trainedLabel = finished.plan?.sessionLabel
                ?? finished.sessionType.map(Self.humanised)
        } else if state.hasTrainedToday {
            inputs.hasTrainedToday = true
            inputs.trainedLabel = state.trainedLabel
        } else if let previous = TodayWidgetSnapshotStore.load(from: defaults),
                  previous.state == .trained,
                  previous.serverDate != nil,
                  previous.serverDate == state.serverDate {
            // History has not caught up with a finish the widget already showed. Keep trained
            // for the same server date rather than flipping back to no session on refresh.
            inputs.hasTrainedToday = true
            inputs.trainedLabel = previous.sessionLabel
        }
        return inputs
    }

    /// `competition_squat` reads as "Competition Squat", matching the Today screen's labels.
    private static func humanised(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }
}
