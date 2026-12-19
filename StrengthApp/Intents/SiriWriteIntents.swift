import AppIntents
import Foundation
import StrengthCore
import StrengthIntents

/// The session type an athlete can request, mapped to the value the server accepts.
enum SiriPlanSessionType: String, AppEnum {
    case automatic
    case squat
    case hinge
    case benchAndSquat
    case benchAndHinge
    case accessory

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Session type")
    static let caseDisplayRepresentations: [SiriPlanSessionType: DisplayRepresentation] = [
        .automatic: "Auto (server decides)",
        .squat: "Squat",
        .hinge: "Hinge",
        .benchAndSquat: "Bench and squat",
        .benchAndHinge: "Bench and hinge",
        .accessory: "Accessory",
    ]

    var planValue: String {
        switch self {
        case .automatic: "auto"
        case .squat: "squat"
        case .hinge: "hinge"
        case .benchAndSquat: "bench_squat"
        case .benchAndHinge: "bench_hinge"
        case .accessory: "accessory"
        }
    }
}

/// The main-lift top-set structure an athlete can request, or the server's default.
enum SiriTopSetStructure: String, AppEnum {
    case serverDefault
    case preferred
    case required
    case straightSets

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Main-lift structure")
    static let caseDisplayRepresentations: [SiriTopSetStructure: DisplayRepresentation] = [
        .serverDefault: "Server default",
        .preferred: "Prefer top set and back-off",
        .required: "Require top set and back-off",
        .straightSets: "Straight sets",
    ]

    var planValue: PrescriptionTopSetIntent? {
        switch self {
        case .serverDefault: nil
        case .preferred: .preferred
        case .required: .required
        case .straightSets: .off
        }
    }
}

/// The answer the athlete can give to the server's scheduled-deload question.
enum SiriDeloadChoice: String, AppEnum {
    case accept
    case deferDecision = "defer"
    case dismiss

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Scheduled deload decision")
    static let caseDisplayRepresentations: [SiriDeloadChoice: DisplayRepresentation] = [
        .accept: "Accept",
        .deferDecision: "Defer one prescription",
        .dismiss: "Dismiss for this block",
    ]
}

/// A plan-settings request Siri refused to send: nothing changed, or a minimum-session target the
/// server would reject.
enum SiriPlanSettingsIntentError: Error, LocalizedError, Equatable {
    case noChanges
    case invalidMinimumTarget
    case minimumTargetRequired
    case targetRequiresMinimumSession

    var errorDescription: String? {
        switch self {
        case .noChanges:
            "State at least one plan setting to change."
        case .invalidMinimumTarget:
            "A minimum-session target must be 30, 45, or 60 minutes."
        case .minimumTargetRequired:
            "Choose a 30, 45, or 60 minute target before enabling a minimum session."
        case .targetRequiresMinimumSession:
            "A minimum-session target cannot be set while minimum session is off."
        }
    }
}

/// Turns the settings Siri stated into a plan request, leaving every unstated field as it was and
/// rejecting values the server would refuse.
enum SiriPlanSettingsIntentSupport {
    static func updating(
        _ current: PlanSettings,
        sessionType: SiriPlanSessionType?,
        minimumSession: Bool?,
        minimumTargetMinutes: Int?,
        topSetStructure: SiriTopSetStructure?,
        techniqueThrottle: Bool?
    ) throws -> PlanSettings {
        guard sessionType != nil || minimumSession != nil || minimumTargetMinutes != nil
                || topSetStructure != nil || techniqueThrottle != nil else {
            throw SiriPlanSettingsIntentError.noChanges
        }

        var updated = current
        if let sessionType {
            updated.sessionType = sessionType.planValue
        }
        if let topSetStructure {
            updated.topSetIntent = topSetStructure.planValue
        }
        if let techniqueThrottle {
            updated.techniqueThrottle = techniqueThrottle
        }

        if let minimumSession {
            updated.minimumSession = minimumSession
            if !minimumSession, minimumTargetMinutes != nil {
                throw SiriPlanSettingsIntentError.targetRequiresMinimumSession
            }
            if !minimumSession {
                updated.minimumTargetMinutes = nil
            }
        }
        if let minimumTargetMinutes {
            guard [30, 45, 60].contains(minimumTargetMinutes) else {
                throw SiriPlanSettingsIntentError.invalidMinimumTarget
            }
            updated.minimumSession = true
            updated.minimumTargetMinutes = minimumTargetMinutes
        }
        if updated.minimumSession, updated.minimumTargetMinutes == nil {
            throw SiriPlanSettingsIntentError.minimumTargetRequired
        }
        return updated
    }

