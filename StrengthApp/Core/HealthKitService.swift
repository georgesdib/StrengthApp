import Foundation
import HealthKit
import StrengthCore

/// Read-only HealthKit adapter for bodyweight. It performs no observer queries and no background
/// delivery. Query failures are surfaced; an empty result is never interpreted as denied access.
final class HealthKitBodyweightService: HealthKitBodyweightProviding {
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    /// Write authorisation is queryable (read is not). "Not determined" means the store has no
    /// record of a decision: the app may ask again without re-prompting someone who already
    /// answered, and a denial stays a denial that only Settings can change.
    var needsWorkoutWriteAuthorization: Bool {
        guard isAvailable else { return false }
        return store.authorizationStatus(for: HKObjectType.workoutType()) == .notDetermined
    }

    func requestAuthorization() async throws {
        guard isAvailable else { throw HealthKitBodyweightError.unavailable }
        guard let bodyMass = HKObjectType.quantityType(forIdentifier: .bodyMass) else {
            throw HealthKitBodyweightError.unavailable
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The same opt-in that enables bodyweight import also grants the phone permission
            // to save the one HealthKit workout it writes when it finishes a session (D11/C3).
            store.requestAuthorization(
                toShare: [HKObjectType.workoutType()],
                read: [bodyMass]
            ) { _, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitBodyweightError.mapped(error)
                    )
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func selectBodyweight(now: Date) async throws -> HealthKitBodyweightSelection {
        guard isAvailable else { throw HealthKitBodyweightError.unavailable }
        let end = now.addingTimeInterval(5 * 60)
        let start = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let raw = try await samples(identifier: .bodyMass, start: start, end: end)
        let candidates = raw.compactMap(observation)
        return HealthKitBodyweightSelection.make(candidates: candidates, now: now)
    }

    private func samples(
        identifier: HKQuantityTypeIdentifier,
        start: Date,
        end: Date
    ) async throws -> [HKQuantitySample] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            throw HealthKitBodyweightError.unavailable
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitBodyweightError.mapped(error)
                    )
                    return
                }
                continuation.resume(returning: samples as? [HKQuantitySample] ?? [])
            }
            store.execute(query)
        }
    }

    private func observation(_ sample: HKQuantitySample) -> HealthKitBodyweightObservation? {
        let value = sample.quantity.doubleValue(for: HKUnit.gramUnit(with: .kilo))
        guard value.isFinite, value > 0 else { return nil }
        let source = sample.sourceRevision.source
        let device = sample.device
        let sourceClass = HealthKitSourceClassifier.classify(
            manufacturer: device?.manufacturer,
            model: device?.model
        )
        return HealthKitBodyweightObservation(
            value: value,
            sampleID: sample.uuid.uuidString,
            sampleAt: sample.endDate,
            sourceName: source.name,
            sourceBundleID: source.bundleIdentifier,
            sourceClass: sourceClass,
            sourceModel: device?.model,
            sourceManufacturer: device?.manufacturer
        )
    }
}

extension HealthKitBodyweightError {
    /// Map a store failure to the app's error type. A locked store is kept apart from a real
    /// query failure because it is retried on the next unlock, not reported.
    static func mapped(_ error: Error) -> HealthKitBodyweightError {
        HealthKitStoreLock.isLocked(error)
            ? .databaseInaccessible
            : .query(error.localizedDescription)
    }
}
