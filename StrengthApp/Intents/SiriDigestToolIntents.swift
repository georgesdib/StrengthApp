import AppIntents
import StrengthIntents
import SwiftUI

/// The result card and spoken answer for a read-only Siri query. Its text is composed only from
/// facts the server returned.
@AppEntity(.generable)
struct TrainingDigestCard: TransientAppEntity, SnippetRepresentableEntity, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Training result")

    @Property(title: "Title", description: "The heading shown on the training result card.")
    var title: String

    @Property(title: "Subtitle", description: "The date or time window shown on the card.")
    var subtitle: String

    @Property(title: "Answer", description: "The spoken answer composed from server-returned facts.")
    var answer: String

    @Property(title: "Details", description: "The server-returned facts shown on the card.")
    var details: [String]

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(subtitle)")
    }

    init() {
        title = "Training result"
        subtitle = ""
        answer = ""
        details = []
    }

    init(title: String, subtitle: String = "", answer: String, details: [String]) {
        self.title = title
        self.subtitle = subtitle
        self.answer = answer
        self.details = details
    }

    static var snippet: some EntitySnippetContent<Self> {
        CardSnippet(supportedFamilies: [.standard]) { card, _ in
            TrainingDigestCardView(card: card)
        }
    }
}

/// The card rendering of a `TrainingDigestCard` inside a Siri snippet.
struct TrainingDigestCardView: View {
    let card: TrainingDigestCard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(card.title)
                    .font(.headline)
                Spacer(minLength: 8)
                if !card.subtitle.isEmpty {
                    Text(card.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(card.details.enumerated()), id: \.offset) { _, detail in
                Text(detail)
                    .font(.subheadline)
            }
            if card.details.isEmpty {
                Text(card.answer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: 340, alignment: .leading)
    }
}

/// Summarises recent training from the athlete's own server: sessions, adherence and volume.
@AppIntent(.tool)
struct TrainingOverviewToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Training Overview"
    static var description = IntentDescription(
        "Summarise recent training from your own server: sessions, adherence and training volume."
    )
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        let envelope = try await ReadOnlyIntentQuery.overview(windowWeeks: 4)
        let digest = OverviewDigest(envelope: envelope)
        let text = digest.dialog
        return .result(
            value: TrainingDigestCard(
                title: "Training overview",
                subtitle: digest.windowWeeks.map { "Last \($0) weeks" } ?? "",
                answer: text,
                details: digest.lines.prefix(4).map { "\($0.label): \($0.value)" }
            ),
            dialog: IntentDialog(stringLiteral: text)
        )
    }
}

/// Reports the athlete's most recent completed workout from the server.
@AppIntent(.tool)
struct LastWorkoutToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Last Workout"
    static var description = IntentDescription(
        "Report your most recent completed workout, what you trained last time, its date, recorded duration, working sets and main lifts."
    )
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        let summary = try await ReadOnlyIntentQuery.lastWorkout()
        let text = summary?.dialog ?? "You have no completed workouts yet."
        var details: [String]
        if let summary {
            details = [
                "Date: \(summary.occurredOn)",
                "Session: \(LastWorkoutSummary.label(summary.sessionType) ?? "not recorded")",
                "Duration: \(summary.durationMin.map(LastWorkoutSummary.minutesText) ?? "not recorded")",
                "Working sets: \(summary.workingSets.map(String.init) ?? "not recorded")",
            ]
            if let lifts = summary.mainLifts, !lifts.isEmpty {
                details.append("Main lifts: \(lifts.prefix(2).joined(separator: ", "))")
            }
        } else {
            details = []
        }
        return .result(
            value: TrainingDigestCard(
                title: "Last workout",
                subtitle: summary?.occurredOn ?? "",
                answer: text,
                details: details
            ),
            dialog: IntentDialog(stringLiteral: text)
        )
    }
}

