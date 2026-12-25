import XCTest

@testable import StrengthApp
import StrengthCore

/// Captures whether the sheet's refresh closure ran.
@MainActor
private final class RefreshFlag {
    var value = false
}

private func planFixture() throws -> [String: Any] {
    let object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(Fixtures.plansReady.utf8)) as? [String: Any]
    )
    return try XCTUnwrap(object["plan"] as? [String: Any])
}

private func bodyJSON(_ request: URLRequest) -> [String: Any] {
    guard let data = request.httpBody,
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return object
}

private func suggestionPayload(
    reply: String,
    operations: [[String: Any]],
    proposal: [String: Any]? = nil,
    warnings: [String] = [],
    errorCode: String? = nil
) throws -> Data {
    var payload: [String: Any] = [
        "reply": reply,
        "operations": operations,
        "warnings": warnings,
        "model": "test-model",
        "tokens": 12,
    ]
    if let proposal { payload["proposal"] = proposal }
    if let errorCode { payload["error_code"] = errorCode }
    return try JSONSerialization.data(withJSONObject: payload)
}

private func proposalPayload(plan: [String: Any]) -> [String: Any] {
    [
        "issued_plan_id": "plan-1",
        "changes": [[
            "kind": "edit",
            "plan_item_index": 0,
            "exercise_id": "competition_squat",
        ]],
        "warnings": ["One warning"],
        "plan": plan,
    ]
}

@MainActor
final class PlanSuggestionTests: XCTestCase {
    private let session = IOSSession(
        baseURL: URL(string: "http://127.0.0.1:8000")!,
        token: "token-abc",
        deviceID: "phone-1"
    )

    private let operations: [[String: Any]] = [[
        "op": "edit",
        "plan_item_index": 0,
        "sets": 2,
    ]]

