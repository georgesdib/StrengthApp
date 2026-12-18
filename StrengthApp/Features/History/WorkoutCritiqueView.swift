import SwiftUI
import StrengthCore
import StrengthIntelligence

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
        ScrollViewReader { proxy in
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
                chatSection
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
                        .disabled(critique.isAsking)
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
            .safeAreaInset(edge: .bottom) { chatBar }
            .onChange(of: critique.chat.count) { _, _ in
                guard let last = critique.chat.last else { return }
                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private var chatSection: some View {
        Section("Ask a follow-up") {
            if critique.chat.isEmpty && !critique.isAsking {
                Text(
                    "Ask anything about this session: what to change next time, "
                    + "or why the critique says what it does."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            ForEach(critique.chat) { turn in
                chatBubble(turn)
                    .id(turn.id)
            }
            if critique.isAsking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Thinking…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = critique.chatError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .accessibilityIdentifier("workout-critique-chat")
    }

    private func chatBubble(_ turn: WorkoutCritiqueChatTurn) -> some View {
        HStack {
            if turn.role == .user { Spacer(minLength: 40) }
            Text(turn.text)
                .font(.subheadline)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    turn.role == .user
                        ? Color.accentColor.opacity(0.16)
                        : Color.secondary.opacity(0.12)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            if turn.role == .assistant { Spacer(minLength: 40) }
        }
        .padding(.vertical, 2)
    }

    private var chatBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask a follow-up…", text: $critique.chatInput, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.send)
                .onSubmit { Task { await critique.ask() } }
                .accessibilityIdentifier("workout-critique-chat-input")
            Button {
                Task { await critique.ask() }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
            .disabled(
                critique.isAsking
                    || critique.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            .accessibilityLabel("Send follow-up")
            .accessibilityIdentifier("workout-critique-send")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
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
            .disabled(critique.isAsking)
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
