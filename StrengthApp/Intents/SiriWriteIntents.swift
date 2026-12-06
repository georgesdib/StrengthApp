import AppIntents
import Foundation
import StrengthCore
import StrengthIntents

enum SiriPlanSessionType: String, AppEnum {
    case automatic
    case squat
    case hinge
    case benchAndSquat
    case benchAndHinge
    case accessory

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Session type")
    static var caseDisplayRepresentations: [SiriPlanSessionType: DisplayRepresentation] = [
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

enum SiriTopSetStructure: String, AppEnum {
    case serverDefault
    case preferred
    case required
    case straightSets

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Main-lift structure")
    static var caseDisplayRepresentations: [SiriTopSetStructure: DisplayRepresentation] = [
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

enum SiriDeloadChoice: String, AppEnum {
    case accept
    case deferDecision = "defer"
    case dismiss

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Scheduled deload decision")
    static var caseDisplayRepresentations: [SiriDeloadChoice: DisplayRepresentation] = [
        .accept: "Accept",
        .deferDecision: "Defer one prescription",
        .dismiss: "Dismiss for this block",
    ]
}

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

/// Optional explicitly dictated readiness metrics grouped for Siri parameter resolution.
@AppEntity(.generable)
struct SiriReadinessValues: TransientAppEntity, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Readiness values")

    @Property(title: "Sleep", description: "The explicitly stated sleep rating, if provided.")
    var sleep: Int?

    @Property(title: "Energy", description: "The explicitly stated energy rating, if provided.")
    var energy: Int?

    @Property(title: "Mood", description: "The explicitly stated mood rating, if provided.")
    var mood: Int?

    @Property(title: "Stress", description: "The explicitly stated stress rating, if provided.")
    var stress: Int?

    @Property(title: "Soreness", description: "The explicitly stated soreness rating, if provided.")
    var soreness: Int?

    @Property(title: "HRV", description: "The explicitly stated HRV value in milliseconds, if provided.")
    var hrvMs: Double?

    @Property(title: "Resting heart rate", description: "The explicitly stated resting heart rate in beats per minute, if provided.")
    var rhrBpm: Double?

    @Property(title: "Bodyweight", description: "The explicitly stated bodyweight in kilograms, if provided.")
    var bodyweightKg: Double?

    @Property(title: "Wearable score", description: "The explicitly stated wearable score from 0 to 100, if provided.")
    var wearableScore: Double?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Readiness values")
    }

    init() {
        sleep = nil
        energy = nil
        mood = nil
        stress = nil
        soreness = nil
        hrvMs = nil
        rhrBpm = nil
        bodyweightKg = nil
        wearableScore = nil
    }
}

@AppIntent(.tool)
struct RecordReadinessIntent: AppIntent {
    static var title: LocalizedStringResource = "Record Readiness"
    static var description = IntentDescription(
        "Record the readiness values you explicitly state, using the current server registry."
    )
    static var openAppWhenRun = true

    @Parameter(title: "Readiness values", description: "The readiness metrics you explicitly state.")
    var readiness: SiriReadinessValues?

    @Parameter(title: "Note", description: "Optional exact note, only if you dictated it.")
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Record the readiness values I stated")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard model.phase == .paired, model.canWriteReadiness else {
            return IntentAnswer.text("Readiness writing is unavailable. Open StrengthApp to check the server connection.")
        }

        let values = suppliedValues
        guard !values.isEmpty else {
            return openReadinessForm(model, message: "State the readiness values you want to record. Nothing was written.")
        }

        await model.loadReadinessSchema()
        guard model.readinessSchemaSource == .server, model.readinessSchemaError == nil else {
            return openReadinessForm(model, message: "The current readiness registry could not be refreshed. Nothing was written.")
        }
        let schema = model.readinessSchema
        let validation = schema.validate(values: values)
        guard validation.isValid else {
            return openReadinessForm(model, message: "Those values do not satisfy the current readiness registry. Nothing was written.")
        }

        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactNote = trimmedNote?.isEmpty == false ? trimmedNote : nil
        model.clearMutationError()
        switch await model.saveReadiness(
            values: schema.submissionValues(values),
            note: exactNote,
            idempotencyKey: UUID().uuidString.lowercased()
        ) {
        case .saved:
            return IntentAnswer.text("The server recorded the readiness values you stated.")
        case .failed(let message, _):
            return IntentAnswer.text(message)
        }
    }

