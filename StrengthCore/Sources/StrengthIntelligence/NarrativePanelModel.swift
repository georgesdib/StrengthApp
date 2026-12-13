import Combine
import Foundation
import StrengthCore

/// Drives one explanation panel: load it, render it, or show why it could not be produced.
@MainActor
public final class NarrativePanelModel: ObservableObject {
    /// The panel's render state.
    public enum Phase: Equatable {
        case idle
        case loading
        case result(GeneratedNarrative)
        case message(String)

        public static func == (lhs: Phase, rhs: Phase) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.loading, .loading): return true
            case (.result(let a), .result(let b)):
                return a.headline == b.headline && a.observations == b.observations
            case (.message(let a), .message(let b)): return a == b
            default: return false
            }
        }
    }

    public private(set) var context: NarrativeContext
    private let generator: any NarrativeGenerating
    public var generatorAvailability: NarrativeAvailability { generator.availability() }
    @Published public private(set) var phase: Phase = .idle
    /// Labelled model estimates for this explanation; display-only.
    public private(set) var estimates: [ModelEstimate] = []
    /// Prose numbers that are in neither the facts nor the estimates.
    public private(set) var unverifiedNumbers: [String] = []

    public init(context: NarrativeContext, generator: any NarrativeGenerating) {
        self.context = context
        self.generator = generator
    }

    public func generate() async {
        phase = .loading
        estimates = []
        unverifiedNumbers = []
        do {
            let narrative = try await generator.generate(context)
            estimates = narrative.estimates.compactMap {
                $0.asEstimate(model: ModelEstimate.onDeviceName)
            }
            unverifiedNumbers = NarrativeValidator.ungrounded(in: narrative, context: context)
            phase = .result(narrative)
        } catch {
            phase = .message(
                (error as? LocalizedError)?.errorDescription
                    ?? "The explanation could not be generated."
            )
        }
    }
}
