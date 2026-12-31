import Foundation
import SwiftUI
import StrengthCore

/// The Today tab: readiness, review nudges, the issued plan and the entry point to a workout.
struct TodayView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var offline: OfflineCaptureCoordinator
    @ObservedObject private var mutations: PendingMutationCoordinator
    /// The manual-save offer for a definitively refused start group (issue #6); the drain
    /// coordinator owns it so `AppModel` does not grow.
    @ObservedObject private var drain: OfflineDrainCoordinator
    @State private var lastIssueKey: String?
    @State private var lastIssueIllnessRecovery: Bool?
    @State private var lastIssueIllnessAck: Bool?
    @State private var lastIssueConfirmations: [String: Bool]?
    @State private var lastIssueScheduledDeloadDecision: ScheduledDeloadDecisionRequest?
    @State private var lastIssueSettings = PlanSettings()
    @State private var selectedScheduledDeloadDecision: String?
    @State private var selectedDropConfirmation: Bool?
    /// Set while a decision sheet is submitting, so its dismissal cannot clear the new request.
    @State private var confirmationSubmitted = false
    @State private var draftSettings = PlanSettings()
    @State private var showingPlanSettings = false
    @State private var showingWorkout = false
    @State private var showingReview = false
    @State private var startAfterReview = false
    @State private var confirmingDiscardOffline = false
    @State private var confirmingDiscardManualSave = false
    @State private var showingActiveWorkoutFromIntent = false
    /// Starting an episode changes the plan flow until the athlete ends it, so a stray tap must
    /// not do it. The confirmation lives on the button, next to the action it guards.
    @State private var confirmingIllnessStart = false
    /// The last in-flight plan progress, kept so the ready card can show how long this screen
    /// watched the plan build. View-only; it is never part of the plan or its cache.
    @State private var lastPlanGeneration: PlanProgress?

    init(model: AppModel) {
        _model = ObservedObject(wrappedValue: model)
        _offline = ObservedObject(wrappedValue: model.offline)
        _mutations = ObservedObject(wrappedValue: model.mutations)
        _drain = ObservedObject(wrappedValue: model.drain)
    }

    var body: some View {
        NavigationStack {
            List {
                if model.phase != .paired || offline.isQuarantined {
                    Section("Offline") {
                        if offline.isQuarantined {
                            Label("Saved offline work belongs to a different server. Pair that server or discard it.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        } else {
                            Text("Not paired. Work recorded now stays on this iPhone and syncs after pairing.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if offline.hasExpiredCachedPlan {
                            Label("A saved plan has expired. It cannot sync; discard it if you no longer need it.", systemImage: "clock.badge.exclamationmark")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        if model.phase != .paired {
                            Button("Pair this device") {
                                model.showingPairingSheet = true
                            }
                            .accessibilityIdentifier("pair-from-today")
                        }
                        if model.hasUnsyncedOfflineWork {
                            Button("Discard offline work", role: .destructive) {
                                confirmingDiscardOffline = true
                            }
                        }
                    }
                }
                if model.todaySummaryEnabled {
                    TodaySummarySection(model: model)
                        .id(model.chatModelChoice)
                }
                if let header = model.today?.programmeHeader {
                    ProgrammeHeaderSection(
                        header: header,
                        onDecide: { decision in
                            Task {
                                await model.decideScheduledDeload(
                                    decision,
                                    idempotencyKey: UUID().uuidString.lowercased()
                                )
                            }
                        },
                        onPostpone: { until in
                            Task {
                                await model.postponeScheduledDeload(
                                    until,
                                    idempotencyKey: UUID().uuidString.lowercased()
                                )
                            }
                        }
                    )
                }
                if !model.reviewNudges.isEmpty {
                    Section {
                        ForEach(model.reviewNudges) { nudge in
                            NudgeReviewCard(nudge: nudge, model: model)
                            if nudge.id != model.reviewNudges.last?.id {
                                Divider()
                            }
                        }
                    } header: {
                        Text("Review")
                    }
                    .accessibilityIdentifier("today-nudges")
                }
                if let error = model.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        Button("Try again") {
                            Task { await model.refresh() }
                        }
                    }
                }

                if let error = mutations.mutationError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                if let rejection = mutations.executionChangeRejection {
                    Section("Plan change not applied") {
                        Label(rejection.message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Text("The workout kept the sets already recorded.")
                            .font(.footnote)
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
                }

                if case .failed(let message) = model.prescriptionState,
                   lastIssueKey != nil {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Button("Retry issue") { retryIssue() }
                    }
                }

                if case .noSessionAvailable(let info) = model.prescriptionState {
                    Section("No workout available") {
                        Label(info.message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        ForEach(info.reasons.keys.sorted(), id: \.self) { key in
                            Text("\(Self.label(key)): \(info.reasons[key] ?? "")")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(info.suggestions, id: \.self) { suggestion in
                            Text("• \(suggestion)")
                                .font(.footnote)
                        }
                        Button("Choose a session") {
                            draftSettings = model.planSettings
                            showingPlanSettings = true
                        }
                        .accessibilityIdentifier("choose-session-fallback")
                    }
                }

                if !mutations.pendingMutations.isEmpty {
                    Section("Pending operation") {
                        Text("A request was sent but not confirmed. It is kept with its original operation ID and will be retried against the server.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ForEach(mutations.pendingMutations) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.kind.label)
                                    .font(.subheadline)
                                Text("\(entry.state == .conflict ? "Conflict" : "Awaiting confirmation") · \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let target = entry.targetId {
                                    Text(target)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if let detail = Self.pendingDetail(entry) {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .accessibilityIdentifier("pending-detail")
                                }
                            }
                        }
                        if let message = mutations.recoveryMessage {
                            Text(message).foregroundStyle(.red)
                        }
                        Button {
                            Task { await mutations.retryPendingMutations() }
                        } label: {
                            HStack {
                                Spacer()
                                if mutations.isRecovering {
                                    ProgressView()
                                } else {
                                    Text("Retry pending operation")
                                }
                                Spacer()
                            }
                        }
                        .disabled(mutations.isRecovering || model.isSaving)
                        Button("Discard pending operation", role: .destructive) {
                            mutations.discardPendingMutations()
                        }
                        .disabled(model.isSaving)
                    }
                }

                if let issue = model.recoveryIssue {
                    Section("Recovery") {
                        switch issue {
                        case .serverActiveWorkout(let workoutId, let sessionType):
                            Text("The server has an active workout that this session did not have locally.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text("\(sessionType ?? "Workout") · \(workoutId)")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            NavigationLink {
                                ActiveWorkoutView(model: model)
                            } label: {
                                Label("Open on this iPhone", systemImage: "iphone")
                            }
                            Button("Abandon server workout", role: .destructive) {
                                Task { await model.abandonRecoveredWorkout() }
                            }
                            .disabled(model.isSaving)
                            Button("Dismiss") { model.clearRecoveryIssue() }

                        case .workoutEndedElsewhere(let workoutId):
                            Text("Workout \(workoutId) is no longer active on the server. It may have been completed or abandoned elsewhere.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("Refresh server state") {
                                Task { await model.refresh() }
                            }
                            Button("Clear local state") {
                                Task { await model.discardLocalWorkout() }
                            }

                        case .prescriptionUnavailable(let reason):
                            // The manual-save section below explains an eligible refusal
                            // and the choice; this duplicate recovery section is suppressed
                            // while that offer is derived (issue #6).
                            if drain.manualSaveOffer == nil || offline.isQuarantined {
                                Text(reason)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Button("Refresh server state") {
                                    Task {
                                        await model.refresh()
                                        model.clearRecoveryIssue()
                                    }
                                }
                                Button("Dismiss") { model.clearRecoveryIssue() }
                            }
                        }
                    }
                }

                if let message = offline.recoveryMessage {
                    Section("Offline recovery") {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Text("The local recovery file could not be read. Offline capture is paused; retry or explicitly discard the unreadable file.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Retry recovery load") {
                            _ = model.retryOfflineRecovery()
                        }
                        Button("Discard unreadable recovery data", role: .destructive) {
                            confirmingDiscardOffline = true
                        }
                    }
                }

                if let conflict = offline.recoveryConflict {
                    Section("Offline recovery conflict") {
                        Text("The active workout is \(conflict.currentWorkoutID), but the recovered capture belongs to \(conflict.recoveredWorkoutID) with \(conflict.pendingOperationCount) pending operation(s).")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        Text("Choose which work to keep. The other side is discarded explicitly.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Keep current workout and discard recovered work", role: .destructive) {
                            Task { _ = await model.keepCurrentWorkoutAndDiscardRecoveredWork() }
                        }
                        Button("Use recovered workout") {
                            _ = model.useRecoveredWorkoutAfterConflict()
                        }
                    }
                }

                if let error = offline.persistenceError {
                    Section("Offline capture write failed") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let error = offline.telemetryError {
                    Section("Execution timing") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                referenceSection(model)

                if let offer = drain.manualSaveOffer, !offline.isQuarantined {
                    Section("Save this workout?") {
                        manualSaveContent(offer)
                    }
                }

                if offline.hasPendingCapture {
                    Section("Offline capture") {
                        Label(
                            offline.isOffline ? "Offline — saved on this phone" : "Pending server acknowledgement",
                            systemImage: offline.isOffline ? "wifi.slash" : "clock.arrow.circlepath"
                        )
                        .foregroundStyle(.orange)
                        if let error = offline.syncError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        if offline.isSyncing {
                            HStack {
                                ProgressView()
                                Text("Syncing…")
                            }
                        } else {
                            Button("Sync now") {
                                Task { await model.syncOfflineCapture() }
                            }
                            .disabled(model.isSaving)
                        }
                        ForEach(offline.pendingOperations) { operation in
                            HStack {
                                Text(operation.kind.label)
                                Spacer()
                                if operation.state == .expired {
                                    Text("Expired")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                    Button("Discard", role: .destructive) {
                                        Task { _ = await model.discardOfflineOperation(operation.operationId) }
                                    }
                                    .font(.caption)
                                } else if operation.state == .failed || operation.state == .conflict {
                                    Text(operation.state.rawValue.capitalized)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                    Button("Retry") {
                                        Task { _ = await model.retryOfflineOperation(operation.operationId) }
                                    }
                                    .font(.caption)
                                    Button("Discard", role: .destructive) {
                                        Task { _ = await model.discardOfflineOperation(operation.operationId) }
                                    }
                                    .font(.caption)
                                } else if operation.isCancellable {
                                    Button("Cancel", role: .destructive) {
                                        Task { _ = await model.cancelOfflineOperation(operation.operationId) }
                                    }
                                    .font(.caption)
                                } else {
                                    Text("Pending")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("Discard all local capture", role: .destructive) {
                            confirmingDiscardOffline = true
                        }
                        .font(.footnote)
                    }
                }

                Section("Training") {
                    trainingContent
                }
                .disabled(!mutations.pendingMutations.isEmpty)

                Section("Server") {
                    LabeledContent("Date", value: model.today?.date
                                   ?? model.bootstrap?.serverDate ?? "—")
                    if let bootstrap = model.bootstrap {
                        LabeledContent("Time", value: Self.clockLabel(bootstrap.serverTime))
                        LabeledContent("Time zone", value: bootstrap.serverTimezone)
                    }
                    LabeledContent("Route", value: model.serverRouteLabel)
                        .accessibilityIdentifier("today-server-route")
                    LabeledContent("Last refresh", value: model.lastRefreshText)
                        .accessibilityIdentifier("today-last-refresh")
                    LabeledContent("Sync", value: model.syncStatusText)
                        .accessibilityIdentifier("today-sync-status")
                }

                if let guidance = model.watchPairing.healthGuidance,
                   model.watchPairing.link != nil {
                    Section("Apple Watch") {
                        LabeledContent("Status", value: model.watchPairing.statusText)
                        Text(guidance)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                }

                Section("Illness") {
                    illnessContent
                }

                Section("Active workout") {
                    if let workout = model.activeWorkout ?? model.today?.activeWorkout {
                        LabeledContent("Session", value: workout.sessionType ?? "Workout")
                        if let date = workout.forDate {
                            LabeledContent("Date", value: date)
                        }
                        LabeledContent("Status", value: workout.status)
                        if let started = workout.startedAt {
                            LabeledContent("Started", value: started)
                            // The start card is gone once the workout begins, so this section is
                            // the way back into it after leaving the screen — online or offline.
                            NavigationLink {
                                ActiveWorkoutView(model: model)
                            } label: {
                                Label("Open workout", systemImage: "figure.strengthtraining.traditional")
                            }
                        }
                    } else {
                        Text("No active workout")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Today")
            .navigationDestination(isPresented: $showingActiveWorkoutFromIntent) {
                ActiveWorkoutView(model: model)
            }
            .onChange(of: model.openActiveWorkoutRequest) { _, _ in
                showingActiveWorkoutFromIntent = true
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await model.manualRefresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.isRefreshing || model.isImportingHealthKit)
                    .accessibilityLabel("Refresh today")
                }
            }
            .refreshable { await model.manualRefresh() }
            .onAppear {
                drain.refreshManualSaveOffer()
            }
            .task {
                if model.today == nil {
                    await model.refresh()
                }
            }
            .overlay {
                if model.isRefreshing && model.today == nil {
                    ProgressView("Loading today…")
                }
            }
            .navigationDestination(isPresented: $showingWorkout) {
                ActiveWorkoutView(model: model)
            }
            .sheet(isPresented: $showingPlanSettings) {
                PlanSettingsView(settings: $draftSettings) {
                    showingPlanSettings = false
                    beginPrescription(with: draftSettings)
                }
            }
            .sheet(isPresented: $showingReview, onDismiss: {
                if startAfterReview {
                    startAfterReview = false
                    showingWorkout = true
                }
            }) {
                PrescriptionPreviewView(model: model) {
                    startAfterReview = true
                    showingReview = false
                }
            }
            .alert("Discard this workout?", isPresented: $confirmingDiscardManualSave) {
                Button("Discard workout", role: .destructive) {
                    Task { _ = await drain.declineManualSave() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only this workout's captured work will be removed. Nothing unsent will reach the server, and other queued work is untouched.")
            }
            .alert("Discard all offline capture?", isPresented: $confirmingDiscardOffline) {
                Button("Discard", role: .destructive) {
                    Task { _ = await model.discardAllOfflineCapture() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The cached workout and every queued local operation will be removed. Nothing unsent will reach the server.")
            }
            .alert("Illness episode is active", isPresented: showingIllnessPrompt) {
                Button("Recovery session") {
                    issuePrescription(illnessRecovery: true)
                }
                Button("Train normally") {
                    issuePrescription(illnessAck: true)
                }
                Button("Cancel", role: .cancel) { model.clearPrescription() }
            } message: {
                Text(illnessPromptText)
            }
            .sheet(isPresented: showingConfirmation) {
                NavigationStack {
                    Form {
                        if let scheduled = scheduledDeloadConfirmation {
                            Section("Scheduled deload") {
                                Text(scheduled["reason"]?.stringValue
                                     ?? "A scheduled deload is due.")
                                Text("Defer skips this prescription only. The deload will be offered again at the next eligible prescription. Dismiss skips this scheduled block.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                decisionButton(
                                    "Accept deload",
                                    selected: selectedScheduledDeloadDecision == "accept"
                                ) {
                                    chooseScheduledDeloadDecision("accept")
                                }
                                decisionButton(
                                    "Defer one prescription",
                                    selected: selectedScheduledDeloadDecision == "defer"
                                ) {
                                    chooseScheduledDeloadDecision("defer")
                                }
                                decisionButton(
                                    "Dismiss for this block",
                                    selected: selectedScheduledDeloadDecision == "dismiss"
                                ) {
                                    chooseScheduledDeloadDecision("dismiss")
                                }
                            }
                        }
                        if hasDropConfirmation {
                            Section("Volume drop") {
                                Text("Choose independently whether to apply the suggested volume drop.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                decisionButton(
                                    "Apply volume drop",
                                    selected: selectedDropConfirmation == true
                                ) {
                                    chooseDropConfirmation(true)
                                }
                                decisionButton(
                                    "Proceed without volume drop",
                                    selected: selectedDropConfirmation == false
                                ) {
                                    chooseDropConfirmation(false)
                                }
                            }
                        }
                    }
                    .navigationTitle("Training decisions")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") {
                                selectedScheduledDeloadDecision = nil
                                selectedDropConfirmation = nil
                                model.clearPrescription()
                            }
                        }
                    }
                    .onAppear { confirmationSubmitted = false }
                }
            }
        }
    }

    /// The manual-save offer for a workout whose start the server definitively refused
    /// (issue #6): why it could not start, exactly what confirming would save, and the
    /// choice. Nothing is sent until Save is tapped. Rows are leading-aligned text that
    /// wraps, so the section reads the same in portrait and landscape.
    @ViewBuilder
    private func manualSaveContent(_ offer: ManualSaveOffer) -> some View {
        let summary = offer.summary
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "This workout could not be started on the server.",
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.orange)
            Text(summary.refusalReason)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(
                "The work you recorded is saved on this iPhone. You can save it as a "
                    + "manual workout, or discard just this workout."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
            if let dateLabel = summary.dateLabel {
                LabeledContent("Date", value: dateLabel)
            }
            if let startedAt = summary.startedAt {
                LabeledContent(
                    "Started",
                    value: startedAt.formatted(date: .omitted, time: .shortened)
                )
            }
            if let endedAt = summary.endedAt {
                LabeledContent(
                    summary.endIsDerived ? "Last activity" : "Finished",
                    value: endedAt.formatted(date: .omitted, time: .shortened)
                )
            }
            if let duration = summary.durationMinutes {
                LabeledContent("Duration", value: "\(Int(duration.rounded())) min")
            }
            if let sessionRpe = summary.sessionRpe {
                LabeledContent(
                    "Session RPE",
                    value: sessionRpe.formatted(.number.precision(.fractionLength(0...1)))
                )
            }
            if !summary.originLabels.isEmpty {
                LabeledContent(
                    "Recorded on", value: summary.originLabels.joined(separator: " and ")
                )
            }
        }
        .font(.subheadline)
        ForEach(summary.exercises) { exercise in
            VStack(alignment: .leading, spacing: 2) {
                Text(exercise.displayName)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                ForEach(Array(exercise.setLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        ForEach(summary.formLines, id: \.self) { line in
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        ForEach(summary.warnings, id: \.self) { warning in
            Label(warning, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
        Button {
            Task { _ = await drain.confirmManualSave() }
        } label: {
            Text("Save as manual workout")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isSaving || offline.isSyncing)
        .accessibilityIdentifier("manual-save-confirm")
        Button("Discard workout", role: .destructive) {
            confirmingDiscardManualSave = true
        }
        .disabled(model.isSaving)
        .accessibilityIdentifier("manual-save-discard")
        Text("Nothing is sent to the server until you tap Save as manual workout.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var trainingContent: some View {
        if model.canWrite {
            if offline.finishPending {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Finished locally — waiting to sync", systemImage: "clock.badge.checkmark")
                        .foregroundStyle(.orange)
                    Text("The session is saved on this phone but is not server-confirmed yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if offline.isSyncing {
                        HStack { ProgressView(); Text("Syncing…") }
                    } else {
                        Button("Sync now") {
                            Task { await model.syncOfflineCapture() }
                        }
                        .font(.footnote)
                    }
                    Button("Cancel queued finish", role: .destructive) {
                        Task { _ = await model.cancelOfflineFinish() }
                    }
                    .font(.footnote)
                }
                .accessibilityIdentifier("offline-finish-pending")
            } else if let workout = model.activeWorkout {
                // Only a workout this phone holds can be resumed. A workout the server still
                // reports after a local finish is stale: the card used to appear anyway and open
                // an empty screen. A server-only workout is offered through the recovery banner,
                // which can adopt or abandon it.
                NavigationLink {
                    ActiveWorkoutView(model: model)
                } label: {
                    Label("Resume workout (\(workout.sessionType ?? "session"))",
                          systemImage: "figure.strengthtraining.traditional")
                }
                .accessibilityIdentifier("resume-workout")
            } else {
                if model.canPrescribe {
                    if case .generating(let progress) = model.prescriptionState {
                        generatingCard(progress)
                            .onChange(of: progress, initial: true) { _, latest in
                                lastPlanGeneration = latest
                            }
                    } else if case .issued(let issued) = model.prescriptionState {
                        readyCard(issued)
                    } else {
                        Button {
                            startPrescription()
                        } label: {
                            Label("Request workout", systemImage: "play.circle")
                        }
                        .accessibilityIdentifier("start-workout")
                        .disabled(model.isSaving || offline.isOffline || offline.hasPendingCapture)
                        if offline.isOffline || offline.hasPendingCapture {
                            Text("Requesting a workout requires the server.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } else if model.bootstrap != nil {
            Text("This server has iOS writes disabled.")
                .foregroundStyle(.secondary)
        }
    }

    /// The issued-plan card: the readiness confirmation, server warnings, any omission note and
    /// the review/replace actions.
    /// What the offline library is doing, in one place: downloading, ready, or needing attention.
    ///
    /// It reads the prepared date and the last failure from the model, so the status survives a
    /// relaunch and a failure is shown instead of a row that simply vanishes.
    @ViewBuilder
    private func referenceSection(_ model: AppModel) -> some View {
        if case .running(let done, let total) = model.referenceCapture {
            Section("Offline data") {
                ProgressView(
                    value: Double(done),
                    total: Double(max(total, 1))
                ) {
                    Text("Preparing exercises… \(done)/\(total)")
                }
                Text("Detail and history for the exercise library, downloaded while the server is reachable.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else if let failure = model.referenceDiagnostic {
            Section("Offline data") {
                Label("Offline data could not update", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Try again") {
                    Task { await model.downloadReferenceBundle(force: true) }
                }
            }
        } else if let preparedAt = model.referencePreparedAt {
            Section("Offline data") {
                Label("Offline data ready", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                Text("Updated " + preparedAt.formatted(.relative(presentation: .numeric)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func readyCard(_ issued: IssuedPlanResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            readyHeading(issued)
            if let generation = lastPlanGeneration,
               generation.issuedPlanId == issued.issuedPlanId {
                Text("Generated in \(generation.elapsedSeconds)s")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("plan-generation-time")
            }
            if !issued.warnings.isEmpty {
                Text(issued.warnings.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let modified = Self.modification(for: issued.plan), modified.applied == true {
                modificationNotice(modified, injury: Self.isInjuryModified(issued.plan))
            }
            readyActions()
        }
        // Retire the card when the start window closes, even while the review sheet it presents
        // covers Today: the server would refuse the start either way (R7 plan lifetime).
        .task(id: issued.expiresAt) {
            guard let remaining = PlanExpiry.remaining(until: issued.expiresAt) else { return }
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            model.expireIssuedPlan()
        }
    }

    /// The "Workout ready" title, the session identity and the exercise count.
    @ViewBuilder
    private func readyHeading(_ issued: IssuedPlanResponse) -> some View {
        Label("Workout ready", systemImage: "checkmark.circle.fill")
            .font(.headline)
            .foregroundStyle(.green)
            .accessibilityIdentifier("workout-ready")
        Text("\(Self.label(issued.sessionType)) · \(issued.forDate)")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        Text("\(issued.plan.items.count) exercise\(issued.plan.items.count == 1 ? "" : "s")")
            .font(.caption)
            .foregroundStyle(.secondary)
        expiryCountdown(issued.expiresAt)
    }

    /// Time left before the plan's start window closes, ticking once a second.
    ///
    /// Display only: `readyCard`'s task retires the plan at zero, so this label never drives
    /// state. The last fifteen minutes warn in orange.
    @ViewBuilder
    private func expiryCountdown(_ expiresAt: String) -> some View {
        if let expiry = PlanExpiry.date(from: expiresAt) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = expiry.timeIntervalSince(context.date)
                Label(
                    "Start window closes in \(PlanExpiry.text(for: remaining))",
                    systemImage: "timer"
                )
                .font(.caption)
                .foregroundStyle(
                    remaining <= PlanExpiry.warningThreshold ? Color.orange : Color.secondary
                )
                .accessibilityIdentifier("plan-expiry-countdown")
            }
        }
    }

    /// The server's omission note. `injury` selects the injury wording, icon and identifier;
    /// otherwise the server's neutral label is shown.
    @ViewBuilder
    private func modificationNotice(_ modified: SessionModification, injury: Bool) -> some View {
        Divider()
        Label(
            injury ? "Injury-modified session" : (modified.label ?? "Modified session"),
            systemImage: injury ? "bandage.fill" : "exclamationmark.triangle.fill"
        )
        .font(.subheadline)
        .foregroundStyle(.orange)
        .accessibilityIdentifier(injury ? "injury-modified" : "modified-session")
        if let slots = modified.omittedSlots, !slots.isEmpty {
            Text("Omitted: \(slots.map { Self.label($0.slot) }.joined(separator: ", ")). Main lift unchanged.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(slots, id: \.slot) { slot in
                if let reason = slot.reason, !reason.isEmpty {
                    Text("\(Self.label(slot.slot)): \(reason)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Review and replace actions. Borderless keeps the two buttons independent; the default list
    /// style made either tap fire both of them. Replacing needs the server, so it is disabled
    /// while offline or while an offline capture is pending.
    @ViewBuilder
    private func readyActions() -> some View {
        Button {
            showingReview = true
        } label: {
            Label("Review workout", systemImage: "list.bullet.clipboard")
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("review-workout")
        Button {
            startPrescription()
        } label: {
            Label("Request another workout", systemImage: "arrow.triangle.2.circlepath")
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("replace-workout")
        .disabled(model.isSaving || offline.isOffline || offline.hasPendingCapture)
        if offline.isOffline || offline.hasPendingCapture {
            Text("Replacing the workout requires the server.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var showingConfirmation: Binding<Bool> {
        Binding(
            get: {
                if case .confirmationRequired = model.prescriptionState { return true }
                return false
            },
            set: { presented in
                if !presented && !confirmationSubmitted { model.clearPrescription() }
            }
        )
    }

    private var showingIllnessPrompt: Binding<Bool> {
        Binding(
            get: {
                if case .illnessDecisionRequired = model.prescriptionState { return true }
                return false
            },
            set: { presented in
                if !presented { model.clearPrescription() }
            }
        )
    }

    private var illnessPromptText: String {
        guard case .illnessDecisionRequired(let details) = model.prescriptionState else {
            return ""
        }
        let since = details["illness"]?.objectValue?["started_on"]?.stringValue
        return "An illness episode has been active since \(since ?? "the recorded start"). "
            + "Build a reduced-volume recovery session, or confirm training normally."
    }

    private static func illnessLabel(_ illness: IllnessState) -> String {
        let since = illness.startedOn ?? "—"
        let day = illness.dayCount.map { " · day \($0)" } ?? ""
        return "since \(since)\(day)"
    }

    nonisolated private static func label(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// Either omission note: `injury_modified` when an active injury caused it, otherwise the
    /// server's neutral `modified_session`. Nil when the plan omitted nothing.
    private static func modification(for plan: PrescriptionPlan) -> SessionModification? {
        plan.injuryModified ?? plan.modifiedSession
    }

    /// True only when the server attributed the omission to an active injury link. Plans written
    /// before `cause` existed keep the injury label when they carry the `injury_modified` key.
    private static func isInjuryModified(_ plan: PrescriptionPlan) -> Bool {
        if let injury = plan.injuryModified {
            return injury.cause == nil || injury.isInjuryCaused
        }
        return plan.modifiedSession?.isInjuryCaused == true
    }

    private static func progressLabel(_ progress: PlanProgress) -> String {
        let stage = progress.status == "queued" ? "Queued" : "Building"
        return stage + " · " + String(progress.elapsedSeconds) + "s"
    }

    @ViewBuilder
    private func generatingCard(_ progress: PlanProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ProgressView()
                Text("Generating your workout…")
            }
            Text(Self.progressLabel(progress))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if progress.elapsedSeconds >= 60 {
                Text("Still generating. You can leave this screen; the server keeps building and the plan will be here when you return.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("Stop waiting") { model.clearPrescription() }
                .font(.footnote)
        }
        .accessibilityIdentifier("plan-generating")
    }

    private func startPrescription() {
        // If the last request's response was lost, Start is not a new plan request: retry the
        // exact operation and body rather than creating a different plan.
        if case .failed = model.prescriptionState,
           mutations.mutationFailureAmbiguous,
           lastIssueKey != nil {
            retryIssue()
            return
        }
        draftSettings = model.planSettings
        showingPlanSettings = true
    }

    private func beginPrescription(with settings: PlanSettings) {
        lastIssueIllnessRecovery = nil
        lastIssueIllnessAck = nil
        lastIssueConfirmations = nil
        lastIssueScheduledDeloadDecision = nil
        selectedScheduledDeloadDecision = nil
        selectedDropConfirmation = nil
        lastIssueSettings = settings
        lastIssueKey = UUID().uuidString.lowercased()
        guard let key = lastIssueKey else { return }
        Task {
            await model.issuePrescription(
                settings: settings,
                idempotencyKey: key
            )
        }
    }

    private func issuePrescription(
        illnessRecovery: Bool? = nil,
        illnessAck: Bool? = nil
    ) {
        lastIssueIllnessRecovery = illnessRecovery
        lastIssueIllnessAck = illnessAck
        lastIssueConfirmations = nil
        lastIssueScheduledDeloadDecision = nil
        selectedScheduledDeloadDecision = nil
        selectedDropConfirmation = nil
        lastIssueKey = UUID().uuidString.lowercased()
        guard let key = lastIssueKey else { return }
        Task {
            await model.issuePrescription(
                settings: lastIssueSettings,
                illnessRecovery: illnessRecovery,
                illnessAck: illnessAck,
                idempotencyKey: key
            )
        }
    }

    private var confirmationDetails: [String: JSONValue]? {
        guard case .confirmationRequired(let details) = model.prescriptionState else {
            return nil
        }
        return details
    }

    private var scheduledDeloadConfirmation: [String: JSONValue]? {
        confirmationDetails?["scheduled_deload"]?.objectValue
    }

    private var hasDropConfirmation: Bool {
        confirmationDetails?["drop"] != nil
    }

    @ViewBuilder
    private func decisionButton(
        _ title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func chooseScheduledDeloadDecision(_ decision: String) {
        selectedScheduledDeloadDecision = decision
        submitConfirmationIfComplete()
    }

    private func chooseDropConfirmation(_ apply: Bool) {
        selectedDropConfirmation = apply
        submitConfirmationIfComplete()
    }

    private func submitConfirmationIfComplete() {
        guard let details = confirmationDetails else { return }
        let scheduledDetails = details["scheduled_deload"]?.objectValue
        if scheduledDetails != nil && selectedScheduledDeloadDecision == nil { return }
        if details["drop"] != nil && selectedDropConfirmation == nil { return }

        var scheduledRequest: ScheduledDeloadDecisionRequest?
        if let scheduledDetails {
            guard let eventId = scheduledDetails["event_id"]?.stringValue,
                  let choice = selectedScheduledDeloadDecision else { return }
            let expectedValue = scheduledDetails["decision_id"]?.doubleValue
            let expectedId = expectedValue.flatMap { value in
                value.rounded() == value ? Int(exactly: value) : nil
            }
            scheduledRequest = ScheduledDeloadDecisionRequest(
                eventId: eventId,
                decision: choice,
                expectedDecisionId: expectedId
            )
        }
        let confirmations = hasDropConfirmation
            ? ["drop": selectedDropConfirmation ?? false]
            : nil
        lastIssueConfirmations = confirmations
        lastIssueScheduledDeloadDecision = scheduledRequest
        lastIssueKey = UUID().uuidString.lowercased()
        guard let key = lastIssueKey else { return }
        confirmationSubmitted = true
        model.clearPrescription()
        Task {
            await model.issuePrescription(
                confirmations: confirmations,
                scheduledDeloadDecision: scheduledRequest,
                settings: lastIssueSettings,
                idempotencyKey: key
            )
        }
    }

    private func retryIssue() {
        guard let key = lastIssueKey else { return }
        Task {
            await model.issuePrescription(
                confirmations: lastIssueConfirmations,
                scheduledDeloadDecision: lastIssueScheduledDeloadDecision,
                settings: lastIssueSettings,
                illnessRecovery: lastIssueIllnessRecovery,
                illnessAck: lastIssueIllnessAck,
                idempotencyKey: key
            )
        }
    }

    /// What a queued write actually contains, so a stuck retry names the date and fields instead
    /// of only an operation kind.
    private static func pendingDetail(_ entry: PendingMutation) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: entry.bodyData)
                as? [String: Any] else { return nil }
        switch entry.kind {
        case .healthkitBodyweight:
            let date = body["date"] as? String ?? "date unknown"
            let fields = (body["samples"] as? [[String: Any]])?
                .compactMap { $0["field"] as? String } ?? []
            return fields.isEmpty ? date : "\(date) · \(fields.joined(separator: ", "))"
        default:
            return nil
        }
    }

    @ViewBuilder
    private var illnessContent: some View {
        if let illness = model.todayIllness {
            if illness.active {
                LabeledContent("Active since", value: Self.illnessLabel(illness))
                Button("I'm better") {
                    Task {
                        await model.recordIllness(
                            "end",
                            idempotencyKey: UUID().uuidString.lowercased()
                        )
                    }
                }
                .font(.footnote)
            } else {
                Button("I'm ill") {
                    confirmingIllnessStart = true
                }
                .font(.footnote)
                .alert("Start an illness episode?", isPresented: $confirmingIllnessStart) {
                    Button("Start episode") {
                        Task {
                            await model.recordIllness(
                                "start",
                                idempotencyKey: UUID().uuidString.lowercased()
                            )
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Request workout will then ask for a recovery session or training "
                         + "normally. The episode stays active until you mark yourself better.")
                }
            }
        }
    }

    private static func clockLabel(_ serverTime: String) -> String {
        // ISO-8601 local wall clock, e.g. 2026-11-07T17:05:34+00:00 -> 17:05.
        let parts = serverTime.split(separator: "T")
        guard parts.count == 2 else { return serverTime }
        return String(parts[1].prefix(5))
    }

}

// MARK: - Plan settings (R7)

/// The workout settings the phone may choose. Loads, exercises and every training number stay
/// with the server; this only picks which session and whether a minimum session is acceptable.
struct PlanSettingsView: View {
    @Binding var settings: PlanSettings
    var onRequest: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// One selectable session type in plan settings.
    private struct SessionOption: Identifiable {
        let id: String
        let label: String
    }

    private let sessionTypes: [SessionOption] = [
        SessionOption(id: "auto", label: "Auto (server decides)"),
        SessionOption(id: "squat", label: "Squat"),
        SessionOption(id: "hinge", label: "Hinge"),
        SessionOption(id: "bench_squat", label: "Bench + squat"),
        SessionOption(id: "bench_hinge", label: "Bench + hinge"),
        SessionOption(id: "accessory", label: "Accessory"),
    ]

    // Mirrors the server's MOD-MIN-001 targets in config/minimum-session.v1.yaml. The
    // server rejects anything else, so the picker must not offer intermediate minutes.
    private let minimumTargets = [30, 45, 60]
    private let defaultMinimumTarget = 45

    /// The top-set structures the server accepts, in the athlete's wording.
    private enum MainLiftStructure: String, CaseIterable, Identifiable {
        case server = "Server default"
        case preferred = "Prefer top set + back-off"
        case required = "Require top set + back-off"
        case straight = "Straight sets"

        var id: String { rawValue }
    }

    /// Keep the request on a target the server accepts, even if an older request echoed a
    /// non-configured value into the restored settings.
    private func normalizeMinimumTarget() {
        guard settings.minimumSession else { return }
        let target = settings.minimumTargetMinutes ?? defaultMinimumTarget
        settings.minimumTargetMinutes = minimumTargets.contains(target)
            ? target : defaultMinimumTarget
    }

    private var structure: Binding<MainLiftStructure> {
        Binding(
            get: {
                switch settings.topSetIntent {
                case .preferred: return .preferred
                case .required: return .required
                case .off: return .straight
                case nil: return .server
                }
            },
            set: { value in
                switch value {
                case .server: settings.topSetIntent = nil
                case .preferred: settings.topSetIntent = .preferred
                case .required: settings.topSetIntent = .required
                case .straight: settings.topSetIntent = .off
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Session") {
                    Picker("Session type", selection: $settings.sessionType) {
                        ForEach(sessionTypes) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                }
                Section("Main-lift structure") {
                    Picker("Structure", selection: structure) {
                        ForEach(MainLiftStructure.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .accessibilityIdentifier("main-lift-structure")
                    Text("Preferred accepts a straight-set fallback with a recorded reason; required marks an unexpected fallback unsatisfied on a still-startable plan. The server owns eligibility, structure and every load.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Technique") {
                    Toggle("Technique throttle (main work)", isOn: $settings.techniqueThrottle)
                        .accessibilityIdentifier("technique-throttle")
                    Text("MOD-TECH-001 lightens main-work loads for this session only and explains the reduction on the issued plan. Accessory work is unchanged. The server applies it when the plan is built.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Length") {
                    Toggle("Allow a minimum session", isOn: $settings.minimumSession)
                        .onChange(of: settings.minimumSession) { _, enabled in
                            if enabled {
                                self.normalizeMinimumTarget()
                            } else {
                                // Only sent with an enabled minimum session; a stale value
                                // must not be able to reach the server from an off toggle.
                                settings.minimumTargetMinutes = nil
                            }
                        }
                        .onAppear { self.normalizeMinimumTarget() }
                    if settings.minimumSession {
                        Picker("Target", selection: Binding(
                            get: { settings.minimumTargetMinutes ?? self.defaultMinimumTarget },
                            set: { settings.minimumTargetMinutes = $0 }
                        )) {
                            ForEach(minimumTargets, id: \.self) { minutes in
                                Text("\(minutes) min").tag(minutes)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("minimum-session-target")
                    }
                }
                Section {
                    Text("The server builds the prescription. This only chooses the session type, main-lift structure and whether a shortened session is acceptable. With the resolver enabled, the server uses it to build the plan.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Request workout")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Request") { onRequest() }
                        .accessibilityIdentifier("request-workout")
                }
            }
        }
    }
}


/// The programme header: trained week, competition and duplicate warnings, and the scheduled-deload
/// decision or postpone actions.
private struct ProgrammeHeaderSection: View {
    let header: ProgrammeHeader
    var onDecide: (String) -> Void = { _ in }
    var onPostpone: (String) -> Void = { _ in }
    @State private var postponeDate = Calendar.current.date(
        byAdding: .day, value: 7, to: Date()
    ) ?? Date()

    private static let isoDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // The picker returns a local midnight; formatting it in UTC would shift the day in
        // summer time. The server wants the calendar day the athlete chose.
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private var hasContent: Bool {
        header.trainedWeek != nil
            || header.dup != nil
            || header.competition != nil
            || header.deload?.calendarWeek != nil
            || header.deload?.decision != nil
            || (header.deload?.status != nil && header.deload?.status != "none")
    }

    var body: some View {
        if hasContent {
            Section("Programme") {
                if let week = header.trainedWeek {
                    LabeledContent("Trained week", value: String(week))
                }
                if let dup = header.dup {
                    LabeledContent("DUP", value: dupLabel(dup))
                }
                if let calendar = header.deload?.calendarWeek {
                    LabeledContent("Deload week (calendar)", value: String(calendar))
                }
                if let status = header.deload?.status {
                    LabeledContent("Deload", value: deloadLabel(status))
                    if status != "none", let reason = header.deload?.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if let decision = header.deload?.decision {
                    LabeledContent(
                        "Scheduled deload decision",
                        value: scheduledDecisionLabel(decision)
                    )
                }
                if let deload = header.deload, deload.isPendingDecision {
                    HStack {
                        Button("Accept deload") { onDecide("accept") }
                        Button("Defer one prescription") { onDecide("defer") }
                        Button("Dismiss for this block") { onDecide("dismiss") }
                    }
                    .buttonStyle(.borderless)
                    DatePicker(
                        "Postpone to",
                        selection: $postponeDate,
                        displayedComponents: .date
                    )
                    Button("Postpone to this date") {
                        onPostpone(Self.isoDay.string(from: postponeDate))
                    }
                }
                if let competition = header.competition {
                    LabeledContent("Competition", value: competitionLabel(competition))
                }
            }
            .accessibilityIdentifier("programme-header")
        }
    }

    private func dupLabel(_ dup: ProgrammeHeaderDUP) -> String {
        var parts: [String] = []
        if let week = dup.cycleWeek, let weeks = dup.cycleWeeks {
            parts.append("week \(week) of \(weeks)")
        } else if let weeks = dup.cycleWeeks {
            parts.append("\(weeks)-week cycle")
        }
        let schemes = [dup.mainScheme, dup.accessoryScheme]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        if !schemes.isEmpty {
            parts.append(schemes.joined(separator: " / "))
        }
        return parts.isEmpty ? "on" : parts.joined(separator: " · ")
    }

    private func deloadLabel(_ status: String) -> String {
        switch status {
        case "active": return "Active"
        case "suggested": return "Suggested"
        case "none": return "None"
        default: return status
        }
    }

    private func scheduledDecisionLabel(_ decision: String) -> String {
        switch decision {
        case "accepted": return "Accepted"
        case "deferred": return "Deferred; ask again next prescription"
        case "dismissed": return "Dismissed for this block"
        default: return decision.capitalized
        }
    }

    private func competitionLabel(_ competition: ProgrammeHeaderCompetition) -> String {
        var parts: [String] = []
        if let date = competition.date, !date.isEmpty {
            parts.append(date)
        }
        if let days = competition.daysUntil {
            parts.append(days == 0 ? "today" : "\(days) days")
        } else {
            parts.append("past")
        }
        if let window = competition.window, window != "none" {
            parts.append(window)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}



/// One review card. Several can be on Today at once, so the Section lives in the parent and
/// each card carries its own evidence and its own buttons.
private struct NudgeReviewCard: View {
    let nudge: Nudge
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(nudge.statement)
                .font(.subheadline)
            Text("Coaching nudge · " + nudge.family.replacingOccurrences(of: "_", with: " "))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let limitations = nudge.evidence?.limitations, !limitations.isEmpty {
                DisclosureGroup("Why this nudge") {
                    ForEach(Array(limitations.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("Snooze 14 days") {
                    Task { await model.snoozeNudge(nudge) }
                }
                .accessibilityIdentifier("nudge-snooze-\(nudge.key)")
                .disabled(model.nudgeDecisionInFlight)
                Spacer()
                Button("Dismiss", role: .destructive) {
                    Task { await model.dismissNudge(nudge) }
                }
                .accessibilityIdentifier("nudge-dismiss-\(nudge.key)")
                .disabled(model.nudgeDecisionInFlight)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("today-nudge-\(nudge.key)")
    }
}