    private var suppliedValues: [String: Double] {
        var values: [String: Double] = [:]
        for (key, value) in [
            ("sleep", readiness?.sleep),
            ("energy", readiness?.energy),
            ("mood", readiness?.mood),
            ("stress", readiness?.stress),
            ("soreness", readiness?.soreness),
        ] {
            if let value { values[key] = Double(value) }
        }
        if let hrvMs = readiness?.hrvMs { values["hrv_ms"] = hrvMs }
        if let rhrBpm = readiness?.rhrBpm { values["rhr_bpm"] = rhrBpm }
        if let bodyweightKg = readiness?.bodyweightKg { values["bodyweight_kg"] = bodyweightKg }
        if let wearableScore = readiness?.wearableScore { values["wearable_score"] = wearableScore }
        return values
    }

    @MainActor
    private func openReadinessForm(
        _ model: AppModel,
        message: String
    ) -> IntentResultContainer<String, Never, Never, IntentDialog> {
        model.selectedTab = .today
        model.showReadinessSheet = true
        return IntentAnswer.text(message)
    }
}

@AppIntent(.tool)
struct ScheduledDeloadIntent: AppIntent {
    static var title: LocalizedStringResource = "Decide Scheduled Deload"
    static var description = IntentDescription(
        "Accept, defer, or dismiss the scheduled deload decision requested by the server."
    )
    static var openAppWhenRun = true

    @Parameter(title: "Decision", description: "Accept, defer one prescription, or dismiss the scheduled deload.")
    var decision: SiriDeloadChoice?

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$decision) the scheduled deload")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard let decision else {
            return IntentAnswer.text("Choose whether to accept, defer, or dismiss the scheduled deload. Nothing was changed.")
        }
        guard model.phase == .paired, model.canPrescribe else {
            return IntentAnswer.text("Prescription decisions are unavailable. Open StrengthApp to check the server connection.")
        }
        guard case .confirmationRequired(let details) = model.prescriptionState,
              let scheduled = details["scheduled_deload"]?.objectValue,
              details["drop"] == nil,
              let eventID = scheduled["event_id"]?.stringValue,
              let expectedID = scheduled["decision_id"]?.doubleValue.flatMap({
                  $0.rounded() == $0 ? Int(exactly: $0) : nil
              }) else {
            model.selectedTab = .today
            return IntentAnswer.text("There is no current scheduled-deload decision to resolve. Open StrengthApp and request the plan there.")
        }

        let reason = scheduled["reason"]?.stringValue
        let action = decision == .deferDecision ? "defer for one prescription" : decision.rawValue
        let confirmedSettings = model.planSettings
        var readBack = "The server requested a scheduled deload decision. "
        if let reason, !reason.isEmpty { readBack += "\(reason) " }
        readBack += "You asked to \(action). The plan settings are "
            + "\(SiriPlanSettingsIntentSupport.summary(confirmedSettings)). Confirm this decision and plan request."
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: readBack))

        let refresh = await model.refresh()
        guard refresh.succeeded else {
            return IntentAnswer.text(
                refresh.message ?? "The scheduled-deload request could not be refreshed. Nothing was submitted."
            )
        }
        guard case .confirmationRequired(let refreshedDetails) = model.prescriptionState,
              let refreshedScheduled = refreshedDetails["scheduled_deload"]?.objectValue,
              refreshedScheduled["event_id"]?.stringValue == eventID,
              refreshedScheduled["decision_id"]?.doubleValue == Double(expectedID),
              refreshedDetails["drop"] == nil,
              model.planSettings == confirmedSettings else {
            return IntentAnswer.text("The scheduled-deload request or plan settings changed after confirmation. Nothing was submitted; review it in StrengthApp.")
        }

        model.clearMutationError()
        await model.issuePrescription(
            readinessAck: false,
            scheduledDeloadDecision: ScheduledDeloadDecisionRequest(
                eventId: eventID,
                decision: decision.rawValue,
                expectedDecisionId: expectedID
            ),
            settings: confirmedSettings,
            idempotencyKey: UUID().uuidString.lowercased()
        )
        switch model.prescriptionState {
        case .failed(let message):
            return IntentAnswer.text(message)
        case .noSessionAvailable(let info):
            return IntentAnswer.text(info.message)
        case .readinessRequired:
            return IntentAnswer.text("The server requires a readiness decision before issuing this plan. Open StrengthApp.")
        case .illnessDecisionRequired:
            return IntentAnswer.text("The server requires an illness decision before issuing this plan. Open StrengthApp.")
        case .confirmationRequired:
            return IntentAnswer.text(model.mutationError ?? "The server requires another decision. Open StrengthApp and review it.")
        case .idle:
            return IntentAnswer.text(model.mutationError ?? "The server did not confirm the scheduled-deload decision.")
        case .generating, .issued:
            guard let state = try await model.readPlanStateForIntent(),
                  ["queued", "building", "ready"].contains(state.status),
                  let settings = state.settings else {
                return IntentAnswer.text("The request or its effective settings could not be verified from the server. Open StrengthApp to check.")
            }
            let status = state.status
            return IntentAnswer.text(
                "The server accepted your \(action) decision. Plan status: \(status). Effective settings: \(SiriPlanSettingsIntentSupport.summary(settings))."
            )
        }
    }
}

