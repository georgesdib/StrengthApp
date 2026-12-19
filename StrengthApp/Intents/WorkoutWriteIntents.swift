import AppIntents
import Foundation
import StrengthCore
import StrengthIntents

private extension AppIntent {
    /// Presents the recorded-set disambiguation without sending App Intents' non-Sendable choice
    /// types across an actor boundary. The option and dialog values are created and consumed in
    /// one nonisolated helper, and only the chosen index returns to the main actor.
    nonisolated func recordedSetChoiceIndex(for labels: [String]) async throws -> Int? {
        let options = labels.map {
            IntentChoiceOption(title: LocalizedStringResource(stringLiteral: $0))
        }
        let choice = try await requestChoice(
            between: options,
            dialog: IntentDialog(stringLiteral: "Which recorded set do you mean?")
        )
        return options.firstIndex(of: choice)
    }
}

/// Resolves the active workout an intent may write to, including the durable offline path the
/// phone is allowed to record into when the server cannot be reached.
@MainActor
enum WorkoutWriteIntentSupport {
    static func activeWorkout(
        model: AppModel,
        allowDurableOfflineCapture: Bool
    ) async throws -> WorkoutDetail {
        guard model.phase == .paired else { throw IntentServiceError.notPaired }
        guard model.canWriteWorkout else {
            throw IntentServiceError.requestFailed("Workout writes are not enabled by this server.")
        }

        if allowDurableOfflineCapture, model.offlineCaptureActive {
            guard let workout = model.activeWorkout, workout.status == "in_progress" else {
                throw IntentServiceError.requestFailed("No active workout is available to record offline.")
            }
            return try workoutInCurrentPairing(workout, model: model)
        }

        let outcome = await model.refresh()
        guard outcome.succeeded else {
            // A failed refresh may be the first operation that establishes offline state.
            // Only fall back once the model explicitly confirms that state.
            if allowDurableOfflineCapture, model.isOffline {
                guard let workout = model.activeWorkout, workout.status == "in_progress" else {
                    throw IntentServiceError.requestFailed(
                        "No active workout is available to record offline."
                    )
                }
                return try workoutInCurrentPairing(workout, model: model)
            }
            throw IntentServiceError.requestFailed(outcome.message ?? "The current workout could not be refreshed.")
        }
        guard let workout = model.activeWorkout, workout.status == "in_progress" else {
            throw IntentServiceError.requestFailed("No active workout is running.")
        }
        return try workoutInCurrentPairing(workout, model: model)
    }

    static func canRateForm(
        forExerciseID exerciseID: String,
        in workout: WorkoutDetail,
        model: AppModel
    ) -> Bool {
        model.executionRows.contains { $0.exerciseId == exerciseID }
            || (workout.sets ?? []).contains { $0.exerciseId == exerciseID }
    }

    /// Validates that the workout's recorded start device belongs to the currently paired session.
    ///
    /// `ownerDeviceId` is provenance, not an ownership gate: the watch may start the session and
    /// the phone still writes to it. Server authorization and pairing checks remain authoritative.
    private static func workoutInCurrentPairing(
        _ workout: WorkoutDetail,
        model: AppModel
    ) throws -> WorkoutDetail {
        guard let ownerDeviceID = workout.ownerDeviceId,
              model.currentPairingDeviceIDs.contains(ownerDeviceID) else {
            throw IntentServiceError.requestFailed(
                "This workout is not part of the currently paired iPhone and Apple Watch. Nothing was changed."
            )
        }
        return workout
    }

    static func matchingServerSets(
        in workout: WorkoutDetail,
        exerciseId: String?,
        loadKg: Double?,
        reps: Int?,
        rir: Int?
    ) -> [WorkoutSet] {
        (workout.sets ?? []).filter { set in
            guard let setId = set.setId, setId > 0 else { return false }
            guard exerciseId == nil || set.exerciseId == exerciseId else { return false }
            guard loadKg == nil || set.loadKg == loadKg else { return false }
            guard reps == nil || set.reps == reps else { return false }
            guard rir == nil || set.rir == rir else { return false }
            return true
        }
    }

