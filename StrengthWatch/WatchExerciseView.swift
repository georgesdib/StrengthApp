import StrengthCore
import SwiftUI
import WatchKit

/// One exercise at a time: Start set → perform → End set (RIR) → rest → next set.
struct WatchExerciseView: View {
    @ObservedObject var execution: WatchExecutionController
    @Binding var showingSession: Bool
    @Binding var showingPlan: Bool

    @State private var loadKg = 0.0
    @State private var loadText = ""
    @State private var reps = 5
    @State private var showingRIR = false
    /// End-set stamp: the RIR/velocity entry that follows is rest time, not set time.
    @State private var completionStamp: Date?
    @State private var preparedFor: String?
    @State private var logging = false
    @State private var showingForm = false
    @State private var velocityText = ""
    @State private var repVelocityText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if execution.isPaused {
                    Label("Workout paused", systemImage: "pause.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("watch-workout-paused")
                    Text(execution.pausedCopy)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if execution.canControlPause {
                        Button("Resume workout") { execution.resumeWorkout() }
                            .font(.footnote)
                            .accessibilityIdentifier("watch-resume-workout")
                    }
                }
                if let row = execution.selectedRow {
                    header(row)
                    if execution.activeSet != nil {
                        runningSet(row)
                    } else {
                        idle(row)
                    }
                }

                if let rest = execution.rest, rest.isOpen {
                    WatchRestBar(execution: execution, rest: rest)
                }

                Button {
                    Task { await execution.reconcileNow() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.footnote)
                }
                .accessibilityIdentifier("watch-refresh-exercise")

                WatchStaleWarning(isStale: execution.isStale)
                if execution.planUpdated {
                    Text("Plan updated")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                }
                if execution.pendingCount > 0 || execution.isOffline {
                    Text(banner)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if let liveness = execution.liveness.banner {
                    Text(liveness)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if let error = execution.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                WatchConflictReviewButton(execution: execution)
            }
        }
        .onAppear { prepare() }
        .onChange(of: execution.selectedRow?.id) { _, _ in
            prepare()
        }
        .onChange(of: loadKg) { _, value in execution.draftChanged(loadKg: value, reps: reps) }
        .onChange(of: reps) { _, value in execution.draftChanged(loadKg: loadKg, reps: value) }
        .sheet(isPresented: $showingRIR) { completionSheet }
        .sheet(isPresented: $showingForm) { formSheet }
    }

    // MARK: - Sections

