import AppIntents
import Foundation
import StrengthCore
import StrengthIntelligence
import StrengthIntents
import os

enum SiriEstimateField: String, AppEnum {
    case estimatedOneRepMax = "estimated_one_rep_max"
    case readinessScore = "readiness_score"
    case todayPlannedLoad = "today_planned_load"
    case otherEstimate = "other_estimate"

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Estimate field")
    static var caseDisplayRepresentations: [SiriEstimateField: DisplayRepresentation] = [
        .estimatedOneRepMax: "e1RM",
        .readinessScore: "Readiness score",
        .todayPlannedLoad: "Today's planned load",
        .otherEstimate: "Another estimate (open StrengthApp)",
    ]

    var fieldLabel: String {
        switch self {
        case .estimatedOneRepMax: "e1RM"
        case .readinessScore: "readiness score"
        case .todayPlannedLoad: "planned load"
        case .otherEstimate: "estimate"
        }
    }

    var requiresExercise: Bool {
        self == .estimatedOneRepMax || self == .todayPlannedLoad
    }

    /// Maps the Siri-facing case to the stable field identifier used by the app and server.
    var modelField: String {
        switch self {
        case .estimatedOneRepMax: "e1rm_kg"
        case .readinessScore: "readiness.score"
        case .todayPlannedLoad: "load_kg"
        case .otherEstimate: "app_only"
        }
    }
}

enum SiriEstimateDate {
    static func today() -> String {
        format(Date())
    }

    static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func offset(days: Int, from dateString: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: dateString),
              let result = Calendar.current.date(byAdding: .day, value: days, to: date) else {
            return dateString
        }
        return formatter.string(from: result)
    }
}

struct SiriEstimatePresentation {
    let card: TrainingDigestCard
    let dialog: String

    static func make(facts: SiriEstimateFacts, estimate: ModelEstimate?) -> Self {
        let value = facts.authoritative.map {
            ModelEstimate.numberText($0.value) + ($0.unit.map { " \($0)" } ?? "")
        }
        var details = value.map { ["Authoritative \(facts.fieldLabel): \($0)"] } ?? []
        if let authoritativeDate = facts.authoritativeDate, !details.isEmpty {
            details[details.count - 1] += " (as of \(authoritativeDate))"
        }
        if let estimate {
            details.append(
                "Model estimate — not used for your plan: \(estimate.valueText)"
            )
            details.append(
                "Model: \(estimate.model) · Generated: \(estimate.generatedAtText)"
            )
        }
        let title = "Estimate: \(facts.fieldLabel)"
        let subtitle = [facts.exerciseName, facts.targetDate]
            .compactMap { $0 }
            .joined(separator: " · ")
        let dialog = details.joined(separator: ". ") + (details.isEmpty ? "" : ".")
        return Self(
            card: TrainingDigestCard(
                title: title,
                subtitle: subtitle,
                answer: dialog,
                details: details
            ),
            dialog: dialog
        )
    }

    static func unavailable(fieldLabel: String, detail: String) -> Self {
        let text = "No authoritative \(fieldLabel) value is available, so no estimate was generated."
        return Self(
            card: TrainingDigestCard(
                title: "Estimate: \(fieldLabel)",
                subtitle: "",
                answer: text,
                details: [detail]
            ),
            dialog: text
        )
    }

    static func clarification(_ text: String) -> Self {
        Self(
            card: TrainingDigestCard(
                title: "Training estimate",
                subtitle: "",
                answer: text,
                details: []
            ),
            dialog: text
        )
    }
}

@AppIntent(.tool)
struct ModelEstimateIntent: AppIntent {
    static var title: LocalizedStringResource = "Model Estimate"
    static var description = IntentDescription(
        "Give a fresh, labelled estimate for e1RM, readiness score, or today's planned load. The server value is shown first; estimates are never used for your plan. Other estimates open StrengthApp."
    )
    static var openAppWhenRun = true

    @Parameter(title: "Field", description: "The type of estimate you are explicitly requesting.")
    var field: SiriEstimateField?

    @Parameter(title: "Exercise", description: "Required for e1RM and planned-load estimates.")
    var exercise: ExerciseEntity?

    @Parameter(title: "Date", description: "Optional target date for e1RM or readiness estimates.")
    var date: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Estimate \(\.$field) for \(\.$exercise) on \(\.$date)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        guard let field else {
            let result = SiriEstimatePresentation.clarification(
                "What would you like to estimate: e1RM, readiness score, or today's planned load?"
            )
            return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
        }
        if field == .otherEstimate {
            let result = SiriEstimatePresentation.clarification(
                "Open StrengthApp to ask for this kind of estimate."
            )
            return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
        }
        if field.requiresExercise, exercise == nil {
            let result = SiriEstimatePresentation.clarification("Which exercise do you mean?")
            return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
        }
        let targetDate = date.map(SiriEstimateDate.format)
        if field == .todayPlannedLoad, let targetDate, targetDate != SiriEstimateDate.today() {
            let result = SiriEstimatePresentation.clarification(
                "Siri can estimate only today's planned load. Open StrengthApp for another date."
            )
            return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
        }

        let facts = try await ReadOnlyIntentQuery.siriEstimateFacts(
            field: field.modelField,
            exerciseID: exercise?.id,
            exerciseName: exercise?.name,
            targetDate: targetDate
        )
        guard let facts, facts.authoritative != nil else {
            let result = SiriEstimatePresentation.unavailable(
                fieldLabel: field.fieldLabel,
                detail: "No authoritative value is available for this request."
            )
            return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
        }

        var estimate: ModelEstimate?
        do {
            if let generator = try SiriEstimateModelFactory.configuredGenerator(for: facts) {
                estimate = try await SiriEstimateModelSupport.generate(
                    facts: facts,
                    using: generator
                )
            }
        } catch {
            Self.logger.error(
                "Siri estimate model call failed: \(error.localizedDescription, privacy: .public)"
            )
        }
        let result = SiriEstimatePresentation.make(facts: facts, estimate: estimate)
        return .result(value: result.card, dialog: IntentDialog(stringLiteral: result.dialog))
    }

    private static let logger = Logger(
        subsystem: "com.georgesdibpersonalteam.StrengthApp",
        category: "siri-estimate"
    )
}
