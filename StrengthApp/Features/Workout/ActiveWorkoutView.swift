import SwiftUI
import UIKit
import StrengthCore
import StrengthIntelligence

/// Identifies the workout whose report sheet is presented.
private struct WorkoutReportTarget: Identifiable {
    let id: String
}

/// The live workout screen for a workout this phone is recording: execution rows, set capture and
/// the finish or abandon flow.
struct ActiveWorkoutView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var pause: PauseCoordinator
    @ObservedObject private var offline: OfflineCaptureCoordinator
    @ObservedObject private var mutations: PendingMutationCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var exerciseId = ""
    @State private var selectedPlanItemIndex: Int?
    @State private var addError: String?

    @State private var rpe: Int? = 7
    @State private var productivity: Int? = nil
    @State private var durationText = ""
    @State private var notes = ""
    @State private var finishOperation = OperationKey<CompleteWorkoutRequest>()
    @State private var finishLocked = false
    @State private var finishError: String?

    @State private var abandonKey = UUID().uuidString.lowercased()
    @State private var confirmingAbandon = false
    @State private var abandonError: String?
    @State private var substituteTarget: ExecutionTarget?
    @State private var additionTarget: ExecutionTarget?
    /// The exercise picked for extra work, waiting for the athlete's reps and RIR.
    @State private var extraWorkTarget: ExtraWorkTarget?
    @State private var executionError: String?
    @StateObject private var drafts = WorkoutDraftStore()
    @State private var otherExerciseId: String?
    @State private var showingOtherExercisePicker = false
    @State private var reportTarget: WorkoutReportTarget?
    @State private var finishAcknowledged = false
    @State private var showingFinish = false
    /// The workout whose report opens once the finish sheet has closed, so the two presentations
    /// never race each other.
    @State private var reportAfterFinish: String?
    @ObservedObject private var liveActivity = WorkoutLiveActivityController.shared

    init(model: AppModel) {
        _model = ObservedObject(wrappedValue: model)
        _pause = ObservedObject(wrappedValue: model.pause)
        _offline = ObservedObject(wrappedValue: model.offline)
        _mutations = ObservedObject(wrappedValue: model.mutations)
    }

    private var workout: WorkoutDetail? { model.activeWorkout }

    private var exerciseOptions: [String] {
        guard let workout else { return [] }
        let planned = (workout.plan?.items ?? []).compactMap(\.exerciseId)
        let logged = (workout.sets ?? []).map(\.exerciseId)
        return Array(Set(planned + logged)).sorted()
    }

    private var planChoices: [PlanItemChoice] {
        workout?.plan?.choices(for: exerciseId) ?? []
    }

    var body: some View {
        Group {
                if let workout {
                    Form {
                        if offline.captureActive {
                            Section("Offline capture") {
                                Label(
                                    offline.isOffline ? "Offline — saved on this phone" : "Pending server acknowledgement",
                                    systemImage: offline.isOffline ? "wifi.slash" : "clock.arrow.circlepath"
                                )
                                .foregroundStyle(.orange)
                                Text("\(offline.pendingCount) queued operation\(offline.pendingCount == 1 ? "" : "s"). These are not server-confirmed yet.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                if let error = offline.syncError {
                                    Text(error).font(.caption).foregroundStyle(.red)
                                }
                                if offline.isSyncing {
                                    HStack { ProgressView(); Text("Syncing…") }
                                } else {
                                    Button("Sync now") {
                                        Task { await model.syncOfflineCapture() }
                                    }
                                }
                            }
                        }

                        if let error = offline.persistenceError {
                            Section("Offline capture write failed") {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                        if let error = offline.telemetryError {
                            Section("Execution timing") {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Section("Workout") {
                            LabeledContent("Session", value: Self.label(workout.sessionType ?? "workout"))
                            LabeledContent("Date", value: workout.forDate ?? "—")
                            LabeledContent("Status", value: Self.label(workout.status))
                            if let startedAt = workout.startedAt.flatMap(ServerClock.parse) {
                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    LabeledContent(
                                        pause.isPaused ? "Elapsed (paused)" : "Elapsed",
                                        value: Self.elapsedLabel(Int(
                                            pause.activeElapsedSeconds(
                                                startedAt: startedAt, at: context.date
                                            )
                                        ))
                                    )
                                    .monospacedDigit()
                                }
                            } else if let elapsed = workout.elapsedSeconds {
                                LabeledContent("Elapsed", value: Self.durationLabel(elapsed))
                            }
                        }

                        Section(pause.isPaused ? "Paused" : "Pause") {
                            if pause.isPaused {
                                Label("Workout paused", systemImage: "pause.circle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityIdentifier("workout-paused")
                                Text(pause.pausedCopy)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if pause.canControl {
                                Button {
                                    if pause.isPaused {
                                        pause.resume()
                                    } else {
                                        pause.pause()
                                    }
                                } label: {
                                    Label(
                                        pause.isPaused ? "Resume workout" : "Pause workout",
                                        systemImage: pause.isPaused ? "play.circle" : "pause.circle"
                                    )
                                }
                                .accessibilityIdentifier(
                                    pause.isPaused ? "resume-workout" : "pause-workout"
                                )
                                .disabled(model.isSaving)
                                if !pause.isPaused {
                                    Text("Pausing freezes the elapsed clock and any rest timer. Paused time does not count as training time.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            } else if !pause.isPaused {
                                Text("Pause and resume work from either device while they are connected.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let problem = liveActivity.lastProblem {
                            Section("Workout card") {
                                Label(problem, systemImage: "rectangle.on.rectangle.slash")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                                    .accessibilityIdentifier("workout-card-problem")
                                Button("Check again") {
                                    model.retryWorkoutCard()
                                }
                                .font(.footnote)
                            }
                        }

                        if let rejection = mutations.executionChangeRejection,
                           rejection.workoutID == workout.workoutId {
                            Section("Plan change not applied") {
                                Text(rejection.message)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                Text("The session keeps the sets already recorded. Discard the change to return to the server's plan, or dismiss this message to keep the row visible as unresolved.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                HStack {
                                    Button("Discard change", role: .destructive) {
                                        Task { await mutations.discardRejectedExecutionChanges() }
                                    }
                                    .disabled(model.isSaving)
                                    Button("Dismiss") {
                                        mutations.dismissExecutionChangeRejection()
                                    }
                                }
                            }
                            .accessibilityIdentifier("execution-change-rejection")
                        }

                        if !model.pendingExecutionChanges.isEmpty {
                            Section("Pending plan change") {
                                Text("Queued on this phone. It is not on the server yet.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                ForEach(model.pendingExecutionChanges) { entry in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.kind.label)
                                            .font(.subheadline)
                                        Text("Queued \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        HStack {
                                            Button("Retry now") {
                                                Task { await mutations.retryPendingMutations() }
                                            }
                                            .disabled(mutations.isRecovering || model.isSaving)
                                            Button("Discard", role: .destructive) {
                                                mutations.discardPendingMutation(entry)
                                            }
                                            .disabled(mutations.isRecovering || model.isSaving)
                                        }
                                        .font(.caption)
                                    }
                                }
                            }
                            .accessibilityIdentifier("pending-plan-change")
                        }

                        if !model.conflictedExecutionChanges.isEmpty {
                            Section("Plan change needs attention") {
                                Text(
                                    "This change could not be confirmed and cannot be retried. The session kept the sets already recorded; discard the entry if the plan on screen is correct."
                                )
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                ForEach(model.conflictedExecutionChanges) { entry in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.kind.label)
                                            .font(.subheadline)
                                        Text("Conflict · \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Button("Discard", role: .destructive) {
                                            mutations.discardPendingMutation(entry)
                                        }
                                        .disabled(mutations.isRecovering || model.isSaving)
                                        .font(.caption)
                                    }
                                }
                            }
                            .accessibilityIdentifier("conflicted-plan-change")
                        }

                        if !model.blockingPendingMutations.isEmpty {
                            Section("Pending write") {
                                Text("A request was sent but not confirmed. Retry or discard it before another write.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                ForEach(model.blockingPendingMutations) { entry in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.kind.label)
                                            .font(.subheadline)
                                        Text("\(entry.state == .conflict ? "Conflict" : "Awaiting confirmation") · \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        HStack {
                                            Button("Retry now") {
                                                Task { await mutations.retryPendingMutations() }
                                            }
                                            .disabled(mutations.isRecovering || model.isSaving)
                                            Button("Discard", role: .destructive) {
                                                mutations.discardPendingMutation(entry)
                                            }
                                            .disabled(mutations.isRecovering || model.isSaving)
                                        }
                                        .font(.caption)
                                    }
                                }
                            }
                            .accessibilityIdentifier("pending-write")
                        }

                        Section {
                            let planItems = workout.plan?.items ?? []
                            ForEach(Array(planItems.enumerated()), id: \.offset) { index, item in
                                let exercise = item.exerciseId ?? ""
                                let identity = item.orderIndex ?? index
                                let row = model.executionRow(forPlanIndex: identity)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(Self.label(row?.exerciseId ?? (exercise.isEmpty ? "exercise" : exercise)))
                                            .font(.headline)
                                        Spacer()
                                        if let sets = row?.sets ?? item.sets {
                                            Text(String(sets) + " sets")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        Menu {
                                            Button("Substitute exercise…") {
                                                substituteTarget = ExecutionTarget(
                                                    id: identity,
                                                    exerciseId: row?.exerciseId ?? exercise
                                                )
                                            }
                                            .disabled(
                                                model.isSaving || pause.isPaused || exercise.isEmpty
                                                    || (workout.sets ?? []).contains {
                                                        $0.planItemIndex == identity
                                                            || $0.substitutesPlanItemIndex == identity
                                                    }
                                            )
                                            Button("Add extra work after…") {
                                                additionTarget = ExecutionTarget(
                                                    id: identity,
                                                    exerciseId: row?.exerciseId ?? exercise
                                                )
                                            }
                                            .disabled(model.isSaving || pause.isPaused || exercise.isEmpty)
                                        } label: {
                                            Image(systemName: "ellipsis.circle")
                                                .accessibilityLabel("Exercise options")
                                        }
                                        .disabled(model.isSaving)
                                    }
                                    if let groups = row?.groups, !groups.isEmpty {
                                        // One row per planned group, in order; the item-level
                                        // summary is not shown so a top set and its back-off
                                        // stay distinct.
                                        VStack(alignment: .leading, spacing: 1) {
                                            ForEach(Array(groups.enumerated()), id: \.offset) {
                                                groupIndex, group in
                                                Text(group.rowLabel)
                                                    .accessibilityIdentifier(
                                                        "plan-group-\(index)-\(groupIndex)"
                                                    )
                                            }
                                            if let velocity = row?.velocityTargetLabel
                                                ?? item.velocityTargetLabel {
                                                Text("target " + velocity)
                                            }
                                            if let note = row?.topSetNote {
                                                Text(note)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if model.isExerciseActive(
                                                planItemIndex: identity,
                                                exerciseId: row?.exerciseId ?? exercise
                                            ) {
                                                Label("In progress", systemImage: "timer")
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    } else {
                                        HStack(spacing: 8) {
                                            Text(row?.repsLabel ?? item.repsLabel)
                                            Text(row?.loadLabel ?? item.loadLabel)
                                            Text(row?.effortLabel ?? item.effortLabel)
                                            if let velocity = row?.velocityTargetLabel
                                                ?? item.velocityTargetLabel {
                                                Text("target " + velocity)
                                            }
                                            if let note = row?.topSetNote {
                                                Text(note)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if model.isExerciseActive(
                                                planItemIndex: identity,
                                                exerciseId: row?.exerciseId ?? exercise
                                            ) {
                                                Label("In progress", systemImage: "timer")
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    if let row, row.kind == .substituted {
                                        Text(
                                            "Changed on this phone"
                                                + (row.plannedExerciseId.map { " from " + Self.label($0) } ?? "")
                                        )
                                        .font(.caption2)
                                        .foregroundStyle(.blue)
                                        .accessibilityIdentifier("substituted-" + String(index))
                                    }
                                    if let note = row?.localStateNote {
                                        Text(note)
                                            .font(.caption2)
                                            .foregroundStyle(
                                                row?.change?.localState == "rejected" ? .red : .orange
                                            )
                                            .accessibilityIdentifier("execution-local-state-" + String(index))
                                    }
                                    NavigationLink {
                                        ExerciseWorkoutView(
                                            model: model,
                                            exerciseId: row?.exerciseId ?? exercise,
                                            planIndex: index,
                                            row: row,
                                            substitutesPlanItemIndex: row?.substitutesPlanItemIndex,
                                            drafts: drafts
                                        )
                                    } label: {
                                        Label("Open sets", systemImage: "list.bullet")
                                            .font(.caption)
                                    }
                                    .accessibilityIdentifier("open-exercise-" + String(index))
                                }
                                .padding(.vertical, 2)
                            }
                            if let error = executionError {
                                Text(error)
                                    .foregroundStyle(.red)
                                    .accessibilityIdentifier("execution-change-error")
                            }
                        } header: {
                            Text("Plan")
                        }

                        if !model.unlinkedWatchSets.isEmpty {
                            Section("Sets outside the plan") {
                                Text("These sets are saved but are not attached to a plan item. This normally means the Apple Watch recorded them before a plan change reached it.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                ForEach(model.unlinkedWatchSets) { set in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(Self.label(set.exerciseId))
                                            .font(.subheadline)
                                        Text("Set \(set.setIndex ?? 0) · \(set.summary)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .accessibilityIdentifier("unlinked-watch-sets")
                        }

                        let additions = model.executionRows.filter { $0.kind == .added }
                        if !additions.isEmpty {
                            Section("Extra work") {
                                ForEach(additions) { row in
                                    NavigationLink {
                                        ExerciseWorkoutView(
                                            model: model,
                                            exerciseId: row.exerciseId,
                                            planIndex: nil,
                                            row: row,
                                            drafts: drafts
                                        )
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(Self.label(row.exerciseId))
                                            Text(row.repsLabel + " · " + row.loadLabel)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }

                        Section("Outside the plan") {
                            Button {
                                showingOtherExercisePicker = true
                            } label: {
                                Label("Log an exercise not in the plan", systemImage: "plus.circle")
                            }
                            .disabled(model.isSaving || pause.isPaused)
                            .accessibilityIdentifier("log-outside-exercise")
                            Text("The set is recorded as performed work without changing the prescription.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        Section("Logged sets") {
                            let sets = workout.sets ?? []
                            if sets.isEmpty {
                                Text("No sets logged yet.")
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(sets) { set in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(Self.label(set.exerciseId))
                                                .font(.subheadline)
                                            Spacer()
                                            Text(set.loadLabel)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        HStack(spacing: 8) {
                                            Text("\(set.reps ?? 0) reps")
                                            if let rir = set.rir {
                                                Text("RIR \(rir)")
                                            }
                                            if let velocity = set.velocityLabel {
                                                Text(velocity)
                                            }
                                            if set.isPendingLocal {
                                                Text("Pending")
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        if set.isPendingLocal, let localId = set.setId {
                                            Button("Remove pending set", role: .destructive) {
                                                Task { await removePendingSet(localId) }
                                            }
                                            .font(.caption)
                                            .disabled(model.isSaving || pause.isPaused)
                                        }
                                        if let summary = set.repSummary {
                                            Text("Per-rep \(summary.count) reps · \(String(format: "%.2f", summary.first)) → \(String(format: "%.2f", summary.last)) m/s · loss \(String(format: "%.2f", summary.lossAbs)) m/s")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        if let detail = set.repsDetail, !detail.reps.isEmpty {
                                            DisclosureGroup("Rep velocities") {
                                                ForEach(detail.reps) { rep in
                                                    Text("Rep \(rep.repIndex): \(String(format: "%.2f", rep.velocityMps)) m/s")
                                                        .font(.caption)
                                                }
                                            }
                                            .font(.caption)
                                        }
                                    }
                                }
                            }
                            if let forms = workout.forms, !forms.isEmpty {
                                ForEach(forms) { form in
                                    Text("\(Self.label(form.exerciseId)): form \(form.rating)/5")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Section("Finish") {
                            if finishLocked {
                                Text("The finish response was lost. Retry the same finish; editing is locked until the server state is known.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Text(
                                "Session RPE and productivity are asked before the session is sent."
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            Button {
                                finishError = nil
                                showingFinish = true
                            } label: {
                                HStack {
                                    Spacer()
                                    Text(finishLocked ? "Retry finish" : "Finish workout")
                                    Spacer()
                                }
                            }
                            .accessibilityIdentifier("finish-workout")
                            .disabled(model.isSaving || pause.isPaused)
                            if pause.isPaused {
                                Text(pause.pausedCopy)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let error = finishError, !showingFinish {
                                Text(error).foregroundStyle(.red)
                            }
                        }

                        Section {
                            Button("Abandon workout", role: .destructive) {
                                confirmingAbandon = true
                            }
                            .accessibilityIdentifier("abandon-workout")
                            .disabled(finishLocked || model.isSaving)
                            if let error = abandonError {
                                Text(error).foregroundStyle(.red)
                            }
                        }
                    }
                    .onAppear {
                        prepare(workout)
                        // Restore any unsubmitted set entry this workout had before the app
                        // was terminated.
                        drafts.bind(workoutId: workout.workoutId)
                        // Opening a recovered server workout resolves the prompt that led here.
                        model.clearRecoveryIssue()
                        // Re-read the execution view so a change authored on the phone (or on
                        // another session) is visible here (DEC-RESOLVER-23).
                        Task { await model.refreshExecutionView(workoutId: workout.workoutId) }
                    }
                    .onChange(of: workout.workoutId) { _, workoutId in
                        drafts.bind(workoutId: workoutId)
                    }
                    .onChange(of: workout.status) { _, status in
                        if (status == "completed" || status == "abandoned"),
                           !finishAcknowledged {
                            dismiss()
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No active workout",
                        systemImage: "figure.strengthtraining.traditional",
                        description: Text("Start a workout from Today.")
                    )
                }
            }
            .navigationTitle("Workout")
            .navigationDestination(item: $otherExerciseId) { id in
                ExerciseWorkoutView(
                    model: model,
                    exerciseId: id,
                    planIndex: nil,
                    drafts: drafts
                )
            }
            .sheet(isPresented: $showingOtherExercisePicker) {
                ExercisePickerSheet(model: model, title: "Exercise outside plan") { id in
                    showingOtherExercisePicker = false
                    otherExerciseId = id
                }
            }
            .sheet(item: $substituteTarget) { target in
                ExercisePickerSheet(
                    model: model,
                    title: "Substitute exercise",
                    replacing: target.exerciseId
                ) { id in
                    substituteTarget = nil
                    Task { await substitute(planItemIndex: target.id, exerciseId: id) }
                }
            }
            .sheet(item: $additionTarget) { target in
                ExercisePickerSheet(model: model, title: "Add extra work after") { id in
                    additionTarget = nil
                    extraWorkTarget = ExtraWorkTarget(
                        id: id,
                        display: model.exerciseCatalogue
                            .first { $0.id == id }?.display ?? id,
                        afterItemIndex: target.id
                    )
                }
            }
            .sheet(item: $extraWorkTarget) { target in
                ExtraWorkSheet(display: target.display, exerciseId: target.id) { reps, rir in
                    extraWorkTarget = nil
                    Task {
                        await addExtraWork(
                            afterItemIndex: target.afterItemIndex,
                            exerciseId: target.id,
                            repsLow: reps,
                            repsHigh: reps,
                            rirTarget: rir
                        )
                    }
                }
            }
            .sheet(isPresented: $showingFinish, onDismiss: presentDeferredReport) {
                finishSheet
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { hideKeyboard() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .confirmationDialog(
                "Abandon this workout?",
                isPresented: $confirmingAbandon,
                titleVisibility: .visible
            ) {
                Button("Abandon workout", role: .destructive) {
                    Task { await abandon() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Logged sets stay in this workout, but the session will not be completed.")
            }
            .fullScreenCover(item: $reportTarget, onDismiss: {
                dismiss()
            }) { target in
                WorkoutReportView(model: model, workoutId: target.id)
            }

    }

    /// The finish questions. They are asked on every finish, so a session is never sent with a
    /// default effort rating the person never saw; the report opens after this closes.
    @ViewBuilder
    private var finishSheet: some View {
        NavigationStack {
            Form {
                Section("Session effort") {
                    Picker("Session RPE", selection: $rpe) {
                        Text("Not recorded").tag(Int?.none)
                        ForEach(1...10, id: \.self) { value in
                            Text("\(value)").tag(Int?.some(value))
                        }
                    }
                    .disabled(finishLocked)
                    Picker("Productivity", selection: $productivity) {
                        Text("Not recorded").tag(Int?.none)
                        ForEach(1...5, id: \.self) { value in
                            Text(Self.productivityLabel(value)).tag(Int?.some(value))
                        }
                    }
                    .disabled(finishLocked)
                }
                Section("Details") {
                    LabeledContent("Duration (min)") {
                        TextField("measured automatically", text: $durationText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("finish-duration")
                            .disabled(finishLocked)
                    }
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                        .disabled(finishLocked)
                }
                Section {
                    if let error = finishError {
                        Text(error).foregroundStyle(.red)
                    }
                    Button {
                        Task { await finishWorkout() }
                    } label: {
                        HStack {
                            Spacer()
                            if model.isSaving {
                                ProgressView()
                            } else {
                                Text(finishLocked ? "Retry finish" : "Finish workout")
                            }
                            Spacer()
                        }
                    }
                    .accessibilityIdentifier("confirm-finish")
                    .disabled(model.isSaving || pause.isPaused)
                }
            }
            .navigationTitle("Finish session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingFinish = false }
                }
            }
        }
        .interactiveDismissDisabled(model.isSaving)
    }

    /// Opens the report only once the finish sheet has finished dismissing, so the two
    /// presentations never contend.
    private func presentDeferredReport() {
        guard let id = reportAfterFinish else { return }
        reportAfterFinish = nil
        reportTarget = WorkoutReportTarget(id: id)
    }

    private func finishWorkout() async {
        guard let workout else {
            finishError = "No workout is active any more."
            return
        }
        await finish(workout)
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
        )
    }

    private func prepare(_ workout: WorkoutDetail) {
        if exerciseId.isEmpty, let first = exerciseOptions.first {
            exerciseId = first
        }
    }

    private func removePendingSet(_ localSetId: Int) async {
        if !(await model.cancelOfflineSet(localSetId: localSetId)) {
            addError = mutations.mutationError
        }
    }

    private func substitute(planItemIndex: Int, exerciseId: String) async {
        guard let workout else { return }
        executionError = nil
        let key = UUID().uuidString.lowercased()
        if !(await model.recordExecutionChange(
            workoutId: workout.workoutId,
            planItemIndex: planItemIndex,
            exerciseId: exerciseId,
            idempotencyKey: key
        )) {
            executionError = mutations.mutationError
        }
    }

    /// Add extra work with the athlete's own reps and RIR.
    ///
    /// The 8–12 at RIR 2 the view used to send unconditionally is now only a starting point: the
    /// added work is the athlete's, and the server records it as authored rather than derived
    /// (plan O12).
    private func addExtraWork(
        afterItemIndex: Int,
        exerciseId: String,
        repsLow: Int,
        repsHigh: Int,
        rirTarget: Int
    ) async {
        guard let workout else { return }
        executionError = nil
        let key = UUID().uuidString.lowercased()
        if !(await model.recordExecutionChange(
            workoutId: workout.workoutId,
            afterItemIndex: afterItemIndex,
            exerciseId: exerciseId,
            repsLow: repsLow,
            repsHigh: repsHigh,
            rirTarget: rirTarget,
            idempotencyKey: key
        )) {
            executionError = mutations.mutationError
        }
    }

    private func finish(_ workout: WorkoutDetail) async {
        finishError = nil
        let duration = parseDouble(durationText)
        if !durationText.trimmingCharacters(in: .whitespaces).isEmpty
            && (duration == nil || (duration ?? 0) <= 0) {
            finishError = "Duration must be a positive number."
            return
        }
        let request = CompleteWorkoutRequest(
            sessionRpe: rpe.map(Double.init),
            notRecorded: rpe == nil,
            durationMin: duration,
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : notes,
            productivity: productivity
        )
        let key = finishLocked ? finishOperation.key : finishOperation.use(request)
        // The status callback must not dismiss the workout while the report is being presented.
        finishAcknowledged = true
        if await model.completeWorkout(request, idempotencyKey: key) {
            finishOperation.acknowledged()
            drafts.clear()
            if offline.finishPending {
                // No authoritative summary exists until the queued finish syncs. The report
                // remains reachable from History after that acknowledgement.
                showingFinish = false
                dismiss()
            } else {
                reportAfterFinish = workout.workoutId
                showingFinish = false
            }
        } else {
            finishAcknowledged = false
            finishError = mutations.mutationError
            // A lost response is ambiguous: lock the body and retry the exact operation.
            // A definitive 4xx can still be corrected with a new body.
            if mutations.mutationFailureAmbiguous {
                finishLocked = true
            }
        }
    }

    private func abandon() async {
        guard !finishLocked else { return }
        abandonError = nil
        if await model.abandonWorkout(idempotencyKey: abandonKey) {
            drafts.clear()
            dismiss()
        } else {
            abandonError = mutations.mutationError
        }
    }

    private func nextSetIndex(for exercise: String, in workout: WorkoutDetail) -> Int {
        let indexes = (workout.sets ?? [])
            .filter { $0.exerciseId == exercise }
            .compactMap(\.setIndex)
        return (indexes.max() ?? 0) + 1
    }

    private func parseDouble(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        return value.isEmpty ? nil : Double(value)
    }

    private func parseInt(_ text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : Int(value)
    }

    private static func productivityLabel(_ value: Int) -> String {
        switch value {
        case 1: return "1 — not at all"
        case 2: return "2 — slightly"
        case 3: return "3 — moderately"
        case 4: return "4 — very"
        case 5: return "5 — extremely"
        default: return "\(value)"
        }
    }

    private static func label(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func durationLabel(_ seconds: Int) -> String {
        let minutes = seconds / 60
        return "\(minutes) min"
    }

    /// Elapsed with seconds, so a paused clock visibly holds still (#57).
    private static func elapsedLabel(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Identifies the execution row a sheet is presented for.
struct ExecutionTarget: Identifiable {
    let id: Int
    /// The exercise the row shows now, which is the one being replaced.
    let exerciseId: String
}

/// The state of the substitution picker's model suggestion.
private enum ExerciseChoicePhase: Equatable {
    case idle
    case asking
    case suggested(ExerciseChoiceCandidate)
    case failed(String)
}

/// The searchable picker used to substitute or add an exercise from the server's catalogue.
///
/// A substitution can also be described in words. The configured model then picks one id from the
/// same exercises the list offers, and the athlete confirms the pick. The suggestion runs on the
/// phone: the exercise list is already cached, so it works without the server.
private struct ExercisePickerSheet: View {
    @ObservedObject var model: AppModel
    let title: String
    var replacing: String? = nil
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var aiPrompt = ""
    @State private var aiPhase: ExerciseChoicePhase = .idle

    private var filtered: [ExerciseOption] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return model.exerciseCatalogue
        }
        let query = search.localizedLowercase
        return model.exerciseCatalogue.filter { option in
            option.display.localizedLowercase.contains(query)
                || option.id.localizedLowercase.contains(query)
                || (option.pattern?.localizedLowercase.contains(query) ?? false)
        }
    }

    private var replacingCandidate: ExerciseChoiceCandidate {
        let id = replacing ?? ""
        let option = model.exerciseCatalogue.first { $0.id == id }
        return ExerciseChoiceCandidate(
            id: id,
            display: option?.display ?? id.replacingOccurrences(of: "_", with: " ").capitalized,
            pattern: option?.pattern
        )
    }

    private var replacementCandidates: [ExerciseChoiceCandidate] {
        guard let replacing else { return [] }
        return ExerciseChoiceCandidates.build(
            exercises: model.exerciseCatalogue,
            replacing: replacing,
            loadCatalogue: model.loadCatalogue
        )
    }

    private var chooserLabel: String {
        ExerciseChooserFactory.label(for: model.chatModelChoice)
    }

    private var aiAvailability: NarrativeAvailability {
        ExerciseChooserFactory.availability(
            for: model.chatModelChoice,
            deepSeekKeyPresent: model.deepSeekKeyPresent
        )
    }

    private var aiButtonTitle: String {
        if case .suggested = aiPhase { return "Ask again" }
        return "Ask AI"
    }

    private var aiFooter: String {
        if ExerciseChooserFactory.sendsOffDevice(for: model.chatModelChoice) {
            return "Your request and the exercise list are sent to "
                + "\(chooserLabel). You confirm the pick before it replaces the slot."
        }
        return "The on-device model picks from the list. No request or exercise name leaves the "
            + "phone. You confirm the pick before it replaces the slot."
    }

    var body: some View {
        NavigationStack {
            List {
                if replacing != nil, !replacementCandidates.isEmpty {
                    aiSection
                }
                if let error = model.exerciseCatalogueError {
                    Section {
                        Text(error).foregroundStyle(.orange)
                        Button("Try again") {
                            Task { await model.loadExerciseCatalogue(force: true) }
                        }
                    }
                }
                if model.exerciseCatalogue.isEmpty, model.isLoadingExerciseCatalogue {
                    HStack {
                        Spacer()
                        ProgressView("Loading exercises…")
                        Spacer()
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView(
                        "No exercises",
                        systemImage: "magnifyingglass",
                        description: Text("Try another search.")
                    )
                } else {
                    ForEach(filtered) { option in
                        Button {
                            onSelect(option.id)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.display)
                                    .foregroundStyle(.primary)
                                if let pattern = option.pattern, !pattern.isEmpty {
                                    Text(pattern.replacingOccurrences(of: "_", with: " "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("exercise-option-\(option.id)")
                    }
                }
            }
            .searchable(text: $search, prompt: "Search exercises")
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await model.loadExerciseCatalogue() }
            .refreshable { await model.loadExerciseCatalogue(force: true) }
        }
    }

    @ViewBuilder private var aiSection: some View {
        Section {
            TextField("Describe the replacement you want", text: $aiPrompt, axis: .vertical)
                .lineLimit(1...3)
                .accessibilityIdentifier("exercise-ai-prompt")
            if aiPhase == .asking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Asking the model…")
                }
            }
            if case .suggested(let match) = aiPhase {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Suggested exercise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(match.display)
                        .font(.headline)
                    if let pattern = match.pattern, !pattern.isEmpty {
                        Text(pattern.replacingOccurrences(of: "_", with: " "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        onSelect(match.id)
                        dismiss()
                    } label: {
                        Label("Use \(match.display)", systemImage: "checkmark")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("exercise-ai-use")
                }
            }
            if case .failed(let message) = aiPhase {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("exercise-ai-error")
            }
            Button {
                Task { await askAI() }
            } label: {
                Label(aiButtonTitle, systemImage: "sparkles")
            }
            .disabled(
                !aiAvailability.isAvailable || aiPhase == .asking
                    || aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || replacementCandidates.isEmpty
            )
            .accessibilityIdentifier("exercise-ai-ask")
            if !aiAvailability.isAvailable {
                Text(aiAvailability.reasonText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Describe the replacement")
        } footer: {
            Text(aiFooter)
        }
    }

    /// Asks the configured model to choose from the same candidates the list offers.
    private func askAI() async {
        guard replacing != nil else { return }
        let request = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = replacementCandidates
        guard !request.isEmpty, !candidates.isEmpty else { return }
        aiPhase = .asking
        do {
            let chooser = ExerciseChooserFactory.chooser(for: model.chatModelChoice)
            let chosen = try await chooser.choose(
                replacing: replacingCandidate,
                request: request,
                candidates: candidates
            )
            guard let match = candidates.first(where: { $0.id == chosen }) else {
                throw ExerciseChoiceError.invalidSelection
            }
            aiPhase = .suggested(match)
        } catch {
            aiPhase = .failed(
                (error as? LocalizedError)?.errorDescription
                    ?? "The model could not pick an exercise. Search the list instead."
            )
        }
    }
}

/// The exercise chosen for extra work, on its way to the reps and RIR sheet.
private struct ExtraWorkTarget: Identifiable {
    let id: String
    let display: String
    let afterItemIndex: Int
}

/// Reps and RIR for one added exercise.
///
/// The defaults are a starting point, not a prescription: the athlete decides the work, and the
/// server records it as authored (plan O12).
private struct ExtraWorkSheet: View {
    let display: String
    let exerciseId: String
    let onAdd: (Int, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var reps = 8
    @State private var rir = 2

    var body: some View {
        NavigationStack {
            Form {
                Section("Exercise") {
                    Text(display)
                }
                Section("Reps") {
                    Stepper("\(reps)", value: $reps, in: 1...30)
                }
                Section("RIR") {
                    Stepper(
                        rir == 0 ? "0 — to failure" : "\(rir) in reserve",
                        value: $rir,
                        in: 0...10
                    )
                }
                Section {
                    Text("The load comes from the catalogued prescription, so this is only the work you chose to add.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Extra work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { onAdd(reps, rir) }
                }
            }
        }
    }
}
