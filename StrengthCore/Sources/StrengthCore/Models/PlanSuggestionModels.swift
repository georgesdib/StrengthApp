import Foundation

/// One turn of the server-side plan-suggestion conversation.
public struct PlanSuggestionMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Request body for the paired `POST /api/ios/v1/plans/suggest` route.
public struct PlanSuggestionRequest: Encodable, Sendable {
    public let issuedPlanId: String
    public let messages: [PlanSuggestionMessage]
    public let healthConsent: Bool

    public init(
        issuedPlanId: String,
        messages: [PlanSuggestionMessage],
        healthConsent: Bool
    ) {
        self.issuedPlanId = issuedPlanId
        self.messages = messages
        self.healthConsent = healthConsent
    }
}

/// One server-validated change in a proposed amendment.
public struct PlanAmendmentChange: Decodable, Equatable, Sendable {
    public let kind: String
    public let planItemIndex: Int?
    public let exerciseId: String?
    public let fromExercise: String?
    public let toExercise: String?
    public let afterPlanItemIndex: Int?

    public init(
        kind: String,
        planItemIndex: Int? = nil,
        exerciseId: String? = nil,
        fromExercise: String? = nil,
        toExercise: String? = nil,
        afterPlanItemIndex: Int? = nil
    ) {
        self.kind = kind
        self.planItemIndex = planItemIndex
        self.exerciseId = exerciseId
        self.fromExercise = fromExercise
        self.toExercise = toExercise
        self.afterPlanItemIndex = afterPlanItemIndex
    }
}

/// The server-validated preview of the amended plan; nothing is written until Accept.
public struct PlanSuggestionProposal: Decodable, Sendable {
    public let issuedPlanId: String
    public let changes: [PlanAmendmentChange]
    public let warnings: [String]
    public let plan: PrescriptionPlan

    public init(
        issuedPlanId: String,
        changes: [PlanAmendmentChange],
        warnings: [String],
        plan: PrescriptionPlan
    ) {
        self.issuedPlanId = issuedPlanId
        self.changes = changes
        self.warnings = warnings
        self.plan = plan
    }
}

/// Response from the paired plan-suggestion route.
public struct PlanSuggestionResponse: Decodable, Sendable {
    public let reply: String
    /// The model's schema-checked operations, kept verbatim to send back to `amend`.
    public let operations: [JSONValue]
    public let proposal: PlanSuggestionProposal?
    public let warnings: [String]
    public let errorCode: String?
    public let model: String?
    public let tokens: Int?

    public init(
        reply: String,
        operations: [JSONValue],
        proposal: PlanSuggestionProposal?,
        warnings: [String],
        errorCode: String? = nil,
        model: String? = nil,
        tokens: Int? = nil
    ) {
        self.reply = reply
        self.operations = operations
        self.proposal = proposal
        self.warnings = warnings
        self.errorCode = errorCode
        self.model = model
        self.tokens = tokens
    }
}

/// Request body for the paired `POST /api/ios/v1/plans/amend` route.
public struct PlanAmendmentRequest: Encodable, Sendable {
    public let issuedPlanId: String
    public let items: [JSONValue]

    public init(issuedPlanId: String, items: [JSONValue]) {
        self.issuedPlanId = issuedPlanId
        self.items = items
    }
}

/// Response from the paired plan-amendment route.
public struct PlanAmendmentResponse: Decodable, Sendable {
    public let issuedPlanId: String
    public let executionId: String?
    public let amendedFromIssuedPlanId: String?
    public let planExpiresAt: String?
    public let changes: [PlanAmendmentChange]

    public init(
        issuedPlanId: String,
        executionId: String? = nil,
        amendedFromIssuedPlanId: String? = nil,
        planExpiresAt: String? = nil,
        changes: [PlanAmendmentChange] = []
    ) {
        self.issuedPlanId = issuedPlanId
        self.executionId = executionId
        self.amendedFromIssuedPlanId = amendedFromIssuedPlanId
        self.planExpiresAt = planExpiresAt
        self.changes = changes
    }
}
