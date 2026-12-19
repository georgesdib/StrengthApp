import XCTest
import StrengthCore

final class WatchWorkoutStatusTests: XCTestCase {
    private func status(
        phase: String,
        pending: Int = 0,
        acknowledged: Bool = false,
        workoutId: String? = "w1"
    ) -> WatchWorkoutStatus {
        WatchWorkoutStatus(
            workoutId: workoutId,
            sessionId: "s1",
            pendingCount: pending,
            phase: phase,
            finishAcknowledged: acknowledged
        )
    }

    func testAnActiveOrFinishingSessionKeepsTheCard() {
        XCTAssertFalse(status(phase: "active").sessionEnded)
        XCTAssertFalse(status(phase: "finishing", pending: 2).sessionEnded)
    }

    func testAFinishedOrAbandonedSessionEndsTheCard() {
        XCTAssertTrue(status(phase: "finished").sessionEnded)
        XCTAssertTrue(status(phase: "abandoned").sessionEnded)
    }

    func testAnEndedElsewhereSessionEndsTheCard() {
        XCTAssertTrue(status(phase: "ended(StrengthCore.WatchEndedReason.completed)").sessionEnded)
    }

    func testAnAcknowledgedFinishEndsTheCard() {
        XCTAssertTrue(status(phase: "finishing", pending: 0, acknowledged: true).sessionEnded)
    }

    func testAFinishedHeldStatusEndsTheCardButIsNotAnAcknowledgedCommit() {
        let held = status(phase: "finished", pending: 0, acknowledged: false)
        XCTAssertTrue(held.sessionEnded)
        XCTAssertFalse(held.finishAcknowledged)
        XCTAssertFalse(held.hasPendingWork(for: "w1"))
        XCTAssertFalse(held.hasPendingWork(for: "other"))
    }

    func testAFinishingStatusStillHasPendingWork() {
        let pending = status(phase: "finishing", pending: 1, acknowledged: false)
        XCTAssertFalse(pending.sessionEnded)
        XCTAssertTrue(pending.hasPendingWork(for: "w1"))
    }

    func testAStatusWithoutAWorkoutNeverEndsACard() {
        XCTAssertFalse(status(phase: "finished", workoutId: nil).sessionEnded)
    }

    func testTheBuildStampTravelsWithTheStatus() {
        let status = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            build: "c79a86f"
        )
        guard let message = status.message,
              let decoded = WatchWorkoutStatus.decode(message) else {
            return XCTFail("the status did not round-trip through the relay payload")
        }
        XCTAssertEqual(decoded.build, "c79a86f")
    }

    func testHealthKitOwnershipTravelsWithTheStatus() {
        let status = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            phase: "active",
            finishAcknowledged: false,
            healthKitActive: true
        )
        guard let message = status.message,
              let decoded = WatchWorkoutStatus.decode(message) else {
            return XCTFail("the status did not round-trip through the relay payload")
        }
        XCTAssertEqual(decoded.healthKitActive, true)
    }

    func testWatchHealthUnsavedMessageRoundTrips() throws {
        let report = WatchHealthUnsaved(
            workoutID: "w1",
            sessionID: "s1",
            startedAt: "2026-12-07T10:00:00Z",
            endedAt: "2026-12-07T11:00:00Z",
            failure: "HealthKit refused"
        )
        let message = try XCTUnwrap(report.message)
        XCTAssertEqual(WatchHealthUnsaved.decode(message), report)
        XCTAssertNil(WatchHealthUnsaved.decode(["watch_status": "x"]))
    }

    func testAStatusFromAWatchWithoutAStampStillDecodes() {
        // A watch built before the stamp existed must not break the phone's relay.
        let legacy = #"{"workoutId":"w1","sessionId":"s1","pendingCount":0,"phase":"active","finishAcknowledged":false,"updatedAt":"2026-11-27T00:00:00Z"}"#
        guard let decoded = WatchWorkoutStatus.decode(["watch_status": legacy]) else {
            return XCTFail("a status without a build did not decode")
        }
        XCTAssertNil(decoded.build)
        XCTAssertFalse(decoded.sessionEnded)
    }

    func testAConflictCountTravelsWithTheStatusAndBlocksSettlement() {
        let conflict = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 1,
            conflictCount: 1,
            phase: "finished",
            finishAcknowledged: true
        )
        guard let message = conflict.message,
              let decoded = WatchWorkoutStatus.decode(message) else {
            return XCTFail("the conflict count did not round-trip through the relay payload")
        }
        XCTAssertEqual(decoded.conflictCount, 1)
        XCTAssertTrue(decoded.hasUnresolvedConflicts)
        XCTAssertTrue(decoded.hasPendingWork(for: "w1"))
    }

    func testAFiniteConflictCountAlsoKeepsPendingWorkWhenPendingIsZero() {
        let conflict = WatchWorkoutStatus(
            workoutId: "w1",
            sessionId: "s1",
            pendingCount: 0,
            conflictCount: 1,
            phase: "finished",
            finishAcknowledged: true
        )
        XCTAssertTrue(conflict.hasUnresolvedConflicts)
        XCTAssertTrue(conflict.hasPendingWork(for: "w1"))
    }
}