    static func summary(_ settings: PlanSettings) -> String {
        let structure: String
        switch settings.topSetIntent {
        case .preferred: structure = "prefer top set and back-off"
        case .required: structure = "require top set and back-off"
        case .off: structure = "straight sets"
        case nil: structure = "server-default main-lift structure"
        }
        let length = settings.minimumSession
            ? "minimum session \(settings.minimumTargetMinutes.map(String.init) ?? "target not returned") minutes"
            : "minimum session off"
        return "session type \(settings.sessionType), \(structure), technique throttle "
            + "\(settings.techniqueThrottle ? "on" : "off"), \(length)"
    }
}

extension WorkoutWriteIntentSupport {
    static func plannedRows(
        forExerciseID exerciseID: String,
        in rows: [ExecutionRow]
    ) -> [ExecutionRow] {
        rows.filter {
            $0.kind != .added && $0.exerciseId == exerciseID && $0.planItemIndex != nil
        }
    }

    static func frozenExerciseID(in workout: WorkoutDetail, planItemIndex: Int) -> String? {
        workout.plan?.items.enumerated().first { offset, item in
            (item.orderIndex ?? offset) == planItemIndex
        }?.element.exerciseId
    }
}

/// The validated scheduled-deload decision and the state it was confirmed against.
private struct ScheduledDeloadRequest {
    let decision: SiriDeloadChoice
    let eventID: String
    let expectedID: Int
    let reason: String?
    let action: String
    let settings: PlanSettings
}

/// The validated scheduled-deload decision, or the dialog to answer instead.
private enum ScheduledDeloadResolution {
    case resolved(ScheduledDeloadRequest)
    case unanswered(String)
}

