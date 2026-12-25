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
    private let refresh: @MainActor () async -> AppModel.RefreshOutcome
    private let defaults: UserDefaults
    private var operations: [JSONValue] = []
    private var amendKey: String?
    /// True when an amend attempt's outcome is unknown (transport failure) or a previous
    /// sheet/app launch left a persisted key behind. The key is kept until a refresh
    /// reconciles the plan, so a retry replays the same amendment instead of applying
    /// the change twice.
    private(set) var amendOutcomeUnknown = false

    init(
        issuedPlanID: String,
        client: IOSAPIClient,
        session: @escaping @MainActor () -> IOSSession?,
        refresh: @escaping @MainActor () async -> AppModel.RefreshOutcome,
        defaults: UserDefaults = .standard
    ) {
        self.issuedPlanID = issuedPlanID
        self.client = client
        self.session = session
        self.refresh = refresh
        self.defaults = defaults
        // A key persisted by an earlier sheet or app launch means an amend may have
        // committed without this device seeing the result.
        if let persisted = defaults.string(forKey: Self.amendKeyDefaultsKey(issuedPlanID)) {
            amendKey = persisted
            amendOutcomeUnknown = true
        }
    }

    private static func amendKeyDefaultsKey(_ issuedPlanID: String) -> String {
        "planSuggestion.amendKey.\(issuedPlanID)"
    }

    private func persistAmendKey(_ key: String?) {
        let defaultsKey = Self.amendKeyDefaultsKey(issuedPlanID)
        if let key {
            defaults.set(key, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    private func clearAmendKey() {
        amendKey = nil
        amendOutcomeUnknown = false
        persistAmendKey(nil)
    }

    /// Reconciles an amend left unreconciled by an earlier sheet or app launch: refresh
    /// so the preview shows the server's current plan, then drop the persisted key. The
    /// proposal that produced it is gone, so nothing can re-apply it; if it committed,
    /// the refreshed preview already shows the amended plan.
    func reconcileUnreconciledAmendment() async {
        guard amendOutcomeUnknown, proposal == nil, !isApplying else { return }
        let outcome = await refresh()
        if outcome.succeeded {
            clearAmendKey()
            errorMessage = "A previous plan change may have been applied; "
                + "the plan has been refreshed. Close and reopen to ask again."
        } else {
            errorMessage = "A previous plan change may have been applied, but refreshing "
                + "failed: \(outcome.message ?? "unknown error")"
        }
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
            if let errorCode = response.errorCode {
                // The server validated the model's operations and refused them; the
                // refusal message arrives as the sole warning. Surface it as the error
                // it is and drop the unusable operations.
                errorMessage = mergedWarnings.first
                    ?? "The server could not apply that suggestion."
                warnings = Array(mergedWarnings.dropFirst())
                operations = []
                if Self.isPlanChangedCode(errorCode) {
                    // The plan itself has moved on — exactly the signature of an
                    // earlier ambiguous amend having committed — so this response
                    // proves nothing about that amend. Keep its key until a refresh
                    // reconciles the preview with the server's current plan; only
                    // then is the key safe to drop.
                    if amendKey != nil { amendOutcomeUnknown = true }
                    let outcome = await refresh()
                    if outcome.succeeded { clearAmendKey() }
                } else {
                    // A refusal that is not about the plan changing means the server
                    // still holds this plan as current, so any earlier ambiguous
                    // amend did not commit and its key can be dropped.
                    clearAmendKey()
                }
            } else {
                // A clean suggest against this plan proves any earlier ambiguous
                // amend did not commit (a committed amend would have superseded
                // this plan and the suggest would have been refused), so its key
                // can be dropped.
                clearAmendKey()
                if response.proposal == nil, mergedWarnings.isEmpty {
                    errorMessage = "The model proposed no change. Try asking a different way."
                }
            }
        } catch {
            errorMessage = Self.message(for: error)
            if Self.isPlanChanged(error) {
                // Same reasoning as the errorCode path: the plan moved on, which
                // may be the earlier ambiguous amend committing. Keep its key
                // until the refresh reconciles the preview.
                if amendKey != nil { amendOutcomeUnknown = true }
                let outcome = await refresh()
                if outcome.succeeded { clearAmendKey() }
            }
        }
    }

    /// Discards the proposal without touching the plan; the conversation stays available.
    func discard() {
        guard !isAsking, !isApplying else { return }
        proposal = nil
        operations = []
        warnings = []
        errorMessage = nil
        // Keep an unreconciled key: the discarded amendment may already have committed,
        // and the next sheet must reconcile before asking again.
        if !amendOutcomeUnknown { clearAmendKey() }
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
        // Keep the same key across retries so a lost response replays the committed
        // plan, and persist it before the call so it survives the sheet being dismissed
        // or the app being killed mid-apply.
        let key = amendKey ?? UUID().uuidString.lowercased()
        amendKey = key
        persistAmendKey(key)
        do {
            _ = try await client.amendPlan(
                issuedPlanId: issuedPlanID,
                operations: operations,
                session: session,
                idempotencyKey: key
            )
            let outcome = await refresh()
            guard outcome.succeeded else {
                // The amendment committed but the preview still shows the old plan.
                // Stay open and say so; Accept retries with the same key, which the
                // server replays, then refreshes again.
                amendOutcomeUnknown = true
                errorMessage = "The change was applied, but refreshing the plan failed: "
                    + "\(outcome.message ?? "unknown error") Tap Accept to retry."
                return false
            }
            clearAmendKey()
            return true
        } catch {
            if Self.isPlanChanged(error) {
                clearAmendKey()
                errorMessage = Self.message(for: error)
                _ = await refresh()
            } else if Self.isAmbiguous(error) {
                // The server may have committed before the response was lost. Refresh
                // to reconcile the preview, and keep the persisted key so a retry
                // replays this amendment rather than applying the change twice.
                amendOutcomeUnknown = true
                let outcome = await refresh()
                errorMessage = outcome.succeeded
                    ? "The connection was lost; the change may already have been applied "
                        + "and the plan has been refreshed. Tap Accept to confirm safely — "
                        + "it will not apply twice."
                    : "The connection was lost and the change may already have been "
                        + "applied, but refreshing failed: "
                        + "\(outcome.message ?? "unknown error") Tap Accept to retry safely."
            } else {
                errorMessage = Self.message(for: error)
            }
            return false
        }
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    /// True when the amend may have committed but the response never arrived.
    private static func isAmbiguous(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        switch api {
        case .transport, .decoding:
            return true
        default:
            return false
        }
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
