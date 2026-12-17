import XCTest

@testable import StrengthApp
import StrengthCore

final class OfflineLedgerMergeTests: XCTestCase {
    private var fileURL: URL!
    private var clock: Date!
    private var store: OfflineCaptureStore!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-ledger-\(UUID().uuidString).json")
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        store = OfflineCaptureStore(fileURL: fileURL, now: { [unowned self] in self.clock })
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private func workout(id: String = "exec-1") -> WorkoutDetail {
        WorkoutDetail(
            workoutId: id,
            prescriptionId: "plan-1",
            forDate: "2026-11-23",
            sessionType: "squat",
            status: "in_progress",
            plan: PrescriptionPlan(
                forDate: "2026-11-23",
                sessionType: "squat",
                sessionLabel: "Squat",
                items: [
                    PrescriptionItem(
                        orderIndex: 0, exerciseId: "competition_squat", sets: 3,
                        repsLow: 5, repsHigh: 5, loadKg: 140, loadBasis: "external",
                        rirTarget: 2, effortModel: "rir", refs: nil, restS: 180,
                        essential: true
                    )
                ],
                warnings: nil, issues: nil
            ),
            sets: [], forms: [], elapsedSeconds: 0, sessionRpe: nil,
            startedAt: "2026-11-23T10:00:00Z"
        )
    }

