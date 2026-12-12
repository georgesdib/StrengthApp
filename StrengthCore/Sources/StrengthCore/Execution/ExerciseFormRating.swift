import Foundation

/// Which device recorded an exercise's form rating. The rating is shared state now, so the other
/// device names where the value came from instead of offering a second, competing rating.
public enum ExerciseFormRatingSource: String, Codable, Equatable, Sendable {
    case phone
    case watch
}

/// One 1-5 post-lift form rating for an exercise.
public struct ExerciseFormRating: Codable, Equatable, Sendable {
    public let exerciseId: String
    public let rating: Int
    public let source: ExerciseFormRatingSource

    public init(exerciseId: String, rating: Int, source: ExerciseFormRatingSource) {
        self.exerciseId = exerciseId
        self.rating = rating
        self.source = source
    }
}

/// The shared form-rating ledger. The first rating of an exercise wins, so the other device does
/// not append a second value for the same lift; the recorder can still revise its own rating,
/// which appends and shows the newest value, as before.
public struct ExerciseFormRatingLedger: Codable, Equatable, Sendable {
    public private(set) var ratings: [String: ExerciseFormRating]

    public init(ratings: [String: ExerciseFormRating] = [:]) {
        self.ratings = ratings
    }

    public func rating(exerciseId: String) -> ExerciseFormRating? {
        ratings[exerciseId]
    }

    public var all: [ExerciseFormRating] {
        ratings.values.sorted { $0.exerciseId < $1.exerciseId }
    }

    /// True when this device should send its rating. A rating the other device recorded is kept;
    /// a rating this device recorded before may be revised.
    @discardableResult
    public mutating func record(
        exerciseId: String,
        rating: Int,
        source: ExerciseFormRatingSource
    ) -> Bool {
        guard (1...5).contains(rating) else { return false }
        if let existing = ratings[exerciseId], existing.source != source {
            return false
        }
        ratings[exerciseId] = ExerciseFormRating(
            exerciseId: exerciseId,
            rating: rating,
            source: source
        )
        return true
    }

    /// Adopts a rating the other device reported. The first known rating wins; a late arrival
    /// never overwrites this device's own value.
    public mutating func observe(_ remote: [ExerciseFormRating]) {
        for rating in remote where ratings[rating.exerciseId] == nil {
            ratings[rating.exerciseId] = rating
        }
    }

    public mutating func clear() {
        ratings.removeAll()
    }
}
