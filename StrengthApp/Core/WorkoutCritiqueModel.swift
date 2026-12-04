import Combine
import Foundation
import StrengthCore
import StrengthIntelligence

/// The state of the "Critique Workout" sheet: one model call per opening, a labelled failure when
/// the configured model is unavailable, an explicit retry, and a session-only follow-up
/// conversation over the same facts.
@MainActor
final class WorkoutCritiqueModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case ready(WorkoutCritique)
        case unavailable(String)
        case failed(String)
    }

    /// A runaway question is trimmed rather than sent to the model.
    static let questionLimit = 2_000

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var chat: [WorkoutCritiqueChatTurn] = []
    @Published var chatInput = ""
    @Published private(set) var isAsking = false
    @Published private(set) var chatError: String?
    let modelLabel: String
    let sendsFactsOffDevice: Bool

    private let generator: any WorkoutCritiqueEngine
    private let facts: @MainActor () async throws -> WorkoutCritiqueFacts
    private var started = false
    private var loadedFacts: WorkoutCritiqueFacts?

    init(
        generator: any WorkoutCritiqueEngine,
        modelLabel: String,
        sendsFactsOffDevice: Bool,
        facts: @escaping @MainActor () async throws -> WorkoutCritiqueFacts
    ) {
        self.generator = generator
        self.modelLabel = modelLabel
        self.sendsFactsOffDevice = sendsFactsOffDevice
        self.facts = facts
    }

    var availability: NarrativeAvailability { generator.availability() }

    func loadIfNeeded() async {
        guard !started else { return }
        await load()
    }

    /// A regenerated critique is a different answer, so the old conversation is discarded with it.
    func refresh() async {
        chat = []
        chatError = nil
        loadedFacts = nil
        await load()
    }

    func ask() async {
        let question = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAsking,
              case .ready(let critique) = phase,
              let facts = loadedFacts,
              generator.availability().isAvailable
        else { return }
        guard question.count <= Self.questionLimit else {
            chatError = "Keep the question shorter."
            return
        }
        chatError = nil
        chatInput = ""
        let history = chat
        chat.append(WorkoutCritiqueChatTurn(role: .user, text: question))
        isAsking = true
        defer { isAsking = false }
        do {
            let answer = try await generator.reply(
                to: question, history: history, facts: facts, critique: critique
            )
            chat.append(WorkoutCritiqueChatTurn(role: .assistant, text: answer))
        } catch {
            chatError = (error as? LocalizedError)?.errorDescription
                ?? "The answer could not be written."
        }
    }

    private func load() async {
        guard phase != .loading else { return }
        started = true
        let availability = generator.availability()
        guard availability.isAvailable else {
            phase = .unavailable(availability.reasonText)
            return
        }
        phase = .loading
        do {
            let loaded = try await facts()
            let critique = try await generator.generate(facts: loaded)
            loadedFacts = loaded
            phase = .ready(critique)
        } catch {
            phase = .failed(
                (error as? LocalizedError)?.errorDescription
                    ?? "The critique could not be written."
            )
        }
    }
}
