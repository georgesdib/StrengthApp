import Combine
import Foundation
import StrengthCore

/// Owns the phone's pause state for the active workout (#57), outside `AppModel` so the facade
/// stays inside its structural budget.
///
/// Both devices can initiate Pause/Resume while connected: this coordinator applies a phone-owned
/// session's transition locally and forwards a watch-owned session's request to the watch, whose
/// authoritative pause state mirrors back through the watch status heartbeat. Pausing freezes the
/// elapsed clock (views read `activeElapsedSeconds`), the rest
/// timer and its notification, and moves the Live Activity to its paused state; resuming
/// continues all three with the time they had left. The state is persisted so a relaunch while
/// paused restores the pause, and the `workout_paused`/`workout_resumed` events go through the
/// existing outbox via `recordEvent`, so offline pause/resume replays idempotently.
///
/// HealthKit: a phone-owned save carries the pause intervals as pause/resume workout events
/// (see `PhoneHealthKitWorkoutWriter`), so the saved workout's duration excludes pauses,
/// matching the server's active-time semantics. There is no wall-clock difference in v1.
@MainActor
final class PauseCoordinator: ObservableObject {
    /// The bound workout's pause state, or nil when no workout is active.
    @Published private(set) var state: WorkoutPauseState?

    /// Records one execution event durably; false means nothing was queued and the transition
    /// must not commit (the same durable-first rule as exercise completion).
    var recordEvent: ((ExecutionEvent) -> Bool)?
    /// Called after every state change so the host can push the mirror to the watch.
    var onStateChanged: (() -> Void)?
    /// Sends a pause/resume request to the watch for a watch-owned session. Returns whether the
    /// request was handed to the watch connection.
    var requestRemoteControl: ((PauseControlRequest) -> Bool)?

