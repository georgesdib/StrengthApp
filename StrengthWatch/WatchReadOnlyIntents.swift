import AppIntents
import Foundation
import StrengthCore
import StrengthIntents

/// Reports the athlete's most recent completed workout from the server.
struct WatchLastWorkoutIntent: AppIntent {
    static var title: LocalizedStringResource = "Last Workout"
    static var description = IntentDescription("Say when your latest workout was and how long it lasted.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = try await ReadOnlyIntentQuery.lastWorkout()
        guard let summary else {
            return IntentAnswer.text("You have no completed workouts yet.")
        }
        return IntentAnswer.text(summary.dialog)
    }
}

/// Summarises recent training from the server: sessions, adherence and volume.
struct WatchOverviewIntent: AppIntent {
    static var title: LocalizedStringResource = "Training Overview"
    static var description = IntentDescription("Summarise recent training: sessions, adherence and training volume.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let envelope = try await ReadOnlyIntentQuery.overview(windowWeeks: 4)
        return IntentAnswer.text(OverviewDigest(envelope: envelope).dialog)
    }
}

/// Summarises the last completed training week from the server.
struct WatchWeeklyReviewIntent: AppIntent {
    static var title: LocalizedStringResource = "Weekly Review"
    static var description = IntentDescription("Summarise the last completed training week.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let envelope = try await ReadOnlyIntentQuery.weeklyReview()
        return IntentAnswer.text(WeeklyReviewDigest(envelope: envelope).dialog)
    }
}

/// Describes one exercise's strength trend from the server.
struct WatchProgressionIntent: AppIntent {
    static var title: LocalizedStringResource = "Exercise Progression"
    static var description = IntentDescription("Describe one exercise's strength trend.")
    static var openAppWhenRun: Bool = false

    @Parameter(
        title: "Exercise",
        description: "The catalogue exercise whose strength trend you want."
    )
    var exercise: ExerciseEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let entity = exercise else {
            return IntentAnswer.text("Name an exercise, for example your main lift.")
        }
        let envelope = try await ReadOnlyIntentQuery.progression(exerciseID: entity.id)
        let digest = ProgressionDigest(envelope: envelope)
        return IntentAnswer.text(digest.dialog(fallbackName: entity.name))
    }
}

/// Watch phrases are declared here because App Shortcuts are per app target: the phone's do not
/// reach the watch. Watch Siri matches these phrases; it does not paraphrase them the way the phone
/// does, so each intent carries the wordings the owner actually says. Seven phrases in total keeps
/// well inside the ten-phrase cap.
struct WatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: WatchLastWorkoutIntent(),
            phrases: [
                "How long was my last workout in \(.applicationName)",
                "How did my last workout go in \(.applicationName)",
                "What did I train last time in \(.applicationName)",
            ],
            shortTitle: "Last workout",
            systemImageName: "figure.strengthtraining.traditional"
        )
        AppShortcut(
            intent: WatchOverviewIntent(),
            phrases: ["How is my training going in \(.applicationName)"],
            shortTitle: "Training overview",
            systemImageName: "chart.bar"
        )
        AppShortcut(
            intent: WatchWeeklyReviewIntent(),
            phrases: [
                "Weekly review in \(.applicationName)",
                "Review my week in \(.applicationName)",
            ],
            shortTitle: "Weekly review",
            systemImageName: "calendar"
        )
        AppShortcut(
            intent: WatchProgressionIntent(),
            phrases: ["Exercise progression in \(.applicationName)"],
            shortTitle: "Exercise progression",
            systemImageName: "chart.line.uptrend.xyaxis"
        )
    }
}
