import Foundation
import HealthKit

/// The watch's explicit authorisation state. Workout write is required to start a session; effort
/// write is optional (an sRPE may be "Not recorded"), so the two are never collapsed.
struct WatchHealthKitAuthorizationStatus: Equatable {
    /// The authorisation state of one HealthKit grant.
    enum Access: Equatable {
        case authorized
        case denied
        case notDetermined
        case unavailable

        var label: String {
            switch self {
            case .authorized: return "Allowed"
            case .denied: return "Not allowed"
            case .notDetermined: return "Not asked"
            case .unavailable: return "Unavailable"
            }
        }
    }

    let workout: Access
    let effort: Access

    static let unavailable = WatchHealthKitAuthorizationStatus(
        workout: .unavailable, effort: .unavailable
    )

    var canRunWorkout: Bool { workout == .authorized }
    var canSaveEffort: Bool { effort == .authorized }
    var isPartial: Bool { workout != effort }
}

/// The watch's one owner of the HealthKit authorisation specification. The recorder asks this
/// coordinator; it never builds a type set of its own.
@MainActor
protocol WatchHealthKitAuthorizationCoordinating: AnyObject {
    var status: WatchHealthKitAuthorizationStatus { get }
    func requestFullAuthorization() async -> WatchHealthKitAuthorizationStatus
}

/// Requests only what the watch uses: workouts, heart rate and active energy read; workout and
/// effort write. The workout read is what lets the finaliser's existence check see an existing
/// record; write access alone does not authorise the query. No body mass, HRV or resting heart
/// rate is requested here.
@MainActor
final class WatchHealthKitAuthorizationCoordinator: WatchHealthKitAuthorizationCoordinating {
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    var status: WatchHealthKitAuthorizationStatus {
        guard HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        let workout = access(store.authorizationStatus(for: HKObjectType.workoutType()))
        let effort = effortType.map {
            access(store.authorizationStatus(for: $0))
        } ?? .unavailable
        return WatchHealthKitAuthorizationStatus(workout: workout, effort: effort)
    }

    func requestFullAuthorization() async -> WatchHealthKitAuthorizationStatus {
        guard HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        var share: Set<HKSampleType> = [HKObjectType.workoutType()]
        if let effort = effortType { share.insert(effort) }
        // The finaliser's existence check queries workouts, which is a read. Write access to
        // workouts does not authorise that query, and a denied read otherwise looks empty.
        var read: Set<HKObjectType> = [HKObjectType.workoutType()]
        if let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate) {
            read.insert(heartRate)
        }
        // The live data source supplies active energy only when the app may read it.
        if let energy = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) {
            read.insert(energy)
        }
        do {
            try await store.requestAuthorization(toShare: share, read: read)
        } catch {
            // A failed request is not a grant. The caller still sees the real status.
        }
        return status
    }

    private var effortType: HKQuantityType? {
        HKQuantityType.quantityType(forIdentifier: .workoutEffortScore)
    }

    private func access(_ status: HKAuthorizationStatus) -> WatchHealthKitAuthorizationStatus.Access {
        switch status {
        case .sharingAuthorized: return .authorized
        case .sharingDenied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }
}