    static func setLabel(_ set: WorkoutSet, exerciseName: String? = nil) -> String {
        var parts: [String] = [exerciseName ?? set.exerciseId]
        if let index = set.setIndex { parts.append("set index \(index)") }
        if let load = set.loadKg { parts.append("\(load.formatted()) kilograms") }
        else { parts.append("load not recorded") }
        if let reps = set.reps { parts.append("\(reps) reps") }
        if let rir = set.rir { parts.append("RIR \(rir)") }
        return parts.joined(separator: ", ")
    }

    static func sameSetSnapshot(_ lhs: WorkoutSet, _ rhs: WorkoutSet) -> Bool {
        lhs.setId == rhs.setId
            && lhs.exerciseId == rhs.exerciseId
            && lhs.setIndex == rhs.setIndex
            && lhs.planItemIndex == rhs.planItemIndex
            && lhs.loadKg == rhs.loadKg
            && lhs.reps == rhs.reps
            && lhs.rir == rhs.rir
            && lhs.velocity == rhs.velocity
    }

    static func correctionRequest(
        for set: WorkoutSet,
        loadKg: Double?,
        reps: Int?,
        rir: Int?
    ) -> UpdateSetRequest? {
        guard let setId = set.setId, setId > 0 else { return nil }
        return UpdateSetRequest(
            setId: setId,
            loadKg: loadKg ?? set.loadKg,
            reps: reps ?? set.reps,
            rir: rir ?? set.rir,
            velocityMps: set.velocity
        )
    }

    static func queued(_ model: AppModel, kind: OfflineOperationKind) -> Bool {
        model.pendingOfflineOperations.contains { $0.kind == kind && $0.state == .pending }
    }
}

/// The validated performed-work values dictated for one set.
private struct LogSetInput {
    let exercise: ExerciseEntity
    let loadKg: Double
    let reps: Int
    let rir: Int
}

/// The validated log-set values, or the dialog to answer instead.
private enum LogSetInputOutcome {
    case valid(LogSetInput)
    case unanswered(String)
}

/// Records explicitly dictated performed-work values through the app's normal offline-aware path.
@AppIntent(.tool)
struct LogSetIntent: AppIntent {
    static let title: LocalizedStringResource = "Log a Workout Set"
    static let description = IntentDescription(
        "Record a set you performed in the active workout using the exercise and values you state."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise", description: "The exercise you performed, selected from your server's exercise catalogue.")
    var exercise: ExerciseEntity?

    @Parameter(title: "Load in kilograms", description: "The exact load you performed, in kilograms.")
    var loadKg: Double?

    @Parameter(title: "Repetitions", description: "The exact number of repetitions you performed.")
    var reps: Int?

    @Parameter(title: "Reps in reserve", description: "Your explicitly stated reps in reserve, from 0 to 6.")
    var rir: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Log a set of \(\.$exercise)")
    }