@AppIntent(.tool)
struct PlanSettingsIntent: AppIntent {
    static var title: LocalizedStringResource = "Request Workout Settings"
    static var description = IntentDescription(
        "Request a workout using only the settings you state, then report the effective settings read back from the server."
    )
    static var openAppWhenRun = true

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

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard model.phase == .paired, model.canPrescribe else {
            return IntentAnswer.text("Prescription requests are unavailable. Open StrengthApp to check the server connection.")
        }
        switch model.prescriptionState {
        case .readinessRequired, .illnessDecisionRequired, .confirmationRequired,
             .generating, .noSessionAvailable:
            return IntentAnswer.text("Resolve the current plan request in StrengthApp before changing its settings.")
        case .idle, .issued, .failed:
            break
        }
        guard model.activeWorkout == nil, !model.hasPendingOfflineCapture, !model.mutationFailureAmbiguous else {
            return IntentAnswer.text("Resolve the active workout or pending operation in StrengthApp before requesting another plan.")
        }
        let refresh = await model.refresh()
        guard refresh.succeeded else {
            return IntentAnswer.text(refresh.message ?? "The workout state could not be refreshed. Nothing was requested.")
        }
        guard model.activeWorkout == nil, model.today?.activeWorkout == nil else {
            return IntentAnswer.text("A workout is active. Finish or resolve it in StrengthApp before requesting another plan.")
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

            let latestRefresh = await model.refresh()
            guard latestRefresh.succeeded,
                  model.activeWorkout == nil,
                  model.today?.activeWorkout == nil,
                  !model.hasPendingOfflineCapture,
                  !model.mutationFailureAmbiguous else {
                return IntentAnswer.text("The workout state changed before the request. Open StrengthApp; nothing was requested.")
            }
            guard let latestState = try await model.readPlanStateForIntent(),
                  latestState.status == state.status,
                  latestState.issuedPlanId == state.issuedPlanId,
                  latestState.settings == current else {
                return IntentAnswer.text("The current plan settings changed before the request. Review them in StrengthApp; nothing was requested.")
            }
            model.clearMutationError()
            await model.issuePrescription(
                readinessAck: false,
                settings: updated,
                idempotencyKey: UUID().uuidString.lowercased()
            )
            switch model.prescriptionState {
            case .failed(let message):
                return IntentAnswer.text(message)
            case .noSessionAvailable(let info):
                return IntentAnswer.text(info.message)
            case .readinessRequired:
                return IntentAnswer.text("The server requires a readiness review before issuing this plan. Open StrengthApp.")
            case .illnessDecisionRequired:
                return IntentAnswer.text("The server requires an illness decision before issuing this plan. Open StrengthApp.")
            case .confirmationRequired:
                return IntentAnswer.text(model.mutationError ?? "The server requires another training decision. Open StrengthApp and review it.")
            case .idle:
                return IntentAnswer.text(model.mutationError ?? "The server did not confirm the plan request.")
            case .generating, .issued:
                guard let effective = try await model.readPlanStateForIntent(),
                      ["queued", "building", "ready"].contains(effective.status),
                      let effectiveSettings = effective.settings else {
                    return IntentAnswer.text("The request or its effective settings could not be verified from the server. Open StrengthApp to check.")
                }
                return IntentAnswer.text(
                    "The server accepted the plan request with status \(effective.status). Effective settings: \(SiriPlanSettingsIntentSupport.summary(effectiveSettings))."
                )
            }
        } catch {
            return IntentAnswer.text(error.localizedDescription)
        }
    }
}

