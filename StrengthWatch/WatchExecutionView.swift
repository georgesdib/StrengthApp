import StrengthCore
import SwiftUI

/// The watch's live workout: starting, set capture, rest and the finish states.
struct WatchExecutionView: View {
    @ObservedObject var execution: WatchExecutionController
    @State private var showingSession = false
    @State private var showingPlan = false
    @State private var showingFinishFromIntent = false

    var body: some View {
        Group {
            switch execution.phase {
            case .starting:
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Starting…").font(.footnote)
                }
            case .finishing:
                WatchFinishProgressView(execution: execution)
            case .finished:
                WatchFinishedView(execution: execution)
            case .abandoned:
                VStack(spacing: 8) {
                    Text("Session discarded").font(.headline)
                    Text("Nothing was saved for this session.").font(.caption2)
                    Button("Done") { execution.clearLocal() }
                        .font(.footnote)
                        .accessibilityIdentifier("watch-discarded-done")
                }
            case .readOnly:
                WatchReadOnlyView(execution: execution)
            case .ended(let reason):
                WatchEndedView(execution: execution, reason: reason)
            default:
                if execution.selectedRow == nil {
                    WatchExerciseListView(
                        execution: execution,
                        showingSession: $showingSession,
                        showingPlan: $showingPlan
                    )
                } else {
                    WatchExerciseView(
                        execution: execution,
                        showingSession: $showingSession,
                        showingPlan: $showingPlan
                    )
                }
            }
        }
        .sheet(isPresented: $showingSession) {
            WatchSessionSheet(execution: execution)
        }
        .sheet(isPresented: $showingPlan) {
            WatchPlanView(execution: execution)
        }
        .sheet(isPresented: $showingFinishFromIntent) {
            WatchFinishView(execution: execution)
        }
        .onChange(of: execution.openFinishRequest) { _, _ in
            showingFinishFromIntent = true
        }
        // Finishing or discarding from a sheet leaves it presented over a screen that no longer
        // belongs to that sheet; close the stack when the phase leaves the active session.
        .onChange(of: execution.phase) { _, phase in
            if phase != .active {
                showingSession = false
                showingPlan = false
            }
        }
    }
}

// MARK: - Session sheet