    private func operation(
        id: String = "op-add",
        localSetId: Int = -1,
        createdAt: Date? = nil
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "exec-1",
            body: .addSet(AddSetRequest(
                exerciseId: "competition_squat", loadKg: 140, reps: 3, rir: 2,
                velocityMps: nil, setIndex: 1, planItemIndex: 0
            )),
            createdAt: createdAt ?? clock,
            localSetId: localSetId,
            deviceId: "watch-1"
        )
    }

    private func substitution(
        id: String,
        exerciseId: String,
        planItemIndex: Int = 0
    ) -> OfflineOperation {
        OfflineOperation(
            operationId: id,
            workoutId: "exec-1",
            body: .executionChange(ExecutionChangeRequest(
                eventId: id,
                change: "substitution",
                planItemIndex: planItemIndex,
                exerciseId: exerciseId
            )),
            createdAt: clock,
            deviceId: "phone-1"
        )
    }

    private func completionEvent(id: String) -> ExecutionEvent {
        ExecutionEvent(
            eventId: id,
            eventType: .exerciseCompleted,
            occurredAt: "2026-11-23T10:05:00Z",
            planItemIndex: 0,
            payload: ["exercise_id": .string("competition_squat")]
        )
    }

    private func localChange(
        operationId: String,
        exerciseId: String,
        planItemIndex: Int = 0
    ) -> ExecutionChange {
        ExecutionChange(
            kind: "substitution",
            planItemIndex: planItemIndex,
            exerciseId: exerciseId,
            localState: "pending",
            localOperationId: operationId
        )
    }

    /// A completion event whose write is retried keeps its derived id, so the merge must not
    /// queue that id twice: the server deduplicates a repeated id across requests but refuses
    /// one inside a batch, which would reject the whole batch.
    func testARetriedCompletionIsNotQueuedTwiceInOneBatch() throws {
        _ = try store.setActiveWorkout(workout())
        let event = completionEvent(id: "11111111-1111-8111-8111-111111111111")
        _ = try store.appendExecutionEvents(
            workoutId: "exec-1", events: [event], activeWorkout: workout()
        )
        _ = try store.appendExecutionEvents(
            workoutId: "exec-1", events: [event], activeWorkout: workout()
        )

        let queued = try store.load().operations.flatMap { operation -> [ExecutionEvent] in
            guard case .executionEvents(let events) = operation.body else { return [] }
            return events
        }
        XCTAssertEqual(queued.count, 1, "a retried completion must not enter the batch twice")
    }

    /// The finish clears the capture. A completion that reached the capture but not the server
    /// has to outlive that clear, while the finished session's other queued work does not.
    func testClearingAfterAFinishKeepsUndeliveredExecutionEvents() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(operation())
        _ = try store.appendExecutionEvents(
            workoutId: "exec-1",
            events: [completionEvent(id: "22222222-2222-8222-8222-222222222222")],
            activeWorkout: nil
        )

        let cleared = try store.clear(keepingExecutionEventsFor: "exec-1")

        XCTAssertNil(cleared.activeWorkout, "the finished session must not come back")
        XCTAssertEqual(cleared.operations.count, 1, "only the undelivered telemetry survives")
        guard case .executionEvents(let kept) = cleared.operations[0].body else {
            return XCTFail("the retained operation must still be an execution-events batch")
        }
        XCTAssertEqual(kept.count, 1)
    }

    func testVersionOneCaptureMigratesInPlace() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(operation())
        // Encode the current file, then strip the ledger-only fields and set version 1: the
        // exact shape an app updated mid-workout finds on disk.
        let data = try Data(contentsOf: fileURL)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object["version"] = 1
        if var operations = object["operations"] as? [[String: Any]], !operations.isEmpty {
            for key in ["deviceId", "deviceSeq", "createdAtLocal", "clockOffsetSeconds",
                        "planWatermark", "ackState"] {
                operations[0].removeValue(forKey: key)
            }
            object["operations"] = operations
        }
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.version, OfflineCapture.currentVersion)
        let op = try XCTUnwrap(loaded.operations.first)
        XCTAssertEqual(op.operationId, "op-add")
        XCTAssertEqual(op.localSetId, -1)
        XCTAssertEqual(op.createdAtLocal, op.createdAt)
        XCTAssertEqual(op.deviceSeq, 0)
        XCTAssertEqual(op.ackState, .pending)
        // The migrated file on disk is the current ledger version.
        let migrated = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
            as? [String: Any]
        XCTAssertEqual(migrated?["version"] as? Int, OfflineCapture.currentVersion)
    }

    func testLedgerEntriesAreNotAgedOutBeforeAcknowledgement() throws {
        _ = try store.setActiveWorkout(workout())
        let veryOld = OfflineOperation(
            operationId: "op-old",
            workoutId: "exec-1",
            body: .rateForm(FormRatingRequest(
                exerciseId: "competition_squat", rating: 4, note: nil
            )),
            createdAt: clock.addingTimeInterval(-365 * 24 * 60 * 60),
            deviceId: "phone-1"
        )
        _ = try store.record(veryOld)
        let retained = try store.load().operations
        XCTAssertEqual(retained.count, 1)
        XCTAssertEqual(retained.first?.state, .pending)
        XCTAssertEqual(retained.first?.ackState, .pending)
        XCTAssertEqual(try store.replayable().count, 1)
    }

    func testAnAbandonEntrySurvivesTheVersionTwoMigration() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(OfflineOperation(
            operationId: "op-abandon",
            workoutId: "exec-1",
            body: .abandon,
            createdAt: clock,
            deviceId: "watch-1"
        ))
        // Rewrite the file as a version-2 capture, the shape the previous client release wrote.
        let data = try Data(contentsOf: fileURL)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object["version"] = 2
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.version, OfflineCapture.currentVersion)
        let entry = try XCTUnwrap(loaded.operations.first)
        XCTAssertEqual(entry.kind, .abandon)
        XCTAssertEqual(entry.kind.label, "Discard workout")
        XCTAssertEqual(entry.state, .pending)
        XCTAssertEqual(entry.operationId, "op-abandon")
    }

    func testLedgerProvenanceComesFromTheActiveSession() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.setSession(WatchSessionRecord(
            sessionUUID: "session-1",
            deviceId: "watch-1",
            startedAt: clock,
            clockOffsetSeconds: -12,
            execution: ExecutionView(watermark: 4)
        ))
        _ = try store.record(OfflineOperation(
            operationId: "op-provenance",
            workoutId: "exec-1",
            body: .rateForm(FormRatingRequest(
                exerciseId: "competition_squat", rating: 4, note: nil
            )),
            createdAt: clock
        ))
        let entry = try XCTUnwrap(try store.load().operations.first)
        XCTAssertEqual(entry.deviceId, "watch-1")
        XCTAssertEqual(entry.clockOffsetSeconds, -12)
        XCTAssertEqual(entry.planWatermark, 4)
        XCTAssertEqual(entry.createdAtLocal, clock)
        XCTAssertEqual(entry.entryId, "op-provenance")
    }

    func testCollisionRewriteChangesOnlyTheSetIndex() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(operation(id: "op-collision", localSetId: -7))
        let updated = try store.replaceAddSetIndex(
            operationId: "op-collision",
            setIndex: 9
        )
        guard case .addSet(let body) = updated.operations.first?.body else {
            return XCTFail("expected add-set body")
        }
        XCTAssertEqual(body.setIndex, 9)
        XCTAssertEqual(body.exerciseId, "competition_squat")
        XCTAssertEqual(body.loadKg, 140)
        XCTAssertEqual(body.reps, 3)
        XCTAssertEqual(body.rir, 2)
        XCTAssertEqual(body.planItemIndex, 0)
    }

    func testReplacingASubstitutionDropsItsOptimisticChange() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(substitution(id: "change-a", exerciseId: "front_squat"))
        _ = try store.record(
            substitution(id: "change-other", exerciseId: "front_squat", planItemIndex: 1)
        )
        _ = try store.setLocalExecutionChanges([
            localChange(operationId: "change-a", exerciseId: "front_squat"),
            localChange(
                operationId: "change-other", exerciseId: "front_squat", planItemIndex: 1
            ),
        ])

        let updated = try store.replace(
            substitution(id: "change-b", exerciseId: "safety_bar_squat"),
            removing: { $0.operationId == "change-a" },
            activeWorkout: workout()
        )

        XCTAssertEqual(updated.operations.map(\.operationId), ["change-other", "change-b"])
        XCTAssertEqual(
            updated.localExecutionChanges?.compactMap(\.localOperationId),
            ["change-other"],
            "the replaced substitution's optimistic row leaves with its operation"
        )
        // A relaunch reads the same file; the removed row must not come back to override the
        // acknowledged replacement.
        let reloaded = try OfflineCaptureStore(fileURL: fileURL).load()
        XCTAssertEqual(
            reloaded.localExecutionChanges?.compactMap(\.localOperationId),
            ["change-other"]
        )
    }

    func testLoadingACaptureDropsAnOverlayWithoutItsOperation() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.setLocalExecutionChanges([
            localChange(operationId: "gone-operation", exerciseId: "front_squat"),
            ExecutionChange(
                kind: "substitution",
                planItemIndex: 1,
                exerciseId: "front_squat",
                localState: "rejected",
                localOperationId: "refused-operation"
            ),
        ])

        // A capture written before the replacement fix can still carry an overlay entry whose
        // operation was replaced or acknowledged. Loading repairs it; a rejected row stays for
        // the athlete to discard.
        let loaded = try OfflineCaptureStore(fileURL: fileURL).load()
        XCTAssertEqual(
            loaded.localExecutionChanges?.compactMap(\.localOperationId),
            ["refused-operation"]
        )
    }

    func testRemovedSetIdsAreRecordedAndResetForANewWorkout() throws {
        _ = try store.setActiveWorkout(workout())
        _ = try store.record(substitution(id: "change-b", exerciseId: "safety_bar_squat"))
        _ = try store.acknowledge(
            "change-b", activeWorkout: workout(), notingRemovedSetId: 4
        )
        XCTAssertEqual(
            try store.load().removedServerSetIds, [4],
            "a confirmed removal is recorded with its acknowledgement"
        )

        _ = try store.noteRemovedServerSetIds([5, 9], activeWorkout: workout())
        XCTAssertEqual(try store.load().removedServerSetIds, [4, 5, 9], "the removal list is durable")

        // A removal list belongs to one workout: the watch is never told to drop a new session's
        // rows, even if a set id from the old one is reused in a test.
        _ = try store.setActiveWorkout(workout(id: "exec-2"))
        XCTAssertNil(try store.load().removedServerSetIds)
    }

    func testRewritingACaptureKeepsTheCachedPlan() throws {
        _ = try store.setActiveWorkout(workout())
        let catalogue = LoadCatalogue(
            catalogueVersion: "load-catalogue/v1", asOf: "2026-11-23",
            exercises: ["competition_squat": LoadCatalogueEntry(
                loadSource: "e1rm", baseLoadKg: 163.3, accessoryLoadKg: 140,
                incrementKg: 0.5, bodyweight: false, power: false
            )]
        )
        let cached = CachedIssuedPlan(
            issuedPlanId: "plan-1", executionId: "exec-1", forDate: "2026-11-23",
            sessionType: "squat", expiresAt: "2026-11-23T14:00:00Z",
            plan: try XCTUnwrap(workout().plan), loadCatalogue: catalogue
        )
        _ = try store.setCachedPlan(cached)
        let loaded = try store.load()
        XCTAssertEqual(loaded.cachedPlan?.executionId, "exec-1")
        XCTAssertEqual(loaded.cachedPlan?.loadCatalogue?.version, "load-catalogue/v1")
    }

    func testMergeRenumbersCollisionsInCaptureOrderAndKeepsWarmups() {
        let existing: [(exerciseId: String, setIndex: Int)] = [
            ("competition_squat", 1), ("competition_squat", 2),
            ("bench_press", 1),
        ]
        let incoming = [
            ProvisionalSet(deviceId: "watch-1", localSetId: "a",
                           exerciseId: "competition_squat", setIndex: 2),
            ProvisionalSet(deviceId: "watch-1", localSetId: "b",
                           exerciseId: "competition_squat", setIndex: 3),
            ProvisionalSet(deviceId: "watch-1", localSetId: "c",
                           exerciseId: "competition_squat", setIndex: 1000),
            ProvisionalSet(deviceId: "watch-1", localSetId: "d",
                           exerciseId: "competition_squat", setIndex: 1000),
            ProvisionalSet(deviceId: "watch-1", localSetId: "e",
                           exerciseId: "bench_press", setIndex: 1),
        ]
        let merged = SetMerge.renumber(incoming, existing: existing)
        XCTAssertEqual(merged.map(\.setIndex), [3, 4, 1000, 1001, 2])
        XCTAssertEqual(merged.map(\.localSetId), ["a", "b", "c", "d", "e"])
        XCTAssertTrue(merged.allSatisfy { $0.deviceId == "watch-1" })
    }

    func testMergeNeverRejectsAnEmptyOrZeroIndex() {
        let merged = SetMerge.renumber(
            [ProvisionalSet(deviceId: "watch-1", localSetId: "a",
                            exerciseId: "competition_squat", setIndex: 0)],
            existing: [("competition_squat", 1), ("competition_squat", 2)]
        )
        XCTAssertEqual(merged.first?.setIndex, 3)
    }

    func testLocalSetMapTranslatesOnlyAcknowledgedSets() {
        var map = LocalSetMap()
        XCTAssertEqual(
            map.reference(deviceId: "watch-1", localSetId: "local-1"),
            .localLedger
        )
        map.record(deviceId: "watch-1", localSetId: "local-1", setId: 42)
        XCTAssertEqual(
            map.reference(deviceId: "watch-1", localSetId: "local-1"),
            .server(setId: 42)
        )
        XCTAssertEqual(
            map.reference(deviceId: "phone-1", localSetId: "local-1"),
            .localLedger
        )
    }

    func testPlanCacheFileRoundTripsPlanAndCatalogue() throws {
        let cache = WatchPlanCache(
            issuedPlanId: "plan-1",
            executionId: "exec-1",
            forDate: "2026-11-23",
            sessionType: "squat",
            expiresAt: "2026-11-23T14:00:00Z",
            plan: try XCTUnwrap(workout().plan),
            loadCatalogue: LoadCatalogue(
                catalogueVersion: "load-catalogue/v1", asOf: "2026-11-23"
            ),
            warnings: []
        )
        let data = try JSONEncoder().encode(cache)
        let decoded = try JSONDecoder().decode(WatchPlanCache.self, from: data)
        XCTAssertEqual(decoded.executionId, "exec-1")
        XCTAssertEqual(decoded.summary.executionID, "exec-1")
        XCTAssertEqual(decoded.summary.items.count, 1)
    }
}
