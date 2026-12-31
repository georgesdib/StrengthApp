import Foundation
import StrengthCore
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

/// One exercise the model may choose as the replacement for a plan slot.
public struct ExerciseChoiceCandidate: Equatable, Sendable {
    public let id: String
    public let display: String
    public let pattern: String?

    public init(id: String, display: String, pattern: String? = nil) {
        self.id = id
        self.display = display
        self.pattern = pattern
    }
}

/// Why an exercise suggestion could not be produced, in athlete-facing words.
public enum ExerciseChoiceError: LocalizedError {
    case unavailable(String)
    case invalidSelection
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .invalidSelection:
            return "The model chose an exercise that is not in the list. Try again or search the list."
        case .failed(let message): return message
        }
    }
}

/// The replacement boundary satisfied by the on-device and DeepSeek choosers.
///
/// This only picks an id from the candidates it is given. Loads, sets and the rest of the
/// substitution still come from the server-built plan and catalogue, and the athlete confirms
/// the pick before it replaces the slot.
@MainActor
public protocol ExerciseChoosing {
    func availability() -> NarrativeAvailability
    func choose(
        replacing: ExerciseChoiceCandidate,
        request: String,
        candidates: [ExerciseChoiceCandidate]
    ) async throws -> String
}

/// The candidate list the picker may hand to a model.
public enum ExerciseChoiceCandidates {
    /// The exercises the plan's shipped load catalogue can price, without the exercise being
    /// replaced.
    ///
    /// When the plan has no load catalogue the full catalogue is offered so the server can price
    /// the replacement on the next sync. With a catalogue, an unpriced replacement would leave the
    /// offline load blank, so those exercises are not offered.
    public static func build(
        exercises: [ExerciseOption],
        replacing: String?,
        loadCatalogue: LoadCatalogue?
    ) -> [ExerciseChoiceCandidate] {
        let priced: Set<String>?
        if let loadCatalogue, !loadCatalogue.exercises.isEmpty {
            // A v2 entry the catalogue refuses (available == false) is never offered: the
            // forced-substitution path would refuse it online too (issue #137). V1 entries
            // carry no availability and stay priced as before.
            priced = Set(
                loadCatalogue.exercises
                    .filter { $0.value.available != false }
                    .keys
            )
        } else {
            priced = nil
        }
        return exercises
            .filter { option in
                option.id != replacing && (priced?.contains(option.id) ?? true)
            }
            .map { option in
                ExerciseChoiceCandidate(
                    id: option.id,
                    display: option.display,
                    pattern: option.pattern
                )
            }
    }
}

/// The instructions and message shared by both choosers.
///
/// The candidate list carries only an id, display name and movement pattern; equipment and
/// primary muscles are left to the model's own knowledge, which is what lets an athlete ask for
/// "a cable-based alternative" without an equipment field in the taxonomy.
public enum ExerciseChoicePrompt {
    public static let instructions = """
    You help an athlete replace one exercise in their workout. Choose the single best replacement from the candidate list. Use your own knowledge of exercises, including the equipment they need (barbell, dumbbell, cable, machine, bodyweight) and the muscles they train. The candidate list gives only each exercise's id, display name and movement pattern; use those to reason about equipment and muscles. Choose only an exercise whose id appears in the candidate list. When several candidates fit, prefer the closest match to the athlete's request. Answer with that exercise's exact id.
    """

    public static func message(
        replacing: ExerciseChoiceCandidate,
        request: String,
        candidates: [ExerciseChoiceCandidate]
    ) -> String {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestText = String(trimmed.prefix(500))
        var lines = [
            "Exercise being replaced: \(line(replacing))",
            "Athlete's request: \(requestText)",
            "Candidate replacements (choose exactly one id from this list):",
        ]
        lines.append(contentsOf: candidates.map { "- \(line($0))" })
        return lines.joined(separator: "\n")
    }

    private static func line(_ candidate: ExerciseChoiceCandidate) -> String {
        var text = "\(candidate.id): \(candidate.display)"
        if let pattern = candidate.pattern, !pattern.isEmpty {
            text += " (pattern: \(pattern.replacingOccurrences(of: "_", with: " ")))"
        }
        return text
    }
}

/// The cloud chooser over the configured DeepSeek key; it sends the request and the candidate
/// list to the provider and accepts only an id that was offered.
@MainActor
public final class DeepSeekExerciseChooser: ExerciseChoosing {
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

