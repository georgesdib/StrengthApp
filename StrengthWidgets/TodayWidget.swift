import StrengthCore
import SwiftUI
import WidgetKit

/// The read-only Home Screen Today widget (#55).
///
/// It renders only the last snapshot the app published to the App Group store: no network call,
/// no model call and no training decision happens here. The updated-at line is always shown so
/// stale data reads as stale, and a tap opens Today through the app's deep-link route.
struct TodayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: TodayWidgetSnapshot.widgetKind, provider: TodayWidgetProvider()) { entry in
            TodayWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(AppRoute.today.url)
        }
        .configurationDisplayName("Today")
        .description("The last Today state and coaching cue from Strength.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

/// One timeline entry: the snapshot as read, stamped with when the widget rendered it.
struct TodayWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: TodayWidgetSnapshot?
}

/// Reads the shared snapshot and nothing else. The timeline asks to be re-read hourly so the
/// updated-at line and the day rollover stay honest even when the app is not opened; the app
/// also reloads this timeline whenever it publishes a new snapshot.
struct TodayWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> TodayWidgetEntry {
        TodayWidgetEntry(
            date: Date(),
            snapshot: TodayWidgetSnapshot.make(
                inputs: TodayWidgetSnapshotInputs(
                    serverDate: "2026-12-22",
                    coaching: CoachingCue(
                        title: "Keep the session as written",
                        body: "The plan already accounts for the week so far."
                    ),
                    plannedLabel: "Squat",
                    plannedExerciseCount: 5
                ),
                updatedAt: Date()
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (TodayWidgetEntry) -> Void) {
        completion(entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TodayWidgetEntry>) -> Void) {
        let now = Date()
        let nextHour = Calendar.current.date(byAdding: .hour, value: 1, to: now)
            ?? now.addingTimeInterval(3600)
        completion(Timeline(entries: [entry(at: now)], policy: .after(nextHour)))
    }

    private func entry(at date: Date = Date()) -> TodayWidgetEntry {
        let snapshot = TodayWidgetSnapshotStore.appGroupDefaults
            .flatMap { TodayWidgetSnapshotStore.load(from: $0) }
        return TodayWidgetEntry(date: date, snapshot: snapshot)
    }
}

/// Small shows the state and session; medium adds the coaching cue body. Both end with the
/// updated-at line.
private struct TodayWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: TodayWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Today", systemImage: "figure.strengthtraining.traditional")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            Text(headline)
                .font(.headline)
                .lineLimit(2)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(family == .systemMedium ? 2 : 1)
            }
            if family == .systemMedium, let cueBody {
                Text(cueBody)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Spacer(minLength: 0)
            Text(updatedLine)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private var snapshot: TodayWidgetSnapshot? { entry.snapshot }

    private var isPaused: Bool {
        snapshot?.state == .inProgress && snapshot?.isPaused == true
    }

    private var headline: String {
        switch snapshot?.state {
        case .ready:
            return snapshot?.sessionLabel ?? "Session ready"
        case .inProgress:
            if isPaused {
                return snapshot?.activeWorkoutLabel.map { "\($0) paused" } ?? "Workout paused"
            }
            return snapshot?.activeWorkoutLabel ?? "Workout in progress"
        case .trained:
            return "Trained today"
        case .noSession:
            return "No session yet"
        case .unavailable, nil:
            return "Today unavailable"
        }
    }

    private var detail: String? {
        guard let snapshot else { return "Open Strength to refresh." }
        switch snapshot.state {
        case .ready:
            guard let count = snapshot.exerciseCount else { return "Ready to start" }
            return count == 1 ? "1 exercise · ready" : "\(count) exercises · ready"
        case .inProgress:
            if isPaused { return "Workout paused" }
            if let startedAt = snapshot.activeWorkoutStartedAt {
                return "In progress · started \(startedAt.formatted(date: .omitted, time: .shortened))"
            }
            return "Workout in progress"
        case .trained:
            return snapshot.sessionLabel ?? snapshot.coachingTitle
        case .noSession:
            return snapshot.coachingTitle ?? "Open Strength to request a session."
        case .unavailable:
            return snapshot.coachingTitle ?? "Open Strength to refresh."
        }
    }

    /// The cue body only earns its space when the headline is not already the cue title.
    private var cueBody: String? {
        guard let snapshot, snapshot.state != .inProgress else { return nil }
        return snapshot.coachingBody
    }

    /// Honest staleness: when the app last published, and the server date it belongs to when
    /// that is no longer today on this device.
    private var updatedLine: String {
        guard let snapshot else { return "Not updated yet" }
        let updated = snapshot.updatedAt.formatted(date: .abbreviated, time: .shortened)
        if let serverDate = snapshot.serverDate, serverDate != Self.deviceDate(entry.date) {
            return "Updated \(updated) · for \(serverDate)"
        }
        return "Updated \(updated)"
    }

    private static func deviceDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
