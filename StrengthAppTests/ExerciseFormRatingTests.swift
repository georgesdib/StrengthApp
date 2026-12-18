import XCTest
import StrengthCore

/// The shared form-rating ledger: one value per exercise, whichever device rated it first, while
/// the recorder can still revise its own value.
final class ExerciseFormRatingTests: XCTestCase {
    func testTheFirstRatingWinsOverTheOtherDevice() {
        var ledger = ExerciseFormRatingLedger()
        XCTAssertTrue(ledger.record(exerciseId: "squat", rating: 5, source: .watch))
        XCTAssertFalse(ledger.record(exerciseId: "squat", rating: 3, source: .phone))
        XCTAssertEqual(ledger.rating(exerciseId: "squat")?.rating, 5)
        XCTAssertEqual(ledger.rating(exerciseId: "squat")?.source, .watch)
    }

    func testTheRecorderCanReviseItsOwnRating() {
        var ledger = ExerciseFormRatingLedger()
        XCTAssertTrue(ledger.record(exerciseId: "squat", rating: 5, source: .phone))
        XCTAssertTrue(ledger.record(exerciseId: "squat", rating: 4, source: .phone))
        XCTAssertEqual(ledger.rating(exerciseId: "squat")?.rating, 4)
    }

    func testObservingARemoteRatingNeverOverwritesTheLocalOne() {
        var ledger = ExerciseFormRatingLedger()
        XCTAssertTrue(ledger.record(exerciseId: "squat", rating: 4, source: .phone))
        ledger.observe([ExerciseFormRating(exerciseId: "squat", rating: 2, source: .watch)])
        XCTAssertEqual(ledger.rating(exerciseId: "squat")?.rating, 4)

        var empty = ExerciseFormRatingLedger()
        empty.observe([ExerciseFormRating(exerciseId: "row", rating: 3, source: .watch)])
        XCTAssertEqual(empty.rating(exerciseId: "row")?.source, .watch)
    }

    func testAnInvalidRatingIsRejected() {
        var ledger = ExerciseFormRatingLedger()
        XCTAssertFalse(ledger.record(exerciseId: "squat", rating: 0, source: .phone))
        XCTAssertFalse(ledger.record(exerciseId: "squat", rating: 6, source: .phone))
        XCTAssertTrue(ledger.all.isEmpty)
    }

    func testTheLedgerRoundTripsThroughCodable() throws {
        var ledger = ExerciseFormRatingLedger()
        XCTAssertTrue(ledger.record(exerciseId: "squat", rating: 5, source: .watch))
        let data = try JSONEncoder().encode(ledger)
        XCTAssertEqual(try JSONDecoder().decode(ExerciseFormRatingLedger.self, from: data), ledger)
    }
}