    /// Records the dictated set after validating and confirming it, then reports which path
    /// accepted it.
    ///
    /// - Throws: The intent service error when the workout cannot be read, and the confirmation
    ///   failure when Siri cannot complete the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let input: LogSetInput
        switch parsedInput() {
        case .valid(let value):
            input = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        // Resolve against the effective execution view, not just the frozen prescription.
        // This preserves the original slot when the performed exercise is a substitution.
        let matchingRows = model.executionRows.filter { $0.exerciseId == input.exercise.id }
        guard matchingRows.count <= 1 else {
            return IntentAnswer.text("This exercise matches more than one workout row. Open the workout and choose the row there; nothing was recorded.")
        }
        let executionRow = matchingRows.first
        let planItemIndex = executionRow?.planItemIndex
        let substitutesPlanItemIndex = executionRow?.substitutesPlanItemIndex

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: input))
        )

        let currentWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        guard currentWorkout.workoutId == workout.workoutId else {
            return IntentAnswer.text("The active workout changed before the set was recorded. Open StrengthApp and try again.")
        }
        let currentMatchingRows = model.executionRows.filter { $0.exerciseId == input.exercise.id }
        guard currentMatchingRows.count == matchingRows.count,
              currentMatchingRows.first?.planItemIndex == planItemIndex,
              currentMatchingRows.first?.substitutesPlanItemIndex == substitutesPlanItemIndex else {
            return IntentAnswer.text("The workout execution changed before the set was recorded. Open StrengthApp and try again.")
        }

        model.clearMutationError()
        let saved = await model.addSet(
            addSetRequest(
                for: input,
                planItemIndex: planItemIndex,
                substitutesPlanItemIndex: substitutesPlanItemIndex
            ),
            idempotencyKey: UUID().uuidString.lowercased()
        )
        guard saved else {
            return IntentAnswer.text(model.mutationError ?? "The set was not recorded.")
        }
        return IntentAnswer.text(outcomeText(for: input, model: model))
    }

    /// Validates the dictated exercise and performed-work values.
    ///
    /// - Returns: The parsed input, or the dialog to answer when a value is missing or out of
    ///   range.
    @MainActor
    private func parsedInput() -> LogSetInputOutcome {
        guard let exercise, let loadKg, let reps, let rir else {
            return .unanswered("State the exercise, actual load in kilograms, repetitions, and RIR. Nothing was recorded.")
        }
        guard (0...6).contains(rir) else {
            return .unanswered("RIR must be 0-6. Nothing was recorded.")
        }
        guard loadKg.isFinite, loadKg >= 0, reps >= 0 else {
            return .unanswered("Load and repetitions cannot be negative. Nothing was recorded.")
        }
        return .valid(LogSetInput(exercise: exercise, loadKg: loadKg, reps: reps, rir: rir))
    }

    /// Builds the read-back the athlete confirms before the set is recorded.
    ///
    /// - Parameter input: The validated set values.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for input: LogSetInput) -> String {
        "Record \(input.loadKg.formatted()) kilograms for \(input.reps) reps at RIR \(input.rir) on \(input.exercise.name)."
    }

    /// Builds the add-set request for the resolved execution slot.
    ///
    /// - Parameters:
    ///   - input: The validated set values.
    ///   - planItemIndex: The planned slot the set belongs to, or `nil`.
    ///   - substitutesPlanItemIndex: The substituted slot the set belongs to, or `nil`.
    /// - Returns: The request the app records through its offline-aware path.
    private func addSetRequest(
        for input: LogSetInput,
        planItemIndex: Int?,
        substitutesPlanItemIndex: Int?
    ) -> AddSetRequest {
        AddSetRequest(
            exerciseId: input.exercise.id,
            loadKg: input.loadKg,
            reps: input.reps,
            rir: input.rir,
            velocityMps: nil,
            setIndex: nil,
            planItemIndex: planItemIndex,
            substitutesPlanItemIndex: substitutesPlanItemIndex
        )
    }

    /// Formats the dialog for how the set was accepted.
    ///
    /// - Parameters:
    ///   - input: The set values that were recorded.
    ///   - model: The app model holding the resulting pending operations.
    /// - Returns: The dialog text for the recorded set.
    @MainActor
    private func outcomeText(for input: LogSetInput, model: AppModel) -> String {
        if WorkoutWriteIntentSupport.queued(model, kind: .addSet) {
            return "The set is saved on this iPhone and queued to sync. It has not yet been confirmed by the server."
        }
        return "The server recorded \(input.loadKg.formatted()) kilograms for \(input.reps) reps at RIR \(input.rir) on \(input.exercise.name)."
    }
}

/// The explicitly dictated values to apply when correcting one workout set.
@AppEntity(.generable)
struct SetCorrectionValues: TransientAppEntity, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Corrected set values")

    @Property(title: "Load", description: "The exact corrected load in kilograms, if changing the load.")
    var loadKg: Double?

    @Property(title: "Repetitions", description: "The exact corrected repetitions, if changing repetitions.")
    var reps: Int?

    @Property(title: "RIR", description: "The exact corrected RIR, if changing RIR.")
    var rir: Int?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Corrected set values")
    }

    init() {
        loadKg = nil
        reps = nil
        rir = nil
    }
}