/// The session sheet for the running workout: set corrections, notes and the finish action.
struct WatchSessionSheet: View {
    @ObservedObject var execution: WatchExecutionController
    @Environment(\.dismiss) private var dismiss
    @State private var showingFinish = false
    @State private var showingCorrection = false
    @State private var correctionLoad = ""
    @State private var correctionReps = ""
    @State private var correctionRir = ""
    @State private var correctionVelocity = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Session").font(.headline)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityIdentifier("watch-session-close")
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Elapsed \(elapsed(at: context.date))")
                        .font(.title3)
                        .monospacedDigit()
                }
                Text("Sets \(execution.completedSetCount) done · \(max(0, plannedSets - execution.completedSetCount)) remaining")
                    .font(.caption)
                if execution.pendingSetCount > 0 {
                    Text("\(execution.pendingSetCount) sets pending")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("Volume \(Int(execution.tonnageKg)) kg\(execution.pendingCount > 0 ? " (provisional)" : "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let next = execution.nextExerciseName {
                    Text("Next: \(next)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                WatchStaleWarning(isStale: execution.isStale)
                Text(execution.isOffline ? "Offline — changes stay on the watch" : "Connected to home server")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(execution.syncStatusText)
                    .font(.caption2)
                    .foregroundStyle(execution.pendingCount > 0 ? .orange : .secondary)
                    .accessibilityIdentifier("watch-sync-status")
                if execution.isWorking || execution.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                }
                if let banner = execution.liveness.banner {
                    Text(banner)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if let error = execution.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                WatchConflictReviewButton(execution: execution)
                WatchSceneNotice(execution: execution)
                if execution.isPaused {
                    Label("Workout paused", systemImage: "pause.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("watch-workout-paused")
                    Text(execution.pausedCopy)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if execution.canControlPause {
                    Button(execution.isPaused ? "Resume workout" : "Pause workout") {
                        if execution.isPaused {
                            execution.resumeWorkout()
                        } else {
                            execution.pauseWorkout()
                        }
                    }
                    .font(.footnote)
                    .accessibilityIdentifier(
                        execution.isPaused ? "watch-resume-workout" : "watch-pause-workout"
                    )
                } else if !execution.isPaused {
                    Text("Started on iPhone — pause is controlled there. This watch mirrors the paused state.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button("Refresh") {
                    Task { await execution.reconcileNow() }
                }
                .font(.footnote)
                .accessibilityIdentifier("watch-session-refresh")
                Button("Retry sync") {
                    Task { await execution.flushNow() }
                }
                .font(.footnote)
                if execution.canUndo {
                    Button("Undo last set") { execution.undoLastSet() }
                        .font(.footnote)
                        .disabled(execution.isPaused)
                }
                if let set = execution.lastConfirmedSet {
                    Button("Correct set \(set.setIndex ?? 0)") {
                        correctionLoad = set.loadKg.map { String($0) } ?? ""
                        correctionReps = set.reps.map(String.init) ?? ""
                        correctionRir = set.rir.map(String.init) ?? ""
                        correctionVelocity = set.velocity.map { String($0) } ?? ""
                        showingCorrection = true
                    }
                    .font(.footnote)
                    .disabled(execution.isPaused)
                    .accessibilityIdentifier("watch-correct-last-set")
                    Button("Remove set \(set.setIndex ?? 0)", role: .destructive) {
                        Task { await execution.removeLastSet() }
                    }
                    .font(.footnote)
                    .disabled(execution.isPaused)
                    .accessibilityIdentifier("watch-remove-last-set")
                }
                Button("Finish") { showingFinish = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(execution.isPaused)
                    .accessibilityIdentifier("watch-open-finish")
            }
        }
        .sheet(isPresented: $showingFinish) {
            WatchFinishView(execution: execution)
        }
        .sheet(isPresented: $showingCorrection) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Correct set").font(.headline)
                    TextField("Load kg", text: $correctionLoad)
                    TextField("Reps", text: $correctionReps)
                    TextField("RIR", text: $correctionRir)
                    TextField("Velocity m/s", text: $correctionVelocity)
                    if let error = execution.lastError {
                        Text(error).font(.caption2).foregroundStyle(.red)
                    }
                    Button("Save") {
                        Task {
                            await execution.correctLastSet(
                                loadKg: Self.parse(correctionLoad),
                                reps: Int(correctionReps),
                                rir: Int(correctionRir),
                                velocityMps: Self.parse(correctionVelocity)
                            )
                            showingCorrection = execution.lastError != nil
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(execution.isWorking || execution.isPaused)
                    Button("Cancel") { showingCorrection = false }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private static func parse(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        return value.isEmpty ? nil : Double(value)
    }

    private var plannedSets: Int {
        execution.planItems.reduce(0) { $0 + ($1.sets ?? 0) }
    }

    private func elapsed(at date: Date) -> String {
        let seconds = Int(execution.elapsed(at: date))
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}

/// A Home scene that did not run, shown where the transition happened instead of failing
/// silently. The detail says which case it was: no home, no scene, or HomeKit refusing.
struct WatchSceneNotice: View {
    @ObservedObject var execution: WatchExecutionController

    var body: some View {
        if let notice = execution.sceneNotice {
            VStack(alignment: .leading, spacing: 2) {
                Text("Home scene: \(notice)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                Button("Dismiss") { execution.dismissSceneNotice() }
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("watch-scene-notice")
        }
    }
}

// MARK: - Finish states

/// Shown while the finished session is still being saved, including the discard escape hatch.
struct WatchFinishProgressView: View {
    @ObservedObject var execution: WatchExecutionController
    @State private var confirmingDiscard = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("Finish saved on watch").font(.headline)
                Text(execution.finishStatusText)
                    .font(.caption2)
                    .foregroundStyle(
                        execution.finishDeliveryState == .serverCommitted
                            ? Color.secondary
                            : Color.orange
                    )
                    .accessibilityIdentifier("watch-finish-state")
                if execution.pendingCount > 0 {
                    Text("\(execution.pendingCount) pending")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if let error = execution.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                WatchConflictReviewButton(execution: execution)
                WatchSceneNotice(execution: execution)
                if execution.isPaused {
                    Label("Workout paused", systemImage: "pause.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("watch-workout-paused")
                    Text(execution.pausedCopy)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if execution.canControlPause {
                    Button(execution.isPaused ? "Resume workout" : "Pause workout") {
                        if execution.isPaused {
                            execution.resumeWorkout()
                        } else {
                            execution.pauseWorkout()
                        }
                    }
                    .font(.footnote)
                    .accessibilityIdentifier(
                        execution.isPaused ? "watch-resume-workout" : "watch-pause-workout"
                    )
                } else if !execution.isPaused {
                    Text("Started on iPhone — pause is controlled there. This watch mirrors the paused state.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                WatchHealthKitStatus(execution: execution)
                Button("Retry sync") {
                    Task { await execution.flushNow() }
                }
                .font(.footnote)
                Button("Discard session") { confirmingDiscard = true }
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .confirmationDialog(
            "Discard this session?",
            isPresented: $confirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard session", role: .destructive) {
                Task { await execution.discard() }
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("The workout is abandoned and the local record is cleared.")
        }
    }
}

/// The end state of a workout finished from the watch.
struct WatchFinishedView: View {
    @ObservedObject var execution: WatchExecutionController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("Workout complete").font(.headline)
                Text("\(execution.completedSetCount) sets")
                    .font(.caption)
                Text(execution.finishStatusText)
                    .font(.caption2)
                    .foregroundStyle(
                        execution.finishDeliveryState == .serverCommitted
                            ? Color.secondary
                            : Color.orange
                    )
                    .accessibilityIdentifier("watch-finish-state")
                if execution.finishDeliveryState == .phoneHeld {
                    Button("Check sync") {
                        Task { await execution.reconcileNow() }
                    }
                    .font(.footnote)
                    .accessibilityIdentifier("watch-finish-check-sync")
                }
                if execution.offPlanNoted {
                    Text("Plan changed while offline — some sets were kept off-plan.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                WatchConflictReviewButton(execution: execution)
                WatchHealthKitStatus(execution: execution)
                Button("Done") { execution.dismissSummary() }
                    .font(.footnote)
                    .accessibilityIdentifier("watch-done")
            }
        }
    }
}

// MARK: - Ownership and ended states

/// Shown when logging moved to the phone: the session stays visible but cannot be added to.
struct WatchReadOnlyView: View {
    @ObservedObject var execution: WatchExecutionController
    @State private var confirmingClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("Logging moved to the phone")
                    .font(.headline)
                Text("This watch can still show the session but cannot add sets.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(execution.completedSetCount) sets recorded")
                    .font(.caption)
                if execution.pendingCount > 0 {
                    Text("\(execution.pendingCount) waiting on the phone's session")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                WatchConflictReviewButton(execution: execution)
                Button("Clear record") { confirmingClear = true }
                    .font(.footnote)
            }
        }
        .confirmationDialog(
            "Clear the local record?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear record", role: .destructive) { execution.clearLocal() }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("The workout stays on the phone; nothing is abandoned.")
        }
    }
}

/// Shown when the session ended elsewhere, with the reason the server or phone reported.
struct WatchEndedView: View {
    @ObservedObject var execution: WatchExecutionController
    var reason: WatchEndedReason
    @State private var confirmingClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(reason.title)
                    .font(.headline)
                    .accessibilityIdentifier("watch-ended-title")
                Text(reason.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(execution.completedSetCount) sets were recorded on this watch.")
                    .font(.caption)
                WatchHealthKitStatus(execution: execution)
                Button("Clear record") { confirmingClear = true }
                    .font(.footnote)
            }
        }
        .confirmationDialog(
            "Clear the local record?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear record", role: .destructive) { execution.clearLocal() }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("The local snapshot is removed. The server's record is unchanged.")
        }
    }
}

// MARK: - HealthKit save status

/// The Health save status of the watch session, including when the phone saved the fallback.
struct WatchHealthKitStatus: View {
    @ObservedObject var execution: WatchExecutionController

    var body: some View {
        if let state = execution.healthKitState {
            switch state {
            case .pending:
                Text("Saving workout to Health…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .saved:
                if execution.healthKitSavedByPhone {
                    Text("Saved on iPhone without heart rate")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Saved to Health")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if execution.effortState == .unavailable {
                    Text("Effort was not saved.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            case .unsaved:
                if execution.healthFallbackPending {
                    Text("Saving on iPhone without heart rate…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if !execution.healthKitNoticeDismissed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("The HealthKit workout was not saved.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        if let failure = execution.healthKitFailure {
                            Text(failure)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Try again") {
                                Task { await execution.retryHealthKit() }
                            }
                            Button("Dismiss") { execution.dismissHealthKitNotice() }
                        }
                        .font(.caption2)
                    }
                }
            }
        }
    }
}
