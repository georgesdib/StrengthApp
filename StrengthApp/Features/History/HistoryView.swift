import SwiftUI
import StrengthCore

/// The history tab listing completed sessions from the server, newest first.
struct HistoryView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                if let error = model.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Button("Try again") {
                            Task { await model.loadHistory(reset: true) }
                        }
                    }
                }

                if model.sessions.isEmpty {
                    if model.isLoadingHistory {
                        HStack {
                            Spacer()
                            ProgressView("Loading history…")
                            Spacer()
                        }
                    } else if model.errorMessage == nil {
                        ContentUnavailableView(
                            "No sessions yet",
                            systemImage: "clock",
                            description: Text(
                                "Completed sessions will appear here once the server has them."
                            )
                        )
                    }
                } else {
                    ForEach(model.sessions) { session in
                        NavigationLink {
                            HistoryDetailView(model: model, sessionID: session.sessionId)
                        } label: {
                            HistoryRow(session: session)
                        }
                    }
                    if model.hasMoreHistory {
                        Button {
                            Task { await model.loadMoreHistory() }
                        } label: {
                            HStack {
                                Spacer()
                                if model.isLoadingHistory {
                                    ProgressView()
                                } else {
                                    Text("Load more")
                                }
                                Spacer()
                            }
                        }
                        .disabled(model.isLoadingHistory)
                    }
                }
            }
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await model.loadHistory(reset: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.isLoadingHistory)
                    .accessibilityLabel("Refresh history")
                }
            }
            .refreshable { await model.loadHistory(reset: true) }
            .task {
                if !model.hasLoadedHistory {
                    await model.loadHistory(reset: true)
                }
            }
        }
    }
}

