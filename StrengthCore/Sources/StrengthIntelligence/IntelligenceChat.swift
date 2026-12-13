import Foundation
import StrengthCore
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

/// One raw tool output kept for the answer's source list.
public struct ChatToolOutput: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let source: String
    public let text: String
    public init(source: String, text: String) {
        self.source = source
        self.text = text
    }
}

/// One turn of the chat transcript, carrying the sources and estimates behind the answer.
public struct ChatMessage: Identifiable, Equatable, Sendable {
/// Who wrote the turn.
    public enum Role: String, Sendable { case user, assistant }
    public let id: UUID
    public let role: Role
    public let text: String
    public let sources: [String]
    public let suggestions: [String]
    public let unverifiedNumbers: [String]
    public let rawOutputs: [ChatToolOutput]
    public let planCard: PrescriptionCard?
    public let estimates: [ModelEstimate]

    public init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        sources: [String] = [],
        suggestions: [String] = [],
        unverifiedNumbers: [String] = [],
        rawOutputs: [ChatToolOutput] = [],
        planCard: PrescriptionCard? = nil,
        estimates: [ModelEstimate] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.sources = sources
        self.suggestions = suggestions
        self.unverifiedNumbers = unverifiedNumbers
        self.rawOutputs = rawOutputs
        self.planCard = planCard
        self.estimates = estimates
    }
}

/// The answer to one question plus the sources, suggestions and estimates that back it.
public struct ChatReply: Sendable {
    public let text: String
    public let sources: [String]
    public let suggestions: [String]
    public let unverifiedNumbers: [String]
    public let rawOutputs: [ChatToolOutput]
    public let planCard: PrescriptionCard?
    /// Labelled model estimates for this answer; display-only and never applied.
    public let estimates: [ModelEstimate]
    public init(
        text: String,
        sources: [String],
        suggestions: [String] = [],
        unverifiedNumbers: [String] = [],
        rawOutputs: [ChatToolOutput] = [],
        planCard: PrescriptionCard? = nil,
        estimates: [ModelEstimate] = []
    ) {
        self.text = text
        self.sources = sources
        self.suggestions = suggestions
        self.unverifiedNumbers = unverifiedNumbers
        self.rawOutputs = rawOutputs
        self.planCard = planCard
        self.estimates = estimates
    }
}

/// The read-only fact source the chat generators query and the transcript records.
public protocol ChatFactsProviding: IntelligenceCapabilityProviding {
    var recordedEnvelopes: [IntelligenceEnvelope] { get }
    var recordedSources: [String] { get }
    var recordedOutputs: [ChatToolOutput] { get }
    func resetRecord()
}

public extension ChatFactsProviding {
    var recordedOutputs: [ChatToolOutput] { [] }
}

/// Chat failures mapped to athlete-facing text.
public enum ChatError: LocalizedError {
    case unavailable(String)
    case tooLong
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .tooLong: return "The answer was too long. Try a narrower question."
        case .failed(let message): return message
        }
    }
}

#if canImport(FoundationModels) && os(iOS)
/// The structured answer the on-device model is guided to produce.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@Generable
public struct ChatAnswer {
    @Guide(description: "The factual answer, grounded in tool results.")
    public var answer: String
    @Guide(description: "Optional suggestions for changes. Empty when none are requested. These are proposals, not facts.")
    public var suggestions: [String]
    @Guide(description: "Numbers you computed rather than read from a tool result. Empty when you computed none; a computed number is not a fact.")
    public var estimates: [GeneratedEstimate]
    public init(
        answer: String = "",
        suggestions: [String] = [],
        estimates: [GeneratedEstimate] = []
    ) {
        self.answer = answer
        self.suggestions = suggestions
        self.estimates = estimates
    }
}
#endif

/// The chat generator boundary satisfied by the on-device and cloud implementations.
@MainActor
public protocol TrainingChatGenerating {
    func availability() -> NarrativeAvailability
    func reply(to question: String, history: [ChatMessage]) async throws -> ChatReply
}