/// Answers the server's scheduled-deload question by accepting, deferring, or dismissing it.
@AppIntent(.tool)
struct ScheduledDeloadIntent: AppIntent {
    static let title: LocalizedStringResource = "Decide Scheduled Deload"
    static let description = IntentDescription(
        "Accept, defer, or dismiss the scheduled deload decision requested by the server."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Decision", description: "Accept, defer one prescription, or dismiss the scheduled deload.")
    var decision: SiriDeloadChoice?

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$decision) the scheduled deload")
    }

    /// Resolves and confirms the pending scheduled-deload decision, submits it, and reports the
    /// plan state the server returned.
    ///
    /// - Throws: The intent service error when the effective plan state cannot be re-read.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let request: ScheduledDeloadRequest
        switch resolveRequest(model: model) {
        case .resolved(let value):
            request = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: request))
        )

        let refresh = await model.refresh()
        guard refresh.succeeded else {
            return IntentAnswer.text(
                refresh.message ?? "The scheduled-deload request could not be refreshed. Nothing was submitted."
            )
        }
        guard isUnchanged(request, model: model) else {
            return IntentAnswer.text("The scheduled-deload request or plan settings changed after confirmation. Nothing was submitted; review it in StrengthApp.")
        }

        model.clearMutationError()
        await model.issuePrescription(
            scheduledDeloadDecision: ScheduledDeloadDecisionRequest(
                eventId: request.eventID,
                decision: request.decision.rawValue,
                expectedDecisionId: request.expectedID
            ),
            settings: request.settings,
            idempotencyKey: UUID().uuidString.lowercased()
        )
        return IntentAnswer.text(try await outcomeText(for: request, model: model))
    }

    /// Parses and validates the dictated decision against the server's pending request.
    ///
    /// - Parameter model: The app model holding the pending prescription state.
    /// - Returns: The validated request, or the dialog to answer when there is nothing to resolve.
    @MainActor
    private func resolveRequest(model: AppModel) -> ScheduledDeloadResolution {
        guard let decision else {
            return .unanswered("Choose whether to accept, defer, or dismiss the scheduled deload. Nothing was changed.")
        }
        guard model.phase == .paired, model.canPrescribe else {
            return .unanswered("Prescription decisions are unavailable. Open StrengthApp to check the server connection.")
        }
        guard case .confirmationRequired(let details) = model.prescriptionState,
              let scheduled = details["scheduled_deload"]?.objectValue,
              details["drop"] == nil,
              let eventID = scheduled["event_id"]?.stringValue,
              let expectedID = scheduled["decision_id"]?.doubleValue.flatMap({
                  $0.rounded() == $0 ? Int(exactly: $0) : nil
              }) else {
            model.selectedTab = .today
            return .unanswered("There is no current scheduled-deload decision to resolve. Open StrengthApp and request the plan there.")
        }
        let action = decision == .deferDecision ? "defer for one prescription" : decision.rawValue
        return .resolved(
            ScheduledDeloadRequest(
                decision: decision,
                eventID: eventID,
                expectedID: expectedID,
                reason: scheduled["reason"]?.stringValue,
                action: action,
                settings: model.planSettings
            )
        )
    }

    /// Builds the read-back the athlete confirms before the decision is submitted.
    ///
    /// - Parameter request: The validated decision.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for request: ScheduledDeloadRequest) -> String {
        let action = request.action
        let confirmedSettings = request.settings
        var readBack = "The server requested a scheduled deload decision. "
        if let reason = request.reason, !reason.isEmpty { readBack += "\(reason) " }
        readBack += "You asked to \(action). The plan settings are "
            + "\(SiriPlanSettingsIntentSupport.summary(confirmedSettings)). Confirm this decision and plan request."
        return readBack
    }

    /// Checks that the refreshed request and plan settings still match what the athlete confirmed.
    ///
    /// - Parameters:
    ///   - request: The decision that was confirmed.
    ///   - model: The app model holding the refreshed prescription state.
    /// - Returns: Whether the request can still be submitted unchanged.
    @MainActor
    private func isUnchanged(_ request: ScheduledDeloadRequest, model: AppModel) -> Bool {
        guard case .confirmationRequired(let refreshedDetails) = model.prescriptionState,
              let refreshedScheduled = refreshedDetails["scheduled_deload"]?.objectValue,
              refreshedScheduled["event_id"]?.stringValue == request.eventID,
              refreshedScheduled["decision_id"]?.doubleValue == Double(request.expectedID),
              refreshedDetails["drop"] == nil,
              model.planSettings == request.settings else {
            return false
        }
        return true
    }

    /// Formats the dialog for the plan state the server reported after the decision.
    ///
    /// - Parameters:
    ///   - request: The decision that was submitted.
    ///   - model: The app model holding the resulting prescription state.
    /// - Returns: The dialog text for that state.
    /// - Throws: The intent service error when the effective plan state cannot be read.
    @MainActor
    private func outcomeText(
        for request: ScheduledDeloadRequest,
        model: AppModel
    ) async throws -> String {
        switch model.prescriptionState {
        case .failed(let message):
            return message
        case .noSessionAvailable(let info):
            return info.message
        case .illnessDecisionRequired:
            return "The server requires an illness decision before issuing this plan. Open StrengthApp."
        case .confirmationRequired:
            return model.mutationError ?? "The server requires another decision. Open StrengthApp and review it."
        case .idle:
            return model.mutationError ?? "The server did not confirm the scheduled-deload decision."
        case .generating, .issued:
            guard let state = try await model.readPlanStateForIntent(),
                  ["queued", "building", "ready"].contains(state.status),
                  let settings = state.settings else {
                return "The request or its effective settings could not be verified from the server. Open StrengthApp to check."
            }
            let action = request.action
            let status = state.status
            return "The server accepted your \(action) decision. Plan status: \(status). Effective settings: \(SiriPlanSettingsIntentSupport.summary(settings))."
        }
    }
}