    /// The selected exercise's header: navigation, set progress, live vitals and the current
    /// prescription. Each line is its own subview so the ones with conditionals stay readable.
    private func header(_ row: ExecutionRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            headerNavigation
            setProgressText(row)
            headerVitals
            headerLoad
            headerEffort
            headerNotes(row)
        }
    }

    /// Back, exercise name, plan and session buttons. The back button appears only when the watch
    /// may leave this exercise.
    @ViewBuilder
    private var headerNavigation: some View {
        HStack {
            if execution.canLeaveExercise {
                Button {
                    execution.backToList()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityIdentifier("watch-back-to-list")
            }
            Text(execution.selectedExerciseName)
                .font(.headline)
            Spacer()
            Button {
                showingPlan = true
            } label: {
                Image(systemName: "list.bullet")
            }
            .accessibilityIdentifier("watch-plan")
            Button {
                showingSession = true
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityIdentifier("watch-session")
        }
    }

    /// "Set n of m", or "Extra work · set n" for a set added beyond the plan.
    private func setProgressText(_ row: ExecutionRow) -> some View {
        Text(
            row.kind == .added
                ? "Extra work · set \(execution.selectedSetNumber)"
                : "Set \(execution.selectedSetNumber) of \(execution.selectedPlannedSets)"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    /// Heart rate when the watch has it, and the session clock.
    @ViewBuilder
    private var headerVitals: some View {
        HStack(spacing: 8) {
            if let heartRate = execution.heartRate {
                Label("\(heartRate) bpm", systemImage: "heart.fill")
                    .foregroundStyle(.red)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(
                    formattedDuration(execution.elapsed(at: context.date)),
                    systemImage: "timer"
                )
            }
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("watch-total-time")
        }
        .font(.caption)
        .monospacedDigit()
    }

    /// The load and reps this set will be logged with, as the plan or the draft names them.
    private var headerLoad: some View {
        Text("\(execution.selectedLoadLabel) × \(execution.selectedRepsLabel)")
            .font(.title3)
    }

    /// The effort the plan asks for on this set.
    private var headerEffort: some View {
        Text(execution.selectedEffortLabel)
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    /// The substitution note and the plan's velocity target, each only when one applies. Both are
    /// prescription details rather than live measurements.
    @ViewBuilder
    private func headerNotes(_ row: ExecutionRow) -> some View {
        if let note = execution.selectedSubstitutionNote {
            Text(note)
                .font(.caption2)
                .foregroundStyle(.blue)
                .accessibilityIdentifier("watch-substitution-note")
        }
        if row.kind == .planned,
           let target = execution.selectedItemForRow?.velocityTargetLabel {
            Text("target \(target)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("watch-target-velocity")
        }
    }

    private func idle(_ row: ExecutionRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if row.kind == .planned, let item = execution.selectedItemForRow {
                warmupSection(item)
            }
            loadRow
            repsRow
            if loadEntryNeeded {
                Text("Enter the load for this exercise.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if prescribedSetsExhausted(row) {
                Button {
                    execution.beginSet(loadKg: enteredLoadKg, reps: reps)
                } label: {
                    Text("Add set").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(execution.isPaused)
                .accessibilityIdentifier("watch-add-set")
            } else {
                Button {
                    execution.beginSet(loadKg: enteredLoadKg, reps: reps)
                } label: {
                    Text("Start set").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(execution.isPaused)
                .accessibilityIdentifier("watch-start-set")
            }
            Button("End exercise") {
                showingForm = true
            }
            .font(.footnote)
            .disabled(execution.isPaused)
            .accessibilityIdentifier("watch-end-exercise")
        }
    }

    private func runningSet(_ row: ExecutionRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Set time \(formattedDuration(execution.setDuration(at: context.date)))")
                    .font(.subheadline)
                    .monospacedDigit()
            }
            loadRow
            repsRow
            Button {
                completionStamp = execution.currentStamp()
                showingRIR = true
            } label: {
                Text("End set").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(logging || execution.isSavingSet || execution.isPaused)
            .accessibilityIdentifier("watch-end-set")
        }
    }

    @ViewBuilder
    private func warmupSection(_ item: PrescriptionItem) -> some View {
        if let warmups = item.warmup, !warmups.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Warm-up")
                    .font(.caption)
                    .foregroundStyle(.orange)
                ForEach(Array(warmups.enumerated()), id: \.offset) { index, warmup in
                    Button {
                        loadKg = warmup.loadKg
                        loadText = formatted(warmup.loadKg)
                        reps = warmup.reps
                    } label: {
                        HStack {
                            Text("Warm-up \(index + 1): \(warmup.loadLabel) × \(warmup.reps)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Use")
                                .font(.caption2)
                                .foregroundStyle(.blue)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(execution.isWorking || execution.isPaused)
                    .accessibilityIdentifier("watch-log-warmup-\(index)")
                }
                Text("Log a warm-up as a normal set and record RIR 6.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("watch-warmups")
        }
    }

    private var loadRow: some View {
        HStack {
            Text("Load").font(.caption2)
            Spacer()
            TextField("kg", text: $loadText)
                .multilineTextAlignment(.trailing)
                .accessibilityIdentifier("watch-load")
        }
        .onChange(of: loadText) { _, text in
            let normalized = text.replacingOccurrences(of: ",", with: ".")
            if let value = Double(normalized) {
                loadKg = max(0, value)
            }
        }
    }

    private var repsRow: some View {
        HStack {
            Text(isTimeBased ? "\(reps) sec" : "\(reps) reps")
                .font(.body)
                .monospacedDigit()
            Spacer()
            Button("−") { reps = max(0, reps - (isTimeBased ? 5 : 1)) }
            Button("+") { reps += isTimeBased ? 5 : 1 }
        }
        .accessibilityIdentifier("watch-reps")
    }

    private var isTimeBased: Bool {
        execution.selectedItemForRow?.isTimeBased == true
    }

    private var completionSheet: some View {
        ScrollView {
            VStack(spacing: 4) {
                Text("Reps in reserve").font(.headline)
                Text("\(formatted(loadKg)) kg × \(reps)\(isTimeBased ? "s" : "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if execution.selectedRow?.kind == .planned,
                   let target = execution.selectedItemForRow?.velocityTargetLabel {
                    Text("Target \(target)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("watch-velocity-target")
                }
                // The watch records the measurement; the server supplies any target. Allow
                // it for external-load work even when the plan has no target, but not for
                // bodyweight work.
                if offersVelocityInput {
                    TextField("Bar speed m/s", text: $velocityText)
                        .accessibilityIdentifier("watch-velocity")
                    if !velocityText.trimmingCharacters(in: .whitespaces).isEmpty,
                       parsedVelocity == nil {
                        Text("Speed must be a positive number.")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    TextField("Per-rep m/s", text: $repVelocityText)
                        .accessibilityIdentifier("watch-rep-velocity")
                    if let repVelocityError {
                        Text(repVelocityError)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
                ForEach(0...6, id: \.self) { value in
                    Button("\(value)") { save(rir: value) }
                }
                Button("Not recorded") { save(rir: nil) }
                Button("Cancel") {
                    completionStamp = nil
                    showingRIR = false
                }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var formExerciseId: String {
        execution.selectedRow?.exerciseId ?? ""
    }

    /// A rating already recorded is shown, not asked for again: the phone's value wins, and a
    /// second appends a competing row the report would have to choose from.
    private var formSheet: some View {
        ScrollView {
            VStack(spacing: 4) {
                Text("Form rating").font(.headline)
                if let existing = execution.formRating(exerciseId: formExerciseId) {
                    Text(
                        "Rated \(existing.rating) on "
                            + (existing.source == .phone ? "iPhone" : "Apple Watch")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Button("Done") { endExercise() }
                        .font(.caption2)
                } else {
                    Text("How well did this exercise move?").font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(1...5, id: \.self) { value in
                        Button("\(value)") { saveForm(rating: value) }
                    }
                    Button("Skip") { endExercise() }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func saveForm(rating: Int) {
        showingForm = false
        let exerciseId = formExerciseId
        Task {
            await execution.rateForm(exerciseId: exerciseId, rating: rating)
            endExercise()
        }
    }

    private func endExercise() {
        showingForm = false
        execution.doneWithExercise()
    }

    // MARK: - Actions

    /// Optional mean velocity for the set (VBT). Empty means "not measured"; a non-empty value
    /// must parse, so a typo cannot silently drop the measurement.
    /// A swapped or otherwise re-solved exercise has no issued target; allow an optional
    /// measurement for it, but keep bodyweight work free of a bar-speed prompt.
    private var offersVelocityInput: Bool {
        guard execution.selectedRow?.kind == .planned,
              let item = execution.selectedItemForRow else { return false }
        // The watch only records the measurement. A server target is optional; external-load
        // work can always be measured, while bodyweight work is not asked for bar speed.
        return !isBodyweight(item)
    }

    private func isBodyweight(_ item: PrescriptionItem) -> Bool {
        item.loadBasis == "bodyweight" || item.loadBasis == "bodyweight_total"
    }

    /// A nil load after a swap is unknown, not bodyweight. Force an explicit entry before the
    /// set can be started so a missing value is never recorded as 0 kg.
    /// A blank load field is unknown and must stay null, not become 0 kg.
    private var enteredLoadKg: Double? {
        loadText.trimmingCharacters(in: .whitespaces).isEmpty ? nil : loadKg
    }

    private var loadEntryNeeded: Bool {
        guard let row = execution.selectedRow else { return false }
        guard row.loadKg == nil else { return false }
        if let item = execution.selectedItemForRow, isBodyweight(item) { return false }
        return loadKg <= 0
    }

    private var parsedVelocity: Double? {
        let trimmed = velocityText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Double(trimmed), value > 0 else { return nil }
        return value
    }

    /// Per-rep velocities are optional, but a typo or too many values must not be dropped
    /// silently the way a rejected mean would be ignored.
    private var parsedRepVelocities: [RepVelocity]? {
        try? RepVelocityParser.parse(repVelocityText, reps: reps)
    }

    private var repVelocityError: String? {
        guard !repVelocityText.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        do {
            _ = try RepVelocityParser.parse(repVelocityText, reps: reps)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func save(rir: Int?) {
        let trimmed = velocityText.trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty || parsedVelocity != nil else { return }
        guard repVelocityError == nil else { return }
        showingRIR = false
        logging = true
        let velocity = parsedVelocity
        let perRep = parsedRepVelocities
        let completedAt = completionStamp
        completionStamp = nil
        Task {
            await execution.logSet(
                loadKg: enteredLoadKg,
                reps: reps,
                rir: rir,
                velocityMps: velocity,
                repVelocities: perRep,
                completedAt: completedAt
            )
            velocityText = ""
            repVelocityText = ""
            logging = false
            prepare()
        }
    }

    private func prepare() {
        guard let row = execution.selectedRow else { return }
        if let active = execution.activeSet,
           active.planItemIndex == (row.planItemIndex ?? -1),
           active.exerciseId == nil || active.exerciseId == row.exerciseId {
            loadKg = active.loadKg ?? 0
            loadText = active.loadKg.map { formatted($0) } ?? ""
            reps = active.reps ?? reps
            preparedFor = "\(row.id)-draft"
            return
        }
        // The execution row is authoritative, including a null prefill. The next planned group,
        // when one exists, supplies the load for this set; an addition or substitution never
        // falls back to the original exercise's load.
        let targetLoad = execution.selectedGroup?.loadKg ?? row.loadKg
        let targetReps = execution.selectedGroup?.repsLow
            ?? row.repsLow
            ?? row.repsHigh
        let loadKey = targetLoad.map { formatted($0) } ?? "nil"
        let repsKey = targetReps.map { String($0) } ?? "nil"
        let key = "\(row.id)-\(loadKey)-\(repsKey)"
        guard preparedFor != key else { return }
        preparedFor = key
        if let targetLoad {
            loadKg = targetLoad
            loadText = formatted(targetLoad)
        } else {
            loadKg = 0
            loadText = ""
        }
        reps = targetReps ?? 0
    }

    // MARK: - Helpers

    private var banner: String {
        if execution.pendingCount > 0 {
            return execution.isOffline
                ? "Saved on watch · \(execution.pendingCount) pending"
                : "Syncing · \(execution.pendingCount) pending"
        }
        return "Offline"
    }

    /// True once every prescribed set is done, so the only remaining action is an extra set.
    private func prescribedSetsExhausted(_ row: ExecutionRow) -> Bool {
        let planned = max(0, row.sets ?? 0)
        return planned > 0 && execution.selectedCompletedSets >= planned
    }

    private func formattedDuration(_ interval: TimeInterval) -> String {
        let seconds = Int(interval)
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    private func formatted(_ value: Double) -> String {
        value == value.rounded()
            ? String(Int(value))
            : String(format: "%.1f", value)
    }

    private func exerciseName(_ item: PrescriptionItem) -> String {
        guard let id = item.exerciseId, !id.isEmpty else { return "Exercise" }
        return id
            .split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

/// The watch's rest countdown with its extend and skip actions. The interval end date is owned by
/// the execution controller, so the bar never runs a rest of its own.
struct WatchRestBar: View {
    @ObservedObject var execution: WatchExecutionController
    var rest: RestInterval
    @State private var announced = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let complete = execution.restIsComplete(at: context.date)
            VStack(alignment: .leading, spacing: 4) {
                if complete {
                    Text("Rest complete").font(.subheadline)
                } else {
                    let remaining = Int((execution.restRemaining(at: context.date) ?? 0).rounded(.up))
                    Text("\(rest.isPaused ? "Rest paused" : "Rest") \(remaining / 60):\(String(format: "%02d", remaining % 60))")
                        .font(.subheadline)
                        .monospacedDigit()
                }
                if rest.isPaused {
                    Text("Resume the workout to continue the rest.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Button("+15s") { execution.extendRest(by: 15) }
                        Button("−15s") { execution.shortenRest(by: 15) }
                    }
                    .font(.caption2)
                }
            }
            // The timer is a local clock; buzz the wrist the moment it reaches zero.
            .onChange(of: complete) { _, isComplete in
                if isComplete, !announced {
                    announced = true
                    WKInterfaceDevice.current().play(.notification)
                } else if !isComplete {
                    announced = false
                }
            }
        }
    }
}