/// Keyword detection that decides which plan tools a question needs.
public enum ChatIntent {
    public static func planToolNames(_ question: String) -> [String] {
        let text = question.lowercased()
        var names: Set<String> = []
        let prescriptionPhrases = [
            "prescription", "prescribed", "training today", "train today",
            "exercises scheduled", "exercises are scheduled", "scheduled exercises", "what should i be doing",
            "what should i do today", "what should i train", "what am i training",
            "what am i doing today", "today's lifts", "today's workout", "today's session",
            "session today", "workout today", "lifts today", "scheduled today",
        ]
        if prescriptionPhrases.contains(where: { text.contains($0) }) {
            names.insert("prescription")
        }
        if text.contains("programme") || text.contains("program ") || text.contains("block") {
            names.insert("programme_summary")
        }
        if text.contains("adherence") || text.contains("compliance")
            || text.contains("missed session") {
            names.insert("adherence")
        }
        if text.contains(" plan") || text.contains("plan ") {
            names.insert("prescription")
            names.insert("programme_summary")
        }
        return names.sorted()
    }

    public static func requiresPlan(_ question: String) -> Bool {
        !planToolNames(question).isEmpty
    }

    public static func planQuery(_ question: String) -> String {
        let text = question.lowercased()
        if let range = text.range(of: "\\d{4}-\\d{2}-\\d{2}", options: .regularExpression) {
            return String(text[range])
        }
        if text.contains("yesterday") { return "yesterday" }
        if text.contains("today") { return "today" }
        if let range = text.range(of: "\\d+\\s*weeks?", options: .regularExpression) {
            return String(text[range]).filter(\.isNumber)
        }
        return ""
    }
}

/// Whether every plan fact loaded, only some did, or none did.
public enum ChatPlanFactsStatus: String, Sendable {
    case success
    case partial
    case failure
}

/// The loaded plan facts plus the names that are missing and why each one failed.
public struct ChatPlanFactsResult: Sendable {
    public let status: ChatPlanFactsStatus
    public let context: String?
    public let missing: [String]
    public let failures: [String: CapabilityFailure]

    public init(
        status: ChatPlanFactsStatus,
        context: String?,
        missing: [String],
        failures: [String: CapabilityFailure]
    ) {
        self.status = status
        self.context = context
        self.missing = missing
        self.failures = failures
    }
}

/// Maps the recorded failures of one plan load to the error the athlete sees.
public enum ChatPlanFailure {
    public static func error(for result: ChatPlanFactsResult) -> ChatError {
        let failures = Array(result.failures.values)
        if failures.contains(.unauthorized) {
            return .unavailable("Your training data could not be accessed. Check the pairing.")
        }
        if failures.contains(where: { $0 == .unavailable || $0 == .server }) {
            return .failed("Your training data is temporarily unavailable. Try again.")
        }
        if !failures.isEmpty, failures.allSatisfy({ $0 == .notFound }) {
            return .failed("No plan data was found for that request.")
        }
        if failures.contains(.invalidIdentifier) {
            return .failed("That plan request was not valid.")
        }
        return .failed("Plan data could not be loaded.")
    }
}