/// The dictated parameters of one set correction.
private struct CorrectSetInput {
    let exercise: ExerciseEntity?
    let recordedLoadKg: Double?
    let recordedReps: Int?
    let recordedRir: Int?
    let values: SetCorrectionValues
}

/// The validated correction parameters, or the dialog to answer instead.
private enum CorrectSetInputOutcome {
    case valid(CorrectSetInput)
    case unanswered(String)
}

/// The recorded set a correction targets, or the dialog to answer instead.
private enum CorrectSetTarget {
    case resolved(WorkoutSet)
    case unanswered(String)
}

/// Corrects one uniquely resolved server set and preserves every field not explicitly changed.
@AppIntent(.tool)
struct CorrectSetIntent: AppIntent {
    static let title: LocalizedStringResource = "Correct a Workout Set"
    static let description = IntentDescription(
        "Correct one set in the active workout by matching it to the server-recorded set and preserving unchanged values."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise", description: "The exercise of the recorded set, if needed to identify it.")
    var exercise: ExerciseEntity?

    @Parameter(title: "Recorded load", description: "The set's current recorded load in kilograms, if needed to identify it.")
    var recordedLoadKg: Double?

    @Parameter(title: "Recorded repetitions", description: "The set's current recorded repetitions, if needed to identify it.")
    var recordedReps: Int?

    @Parameter(title: "Recorded RIR", description: "The set's current recorded RIR, if needed to identify it.")
    var recordedRir: Int?

    @Parameter(title: "Corrected values", description: "The exact values to change on this set.")
    var correctedValues: SetCorrectionValues?

    static var parameterSummary: some ParameterSummary {
        Summary("Correct a set of \(\.$exercise)")
    }

    /// Validates the dictated parameters and corrects one uniquely resolved server set.
    ///
    /// - Throws: The intent service error when the workout cannot be read, and the choice or
    ///   confirmation failure when Siri cannot complete the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let input: CorrectSetInput
        switch parsedInput() {
        case .valid(let value):
            input = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )
        let target: WorkoutSet
        switch try await resolvedTarget(in: workout, matching: input) {
        case .resolved(let set):
            target = set
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }
        guard let setId = target.setId, setId > 0 else {
            return IntentAnswer.text("That set does not have a server-issued identity. Nothing was changed.")
        }

        guard let correction = WorkoutWriteIntentSupport.correctionRequest(
            for: target,
            loadKg: input.values.loadKg,
            reps: input.values.reps,
            rir: input.values.rir
        ) else {
            return IntentAnswer.text("That set does not have a server-issued identity. Nothing was changed.")
        }
        try await requestConfirmation(
            dialog: IntentDialog(
                stringLiteral: confirmationText(for: target, correction: correction, exercise: input.exercise)
            )
        )

        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )
        guard latestWorkout.workoutId == workout.workoutId,
              let latestSet = latestWorkout.sets?.first(where: { $0.setId == setId }),
              WorkoutWriteIntentSupport.sameSetSnapshot(target, latestSet) else {
            return IntentAnswer.text("The recorded set changed before the correction was sent. Refresh in StrengthApp and try again.")
        }

