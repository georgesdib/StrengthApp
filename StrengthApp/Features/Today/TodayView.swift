import Foundation
import SwiftUI
import StrengthCore

struct TodayView: View {
    @ObservedObject var model: AppModel
    @State private var pendingReadinessAck = false
    @State private var lastIssueKey: String?
    @State private var lastIssueAck = false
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
    @State private var showingActiveWorkoutFromIntent = false

    var body: some View {
        NavigationStack {
            List {
                if model.todaySummaryEnabled {
                    TodaySummarySection(model: model)
                        .id(model.chatModelChoice)
                }
                if let header = model.today?.programmeHeader {
                    ProgrammeHeaderSection(header: header)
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

                if let error = model.mutationError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                if let rejection = model.executionChangeRejection {
                    Section("Plan change not applied") {
                        Label(rejection.message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Text("The workout kept the sets already recorded.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Dismiss") {
                            model.dismissExecutionChangeRejection()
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

                if !model.pendingMutations.isEmpty {
                    Section("Pending operation") {
                        Text("A request was sent but not confirmed. It is kept with its original operation ID and will be retried against the server.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ForEach(model.pendingMutations) { entry in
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
                        if let message = model.recoveryMessage {
                            Text(message).foregroundStyle(.red)
                        }
                        Button {
                            Task { await model.retryPendingMutations() }
                        } label: {
                            HStack {
                                Spacer()
                                if model.isRecovering {
                                    ProgressView()
                                } else {
                                    Text("Retry pending operation")
                                }
                                Spacer()
                            }
                        }
                        .disabled(model.isRecovering || model.isSaving)
                        Button("Discard pending operation", role: .destructive) {
                            model.discardPendingMutations()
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
                                model.clearWorkoutRecovery()
                            }

                        case .prescriptionUnavailable(let reason):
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

                if let message = model.offlineRecoveryMessage {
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

                if let conflict = model.offlineRecoveryConflict {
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

                if let error = model.offlinePersistenceError {
                    Section("Offline capture write failed") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let error = model.offlineTelemetryError {
                    Section("Execution timing") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if model.hasPendingOfflineCapture {
                    Section("Offline capture") {
                        Label(
                            model.isOffline ? "Offline — saved on this phone" : "Pending server acknowledgement",
                            systemImage: model.isOffline ? "wifi.slash" : "clock.arrow.circlepath"
                        )
                        .foregroundStyle(.orange)
                        if let error = model.offlineSyncError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        if model.isSyncingOffline {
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
                        ForEach(model.pendingOfflineOperations) { operation in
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
                .disabled(!model.pendingMutations.isEmpty)

                Section("Server") {
                    LabeledContent("Date", value: model.today?.date
                                   ?? model.bootstrap?.serverDate ?? "—")
                    if let bootstrap = model.bootstrap {
                        LabeledContent("Time", value: Self.clockLabel(bootstrap.serverTime))
                        LabeledContent("Time zone", value: bootstrap.serverTimezone)
                    }
                }

                Section("Illness") {
                    illnessContent
                }
                Section("Readiness") {
                    readinessContent
                }

                if model.bootstrap?.capabilities.healthkitReadiness == true {
                    Section("HealthKit") {
                        healthKitContent
                    }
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
                        Task { await model.refreshWithHealthKit() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.isRefreshing || model.isImportingHealthKit)
                    .accessibilityLabel("Refresh today")
                }
            }
            .refreshable { await model.refreshWithHealthKit() }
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
            .alert("Discard all offline capture?", isPresented: $confirmingDiscardOffline) {
                Button("Discard", role: .destructive) {
                    Task { _ = await model.discardAllOfflineCapture() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The cached workout and every queued local operation will be removed. Nothing unsent will reach the server.")
            }
            .alert("Readiness is not score-ready", isPresented: showingReadinessPrompt) {
                Button("Start anyway") { issuePrescription(acknowledge: true) }
                Button("Cancel", role: .cancel) { model.clearPrescription() }
            } message: {
                Text(readinessPromptText)
            }
            .alert("Illness episode is active", isPresented: showingIllnessPrompt) {
                Button("Recovery session") {
                    issuePrescription(acknowledge: true, illnessRecovery: true)
                }
                Button("Train normally") {
                    issuePrescription(acknowledge: true, illnessAck: true)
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

    @ViewBuilder
    private var trainingContent: some View {
        if model.canWrite {
            if model.offlineFinishPending {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Finished locally — waiting to sync", systemImage: "clock.badge.checkmark")
                        .foregroundStyle(.orange)
                    Text("The session is saved on this phone but is not server-confirmed yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if model.isSyncingOffline {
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
            } else if let workout = model.activeWorkout ?? model.today?.activeWorkout {
                NavigationLink {
                    ActiveWorkoutView(model: model)
                } label: {
                    Label("Resume workout (\(workout.sessionType ?? "session"))",
                          systemImage: "figure.strengthtraining.traditional")
                }
                .accessibilityIdentifier("resume-workout")
            } else {
                if model.canWriteReadiness {
                    NavigationLink {
                        ReadinessFormView(model: model)
                    } label: {
                        Label("Log readiness", systemImage: "heart.text.square")
                    }
                    .accessibilityIdentifier("log-readiness")
                }
                if model.canPrescribe {
                    if case .generating(let progress) = model.prescriptionState {
                        generatingCard(progress)
                    } else if case .issued(let issued) = model.prescriptionState {
                        readyCard(issued)
                    } else {
                        Button {
                            startPrescription()
                        } label: {
                            Label("Request workout", systemImage: "play.circle")
                        }
                        .accessibilityIdentifier("start-workout")
                        .disabled(model.isSaving || model.isOffline || model.hasPendingOfflineCapture)
                        if model.isOffline || model.hasPendingOfflineCapture {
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

    @ViewBuilder
    private func readyCard(_ issued: IssuedPlanResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
            if !issued.warnings.isEmpty {
                Text(issued.warnings.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let modified = Self.modification(for: issued.plan), modified.applied == true {
                let injury = Self.isInjuryModified(issued.plan)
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
            // Borderless keeps the two buttons independent; the default list style made
            // either tap fire both of them.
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
            .disabled(model.isSaving || model.isOffline || model.hasPendingOfflineCapture)
            if model.isOffline || model.hasPendingOfflineCapture {
                Text("Replacing the workout requires the server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var showingReadinessPrompt: Binding<Bool> {
        Binding(
            get: {
                if case .readinessRequired = model.prescriptionState { return true }
                return false
            },
            set: { presented in
                if !presented { model.clearPrescription() }
            }
        )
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

    private var readinessPromptText: String {
        guard case .readinessRequired(let details) = model.prescriptionState else {
            return ""
        }
        let status = details["status"]?.stringValue ?? "unknown"
        let basis = details["basis"]?.stringValue ?? ""
        return "The server reports \(status) readiness. \(basis) Start without a score?"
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
           model.mutationFailureAmbiguous,
           lastIssueKey != nil {
            retryIssue()
            return
        }
        draftSettings = model.planSettings
        showingPlanSettings = true
    }

    private func beginPrescription(with settings: PlanSettings) {
        pendingReadinessAck = false
        lastIssueAck = false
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
                readinessAck: false,
                settings: settings,
                idempotencyKey: key
            )
        }
    }

    private func issuePrescription(
        acknowledge: Bool,
        illnessRecovery: Bool? = nil,
        illnessAck: Bool? = nil
    ) {
        pendingReadinessAck = acknowledge
        lastIssueAck = acknowledge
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
                readinessAck: acknowledge,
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
        lastIssueAck = pendingReadinessAck
        lastIssueKey = UUID().uuidString.lowercased()
        guard let key = lastIssueKey else { return }
        confirmationSubmitted = true
        model.clearPrescription()
        Task {
            await model.issuePrescription(
                readinessAck: pendingReadinessAck,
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
                readinessAck: lastIssueAck,
                confirmations: lastIssueConfirmations,
                scheduledDeloadDecision: lastIssueScheduledDeloadDecision,
                settings: lastIssueSettings,
                illnessRecovery: lastIssueIllnessRecovery,
                illnessAck: lastIssueIllnessAck,
                idempotencyKey: key
            )
        }
    }

    @ViewBuilder
    private var healthKitContent: some View {
        if !model.healthKitEnabled {
            Text("HealthKit readiness is off. Enable it in Settings to import HRV, resting HR and bodyweight.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            if let message = model.healthKitState.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let refreshError = model.healthKitRefreshError {
                Text("Readiness was saved, but the authoritative refresh failed: \(refreshError) Retry refresh; do not import again.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if let payload = model.today?.readiness {
                healthKitValueRow(
                    "HRV", field: "hrv_ms", value: payload.hrvMs,
                    unit: "ms", payload: payload
                )
                healthKitValueRow(
                    "Resting HR", field: "rhr_bpm", value: payload.rhrBpm,
                    unit: "bpm", payload: payload
                )
                healthKitValueRow(
                    "Bodyweight", field: "bodyweight_kg", value: payload.bodyweightKg,
                    unit: "kg", payload: payload
                )
            }
            Button {
                Task { await model.importHealthKit() }
            } label: {
                HStack {
                    Spacer()
                    if model.isImportingHealthKit {
                        ProgressView()
                    } else {
                        Text("Import from HealthKit")
                    }
                    Spacer()
                }
            }
            .accessibilityIdentifier("healthkit-import")
            .disabled(model.isImportingHealthKit || !model.canUseHealthKit)
        }
    }

    @ViewBuilder
    private func healthKitValueRow(
        _ label: String,
        field: String,
        value: Double?,
        unit: String,
        payload: ReadinessPayload
    ) -> some View {
        let provenance = payload.healthkit?[field]
        let source = payload.sources?[field]
        if let value {
            LabeledContent(label, value: "\(value.formatted(.number.precision(.fractionLength(0...1)))) \(unit)")
            if source == "manual", let provenance {
                Text("Manual selected; HealthKit \(provenance.value.formatted(.number.precision(.fractionLength(0...1)))) \(unit) from \(provenance.sourceName) \(sampleAgeLabel(provenance.sampleAt))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let provenance {
                Text("\(provenance.sourceName) \(sampleAgeLabel(provenance.sampleAt))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            let status = model.healthKitSelection.flatMap {
                HealthKitReadinessField(rawValue: field).map($0.status(for:))
            }
            switch status {
            case .stale:
                Text("\(label): stale HealthKit sample")
                    .font(.caption)
                    .foregroundStyle(.orange)
            default:
                Text(
                    field == "hrv_ms"
                        ? "\(label): no recovery reading"
                        : "\(label): no sample"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    /// What a queued write actually contains, so a stuck retry names the date and fields instead
    /// of only an operation kind.
    private static func pendingDetail(_ entry: PendingMutation) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: entry.bodyData)
                as? [String: Any] else { return nil }
        switch entry.kind {
        case .healthkitReadiness:
            let date = body["date"] as? String ?? "date unknown"
            let fields = (body["samples"] as? [[String: Any]])?
                .compactMap { $0["field"] as? String } ?? []
            return fields.isEmpty ? date : "\(date) · \(fields.joined(separator: ", "))"
        case .readiness:
            let values = body["values"] as? [String: Any] ?? [:]
            let date = body["date"] as? String
            let names = values.keys.sorted().joined(separator: ", ")
            return [date, names].compactMap { $0 }.joined(separator: " · ")
        default:
            return nil
        }
    }

    private func sampleAgeLabel(_ iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: iso)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: iso)
        }
        guard let date else { return "sample time unknown" }
        let relative = RelativeDateTimeFormatter()
        relative.unitsStyle = .short
        return relative.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder
    private var illnessContent: some View {
        if let illness = model.today?.readiness?.illness {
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
                    Task {
                        await model.recordIllness(
                            "start",
                            idempotencyKey: UUID().uuidString.lowercased()
                        )
                    }
                }
                .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private var readinessContent: some View {
        if let score = model.today?.readinessScore ?? model.today?.readiness?.score {
            LabeledContent("Status", value: Self.statusLabel(score.status))
            LabeledContent("Score", value: Self.scoreLabel(score.score))
            if let basis = score.basis, !basis.isEmpty {
                Text(basis)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let override = model.today?.readiness?.override,
               override.value != nil || !(override.reason ?? "").isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if let value = override.value {
                        Text("Override: \(value, specifier: "%.2f")")
                            .font(.subheadline)
                    }
                    if let reason = override.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            Text("No readiness payload yet.")
                .foregroundStyle(.secondary)
        }
    }

    private static func clockLabel(_ serverTime: String) -> String {
        // ISO-8601 local wall clock, e.g. 2026-11-07T17:05:34+00:00 -> 17:05.
        let parts = serverTime.split(separator: "T")
        guard parts.count == 2 else { return serverTime }
        return String(parts[1].prefix(5))
    }

    private static func statusLabel(_ status: String) -> String {
        switch status {
        case "ready": return "Ready"
        case "insufficient": return "Insufficient data"
        case "unknown": return "Unknown"
        default: return status.capitalized
        }
    }

    private static func scoreLabel(_ score: Double?) -> String {
        guard let score else { return "No score" }
        return "\(Int((score * 100).rounded()))%"
    }

}

// MARK: - Plan settings (R7)

/// The workout settings the phone may choose. Loads, exercises and every training number stay
/// with the server; this only picks which session and whether a minimum session is acceptable.
struct PlanSettingsView: View {
    @Binding var settings: PlanSettings
    var onRequest: () -> Void
    @Environment(\.dismiss) private var dismiss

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


private struct ProgrammeHeaderSection: View {
    let header: ProgrammeHeader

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