/// Loads the plan facts a question asked for, recording their envelopes and outputs.
public enum ChatPlanFacts {
    public static func load(
        question: String,
        names: [String],
        facts: any ChatFactsProviding
    ) async -> ChatPlanFactsResult {
        guard let plan = facts as? any PlanFactsProviding else {
            return ChatPlanFactsResult(
                status: .failure, context: nil, missing: names,
                failures: Dictionary(uniqueKeysWithValues: names.map { ($0, .unknown) })
            )
        }
        facts.resetRecord()
        let query = ChatIntent.planQuery(question)
        var blocks: [String] = []
        var missing: [String] = []
        var failures: [String: CapabilityFailure] = [:]

        for name in names {
            do {
                switch name {
                case "prescription":
                    blocks.append("[prescription]\n" + (try await plan.prescription(query: query)))
                case "programme_summary":
                    blocks.append("[programme]\n" + (try await plan.programmeSummary(query: query)))
                case "adherence":
                    blocks.append("[adherence]\n" + (try await plan.adherence(query: query)))
                default:
                    continue
                }
            } catch {
                missing.append(name)
                failures[name] = CapabilityFailure(error)
            }
        }

        if blocks.isEmpty {
            return ChatPlanFactsResult(
                status: .failure, context: nil, missing: names, failures: failures
            )
        }
        var context = blocks.joined(separator: "\n\n")
        if !missing.isEmpty {
            context += "\n\nUnavailable plan sections (do not make claims about them): "
                + missing.joined(separator: ", ")
        }
        return ChatPlanFactsResult(
            status: missing.isEmpty ? .success : .partial,
            context: context,
            missing: missing,
            failures: failures
        )
    }
}

/// Prompt rules shared by the chat generators: time-window numbers, grounding and length.
public enum ChatPrompt {
    /// Numbers used as a time window ("last 3 months") are not data claims. They only ground when
    /// the answer also uses them as a time window, so "3 sessions" cannot borrow "3 months".
    public static func timeNumbers(in text: String) -> Set<String> {
        let pattern = "(?<![\\w.])(\\d+(?:[.,]\\d+)?)\\s*(?:days?|weeks?|months?|years?)"
        let regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var numbers: Set<String> = []
        for match in regex.matches(in: text, range: range) {
            guard let numberRange = Range(match.range(at: 1), in: text) else { continue }
            let token = String(text[numberRange])
            numbers.insert(token)
            numbers.insert(token.replacingOccurrences(of: ",", with: ""))
            numbers.insert(token.replacingOccurrences(of: ",", with: "."))
        }
        return numbers
    }

    public static func timeNumbers(question: String, history: [ChatMessage]) -> Set<String> {
        var numbers = timeNumbers(in: question)
        for message in history where message.role == .user {
            numbers.formUnion(timeNumbers(in: message.text))
        }
        return numbers
    }

    public static func allowedNumbers(
        data: Set<String>, questionTime: Set<String>, answer: String
    ) -> Set<String> {
        data.union(questionTime.intersection(timeNumbers(in: answer)))
    }

    public static func today(now: Date = Date(), calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    public static func build(
        question: String,
        history: [ChatMessage],
        correction: String? = nil,
        maxCharacters: Int = 2_400
    ) -> String {
        var lines: [String] = ["Today: \(today())"]
        for message in history.suffix(6) {
            let prefix = message.role == .user ? "Athlete" : "Assistant"
            lines.append("\(prefix): \(String(message.text.prefix(400)))")
        }
        lines.append("Question: \(question)")
        if ChatRefusalFallback.asksAboutLongevity(question) {
            lines.append(
                "Note: this asks for recorded aerobic/longevity data, not medical advice. "
                    + "Report the recorded facts."
            )
        }
        if let correction {
            lines.append("Correction: \(correction)")
        }
        var text = lines.joined(separator: "\n")
        while text.count > maxCharacters, lines.count > 2 {
            lines.remove(at: 1)
            text = lines.joined(separator: "\n")
        }
        return text
    }
}

#if canImport(FoundationModels) && os(iOS)
/// The on-device chat generator built on the system language model; nothing leaves the device.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@MainActor
public final class FoundationChatGenerator: TrainingChatGenerating {
    private let facts: any ChatFactsProviding
    private let includePlan: Bool

    public init(facts: any ChatFactsProviding, includePlan: Bool = false) {
        self.facts = facts
        self.includePlan = includePlan
    }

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