    public func choose(
        replacing: ExerciseChoiceCandidate,
        request: String,
        candidates: [ExerciseChoiceCandidate]
    ) async throws -> String {
        guard keyPresent else {
            throw ExerciseChoiceError.unavailable(availability().reasonText)
        }
        guard !candidates.isEmpty else {
            throw ExerciseChoiceError.failed("No exercise is available to suggest.")
        }
        let system = ExerciseChoicePrompt.instructions
            + " Call choose_exercise with exercise_id set to exactly one id from the candidate list."
        let base: [DeepSeekMessage] = [
            DeepSeekMessage(role: "system", content: system),
            DeepSeekMessage(
                role: "user",
                content: ExerciseChoicePrompt.message(
                    replacing: replacing, request: request, candidates: candidates
                )
            ),
        ]
        let tools = [Self.tool]
        var correction: String?
        for _ in 0..<2 {
            var messages = base
            if let correction {
                messages.append(DeepSeekMessage(role: "user", content: correction))
            }
            let result = try await api.complete(messages: messages, tools: tools)
            if let id = Self.chosenId(from: result, candidates: candidates) {
                return id
            }
            correction = "Call choose_exercise with exercise_id set to the exact id of one "
                + "exercise from the candidate list."
        }
        throw ExerciseChoiceError.invalidSelection
    }

    /// The tool that carries the choice; the id is still checked against the list after the call.
    private static var tool: DeepSeekTool {
        DeepSeekTool(
            function: .init(
                name: "choose_exercise",
                description: "Choose exactly one candidate exercise as the replacement.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "exercise_id": .object([
                            "type": .string("string"),
                            "description": .string("The exact id of one candidate exercise."),
                        ]),
                    ]),
                    "required": .array([.string("exercise_id")]),
                ])
            )
        )
    }

    /// The offered id from the tool call, or from a plain-text answer as a fallback.
    private static func chosenId(
        from result: DeepSeekChatResult,
        candidates: [ExerciseChoiceCandidate]
    ) -> String? {
        let offered = Set(candidates.map(\.id))
        if let call = result.toolCalls.first(where: { $0.function.name == "choose_exercise" }),
           let id = argumentId(from: call.function.arguments),
           offered.contains(id) {
            return id
        }
        guard let content = result.content else { return nil }
        if let id = argumentId(from: content), offered.contains(id) {
            return id
        }
        let tokens = Set(
            content.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        )
        return candidates.first { tokens.contains($0.id.lowercased()) }?.id
    }

    /// The `exercise_id` field from a JSON object, with or without surrounding prose.
    private static func argumentId(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), start < end else { return nil }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["exercise_id"] as? String else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

#if canImport(FoundationModels) && os(iOS)
/// The guided on-device shape of the choice.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@Generable
public struct GeneratedExerciseChoice {
    @Guide(description: "The exact canonical id of one exercise from the candidate list. It must be one of the offered ids.")
    public var exerciseId: String

    public init(exerciseId: String = "") {
        self.exerciseId = exerciseId
    }
}

/// The on-device chooser; the request and candidate list never leave the phone.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@MainActor
public final class FoundationExerciseChooser: ExerciseChoosing {
    public init() {}

    public func availability() -> NarrativeAvailability {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible):
            return .unavailable(NarrativeUnavailableReason.deviceNotEligible.message)
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable(NarrativeUnavailableReason.appleIntelligenceNotEnabled.message)
        case .unavailable(.modelNotReady):
            return .unavailable(NarrativeUnavailableReason.modelNotReady.message)
        @unknown default:
            return .unavailable("The on-device model is not available right now.")
        }
    }

    public func choose(
        replacing: ExerciseChoiceCandidate,
        request: String,
        candidates: [ExerciseChoiceCandidate]
    ) async throws -> String {
        guard availability().isAvailable else {
            throw ExerciseChoiceError.unavailable(availability().reasonText)
        }
        guard !candidates.isEmpty else {
            throw ExerciseChoiceError.failed("No exercise is available to suggest.")
        }
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: ExerciseChoicePrompt.instructions
        )
        let response = try await session.respond(
            to: ExerciseChoicePrompt.message(
                replacing: replacing, request: request, candidates: candidates
            ),
            generating: GeneratedExerciseChoice.self
        )
        let id = response.content.exerciseId
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidates.contains(where: { $0.id == id }) else {
            throw ExerciseChoiceError.invalidSelection
        }
        return id
    }
}
#else
/// The on-device chooser used when Foundation Models is unavailable at compile time.
@MainActor
public final class FoundationExerciseChooser: ExerciseChoosing {
    public init() {}

    public func availability() -> NarrativeAvailability {
        .unavailable("The on-device model needs iOS 27.")
    }

    public func choose(
        replacing: ExerciseChoiceCandidate,
        request: String,
        candidates: [ExerciseChoiceCandidate]
    ) async throws -> String {
        throw ExerciseChoiceError.unavailable("The on-device model is not available.")
    }
}
#endif