    private let defaults: UserDefaults
    private weak var restTimer: RestTimerModel?
    private static let defaultsKey = "workout.pauseState.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        state = Self.load(from: defaults)
    }

    var isPaused: Bool { state?.isPaused ?? false }

    /// Both devices can initiate pause/resume while connected (#57).
    var canControl: Bool { state != nil }

    /// Copy naming who can resume, for the disabled controls while paused.
    var pausedCopy: String {
        "Workout paused — resume to continue. Set logging, corrections and Finish are disabled while paused."
    }

    func wire(restTimer: RestTimerModel) {
        self.restTimer = restTimer
    }

    /// Binds the coordinator to the active workout, deriving the pause owner from provenance:
    /// a workout the watch started is watch-owned, anything else is phone-owned. A persisted
    /// state for this workout (relaunch while paused) is kept and a different workout starts
    /// fresh. No workout keeps the state: a transient nil during refresh must not lose a
    /// pause, and the finish path still needs the intervals for the HealthKit save. The next
    /// workout's bind replaces it.
    func bind(workoutId: String?, ownerDeviceId: String?, watchDeviceId: String?) {
        guard let workoutId else { return }
        if let state, state.workoutId == workoutId {
            // Rebind after relaunch: re-freeze the rest if the pause outlived the process.
            if state.isPaused {
                restTimer?.pause(at: state.pausedAt ?? Date())
                showPausedCard()
            }
            return
        }
        let owner: PauseOwner = ownerDeviceId != nil && ownerDeviceId == watchDeviceId
            ? .watch
            : .phone
        state = WorkoutPauseState(workoutId: workoutId, owner: owner)
        persist()
    }

    /// Pauses the active workout. A phone-owned session applies the transition locally; a
    /// watch-owned session sends the request to the watch, whose mirror updates this phone.
    /// Duplicate taps are no-ops. The event is recorded durably first on the owning device; if
    /// that fails nothing changes.
    @discardableResult
    func pause(at date: Date = Date()) -> Bool {
        guard let current = state else { return false }
        if current.owner == .watch {
            guard !current.isPaused else { return false }
            return requestRemoteControl?(
                PauseControlRequest(workoutId: current.workoutId, action: .pause)
            ) ?? false
        }
        var next = current
        guard next.pause(at: date) else { return false }
        guard recordEvent?(next.event(paused: true, at: date)) ?? false else { return false }
        state = next
        persist()
        restTimer?.pause(at: date)
        showPausedCard()
        onStateChanged?()
        return true
    }

    /// Resumes the active workout, continuing a frozen rest with its remaining time. A
    /// watch-owned session sends the request to the watch; the mirror updates this phone.
    @discardableResult
    func resume(at date: Date = Date()) -> Bool {
        guard let current = state else { return false }
        if current.owner == .watch {
            guard current.isPaused else { return false }
            return requestRemoteControl?(
                PauseControlRequest(workoutId: current.workoutId, action: .resume)
            ) ?? false
        }
        var next = current
        guard next.resume(at: date) else { return false }
        guard recordEvent?(next.event(paused: false, at: date)) ?? false else { return false }
        state = next
        persist()
        if let restTimer, restTimer.isPaused {
            // Resuming the rest also refreshes the Live Activity countdown and notification.
            restTimer.resume(at: date)
        } else {
            WorkoutLiveActivityController.shared.setActive(
                source: .phone, workoutId: next.workoutId
            )
        }
        onStateChanged?()
        return true
    }

    /// Applies a pause/resume request sent by the watch to this phone-owned session. The owner
    /// validates the workout and applies its normal local transition, recording the event; a
    /// stale or wrong-owner request is ignored.
    @discardableResult
    func handleControlRequest(_ request: PauseControlRequest) -> Bool {
        guard let current = state, current.workoutId == request.workoutId,
              current.owner == .phone else { return false }
        switch request.action {
        case .pause:
            return pause()
        case .resume:
            return resume()
        }
    }

    /// Applies the watch's mirrored pause state to a watch-owned session (#57). The transition
    /// freezes or resumes this phone's rest at the pause's own timestamps; no event is emitted
    /// here because the watch already recorded it. Stale, duplicate and own-state deliveries
    /// change nothing.
    @discardableResult
    func applyMirror(_ mirrored: WorkoutPauseState?) -> Bool {
        guard let mirrored, let current = state,
              current.shouldMirror(mirrored, as: .phone) else { return false }
        state = mirrored
        persist()
        if mirrored.isPaused, let pausedAt = mirrored.pausedAt {
            restTimer?.pause(at: pausedAt)
            showPausedCard()
        } else if let restTimer, restTimer.isPaused,
                  let resumedAt = mirrored.intervals.last?.endedAt {
            restTimer.resume(at: resumedAt)
        } else {
            WorkoutLiveActivityController.shared.setActive(
                source: .watch, workoutId: mirrored.workoutId
            )
        }
        onStateChanged?()
        return true
    }

    /// Active elapsed seconds for a workout started at `startedAt`, frozen while paused.
    func activeElapsedSeconds(startedAt: Date, at date: Date = Date()) -> TimeInterval {
        state?.activeElapsedSeconds(startedAt: startedAt, at: date)
            ?? max(0, date.timeIntervalSince(startedAt))
    }

    /// The pause intervals for the HealthKit save, when they belong to this workout.
    func pauseIntervals(forWorkoutId workoutId: String) -> [PauseInterval] {
        guard let state, state.workoutId == workoutId else { return [] }
        return state.intervals
    }

    /// Shows the paused Live Activity with the frozen rest remaining, if a rest was open.
    func showPausedCard() {
        guard let state, state.isPaused else { return }
        let remaining = restTimer.flatMap { timer -> Int? in
            timer.endDate != nil && !timer.isComplete ? timer.remainingSeconds : nil
        }
        _ = WorkoutLiveActivityController.shared.setPaused(
            source: state.owner == .watch ? .watch : .phone,
            workoutId: state.workoutId,
            remainingSeconds: remaining,
            exerciseLabel: WorkoutLiveActivityController.label(
                forExerciseId: restTimer?.exerciseId
            )
        )
    }

    private func persist() {
        guard let state else {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func load(from defaults: UserDefaults) -> WorkoutPauseState? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WorkoutPauseState.self, from: data)
    }
}
