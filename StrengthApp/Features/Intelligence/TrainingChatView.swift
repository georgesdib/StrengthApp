import SwiftUI
import StrengthCore
import StrengthIntelligence

/// Training chat over the server's facts, using the athlete's selected model.
struct TrainingChatView: View {
    @StateObject private var chat: TrainingChatModel

    init(model: AppModel) {
        _chat = StateObject(wrappedValue: model.makeChatModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Model: \(chat.modelLabel) · Plan data: \(chat.planEnabled ? "on" : "off")")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            if !chat.availability.isAvailable {
                ContentUnavailableView(
                    "Chat unavailable",
                    systemImage: "sparkles",
                    description: Text(chat.availability.reasonText)
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if chat.messages.isEmpty {
                                Text("Ask about this week, a lift or a session.")
                                    .foregroundStyle(.secondary)
                                ForEach(TrainingChatModel.suggested, id: \.self) { prompt in
                                    Button(prompt) { Task { await chat.send(prompt) } }
                                        .buttonStyle(.bordered)
                                }
                            }
                            ForEach(chat.messages) { message in
                                messageBubble(message).id(message.id)
                            }
                            if chat.isSending {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Checking your data…").foregroundStyle(.secondary)
                                }
                            }
                            if let error = chat.errorMessage {
                                Text(error).font(.footnote).foregroundStyle(.orange)
                            }
                        }
                        .padding()
                    }
                    .onChange(of: chat.messages.count) { _, _ in
                        if let last = chat.messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    TextField("Ask about your training", text: $chat.input, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("chat-input")
                    Button {
                        Task { await chat.send() }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .disabled(chat.input.trimmingCharacters(in: .whitespaces).isEmpty || chat.isSending)
                    .accessibilityIdentifier("chat-send")
                }
                .padding()
                Text("On this iPhone only. Nothing is sent to a server and the conversation is not saved.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
        }
        .navigationTitle("Chat")
        .onDisappear { chat.reset() }
    }

    private func planItemDetail(_ item: PrescriptionCard.Item) -> String {
        let reps = item.repsLow == item.repsHigh
            ? "\(item.repsLow)" : "\(item.repsLow)-\(item.repsHigh)"
        var parts = ["\(item.sets)x\(reps)"]
        if let load = item.loadKg {
            parts.append(load == load.rounded() ? "\(Int(load)) kg" : String(format: "%.1f kg", load))
        }
        if let rir = item.rir { parts.append("RIR \(rir)") }
        return parts.joined(separator: " · ")
    }

    /// One message: an optional plan card, the bubble, the model estimate, then the
    /// assistant-only disclaimers and provenance in reading order.
    private func messageBubble(_ message: ChatMessage) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
            if let card = message.planCard {
                planCardBubble(card)
            }
            textBubble(message)
            ModelEstimateBlock(message.estimates)
            if !message.suggestions.isEmpty {
                suggestionsBubble(message.suggestions)
            }
            if !message.unverifiedNumbers.isEmpty {
                unverifiedNumbersLabel(message.unverifiedNumbers)
            }
            if !message.sources.isEmpty {
                sourcesLabel(message.sources)
            }
            if !message.rawOutputs.isEmpty {
                rawOutputsDisclosure(message.rawOutputs)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    /// The prescription card the server attached to an assistant message.
    private func planCardBubble(_ card: PrescriptionCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Prescription").font(.subheadline.weight(.semibold))
                Spacer()
                Text(card.forDate).font(.caption.weight(.medium))
            }
            Text(card.sessionType).font(.caption2).foregroundStyle(.secondary)
            ForEach(card.items) { item in
                HStack(alignment: .firstTextBaseline) {
                    Text(item.exerciseID).font(.caption)
                    Spacer(minLength: 8)
                    Text(planItemDetail(item))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .accessibilityIdentifier("plan-card")
    }

    /// The message text, tinted by role.
    private func textBubble(_ message: ChatMessage) -> some View {
        Text(message.text)
            .padding(10)
            .background(
                message.role == .user ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 12)
            )
    }

    /// Advisory suggestions; the panel carries its own "not applied" disclaimer.
    private func suggestionsBubble(_ suggestions: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(
                "Suggestion — not applied. Not medical advice.",
                systemImage: "lightbulb"
            )
            .font(.caption2)
            .foregroundStyle(.orange)
            ForEach(Array(suggestions.enumerated()), id: \.offset) { _, line in
                Text("• \(line)").font(.callout)
            }
        }
        .padding(8)
        .background(
            Color.orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10)
        )
    }

    /// Numbers the model produced that could not be verified against training data.
    private func unverifiedNumbersLabel(_ numbers: [String]) -> some View {
        Label(
            "Unverified numbers: \(numbers.joined(separator: ", "))",
            systemImage: "exclamationmark.triangle"
        )
        .font(.caption2)
        .foregroundStyle(.orange)
    }

    /// The plan data the answer was based on.
    private func sourcesLabel(_ sources: [String]) -> some View {
        Text("Based on: \(sources.joined(separator: ", "))")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    /// The raw tool outputs, collapsed until the owner asks for them.
    private func rawOutputsDisclosure(_ outputs: [ChatToolOutput]) -> some View {
        DisclosureGroup("Show raw data (\(outputs.count))") {
            ForEach(outputs) { output in
                VStack(alignment: .leading, spacing: 2) {
                    Text(output.source)
                        .font(.caption2.weight(.semibold))
                    Text(output.text)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}