@AppIntent(.tool)
struct SubstituteWorkoutExerciseIntent: AppIntent {
    static var title: LocalizedStringResource = "Substitute Workout Exercise"
    static var description = IntentDescription(
        "Replace one unambiguous exercise row in the active workout with another catalogue exercise."
    )
    static var openAppWhenRun = true

    @Parameter(title: "Exercise to replace", description: "The exercise row in the active workout to replace.")
    var fromExercise: ExerciseEntity?

    @Parameter(title: "Replacement exercise", description: "The catalogue exercise to use in that row.")
    var toExercise: ExerciseEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Replace \(\.$fromExercise) with \(\.$toExercise)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard let fromExercise, let toExercise, fromExercise.id != toExercise.id else {
            return IntentAnswer.text("Name the exercise to replace and a different replacement. Nothing was changed.")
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
            return IntentAnswer.text(
                rows.isEmpty
                    ? "That exercise is not in the active workout. Nothing was changed."
                    : "That exercise matches more than one workout row. Open the workout and choose the exact row; nothing was changed."
            )
        }
        let frozenName = model.exerciseCatalogue.first { $0.id == frozenID }?.display ?? frozenID
        let readBack = "Replace the \(frozenName) workout slot, currently \(fromExercise.name), with \(toExercise.name)?"
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: readBack))

        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let latestRows = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: fromExercise.id,
            in: model.executionRows
        )
        guard latestWorkout.workoutId == workout.workoutId,
              latestRows.count == 1,
              latestRows.first?.planItemIndex == planItemIndex,
              WorkoutWriteIntentSupport.frozenExerciseID(
                  in: latestWorkout,
                  planItemIndex: planItemIndex
              ) == frozenID else {
            return IntentAnswer.text("The workout execution changed before the substitution. Open StrengthApp and try again.")
        }

        let previousCount = model.executionRows.count
        let operationID = UUID().uuidString.lowercased()
        model.clearMutationError()
        guard await model.recordExecutionChange(
            workoutId: workout.workoutId,
            planItemIndex: planItemIndex,
            exerciseId: toExercise.id,
            idempotencyKey: operationID
        ) else {
            return IntentAnswer.text(model.mutationError ?? "The substitution was not recorded.")
        }
        guard model.executionRows.count == previousCount,
              let resultingRow = model.executionRows.first(where: {
                  $0.kind != .added && $0.planItemIndex == planItemIndex
              }),
              resultingRow.exerciseId == toExercise.id else {
            return IntentAnswer.text("The substitution was saved, but the effective workout row could not be verified. Open StrengthApp.")
        }
        if resultingRow.change?.localState == "pending" {
            return IntentAnswer.text("The substitution is saved on this iPhone and queued to sync. The server has not confirmed it.")
        }
        if resultingRow.change?.localState == "rejected" {
            return IntentAnswer.text("The server rejected the substitution and it remains unresolved. Open StrengthApp to review it.")
        }
        return IntentAnswer.text(
            "The server confirmed \(toExercise.name) in the \(frozenName) workout slot."
        )
    }
}

