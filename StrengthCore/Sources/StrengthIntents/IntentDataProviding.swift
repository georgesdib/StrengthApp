import Foundation
import StrengthCore

/// Failures an intent can report to Siri. The text is user-facing: keep it short and actionable.
public enum IntentServiceError: LocalizedError, Equatable {
    /// The app has not been paired with a server yet.
    case notPaired
    /// The app is paired but the request failed. The message comes from the server or transport.
    case requestFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notPaired:
            return "Open StrengthApp and pair this iPhone with your server first."
        case .requestFailed(let message):
            return message
        }
    }
}

#if os(iOS)
/// An authoritative server value included with an explicit Siri estimate request.
public struct SiriAuthoritativeValue: Equatable, Sendable {
    public let value: Double
    public let unit: String?

    public init(value: Double, unit: String?) {
        self.value = value
        self.unit = unit
    }
}

/// Server-returned input for one explicit Siri estimate request. This is a carrier for facts,
/// not a place to calculate or persist a training value.
public struct SiriEstimateFacts: Equatable, Sendable {
    public let field: String
    public let fieldLabel: String
    public let exerciseName: String?
    public let targetDate: String?
    public let authoritative: SiriAuthoritativeValue?
    public let authoritativeDate: String?
    public let factsJSON: String

    public init(
        field: String,
        fieldLabel: String,
        exerciseName: String?,
        targetDate: String?,
        authoritative: SiriAuthoritativeValue?,
        authoritativeDate: String?,
        factsJSON: String
    ) {
        self.field = field
        self.fieldLabel = fieldLabel
        self.exerciseName = exerciseName
        self.targetDate = targetDate
        self.authoritative = authoritative
        self.authoritativeDate = authoritativeDate
        self.factsJSON = factsJSON
    }
}
#endif

/// The read-only facts an intent needs. The app implements this over its paired REST session;
/// tests and previews use a stub. Nothing here computes a training value.
///
/// Main-actor bound because the app's API client is: intents hop once with `await`.
@MainActor
public protocol IntentDataProviding: AnyObject, Sendable {
    func overview(windowWeeks: Int) async throws -> IntelligenceEnvelope
    func weeklyReview() async throws -> IntelligenceEnvelope
    func progression(exerciseID: String) async throws -> IntelligenceEnvelope
    func exerciseCatalogue() async throws -> [ExerciseEntity]
    func lastWorkout() async throws -> LastWorkoutSummary?
    #if os(iOS)
    func siriEstimateFacts(
        field: String,
        exerciseID: String?,
        exerciseName: String?,
        targetDate: String?
    ) async throws -> SiriEstimateFacts?
    #endif
}

/// Process-wide registration point. The app registers its provider at launch; an intent that runs
/// before registration reports `notPaired` instead of crashing.
@MainActor
public enum IntentServices {
    private static var registered: (any IntentDataProviding)?

    public static func register(_ provider: any IntentDataProviding) {
        registered = provider
    }

    public static func provider() throws -> any IntentDataProviding {
        guard let registered else { throw IntentServiceError.notPaired }
        return registered
    }
}
