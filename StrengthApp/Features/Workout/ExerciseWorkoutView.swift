import SwiftUI
import StrengthCore

/// One exercise's execution screen: the prescribed sets, what has been logged, and the log sheet.
/// Prescribed loads and targets are the server's; the screen only captures what was performed.
struct ExerciseWorkoutView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var pause: PauseCoordinator
    @ObservedObject private var offline: OfflineCaptureCoordinator
    @ObservedObject private var mutations: PendingMutationCoordinator
    let exerciseId: String
    let planIndex: Int?
    /// The execution row when the caller already has it (a substitution or an addition).
    var row: ExecutionRow? = nil
    /// Set when the phone substituted this plan slot, so the performed set is annotated.
    var substitutesPlanItemIndex: Int? = nil
    @ObservedObject var drafts: WorkoutDraftStore

    @Environment(\.dismiss) private var dismiss
    @State private var showingLog = false
    @State private var logSetIndex: Int?
    @State private var logWarmupLabel: String?
    @State private var addOperation = OperationKey<AddSetRequest>()
    @State private var addError: String?
    @State private var pendingRemoval: WorkoutSet?
    @State private var removeError: String?
    @State private var editingSet: WorkoutSet?
    @State private var editLoad = ""
    @State private var editReps = ""
    @State private var editRir = ""
    @State private var editVelocity = ""
    @State private var editError: String?
    @State private var activeLocalSetID: String?
    @State private var showingEndExercise = false
    @State private var endError: String?
    @State private var showingNoteEditor = false
    @State private var noteSaveStatus: String?
    /// The instant the log sheet's first edit marked the end of this set. The rest starts there
    /// (so the entry itself is rest) and is finalised by the save.
    @State private var provisionalRestAnchor: Date?

    init(
        model: AppModel,
        exerciseId: String,
        planIndex: Int?,
        row: ExecutionRow? = nil,
        substitutesPlanItemIndex: Int? = nil,
        drafts: WorkoutDraftStore
    ) {
        _model = ObservedObject(wrappedValue: model)
        _pause = ObservedObject(wrappedValue: model.pause)
        _offline = ObservedObject(wrappedValue: model.offline)
        _mutations = ObservedObject(wrappedValue: model.mutations)
        self.exerciseId = exerciseId
        self.planIndex = planIndex
        self.row = row
        self.substitutesPlanItemIndex = substitutesPlanItemIndex
        _drafts = ObservedObject(wrappedValue: drafts)
    }

    private var workout: WorkoutDetail? { model.activeWorkout }

    private var setupNote: String { mutations.exerciseNote(for: exerciseId) }

    private var item: PrescriptionItem? {
        guard let workout, let planIndex,
              let items = workout.plan?.items,
              items.indices.contains(planIndex) else { return nil }
        return items[planIndex]
    }

    private var planIdentity: Int? {
        guard let item else { return nil }
        return item.orderIndex ?? planIndex
    }

    private var plannedSets: Int { executionRow?.sets ?? item?.sets ?? 0 }

    private var executionRow: ExecutionRow? {
        if let row { return row }
        guard let planIndex else { return nil }
        return model.executionRow(forPlanIndex: planIndex)
    }

    /// The next planned group by cumulative working sets; the last group holds beyond the plan.
    private var nextGroup: SetGroup? {
        guard let executionRow, executionRow.kind == .planned else { return nil }
        return executionRow.group(forLoggedCount: performed.filter { $0.rir != 6 }.count)
    }

    private var isChangedRow: Bool {
        guard let executionRow else { return false }
        return executionRow.kind != .planned
    }

    /// The execution row is authoritative for the active target, including a null prefill.
    private var targetLoad: Double? {
        if isChangedRow { return executionRow?.loadKg }
        if let load = nextGroup?.loadKg { return load }
        if let load = executionRow?.loadKg { return load }
        return item?.loadKg
    }

    private var targetRepsLow: Int? {
        if isChangedRow { return executionRow?.repsLow }
        return nextGroup?.repsLow ?? executionRow?.repsLow ?? item?.repsLow
    }

    private var targetRepsHigh: Int? {
        if isChangedRow { return executionRow?.repsHigh }
        return nextGroup?.repsHigh ?? executionRow?.repsHigh ?? item?.repsHigh
    }

    private var targetRir: Int? {
        if isChangedRow { return executionRow?.rirTarget }
        return nextGroup?.rirTarget ?? executionRow?.rirTarget ?? item?.rirTarget
    }

    private var targetLoadLabel: String {
        guard let targetLoad else { return "load unknown" }
        return String(format: "%.1f kg", targetLoad)
    }

    private var targetRepsLabel: String {
        switch (targetRepsLow, targetRepsHigh) {
        case let (low?, high?) where low == high: return "\(low)"
        case let (low?, high?): return "\(low)-\(high)"
        case let (low?, nil): return "\(low)+"
        default: return "—"
        }
    }

    private var targetEffortLabel: String {
        targetRir.map { "RIR " + String($0) } ?? "—"
    }

    private var isExerciseActive: Bool {
        model.isExerciseActive(planItemIndex: planIdentity, exerciseId: exerciseId)
    }

    private var activeExercise: ActiveExercise? {
        model.activeExercises.first {
            $0.key == ActiveExercise.key(planItemIndex: planIdentity, exerciseId: exerciseId)
        }
    }

    private var performed: [WorkoutSet] {
        (workout?.sets ?? []).filter { set in
            guard set.exerciseId == exerciseId else { return false }
            if let planIdentity { return set.planItemIndex == planIdentity }
            return set.planItemIndex == nil
        }
    }

    private var draftKey: String {
        executionRow?.id ?? drafts.key(exerciseId: exerciseId, planIndex: planIndex)
    }

    private var draft: Binding<WorkoutDraftStore.Draft> {
        Binding(
            get: { drafts.drafts[draftKey] ?? initialDraft },
            set: { drafts.drafts[draftKey] = $0 }
        )
    }

    private var initialDraft: WorkoutDraftStore.Draft {
        WorkoutDraftStore.Draft(
            loadText: targetLoad.map { String(format: "%.1f", $0) } ?? "",
            repsText: targetRepsLow.map(String.init) ?? "",
            rirText: targetRir.map(String.init) ?? "",
            velocityText: "",
            repVelocityText: "",
            showingRepVelocity: false
        )
    }

    var body: some View {
        Form {
            if pause.isPaused {
                Section {
                    Label("Workout paused", systemImage: "pause.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("workout-paused")
                    Text(pause.pausedCopy)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if pause.canControl {
                        Button("Resume workout") { pause.resume() }
                            .accessibilityIdentifier("resume-workout")
                    }
                }
            }

            if offline.captureActive {
                Section {
                    Label(
                        offline.isOffline ? "Offline — sets are saved on this phone" : "Pending server acknowledgement",
                        systemImage: offline.isOffline ? "wifi.slash" : "clock.arrow.circlepath"
                    )
                    .foregroundStyle(.orange)
                }
            }

            Section("Exercise") {
                LabeledContent("Exercise", value: Self.label(exerciseId))
                if !setupNote.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Setup note")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(setupNote)
                            .font(.subheadline)
                    }
                    .accessibilityIdentifier("exercise-note")
                }
                Button(setupNote.isEmpty ? "Add setup note" : "Edit setup note") {
                    noteSaveStatus = nil
                    showingNoteEditor = true
                }
                .accessibilityIdentifier("exercise-note-edit")
                if let noteSaveStatus {
                    Text(noteSaveStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("exercise-note-status")
                }
                if let item {
                    LabeledContent("Target", value: String(plannedSets) + " × " + targetRepsLabel + " · " + targetLoadLabel + " · " + targetEffortLabel + (isChangedRow ? "" : (item.velocityTargetLabel.map { " · target " + $0 } ?? "")))
                        .accessibilityIdentifier("exercise-target")
                    if let row = executionRow, row.kind == .substituted {
                        Text("Changed on this phone" + (row.plannedExerciseId.map { " from " + $0 } ?? ""))
                            .font(.footnote)
                            .foregroundStyle(.blue)
                            .accessibilityIdentifier("substitution-note")
                    }
                    LabeledContent("Rest", value: "\(item.restS ?? 120)s")
                } else if let row = executionRow {
                    LabeledContent("Target", value: targetRepsLabel + " · " + targetLoadLabel + " · " + targetEffortLabel)
                        .accessibilityIdentifier("exercise-target")
                    if row.kind == .added {
                        Text("Extra work after the plan. Sets are recorded without a plan slot.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("addition-note")
                    }
                } else {
                    Text("Not in the prescription. Sets are still recorded as performed work.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let last = performed.last {
                    LabeledContent("Last set", value: last.summary)
                }
            }

            historySection

            if let warmups = item?.warmup, !warmups.isEmpty {
                Section("Warm-ups") {
                    ForEach(Array(warmups.enumerated()), id: \.offset) { index, warmup in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(warmupTitle(index: index, warmup: warmup))
                                    .font(.headline)
                                Text("\(warmup.reps) reps @ \(warmup.loadLabel) · RIR 6")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Start set") {
                                beginWarmup(index: index, warmup: warmup)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(pause.isPaused)
                            .accessibilityIdentifier("log-warmup-\(index)")
                        }
                        .accessibilityIdentifier("warmup-\(index)")
                    }
                    Text("Optional. A warm-up is an ordinary set logged with RIR 6; it starts the same rest timer as a working set.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if let active = activeExercise {
                Section("In progress") {
                    TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                        LabeledContent(
                            "Exercise time",
                            value: Self.durationLabel(
                                context.date.timeIntervalSince(active.startedAt)
                                    - (pause.state?.pausedSeconds(
                                        from: active.startedAt,
                                        to: context.date,
                                        at: context.date
                                    ) ?? 0)
                            )
                        )
                        .monospacedDigit()
                    }
                    Button("End exercise") { showingEndExercise = true }
                        .disabled(pause.isPaused)
                        .accessibilityIdentifier("end-exercise")
                    if let endError {
                        Text(endError).foregroundStyle(.red)
                    }
                }
            } else {
                Section {
                    Text("The first set starts this exercise and it stays open until you end it. Starting a set in another exercise is a superset.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if plannedSets > 0 {
                Section("Planned sets") {
                    ForEach(1...plannedSets, id: \.self) { index in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Set \(index)")
                                    .font(.headline)
                                if let set = performedSet(at: index) {
                                    Text(set.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Target " + targetRepsLabel + " · " + targetLoadLabel + " · " + targetEffortLabel + (item?.velocityTargetLabel.map { " · target " + $0 } ?? ""))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if performedSet(at: index) != nil {
                                Label("Done", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Button("Start set") {
                                    beginLog(planSetIndex: index)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(pause.isPaused)
                                .accessibilityIdentifier("log-planned-set-\(index)")
                            }
                        }
                    }
                }
            }

            Section("Logged sets") {
                if performed.isEmpty {
                    Text("No performed sets yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(performed) { set in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(set.summary)
                                    .font(.subheadline)
                                Spacer()
                                if set.isPendingLocal {
                                    Text("Pending")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                } else if let setId = set.setId,
                                          offline.pendingSetCorrections.contains(setId) {
                                    Text("Correction waiting")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            if let summary = set.repSummary {
                                Text("Per-rep \(summary.count) · \(String(format: "%.2f", summary.first)) → \(String(format: "%.2f", summary.last)) m/s")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 12) {
                                Button("Edit") { beginEdit(set) }
                                    .disabled(pause.isPaused)
                                    .font(.caption)
                                    .accessibilityIdentifier("edit-set-\(set.setId ?? 0)")
                                Button("Remove set", role: .destructive) {
                                    pendingRemoval = set
                                }
                                .disabled(pause.isPaused)
                                .font(.caption)
                                .accessibilityIdentifier("remove-set-\(set.setId ?? 0)")
                            }
                            // A Form row with several buttons is a single tap target by default:
                            // without a borderless style the first button (Edit) wins every tap,
                            // which made "Remove set" open the edit sheet instead.
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if let removeError {
                    Text(removeError).foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    beginLog(planSetIndex: nil)
                } label: {
                    Label("Start another set", systemImage: "plus")
                }
                .accessibilityIdentifier("exercise-add-set")
                .disabled(model.isSaving || pause.isPaused)
            }

            Section {
                Text("Every logged set, warm-ups included, starts the rest timer using this exercise's prescribed rest.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(Self.label(exerciseId))
        .onAppear {
            if drafts.drafts[draftKey] == nil {
                drafts.drafts[draftKey] = initialDraft
            }
        }
        .onChange(of: model.referenceCapture) { _, _ in
            // A background reference download can bring a newer note for this exercise.
            mutations.refreshExerciseNotes()
        }
        .task(id: exerciseId) {
            // The history is read-only context for the set about to be logged; it is not plan
            // content and the server remains authoritative for it.
            mutations.refreshExerciseNotes()
            await model.loadExerciseHistory(exerciseId: exerciseId, reset: true)
        }
        .sheet(isPresented: $showingEndExercise) {
            EndExerciseSheet(
                exerciseLabel: Self.label(exerciseId),
                canRateForm: planIdentity != nil,
                existingRating: model.formRating(forExerciseId: exerciseId),
                isSaving: model.isSaving
            ) { rating in
                Task { await endExercise(rating: rating) }
            }
        }
        .sheet(isPresented: $showingLog) {
            LogSetSheet(
                draft: draft,
                exerciseLabel: Self.label(exerciseId),
                target: logWarmupLabel ?? logSetIndex.map { "Planned set \($0)" },
                velocityTarget: isChangedRow ? nil : item?.velocityTargetLabel,
                isTimeBased: isChangedRow ? false : item?.isTimeBased == true,
                velocityApplicable: !isChangedRow
                    && item?.loadBasis != "bodyweight"
                    && item?.loadBasis != "bodyweight_total",
                isSaving: model.isSaving,
                error: addError,
                onFirstEdit: { anchor in
                    beginProvisionalRest(at: anchor)
                },
                onCancel: {
                    cancelProvisionalRest()
                }
            ) { anchor in
                Task { await saveSet(performedAt: anchor) }
            }
        }
        .sheet(isPresented: $showingNoteEditor) {
            ExerciseNoteEditorSheet(
                exerciseLabel: Self.label(exerciseId),
                initialNote: setupNote
            ) { note in
                await saveNote(note)
            }
        }
        .sheet(item: $editingSet) { set in
            NavigationStack {
                Form {
                    Section("Set \(set.setIndex ?? 0)") {
                        TextField("Load (kg)", text: $editLoad)
                            .keyboardType(.decimalPad)
                        TextField("Reps", text: $editReps)
                            .keyboardType(.numberPad)
                        TextField("RIR", text: $editRir)
                            .keyboardType(.numberPad)
                        TextField("Velocity (m/s)", text: $editVelocity)
                            .keyboardType(.decimalPad)
                    }
                    if let editError {
                        Text(editError).foregroundStyle(.red)
                    }
                    Text("This appends one correction and keeps the set's server identity.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("Correct set")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { editingSet = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { Task { await saveEdit(set) } }
                            .disabled(model.isSaving || pause.isPaused)
                    }
                }
            }
        }
        .alert(item: $pendingRemoval) { set in
            Alert(
                title: Text("Remove this set?"),
                message: Text("The performed set will be removed from this workout."),
                primaryButton: .destructive(Text("Remove")) {
                    Task { await remove(set) }
                },
                secondaryButton: .cancel()
            )
        }
    }

    /// Save one setup note and keep the athlete informed when the phone queues it for sync.
    private func saveNote(_ note: String) async -> ExerciseNoteSaveOutcome {
        let outcome = await mutations.saveExerciseNote(
            exerciseId: exerciseId, note: note
        )
        switch outcome {
        case .saved:
            noteSaveStatus = nil
        case .queued:
            noteSaveStatus = "Saved on this phone; it will sync when the server is reachable."
        case .failed:
            break
        }
        return outcome
    }

    /// The athlete's completed working sets for this exercise, newest first, so the target can be
    /// judged against real history while the next set is logged. Read-only: it never changes the
    /// prescription or the plan.
    @ViewBuilder
    private var historySection: some View {
        Section {
            if model.exerciseHistoryExerciseID != exerciseId {
                HStack {
                    ProgressView()
                    Text("Loading history…")
                        .foregroundStyle(.secondary)
                }
            } else if model.exerciseHistoryError != nil {
                if offline.isOffline {
                    Text("History is unavailable while offline.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(model.exerciseHistoryError ?? "History could not be loaded.")
                        .foregroundStyle(.red)
                    Button("Try again") {
                        Task {
                            await model.loadExerciseHistory(
                                exerciseId: exerciseId, reset: true
                            )
                        }
                    }
                }
            } else if model.exerciseHistorySessions.isEmpty {
                if model.isLoadingExerciseHistory {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else {
                    Text("No completed sets for this exercise yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(Array(model.exerciseHistorySessions.prefix(3))) { session in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(session.occurredOn)
                            Spacer()
                            Text(
                                session.sessionType?
                                    .replacingOccurrences(of: "_", with: " ")
                                    .capitalized ?? "Session"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        ForEach(session.sets.prefix(6)) { set in
                            Text(set.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if session.sets.count > 6 {
                            Text("+ \(session.sets.count - 6) more sets")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                if model.exerciseHistoryTotal > 3 {
                    Text("Showing 3 of \(model.exerciseHistoryTotal) sessions. The exercise library has the full history.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !model.exerciseHistoryIncluded.isEmpty,
                   model.exerciseHistoryIncluded.contains(where: { $0.id != exerciseId }) {
                    Text("Includes history equivalents: "
                         + model.exerciseHistoryIncluded
                        .filter { $0.id != exerciseId }
                        .map(\.display)
                        .joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("History")
        }
        .accessibilityIdentifier("exercise-history")
    }

    private func beginEdit(_ set: WorkoutSet) {
        editLoad = set.loadKg.map { String($0) } ?? ""
        editReps = set.reps.map(String.init) ?? ""
        editRir = set.rir.map(String.init) ?? ""
        editVelocity = set.velocity.map { String($0) } ?? ""
        editError = nil
        editingSet = set
    }

    /// Save one correction.
    ///
    /// A set that has not reached the server has no server identity, so the correction rewrites
    /// the queued add instead of sending an update for an id the server has never seen (O2).
    private func saveEdit(_ set: WorkoutSet) async {
        guard let workout, let setId = set.setId else { return }
        guard let reps = Int(editReps.trimmingCharacters(in: .whitespaces)) else {
            editError = "Reps must be a whole number."
            return
        }
        let load = parseOptionalDouble(editLoad)
        if !editLoad.trimmingCharacters(in: .whitespaces).isEmpty, load == nil {
            editError = "Load must be a number."
            return
        }
        let rir = editRir.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : Int(editRir.trimmingCharacters(in: .whitespaces))
        if !editRir.trimmingCharacters(in: .whitespaces).isEmpty, rir == nil {
            editError = "RIR must be a whole number."
            return
        }
        let velocity = parseOptionalDouble(editVelocity)
        if !editVelocity.trimmingCharacters(in: .whitespaces).isEmpty,
           velocity == nil || (velocity ?? 0) <= 0 {
            editError = "Velocity must be a positive number."
            return
        }
        if let violation = SetEntryValidation.validate(
            reps: reps,
            rir: rir,
            loadKg: load,
            velocityMps: velocity
        ) {
            editError = violation.message
            return
        }
        editError = nil
        let corrected = UpdateSetRequest(
            setId: setId,
            loadKg: load,
            reps: reps,
            rir: rir,
            velocityMps: velocity
        )
        let saved: Bool
        // A local row is only ever corrected against an explicit server identity recorded when
        // its add-set was acknowledged. Exercise and set index are not identity: guessing a
        // committed twin can edit a different set when identical work exists.
        if setId < 0,
           let serverId = mutations.serverSetId(forLocalSetId: setId, deviceId: set.originDeviceId) {
            saved = await model.updateSet(
                workoutId: workout.workoutId,
                body: UpdateSetRequest(
                    setId: serverId,
                    loadKg: load,
                    reps: reps,
                    rir: rir,
                    velocityMps: velocity
                ),
                idempotencyKey: UUID().uuidString.lowercased()
            )
        } else if setId < 0 {
            saved = mutations.correctPendingSet(localSetId: setId, body: corrected)
            if !saved, set.originDeviceId != nil,
               !offline.pendingOperations.contains(where: {
                   $0.localSetId == setId && $0.kind == .addSet
               }) {
                // It is not a queued phone add and the map has no server id: the set exists only
                // on the watch, so the phone has nothing it can edit yet.
                editError = "This set is still only on the Apple Watch. Sync it before editing."
                return
            }
        } else {
            saved = await model.updateSet(
                workoutId: workout.workoutId,
                body: corrected,
                // A fresh key per edit makes A -> B -> A a new operation, not a replay of A's
                // stored receipt. A retry reuses the key persisted with the queued operation.
                idempotencyKey: UUID().uuidString.lowercased()
            )
        }
        if saved {
            editingSet = nil
        } else {
            editError = mutations.mutationError
        }
    }

    private func parseOptionalDouble(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        return value.isEmpty ? nil : Double(value)
    }

    private func performedSet(at index: Int) -> WorkoutSet? {
        if isChangedRow {
            // A substitution's set indexes are per performed exercise, so an existing extra
            // set can shift them. The planned card maps by order, not by the raw index.
            let ordered = performed.sorted { ($0.setIndex ?? 0) < ($1.setIndex ?? 0) }
            guard ordered.indices.contains(index - 1) else { return nil }
            return ordered[index - 1]
        }
        return performed.first {
            $0.setIndex == index && $0.planItemIndex == planIdentity
        }
    }

    /// A warm-up is an ordinary set with RIR 6 prefilled: the same Start set, the same sheet and
    /// the same events. Nothing about the set is special until the RIR is entered.
    private func beginWarmup(index: Int, warmup: WarmupSet) {
        let draft = WorkoutDraftStore.Draft(
            loadText: String(format: "%.1f", warmup.loadKg),
            repsText: String(warmup.reps),
            rirText: "6",
            velocityText: "",
            repVelocityText: "",
            showingRepVelocity: false
        )
        startSet(plannedIndex: nil, label: "Warm-up \(index + 1)", draft: draft)
    }

    private func beginLog(planSetIndex: Int?) {
        let draft: WorkoutDraftStore.Draft
        if planSetIndex != nil {
            draft = initialDraft
        } else {
            draft = drafts.drafts[draftKey] ?? initialDraft
        }
        startSet(
            plannedIndex: planSetIndex,
            label: planSetIndex.map { "Planned set \($0)" },
            draft: draft
        )
    }

    /// The first set starts the exercise, whatever its RIR. The set's index is not fixed here:
    /// RIR 6 is only known at save time and decides which index range the set belongs to.
    private func startSet(
        plannedIndex: Int?,
        label: String?,
        draft: WorkoutDraftStore.Draft
    ) {
        addError = nil
        if model.restTimer.startedAt != nil {
            model.interruptRest()
        }
        let localSetID = UUID().uuidString.lowercased()
        activeLocalSetID = localSetID
        model.startExercise(planItemIndex: planIdentity, exerciseId: exerciseId)
        recordExecutionEvent(ExecutionEvent(
            eventType: .setStarted,
            planItemIndex: planIdentity,
            localSetId: localSetID,
            payload: ["exercise_id": .string(exerciseId)]
        ))
        logSetIndex = plannedIndex
        logWarmupLabel = label
        drafts.drafts[draftKey] = draft
        showingLog = true
    }

    /// Starts the rest as soon as the first field edit marks the end of the set. It is provisional
    /// until the save: Done confirms it and Cancel ends it. Warm-ups rest like any other set.
    private func beginProvisionalRest(at anchor: Date) {
        guard provisionalRestAnchor == nil else { return }
        provisionalRestAnchor = anchor
        model.startRest(
            seconds: item?.restS ?? 120,
            planItemIndex: planIdentity,
            exerciseId: exerciseId,
            startedAt: anchor
        )
    }

    /// Drops the provisional rest when the entry is cancelled. The start was already recorded, so
    /// it is closed as an interruption rather than left open.
    private func cancelProvisionalRest() {
        guard provisionalRestAnchor != nil else { return }
        provisionalRestAnchor = nil
        model.interruptRest()
    }

    /// Validates the draft's reps, load, RIR, velocity and rep velocities and builds the add-set
    /// request. On the first invalid field it records the message the sheet shows in `addError`
    /// and returns nil. `performedAt` is the encoded instant the set completed. The helper only
    /// builds the request: the save, the provisional rest and the execution events stay in
    /// `saveSet`.
    private func makeAddSetRequest(
        from draft: WorkoutDraftStore.Draft,
        performedAt completedAt: String
    ) -> AddSetRequest? {
        guard let reps = Int(draft.repsText.trimmingCharacters(in: .whitespaces)) else {
            addError = item?.isTimeBased == true ? "Seconds are required." : "Reps are required."
            return nil
        }
        let load = parseDouble(draft.loadText)
        if !draft.loadText.trimmingCharacters(in: .whitespaces).isEmpty, load == nil {
            addError = "Load must be a number."
            return nil
        }
        let rir = parseInt(draft.rirText)
        if !draft.rirText.trimmingCharacters(in: .whitespaces).isEmpty, rir == nil {
            addError = "RIR must be a whole number."
            return nil
        }
        let velocity = parseDouble(draft.velocityText)
        if !draft.velocityText.trimmingCharacters(in: .whitespaces).isEmpty,
           (velocity ?? 0) <= 0 {
            addError = "Velocity must be a positive number."
            return nil
        }
        if let violation = SetEntryValidation.validate(
            reps: reps,
            rir: rir,
            loadKg: load,
            velocityMps: velocity
        ) {
            addError = violation.message
            return nil
        }
        let repVelocities: [RepVelocity]?
        do {
            repVelocities = try RepVelocityParser.parse(draft.repVelocityText, reps: reps)
        } catch {
            addError = error.localizedDescription
            return nil
        }
        return AddSetRequest(
            exerciseId: exerciseId,
            loadKg: load,
            reps: reps,
            rir: rir,
            velocityMps: velocity,
            setIndex: resolvedSetIndex(rir: rir),
            planItemIndex: planIdentity,
            substitutesPlanItemIndex: substitutesPlanItemIndex,
            repVelocities: repVelocities,
            performedAt: completedAt
        )
    }

    /// `performedAt` is the first edit of the sheet: the set ended then, and the rest is anchored
    /// there so the entry itself is rest rather than part of the set. A save without any edit
    /// falls back to the instant the sheet opened.
    private func saveSet(performedAt anchor: Date) async {
        addError = nil
        let completedAt = ServerClock.encodedISO(anchor)
        // Building the request always resolves a set index; the unwrap only keeps the event
        // payload below typed as a plain `Int`.
        guard let request = makeAddSetRequest(
            from: draft.wrappedValue,
            performedAt: completedAt
        ), let setIndex = request.setIndex else { return }
        let localSetID = activeLocalSetID
        let key = addOperation.use(request)
        if await model.addSet(request, idempotencyKey: key) {
            addOperation.acknowledged()
            let savedSet = (model.activeWorkout?.sets ?? []).last {
                $0.exerciseId == exerciseId
                    && $0.setIndex == setIndex
                    && $0.planItemIndex == planIdentity
            }
            recordExecutionEvent(ExecutionEvent(
                eventType: .setCompleted,
                occurredAt: completedAt,
                planItemIndex: planIdentity,
                setId: savedSet?.setId.flatMap { $0 > 0 ? $0 : nil },
                localSetId: localSetID,
                payload: [
                    "set_index": .number(Double(setIndex)),
                    "exercise_id": .string(exerciseId),
                ]
            ))
            activeLocalSetID = nil
            logWarmupLabel = nil
            if provisionalRestAnchor != anchor {
                // No first edit: the sheet opened and was saved directly, so start it now.
                let prescribed = item?.restS ?? 120
                model.startRest(
                    seconds: prescribed,
                    planItemIndex: planIdentity,
                    exerciseId: exerciseId,
                    startedAt: anchor
                )
            }
            provisionalRestAnchor = nil
            showingLog = false
        } else {
            addError = mutations.mutationError
        }
    }

    /// RIR 6 sends the set above the planned range so it never takes a planned slot; a planned
    /// row keeps its own index; anything else takes the next free index. Deciding here rather
    /// than at Start set is what makes RIR 6 the only warm-up marker.
    private func resolvedSetIndex(rir: Int?) -> Int {
        if rir == 6 {
            // Above the working range, and above every warm-up already logged, so a removed
            // warm-up cannot hand out an index that is still in use.
            let used = performed.filter { $0.rir == 6 }.compactMap(\.setIndex)
            return max(1000, (used.max() ?? 999) + 1)
        }
        if let planned = logSetIndex { return planned }
        return Self.nextUnplannedSetIndex(
            planned: item?.sets ?? 0,
            existing: performed.compactMap(\.setIndex)
        )
    }

    private func endExercise(rating: Int?) async {
        endError = nil
        if let rating, planIdentity != nil {
            let request = FormRatingRequest(exerciseId: exerciseId, rating: rating, note: nil)
            let saved = await model.rateForm(
                request,
                idempotencyKey: UUID().uuidString.lowercased()
            )
            if !saved {
                endError = mutations.mutationError ?? "The form rating could not be saved."
                return
            }
        }
        if !model.endExercise(planItemIndex: planIdentity, exerciseId: exerciseId) {
            // The completion was not durably recorded, so the visit stays open and the athlete
            // can end it again. Closing the sheet would hide the exercise that is still running.
            endError = offline.telemetryError
                ?? offline.syncError
                ?? "The exercise end could not be saved. Try again."
            return
        }
        showingEndExercise = false
        dismiss()
    }

    private static func durationLabel(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func remove(_ set: WorkoutSet) async {
        removeError = nil
        guard let workout else { return }
        guard let setId = set.setId else { return }
        let ok: Bool
        if setId < 0 {
            ok = await model.cancelOfflineSet(localSetId: setId)
        } else {
            ok = await model.removeSet(
                workoutId: workout.workoutId,
                setId: setId,
                idempotencyKey: UUID().uuidString.lowercased()
            )
        }
        if !ok {
            removeError = mutations.mutationError
        }
    }

    private func warmupTitle(index: Int, warmup: WarmupSet) -> String {
        if index == 0, warmup.loadKg == 20 {
            return "Empty bar"
        }
        return "Warm-up \(index + 1)"
    }

    private func recordExecutionEvent(_ event: ExecutionEvent) {
        model.recordExecutionEvent(event)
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

    /// Unplanned and warm-up sets sit above the whole planned range. A plain max+1 can collide
    /// with a later planned set (or a warm-up logged first), and the server treats a repeated
    /// index as a retry, so the working set would never be recorded.
    nonisolated static func nextUnplannedSetIndex(planned: Int, existing: [Int]) -> Int {
        // Warm-up indices start at 1000 and must never be reused by a working set.
        max(planned, existing.filter { $0 < 1000 }.max() ?? 0) + 1
    }

    private static func label(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

/// The set-entry sheet. The first edit anchors both the set's end and the start of the rest it
/// triggers, so a slow entry does not move the rest window.
private struct LogSetSheet: View {
    @Binding var draft: WorkoutDraftStore.Draft
    let exerciseLabel: String
    let target: String?
    /// The server's prescribed bar speed, shown beside RIR; nil when no target was issued.
    let velocityTarget: String?
    let isTimeBased: Bool
    let velocityApplicable: Bool
    let isSaving: Bool
    let error: String?
    /// The first field edit is when the set ended: the rest starts there, and the same instant is
    /// used for the set's `performed_at`.
    let onFirstEdit: (Date) -> Void
    /// Cancel or an interactive dismissal before saving: end the provisional rest.
    let onCancel: () -> Void
    /// Done, carrying the first-edit anchor (fallback: when the sheet opened).
    let onSave: (Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var anchor: Date?
    @State private var openedAt = Date()

    /// Stamps the set's end once and starts the rest at that same instant. Later edits keep the
    /// first timestamp.
    private func noteEdit() {
        if anchor == nil { anchor = Date() }
        guard let anchor else { return }
        onFirstEdit(anchor)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let target {
                        Text(target)
                            .font(.headline)
                    }
                    LabeledContent("Load (kg)") {
                        TextField("optional", text: $draft.loadText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("set-load")
                    }
                    LabeledContent(isTimeBased ? "Seconds" : "Reps") {
                        TextField("required", text: $draft.repsText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("set-reps")
                    }
                    LabeledContent("RIR") {
                        TextField("0-6", text: $draft.rirText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("set-rir")
                    }
                    if let velocityTarget {
                        LabeledContent("Velocity target", value: velocityTarget)
                            .accessibilityIdentifier("set-velocity-target")
                    }
                    if velocityApplicable {
                        LabeledContent("Mean velocity (m/s)") {
                            TextField("optional", text: $draft.velocityText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .accessibilityIdentifier("set-velocity")
                        }
                        DisclosureGroup(
                            "Per-rep velocity (optional)",
                            isExpanded: $draft.showingRepVelocity
                        ) {
                            TextField("e.g. 0.62, 0.58, 0.55", text: $draft.repVelocityText)
                                .keyboardType(.numbersAndPunctuation)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                } header: {
                    Text(exerciseLabel)
                } footer: {
                    Text("Warm-up sets use RIR 6. Every logged set, warm-ups included, starts the rest timer.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Log set")
            // The first edit is the End-set moment: reaching for the phone to record the set.
            .onChange(of: draft.loadText) { noteEdit() }
            .onChange(of: draft.repsText) { noteEdit() }
            .onChange(of: draft.rirText) { noteEdit() }
            .onChange(of: draft.velocityText) { noteEdit() }
            .onChange(of: draft.repVelocityText) { noteEdit() }
            .onDisappear { onCancel() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onSave(anchor ?? openedAt) }
                        .accessibilityIdentifier("save-set")
                        .disabled(isSaving)
                }
            }
        }
    }
}

/// Ending an exercise is the deliberate action that records its completion, so the optional form
/// rating belongs here rather than in a section that can be saved at any time.
private struct EndExerciseSheet: View {
    let exerciseLabel: String
    let canRateForm: Bool
    /// A rating either device already recorded. It is shown, not asked for again, so the session
    /// keeps one value for the exercise.
    let existingRating: ExerciseFormRating?
    let isSaving: Bool
    let onFinish: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Ending closes any running rest and records that the exercise finished.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let existingRating, existingRating.source != .phone {
                    // The wrist recorded the one value for this exercise; a second one would
                    // append a competing row the report would have to choose from.
                    Section("Form rating") {
                        Text("Rated \(existingRating.rating) / 5 on Apple Watch")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("end-exercise-form-recorded")
                    }
                } else if canRateForm {
                    Section("Form rating") {
                        Text(
                            existingRating.map { "Rated \($0.rating) / 5 on this iPhone — tap to change." }
                                ?? "Optional. How well did this exercise move?"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        ForEach(1...5, id: \.self) { value in
                            Button("\(value) / 5") {
                                dismiss()
                                onFinish(value)
                            }
                            .accessibilityIdentifier("end-exercise-form-\(value)")
                        }
                    }
                }
                Section {
                    Button(canRateForm && existingRating == nil ? "Skip rating and end" : "End exercise") {
                        dismiss()
                        onFinish(nil)
                    }
                    .accessibilityIdentifier("end-exercise-confirm")
                }
            }
            .navigationTitle("End \(exerciseLabel)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .disabled(isSaving)
        }
    }
}

/// Edit one exercise's persistent setup note during a workout.
private struct ExerciseNoteEditorSheet: View {
    let exerciseLabel: String
    let initialNote: String
    let onSave: (String) async -> ExerciseNoteSaveOutcome

    @Environment(\.dismiss) private var dismiss
    @State private var note: String = ""
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Note") {
                    TextEditor(text: $note)
                        .frame(minHeight: 120)
                        .accessibilityIdentifier("exercise-note-editor")
                        .disabled(isSaving)
                }
                if let error {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("exercise-note-error")
                    }
                }
                Section {
                    Text("This note is saved for every workout of \(exerciseLabel), for example a rack pin or seat height. Leave it blank to remove it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Setup note")
            .onAppear { note = initialNote }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .accessibilityIdentifier("exercise-note-save")
                    .disabled(isSaving)
                }
            }
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        error = nil
        switch await onSave(note) {
        case .saved, .queued:
            dismiss()
        case .failed(let message):
            error = message
        }
    }
}