    /// Answers one question with the on-device model, retrying once with a correction when the
    /// answer quotes numbers outside the recorded facts.
    ///
    /// - Parameters:
    ///   - question: The athlete's question.
    ///   - history: Conversation history.
    /// - Returns: The grounded reply, or the second answer with its unverified numbers listed.
    /// - Throws: `ChatError.unavailable` when the model is unavailable and `ChatError.failed` when
    ///   no attempt produces a usable answer.
    public func reply(to question: String, history: [ChatMessage]) async throws -> ChatReply {
        guard availability().isAvailable else {
            throw ChatError.unavailable(availability().reasonText)
        }
        var correction: String?
        for attempt in 0..<2 {
            let result = try await generate(
                question: question, history: history, correction: correction
            )
            switch result {
            case .grounded(let reply):
                return reply
            case .soft(let reply):
                if attempt == 0 {
                    correction = "Your previous answer used numbers that are not in the facts: "
                        + "\(reply.unverifiedNumbers.joined(separator: ", ")). Rewrite the answer "
                        + "using only numbers from the tool results, or say you cannot verify them."
                    continue
                }
                return reply
            }
        }
        throw ChatError.failed("The answer could not be generated.")
    }

    /// The outcome of one on-device answer attempt.
    private enum Attempt {
        /// An answer whose numbers are all grounded in the recorded facts.
        case grounded(ChatReply)
        /// An answer that lists the numbers not grounded in the recorded facts.
        case soft(ChatReply)
    }

    /// The plan tool selection and injected plan facts shared by every prompt attempt.
    private struct PlanContext {
        /// The advertised plan tool names; empty when plan consent is off.
        let names: [String]
        /// The plan facts injected into the prompt, when they were loaded.
        let facts: String?

        /// Whether a plan tool was selected, which shortens the replayed history and the prompt.
        var usesPlan: Bool { !names.isEmpty }
        /// Whether injected facts replace the advertised tools for this request.
        var injectsFacts: Bool { facts != nil }
    }

    /// Runs up to two on-device attempts, retrying once with an empty history after a context
    /// overflow or with the supplied correction when the previous answer was not grounded.
    ///
    /// - Parameters:
    ///   - question: The athlete's question.
    ///   - history: Conversation history.
    ///   - correction: The correction to include, or `nil` on the first attempt.
    /// - Returns: A grounded reply, or a soft reply with its unverified numbers listed.
    /// - Throws: The mapped `ChatError` when no attempt produces a usable answer.
    private func generate(
        question: String,
        history: [ChatMessage],
        correction: String?
    ) async throws -> Attempt {
        let plan = try await planContext(for: question)
        let promptHistory = plan.usesPlan ? Array(history.suffix(2)) : history
        let attempts: [[ChatMessage]] = [promptHistory, []]

        for (index, historyForPrompt) in attempts.enumerated() {
            do {
                let reply = try await answer(
                    question: question,
                    history: history,
                    historyForPrompt: historyForPrompt,
                    correction: correction,
                    plan: plan
                )
                return reply.unverifiedNumbers.isEmpty ? .grounded(reply) : .soft(reply)
            } catch let error as ChatError {
                throw error
            } catch {
                if isContextOverflow(error), index == 0 { continue }
                if isRefusal(error),
                   let fallback = await ChatRefusalFallback.reply(
                       question: question, facts: facts
                   ) {
                    return .grounded(fallback)
                }
                throw mapped(error)
            }
        }
        throw ChatError.failed(
            "The conversation is too long for the on-device model. Start a new chat."
        )
    }

    /// Resolves the plan tools and any plan facts for a question.
    ///
    /// - Parameter question: The athlete's question, used to choose the plan tools.
    /// - Returns: The plan context; `names` is empty when plan consent is off.
    /// - Throws: The plan-fact failure mapped to a `ChatError` before any request is made.
    private func planContext(for question: String) async throws -> PlanContext {
        let planNames = includePlan ? ChatIntent.planToolNames(question) : []
        let usePlan = !planNames.isEmpty
        let planResult = usePlan
            ? await ChatPlanFacts.load(question: question, names: planNames, facts: facts)
            : nil
        if let planResult, planResult.status == .failure {
            throw ChatPlanFailure.error(for: planResult)
        }
        return PlanContext(names: planNames, facts: planResult?.context)
    }

