import SwiftUI
import StrengthCore
import StrengthIntelligence

/// The progress tab: the server's training overview, per-exercise progression and cardio activity.
struct ProgressDashboardView: View {
    @ObservedObject var model: AppModel
    @State private var weeks = 8
    @State private var overviewEnvelope: IntelligenceEnvelope?
    @State private var overviewError: String?

    private func loadOverview() async {
        do {
            overviewEnvelope = try await model.loadOverviewEnvelope()
        } catch {
            overviewError = (error as? LocalizedError)?.errorDescription
                ?? "The overview could not be loaded."
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let error = model.progressError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Button("Try again") {
                            Task { await model.loadProgress(weeks: weeks) }
                        }
                    }
                }

                Section {
                    Picker("Window", selection: $weeks) {
                        ForEach([4, 8, 12, 26, 52], id: \.self) { value in
                            Text("\(value) weeks").tag(value)
                        }
                    }
                    .onChange(of: weeks) { _, value in
                        Task { await model.loadProgress(weeks: value) }
                    }
                }

                if model.bootstrap?.capabilities.intelligenceRead == true {
                    Section("Intelligence") {
                        NavigationLink("Cardio activity") {
                            CardioOverviewView(model: model)
                        }
                        NavigationLink("Weekly review") {
                            WeeklyReviewView(
                                model: model.makeWeeklyReviewModel(),
                                narrative: model.narrativeEnabled
                                    ? model.makeNarrativeGenerator() : nil,
                                detail: model.narrativeDetail
                            )
                        }
                        if model.chatEnabled {
                            NavigationLink("Chat") {
                                TrainingChatView(model: model)
                            }
                            .accessibilityIdentifier("training-chat-link")
                        }
                    }
                }

                if model.narrativeEnabled,
                   model.bootstrap?.capabilities.intelligenceRead == true {
                    Section("Explanation") {
                        if let envelope = overviewEnvelope {
                            NarrativePanel(
                                context: .overview(envelope, detail: model.narrativeDetail),
                                generator: model.makeNarrativeGenerator()
                            )
                        } else {
                            Button("Explain the last four weeks") {
                                Task { await loadOverview() }
                            }
                            .accessibilityIdentifier("explain-overview")
                            if let overviewError {
                                Text(overviewError)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let progress = model.progress {
                    Section("Coverage") {
                        LabeledContent("Sessions", value: "\(progress.coverage.sessions)")
                        LabeledContent("With session RPE", value: "\(progress.coverage.withSrpe)")
                        LabeledContent("Coverage", value: String(format: "%.1f%%", progress.coverage.pct))
                    }

                    Section("Performance") {
                        LabeledContent("Observations", value: "\(progress.performance.n)")
                        if let latest = progress.performance.latest {
                            LabeledContent("Latest ratio", value: String(format: "%.2f on %@", latest.ratio, latest.date))
                        } else {
                            Text("No comparable performance points in this window.")
                                .foregroundStyle(.secondary)
                        }
                        if let median = progress.performance.medianRatio {
                            LabeledContent("Median ratio", value: String(format: "%.2f", median))
                        }
                        ForEach(progress.performance.points.suffix(5)) { point in
                            HStack {
                                Text(point.date)
                                Spacer()
                                Text(String(format: "%.2f", point.ratio))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                        }
                    }

                    Section("Weekly volume") {
                        if progress.volume.isEmpty {
                            Text("No volume rows in this window.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(progress.volume) { row in
                                HStack {
                                    Text(row.pattern.replacingOccurrences(of: "_", with: " ").capitalized)
                                    Spacer()
                                    Text(String(format: "%.1f sets", row.average))
                                        .foregroundStyle(.secondary)
                                    Text(row.status)
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }

                    Section("Attendance") {
                        LabeledContent("Window", value: "\(progress.attendance.from) to \(progress.attendance.to)")
                        LabeledContent("Completed", value: "\(progress.attendance.completed)")
                        if let target = progress.attendance.target {
                            LabeledContent("Target", value: "\(target)")
                        }
                        if let pct = progress.attendance.pct {
                            LabeledContent("Completion", value: String(format: "%.1f%%", pct))
                        }
                        if let note = progress.attendance.note, !note.isEmpty {
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }

                    Section("Symptoms") {
                        if let symptoms = progress.symptoms, !symptoms.isEmpty {
                            ForEach(symptoms) { row in
                                HStack {
                                    Text(row.date)
                                    Text(row.regionLabel)
                                    Spacer()
                                    Text(row.severity)
                                        .foregroundStyle(.secondary)
                                }
                                .font(.callout)
                            }
                        } else {
                            Text("None logged.")
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let note = progress.note, !note.isEmpty {
                        Section {
                            Text(note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else if model.isLoadingProgress {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView("Loading progress…")
                            Spacer()
                        }
                    }
                } else {
                    Section {
                        ContentUnavailableView(
                            "No progress data yet",
                            systemImage: "chart.line.uptrend.xyaxis",
                            description: Text("Completed sessions will appear here.")
                        )
                    }
                }
            }
            .navigationTitle("Progress")
            .refreshable { await model.loadProgress(weeks: weeks) }
            .task {
                if !model.hasLoadedProgress {
                    await model.loadProgress(weeks: weeks)
                }
            }
        }
    }
}
