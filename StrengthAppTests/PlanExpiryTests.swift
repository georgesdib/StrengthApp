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

    /// strength-app#5: a plan pre-generated at 02:00 expires at 22:00 Europe/London, and a
    /// late-evening plan's stamp may fall past midnight. The countdown follows the
    /// server's stamp either way; there is no local TTL to apply.
    func testDayLongAndPastMidnightWindows() throws {
        let morning = try XCTUnwrap(PlanExpiry.date(from: "2026-12-20T02:00:00Z"))
        let remaining = try XCTUnwrap(
            PlanExpiry.remaining(until: "2026-12-20T22:00:00+00:00", now: morning)
        )
        XCTAssertEqual(remaining, 20 * 3_600, accuracy: 0.001)
        XCTAssertEqual(PlanExpiry.text(for: remaining), "20 h")

        let lateEvening = try XCTUnwrap(PlanExpiry.date(from: "2026-12-20T23:45:00Z"))
        let pastMidnight = try XCTUnwrap(
            PlanExpiry.remaining(until: "2026-12-21T00:30:00+00:00", now: lateEvening)
        )
        XCTAssertEqual(pastMidnight, 45 * 60, accuracy: 0.001)
    }

    /// The phone and watch caches read expiry through the same fractional-second parser
    /// as the countdown, so a fractional stamp cannot fail open and never expire.
    func testCachesExpireOnFractionalSecondStamps() {
        let plan = FaultTestData.cachedPlan().plan
        let phone = CachedIssuedPlan(
            issuedPlanId: "plan-1", executionId: "workout-1", forDate: "2020-01-01",
            sessionType: "squat", expiresAt: "2020-01-01T00:00:00.500Z", plan: plan
        )
        XCTAssertTrue(phone.isExpired)
        let watch = WatchPlanCache(
            issuedPlanId: "plan-1", executionId: "workout-1", forDate: "2020-01-01",
            sessionType: "squat", expiresAt: "2020-01-01T00:00:00.500Z", plan: plan
        )
        XCTAssertTrue(watch.isExpired)
    }

    func testUnreadableTimestampHasNoCountdown() {
        XCTAssertNil(PlanExpiry.date(from: "not a date"))
        XCTAssertNil(PlanExpiry.remaining(until: ""))
        XCTAssertNil(PlanExpiry.remaining(until: "2026-13-40T99:99:99Z"))
    }
}