    /// Builds the prompt for one attempt, appending the injected plan facts when present.
    ///
    /// - Parameters:
    ///   - question: The athlete's question.
    ///   - history: The history replayed in this attempt.
    ///   - correction: The correction to include, or `nil`.
    ///   - plan: The resolved plan context, which selects the prompt length.
    /// - Returns: The prompt text sent to the model.
    private func prompt(
        question: String,
        history: [ChatMessage],
        correction: String?,
        plan: PlanContext
    ) -> String {
        let base = ChatPrompt.build(
            question: question,
            history: history,
            correction: correction,
            maxCharacters: plan.usesPlan ? 1_200 : 2_400
        )
        return plan.injectsFacts
            ? base + "\n\nPlan facts:\n" + (plan.facts ?? "")
            : base
    }

    /// Sends one prompt attempt to the on-device model and converts its answer into a reply.
    ///
    /// - Parameters:
    ///   - question: The athlete's question, used for grounding.
    ///   - history: Conversation history, used for grounding.
    ///   - historyForPrompt: The history replayed in the prompt for this attempt.
    ///   - correction: The correction to include, or `nil`.
    ///   - plan: The resolved plan context.
    /// - Returns: The reply, which may still list ungrounded numbers.
    /// - Throws: `ChatError` for unusable training data or answers; other model errors are rethrown
    ///   for the caller to map.
    private func answer(
        question: String,
        history: [ChatMessage],
        historyForPrompt: [ChatMessage],
        correction: String?,
        plan: PlanContext
    ) async throws -> ChatReply {
        let promptText = prompt(
            question: question,
            history: historyForPrompt,
            correction: correction,
            plan: plan
        )
        if !plan.injectsFacts { facts.resetRecord() }
        let failureLog = ToolFailureLog()
        let tools = plan.injectsFacts ? [] as [any Tool] : IntelligenceTools.make(
            provider: facts,
            failureLog: failureLog,
            includePlan: plan.usesPlan,
            includeBase: !plan.usesPlan,
            planNames: Set(plan.names)
        )
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            tools: tools,
            instructions: instructions
        )
        var options = plan.usesPlan && !plan.injectsFacts
            ? GenerationOptions(toolCallingMode: .required)
            : GenerationOptions()
        options.maximumResponseTokens = plan.usesPlan ? 900 : 600
        let response = try await session.respond(
            to: promptText, generating: ChatAnswer.self, options: options
        )
        let content = response.content
        let text = content.answer
        let suggestions = Array(content.suggestions.prefix(3)).map {
            String($0.prefix(240))
        }
        try verifyRecordedData(failureLog)
        guard text.count <= 2_500 else { throw ChatError.tooLong }
        let estimates = content.estimates.compactMap {
            $0.asEstimate(model: ModelEstimate.onDeviceName)
        }
        let ungrounded = ungroundedNumbers(
            in: text,
            question: question,
            history: history,
            envelopes: facts.recordedEnvelopes,
            estimates: estimates
        )
        return ChatReply(
            text: text,
            sources: facts.recordedSources,
            suggestions: suggestions,
            unverifiedNumbers: ungrounded,
            rawOutputs: facts.recordedOutputs,
            planCard: facts.recordedEnvelopes
                .compactMap { PlanProjection.prescriptionCard($0) }.last,
            estimates: estimates
        )
    }

