import Foundation
import StrengthCore
import StrengthIntelligence

/// Builds the substitution chooser from the app's Chat model choice and saved DeepSeek key.
///
/// This sits outside `AppModel` so the substitution picker reads the existing model choice and
/// key presence without adding to the facade's structural budget. The exercise list is already
/// on the phone, so building the chooser never needs the server.
@MainActor
enum ExerciseChooserFactory {
    /// The chooser for the current Chat model choice.
    static func chooser(for modelChoice: ChatModelChoice) -> any ExerciseChoosing {
        switch modelChoice {
        case .deepSeek:
            let key = (try? KeychainDeepSeekKeyStore().load()) ?? nil
            return DeepSeekExerciseChooser(
                api: DeepSeekClient(apiKey: key, timeout: 30),
                keyPresent: key?.isEmpty == false
            )
        case .onDevice:
            return FoundationExerciseChooser()
        }
    }

    /// Whether the chooser runs now, with the athlete-facing reason when it cannot.
    static func availability(
        for modelChoice: ChatModelChoice,
        deepSeekKeyPresent: Bool
    ) -> NarrativeAvailability {
        switch modelChoice {
        case .deepSeek:
            return deepSeekKeyPresent
                ? .available
                : .unavailable("Add a DeepSeek API key in Settings to use this model.")
        case .onDevice:
            return FoundationExerciseChooser().availability()
        }
    }

    /// The athlete-facing name of the model the substitution picker will use.
    static func label(for modelChoice: ChatModelChoice) -> String {
        modelChoice == .deepSeek ? "DeepSeek" : "On this iPhone"
    }

    /// Whether the substitution picker sends the request and the exercise list off the device.
    static func sendsOffDevice(for modelChoice: ChatModelChoice) -> Bool {
        modelChoice == .deepSeek
    }
}
