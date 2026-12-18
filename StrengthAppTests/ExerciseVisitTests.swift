import XCTest
import StrengthCore

/// The shared exercise-visit ledger: the earliest start and the earliest end win, so two devices
/// record one window while the sets from both still count.
final class ExerciseVisitTests: XCTestCase {
    private let base = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func start(_ ledger: inout ExerciseVisitLedger, at offset: TimeInterval) -> Bool {
        ledger.start(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base.addingTimeInterval(offset)
        )
    }

    private func end(
        _ ledger: inout ExerciseVisitLedger,
        at offset: TimeInterval,
        startedAt startOffset: TimeInterval = 0
    ) -> Bool {
        ledger.end(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            at: base.addingTimeInterval(offset),
            startedAt: base.addingTimeInterval(startOffset)
        )
    }

    func testFirstStartWinsAndASecondDeviceDoesNotOpenTheVisitAgain() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertFalse(start(&ledger, at: 60))
        XCTAssertEqual(ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.startedAt, base)
    }

    func testFirstEndWinsAndALaterEndIsSuppressed() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        XCTAssertFalse(end(&ledger, at: 420))
        XCTAssertEqual(
            ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.endedAt,
            base.addingTimeInterval(300)
        )
    }

    func testASetAfterTheEndOpensANewVisit() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        XCTAssertTrue(start(&ledger, at: 600))
        XCTAssertNil(ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.endedAt)
        XCTAssertTrue(end(&ledger, at: 900, startedAt: 600))
        XCTAssertEqual(
            ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.endedAt,
            base.addingTimeInterval(900)
        )
    }

    func testAStartInsideAnEndedWindowIsNotANewVisit() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        // A late or clock-skewed start from the other device still belongs to that window.
        XCTAssertFalse(start(&ledger, at: 200))
        XCTAssertEqual(
            ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.startedAt,
            base
        )
    }

    func testAnEndWithNoKnownVisitStillRecordsTheWindow() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(end(&ledger, at: 300, startedAt: 0))
        let visit = ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")
        XCTAssertEqual(visit?.startedAt, base)
        XCTAssertEqual(visit?.endedAt, base.addingTimeInterval(300))
        XCTAssertFalse(end(&ledger, at: 360, startedAt: 0))
    }

    func testObservingAnEarlierStartMovesTheWindowAndKeepsTheEarliestEnd() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 60))
        ledger.observe(ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base,
            endedAt: base.addingTimeInterval(300)
        ))
        let visit = ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")
        XCTAssertEqual(visit?.startedAt, base)
        XCTAssertEqual(visit?.endedAt, base.addingTimeInterval(300))
    }

    func testObservingALaterStartWhileOpenKeepsTheVisitAndTakesItsEnd() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        ledger.observe(ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base.addingTimeInterval(60),
            endedAt: base.addingTimeInterval(300)
        ))
        let visit = ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")
        XCTAssertEqual(visit?.startedAt, base)
        XCTAssertEqual(visit?.endedAt, base.addingTimeInterval(300))
    }

    func testObservingASecondEndTakesTheEarlierOne() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        ledger.observe(ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base,
            endedAt: base.addingTimeInterval(200)
        ))
        XCTAssertEqual(
            ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.endedAt,
            base.addingTimeInterval(200)
        )
    }

    func testObservingAStartAfterTheEndReplacesTheWindow() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        ledger.observe(ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base.addingTimeInterval(600),
            endedAt: base.addingTimeInterval(900)
        ))
        let visit = ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")
        XCTAssertEqual(visit?.startedAt, base.addingTimeInterval(600))
        XCTAssertEqual(visit?.endedAt, base.addingTimeInterval(900))
    }

    func testObservingAnEndBeforeTheStartLeavesTheWindowOpen() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 300))
        ledger.observe(ExerciseVisit(
            planItemIndex: 0,
            exerciseId: "competition_squat",
            startedAt: base.addingTimeInterval(300),
            endedAt: base.addingTimeInterval(100)
        ))
        XCTAssertNil(ledger.visit(planItemIndex: 0, exerciseId: "competition_squat")?.endedAt)
    }

    func testVisitsAreKeyedByPlanSlotAndSorted() {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(ledger.start(planItemIndex: 2, exerciseId: "row", at: base))
        XCTAssertTrue(ledger.start(planItemIndex: nil, exerciseId: "curl", at: base.addingTimeInterval(-60)))
        XCTAssertEqual(ledger.all.map(\.key), ["exercise:curl", "item:2"])
        XCTAssertEqual(ledger.visit(planItemIndex: 2, exerciseId: "row")?.planItemIndex, 2)
        XCTAssertNil(ledger.visit(planItemIndex: 1, exerciseId: "row"))
    }

    func testTheLedgerRoundTripsThroughCodable() throws {
        var ledger = ExerciseVisitLedger()
        XCTAssertTrue(start(&ledger, at: 0))
        XCTAssertTrue(end(&ledger, at: 300))
        let data = try JSONEncoder().encode(ledger)
        let decoded = try JSONDecoder().decode(ExerciseVisitLedger.self, from: data)
        XCTAssertEqual(decoded, ledger)
    }
}
