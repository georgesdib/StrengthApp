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

    /// Requests the full opt-in: workout write access plus every read type the client uses.
    ///
    /// The order matters. Availability is checked first, so a device without HealthKit fails
    /// before any system call and no sheet is attempted. The single request then asks for the
    /// workout write together with the full read set: HealthKit shows one sheet, and asking for
    /// the write here as well means the finish path's write-only request never has to add reads
    /// the person did not opt into.
    ///
    /// HealthKit does not report per-type read denial. The only failure surfaced here is a
    /// request-level error (for example, a missing usage description); a denied read simply
    /// returns no samples on the next query, which the import treats as "nothing recorded".
    ///
    /// - Throws: `HealthKitAuthorizationFailure.unavailable` without HealthKit, or
    ///   `HealthKitAuthorizationFailure.requestFailed` when the system rejects the request.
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

    /// Bridges the callback-based HealthKit request to async and maps its error.
    ///
    /// The continuation resumes exactly once: success carries no value because HealthKit never
    /// reveals which permissions were granted, and only a request-level error is thrown. A
    /// per-type read denial is not an error — reads of a denied type later return no samples.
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
