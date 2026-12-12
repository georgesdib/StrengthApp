import Foundation
import HealthKit

/// Why a HealthKit authorisation request could not be issued. The caller shows the message; a
/// denial is not an error, it is a status.
enum HealthKitAuthorizationFailure: LocalizedError {
    case unavailable
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "HealthKit is not available on this device."
        case .requestFailed(let message):
            return message
        }
    }
}

/// The phone's single owner of the HealthKit authorisation specification. Services ask this
/// coordinator; they never build their own sets. Read access cannot be queried per type, so the
/// only honest signal is whether the request completed.
protocol PhoneHealthKitAuthorizationCoordinating: AnyObject {
    var isAvailable: Bool { get }
    /// The one share status that is queryable. Effort is not part of the phone's write set.
    var workoutWriteStatus: HKAuthorizationStatus { get }
    var needsWorkoutWriteAuthorization: Bool { get }
    /// The full opt-in: every read the sync/readiness features use, plus workout write.
    func requestFullAuthorization() async throws
    /// The finish path: workout write only. It never asks for reads the person did not opt into.
    func requestWorkoutWriteAuthorization() async throws
}

/// The live phone coordinator. It has one request for the HealthKit opt-in and a separate
/// workout-write request for finishing a session, so a finish never expands the read consent.
final class PhoneHealthKitAuthorizationCoordinator: PhoneHealthKitAuthorizationCoordinating {
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    var workoutWriteStatus: HKAuthorizationStatus {
        store.authorizationStatus(for: HKObjectType.workoutType())
    }

    var needsWorkoutWriteAuthorization: Bool {
        isAvailable && workoutWriteStatus == .notDetermined
    }

    /// The read set is the union of the recorded-activity import and the bodyweight readiness
    /// read. HRV and resting heart rate are deliberately absent: this client does not read them.
    private var fullReadTypes: Set<HKObjectType> {
        var read: Set<HKObjectType> = [HKObjectType.workoutType()]
        let identifiers: [HKQuantityTypeIdentifier] = [
            .bodyMass,
            .heartRate,
            .activeEnergyBurned,
            .vo2Max,
            .stepCount,
            .appleStandTime,
            .workoutEffortScore,
        ]
        for identifier in identifiers {
            if let type = HKObjectType.quantityType(forIdentifier: identifier) {
                read.insert(type)
            }
        }
        return read
    }

    func requestFullAuthorization() async throws {
        guard isAvailable else { throw HealthKitAuthorizationFailure.unavailable }
        try await request(
            toShare: [HKObjectType.workoutType()],
            read: fullReadTypes
        )
    }

    func requestWorkoutWriteAuthorization() async throws {
        guard isAvailable else { throw HealthKitAuthorizationFailure.unavailable }
        try await request(toShare: [HKObjectType.workoutType()], read: [])
    }

    private func request(
        toShare: Set<HKSampleType>,
        read: Set<HKObjectType>
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            store.requestAuthorization(toShare: toShare, read: read) { _, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitAuthorizationFailure.requestFailed(
                            error.localizedDescription
                        )
                    )
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