        model.clearMutationError()
        let saved = await model.updateSet(
            workoutId: latestWorkout.workoutId,
            body: correction,
            idempotencyKey: UUID().uuidString.lowercased()
        )
        guard saved else {
            return IntentAnswer.text(model.mutationError ?? "The correction was not saved.")
        }
        return IntentAnswer.text(
            outcomeText(for: setId, exercise: input.exercise, model: model)
        )
    }

    /// Validates the dictated correction parameters.
    ///
    /// - Returns: The parsed input, or the dialog to answer when a required value is missing or
    ///   invalid.
    @MainActor
    private func parsedInput() -> CorrectSetInputOutcome {
        guard let correctedValues,
              correctedValues.loadKg != nil || correctedValues.reps != nil || correctedValues.rir != nil else {
            return .unanswered("State at least one exact corrected value. Nothing was changed.")
        }
        if let correctedLoadKg = correctedValues.loadKg, !correctedLoadKg.isFinite {
            return .unanswered("The corrected load is not a valid finite number. Nothing was changed.")
        }
        return .valid(
            CorrectSetInput(
                exercise: exercise,
                recordedLoadKg: recordedLoadKg,
                recordedReps: recordedReps,
                recordedRir: recordedRir,
                values: correctedValues
            )
        )
    }

    /// Resolves the single recorded set the correction targets.
    ///
    /// - Parameters:
    ///   - workout: The freshly refreshed active workout.
    ///   - input: The validated correction parameters.
    /// - Returns: The matching set, or the dialog to answer when it cannot be resolved uniquely.
    @MainActor
    private func resolvedTarget(
        in workout: WorkoutDetail,
        matching input: CorrectSetInput
    ) async throws -> CorrectSetTarget {
        let candidates = WorkoutWriteIntentSupport.matchingServerSets(
            in: workout,
            exerciseId: input.exercise?.id,
            loadKg: input.recordedLoadKg,
            reps: input.recordedReps,
            rir: input.recordedRir
        )
        guard !candidates.isEmpty else {
            return .unanswered("I couldn't match that to a server-recorded set in the active workout. Nothing was changed.")
        }
        guard candidates.count > 1 else {
            return .resolved(candidates[0])
        }
        let labels = candidates.map {
            WorkoutWriteIntentSupport.setLabel($0, exerciseName: input.exercise?.name)
        }
        guard Set(labels).count == labels.count else {
            return .unanswered("Several recorded sets are indistinguishable by the available details. Open StrengthApp and select the set; nothing was changed.")
        }
        guard let index = try await recordedSetChoiceIndex(for: labels) else {
            return .unanswered("No set was selected. Nothing was changed.")
        }
        return .resolved(candidates[index])
    }

    /// Builds the read-back the athlete confirms before the correction is sent.
    ///
    /// - Parameters:
    ///   - target: The recorded set being corrected.
    ///   - correction: The request whose resulting values are read back.
    ///   - exercise: The dictated exercise, used to label the set.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(
        for target: WorkoutSet,
        correction: UpdateSetRequest,
        exercise: ExerciseEntity?
    ) -> String {
        let proposedLoad = correction.loadKg
        let proposedReps = correction.reps
        let proposedRir = correction.rir
        return "Set \(WorkoutWriteIntentSupport.setLabel(target, exerciseName: exercise?.name)). Change it to \(proposedLoad?.formatted() ?? "load not recorded") kilograms, \(proposedReps.map { String($0) } ?? "repetitions not recorded") reps, RIR \(proposedRir.map { String($0) } ?? "not recorded")?"
    }

    /// Formats the dialog for the correction the server accepted.
    ///
    /// - Parameters:
    ///   - setId: The server-issued set identifier that was corrected.
    ///   - exercise: The dictated exercise, used to label the set.
    ///   - model: The app model holding the updated workout.
    /// - Returns: The dialog text describing the corrected set.
    @MainActor
    private func outcomeText(
        for setId: Int,
        exercise: ExerciseEntity?,
        model: AppModel
    ) -> String {
        guard let corrected = model.activeWorkout?.sets?.first(where: { $0.setId == setId }) else {
            return "The correction was accepted. Open StrengthApp to verify the updated set."
        }
        return "Corrected the recorded set: \(WorkoutWriteIntentSupport.setLabel(corrected, exerciseName: exercise?.name))."
    }
}

/// The server-recorded set a removal targets, or the dialog to answer instead.
private enum RemoveSetTarget {
    case resolved(WorkoutSet)
    case unanswered(String)
}

