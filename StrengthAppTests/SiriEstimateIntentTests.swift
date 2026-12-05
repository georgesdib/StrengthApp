import XCTest
@testable import StrengthApp
import StrengthCore
import StrengthIntelligence
import StrengthIntents

final class SiriEstimateIntentTests: XCTestCase {
    func testPairsOnlyTheRequestedValidFieldAndKeepsTheAuthoritativeValue() throws {
        let facts = facts(
            field: "e1rm_kg",
            label: "e1RM",
            authoritative: ModelEstimate.Authoritative(value: 140, unit: "kg")
        )
        let estimate = try XCTUnwrap(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(
                    field: "e1rm_kg",
                    label: "Anything from the model",
                    value: 142.5,
                    unit: "kg"
                ),
                facts: facts,
                model: ModelEstimate.onDeviceName,
                generatedAt: Date(timeIntervalSince1970: 1_764_504_000)
            )
        )

        XCTAssertEqual(estimate.field, "e1rm_kg")
        XCTAssertEqual(estimate.label, "Model estimate")
        XCTAssertEqual(estimate.value, 142.5)
        XCTAssertEqual(estimate.unit, "kg")
        XCTAssertEqual(estimate.authoritative?.value, 140)
        XCTAssertEqual(estimate.authoritative?.unit, "kg")
        XCTAssertEqual(estimate.model, ModelEstimate.onDeviceName)
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "e1rm_kg", value: 142.5, unit: "lb"),
                facts: facts,
                model: ModelEstimate.onDeviceName
            )
        )
    }

    func testLoadEstimateRequiresKilogramsWhenAUnitIsExplicit() throws {
        let facts = facts(
            field: "load_kg",
            label: "planned load",
            authoritative: ModelEstimate.Authoritative(value: 100, unit: "kg")
        )
        let estimate = try XCTUnwrap(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "load_kg", value: 102.5, unit: "kg"),
                facts: facts,
                model: ModelEstimate.onDeviceName
            )
        )

        XCTAssertEqual(estimate.value, 102.5)
        XCTAssertEqual(estimate.unit, "kg")
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "load_kg", value: 102.5, unit: "lb"),
                facts: facts,
                model: ModelEstimate.onDeviceName
            )
        )
    }

    func testKilogramUnitAliasesAreAcceptedForKilogramFields() throws {
        for field in ["e1rm_kg", "load_kg"] {
            let facts = facts(
                field: field,
                label: field,
                authoritative: ModelEstimate.Authoritative(value: 100, unit: "kg")
            )
            for unit in ["KG", "kilogram", "kilograms"] {
                let estimate = SiriEstimateModelSupport.pairedEstimate(
                    ModelEstimateDraft(field: field, value: 102.5, unit: unit),
                    facts: facts,
                    model: ModelEstimate.onDeviceName
                )

                XCTAssertEqual(estimate?.unit, "kg", "\(field) should accept \(unit)")
            }
        }
    }

    func testDimensionlessReadinessEstimateKeepsNoUnit() throws {
        let facts = facts(
            field: "readiness.score",
            label: "readiness score",
            authoritative: ModelEstimate.Authoritative(value: 0.72)
        )
        let estimate = try XCTUnwrap(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "readiness.score", value: 0.74),
                facts: facts,
                model: ModelEstimate.onDeviceName
            )
        )

        XCTAssertEqual(estimate.value, 0.74)
        XCTAssertNil(estimate.unit)
    }

    func testRejectsMismatchedFieldsAndInvalidValues() {
        let e1rmFacts = facts(
            field: "e1rm_kg",
            label: "e1RM",
            authoritative: ModelEstimate.Authoritative(value: 140, unit: "kg")
        )
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "load_kg", value: 142.5),
                facts: e1rmFacts,
                model: ModelEstimate.onDeviceName
            )
        )
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "e1rm_kg", value: -.infinity),
                facts: e1rmFacts,
                model: ModelEstimate.onDeviceName
            )
        )
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "e1rm_kg", value: -1),
                facts: e1rmFacts,
                model: ModelEstimate.onDeviceName
            )
        )

        let readinessFacts = facts(
            field: "readiness.score",
            label: "readiness score",
            authoritative: ModelEstimate.Authoritative(value: 0.72)
        )
        XCTAssertNil(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "readiness.score", value: 1.1),
                facts: readinessFacts,
                model: ModelEstimate.onDeviceName
            )
        )
    }

    func testPresentationPutsAuthorityBeforeTheLabelledEstimate() throws {
        let facts = facts(
            field: "e1rm_kg",
            label: "e1RM",
            exerciseName: "Competition Squat",
            authoritative: ModelEstimate.Authoritative(value: 140, unit: "kg"),
            authoritativeDate: "2026-11-30"
        )
        let estimate = try XCTUnwrap(
            SiriEstimateModelSupport.pairedEstimate(
                ModelEstimateDraft(field: "e1rm_kg", value: 142.5),
                facts: facts,
                model: ModelEstimate.onDeviceName,
                generatedAt: Date(timeIntervalSince1970: 1_764_504_000)
            )
        )
        let presentation = SiriEstimatePresentation.make(facts: facts, estimate: estimate)

        XCTAssertTrue(presentation.dialog.hasPrefix("Authoritative e1RM: 140 kg"))
        XCTAssertTrue(
            presentation.dialog.contains(
                "Model estimate — not used for your plan: 142.5 kg"
            )
        )
        XCTAssertTrue(presentation.dialog.contains("Model: On this iPhone · Generated:"))
        XCTAssertEqual(presentation.card.details.first, "Authoritative e1RM: 140 kg (as of 2026-11-30)")
    }

    func testUnavailableModelLeavesOnlyTheAuthoritativeValue() {
        let facts = facts(
            field: "load_kg",
            label: "planned load",
            authoritative: ModelEstimate.Authoritative(value: 100, unit: "kg")
        )
        let presentation = SiriEstimatePresentation.make(facts: facts, estimate: nil)

        XCTAssertEqual(presentation.card.details, ["Authoritative planned load: 100 kg"])
        XCTAssertFalse(presentation.dialog.contains("Model estimate"))
    }

    @MainActor
    func testOtherEstimateRequestsOpenTheAppWithoutAddingAnEstimateField() {
        XCTAssertTrue(ModelEstimateIntent.openAppWhenRun)
        XCTAssertFalse(ModelEstimateRules.fields.contains(SiriEstimateField.otherEstimate.modelField))
    }

    @MainActor
    func testDeepSeekIsCalledFreshForEachEstimateAndReceivesNoTools() async throws {
        let api = RecordingEstimateDeepSeekClient()
        let generator = DeepSeekSiriEstimateGenerator(api: api)
        let requestFacts = facts(
            field: "e1rm_kg",
            label: "e1RM",
            authoritative: ModelEstimate.Authoritative(value: 140, unit: "kg")
        )

        _ = try await generator.generate(facts: requestFacts)
        _ = try await generator.generate(facts: requestFacts)

        let callCount = await api.callCount
        let toolCounts = await api.toolCounts
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(toolCounts, [0, 0])
    }

    @MainActor
    func testDeepSeekFactoryHonorsExistingPlanAndHealthConsent() throws {
        let suite = "SiriEstimateIntentTests.consent"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("deepSeek", forKey: "intelligence.chat.model")
        defaults.set(true, forKey: "intelligence.chat.enabled")
        let keyStore = StubEstimateKeyStore()
        let loadFacts = facts(
            field: "load_kg",
            label: "planned load",
            authoritative: ModelEstimate.Authoritative(value: 100, unit: "kg")
        )

        let withoutPlanConsent = try SiriEstimateModelFactory.configuredGenerator(
            for: loadFacts,
            defaults: defaults,
            keyStore: keyStore
        )
        XCTAssertNil(withoutPlanConsent)
        XCTAssertEqual(keyStore.loadCalls, 0)

        defaults.set(true, forKey: "intelligence.chat.plan")
        let withPlanConsent = try SiriEstimateModelFactory.configuredGenerator(
            for: loadFacts,
            defaults: defaults,
            keyStore: keyStore
        )
        XCTAssertTrue(withPlanConsent is DeepSeekSiriEstimateGenerator)
        XCTAssertEqual(keyStore.loadCalls, 1)

        let readinessFacts = facts(
            field: "readiness.score",
            label: "readiness score",
            authoritative: ModelEstimate.Authoritative(value: 0.72)
        )
        let withoutHealthConsent = try SiriEstimateModelFactory.configuredGenerator(
            for: readinessFacts,
            defaults: defaults,
            keyStore: keyStore
        )
        XCTAssertNil(withoutHealthConsent)
        XCTAssertEqual(keyStore.loadCalls, 1)

        defaults.set(true, forKey: "intelligence.chat.health")
        let withHealthConsent = try SiriEstimateModelFactory.configuredGenerator(
            for: readinessFacts,
            defaults: defaults,
            keyStore: keyStore
        )
        XCTAssertTrue(withHealthConsent is DeepSeekSiriEstimateGenerator)
        XCTAssertEqual(keyStore.loadCalls, 2)

        let missingKeyStore = StubEstimateKeyStore(key: nil)
        let withoutKey = try SiriEstimateModelFactory.configuredGenerator(
            for: loadFacts,
            defaults: defaults,
            keyStore: missingKeyStore
        )
        XCTAssertNil(withoutKey)
        XCTAssertEqual(missingKeyStore.loadCalls, 1)
    }

    private func facts(
        field: String,
        label: String,
        exerciseName: String? = nil,
        targetDate: String? = nil,
        authoritative: ModelEstimate.Authoritative?,
        authoritativeDate: String? = nil
    ) -> SiriEstimateFacts {
        SiriEstimateFacts(
            field: field,
            fieldLabel: label,
            exerciseName: exerciseName,
            targetDate: targetDate,
            authoritative: authoritative.map {
                SiriAuthoritativeValue(value: $0.value, unit: $0.unit)
            },
            authoritativeDate: authoritativeDate,
            factsJSON: #"{"source":"test"}"#
        )
    }
}

private actor RecordingEstimateDeepSeekClient: DeepSeekCompleting {
    private(set) var callCount = 0
    private(set) var toolCounts: [Int] = []

    func complete(
        messages: [DeepSeekMessage],
        tools: [DeepSeekTool]
    ) async throws -> DeepSeekChatResult {
        callCount += 1
        toolCounts.append(tools.count)
        return DeepSeekChatResult(
            content: #"{"field":"e1rm_kg","label":"Estimate","value":142.5,"unit":"kg"}"#,
            toolCalls: []
        )
    }

    func validateKey() async throws {}
}

private final class StubEstimateKeyStore: DeepSeekKeyStoring {
    private let key: String?
    private(set) var loadCalls = 0

    init(key: String? = "test-key") {
        self.key = key
    }

    func load() throws -> String? {
        loadCalls += 1
        return key
    }

    func save(_ key: String) throws {}
    func delete() throws {}
}
