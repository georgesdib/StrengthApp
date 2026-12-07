import Foundation
import HealthKit
import OSLog

/// What one phone-side save produced. The caller shows the reason: a silent skip is how a
/// missing Health workout went unnoticed before.
enum PhoneHealthKitWorkoutSave: Equatable, Sendable {
    case saved
    case skipped(String)
    case failed(String)
}

@MainActor
protocol PhoneHealthKitWorkoutWriting: AnyObject {
    func save(workoutID: String, startedAt: Date, endedAt: Date) async -> PhoneHealthKitWorkoutSave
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
    private let logger = Logger(subsystem: "StrengthApp", category: "healthkit-writer")
    private var savedWorkoutIDs: Set<String> = []

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    func save(
        workoutID: String,
        startedAt: Date,
        endedAt: Date
    ) async -> PhoneHealthKitWorkoutSave {
        guard HKHealthStore.isHealthDataAvailable() else {
            return .skipped("Health data is not available on this iPhone.")
        }
        guard endedAt > startedAt else {
            return .skipped("The workout has no positive duration.")
        }
        guard !savedWorkoutIDs.contains(workoutID) else { return .saved }

        // Finishing owns this write, so ask for it here rather than depending on the bodyweight
        // import switch, which was the only place that ever requested workout write. HealthKit
        // prompts only while the grant is still undetermined; a denial is left to Settings.
        if store.authorizationStatus(for: HKObjectType.workoutType()) == .notDetermined {
            do {
                try await store.requestAuthorization(
                    toShare: [HKObjectType.workoutType()],
                    read: []
                )
            } catch {
                logger.notice(
                    "phone HealthKit write authorisation request failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        guard store.authorizationStatus(for: HKObjectType.workoutType())
            == .sharingAuthorized else {
            let reason = "Write access for workouts is not granted. Open Settings → Health → "
                + "Strength and allow Workouts."
            logger.notice(
                "phone HealthKit workout not saved: write access is not granted for \(workoutID, privacy: .public)"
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
            try await builder.addMetadata([HKMetadataKeyExternalUUID: workoutID])
            try await builder.endCollection(at: endedAt)
            guard try await builder.finishWorkout() != nil else {
                throw PhoneHealthKitWriteError.noWorkout
            }
            savedWorkoutIDs.insert(workoutID)
            return .saved
        } catch {
            // No retry loop, no pending marker: the server record is the training data.
            logger.notice(
                "phone HealthKit workout not saved for \(workoutID, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .failed(error.localizedDescription)
        }
    }

}

enum PhoneHealthKitWriteError: LocalizedError {
    case noWorkout

    var errorDescription: String? {
        switch self {
        case .noWorkout: return "Health did not return a saved workout."
        }
    }
}
