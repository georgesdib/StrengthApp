import SwiftUI
import StrengthCore

/// A model-written critique of one completed workout. The facts come from the paired server; the
/// words come from the model configured for chat, and the footer names it.
struct WorkoutCritiqueView: View {
    let model: AppModel
    let sessionID: String
    @Environment(\.dismiss) private var dismiss
    @StateObject private var critique: WorkoutCritiqueModel

    init(model: AppModel, sessionID: String) {
        self.model = model
        self.sessionID = sessionID
        _critique = StateObject(
            wrappedValue: model.makeWorkoutCritiqueModel(sessionID: sessionID)
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                switch critique.phase {
                case .idle, .loading:
                    ProgressView("Reading your workout…")
                case .ready(let value):
                    content(value)
                case .unavailable(let reason), .failed(let reason):
                    unavailable(reason)
                }
            }
            .navigationTitle("Workout critique")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("workout-critique-done")
                }
            }
            .task { await critique.loadIfNeeded() }
        }
    }

    private func content(_ value: WorkoutCritique) -> some View {
        List {
            Section("How it went") {
                Text(value.summary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("What to adjust") {
                Text(value.adjustments)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Next session") {
                Text(value.nextSession)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                HStack(spacing: 6) {
                    Text(sourceText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await critique.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Write a new critique")
                    .accessibilityIdentifier("workout-critique-refresh")
                }
            } footer: {
                Text("A model's reading of your server facts, not a training decision. The app never applies it.")
                    .font(.caption2)
            }
        }
        .textSelection(.enabled)
        .accessibilityIdentifier("workout-critique")
    }

    private func unavailable(_ reason: String) -> some View {
        ContentUnavailableView {
            Label("Critique unavailable", systemImage: "sparkles")
        } description: {
            Text(reason)
        } actions: {
            Button("Try again") {
                Task { await critique.refresh() }
            }
            .accessibilityIdentifier("workout-critique-retry")
        }
    }

    private var sourceText: String {
        if critique.sendsFactsOffDevice {
            return "\(critique.modelLabel) · your workout facts are sent to \(critique.modelLabel)"
        }
        return "\(critique.modelLabel) · nothing leaves this iPhone"
    }
}