/// Requests a workout using only the settings the athlete stated, then reports the settings the
/// server read back as effective.
@AppIntent(.tool)
struct PlanSettingsIntent: AppIntent {
    static let title: LocalizedStringResource = "Request Workout Settings"
    static let description = IntentDescription(
        "Request a workout using only the settings you state, then report the effective settings read back from the server."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Session type", description: "The requested session type.")
    var sessionType: SiriPlanSessionType?

    @Parameter(title: "Minimum session", description: "Whether a minimum session is allowed.")
    var minimumSession: Bool?

    @Parameter(title: "Minimum target minutes", description: "A minimum-session target of 30, 45, or 60 minutes.")
    var minimumTargetMinutes: Int?

    @Parameter(title: "Main-lift structure", description: "The requested top-set and back-off structure, or the server default.")
    var topSetStructure: SiriTopSetStructure?

    @Parameter(title: "Technique throttle", description: "Whether to request the technique throttle for main work.")
    var techniqueThrottle: Bool?

    static var parameterSummary: some ParameterSummary {
        Summary("Request a workout with the settings I stated")
    }

    /// Requests a workout with the dictated settings and reports the effective settings the server
    /// returned.
    ///
    /// - Throws: Nothing; read and request failures are answered as dialog text.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        if let message = await preflightAnswer(model: model) {
            return IntentAnswer.text(message)
        }
        do {
            guard let state = try await model.readPlanStateForIntent(),
                  let current = state.settings else {
                return IntentAnswer.text("The server did not return current plan settings. Open StrengthApp to review them; nothing was requested.")
            }
            guard state.status != "queued", state.status != "building" else {
                return IntentAnswer.text("A plan request is already in progress. Wait for it to finish in StrengthApp.")
            }
            let updated = try SiriPlanSettingsIntentSupport.updating(
                current,
                sessionType: sessionType,
                minimumSession: minimumSession,
                minimumTargetMinutes: minimumTargetMinutes,
                topSetStructure: topSetStructure,
                techniqueThrottle: techniqueThrottle
            )

            let readBack = "Request a new workout with \(SiriPlanSettingsIntentSupport.summary(updated))? The server will choose the prescription."
            try await requestConfirmation(dialog: IntentDialog(stringLiteral: readBack))

            if let message = try await revalidationAnswer(
                model: model,
                status: state.status,
                issuedPlanId: state.issuedPlanId,
                settings: current
            ) {
                return IntentAnswer.text(message)
            }
            model.clearMutationError()
            await model.issuePrescription(
                settings: updated,
                idempotencyKey: UUID().uuidString.lowercased()
            )
            return IntentAnswer.text(try await outcomeAnswer(model: model))
        } catch {
            return IntentAnswer.text(error.localizedDescription)
        }
    }

    /// Runs the checks that must pass before a settings request starts.
    ///
    /// - Parameter model: The app model to inspect and refresh.
    /// - Returns: The dialog to answer when the athlete must resolve something in the app first, or
    ///   `nil` when the request can proceed.
    @MainActor
    private func preflightAnswer(model: AppModel) async -> String? {
        guard model.phase == .paired, model.canPrescribe else {
            return "Prescription requests are unavailable. Open StrengthApp to check the server connection."
        }
        switch model.prescriptionState {
        case .illnessDecisionRequired, .confirmationRequired,
             .generating, .noSessionAvailable:
            return "Resolve the current plan request in StrengthApp before changing its settings."
        case .idle, .issued, .failed:
            break
        }
        guard model.activeWorkout == nil, !model.hasPendingOfflineCapture, !model.mutationFailureAmbiguous else {
            return "Resolve the active workout or pending operation in StrengthApp before requesting another plan."
        }
        let refresh = await model.refresh()
        guard refresh.succeeded else {
            return refresh.message ?? "The workout state could not be refreshed. Nothing was requested."
        }
        guard model.activeWorkout == nil, model.today?.activeWorkout == nil else {
            return "A workout is active. Finish or resolve it in StrengthApp before requesting another plan."
        }
        return nil
    }

    /// Confirms the workout and plan state did not change while the athlete was confirming.
    ///
    /// - Parameters:
    ///   - model: The app model to refresh and inspect.
    ///   - status: The plan status read before confirmation.
    ///   - issuedPlanId: The issued plan identifier read before confirmation.
    ///   - settings: The plan settings read before confirmation.
    /// - Returns: The dialog to answer when the state changed, or `nil` when the request can
    ///   proceed.
    /// - Throws: The intent service error when the plan state cannot be re-read.
    @MainActor
    private func revalidationAnswer(
        model: AppModel,
        status: String,
        issuedPlanId: String?,
        settings: PlanSettings
    ) async throws -> String? {
        let latestRefresh = await model.refresh()
        guard latestRefresh.succeeded,
              model.activeWorkout == nil,
              model.today?.activeWorkout == nil,
              !model.hasPendingOfflineCapture,
              !model.mutationFailureAmbiguous else {
            return "The workout state changed before the request. Open StrengthApp; nothing was requested."
        }
        guard let latestState = try await model.readPlanStateForIntent(),
              latestState.status == status,
              latestState.issuedPlanId == issuedPlanId,
              latestState.settings == settings else {
            return "The current plan settings changed before the request. Review them in StrengthApp; nothing was requested."
        }
        return nil
    }

    /// Formats the dialog for the plan state the server reported after the request.
    ///
    /// - Parameter model: The app model holding the resulting prescription state.
    /// - Returns: The dialog text for that state.
    /// - Throws: The intent service error when the effective plan state cannot be read.
    @MainActor
    private func outcomeAnswer(model: AppModel) async throws -> String {
        switch model.prescriptionState {
        case .failed(let message):
            return message
        case .noSessionAvailable(let info):
            return info.message
        case .illnessDecisionRequired:
            return "The server requires an illness decision before issuing this plan. Open StrengthApp."
        case .confirmationRequired:
            return model.mutationError ?? "The server requires another training decision. Open StrengthApp and review it."
        case .idle:
            return model.mutationError ?? "The server did not confirm the plan request."
        case .generating, .issued:
            guard let effective = try await model.readPlanStateForIntent(),
                  ["queued", "building", "ready"].contains(effective.status),
                  let effectiveSettings = effective.settings else {
                return "The request or its effective settings could not be verified from the server. Open StrengthApp to check."
            }
            return "The server accepted the plan request with status \(effective.status). Effective settings: \(SiriPlanSettingsIntentSupport.summary(effectiveSettings))."
        }
    }
}