/// Reports average session duration over a lookback window, including the sample size behind it.
@AppIntent(.tool)
struct AverageSessionDurationToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Average Session Time"
    static var description = IntentDescription(
        "Report average session time or workout duration, including how long your workouts are, using the last four weeks by default and giving the sample size."
    )
    static var openAppWhenRun = false

    @Parameter(
        title: "Weeks",
        description: "An optional lookback window from 1 to 52 weeks; omit it to use the four-week default.",
        default: 4,
        inclusiveRange: (lowerBound: 1, upperBound: 52)
    )
    var weeks: Int?

    static var parameterSummary: some ParameterSummary {
        Summary("Average session time over the last \(\.$weeks) weeks")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        let window = weeks ?? 4
        let envelope = try await ReadOnlyIntentQuery.overview(windowWeeks: window)
        let digest = AverageDurationDigest(envelope: envelope, weeks: window)
        let text = digest.dialog
        return .result(
            value: TrainingDigestCard(
                title: "Average session",
                subtitle: "Last \(window) \(window == 1 ? "week" : "weeks")",
                answer: text,
                details: digest.lines.map { "\($0.label): \($0.value)" }
            ),
            dialog: IntentDialog(stringLiteral: text)
        )
    }
}

/// Describes one exercise's strength trend and the session count behind it.
@AppIntent(.tool)
struct ExerciseProgressionToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Exercise Progression"
    static var description = IntentDescription(
        "Describe one exercise's strength trend from your own server, with the session count behind it."
    )
    static var openAppWhenRun = false

    @Parameter(
        title: "Exercise",
        description: "The exercise whose server-reported strength progression you want to review."
    )
    var exercise: ExerciseEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("How is \(\.$exercise) progressing?")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        guard let entity = exercise else {
            let text = "Name an exercise, for example your main lift."
            return .result(
                value: TrainingDigestCard(
                    title: "Exercise progression",
                    answer: text,
                    details: []
                ),
                dialog: IntentDialog(stringLiteral: text)
            )
        }
        let envelope = try await ReadOnlyIntentQuery.progression(exerciseID: entity.id)
        let digest = ProgressionDigest(envelope: envelope)
        let name = digest.exerciseDisplay ?? entity.name
        let text = digest.dialog(fallbackName: entity.name)
        var details: [String] = []
        if let direction = digest.direction {
            details.append("Trend: \(direction.capitalized)")
        }
        if let changeKg = digest.changeKg {
            details.append("Change: \((changeKg < 0 ? "-" : "+") + String(format: "%.1f kg", abs(changeKg)))")
        }
        if let sessions = digest.sessions {
            details.append("Sessions: \(sessions)")
        }
        return .result(
            value: TrainingDigestCard(
                title: "Progression",
                subtitle: name,
                answer: text,
                details: details
            ),
            dialog: IntentDialog(stringLiteral: text)
        )
    }
}

/// Reviews the last completed training week: sessions, working sets and the strongest movement.
@AppIntent(.tool)
struct WeeklyReviewToolIntent: AppIntent {
    static var title: LocalizedStringResource = "Weekly Review"
    static var description = IntentDescription(
        "Review your week by summarising the last completed training week: sessions, working sets and the strongest movement."
    )
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<TrainingDigestCard> & ProvidesDialog {
        let envelope = try await ReadOnlyIntentQuery.weeklyReview()
        let digest = WeeklyReviewDigest(envelope: envelope)
        let text = digest.dialog
        var details: [String] = []
        if let completed = digest.completedSessions {
            details.append(
                "Sessions: \(digest.targetSessions.map { "\(completed) of \($0)" } ?? String(completed))"
            )
        }
        if let sets = digest.workingSets {
            details.append("Working sets: \(sets)")
        }
        for row in digest.progression.prefix(2) {
            details.append(
                "\(row.display): \(row.changeKg.map { String(format: "%+.1f kg", $0) } ?? (row.direction ?? "no change"))"
            )
        }
        return .result(
            value: TrainingDigestCard(
                title: "Weekly review",
                subtitle: digest.weekStart,
                answer: text,
                details: details
            ),
            dialog: IntentDialog(stringLiteral: text)
        )
    }
}