@AppIntent(.tool)
struct AddWorkoutExerciseIntent: AppIntent {
    static var title: LocalizedStringResource = "Add Workout Exercise"
    static var description = IntentDescription(
        "Add an explicitly named catalogue exercise after one unambiguous row in the active workout."
    )
    static var openAppWhenRun = true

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

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let model = PhoneIntentBridge.model else {
            return IntentAnswer.text("Open StrengthApp first.")
        }
        guard let exercise, let afterExercise else {
            return IntentAnswer.text("Name the exercise to add and the workout row to add it after. Nothing was changed.")
        }
        if let repsLow, repsLow < 1 { return IntentAnswer.text("The lower repetition target must be positive. Nothing was changed.") }
        if let repsHigh, repsHigh < 1 { return IntentAnswer.text("The upper repetition target must be positive. Nothing was changed.") }
        if let repsLow, let repsHigh, repsHigh < repsLow {
            return IntentAnswer.text("The upper repetition target cannot be below the lower target. Nothing was changed.")
        }
        if let rirTarget, !(0...6).contains(rirTarget) {
            return IntentAnswer.text("RIR target must be from 0 to 6. Nothing was changed.")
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
            return IntentAnswer.text(
                anchors.isEmpty
                    ? "The anchor exercise is not in the active workout. Nothing was changed."
                    : "That exercise matches more than one workout row. Open the workout and choose the exact row; nothing was changed."
            )
        }
        let readBack = "Add \(exercise.name) after \(afterExercise.name) as extra work"
            + repsText(low: repsLow, high: repsHigh, rir: rirTarget)
            + ". The server will determine any values you did not state. Confirm?"
        try await requestConfirmation(dialog: IntentDialog(stringLiteral: readBack))

        let latestWorkout = try await WorkoutWriteIntentSupport.activeWorkout(
            model: model,
            allowDurableOfflineCapture: true
        )
        let latestAnchors = WorkoutWriteIntentSupport.plannedRows(
            forExerciseID: afterExercise.id,
            in: model.executionRows
        )
        guard latestWorkout.workoutId == workout.workoutId,
              latestAnchors.count == 1,
              latestAnchors.first?.planItemIndex == afterItemIndex else {
            return IntentAnswer.text("The workout execution changed before the addition. Open StrengthApp and try again.")
        }

        let previousCount = model.executionRows.filter {
            $0.kind == .added && $0.exerciseId == exercise.id && $0.afterItemIndex == afterItemIndex
        }.count
        let operationID = UUID().uuidString.lowercased()
        model.clearMutationError()
        guard await model.recordExecutionChange(
            workoutId: workout.workoutId,
            afterItemIndex: afterItemIndex,
            exerciseId: exercise.id,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget,
            idempotencyKey: operationID
        ) else {
            return IntentAnswer.text(model.mutationError ?? "The additional exercise was not recorded.")
        }
        let resultingRows = model.executionRows.filter {
            $0.kind == .added && $0.exerciseId == exercise.id && $0.afterItemIndex == afterItemIndex
        }
        guard resultingRows.count == previousCount + 1, let resultingRow = resultingRows.last else {
            return IntentAnswer.text("The exercise was saved, but the added workout row could not be verified. Open StrengthApp.")
        }
        if resultingRow.change?.localState == "pending" {
            return IntentAnswer.text("The extra work is saved on this iPhone and queued to sync. The server has not confirmed it.")
        }
        if resultingRow.change?.localState == "rejected" {
            return IntentAnswer.text("The server rejected the added exercise and it remains unresolved. Open StrengthApp to review it.")
        }
        return IntentAnswer.text("The server confirmed \(exercise.name) as extra work after \(afterExercise.name).")
    }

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