/// The workout row a substitution targets, with the catalogue names used to read it back.
private struct SubstituteExerciseRequest {
    let workout: WorkoutDetail
    let planItemIndex: Int
    let frozenExerciseID: String
    let frozenName: String
    let fromExercise: ExerciseEntity
    let toExercise: ExerciseEntity
}

/// The validated substitution, or the dialog to answer instead.
private enum SubstituteExerciseResolution {
    case resolved(SubstituteExerciseRequest)
    case unanswered(String)
}

/// Replaces one unambiguous exercise row in the active workout with another catalogue exercise.
@AppIntent(.tool)
struct SubstituteWorkoutExerciseIntent: AppIntent {
    static let title: LocalizedStringResource = "Substitute Workout Exercise"
    static let description = IntentDescription(
        "Replace one unambiguous exercise row in the active workout with another catalogue exercise."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise to replace", description: "The exercise row in the active workout to replace.")
    var fromExercise: ExerciseEntity?

    @Parameter(title: "Replacement exercise", description: "The catalogue exercise to use in that row.")
    var toExercise: ExerciseEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Replace \(\.$fromExercise) with \(\.$toExercise)")
    }

    /// Resolves and confirms the substitution, records it, and reports the effective row.
    ///
    /// - Throws: The intent service error when the active workout cannot be read, and the
    ///   confirmation failure when Siri cannot complete the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let request: SubstituteExerciseRequest
        switch try await resolveRequest(model: model) {
        case .resolved(let value):
            request = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: request))
        )

        if let message = try await revalidationAnswer(for: request, model: model) {
            return IntentAnswer.text(message)
        }

        let previousCount = model.executionRows.count
        model.clearMutationError()
        guard await model.recordExecutionChange(
            workoutId: request.workout.workoutId,
            planItemIndex: request.planItemIndex,
            exerciseId: request.toExercise.id,
            idempotencyKey: UUID().uuidString.lowercased()
        ) else {
            return IntentAnswer.text(model.mutationError ?? "The substitution was not recorded.")
        }
        return IntentAnswer.text(
            outcomeText(for: request, previousCount: previousCount, model: model)
        )
    }

    /// Parses the dictated exercises and resolves the single workout row they identify.
    ///
    /// - Parameter model: The app model holding the effective execution view.
    /// - Returns: The resolved request, or the dialog to answer when the pair is invalid or the
    ///   row is not unique.
    /// - Throws: The intent service error when the active workout cannot be read.
    @MainActor
    private func resolveRequest(model: AppModel) async throws -> SubstituteExerciseResolution {
        guard let fromExercise, let toExercise, fromExercise.id != toExercise.id else {
            return .unanswered("Name the exercise to replace and a different replacement. Nothing was changed.")
        }
        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let rows = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: fromExercise.id,
            in: model.executionRows
        )
        guard rows.count == 1, let planItemIndex = rows.first?.planItemIndex,
              let frozenID = WorkoutWriteIntentSupport.frozenExerciseID(
                  in: workout,
                  planItemIndex: planItemIndex
              ) else {
            return .unanswered(
                rows.isEmpty
                    ? "That exercise is not in the active workout. Nothing was changed."
                    : "That exercise matches more than one workout row. Open the workout and choose the exact row; nothing was changed."
            )
        }
        let frozenName = model.exerciseCatalogue.first { $0.id == frozenID }?.display ?? frozenID
        return .resolved(
            SubstituteExerciseRequest(
                workout: workout,
                planItemIndex: planItemIndex,
                frozenExerciseID: frozenID,
                frozenName: frozenName,
                fromExercise: fromExercise,
                toExercise: toExercise
            )
        )
    }

    /// Builds the read-back the athlete confirms before the substitution is recorded.
    ///
    /// - Parameter request: The resolved substitution.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for request: SubstituteExerciseRequest) -> String {
        "Replace the \(request.frozenName) workout slot, currently \(request.fromExercise.name), with \(request.toExercise.name)?"
    }

    /// Re-reads the workout after confirmation and checks the target row is unchanged.
    ///
    /// - Parameters:
    ///   - request: The substitution that was confirmed.
    ///   - model: The app model holding the refreshed execution rows.
    /// - Returns: The dialog to answer when the workout changed, or `nil` when it can proceed.
    /// - Throws: The intent service error when the active workout cannot be re-read.
    @MainActor
    private func revalidationAnswer(
        for request: SubstituteExerciseRequest,
        model: AppModel
    ) async throws -> String? {
        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let latestRows = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: request.fromExercise.id,
            in: model.executionRows
        )
        guard latestWorkout.workoutId == request.workout.workoutId,
              latestRows.count == 1,
              latestRows.first?.planItemIndex == request.planItemIndex,
              WorkoutWriteIntentSupport.frozenExerciseID(
                  in: latestWorkout,
                  planItemIndex: request.planItemIndex
              ) == request.frozenExerciseID else {
            return "The workout execution changed before the substitution. Open StrengthApp and try again."
        }
        return nil
    }

    /// Formats the dialog for the effective row left by the recorded substitution.
    ///
    /// - Parameters:
    ///   - request: The substitution that was recorded.
    ///   - previousCount: The execution-row count read before the change was recorded.
    ///   - model: The app model holding the resulting execution rows.
    /// - Returns: The dialog text for the resulting row.
    @MainActor
    private func outcomeText(
        for request: SubstituteExerciseRequest,
        previousCount: Int,
        model: AppModel
    ) -> String {
        guard model.executionRows.count == previousCount,
              let resultingRow = model.executionRows.first(where: {
                  $0.kind != .added && $0.planItemIndex == request.planItemIndex
              }),
              resultingRow.exerciseId == request.toExercise.id else {
            return "The substitution was saved, but the effective workout row could not be verified. Open StrengthApp."
        }
        if resultingRow.change?.localState == "pending" {
            return "The substitution is saved on this iPhone and queued to sync. The server has not confirmed it."
        }
        if resultingRow.change?.localState == "rejected" {
            return "The server rejected the substitution and it remains unresolved. Open StrengthApp to review it."
        }
        return "The server confirmed \(request.toExercise.name) in the \(request.frozenName) workout slot."
    }
}