/// Removes only a server-issued set selected from the fresh active-workout response.
@AppIntent(.tool)
struct RemoveSetIntent: AppIntent {
    static let title: LocalizedStringResource = "Remove a Workout Set"
    static let description = IntentDescription(
        "Select and confirm one server-recorded set to remove from the active workout."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise", description: "The exercise of the recorded set, if needed to identify it.")
    var exercise: ExerciseEntity?

    @Parameter(title: "Recorded load", description: "The set's recorded load in kilograms, if needed to identify it.")
    var recordedLoadKg: Double?

    @Parameter(title: "Recorded repetitions", description: "The set's recorded repetitions, if needed to identify it.")
    var recordedReps: Int?

    @Parameter(title: "Recorded RIR", description: "The set's recorded RIR, if needed to identify it.")
    var recordedRir: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Remove a set of \(\.$exercise)")
    }

    /// Resolves and confirms one recorded set, removes it, and reports the server result.
    ///
    /// - Throws: The intent service error when the workout cannot be read, the choice failure when
    ///   Siri cannot complete the selection, and the confirmation failure when Siri cannot complete
    ///   the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )
        let target: WorkoutSet
        switch try await resolvedTarget(in: workout) {
        case .resolved(let set):
            target = set
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }
        guard let setId = target.setId, setId > 0 else {
            return IntentAnswer.text("That set does not have a server-issued identity. Nothing was removed.")
        }

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: target))
        )
        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: false
        )
        guard latestWorkout.workoutId == workout.workoutId,
              let latestSet = latestWorkout.sets?.first(where: { $0.setId == setId }),
              WorkoutWriteIntentSupport.sameSetSnapshot(target, latestSet) else {
            return IntentAnswer.text("The recorded set changed before removal. Refresh in StrengthApp and try again.")
        }

        model.clearMutationError()
        let saved = await model.removeSet(
            workoutId: latestWorkout.workoutId,
            setId: setId,
            idempotencyKey: UUID().uuidString.lowercased()
        )
        guard saved else {
            return IntentAnswer.text(model.mutationError ?? "The set was not removed.")
        }
        return IntentAnswer.text("The server removed the selected set from the active workout.")
    }

    /// Resolves the single server-recorded set the removal targets.
    ///
    /// - Parameter workout: The freshly refreshed active workout.
    /// - Returns: The matching set, or the dialog to answer when it cannot be identified
    ///   uniquely.
    /// - Throws: The choice failure when Siri cannot complete the selection.
    @MainActor
    private func resolvedTarget(in workout: WorkoutDetail) async throws -> RemoveSetTarget {
        let candidates = WorkoutWriteIntentSupport.matchingServerSets(
            in: workout,
            exerciseId: exercise?.id,
            loadKg: recordedLoadKg,
            reps: recordedReps,
            rir: recordedRir
        )
        guard !candidates.isEmpty else {
            return .unanswered("I couldn't match that to a server-recorded set in the active workout. Nothing was removed.")
        }
        guard candidates.count > 1 else {
            return .resolved(candidates[0])
        }
        let labels = candidates.map {
            WorkoutWriteIntentSupport.setLabel($0, exerciseName: exercise?.name)
        }
        guard Set(labels).count == labels.count else {
            return .unanswered("Several recorded sets are indistinguishable by the available details. Open StrengthApp and select the set; nothing was removed.")
        }
        guard let index = try await recordedSetChoiceIndex(for: labels) else {
            return .unanswered("No set was selected. Nothing was removed.")
        }
        return .resolved(candidates[index])
    }

    /// Builds the read-back the athlete confirms before the set is removed.
    ///
    /// - Parameter target: The recorded set being removed.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for target: WorkoutSet) -> String {
        "Remove \(WorkoutWriteIntentSupport.setLabel(target, exerciseName: exercise?.name)) from the active workout?"
    }
}

