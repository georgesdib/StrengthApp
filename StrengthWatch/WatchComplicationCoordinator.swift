import Combine
import Foundation
import StrengthCore
import WidgetKit

/// Publishes the Today complication snapshot (#56) and reloads its timeline.
///
/// Wired in `StrengthWatchApp` to the two changes that can move the snapshot: every Today
/// state assignment (a refresh answer, a plan-cache application, credential loss) and every
/// execution phase change (workout start/finish/abandon, a restored session). The
/// complication itself only reads the shared snapshot — no network, no credential, no
/// training decision — so this coordinator is the only writer.
@MainActor
final class WatchComplicationCoordinator: ObservableObject {
    private let defaults: UserDefaults?
    private let reloadTimelines: () -> Void
    private let now: () -> Date

    /// - Parameters:
    ///   - defaults: the App Group defaults. Nil when the entitlement is not provisioned, in
    ///     which case publishing is a no-op and the complication shows its fallback.
    ///   - reloadTimelines: asks WidgetKit to re-read the snapshot. Injected for tests.
    ///   - now: the publish clock. Injected for tests.
    init(
        defaults: UserDefaults? = WatchTodayWidgetSnapshotStore.appGroupDefaults,
        reloadTimelines: @escaping () -> Void = {
            WidgetCenter.shared.reloadTimelines(
                ofKind: WatchTodayWidgetSnapshot.widgetKind
            )
        },
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.reloadTimelines = reloadTimelines
        self.now = now
    }

    /// Extract the publishable facts from the controllers and publish them. Only the display
    /// state, the session label/count and the server date cross into the snapshot; the
    /// offline detail, heart rate and credential never do.
    func publish(today: WatchTodayController, execution: WatchExecutionController) {
        guard let defaults else { return }
        var inputs = WatchTodayWidgetSnapshotInputs(
            todayState: today.state,
            phase: execution.phase,
            // A workout started from the saved plan before any refresh still knows its date,
            // which is what lets a trained snapshot go stale the next day.
            serverDate: today.serverDate ?? execution.workout?.forDate,
            workoutLabel: execution.workout?.plan?.sessionLabel
                ?? execution.workout?.sessionType,
            isPaused: execution.isPaused
        )
        if let previous = WatchTodayWidgetSnapshotStore.load(from: defaults),
           previous.state == .trained {
            inputs.previousTrainedLabel = previous.sessionLabel
            inputs.previousTrainedServerDate = previous.serverDate
        }
        publish(inputs)
    }

    /// Build, store and reload one snapshot. A `loading` Today with nothing running or
    /// finished builds nothing and leaves the last honest snapshot in place. An unchanged
    /// republish inside five minutes is skipped so refresh polling cannot spam timeline
    /// reloads; after that the updated-at stamp is refreshed even when the content is the
    /// same, because the watch did re-check Today.
    func publish(_ inputs: WatchTodayWidgetSnapshotInputs) {
        guard let defaults,
              let snapshot = WatchTodayWidgetSnapshot.make(inputs: inputs, updatedAt: now())
        else { return }
        if let previous = WatchTodayWidgetSnapshotStore.load(from: defaults),
           previous == snapshot.withUpdatedAt(previous.updatedAt),
           snapshot.updatedAt.timeIntervalSince(previous.updatedAt) < 300 {
            return
        }
        WatchTodayWidgetSnapshotStore.save(snapshot, to: defaults)
        reloadTimelines()
    }
}
