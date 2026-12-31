import XCTest
@testable import StrengthCore

final class LoadCataloguePrescriptionTests: XCTestCase {
    private func catalogue(_ body: String) throws -> LoadCatalogue {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(LoadCatalogue.self, from: Data(body.utf8))
    }

    func testDoseOverrideCapsSetsAndWinsOverTheOrdinaryBase() throws {
        let value = try catalogue("""
        {"exercises":{"competition_squat":{"load_source":"e1rm","base_load_kg":100,
         "increment_kg":2.5,"dose_load_kg":60,"dose_sets_cap":2,
         "vbt_target":{"target_mps":0.42,"rep_count":5}}}}
        """)
        let result = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 5, rir: 2,
            sets: 4, groups: [SetGroup(sets: 3, repsLow: 5, rirTarget: 2)]
        )
        XCTAssertEqual(result.loadKg, 60)
        XCTAssertEqual(result.sets, 2)
        XCTAssertEqual(result.reason, "flare_dose")
        XCTAssertEqual(result.groups, [])
        XCTAssertEqual(result.vbtTarget?.targetMps, 0.42)
        XCTAssertEqual(result.topSet?.reasonCode, "substituted")
    }

    func testOrdinaryBaseAndSlotShapeMatchTheServerFormula() throws {
        let value = try catalogue("""
        {"exercises":{"competition_squat":{"load_source":"e1rm","base_load_kg":120,
         "increment_kg":2.5}}}
        """)
        let result = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 5, rir: 2, sets: 3,
            groups: [
                SetGroup(sets: 1, repsLow: 5, rirTarget: 1),
                SetGroup(sets: 2, repsLow: 8, rirTarget: 2),
            ]
        )
        XCTAssertEqual(result.loadKg, 95)
        XCTAssertEqual(result.reason, "catalogue_e1rm")
        XCTAssertEqual(result.groups.map(\.loadKg), [100, 90])
    }

    func testBodyweightAndPowerKeepTheirReasons() throws {
        let value = try catalogue("""
        {"exercises":{"pull_up":{"bodyweight":true,"increment_kg":2.5},
         "jump_squat":{"power":true,"base_load_kg":80,"increment_kg":5}}}
        """)
        let bodyweight = value.prescription(
            exerciseId: "pull_up", essential: false, reps: 8, rir: 1, sets: 2, groups: []
        )
        XCTAssertEqual(bodyweight.loadKg, 0)
        XCTAssertEqual(bodyweight.reason, "bodyweight")
        let power = value.prescription(
            exerciseId: "jump_squat", essential: false, reps: 5, rir: 0, sets: 3, groups: []
        )
        XCTAssertNil(power.loadKg)
        XCTAssertEqual(power.reason, "power_work")
    }

    // MARK: - Exact table (load-catalogue/v2, issue #137)

    private func catalogueV2() throws -> LoadCatalogue {
        // Synthetic table: load = 100 - reps - rir, effective RIR = rir + 1 (continuity bump
        // stated in the table), plus scalar/dose/refused/cold entries.
        var loads: [String] = []
        var rirs: [String] = []
        for reps in 1...20 {
            for rir in 0...5 {
                loads.append(String(100 - reps - rir))
                rirs.append(String(min(5, rir + 1)))
            }
        }
        let body = """
        {"catalogue_version":"load-catalogue/v2","as_of":"2027-01-04",
         "grid":{"reps_min":1,"reps_max":20,"rir_min":0,"rir_max":5},
         "exercises":{
          "competition_squat":{"available":true,"bodyweight":false,"power":false,
           "time_based":false,"increment_kg":2.5,"load_source":"e1rm",
           "sets_cap":null,"sets_delta":0,"dose_load_kg":null,"dose_sets_cap":null,
           "essential":{"load_kg":[\(loads.joined(separator: ","))],
                        "effective_rir":[\(rirs.joined(separator: ","))]},
           "accessory":null,
           "vbt_targets":{"5":{"target_mps":0.42,"low_mps":0.40,"high_mps":0.44,
                               "rep_count":5,"rir_low":1,"rir_high":3,"scope":"lift",
                               "n_sets":12,"n_sessions":4}}},
          "back_extension":{"available":true,"bodyweight":false,"power":false,
           "increment_kg":2.5,"load_source":"e1rm","sets_cap":2,"sets_delta":0,
           "dose_load_kg":0,"dose_sets_cap":2,
           "essential":{"load_kg":0,"effective_rir":3},"accessory":null,"vbt_targets":{}},
          "refused_lift":{"available":false,"unavailable_reason":"cannot_do",
           "unavailable_detail":"rated cannot do","bodyweight":false,"power":false,
           "increment_kg":2.5,"load_source":"unknown","sets_delta":0,
           "essential":null,"accessory":null,"vbt_targets":{}},
          "cold_lift":{"available":true,"bodyweight":false,"power":false,
           "increment_kg":2.5,"load_source":"unknown",
           "load_unknown_reason":"no_e1rm_basis","sets_delta":-1,
           "essential":{"load_kg":null,"effective_rir":2},"accessory":null,
           "vbt_targets":{}}
         }}
        """
        return try catalogue(body)
    }

    func testV2LookupIsExactTableReadback() throws {
        let value = try catalogueV2()
        XCTAssertTrue(value.isExactTable)
        let result = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 5, rir: 2, sets: 3,
            groups: [SetGroup(sets: 1, repsLow: 3, rirTarget: 1)]
        )
        XCTAssertEqual(result.loadKg, 93)
        XCTAssertEqual(result.effectiveRir, 3)
        XCTAssertEqual(result.reason, "catalogue_table")
        XCTAssertEqual(result.resolvedBy, "catalogue")
        XCTAssertEqual(result.groups.map(\.loadKg), [96])
        XCTAssertEqual(result.vbtTarget?.targetMps, 0.42)
        XCTAssertEqual(result.vbtTarget?.rirLow, 1)
        // Accessory identical to essential when omitted.
        let accessory = value.prescription(
            exerciseId: "competition_squat", essential: false, reps: 5, rir: 2,
            sets: 3, groups: []
        )
        XCTAssertEqual(accessory.loadKg, 93)
        // No VBT target at a rep count the calibration did not state.
        let other = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 8, rir: 2,
            sets: 3, groups: []
        )
        XCTAssertNil(other.vbtTarget)
        // Prefill carries the effective RIR too.
        let prefill = value.prefill(
            exerciseId: "competition_squat", essential: true, reps: 5, rir: 2
        )
        XCTAssertEqual(prefill.loadKg, 93)
        XCTAssertEqual(prefill.effectiveRir, 3)
    }

    func testV2RefusalGridBoundsAndColdEntry() throws {
        let value = try catalogueV2()
        let refused = value.prescription(
            exerciseId: "refused_lift", essential: true, reps: 5, rir: 2, sets: 3, groups: []
        )
        XCTAssertNil(refused.loadKg)
        XCTAssertEqual(refused.reason, "cannot_do")
        XCTAssertEqual(refused.resolvedBy, "catalogue")

        let outside = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 25, rir: 2,
            sets: 3, groups: []
        )
        XCTAssertNil(outside.loadKg)
        XCTAssertEqual(outside.reason, "outside_catalogue_grid")

        let noRir = value.prescription(
            exerciseId: "competition_squat", essential: true, reps: 5, rir: nil,
            sets: 3, groups: []
        )
        XCTAssertEqual(noRir.reason, "outside_catalogue_grid")

        let cold = value.prescription(
            exerciseId: "cold_lift", essential: true, reps: 5, rir: 2, sets: 3, groups: []
        )
        XCTAssertNil(cold.loadKg)
        XCTAssertEqual(cold.reason, "no_e1rm_basis")
        XCTAssertEqual(cold.effectiveRir, 2)
        XCTAssertEqual(cold.sets, 2)  // bodyweight-style set delta, floor one
    }

    func testV2DoseCapsSetsAndLoad() throws {
        let value = try catalogueV2()
        let result = value.prescription(
            exerciseId: "back_extension", essential: false, reps: 12, rir: 2, sets: 4,
            groups: [SetGroup(sets: 2, repsLow: 12, rirTarget: 2)]
        )
        XCTAssertEqual(result.loadKg, 0)
        XCTAssertEqual(result.sets, 2)
        XCTAssertEqual(result.reason, "flare_dose")
        XCTAssertEqual(result.groups, [])
        XCTAssertEqual(result.effectiveRir, 3)
    }

    func testV2RoundTripsThroughCacheEncoding() throws {
        let value = try catalogueV2()
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(value)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(LoadCatalogue.self, from: data)
        XCTAssertEqual(decoded, value)
    }
}
