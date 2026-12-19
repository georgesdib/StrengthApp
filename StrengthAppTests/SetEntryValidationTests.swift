import XCTest
@testable import StrengthCore

/// Capture-time set bounds matching the server's add-set validation.
final class SetEntryValidationTests: XCTestCase {
    func testZeroRepsIsValid() {
        XCTAssertNil(SetEntryValidation.validate(reps: 0, rir: 6, loadKg: 20))
        XCTAssertNil(SetEntryValidation.validate(reps: 0, rir: nil, loadKg: nil))
    }

    func testNegativeRepsIsRefusedWithMessage() {
        XCTAssertEqual(SetEntryValidation.validate(reps: -1, rir: nil), .negativeReps)
        XCTAssertEqual(
            SetEntryValidation.Violation.negativeReps.message,
            "Reps cannot be negative."
        )
    }

    func testRirBoundsAreZeroThroughSix() {
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: 0))
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: 6))
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: nil))
        XCTAssertEqual(SetEntryValidation.validate(reps: 5, rir: -1), .rirOutOfRange)
        XCTAssertEqual(SetEntryValidation.validate(reps: 5, rir: 7), .rirOutOfRange)
        XCTAssertEqual(
            SetEntryValidation.Violation.rirOutOfRange.message,
            "RIR must be 0-6."
        )
    }

    func testInvalidLoadIsRefused() {
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: 3, loadKg: 0))
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: 3, loadKg: 82.5))
        XCTAssertEqual(SetEntryValidation.validate(reps: 5, rir: 3, loadKg: -1), .invalidLoad)
        XCTAssertEqual(
            SetEntryValidation.validate(reps: 5, rir: 3, loadKg: .nan),
            .invalidLoad
        )
        XCTAssertEqual(
            SetEntryValidation.validate(reps: 5, rir: 3, loadKg: .infinity),
            .invalidLoad
        )
    }

    func testInvalidVelocityIsRefused() {
        XCTAssertNil(SetEntryValidation.validate(reps: 5, rir: 3, velocityMps: 0.5))
        XCTAssertEqual(
            SetEntryValidation.validate(reps: 5, rir: 3, velocityMps: 0),
            .invalidVelocity
        )
        XCTAssertEqual(
            SetEntryValidation.validate(reps: 5, rir: 3, velocityMps: -0.5),
            .invalidVelocity
        )
        XCTAssertEqual(
            SetEntryValidation.validate(reps: 5, rir: 3, velocityMps: .nan),
            .invalidVelocity
        )
    }
}
