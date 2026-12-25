import SwiftUI
import StrengthCore

/// Identifies the issued plan a suggestion sheet is editing.
struct PlanSuggestionTarget: Identifiable, Equatable {
    let id: String
}

/// Conversation sheet for asking the server's configured LLM to change the current plan.
///
/// The server owns the plan, constraints and loads. This screen sends the conversation, shows
/// the validated proposal, and applies it only when the athlete accepts.
struct PlanSuggestionSheet: View {
    @StateObject private var state: PlanSuggestionModel
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, issuedPlanID: String) {
        _state = StateObject(wrappedValue: PlanSuggestionModel(
            issuedPlanID: issuedPlanID,
            client: model.planSuggestionClient,
            session: { model.planSuggestionSession },
            refresh: { await model.refresh() }
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                conversationSection
                if let proposal = state.proposal {
                    proposalSection(proposal)
                }
                if !state.warnings.isEmpty {
                    warningsSection
                }
                composerSection
            }
            .navigationTitle("Modify with AI")
            // Dismissing mid-apply would return to a preview whose Start races the
            // amendment; keep the sheet until the apply settles.
            .interactiveDismissDisabled(state.isApplying)
            .task { await state.reconcileUnreconciledAmendment() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(state.isApplying)
                }
            }
        }
    }

    @ViewBuilder private var conversationSection: some View {
        Section("Conversation") {
            if state.turns.isEmpty {
                Text("Ask the server's configured model to change this workout. "
                    + "A follow-up sees the earlier turns. Nothing is applied until you accept.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(state.turns) { turn in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(turn.role == .user ? "You" : "Model")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(turn.content)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            }
            if state.isAsking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Asking the server's model…")
                }
            }
        }
    }

    @ViewBuilder private func proposalSection(_ proposal: PlanSuggestionProposal) -> some View {
        Section("Proposed change") {
            ForEach(Array(proposal.changes.enumerated()), id: \.offset) { _, change in
                Text(Self.changeText(change))
                    .font(.footnote)
            }
            DisclosureGroup("Show the proposed plan") {
                ForEach(Array(proposal.plan.items.enumerated()), id: \.offset) { _, item in
                    proposedItemRow(item)
                }
            }
            HStack {
                Button {
                    Task {
                        if await state.accept() { dismiss() }
                    }
                } label: {
                    if state.isApplying {
                        ProgressView()
                    } else {
                        Text("Accept")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.canAccept)
                .accessibilityIdentifier("plan-suggestion-accept")
                Button("Discard") { state.discard() }
                    .buttonStyle(.bordered)
                    .disabled(state.isApplying)
                    .accessibilityIdentifier("plan-suggestion-discard")
            }
        }
    }

    @ViewBuilder private var warningsSection: some View {
        Section("Warnings") {
            ForEach(Array(state.warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            }
        }
    }

    @ViewBuilder private var composerSection: some View {
        Section {
            TextField("Ask for a change…", text: $state.prompt, axis: .vertical)
                .lineLimit(2...5)
                .accessibilityIdentifier("plan-suggestion-prompt")
            Toggle(
                "Send this workout and its constraint facts to the server's configured model",
                isOn: $state.consent
            )
            .font(.footnote)
            .accessibilityIdentifier("plan-suggestion-consent")
            Button {
                Task { await state.ask() }
            } label: {
                if state.isAsking {
                    ProgressView()
                } else {
                    Label("Ask", systemImage: "sparkles")
                }
            }
            .disabled(!state.canAsk)
            .accessibilityIdentifier("plan-suggestion-ask")
            if let error = state.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("plan-suggestion-error")
            }
            if let model = state.modelLabel {
                Text("Model: \(model)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        } footer: {
            Text("The server resolves sets, loads and constraints. "
                + "Nothing changes until you accept.")
        }
    }

    @ViewBuilder private func proposedItemRow(_ item: PrescriptionItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(item.exerciseId.map(Self.label) ?? "Exercise")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let sets = item.sets {
                    Text("\(sets) sets")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let groups = item.setGroups, !groups.isEmpty {
                Text(groups.map(\.rowLabel).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(item.repsLabel) · \(item.loadLabel) · \(item.effortLabel)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func changeText(_ change: PlanAmendmentChange) -> String {
        switch change.kind {
        case "substitution":
            let from = change.fromExercise.map(changeLabel) ?? "the exercise"
            let to = change.toExercise.map(changeLabel) ?? "a replacement"
            return "Replace \(from) with \(to)"
        case "addition":
            return "Add \(change.exerciseId.map(changeLabel) ?? "an exercise")"
        default:
            return "Edit \(change.exerciseId.map(changeLabel) ?? "an exercise")"
        }
    }

    private static func changeLabel(_ exerciseID: String) -> String {
        exerciseID.replacingOccurrences(of: "_", with: " ")
    }

    private static func label(_ exerciseID: String) -> String {
        exerciseID.replacingOccurrences(of: "_", with: " ").capitalized
    }
}