/// One session's summary row: date, type, set count, tonnage and main lifts.
private struct HistoryRow: View {
    let session: HistorySession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(session.occurredOn)
                    .font(.headline)
                Spacer()
                Text(Self.sessionLabel(session.sessionType))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let sets = session.setCount {
                    Text("\(sets) set\(sets == 1 ? "" : "s")")
                }
                if let tonnage = session.tonnageKg, tonnage > 0 {
                    Text("\(Int(tonnage.rounded()).formatted()) kg")
                }
                if let duration = session.durationMin, duration > 0 {
                    Text("\(Int(duration.rounded())) min")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let lifts = session.mainLifts, !lifts.isEmpty {
                Text(lifts.map(Self.liftLabel).joined(separator: ", "))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    nonisolated private static func sessionLabel(_ type: String?) -> String {
        guard let type, !type.isEmpty, type != "unknown" else { return "Session" }
        return type.capitalized
    }

    nonisolated private static func liftLabel(_ exerciseId: String) -> String {
        exerciseId
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

/// One past session in full: recorded sets, execution analytics, the narrative report and critique.
struct HistoryDetailView: View {
    @ObservedObject var model: AppModel
    let sessionID: String
    @State private var detail: HistoryDetail?
    @State private var execution: ExecutionAnalyticsResponse?
    @State private var executionUnavailable = false
    @State private var error: String?
    @State private var isLoading = false
    /// One sheet binding: two independent `.sheet(isPresented:)` modifiers on the same view are
    /// unreliable, and the report needs its workout id anyway.
    private enum DetailSheet: Identifiable {
        case report(String)
        case critique

        var id: String {
            switch self {
            case .report(let workoutId): return "report-\(workoutId)"
            case .critique: return "critique"
            }
        }
    }

    @State private var activeSheet: DetailSheet?

    var body: some View {
        List {
            if let error {
                Section {
                    Text(error)
                        .foregroundStyle(.red)
                    Button("Try again") { Task { await load() } }
                }
            }
            if let detail {
                Section("Session") {
                    LabeledContent("Date", value: detail.occurredOn)
                    LabeledContent("Type", value: Self.sessionLabel(detail.sessionType ?? detail.workoutLabel))
                    LabeledContent("Duration", value: Self.durationLabel(detail))
                    LabeledContent("Sets", value: "\(detail.setCount ?? 0)")
                    if let tonnage = detail.tonnageKg, tonnage > 0 {
                        LabeledContent("Tonnage", value: "\(Int(tonnage.rounded()).formatted()) kg")
                    }
                    if let lifts = detail.mainLifts, !lifts.isEmpty {
                        LabeledContent("Main lifts", value: lifts.map(Self.liftLabel).joined(separator: ", "))
                    }
                    if let heartRate = detail.heartRate?.summary {
                        LabeledContent("Heart rate", value: heartRate)
                    }
                    if let recovery = detail.hrRecovery?.finalSet?.summary {
                        LabeledContent("Final-set recovery", value: recovery)
                    }
                }
                Section("Coaching report") {
                    if let workoutId = detail.workoutId, !workoutId.isEmpty {
                        Button {
                            activeSheet = .report(workoutId)
                        } label: {
                            Label("View session report", systemImage: "doc.text.magnifyingglass")
                        }
                        .accessibilityIdentifier("history-view-report")
                    } else {
                        Text("No coaching report is available for an imported session without a workout record.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        activeSheet = .critique
                    } label: {
                        Label("Critique Workout", systemImage: "text.bubble")
                    }
                    .accessibilityIdentifier("history-critique-workout")
                }
                executionSection
                Section("Outline") {
                    if groupedSets.isEmpty {
                        Text("No set detail recorded.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(groupedSets.enumerated()), id: \.offset) { _, exercise in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(Self.liftLabel(exercise.0))
                                        .font(.headline)
                                    Spacer(minLength: 8)
                                    if let summary = heartRateByExercise[exercise.0]?.summary {
                                        Text(summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.trailing)
                                    }
                                }
                                ForEach(exercise.1) { set in
                                    Text(set.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else if isLoading {
                HStack {
                    Spacer()
                    ProgressView("Loading workout…")
                    Spacer()
                }
            }
        }
        .navigationTitle("Workout")
        .task { await load() }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .report(let workoutId):
                WorkoutReportView(model: model, workoutId: workoutId)
            case .critique:
                WorkoutCritiqueView(model: model, sessionID: sessionID)
            }
        }
    }

    @ViewBuilder
    private var executionSection: some View {
        if let execution {
            Section("Execution") {
                if execution.events.isEmpty {
                    Text("No execution events were recorded for this workout. Set and rest timing is unavailable.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Active lifting", value: Self.secondsLabel(execution.summary.activeLiftingS))
                    LabeledContent("Recorded rest", value: Self.secondsLabel(execution.summary.recordedRecoveryS))
                    LabeledContent("Exercise transitions", value: Self.secondsLabel(execution.summary.exerciseTransitionS))
                    LabeledContent("Total elapsed", value: Self.secondsLabel(execution.totalElapsedS))
                    LabeledContent("Events", value: "\(execution.dataQuality.eventCount)")
                    if let started = execution.dataQuality.setStartedEvents,
                       let completed = execution.dataQuality.setCompletedEvents,
                       started > completed {
                        Text("\(started - completed) set start(s) have no completion timestamp; their duration is unavailable.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let started = execution.dataQuality.restStartedEvents,
                       let ended = execution.dataQuality.restEndedEvents,
                       started > ended {
                        Text("\(started - ended) rest start(s) have no end timestamp; their duration is unavailable.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        } else if executionUnavailable {
            Section("Execution") {
                Text("Execution timing is unavailable for this workout. Historical workouts without execution events are not backfilled.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var heartRateByExercise: [String: HistoryExerciseHeartRate] {
        var result: [String: HistoryExerciseHeartRate] = [:]
        for item in detail?.exerciseHeartRates ?? [] {
            result[item.exerciseId] = item
        }
        return result
    }

    private var groupedSets: [(String, [HistoryDetailSet])] {
        var order: [String] = []
        var groups: [String: [HistoryDetailSet]] = [:]
        for set in detail?.sets ?? [] {
            if groups[set.exerciseId] == nil { order.append(set.exerciseId) }
            groups[set.exerciseId, default: []].append(set)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            detail = try await model.historyDetail(sessionID: sessionID)
            do {
                execution = try await model.executionAnalytics(workoutId: sessionID)
            } catch {
                execution = nil
                executionUnavailable = true
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated private static func secondsLabel(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    nonisolated private static func sessionLabel(_ type: String?) -> String {
        guard let type, !type.isEmpty, type != "unknown" else { return "Session" }
        return type.capitalized
    }

    nonisolated private static func liftLabel(_ exerciseId: String) -> String {
        exerciseId.replacingOccurrences(of: "_", with: " ").capitalized
    }

    nonisolated private static func durationLabel(_ detail: HistoryDetail) -> String {
        guard let duration = detail.durationMin, duration > 0 else { return "Not recorded" }
        let value = "\(Int(duration.rounded())) min"
        guard let basis = detail.durationBasis, !basis.isEmpty else { return value }
        return "\(value) (\(basis))"
    }
}
