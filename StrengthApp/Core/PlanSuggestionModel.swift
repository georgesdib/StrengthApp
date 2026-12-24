import Combine
import Foundation
import StrengthCore

/// One visible turn in the plan-suggestion conversation.
struct PlanSuggestionTurn: Identifiable, Equatable {
    enum Role: String, Equatable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    let content: String

    init(id: UUID = UUID(), role: Role, content: String) {
        self.id = id
        self.role = role
        self.content = content
    }
}

/// Conversation, proposal and apply state for asking the server's LLM to change the plan.
///
/// The server owns the plan, constraints and load resolution; this model only carries the
/// conversation and the explicit consent flag. Nothing is written to the plan until Accept.
@MainActor
final class PlanSuggestionModel: ObservableObject {
    let issuedPlanID: String
    @Published private(set) var turns: [PlanSuggestionTurn] = []
    @Published var prompt = ""
    @Published var consent = false
    @Published private(set) var isAsking = false
    @Published private(set) var isApplying = false
    @Published private(set) var proposal: PlanSuggestionProposal?
    @Published private(set) var warnings: [String] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var modelLabel: String?

    private let client: IOSAPIClient
    private let session: @MainActor () -> IOSSession?
    private let refresh: @MainActor () async -> Void
    private var operations: [JSONValue] = []
    private var amendKey: String?

    init(
        issuedPlanID: String,
        client: IOSAPIClient,
        session: @escaping @MainActor () -> IOSSession?,
        refresh: @escaping @MainActor () async -> Void
    ) {
        self.issuedPlanID = issuedPlanID
        self.client = client
        self.session = session
        self.refresh = refresh
    }

    var canAsk: Bool {
        consent
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isAsking && !isApplying
    }

    var canAccept: Bool {
        proposal != nil && !isAsking && !isApplying
    }

    /// Sends the current transcript plus the new prompt to the server's model.
    func ask() async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk, !text.isEmpty else { return }
        guard let session = session() else {
            errorMessage = "Pair this iPhone with your server to ask for a plan change."
            return
        }
        // The server accepts at most 20 turns and replays the last 10 to the model.
        let outgoing = Array((turns.map {
            PlanSuggestionMessage(role: $0.role.rawValue, content: $0.content)
        } + [PlanSuggestionMessage(role: "user", content: text)]).suffix(20))
        errorMessage = nil
        isAsking = true
        defer { isAsking = false }
        do {
            let response = try await client.suggestPlan(
                issuedPlanId: issuedPlanID,
                messages: outgoing,
                healthConsent: true,
                session: session
            )
            turns.append(PlanSuggestionTurn(role: .user, content: text))
            if !response.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turns.append(PlanSuggestionTurn(role: .assistant, content: response.reply))
            }
            prompt = ""
            operations = response.operations
            proposal = response.proposal
            // Warnings can arrive top-level, inside the proposal, or both; show each once.
            var mergedWarnings: [String] = []
            for warning in response.warnings + (response.proposal?.warnings ?? [])
            where !mergedWarnings.contains(warning) {
                mergedWarnings.append(warning)
            }
            warnings = mergedWarnings
            modelLabel = response.model
            amendKey = nil
            if let errorCode = response.errorCode {
                // The server validated the model's operations and refused them; the
                // refusal message arrives as the sole warning. Surface it as the error
                // it is, drop the unusable operations, and refresh when the plan itself
                // has moved on so the preview stops showing a superseded plan.
                errorMessage = mergedWarnings.first
                    ?? "The server could not apply that suggestion."
                warnings = Array(mergedWarnings.dropFirst())
                operations = []
                if Self.isPlanChangedCode(errorCode) { await refresh() }
            } else if response.proposal == nil, mergedWarnings.isEmpty {
                errorMessage = "The model proposed no change. Try asking a different way."
            }
        } catch {
            errorMessage = Self.message(for: error)
            if Self.isPlanChanged(error) { await refresh() }
        }
    }

    /// Discards the proposal without touching the plan; the conversation stays available.
    func discard() {
        guard !isAsking, !isApplying else { return }
        proposal = nil
        operations = []
        warnings = []
        errorMessage = nil
        amendKey = nil
    }

    /// Applies the latest proposal, then refreshes the issued plan from the server.
    /// - Returns: True when the amendment was accepted and the sheet can close.
    func accept() async -> Bool {
        guard proposal != nil, !operations.isEmpty, !isAsking, !isApplying else {
            return false
        }
        guard let session = session() else {
            errorMessage = "Pair this iPhone with your server to apply this change."
            return false
        }
        errorMessage = nil
        isApplying = true
        defer { isApplying = false }
        // Keep the same key across retries so a lost response replays the committed plan.
        let key = amendKey ?? UUID().uuidString.lowercased()
        amendKey = key
        do {
            _ = try await client.amendPlan(
                issuedPlanId: issuedPlanID,
                operations: operations,
                session: session,
                idempotencyKey: key
            )
            await refresh()
            return true
        } catch {
            errorMessage = Self.message(for: error)
            if Self.isPlanChanged(error) { await refresh() }
            return false
        }
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private static func isPlanChangedCode(_ code: String) -> Bool {
        ["plan_not_found", "plan_not_ready", "plan_invalidated",
         "plan_superseded", "plan_consumed", "plan_expired",
         "plan_changed"].contains(code)
    }

    private static func isPlanChanged(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        switch api {
        case .server(let status, let code, _, _, _):
            return [404, 409, 410].contains(status) || isPlanChangedCode(code)
        case .http(let status, _, _):
            return [404, 409, 410].contains(status)
        default:
            return false
        }
    }
}