    func testSuggestPlanUsesLongTransportDecodesProposalAndDoesNotJournal() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan),
            warnings: ["One warning"]
        )
        let short = StubTransport { _ in
            XCTFail("The suggestion must use the long transport")
            return (500, Data())
        }
        let long = StubTransport { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/plans/suggest")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer token-abc"
            )
            let json = bodyJSON(request)
            XCTAssertEqual(json["issued_plan_id"] as? String, "plan-1")
            XCTAssertEqual(json["health_consent"] as? Bool, true)
            let messages = json["messages"] as? [[String: Any]]
            XCTAssertEqual(messages?.count, 2)
            XCTAssertEqual(messages?.first?["role"] as? String, "user")
            XCTAssertEqual(messages?.last?["role"] as? String, "assistant")
            return (200, responseData)
        }
        let journal = MutationJournal(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("plan-suggestion-\(UUID().uuidString).json")
        )
        let client = IOSAPIClient(transport: short, journal: journal, longTransport: long)

        let response = try await client.suggestPlan(
            issuedPlanId: "plan-1",
            messages: [
                PlanSuggestionMessage(role: "user", content: "Fewer sets"),
                PlanSuggestionMessage(role: "assistant", content: "Removed one."),
            ],
            healthConsent: true,
            session: session
        )

        XCTAssertEqual(response.reply, "Fewer sets it is.")
        XCTAssertEqual(response.operations.count, 1)
        XCTAssertEqual(response.proposal?.changes.first?.kind, "edit")
        XCTAssertEqual(response.proposal?.changes.first?.exerciseId, "competition_squat")
        XCTAssertEqual(response.proposal?.plan.items.first?.exerciseId, "competition_squat")
        XCTAssertEqual(response.warnings, ["One warning"])
        XCTAssertEqual(response.model, "test-model")
        XCTAssertEqual(response.tokens, 12)
        XCTAssertEqual(long.requests.count, 1)
        XCTAssertTrue(short.requests.isEmpty)
        XCTAssertTrue(journal.all(for: "phone-1", serverURL: session.baseURL.absoluteString).isEmpty)
    }

    func testAmendPlanPostsOperationsWithTheKeyAndDoesNotJournal() async throws {
        let transport = StubTransport { request in
            XCTAssertEqual(request.url?.path, "/api/ios/v1/plans/amend")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "amend-key")
            XCTAssertEqual(request.timeoutInterval, 60)
            let json = bodyJSON(request)
            XCTAssertEqual(json["issued_plan_id"] as? String, "plan-1")
            let items = json["items"] as? [[String: Any]]
            XCTAssertEqual(items?.count, 1)
            XCTAssertEqual(items?.first?["op"] as? String, "edit")
            XCTAssertEqual(items?.first?["sets"] as? Int, 2)
            return (200, Data("""
            {"issued_plan_id":"plan-2","execution_id":"execution-2",
             "amended_from_issued_plan_id":"plan-1",
             "plan_expires_at":"2026-11-07T17:00:00+00:00","changes":[]}
            """.utf8))
        }
        let journal = MutationJournal(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("plan-amend-\(UUID().uuidString).json")
        )
        let client = IOSAPIClient(transport: transport, journal: journal)
        let operations: [JSONValue] = [.object([
            "op": .string("edit"),
            "plan_item_index": .number(0),
            "sets": .number(2),
        ])]

        let response = try await client.amendPlan(
            issuedPlanId: "plan-1",
            operations: operations,
            session: session,
            idempotencyKey: "amend-key"
        )

        XCTAssertEqual(response.issuedPlanId, "plan-2")
        XCTAssertEqual(response.amendedFromIssuedPlanId, "plan-1")
        XCTAssertTrue(journal.all(for: "phone-1", serverURL: session.baseURL.absoluteString).isEmpty)
    }

    func testConversationCarriesFollowUpsAndAcceptRefreshesThePlan() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let amendData = Data("""
        {"issued_plan_id":"plan-2","execution_id":"execution-2",
         "amended_from_issued_plan_id":"plan-1",
         "plan_expires_at":"2026-11-07T17:00:00+00:00","changes":[]}
        """.utf8)
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/api/ios/v1/plans/suggest":
                return (200, responseData)
            case "/api/ios/v1/plans/amend":
                return (200, amendData)
            default:
                XCTFail("Unexpected path \(request.url?.path ?? "")")
                return (500, Data())
            }
        }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success }
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertEqual(model.turns.map(\.role), [.user, .assistant])
        XCTAssertEqual(model.turns.map(\.content), ["Use fewer sets.", "Fewer sets it is."])
        XCTAssertNotNil(model.proposal)
        XCTAssertTrue(model.canAccept)

        model.prompt = "Make it one set fewer still."
        await model.ask()
        XCTAssertEqual(model.turns.count, 4)
        let suggestions = transport.requests.filter {
            $0.url?.path == "/api/ios/v1/plans/suggest"
        }
        XCTAssertEqual(suggestions.count, 2)
        let followUp = bodyJSON(suggestions[1])
        let messages = followUp["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.count, 3)
        XCTAssertEqual(messages?[0]["role"] as? String, "user")
        XCTAssertEqual(messages?[1]["role"] as? String, "assistant")
        XCTAssertEqual(messages?[1]["content"] as? String, "Fewer sets it is.")
        XCTAssertEqual(messages?[2]["role"] as? String, "user")
        XCTAssertEqual(messages?[2]["content"] as? String, "Make it one set fewer still.")

        let accepted = await model.accept()
        XCTAssertTrue(accepted)
        XCTAssertTrue(refreshFlag.value)
        let amend = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(amend.url?.path, "/api/ios/v1/plans/amend")
        XCTAssertFalse(amend.value(forHTTPHeaderField: "Idempotency-Key")?.isEmpty ?? true)
        XCTAssertEqual(bodyJSON(amend)["issued_plan_id"] as? String, "plan-1")
    }

    func testAskNeedsConsentAndANonEmptyPrompt() async throws {
        let transport = StubTransport { _ in
            XCTFail("No request should be sent without consent")
            return (500, Data())
        }
        let client = IOSAPIClient(transport: transport)
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { .success }
        )

        model.prompt = "Use fewer sets."
        XCTAssertFalse(model.canAsk)
        await model.ask()
        XCTAssertTrue(transport.requests.isEmpty)

        model.consent = true
        model.prompt = "   "
        XCTAssertFalse(model.canAsk)
    }

    func testDiscardClearsTheProposalButKeepsTheConversation() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { .success }
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertNotNil(model.proposal)
        model.discard()
        XCTAssertNil(model.proposal)
        XCTAssertEqual(model.turns.count, 2)
    }

    func testAnAmendRefusalRefreshesThePlanAndStaysOpen() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let refusal = Data("""
        {"error":"a newer issued plan replaced this one","code":"plan_superseded"}
        """.utf8)
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/plans/amend" {
                return (410, refusal)
            }
            return (200, responseData)
        }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success }
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        let accepted = await model.accept()
        XCTAssertFalse(accepted)
        XCTAssertTrue(refreshFlag.value)
        XCTAssertEqual(model.errorMessage, "a newer issued plan replaced this one")
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "plan-suggestion-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testTransportFailureRetriesWithSameKeyAndReconciles() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let amendData = Data("""
        {"issued_plan_id":"plan-2","execution_id":"execution-2",
         "amended_from_issued_plan_id":"plan-1",
         "plan_expires_at":"2026-11-07T17:00:00+00:00","changes":[]}
        """.utf8)
        var amendAttempts = 0
        let transport = StubTransport { request in
            if request.url?.path == "/api/ios/v1/plans/amend" {
                amendAttempts += 1
                if amendAttempts == 1 {
                    throw APIError.transport("timed out")
                }
                return (200, amendData)
            }
            return (200, responseData)
        }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let defaults = isolatedDefaults()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        let first = await model.accept()
        XCTAssertFalse(first)
        XCTAssertTrue(model.amendOutcomeUnknown)
        XCTAssertTrue(refreshFlag.value, "ambiguous failure must refresh to reconcile")
        XCTAssertNotNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))

        let second = await model.accept()
        XCTAssertTrue(second)
        let amendKeys = transport.requests
            .filter { $0.url?.path == "/api/ios/v1/plans/amend" }
            .map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(amendKeys.count, 2)
        XCTAssertNotNil(amendKeys[0])
        XCTAssertEqual(amendKeys[0], amendKeys[1], "retry must reuse the same key")
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
    }

    func testRefreshFailureAfterAmendIsSurfacedNotSuccess() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let amendData = Data("""
        {"issued_plan_id":"plan-2","execution_id":"execution-2",
         "amended_from_issued_plan_id":"plan-1",
         "plan_expires_at":"2026-11-07T17:00:00+00:00","changes":[]}
        """.utf8)
        let transport = StubTransport { request in
            request.url?.path == "/api/ios/v1/plans/amend"
                ? (200, amendData) : (200, responseData)
        }
        let client = IOSAPIClient(transport: transport)
        var refreshAttempts = 0
        let defaults = isolatedDefaults()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: {
                refreshAttempts += 1
                return refreshAttempts == 1 ? .failure("offline") : .success
            },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        let first = await model.accept()
        XCTAssertFalse(first, "refresh failure must not report success")
        XCTAssertTrue(model.errorMessage?.contains("applied") ?? false)
        XCTAssertNotNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))

        let second = await model.accept()
        XCTAssertTrue(second)
        let amendKeys = transport.requests
            .filter { $0.url?.path == "/api/ios/v1/plans/amend" }
            .map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(amendKeys.count, 2)
        XCTAssertEqual(amendKeys[0], amendKeys[1])
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
    }

    func testPersistedKeySurvivesRelaunchAndReconciles() async throws {
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let transport = StubTransport { _ in (200, Data()) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success },
            defaults: defaults
        )

        XCTAssertTrue(model.amendOutcomeUnknown)
        await model.reconcileUnreconciledAmendment()
        XCTAssertTrue(refreshFlag.value)
        XCTAssertFalse(model.amendOutcomeUnknown)
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
        XCTAssertNotNil(model.errorMessage)
    }

    func testProposalOnlyWarningsAreShownOnce() async throws {
        let plan = try planFixture()
        // The warning exists only inside the proposal; the top level repeats a
        // different one and duplicates the proposal's, which must not double up.
        var proposal = proposalPayload(plan: plan)
        proposal["warnings"] = ["Proposal-only warning", "Shared warning"]
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposal,
            warnings: ["Shared warning", "Top-level warning"]
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { .success }
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertEqual(
            model.warnings,
            ["Shared warning", "Top-level warning", "Proposal-only warning"]
        )
        XCTAssertNil(model.errorMessage)
    }

    func testARefusedSuggestionSurfacesTheErrorCodeMessage() async throws {
        let responseData = try suggestionPayload(
            reply: "Swapping that exercise.",
            operations: operations,
            warnings: ["unknown exercise: mystery_lift"],
            errorCode: "validation_failed"
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success }
        )

        model.consent = true
        model.prompt = "Swap the squat."
        await model.ask()
        XCTAssertNil(model.proposal)
        XCTAssertFalse(model.canAccept)
        XCTAssertEqual(model.errorMessage, "unknown exercise: mystery_lift")
        XCTAssertTrue(model.warnings.isEmpty)
        XCTAssertFalse(refreshFlag.value)
    }

    func testAPlanChangedErrorCodeRefreshesThePlan() async throws {
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            warnings: ["a newer issued plan replaced this one"],
            errorCode: "plan_superseded"
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success }
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertEqual(model.errorMessage, "a newer issued plan replaced this one")
        XCTAssertTrue(refreshFlag.value)
    }

    func testPlanSupersededSuggestClearsPersistedAmendKeyWhenRefreshFails() async throws {
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            warnings: ["a newer issued plan replaced this one"],
            errorCode: "plan_superseded"
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .failure("offline") },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        // The plan target is definitively gone, so there is nothing left to replay.
        // A failed preview refresh must not preserve the old amend key.
        XCTAssertFalse(model.amendOutcomeUnknown)
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
        XCTAssertTrue(refreshFlag.value)
    }

    func testNoChangeSuggestKeepsPersistedAmendKeyWhenRefreshFails() async throws {
        let responseData = try suggestionPayload(
            reply: "Nothing to change.",
            operations: []
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .failure("offline") },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        // The server does not revalidate the plan when the model proposes nothing,
        // so this response cannot clear an unreconciled amend key.
        XCTAssertTrue(model.amendOutcomeUnknown)
        XCTAssertEqual(
            defaults.string(forKey: "planSuggestion.amendKey.plan-1"),
            "persisted-key"
        )
        XCTAssertTrue(refreshFlag.value)
        XCTAssertEqual(
            model.errorMessage,
            "The model proposed no change, but a previous plan change may have been "
                + "applied and refreshing failed: offline"
        )
    }

    func testNoChangeSuggestClearsPersistedAmendKeyAfterRefresh() async throws {
        let responseData = try suggestionPayload(
            reply: "Nothing to change.",
            operations: []
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .success },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertFalse(model.amendOutcomeUnknown)
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
        XCTAssertTrue(refreshFlag.value)
        XCTAssertEqual(
            model.errorMessage,
            "The model proposed no change. A previous plan change may have been applied; "
                + "the plan has been refreshed."
        )
    }

    func testPlanChangedSuggestErrorClearsPersistedAmendKeyWhenRefreshFails() async throws {
        let refusal = Data("""
        {"error":"a newer issued plan replaced this one","code":"plan_superseded"}
        """.utf8)
        let transport = StubTransport { _ in (410, refusal) }
        let client = IOSAPIClient(transport: transport)
        let refreshFlag = RefreshFlag()
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { refreshFlag.value = true; return .failure("offline") },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertFalse(model.amendOutcomeUnknown)
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
        XCTAssertTrue(refreshFlag.value)
        XCTAssertEqual(model.errorMessage, "a newer issued plan replaced this one")
    }

    func testCleanProposalSuggestClearsPersistedAmendKey() async throws {
        let plan = try planFixture()
        let responseData = try suggestionPayload(
            reply: "Fewer sets it is.",
            operations: operations,
            proposal: proposalPayload(plan: plan)
        )
        let transport = StubTransport { _ in (200, responseData) }
        let client = IOSAPIClient(transport: transport)
        let defaults = isolatedDefaults()
        defaults.set("persisted-key", forKey: "planSuggestion.amendKey.plan-1")
        let model = PlanSuggestionModel(
            issuedPlanID: "plan-1",
            client: client,
            session: { self.session },
            refresh: { .success },
            defaults: defaults
        )

        model.consent = true
        model.prompt = "Use fewer sets."
        await model.ask()
        XCTAssertNotNil(model.proposal)
        XCTAssertFalse(model.amendOutcomeUnknown)
        XCTAssertNil(defaults.string(forKey: "planSuggestion.amendKey.plan-1"))
    }
}