/// Records a dictated 1–5 form rating for a lift present in the active workout.
@AppIntent(.tool)
struct RecordFormIntent: AppIntent {
    static let title: LocalizedStringResource = "Rate Exercise Form"
    static let description = IntentDescription(
        "Record your explicitly stated form rating for an exercise in the active workout."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise", description: "The exercise in the active workout whose form you are rating.")
    var exercise: ExerciseEntity?

    @Parameter(title: "Rating", description: "Your form rating from 1 to 5.", inclusiveRange: (lowerBound: 1, upperBound: 5))
    var rating: Int?

    @Parameter(title: "Note", description: "Optional note, only if you dictated the exact note.")
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Rate form on \(\.$exercise)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard let exercise, let rating, (1...5).contains(rating) else {
            return IntentAnswer.text("State an exercise in the active workout and a form rating from 1 to 5. Nothing was recorded.")
        }
        let dictatedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactNote = dictatedNote?.isEmpty == false ? dictatedNote : nil
        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let belongsToWorkout = WorkoutWriteIntentSupport.canRateForm(
            forExerciseID: exercise.id,
            in: workout,
            model: model
        )
        guard belongsToWorkout else {
            return IntentAnswer.text("That exercise is not in the active workout. Nothing was recorded.")
        }

        var readBack = "Record a form rating of \(rating) out of 5 for \(exercise.name)."
        if let exactNote { readBack += " Note: \(exactNote)" }
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: readBack))

        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let stillBelongs = WorkoutWriteIntentSupport.canRateForm(
            forExerciseID: exercise.id,
            in: latestWorkout,
            model: model
        )
        guard latestWorkout.workoutId == workout.workoutId, stillBelongs else {
            return IntentAnswer.text("The active workout or its exercises changed before the rating was recorded. Open StrengthApp and try again.")
        }

        model.clearMutationError()
        let saved = await model.rateForm(
            FormRatingRequest(exerciseId: exercise.id, rating: rating, note: exactNote),
            idempotencyKey: UUID().uuidString.lowercased()
        )
        guard saved else {
            return IntentAnswer.text(model.mutationError ?? "The form rating was not recorded.")
        }
        if WorkoutWriteIntentSupport.queued(model, kind: .rateForm) {
            return IntentAnswer.text("The form rating is saved on this iPhone and queued to sync. It has not yet been confirmed by the server.")
        }
        if let result = model.activeWorkout?.formRating(for: exercise.id) {
            let suffix = result.note.map { " Note: \($0)" } ?? ""
            return IntentAnswer.text("The server recorded a form rating of \(result.rating) out of 5 for \(exercise.name).\(suffix)")
        }
        return IntentAnswer.text("The server saved the form rating for \(exercise.name).")
    }
}

/// The validated values dictated for finishing the active workout.
private struct FinishWorkoutInput {
    let sessionRpe: Double?
    let notRecorded: Bool
    let durationMin: Double?
    let productivity: Int?
    let note: String?
}

/// The validated finish values, or the dialog to answer instead.
private enum FinishWorkoutInputOutcome {
    case valid(FinishWorkoutInput)
    case unanswered(String)
}

/// Completes an active workout only after reading the proposed completion back and confirming it.
@AppIntent(.tool)
struct FinishWorkoutIntent: AppIntent {
    static let title: LocalizedStringResource = "Finish Workout"
    static let description = IntentDescription(
        "Finish the active workout after confirming the session RPE or explicitly marking it not recorded."
    )
    static let openAppWhenRun = true

    @Parameter(
        title: "Session RPE",
        description: "Your explicitly stated session RPE from 1 to 10, if recorded.",
        inclusiveRange: (lowerBound: 1.0, upperBound: 10.0)
    )
    var sessionRpe: Double?

    @Parameter(
        title: "Session RPE not recorded",
        description: "Set to true only when you explicitly want to mark session RPE as not recorded."
    )
    var notRecorded: Bool?

    @Parameter(
        title: "Duration in minutes",
        description: "Optional duration in minutes, only when you explicitly state it."
    )
    var durationMin: Double?

