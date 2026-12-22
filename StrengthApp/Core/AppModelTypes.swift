/// A replay that collided with a different workout already active on the server. The athlete must
/// choose which workout continues; nothing is discarded automatically.
struct OfflineRecoveryConflict: Equatable {
    let currentWorkoutID: String
    let recoveredWorkoutID: String
    let pendingOperationCount: Int
}

/// A phone-authored plan change the server refused. The journal entry is already gone, so the
/// message has to outlive the replay attempt for the workout screen to explain the outcome.
struct ExecutionChangeRejection: Equatable {
    let workoutID: String
    let message: String
}

/// The result of requesting a finish: the mutation is durably queued locally and the drain
/// commits it when the server is reachable. The server's acknowledgement arrives asynchronously.
enum WorkoutCompletionOutcome {
    case durablyQueued
}

/// A finished session that did not reach Apple Health. The server record is unaffected; this is
/// shown beside the report so a missing Health workout is never silent.
struct HealthKitWorkoutNotice: Equatable, Identifiable {
    let workoutID: String
    let message: String
    let isFailure: Bool

    var id: String { workoutID }
}

/// Top-level destinations in the iPhone interface.
enum AppTab: Hashable {
    case today
    case history
    case progress
    case explain
    /// The active paired server's web UI, displayed inside the app.
    case web
    case settings
}