    /// Fails the attempt when every tool call failed, so a silent absence of training data is not
    /// presented as an answer.
    ///
    /// - Parameter failureLog: The failures recorded by the tools for this attempt.
    /// - Throws: `ChatError.unavailable` for an authentication failure, or `ChatError.failed` when
    ///   the data was unavailable or the server failed, and no envelope was recorded.
    private func verifyRecordedData(_ failureLog: ToolFailureLog) throws {
        let envelopes = facts.recordedEnvelopes
        let failures = failureLog.failures
        if envelopes.isEmpty, failures.contains(.unauthorized) {
            throw ChatError.unavailable(
                "Your training data could not be accessed. Check the pairing."
            )
        }
        if envelopes.isEmpty,
           failures.contains(where: { $0 == .unavailable || $0 == .server }) {
            throw ChatError.failed("Your training data is temporarily unavailable. Try again.")
        }
    }

    /// Numbers in the answer that the recorded facts and labelled estimates do not ground.
    ///
    /// - Parameters:
    ///   - text: The answer being checked.
    ///   - question: The athlete's question, whose time references are allowed.
    ///   - history: Conversation history, whose time references are allowed.
    ///   - envelopes: The recorded facts for this attempt.
    ///   - estimates: The labelled estimates the model returned.
    /// - Returns: The ungrounded number strings in the order they appear.
    private func ungroundedNumbers(
        in text: String,
        question: String,
        history: [ChatMessage],
        envelopes: [IntelligenceEnvelope],
        estimates: [ModelEstimate]
    ) -> [String] {
        let questionTime = ChatPrompt.timeNumbers(question: question, history: history)
        var allowed = ChatPrompt.allowedNumbers(
            data: NarrativeContext.allowedNumbers(in: envelopes),
            questionTime: questionTime,
            answer: text
        )
        // A number the model labelled as its own estimate may be quoted in the answer.
        allowed.formUnion(ModelEstimate.groundingNumbers(estimates))
        return NarrativeValidator.numbers(in: text).filter {
            !NarrativeValidator.isGrounded($0, allowedNumbers: allowed)
        }
    }

    private var instructions: String {
        "You are a training assistant on the athlete's iPhone. Answer only from the facts the tools "
        + "return; call a tool before making a data claim. Never invent a number in the factual "
        + "answer. You may suggest changes as proposals, but put them in the suggestions field, never "
        + "in the answer: they are proposals, not facts, and they are never applied. Describing the "
        + "athlete's recorded aerobic activity, cardio minutes and VO2max is a summary of training "
        + "data, not medical advice: report the recorded numbers and do not diagnose, recommend "
        + "treatment or interpret them medically. If the tools cannot answer, say so plainly. If a "
        + "tool says it could not find something, ask the athlete to clarify; never repeat a raw "
        + "tool error. Resolve today and "
        + "yesterday relative to the Today line before calling a plan tool, never relative to the "
        + "latest data. When asked for a prescription, list every item, not just the first; the answer "
        + "may exceed 150 words in that case. Keep other answers under 150 words. When you state a "
        + "number you worked out rather than read from a tool result, say it is your estimate and also "
        + "return it in estimates with field, label, value, unit and basis; never present it as "
        + "recorded fact."
    }

    private func isContextOverflow(_ error: Error) -> Bool {
        if let generation = error as? LanguageModelError,
           case .contextSizeExceeded = generation {
            return true
        }
        let text = error.localizedDescription.lowercased()
        return text.contains("token") && (text.contains("maximum") || text.contains("context"))
    }

    private func isRefusal(_ error: Error) -> Bool {
        guard let generation = error as? LanguageModelError else { return false }
        switch generation {
        case .guardrailViolation, .refusal: return true
        default: return false
        }
    }

    private func mapped(_ error: Error) -> ChatError {
        if isContextOverflow(error) {
            return .failed("The conversation was too large for the on-device model.")
        }
        if let generation = error as? LanguageModelError {
            switch generation {
            case .unsupportedLanguageOrLocale:
                return .unavailable("The on-device model does not support this language yet.")
            case .guardrailViolation, .refusal:
                return .failed(
                    "The on-device model declined to answer. Try asking about specific recorded "
                        + "data, or switch the chat model to DeepSeek in Settings."
                )
            default:
                break
            }
        }
        return .failed(error.localizedDescription)
    }
}

#endif
