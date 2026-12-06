import Foundation
import StrengthCore

enum HealthKitSourceClass: String, Codable, Equatable {
    case appleWatch = "apple_watch"
    case nonAppleWatch = "non_apple_watch"
    case unknown
}

/// Deterministic classification from HKDevice metadata. A display name is never accepted as
/// proof: "Apple Watch" with no device metadata stays unknown.
enum HealthKitSourceClassifier {
    private static let watchPattern = #"^Watch[0-9]+,[0-9]+$"#

    static func classify(manufacturer: String?, model: String?) -> HealthKitSourceClass {
        let maker = normalized(manufacturer)
        let hardware = normalized(model)
        guard let maker else { return .unknown }
        let isApple = maker.caseInsensitiveCompare("Apple") == .orderedSame
            || maker.caseInsensitiveCompare("Apple Inc.") == .orderedSame
        guard isApple else { return .nonAppleWatch }
        guard let hardware else { return .unknown }
        return hardware.range(of: watchPattern, options: .regularExpression) != nil
            ? .appleWatch
            : .nonAppleWatch
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One bodyweight reading selected from HealthKit.
struct HealthKitBodyweightObservation: Equatable {
    let value: Double
    let sampleID: String
    let sampleAt: Date
    let sourceName: String
    let sourceBundleID: String?
    let sourceClass: HealthKitSourceClass
    let sourceModel: String?
    let sourceManufacturer: String?

    var payload: HealthKitBodyweightSample {
        HealthKitBodyweightSample(
            value: value,
            sampleId: sampleID,
            sampleAt: Self.iso8601(sampleAt),
            sourceName: sourceName,
            sourceBundleId: sourceBundleID,
            sourceClass: sourceClass.rawValue,
            sourceModel: sourceModel,
            sourceManufacturer: sourceManufacturer
        )
    }

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

/// The one bodyweight sample the app may send for today.
struct HealthKitBodyweightSelection: Equatable {
    let bodyweight: HealthKitBodyweightObservation?
    let hasStaleSample: Bool

    init(bodyweight: HealthKitBodyweightObservation?, hasStaleSample: Bool = false) {
        self.bodyweight = bodyweight
        self.hasStaleSample = hasStaleSample
    }

    var isEmpty: Bool { bodyweight == nil }

    var payload: HealthKitBodyweightSample? { bodyweight?.payload }

    /// Pick the newest eligible sample in the last 30 days.
    static func make(
        candidates: [HealthKitBodyweightObservation],
        now: Date
    ) -> HealthKitBodyweightSelection {
        let eligible = candidates.filter { isEligible($0, now: now) }
        let selected = eligible.max {
            if $0.sampleAt != $1.sampleAt { return $0.sampleAt < $1.sampleAt }
            return $0.sampleID < $1.sampleID
        }
        return HealthKitBodyweightSelection(
            bodyweight: selected,
            hasStaleSample: !candidates.isEmpty && eligible.isEmpty
        )
    }

    private static func isEligible(
        _ observation: HealthKitBodyweightObservation,
        now: Date
    ) -> Bool {
        guard observation.value.isFinite, observation.value > 0 else { return false }
        guard observation.sampleAt <= now.addingTimeInterval(5 * 60) else { return false }
        return now.timeIntervalSince(observation.sampleAt) <= 30 * 24 * 60 * 60
    }
}

enum HealthKitBodyweightState: Equatable {
    case featureDisabled
    case unavailable
    case enabled
    case noEligibleSample
    case eligibleSample
    case staleSample
    case importError(String)

    var message: String? {
        switch self {
        case .featureDisabled:
            return "HealthKit bodyweight sync is off."
        case .unavailable:
            return "HealthKit is not available on this device."
        case .enabled:
            return "HealthKit is enabled. Bodyweight is imported when Today refreshes."
        case .noEligibleSample:
            return "No eligible bodyweight sample was returned. This can mean no data or that read access was not granted."
        case .eligibleSample:
            return "A bodyweight sample is available."
        case .staleSample:
            return "The HealthKit bodyweight sample is outside the accepted window."
        case .importError(let message):
            return message
        }
    }
}

enum HealthKitBodyweightError: LocalizedError {
    case unavailable
    case query(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "HealthKit is not available on this device."
        case .query(let message):
            return message
        }
    }
}

protocol HealthKitBodyweightProviding {
    var isAvailable: Bool { get }
    /// Whether the store still has to ask for workout write access. A reinstall replaces the
    /// app's HealthKit record, so this is true again afterwards even though the bodyweight opt-in
    /// survives in the app container.
    var needsWorkoutWriteAuthorization: Bool { get }
    func requestAuthorization() async throws
    func selectBodyweight(now: Date) async throws -> HealthKitBodyweightSelection
}

extension HealthKitBodyweightProviding {
    /// A double that does not model the store reports nothing to re-ask for.
    var needsWorkoutWriteAuthorization: Bool { false }
}
