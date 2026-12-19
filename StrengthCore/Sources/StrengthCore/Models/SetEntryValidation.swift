import Foundation

/// The capture-time bounds of a performed set, mirroring the server's add-set validation.
///
/// The server refuses a set with negative reps, an RIR outside `0...6`, a negative load, or a
/// non-positive mean velocity. A queued set that violates one of these would strand at sync as
/// a conflict, so the client refuses it at capture with a clear message instead.
public enum SetEntryValidation {
    /// The server's minimum number of performed repetitions. Zero is allowed.
    public static let minimumReps = 0

    /// The server's accepted reps-in-reserve range; `nil` means "not recorded".
    public static let rirRange = 0...6

    /// Why a parsed set entry cannot be recorded.
    public enum Violation: Equatable, Sendable {
        /// The entry has fewer than zero repetitions.
        case negativeReps
        /// The entry records an RIR outside `0...6`.
        case rirOutOfRange
        /// The entry has a non-finite or negative load.
        case invalidLoad
        /// The entry has a non-finite or non-positive mean velocity.
        case invalidVelocity

        /// The message shown beside the set-entry fields.
        public var message: String {
            switch self {
            case .negativeReps:
                return "Reps cannot be negative."
            case .rirOutOfRange:
                return "RIR must be 0-6."
            case .invalidLoad:
                return "Load must be a non-negative number."
            case .invalidVelocity:
                return "Velocity must be a positive number."
            }
        }
    }

    /// Validates the parsed set values before they are turned into a request.
    ///
    /// - Parameters:
    ///   - reps: Performed repetitions; must be at least zero.
    ///   - rir: Reps in reserve, or `nil` when not recorded; must be `0...6`.
    ///   - loadKg: Optional load in kilograms; must be finite and non-negative.
    ///   - velocityMps: Optional mean velocity; must be finite and positive.
    /// - Returns: The first violation, or `nil` when the entry is valid.
    public static func validate(
        reps: Int,
        rir: Int?,
        loadKg: Double? = nil,
        velocityMps: Double? = nil
    ) -> Violation? {
        if reps < minimumReps { return .negativeReps }
        if let rir, !rirRange.contains(rir) { return .rirOutOfRange }
        if let loadKg, !loadKg.isFinite || loadKg < 0 { return .invalidLoad }
        if let velocityMps, !velocityMps.isFinite || velocityMps <= 0 {
            return .invalidVelocity
        }
        return nil
    }
}
