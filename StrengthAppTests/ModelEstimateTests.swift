import XCTest
import StrengthCore
import StrengthIntelligence

final class ModelEstimateTests: XCTestCase {
    private let serverJSON = """
    [
      {"field":"e1rm_kg","label":"Estimated e1RM","value":142.5,"unit":"kg",
       "basis":"Trend from three sessions.","model":"deepseek-chat",
       "generated_at":"2026-11-30T12:00:00Z","limitations":["One lift only."],
       "authoritative":{"value":140.0,"unit":"kg"}},
      {"field":null,"label":"Estimated readiness","value":72,"unit":null,"basis":null,
       "model":"deepseek-chat","generated_at":"2026-11-30T12:00:00Z","limitations":[]}
    ]
    """

    func testServerShapeDecodesWithAndWithoutAnAuthoritativeValue() throws {
        let estimates = try JSONDecoder().decode(
            [ModelEstimate].self, from: Data(serverJSON.utf8)
        )
        XCTAssertEqual(estimates.count, 2)
        XCTAssertEqual(estimates[0].field, "e1rm_kg")
        XCTAssertEqual(estimates[0].authoritative?.value, 140)
        XCTAssertEqual(estimates[0].authoritativeText, "140 kg")
        XCTAssertEqual(estimates[0].valueText, "142.5 kg")
        XCTAssertNil(estimates[1].field)
        XCTAssertNil(estimates[1].unit)
        XCTAssertNil(estimates[1].authoritative)
        XCTAssertEqual(estimates[1].valueText, "72")
    }

    func testNormalizeAppliesTheServerRules() {
        let drafts = [
            ModelEstimateDraft(field: "e1rm_kg", label: "Estimated e1RM", value: 142.5,
                               unit: "", basis: "Trend."),
            ModelEstimateDraft(field: "bodyweight", value: 81),
            ModelEstimateDraft(field: "readiness.score", value: 72),
            ModelEstimateDraft(field: "load_kg", value: nil),
        ]
        let estimates = ModelEstimate.normalize(
            drafts, model: ModelEstimate.deepSeekName,
            generatedAt: Date(timeIntervalSince1970: 1_764_504_000)
        )
        XCTAssertEqual(estimates.count, 3)
        XCTAssertEqual(estimates[0].field, "e1rm_kg")
        XCTAssertEqual(estimates[0].unit, "kg")
        XCTAssertEqual(estimates[0].model, "DeepSeek")
        XCTAssertTrue(estimates[0].generatedAt.hasSuffix("Z"))
        XCTAssertNil(estimates[1].field)
        XCTAssertEqual(estimates[1].label, "Model estimate")
        XCTAssertEqual(estimates[2].field, "readiness.score")
        XCTAssertNil(estimates[2].unit)
    }

    func testNormalizeCapsTheBlockAndTrimsLongText() {
        let drafts = (0..<10).map {
            ModelEstimateDraft(label: String(repeating: "a", count: 400), value: Double($0))
        }
        let estimates = ModelEstimate.normalize(drafts, model: "m")
        XCTAssertEqual(estimates.count, ModelEstimateRules.maxCount)
        XCTAssertTrue(estimates.allSatisfy { $0.label.count == ModelEstimateRules.maxLabel })
    }

    func testDraftAcceptsANumericStringAndRejectsText() throws {
        let json = """
        [{"field":"load_kg","value":"102.5"},{"field":"load_kg","value":"heavy"}]
        """
        let drafts = try JSONDecoder().decode(
            [ModelEstimateDraft].self, from: Data(json.utf8)
        )
        XCTAssertEqual(drafts[0].value, 102.5)
        XCTAssertNil(drafts[1].value)
        XCTAssertTrue(ModelEstimate.normalize(drafts, model: "m").count == 1)
    }

    func testAnEstimateGroundsItsOwnNumberAndNothingElse() {
        let estimate = ModelEstimate(
            field: "e1rm_kg", label: "Estimated e1RM", value: 142.5, unit: "kg",
            model: "m", generatedAt: "t"
        )
        let numbers = ModelEstimate.groundingNumbers([estimate])
        XCTAssertTrue(numbers.contains("142.5"))
        XCTAssertTrue(numbers.contains("142.50"))
        XCTAssertFalse(numbers.contains("999"))
    }

    func testTheSwitchIsOnByDefaultAndCanBeTurnedOff() throws {
        let suite = "ModelEstimateTests.toggle"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        XCTAssertTrue(ModelEstimate.enabled(in: defaults))
        defaults.set(false, forKey: ModelEstimate.toggleKey)
        XCTAssertFalse(ModelEstimate.enabled(in: defaults))
        defaults.removePersistentDomain(forName: suite)
    }

    func testNumberTextKeepsFractionsAndDropsTrailingZeros() {
        XCTAssertEqual(ModelEstimate.numberText(72), "72")
        XCTAssertEqual(ModelEstimate.numberText(142.5), "142.5")
        XCTAssertEqual(ModelEstimate.numberText(137.25), "137.25")
    }
}

final class GeneratedEstimateMappingTests: XCTestCase {
    func testAGeneratedEstimateBecomesALabelledEstimate() throws {
        let generated = GeneratedEstimate(
            field: "load_kg", label: "Estimated load", value: 102.5, unit: "kg",
            basis: "From the current e1RM."
        )
        let estimate = try XCTUnwrap(generated.asEstimate(model: ModelEstimate.onDeviceName))
        XCTAssertEqual(estimate.field, "load_kg")
        XCTAssertEqual(estimate.unit, "kg")
        XCTAssertEqual(estimate.model, "On this iPhone")
        XCTAssertEqual(estimate.authoritative, nil)
    }

    func testAnUnknownFieldKeepsTheEstimateAsFreeText() throws {
        let generated = GeneratedEstimate(
            field: "vertical jump", label: "Estimated jump", value: 61, unit: "cm", basis: "Guess"
        )
        let estimate = try XCTUnwrap(generated.asEstimate(model: ModelEstimate.onDeviceName))
        XCTAssertNil(estimate.field)
        XCTAssertEqual(estimate.label, "Estimated jump")
        XCTAssertEqual(estimate.unit, "cm")
    }
}
