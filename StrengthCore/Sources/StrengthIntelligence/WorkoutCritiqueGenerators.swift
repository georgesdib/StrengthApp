import Foundation
import StrengthCore
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

#if canImport(FoundationModels) && os(iOS)
/// The on-device shape of the critique.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@Generable
public struct GeneratedWorkoutCritique {
    @Guide(description: "How the session went, in plain language: what was trained, what the numbers show, what went well and what did not. Mention a lift only when it explains the point, and translate ids such as barbell_bench_press to ordinary names. Never invent a number.")
    public var summary: String

    @Guide(description: "What to change next time: load, reps, rest, set count or exercise order, each tied to a specific fact from the session. When the session gave nothing to adjust, say to repeat it as it was.")
    public var adjustments: String

    @Guide(description: "One concrete priority for the athlete's next session, in one or two sentences.")
    public var nextSession: String

    public init(summary: String, adjustments: String, nextSession: String) {
        self.summary = summary
        self.adjustments = adjustments
        self.nextSession = nextSession
    }
}

/// The on-device critique and follow-up generator built on the system language model.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct FoundationWorkoutCritiqueGenerator: WorkoutCritiqueEngine {
    public init() {}

    public func availability() -> NarrativeAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(NarrativeUnavailableReason.deviceNotEligible.message)
            case .appleIntelligenceNotEnabled:
                return .unavailable(NarrativeUnavailableReason.appleIntelligenceNotEnabled.message)
            case .modelNotReady:
                return .unavailable(NarrativeUnavailableReason.modelNotReady.message)
            @unknown default:
                return .unavailable("The on-device model is not available right now.")
            }
        }
    }

    public func generate(facts: WorkoutCritiqueFacts) async throws -> WorkoutCritique {
        guard availability().isAvailable else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: WorkoutCritiquePrompt.instructions
        )
        let response = try await session.respond(
            to: WorkoutCritiquePrompt.message(for: facts),
            generating: GeneratedWorkoutCritique.self
        )
        let content = response.content
        guard let critique = WorkoutCritiqueValidator.fitting(
            WorkoutCritique(
                summary: content.summary,
                adjustments: content.adjustments,
                nextSession: content.nextSession,
                model: .onDevice
            )
        ) else {
            throw NarrativeError.tooLong
        }
        return critique
    }

    public func reply(
        to question: String,
        history: [WorkoutCritiqueChatTurn],
        facts: WorkoutCritiqueFacts,
        critique: WorkoutCritique
    ) async throws -> String {
        guard availability().isAvailable else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: WorkoutCritiqueChatPrompt.instructions
        )
        let response = try await session.respond(
            to: WorkoutCritiqueChatPrompt.message(
                question: question, facts: facts, critique: critique, history: history
            )
        )
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw NarrativeError.failed("The answer could not be written.")
        }
        return text
    }
}
#else
/// The critique generator used when the system language model is unavailable at compile time.
public struct FoundationWorkoutCritiqueGenerator: WorkoutCritiqueEngine {
    public init() {}

    public func availability() -> NarrativeAvailability {
        .unavailable("The on-device model needs iOS 27.")
    }

    public func generate(facts: WorkoutCritiqueFacts) async throws -> WorkoutCritique {
        throw NarrativeError.unavailable("The on-device model is not available.")
    }

    public func reply(
        to question: String,
        history: [WorkoutCritiqueChatTurn],
        facts: WorkoutCritiqueFacts,
        critique: WorkoutCritique
    ) async throws -> String {
        throw NarrativeError.unavailable("The on-device model is not available.")
    }
}
#endif

/// The external option. It uses the same facts as the on-device path and no tools: a critique needs
/// no retrieval, and a narrower request is a smaller disclosure.
public struct DeepSeekWorkoutCritiqueGenerator: WorkoutCritiqueEngine {
    private let api: any DeepSeekCompleting
    private let keyPresent: Bool

    public init(api: any DeepSeekCompleting, keyPresent: Bool) {
        self.api = api
        self.keyPresent = keyPresent
    }

    public func availability() -> NarrativeAvailability {
        keyPresent
            ? .available
            : .unavailable("Add a DeepSeek API key in Settings to use this model.")
    }

    public func generate(facts: WorkoutCritiqueFacts) async throws -> WorkoutCritique {
        guard keyPresent else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        let messages = [
            DeepSeekMessage(
                role: "system",
                content: WorkoutCritiquePrompt.instructions
                    + " Return a JSON object with string keys summary, adjustments and nextSession."
            ),
            DeepSeekMessage(
                role: "user",
                content: WorkoutCritiquePrompt.message(for: facts, tokenLimit: 1_400)
            ),
        ]
        let result = try await api.complete(messages: messages, tools: [])
        guard let text = result.content else { throw DeepSeekError.badResponse }
        return try Self.parse(text)
    }

    public func reply(
        to question: String,
        history: [WorkoutCritiqueChatTurn],
        facts: WorkoutCritiqueFacts,
        critique: WorkoutCritique
    ) async throws -> String {
        guard keyPresent else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        var messages = [
            DeepSeekMessage(
                role: "system",
                content: WorkoutCritiqueChatPrompt.instructions
            )
        ]
        for turn in history.suffix(WorkoutCritiqueChatPrompt.historyLimit) {
            messages.append(
                DeepSeekMessage(
                    role: turn.role == .user ? "user" : "assistant",
                    content: turn.text
                )
            )
        }
        messages.append(
            DeepSeekMessage(
                role: "user",
                content: WorkoutCritiqueChatPrompt.message(
                    question: question, facts: facts, critique: critique, history: []
                )
            )
        )
        let result = try await api.complete(messages: messages, tools: [])
        guard let text = result.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            throw DeepSeekError.badResponse
        }
        return text
    }

    /// The JSON critique object parsed from the model's text.
    private struct CritiquePayload: Decodable {
        let summary: String
        let adjustments: String
        let nextSession: String
    }

    private static func jsonPayload(_ text: String) -> CritiquePayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"), start < end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let payload = try? JSONDecoder().decode(CritiquePayload.self, from: data)
        else { return nil }
        return payload
    }

    static func parse(_ text: String) throws -> WorkoutCritique {
        if let payload = jsonPayload(text) {
            guard let critique = WorkoutCritiqueValidator.fitting(
                WorkoutCritique(
                    summary: payload.summary,
                    adjustments: payload.adjustments,
                    nextSession: payload.nextSession,
                    model: .deepSeek
                )
            ) else {
                throw DeepSeekError.badResponse
            }
            return critique
        }
        // A provider that answers in prose still renders when it uses the asked-for labels.
        var summary: String?
        var adjustments: String?
        var nextSession: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("summary:") {
                summary = String(line.dropFirst("summary:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("adjustments:") {
                adjustments = String(line.dropFirst("adjustments:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("next session:") {
                nextSession = String(line.dropFirst("next session:".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        guard let summary, let adjustments, let nextSession,
              let critique = WorkoutCritiqueValidator.fitting(
                WorkoutCritique(
                    summary: summary,
                    adjustments: adjustments,
                    nextSession: nextSession,
                    model: .deepSeek
                )
              )
        else { throw DeepSeekError.badResponse }
        return critique
    }
}