/// The validated addition and the workout row it must follow.
private struct AddedExerciseRequest {
    let workout: WorkoutDetail
    let afterItemIndex: Int
    let exercise: ExerciseEntity
    let afterExercise: ExerciseEntity
    let repsLow: Int?
    let repsHigh: Int?
    let rirTarget: Int?
}

/// The validated addition, or the dialog to answer instead.
private enum AddedExerciseResolution {
    case resolved(AddedExerciseRequest)
    case unanswered(String)
}

/// Adds a named catalogue exercise after one unambiguous row in the active workout.
@AppIntent(.tool)
struct AddWorkoutExerciseIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Workout Exercise"
    static let description = IntentDescription(
        "Add an explicitly named catalogue exercise after one unambiguous row in the active workout."
    )
    static let openAppWhenRun = true

    @Parameter(title: "Exercise", description: "The catalogue exercise to add as extra work.")
    var exercise: ExerciseEntity?

    @Parameter(title: "After exercise", description: "The active workout row after which to add the extra work.")
    var afterExercise: ExerciseEntity?

    @Parameter(title: "Repetitions from", description: "Optional explicitly stated lower repetition target.")
    var repsLow: Int?

    @Parameter(title: "Repetitions to", description: "Optional explicitly stated upper repetition target.")
    var repsHigh: Int?

    @Parameter(title: "RIR target", description: "Optional explicitly stated repetitions-in-reserve target.")
    var rirTarget: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$exercise) after \(\.$afterExercise)")
    }

    /// Resolves and confirms the addition, records it, and reports the added row.
    ///
    /// - Throws: The intent service error when the active workout cannot be read, and the
    ///   confirmation failure when Siri cannot complete the interaction.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        let request: AddedExerciseRequest
        switch try await resolveRequest(model: model) {
        case .resolved(let value):
            request = value
        case .unanswered(let message):
            return IntentAnswer.text(message)
        }

        try await requestConfirmation(
            dialog: IntentDialog(stringLiteral: confirmationText(for: request))
        )

        if let message = try await revalidationAnswer(for: request, model: model) {
            return IntentAnswer.text(message)
        }

        let previousCount = addedRows(for: request, in: model).count
        model.clearMutationError()
        guard await model.recordExecutionChange(
            workoutId: request.workout.workoutId,
            afterItemIndex: request.afterItemIndex,
            exerciseId: request.exercise.id,
            repsLow: request.repsLow,
            repsHigh: request.repsHigh,
            rirTarget: request.rirTarget,
            idempotencyKey: UUID().uuidString.lowercased()
        ) else {
            return IntentAnswer.text(model.mutationError ?? "The additional exercise was not recorded.")
        }
        return IntentAnswer.text(
            outcomeText(for: request, previousCount: previousCount, model: model)
        )
    }

    /// Validates the dictated addition and resolves the single row it must follow.
    ///
    /// - Parameter model: The app model holding the effective execution view.
    /// - Returns: The resolved request, or the dialog to answer when a value is invalid or the
    ///   anchor row is not unique.
    /// - Throws: The intent service error when the active workout cannot be read.
    @MainActor
    private func resolveRequest(model: AppModel) async throws -> AddedExerciseResolution {
        guard let exercise, let afterExercise else {
            return .unanswered("Name the exercise to add and the workout row to add it after. Nothing was changed.")
        }
        if let repsLow, repsLow < 1 {
            return .unanswered("The lower repetition target must be positive. Nothing was changed.")
        }
        if let repsHigh, repsHigh < 1 {
            return .unanswered("The upper repetition target must be positive. Nothing was changed.")
        }
        if let repsLow, let repsHigh, repsHigh < repsLow {
            return .unanswered("The upper repetition target cannot be below the lower target. Nothing was changed.")
        }
        if let rirTarget, !(0...6).contains(rirTarget) {
            return .unanswered("RIR target must be from 0 to 6. Nothing was changed.")
        }

        let workout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let anchors = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: afterExercise.id,
            in: model.executionRows
        )
        guard anchors.count == 1, let afterItemIndex = anchors.first?.planItemIndex else {
            return .unanswered(
                anchors.isEmpty
                    ? "The anchor exercise is not in the active workout. Nothing was changed."
                    : "That exercise matches more than one workout row. Open the workout and choose the exact row; nothing was changed."
            )
        }
        return .resolved(
            AddedExerciseRequest(
                workout: workout,
                afterItemIndex: afterItemIndex,
                exercise: exercise,
                afterExercise: afterExercise,
                repsLow: repsLow,
                repsHigh: repsHigh,
                rirTarget: rirTarget
            )
        )
    }

    /// Builds the read-back the athlete confirms before the addition is recorded.
    ///
    /// - Parameter request: The resolved addition.
    /// - Returns: The confirmation dialog text.
    @MainActor
    private func confirmationText(for request: AddedExerciseRequest) -> String {
        "Add \(request.exercise.name) after \(request.afterExercise.name) as extra work"
            + repsText(low: request.repsLow, high: request.repsHigh, rir: request.rirTarget)
            + ". The server will determine any values you did not state. Confirm?"
    }

    /// Re-reads the workout after confirmation and checks the anchor row is unchanged.
    ///
    /// - Parameters:
    ///   - request: The addition that was confirmed.
    ///   - model: The app model holding the refreshed execution rows.
    /// - Returns: The dialog to answer when the workout changed, or `nil` when it can proceed.
    /// - Throws: The intent service error when the active workout cannot be re-read.
    @MainActor
    private func revalidationAnswer(
        for request: AddedExerciseRequest,
        model: AppModel
    ) async throws -> String? {
        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let latestAnchors = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: request.afterExercise.id,
            in: model.executionRows
        )
        guard latestWorkout.workoutId == request.workout.workoutId,
              latestAnchors.count == 1,
              latestAnchors.first?.planItemIndex == request.afterItemIndex else {
            return "The workout execution changed before the addition. Open StrengthApp and try again."
        }
        return nil
    }

    /// Returns the extra rows already recorded for this addition.
    ///
    /// - Parameters:
    ///   - request: The addition being recorded.
    ///   - model: The app model holding the effective execution rows.
    /// - Returns: The matching added rows, in execution order.
    @MainActor
    private func addedRows(
        for request: AddedExerciseRequest,
        in model: AppModel
    ) -> [ExecutionRow] {
        model.executionRows.filter {
            $0.kind == .added && $0.exerciseId == request.exercise.id
                && $0.afterItemIndex == request.afterItemIndex
        }
    }

    /// Formats the dialog for the row left by the recorded addition.
    ///
    /// - Parameters:
    ///   - request: The addition that was recorded.
    ///   - previousCount: The added-row count read before the change was recorded.
    ///   - model: The app model holding the resulting execution rows.
    /// - Returns: The dialog text for the added row.
    @MainActor
    private func outcomeText(
        for request: AddedExerciseRequest,
        previousCount: Int,
        model: AppModel
    ) -> String {
        let resultingRows = addedRows(for: request, in: model)
        guard resultingRows.count == previousCount + 1, let resultingRow = resultingRows.last else {
            return "The exercise was saved, but the added workout row could not be verified. Open StrengthApp."
        }
        if resultingRow.change?.localState == "pending" {
            return "The extra work is saved on this iPhone and queued to sync. The server has not confirmed it."
        }
        if resultingRow.change?.localState == "rejected" {
            return "The server rejected the added exercise and it remains unresolved. Open StrengthApp to review it."
        }
        return "The server confirmed \(request.exercise.name) as extra work after \(request.afterExercise.name)."
    }

    /// Formats the repetition and RIR targets the athlete stated.
    ///
    /// - Parameters:
    ///   - low: The stated lower repetition target, or `nil`.
    ///   - high: The stated upper repetition target, or `nil`.
    ///   - rir: The stated RIR target, or `nil`.
    /// - Returns: The stated targets, or an empty string when none were dictated.
    private func repsText(low: Int?, high: Int?, rir: Int?) -> String {
        var parts: [String] = []
        if let low, let high {
            parts.append(" for \(low)-\(high) reps")
        } else if let low {
            parts.append(" for at least \(low) reps")
        } else if let high {
            parts.append(" for up to \(high) reps")
        }
        if let rir { parts.append(" at RIR \(rir)") }
        return parts.joined()
    }
}
