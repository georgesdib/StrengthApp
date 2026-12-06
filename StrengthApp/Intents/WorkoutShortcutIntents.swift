import AppIntents
import Foundation
import StrengthCore
import StrengthIntents

/// The phone's intents run in this process; RootView registers the live model here.
@MainActor
enum PhoneIntentBridge {
    static weak var model: AppModel?
}

/// Starts the plan the app already requested and takes the owner to that active workout; it never
/// plans or prescribes anything itself.
@AppIntent(.tool)
struct StartWorkoutShortcutIntent: AppIntent {
    static var title: LocalizedStringResource = "Start Workout"
    static var description = IntentDescription(
        "Start the workout your iPhone has already requested, and open it so you can log sets."
    )
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard model.phase == .paired else {
            return IntentAnswer.text("Pair this iPhone with your server first.")
        }
        let refreshed = await model.refresh()
        guard refreshed.succeeded else {
            return IntentAnswer.text(refreshed.message ?? "The current workout state could not be refreshed.")
        }
        await model.reconcilePlanState()

        let active = model.activeWorkout ?? model.today?.activeWorkout
        let issued: IssuedPlanResponse
        switch model.prescriptionState {
        case .issued(let plan):
            issued = plan
        case .generating(let progress):
            return IntentAnswer.text("The workout plan is still \(progress.status). Wait for it to finish before starting.")
        case .failed(let message):
            return IntentAnswer.text(message)
        case .noSessionAvailable(let info):
            return IntentAnswer.text(info.message)
        case .readinessRequired, .illnessDecisionRequired, .confirmationRequired:
            return IntentAnswer.text("The workout is not ready to start. Resolve the request in StrengthApp first.")
        case .idle:
            if active != nil {
                model.requestOpenActiveWorkout()
                return IntentAnswer.text("A workout is already running. Opened the active workout.")
            }
            return IntentAnswer.text("No workout is ready. Request one in StrengthApp, then try again.")
        }

        if let active, let executionID = issued.executionID, active.workoutId == executionID {
            model.requestOpenActiveWorkout()
            return IntentAnswer.text("That workout is already running. Opened it in StrengthApp.")
        }
        if active != nil, issued.executionID == nil {
            return IntentAnswer.text("I can't verify whether the ready plan is the running workout. Open StrengthApp to check before starting.")
        }

        let previousWorkoutId = active?.workoutId
        model.clearMutationError()
        let started = await model.startWorkout(idempotencyKey: UUID().uuidString)
        if started {
            model.requestOpenActiveWorkout()
            if WorkoutWriteIntentSupport.queued(model, kind: .start) {
                return IntentAnswer.text("The workout start is saved on this iPhone and queued to sync. It has not yet been confirmed by the server.")
            }
            if let previousWorkoutId, let startedWorkoutId = issued.executionID {
                return IntentAnswer.text(
                    "Started session \(startedWorkoutId) alongside existing session \(previousWorkoutId); the existing session was not replaced."
                )
            }
            if previousWorkoutId != nil {
                return IntentAnswer.text("Started the ready workout alongside the existing session; the existing session was not replaced, but its new session identity could not be confirmed.")
            }
            return IntentAnswer.text("Workout started.")
        }
        return IntentAnswer.text(model.mutationError ?? "The workout could not be started.")
    }
}

/// "Finish a workout" from the Shortcuts app. Like the Action button on the watch, it does not
/// finish anything: it opens the running workout, where sRPE is entered and Finish is pressed.
@AppIntent(.tool)
struct FinishWorkoutShortcutIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Workout to Finish"
    static var description = IntentDescription(
        "Open the running workout to enter sRPE and finish it in StrengthApp. This action does not finish the workout."
    )
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard model.activeWorkout != nil || model.today?.activeWorkout != nil else {
            return IntentAnswer.text("No workout is running.")
        }
        model.requestOpenActiveWorkout()
        return IntentAnswer.text("Finish the workout here.")
    }
}
