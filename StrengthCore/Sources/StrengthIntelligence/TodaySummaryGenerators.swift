import Foundation
import StrengthCore
#if canImport(FoundationModels) && os(iOS)
import FoundationModels
#endif

#if canImport(FoundationModels) && os(iOS)
/// The on-device shape of the Today card.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
@Generable
public struct GeneratedTodaySummary {
    @Guide(description: "An analysis in plain language of what the facts mean for today: what is going well, what is limiting training, and what it means for the session. Do not list raw numbers or canonical exercise ids; translate ids such as barbell_bench_press to ordinary names and mention a lift only when it explains the point. Mention only the numbers that matter.")
    public var overview: String

    @Guide(description: "As much as the nudge needs, telling the athlete what to do better: include medical advice, program recommendations, and a direct push to do more (unless it's unsafe to do so). Use the coaching cue when one is provided.")
    public var encouragement: String

    @Guide(description: "Numbers you worked out rather than read from the facts. Empty when you computed none.")
    public var estimates: [GeneratedEstimate]

    public init(
        overview: String,
        encouragement: String,
        estimates: [GeneratedEstimate] = []
    ) {
        self.overview = overview
        self.encouragement = encouragement
        self.estimates = estimates
    }
}

/// The on-device today-summary generator built on the system language model.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct FoundationTodaySummaryGenerator: TodaySummaryGenerating {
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

    public func generate(facts: TodaySummaryFacts) async throws -> TodaySummary {
        guard availability().isAvailable else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: TodaySummaryPrompt.instructions
        )
        let response = try await session.respond(
            to: TodaySummaryPrompt.message(for: facts),
            generating: GeneratedTodaySummary.self
        )
        let content = response.content
        return TodaySummary(
            overview: content.overview.trimmingCharacters(in: .whitespacesAndNewlines),
            encouragement: content.encouragement.trimmingCharacters(in: .whitespacesAndNewlines),
            model: .onDevice,
            estimates: content.estimates.compactMap {
                $0.asEstimate(model: ModelEstimate.onDeviceName)
            }
        )
    }
}
#else
/// The today-summary generator used when the system language model is unavailable at compile time.
public struct FoundationTodaySummaryGenerator: TodaySummaryGenerating {
    public init() {}

    public func availability() -> NarrativeAvailability {
        .unavailable("The on-device model needs iOS 27.")
    }

    public func generate(facts: TodaySummaryFacts) async throws -> TodaySummary {
        throw NarrativeError.unavailable("The on-device model is not available.")
    }
}
#endif

/// The external option. It uses the same facts as the on-device path and no tools: a summary needs
/// no retrieval, and a narrower request is a smaller disclosure.
public struct DeepSeekTodaySummaryGenerator: TodaySummaryGenerating {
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

    public func generate(facts: TodaySummaryFacts) async throws -> TodaySummary {
        guard keyPresent else {
            throw NarrativeError.unavailable(availability().reasonText)
        }
        let messages = [
            DeepSeekMessage(
                role: "system",
                content: TodaySummaryPrompt.instructions
                    + " Return a JSON object with keys overview (string), encouragement (string)"
                    + " and estimates (array, empty when you computed no number)."
            ),
            DeepSeekMessage(
                role: "user",
                content: TodaySummaryPrompt.message(for: facts, tokenLimit: 1_400)
            ),
        ]
        let result = try await api.complete(messages: messages, tools: [])
        guard let text = result.content else { throw DeepSeekError.badResponse }
        return try Self.parse(text)
    }

    /// The JSON summary object parsed from the model's text.
    private struct SummaryPayload: Decodable {
        let overview: String
        let encouragement: String
        let estimates: [ModelEstimateDraft]?
    }

    private static func jsonPayload(_ text: String) -> SummaryPayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"), start < end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let payload = try? JSONDecoder().decode(SummaryPayload.self, from: data),
              !payload.overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !payload.encouragement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return payload
    }

    static func parse(_ text: String) throws -> TodaySummary {
        if let payload = jsonPayload(text) {
            return TodaySummary(
                overview: payload.overview.trimmingCharacters(in: .whitespacesAndNewlines),
                encouragement: payload.encouragement
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                model: .deepSeek,
                estimates: ModelEstimate.normalize(
                    payload.estimates ?? [], model: ModelEstimate.deepSeekName
                )
            )
        }
        // A provider that answers in prose still renders; the estimate block is then absent.
        var overview: String?
        var encouragement: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("overview:") {
                overview = String(line.dropFirst("overview:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("encouragement:") {
                encouragement = String(line.dropFirst("encouragement:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if let current = overview, encouragement == nil {
                overview = current + " " + line
            }
        }
        guard let overview, let encouragement,
              !overview.isEmpty, !encouragement.isEmpty else {
            throw DeepSeekError.badResponse
        }
        return TodaySummary(overview: overview, encouragement: encouragement, model: .deepSeek)
    }
}
