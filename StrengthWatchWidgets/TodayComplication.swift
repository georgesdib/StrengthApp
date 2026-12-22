import StrengthCore
import SwiftUI
import WidgetKit

/// The read-only Today complication (#56): accessory circular, rectangular and inline.
///
/// It renders only the last snapshot the watch app published to the App Group store: no
/// network call, no credential and no training decision happens here. The updated-at line
/// is shown so stale data reads as stale, and a ready/trained snapshot for an earlier day
/// falls back to "Open Strength" rather than claiming to be today's. There is no
/// `widgetURL`: the watch app registers no URL scheme, so a tap uses the default behaviour
/// and opens the watch app, which lands on Today or the running workout.
struct TodayComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: WatchTodayWidgetSnapshot.widgetKind,
            provider: TodayComplicationProvider()
        ) { entry in
            TodayComplicationView(entry: entry)
                .containerBackground(for: .widget) {
                    AccessoryWidgetBackground()
                }
        }
        .configurationDisplayName("Today")
        .description("The last Today status from Strength.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

/// One timeline entry: the snapshot as read, stamped with when the complication rendered it.
struct TodayComplicationEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchTodayWidgetSnapshot?
}

/// Reads the shared snapshot and nothing else. The timeline asks to be re-read hourly so
/// the updated-at line and the day rollover stay honest even when the watch app is not
/// opened; the watch app also reloads this timeline whenever it publishes a new snapshot.
struct TodayComplicationProvider: TimelineProvider {
    func placeholder(in context: Context) -> TodayComplicationEntry {
        TodayComplicationEntry(
            date: Date(),
            snapshot: WatchTodayWidgetSnapshot(
                updatedAt: Date(),
                serverDate: nil,
                state: .ready,
                sessionLabel: "Squat",
                exerciseCount: 5
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (TodayComplicationEntry) -> Void) {
        completion(entry())
    }

    func getTimeline(
        in context: Context,
        completion: @escaping (Timeline<TodayComplicationEntry>) -> Void
    ) {
        let now = Date()
        let nextHour = Calendar.current.date(byAdding: .hour, value: 1, to: now)
            ?? now.addingTimeInterval(3600)
        completion(Timeline(entries: [entry(at: now)], policy: .after(nextHour)))
    }

    private func entry(at date: Date = Date()) -> TodayComplicationEntry {
        let snapshot = WatchTodayWidgetSnapshotStore.appGroupDefaults
            .flatMap { WatchTodayWidgetSnapshotStore.load(from: $0) }
        return TodayComplicationEntry(date: date, snapshot: snapshot)
    }
}

/// Circular shows an icon and one short word, rectangular the headline with its detail and
/// the updated-at line, inline a single line of text.
private struct TodayComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: TodayComplicationEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Label(inlineText, systemImage: symbol)
            case .accessoryRectangular:
                rectangular
            default:
                circular
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var circular: some View {
        VStack(spacing: 1) {
            Image(systemName: symbol)
                .font(.headline)
            Text(shortText)
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(headline, systemImage: symbol)
                .font(.headline)
                .lineLimit(1)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(updatedLine)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var snapshot: WatchTodayWidgetSnapshot? { entry.snapshot }

    private var isPaused: Bool {
        snapshot?.state == .inProgress && snapshot?.isPaused == true
    }

    /// Nil when there is no snapshot, or the snapshot's ready/trained claim belongs to an
    /// earlier day: both read as the fallback, never as current.
    private var state: WatchTodayWidgetSnapshot.State? {
        guard let snapshot,
              !snapshot.isStale(onDeviceDate: Self.deviceDate(entry.date)) else { return nil }
        return snapshot.state
    }

    private var symbol: String {
        switch state {
        case .ready:
            return "figure.strengthtraining.traditional"
        case .inProgress:
            return isPaused ? "pause.circle.fill" : "figure.run"
        case .trained:
            return "checkmark.circle.fill"
        case .noPlan:
            return "moon.zzz"
        case .offline:
            return "wifi.slash"
        case .unpaired, nil:
            return "iphone.slash"
        }
    }

    private var shortText: String {
        switch state {
        case .ready:
            return "Ready"
        case .inProgress:
            return isPaused ? "Paused" : "Training"
        case .trained:
            return "Trained"
        case .noPlan:
            return "No plan"
        case .offline:
            return "Offline"
        case .unpaired:
            return "Unpaired"
        case nil:
            return "Open"
        }
    }

    private var headline: String {
        switch state {
        case .ready:
            return snapshot?.sessionLabel ?? "Session ready"
        case .inProgress:
            if isPaused {
                return snapshot?.sessionLabel.map { "\($0) paused" } ?? "Workout paused"
            }
            return snapshot?.sessionLabel ?? "Workout in progress"
        case .trained:
            return "Trained today"
        case .noPlan:
            return "No plan"
        case .offline:
            return "Offline"
        case .unpaired:
            return "Not paired"
        case nil:
            return "Open Strength"
        }
    }

    private var detail: String? {
        switch state {
        case .ready:
            guard let count = snapshot?.exerciseCount else { return "Ready to start" }
            return count == 1 ? "1 exercise · ready" : "\(count) exercises · ready"
        case .inProgress:
            if isPaused { return "Workout paused" }
            return "Workout in progress"
        case .trained:
            return snapshot?.sessionLabel
        case .noPlan:
            return "No workout today"
        case .offline:
            if let label = snapshot?.sessionLabel {
                return "Saved plan: \(label)"
            }
            return "Can't reach your server"
        case .unpaired:
            return "Pair on your iPhone"
        case nil:
            return snapshot == nil ? "No plan yet" : "Plan may be out of date"
        }
    }

    private var inlineText: String {
        switch state {
        case .ready:
            return snapshot?.sessionLabel.map { "\($0) ready" } ?? "Session ready"
        case .inProgress:
            if isPaused {
                return snapshot?.sessionLabel.map { "\($0) paused" } ?? "Workout paused"
            }
            return snapshot?.sessionLabel.map { "\($0) in progress" } ?? "Workout in progress"
        case .trained:
            return "Trained today"
        case .noPlan:
            return "No plan today"
        case .offline:
            return "Strength offline"
        case .unpaired:
            return "Strength not paired"
        case nil:
            return "Open Strength"
        }
    }

    /// Honest staleness: when the watch app last published, and the server date it belongs
    /// to when that is no longer today on this watch.
    private var updatedLine: String {
        guard let snapshot else { return "Not updated yet" }
        let updated = snapshot.updatedAt.formatted(date: .omitted, time: .shortened)
        if let serverDate = snapshot.serverDate,
           serverDate != Self.deviceDate(entry.date) {
            return "Updated \(updated) · for \(serverDate)"
        }
        return "Updated \(updated)"
    }

    private var accessibilityText: String {
        [headline, detail, updatedLine]
            .compactMap { $0 }
            .joined(separator: ". ")
    }

    private static func deviceDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