    @Parameter(
        title: "Productivity rating",
        description: "Optional productivity rating from 1 to 5, only when you explicitly state it.",
        inclusiveRange: (lowerBound: 1, upperBound: 5)
    )
    var productivity: Int?

    @Parameter(
        title: "Note",
        description: "Optional exact note, only when you dictate the note yourself."
    )
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Finish the active workout")
    }

    /// Validates and confirms the dictated finish values, then reports how completion was
    /// accepted.
    ///
    /// - Throws: The intent service error when the workout cannot be read, and the confirmation
    ///   failure when Siri cannot complete the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let input: FinishWorkoutInput
        switch parsedInput() {
        case .valid(let value):
            input = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: input))
        )

        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        guard latestWorkout.workoutId == workout.workoutId else {
            return IntentAnswer.text("The active workout changed before completion. Open StrengthApp and try again.")
        }

        model.clearMutationError()
        let outcome = await model.completeWorkoutWithOutcome(
            completionRequest(for: input),
            idempotencyKey: UUID().uuidString.lowercased()
        )
        guard let outcome else {
            return IntentAnswer.text(model.mutationError ?? "The workout was not finished.")
        }
        return IntentAnswer.text(outcomeText(for: outcome))
    }

    /// Validates the dictated session RPE, duration, productivity and note.
    ///
    /// - Returns: The parsed input, or the dialog to answer when a required value is missing or
    ///   out of range.
    @MainActor
    private func parsedInput() -> FinishWorkoutInputOutcome {
        guard (sessionRpe != nil) != (notRecorded == true) else {
            return .unanswered("Give a session RPE from 1 to 10, or explicitly mark it not recorded. Nothing was finished.")
        }
        if let sessionRpe, !sessionRpe.isFinite || !(1.0...10.0).contains(sessionRpe) {
            return .unanswered("Session RPE must be from 1 to 10. Nothing was finished.")
        }
        if let durationMin, !durationMin.isFinite || durationMin <= 0 {
            return .unanswered("A stated duration must be a positive number of minutes. Nothing was finished.")
        }
        if let productivity, !(1...5).contains(productivity) {
            return .unanswered("Productivity must be from 1 to 5. Nothing was finished.")
        }

        let dictatedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .valid(
            FinishWorkoutInput(
                sessionRpe: sessionRpe,
                notRecorded: notRecorded == true,
                durationMin: durationMin,
                productivity: productivity,
                note: dictatedNote?.isEmpty == false ? dictatedNote : nil
            )
        )
    }

    /// Builds the read-back the athlete confirms before completion is sent.
    ///
    /// - Parameter input: The validated finish values.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for input: FinishWorkoutInput) -> String {
        let rpeReadBack = input.sessionRpe.map { "session RPE \($0.formatted())" }
            ?? "session RPE explicitly marked not recorded"
        var readBack = "Finish the active workout with \(rpeReadBack)."
        if let durationMin = input.durationMin {
            readBack += " Stated duration: \(durationMin.formatted()) minutes."
        }
        if let productivity = input.productivity {
            readBack += " Productivity: \(productivity) out of 5."
        }
        if let note = input.note { readBack += " Note: \(note)" }
        return readBack
    }

    /// Builds the completion request from the validated values.
    ///
    /// - Parameter input: The validated finish values.
    /// - Returns: The request the app completes the workout with.
    private func completionRequest(for input: FinishWorkoutInput) -> CompleteWorkoutRequest {
        CompleteWorkoutRequest(
            sessionRpe: input.sessionRpe,
            notRecorded: input.notRecorded,
            durationMin: input.durationMin,
            notes: input.note,
            productivity: input.productivity
        )
    }

    /// Formats the dialog for how the completion was accepted.
    ///
    /// - Parameter outcome: The server acknowledgement or the durable offline queue result.
    /// - Returns: The dialog text for that outcome.
    private func outcomeText(for outcome: WorkoutCompletionOutcome) -> String {
        switch outcome {
        case .durablyQueued:
            return "The finish is saved on this iPhone and queued to sync. The server has not yet confirmed completion."
        }
    }
}
