import XCTest

@testable import StrengthCore

/// The pre-start countdown: how much window is left and how it reads.
final class PlanExpiryTests: XCTestCase {
    func testRemainingMeasuresTheWindow() throws {
        let now = try XCTUnwrap(PlanExpiry.date(from: "2026-12-14T20:00:00Z"))
        let remaining = try XCTUnwrap(
            PlanExpiry.remaining(until: "2026-12-14T21:30:00+00:00", now: now)
        )
        XCTAssertEqual(remaining, 5_400, accuracy: 0.001)
    }

    func testTextCompactsHoursMinutesAndSeconds() {
        XCTAssertEqual(PlanExpiry.text(for: 3 * 3_600 + 12 * 60), "3 h 12 m")
        XCTAssertEqual(PlanExpiry.text(for: 3 * 3_600), "3 h")
        XCTAssertEqual(PlanExpiry.text(for: 12 * 60 + 30), "12 m")
        XCTAssertEqual(PlanExpiry.text(for: 48), "48 s")
        XCTAssertEqual(PlanExpiry.text(for: -5), "0 s")
    }

    func testFractionalSecondTimestampsAreParsed() throws {
        let now = try XCTUnwrap(PlanExpiry.date(from: "2026-12-14T20:00:00Z"))
        let fractional = try XCTUnwrap(
            PlanExpiry.date(from: "2026-12-14T21:30:00.250Z")
        )
        XCTAssertEqual(fractional.timeIntervalSince(now), 5_400.25, accuracy: 0.001)
        let offsetFraction = try XCTUnwrap(
            PlanExpiry.date(from: "2026-12-14T21:30:00.5+00:00")
        )
        XCTAssertEqual(offsetFraction.timeIntervalSince(now), 5_400.5, accuracy: 0.001)
        XCTAssertEqual(
            try XCTUnwrap(
                PlanExpiry.remaining(until: "2026-12-14T21:30:00.250Z", now: now)
            ),
            5_400.25,
            accuracy: 0.001
        )
    }

    func testUnreadableTimestampHasNoCountdown() {
        XCTAssertNil(PlanExpiry.date(from: "not a date"))
        XCTAssertNil(PlanExpiry.remaining(until: ""))
        XCTAssertNil(PlanExpiry.remaining(until: "2026-13-40T99:99:99Z"))
    }
}
