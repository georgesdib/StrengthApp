import Combine
import Foundation
import StrengthCore

/// The state of the "Critique Workout" sheet: one model call per opening, a labelled failure when
/// the configured model is unavailable, and an explicit retry.
@MainActor
final class WorkoutCritiqueModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case ready(WorkoutCritique)
        case unavailable(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    let modelLabel: String
    let sendsFactsOffDevice: Bool

    private let generator: any WorkoutCritiqueGenerating
    private let facts: @MainActor () async throws -> WorkoutCritiqueFacts
    private var started = false

    init(
        generator: any WorkoutCritiqueGenerating,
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

    func refresh() async {
        await load()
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
            let loadedFacts = try await facts()
            let critique = try await generator.generate(facts: loadedFacts)
            phase = .ready(critique)
        } catch {
            phase = .failed(
                (error as? LocalizedError)?.errorDescription
                    ?? "The critique could not be written."
            )
        }
    }
}
