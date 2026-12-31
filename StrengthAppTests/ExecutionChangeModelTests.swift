import XCTest
import StrengthCore

/// WP2: ordered groups and the execution view compose the rows both clients render.
final class ExecutionChangeModelTests: XCTestCase {
    private func plan() -> PrescriptionPlan {
        let json = """
        {
          "for_date": "2026-11-01",
          "session_type": "squat",
          "items": [
            {"order_index": 0, "exercise_id": "trap_bar_deadlift", "sets": 4,
             "reps_low": 3, "reps_high": 5, "load_kg": 100,
             "set_groups": [
               {"group_index": 0, "sets": 1, "load_kg": 120, "reps_low": 3,
                "reps_high": 5, "rir_target": 1},
               {"group_index": 1, "sets": 3, "load_kg": 100, "reps_low": 3,
                "reps_high": 5, "rir_target": 3}
             ]},
            {"order_index": 1, "exercise_id": "bench_press", "sets": 3,
             "reps_low": 5, "reps_high": 5, "load_kg": 90}
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(PrescriptionPlan.self, from: Data(json.utf8))
    }

    private func view() -> ExecutionView {
        let json = """
        {"workout_id": "w-1", "watermark": 7,
         "substitutions": [
           {"event_id": 5, "kind": "substitution", "plan_item_index": 0,
            "exercise_id": "competition_squat", "reps_low": 3, "reps_high": 5,
            "rir_target": 2, "prefill_load_kg": 110, "prefill_reason": "solved",
            "client_event_id": "e-1"}
         ],
         "additions": [
           {"event_id": 7, "kind": "addition", "after_item_index": 1,
            "exercise_id": "lateral_raise", "reps_low": 10, "reps_high": 12,
            "rir_target": 3, "prefill_load_kg": 12, "prefill_reason": "solved"}
         ]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(ExecutionView.self, from: Data(json.utf8))
    }

    func testOrderedGroupsDecodeAndSelectByCumulativeSets() {
        let plan = plan()
        let first = plan.items[0]
        XCTAssertEqual(first.setGroups?.count, 2)
        XCTAssertEqual(first.setGroups?[0].rowLabel, "1 × 3-5 @ 120.0 kg · RIR 1")
        let rows = ExecutionView.empty.rows(plan: plan)
        // The plan surfaces render one row per group from this list, in order.
        XCTAssertEqual(rows[0].groups.map(\.rowLabel), [
            "1 × 3-5 @ 120.0 kg · RIR 1",
            "3 × 3-5 @ 100.0 kg · RIR 3"
        ])
        XCTAssertEqual(rows[0].group(forLoggedCount: 0)?.loadKg, 120)
        XCTAssertEqual(rows[0].group(forLoggedCount: 1)?.loadKg, 100)
        XCTAssertEqual(rows[0].group(forLoggedCount: 6)?.loadKg, 100)
        XCTAssertNil(rows[1].group(forLoggedCount: 0))
    }

    func testSubstitutionCarriesItsOwnGroupsTopSetAndVBT() {
        let json = """
        {"workout_id": "w-1", "watermark": 8,
         "substitutions": [
           {"event_id": 9, "kind": "substitution", "plan_item_index": 0,
            "exercise_id": "front_squat", "reps_low": 3, "reps_high": 5,
            "rir_target": 2, "prefill_load_kg": 90, "prefill_reason": "client_applied",
            "resolved_by": "catalogue", "sets": 3,
            "set_groups": [
              {"group_index": 0, "sets": 1, "load_kg": 100, "reps_low": 3,
               "reps_high": 3, "rir_target": 1},
              {"group_index": 1, "sets": 2, "load_kg": 90, "reps_low": 3,
               "reps_high": 5, "rir_target": 3}
            ],
            "top_set": {"status": "not_applicable", "reason_code": "substituted"},
            "vbt_target": {"target_mps": 0.72, "low_mps": 0.68, "high_mps": 0.76,
                           "rep_count": 5, "scope": "exercise"},
            "prefill_verified": true}
         ],
         "additions": []}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let view = try! decoder.decode(ExecutionView.self, from: Data(json.utf8))
        let row = view.rows(plan: plan())[0]
        XCTAssertEqual(row.sets, 3)
        XCTAssertEqual(row.groups.count, 2)
        XCTAssertEqual(row.groups[0].rowLabel, "1 × 3 @ 100.0 kg · RIR 1")
        XCTAssertEqual(row.velocityTargetLabel, "0.72 m/s")
        XCTAssertEqual(row.topSetNote, "Top set not applicable · substituted")
        XCTAssertEqual(row.change?.resolvedBy, "catalogue")
    }

    func testSyncedExecutionDisplaysTheCatalogueEffectiveRir() {
        let json = """
        {"workout_id": "w-1", "watermark": 9,
         "substitutions": [
           {"event_id": 9, "kind": "substitution", "plan_item_index": 0,
            "exercise_id": "front_squat", "reps_low": 3, "reps_high": 5,
            "rir_target": 2, "effective_rir": 3, "prefill_load_kg": 90,
            "prefill_reason": "client_applied"}
         ],
         "additions": [
           {"event_id": 10, "kind": "addition", "after_item_index": 1,
            "exercise_id": "lateral_raise", "reps_low": 10, "reps_high": 12,
            "rir_target": 2, "effective_rir": 4, "prefill_load_kg": 12,
            "prefill_reason": "client_applied"}
         ]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let view = try! decoder.decode(ExecutionView.self, from: Data(json.utf8))
        let rows = view.rows(plan: plan())
        XCTAssertEqual(rows[0].change?.rirTarget, 2)
        XCTAssertEqual(rows[0].change?.effectiveRir, 3)
        XCTAssertEqual(rows[0].rirTarget, 3)
        XCTAssertEqual(rows[0].effortLabel, "RIR 3")
        XCTAssertEqual(rows[2].rirTarget, 4)
        XCTAssertEqual(rows[2].effortLabel, "RIR 4")
    }

    func testWithLocalStatePreservesThePrescription() {
        let change = ExecutionChange(
            eventId: 1,
            kind: "substitution",
            exerciseId: "front_squat",
            rirTarget: 2,
            effectiveRir: 3,
            prefillLoadKg: 90,
            localState: "pending",
            localOperationId: "op-1"
        )
        let rejected = change.withLocalState("rejected")
        XCTAssertEqual(rejected.localState, "rejected")
        XCTAssertEqual(rejected.effectiveRir, 3)
        XCTAssertEqual(rejected.rirTarget, 2)
        XCTAssertEqual(rejected.prefillLoadKg, 90)
        XCTAssertEqual(rejected.localOperationId, "op-1")
    }

    func testSubstitutionReplacesTheSlotAndAdditionFollowsItsAnchor() {
        let rows = view().rows(plan: plan())
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].kind, .substituted)
        XCTAssertEqual(rows[0].exerciseId, "competition_squat")
        XCTAssertEqual(rows[0].planItemIndex, 0)
        XCTAssertEqual(rows[0].substitutesPlanItemIndex, 0)
        XCTAssertEqual(rows[0].loadKg, 110)
        XCTAssertTrue(rows[0].groups.isEmpty)
        XCTAssertEqual(rows[1].exerciseId, "bench_press")
        XCTAssertEqual(rows[2].kind, .added)
        XCTAssertEqual(rows[2].exerciseId, "lateral_raise")
        XCTAssertNil(rows[2].planItemIndex)
        XCTAssertEqual(rows[2].afterItemIndex, 1)
    }

    func testAnAdditionWithAMissingAnchorStaysVisibleAtTheEnd() {
        let additions = [
            ExecutionChange(eventId: 9, kind: "addition", afterItemIndex: 42,
                            exerciseId: "curl", repsLow: 8, repsHigh: 10,
                            rirTarget: 2, prefillLoadKg: nil,
                            prefillReason: "authored_offline")
        ]
        let rows = ExecutionView(
            workoutId: "w-1", watermark: 9, substitutions: [], additions: additions
        ).rows(plan: plan())
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.last?.kind, .added)
        XCTAssertEqual(rows.last?.exerciseId, "curl")
    }

    func testRemotePayloadCarriesTheExecutionView() {
        let view = view()
        let payload = RemoteExecutionPayload(
            workoutId: "w-1", status: "in_progress", planRevision: 0,
            ownerDeviceId: "watch-1", plan: plan(), execution: view
        )
        let decoded = payload.encodedString().flatMap(RemoteExecutionPayload.decode)
        XCTAssertEqual(decoded?.schema, 2)
        XCTAssertEqual(decoded?.execution?.watermark, 7)
    }
}
