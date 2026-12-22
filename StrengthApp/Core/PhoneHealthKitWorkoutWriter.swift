import Foundation
import HealthKit
import StrengthCore
import OSLog

/// What one phone-side save produced. The caller shows the reason: a silent skip is how a
/// missing Health workout went unnoticed before.
enum PhoneHealthKitWorkoutSave: Equatable, Sendable {
    case saved
    case skipped(String)
    case failed(String)
}

/// Writes a completed session into Apple Health from the phone. Exactly one device owns a given
/// session's save: the watch when it recorded it, otherwise this writer.
@MainActor
protocol PhoneHealthKitWorkoutWriting: AnyObject {
    /// `externalUUID` is the HealthKit identity. A watch-owned fallback passes the watch's
    /// session UUID so the watch's own existence check recognises it; a phone-owned save uses
    /// the workout id.
    func save(
        workoutID: String,
        externalUUID: String,
        startedAt: Date,
        endedAt: Date,
        pauseIntervals: [PauseInterval]
    ) async -> PhoneHealthKitWorkoutSave
}

extension PhoneHealthKitWorkoutWriting {
    func save(
        workoutID: String,
        startedAt: Date,
        endedAt: Date,
        pauseIntervals: [PauseInterval] = []
    ) async -> PhoneHealthKitWorkoutSave {
        await save(
            workoutID: workoutID,
            externalUUID: workoutID,
            startedAt: startedAt,
            endedAt: endedAt,
            pauseIntervals: pauseIntervals
        )
    }
}

/// The phone's one HealthKit writer for a finished session (D11/C3).
///
/// The phone and the watch may both save. This writer never deletes, merges or "corrects" a
/// HealthKit record, keeps no pending state and does not feed HealthKit identity back into the
/// server merge. A denial or an unavailable store is returned to the caller; the workout is
/// already committed to the server.
@MainActor
final class PhoneHealthKitWorkoutWriter: PhoneHealthKitWorkoutWriting {
    private let store: HKHealthStore
    private let authorization: any PhoneHealthKitAuthorizationCoordinating
    private let logger = Logger(subsystem: "StrengthApp", category: "healthkit-writer")
    private var savedWorkoutIDs: Set<String> = []

    init(
        store: HKHealthStore = HKHealthStore(),
        authorization: (any PhoneHealthKitAuthorizationCoordinating)? = nil
    ) {
        self.store = store
        self.authorization = authorization
            ?? PhoneHealthKitAuthorizationCoordinator(store: store)
    }

    func save(
        workoutID: String,
        externalUUID: String,
        startedAt: Date,
        endedAt: Date,
        pauseIntervals: [PauseInterval] = []
    ) async -> PhoneHealthKitWorkoutSave {
        guard HKHealthStore.isHealthDataAvailable() else {
            return .skipped("Health data is not available on this iPhone.")
        }
        guard endedAt > startedAt else {
            return .skipped("The workout has no positive duration.")
        }
        guard !savedWorkoutIDs.contains(externalUUID) else { return .saved }

        // Finishing owns this write, so ask for the workout-write profile here rather than
        // depending on the import switch. The coordinator owns the type set; HealthKit prompts
        // only while the grant is undetermined, and a denial is left to Settings.
        if authorization.needsWorkoutWriteAuthorization {
            do {
                try await authorization.requestWorkoutWriteAuthorization()
            } catch {
                logger.notice(
                    "phone HealthKit write authorisation request failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        guard authorization.workoutWriteStatus == .sharingAuthorized else {
            let reason = "Write access for workouts is not granted. Open Settings → Health → "
                + "Strength and allow Workouts."
            logger.notice(
                "phone HealthKit workout not saved: write access is not granted for \(externalUUID, privacy: .public)"
            )
            return .skipped(reason)
        }

        do {
            let configuration = HKWorkoutConfiguration()
            configuration.activityType = .traditionalStrengthTraining
            configuration.locationType = .unknown
            let builder = HKWorkoutBuilder(
                healthStore: store,
                configuration: configuration,
                device: .local()
            )
            try await builder.beginCollection(at: startedAt)
            try await builder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
            // Pause/resume segments (#57): the builder has no live session to pause, so the
            // workout events are how the saved workout's duration excludes paused time,
            // matching the server's active-time semantics. No pauses means no events and the
            // save is exactly the legacy wall-clock save.
            let pauseEvents = HealthKitPauseEventPlan.events(
                intervals: pauseIntervals, startedAt: startedAt, endedAt: endedAt
            ).map { event in
                HKWorkoutEvent(
                    type: event.kind == .pause ? .pause : .resume,
                    dateInterval: DateInterval(start: event.date, end: event.date),
                    metadata: nil
                )
            }
            if !pauseEvents.isEmpty {
                try await builder.addWorkoutEvents(pauseEvents)
            }
            try await builder.endCollection(at: endedAt)
            guard try await builder.finishWorkout() != nil else {
                throw PhoneHealthKitWriteError.noWorkout
            }
            savedWorkoutIDs.insert(externalUUID)
            return .saved
        } catch {
            // No retry loop, no pending marker: the server record is the training data.
            logger.notice(
                "phone HealthKit workout not saved for \(externalUUID, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .failed(error.localizedDescription)
        }
    }

}

/// A phone-side Health save that could not produce a workout to show the athlete.
enum PhoneHealthKitWriteError: LocalizedError {
    case noWorkout

    var errorDescription: String? {
        switch self {
        case .noWorkout: return "Health did not return a saved workout."
        }
    }
}
