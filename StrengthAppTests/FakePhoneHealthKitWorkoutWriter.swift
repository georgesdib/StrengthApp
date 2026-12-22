import Foundation
import StrengthCore
@testable import StrengthApp

@MainActor
final class FakePhoneHealthKitWorkoutWriter: PhoneHealthKitWorkoutWriting {
    struct Save: Equatable {
        let workoutID: String
        let externalUUID: String
        let startedAt: Date
        let endedAt: Date
        var pauseIntervals: [PauseInterval] = []
    }

    private(set) var saves: [Save] = []
    /// The result the app would see; tests override it to exercise the failure notice.
    var result: PhoneHealthKitWorkoutSave = .saved

    func save(
        workoutID: String,
        externalUUID: String,
        startedAt: Date,
        endedAt: Date,
        pauseIntervals: [PauseInterval]
    ) async -> PhoneHealthKitWorkoutSave {
        saves.append(Save(
            workoutID: workoutID,
            externalUUID: externalUUID,
            startedAt: startedAt,
            endedAt: endedAt,
            pauseIntervals: pauseIntervals
        ))
        return result
    }
}
