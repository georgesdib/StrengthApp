import StrengthCore
import SwiftUI

/// Lists the server refusals the watch preserved, with the server's message and code, and offers
/// the two resolutions the watch supports: Retry (same operation identity) or Discard (after
/// confirmation, with a per-kind explanation of what is lost or restored).
struct WatchConflictView: View {
    @ObservedObject var execution: WatchExecutionController
    @Environment(\.dismiss) private var dismiss
    @State private var conflictToDiscard: OfflineOperation?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Unsaved items").font(.headline)
                Text("The server refused these. Retry after the cause is fixed, or discard them.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if execution.conflicts.isEmpty {
                    Text("No unsaved items.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ForEach(execution.conflicts) { conflict in
                    conflictRow(conflict)
                    Divider()
                }
                Button("Done") { dismiss() }
                    .font(.footnote)
                    .accessibilityIdentifier("watch-conflict-done")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            conflictToDiscard.map(discardTitle) ?? "Discard this item?",
            isPresented: Binding(
                get: { conflictToDiscard != nil },
                set: { if !$0 { conflictToDiscard = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                guard let conflict = conflictToDiscard else { return }
                conflictToDiscard = nil
                Task { await execution.discardConflict(conflict) }
            }
            Button("Keep", role: .cancel) { conflictToDiscard = nil }
        } message: {
            Text(conflictToDiscard.map(discardMessage) ?? "")
        }
    }

    @ViewBuilder
    private func conflictRow(_ conflict: OfflineOperation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(conflict.kind.label).font(.caption).bold()
            Text(conflict.lastError ?? "The server refused this item.")
                .font(.caption2)
                .foregroundStyle(.primary)
            if let code = conflict.lastErrorCode {
                Text(code)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Retry") {
                    Task { await execution.retryConflict(conflict) }
                }
                .font(.footnote)
                .disabled(execution.isWorking)
                .accessibilityIdentifier("watch-conflict-retry-\(conflict.operationId)")
                Button("Discard", role: .destructive) {
                    conflictToDiscard = conflict
                }
                .font(.footnote)
                .disabled(execution.isWorking)
                .accessibilityIdentifier("watch-conflict-discard-\(conflict.operationId)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch-conflict-\(conflict.operationId)")
    }

    private func discardTitle(_ conflict: OfflineOperation) -> String {
        switch conflict.kind {
        case .addSet: return "Discard this set?"
        case .updateSet: return "Discard this correction?"
        case .removeSet: return "Discard this removal?"
        case .rateForm: return "Discard this rating?"
        case .completeWorkout: return "Cancel this finish?"
        case .start: return "Discard this start?"
        case .abandon: return "Discard this abandon?"
        case .executionChange, .executionEvents, .manualCompletion:
            return "Discard this item?"
        }
    }

    private func discardMessage(_ conflict: OfflineOperation) -> String {
        switch conflict.kind {
        case .addSet:
            return "This set was never saved on the server. It will be removed from this watch."
        case .updateSet:
            return "This correction was never saved. The watch will show the server's version."
        case .removeSet:
            return "This removal was never saved. The set stays on the server."
        case .rateForm:
            return "This rating was not saved and will be removed from this watch."
        case .completeWorkout:
            return "The finish will not be retried. The session stays active on the watch."
        case .start:
            return "The refused start will be removed from this watch."
        case .abandon:
            return "The refused abandon will be removed from this watch."
        case .executionChange, .executionEvents, .manualCompletion:
            return "The refused item will be removed from this watch."
        }
    }
}

/// A compact button that opens the conflict list. It presents only when the ledger holds at
/// least one preserved conflict, so it adds nothing to a clean session's watch face.
struct WatchConflictReviewButton: View {
    @ObservedObject var execution: WatchExecutionController
    @State private var showingConflicts = false

    var body: some View {
        if !execution.conflicts.isEmpty {
            Button("Review \(execution.conflicts.count) unsaved") {
                showingConflicts = true
            }
            .font(.footnote)
            .accessibilityIdentifier("watch-review-conflicts")
            .sheet(isPresented: $showingConflicts) {
                WatchConflictView(execution: execution)
            }
        }
    }
}
