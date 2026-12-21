import ActivityKit
import SwiftUI
import UIKit
import StrengthCore
import StrengthIntelligence

/// The Settings screen: server addresses, pairing, Apple Watch status, notifications, model
/// choices, automations and diagnostics.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var offline: OfflineCaptureCoordinator

    init(model: AppModel) {
        _model = ObservedObject(wrappedValue: model)
        _offline = ObservedObject(wrappedValue: model.offline)
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var liveActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    @State private var confirmingForget = false
    @State private var confirmingDiscardOfflineWork = false
    @State private var diagnosticsCopied = false
    @State private var isSavingServerSettings = false
    @State private var serverSaveMessage: String?
    @State private var deepSeekKeyInput = ""
    @State private var deepSeekStatus: String?
    @State private var isTestingDeepSeek = false
    @AppStorage(WorkoutAutomation.startShortcutKey) private var startShortcutName = ""
    @AppStorage(WorkoutAutomation.endShortcutKey) private var endShortcutName = ""
    @AppStorage(WorkoutAutomation.confirmScenesKey) private var confirmScenes = true
    @AppStorage(ModelEstimate.toggleKey) private var showModelEstimates = true
    @State private var scenes: [SceneSelection] = []
    @State private var startSceneID = WorkoutAutomation.shared.startScene?.sceneID ?? ""
    @State private var endSceneID = WorkoutAutomation.shared.endScene?.sceneID ?? ""
    @State private var automationTestMessage: String?
    @State private var automationTestSucceeded = false
    @State private var isTestingAutomation = false

    private func loadScenes() async {
        let loaded = await WorkoutAutomation.shared.availableScenes()
        scenes = loaded
        // Drop a selection whose scene no longer exists rather than running a stale identifier.
        if !startSceneID.isEmpty, !loaded.contains(where: { $0.sceneID == startSceneID }) {
            startSceneID = ""
        }
        if !endSceneID.isEmpty, !loaded.contains(where: { $0.sceneID == endSceneID }) {
            endSceneID = ""
        }
    }

    private func testShortcut(_ name: String, label: String) {
        guard !isTestingAutomation else { return }
        isTestingAutomation = true
        automationTestMessage = "Testing \(label)…"
        Task {
            let ran = await WorkoutAutomation.shared.test(name)
            automationTestSucceeded = ran
            automationTestMessage = ran
                ? "\(label) ran."
                : "\(label) did not run. Check the name and Shortcuts access."
            isTestingAutomation = false
        }
    }

    private func testScene(_ scene: SceneSelection, label: String) {
        guard !isTestingAutomation else { return }
        isTestingAutomation = true
        automationTestMessage = "Testing \(label)…"
        Task {
            let ran = await WorkoutAutomation.shared.testScene(scene)
            automationTestSucceeded = ran
            automationTestMessage = ran
                ? "\(label) ran."
                : "\(label) did not run. Check the scene and Home access."
            isTestingAutomation = false
        }
    }

    @ViewBuilder
    private var automationTestFeedback: some View {
        if let automationTestMessage {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isTestingAutomation {
                    ProgressView()
                } else {
                    Image(systemName: automationTestSucceeded
                          ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(automationTestSucceeded ? Color.green : Color.red)
                }
                Text(automationTestMessage)
                    .font(.footnote)
                    .foregroundStyle(automationTestSucceeded || isTestingAutomation
                                     ? Color.secondary : Color.red)
            }
            .accessibilityIdentifier("automation-test-result")
        }
    }

    private var reminderMessageSource: String {
        let availability = FoundationNudgeGenerator().availability()
        return availability.isAvailable
            ? "The message is written on this iPhone from your own facts and the server's coaching cue."
            : "The message uses your server's coaching cue when one is available; otherwise the "
                + "built-in wording. " + availability.reasonText
    }

    private func availabilityText(_ availability: NarrativeAvailability) -> String {
        switch availability {
        case .available: return "The on-device model is ready."
        case .unavailable(let reason): return reason
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Home Server") {
                        TextField("http://192.168.1.10:8000", text: $model.homeServerText)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Away Server") {
                        TextField("http://away.example:8000", text: $model.awayServerText)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                    Toggle("Prefer Home Server", isOn: $model.preferHome)
                    LabeledContent("Active") {
                        Text(model.serverSelectionSummary)
                            .foregroundStyle(.secondary)
                    }
                    Text(model.pairedServerURL ?? model.serverURLText)
                        .textSelection(.enabled)
                    Text(model.homeServerStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let error = model.serverSettingsError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if let warning = model.serverSettingsWarning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("server-settings-warning")
                    }
                    if isSavingServerSettings {
                        HStack {
                            ProgressView()
                            Text("Saving…")
                                .foregroundStyle(.secondary)
                        }
                    } else if let serverSaveMessage {
                        Label(serverSaveMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("server-settings-saved")
                    }
                    Button("Save server settings") {
                        Task {
                            isSavingServerSettings = true
                            serverSaveMessage = nil
                            let saved = await model.saveServerSettings()
                            isSavingServerSettings = false
                            if saved {
                                serverSaveMessage = "Saved"
                            }
                        }
                    }
                    .accessibilityIdentifier("save-server-settings")
                    .disabled(model.isSaving || isSavingServerSettings)
                } header: {
                    Text("Server")
                } footer: {
                    Text("When Prefer Home Server is on, the app checks whether Home Server "
                         + "is reachable and otherwise uses Away Server. Turn it off to use Away "
                         + "Server manually. Both addresses should reach the same paired "
                         + "strength-coach server.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Exercise library") {
                    NavigationLink {
                        ExerciseLibraryView(model: model)
                    } label: {
                        Label("Exercises", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("exercise-library-link")
                    Text("Configurations, e1RM and completed working-set history.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("HealthKit") {
                    Toggle(
                        "HealthKit sync",
                        isOn: Binding(
                            get: { model.healthKitEnabled },
                            set: { value in
                                Task { await model.setHealthKitEnabled(value) }
                            }
                        )
                    )
                    .disabled(
                        (!model.canUseHealthKit && !model.canSyncActivity)
                            && !model.healthKitEnabled
                    )
                    .accessibilityIdentifier("healthkit-toggle")
                    if let message = model.healthKitState.message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let refreshError = model.healthKitRefreshError {
                        Text("Bodyweight was saved, but the authoritative refresh failed: "
                             + "\(refreshError) Retry the sync; do not import again.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    if let notice = model.healthKitWorkoutNotice {
                        Text("Last finished workout was not saved to Apple Health: "
                             + notice.message)
                            .font(.footnote)
                            .foregroundStyle(notice.isFailure ? .red : .orange)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("healthkit-workout-notice")
                    }
                    if let bodyweight = model.healthKitSelection?.bodyweight {
                        LabeledContent(
                            "Bodyweight",
                            value: bodyweight.value.formatted(
                                .number.precision(.fractionLength(0...1))
                            ) + " kg"
                        )
                    }
                    Button {
                        Task { await model.syncHealthKit(force: true, authorize: true) }
                    } label: {
                        if model.isSyncingHealthKit {
                            HStack { ProgressView(); Text("Syncing…") }
                        } else {
                            Text("Sync now")
                        }
                    }
                    .disabled(
                        !model.healthKitEnabled
                            || (!model.canUseHealthKit && !model.canSyncActivity)
                            || model.isSyncingHealthKit
                    )
                    .accessibilityIdentifier("activity-sync-button")
                    if let message = model.activitySyncMessage {
                        HStack(alignment: .top, spacing: 6) {
                            if model.activitySyncNeedsAttention {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(
                                    model.activitySyncNeedsAttention ? .orange : .secondary
                                )
                                .textSelection(.enabled)
                        }
                        if model.activitySyncNeedsAttention {
                            Button("Dismiss warning") {
                                model.dismissActivityQuarantine()
                            }
                            .font(.footnote)
                        }
                    }
                    Text("Syncs your bodyweight and the workouts recorded since the import cutoff, "
                         + "plus heart rate inside them and for ten minutes after. It runs at most "
                         + "once a day when you open the app; Sync now overrides that. Nothing is "
                         + "backfilled, and the only thing written to Health is one workout when "
                         + "you finish a session.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Chat") {
                    Toggle("Chat with your training", isOn: $model.chatEnabled)
                    if model.chatEnabled {
                        Picker("Chat model", selection: $model.chatModelChoice) {
                            ForEach(ChatModelChoice.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .accessibilityIdentifier("chat-model-picker")

                        Toggle("Include plan and prescription data", isOn: $model.chatPlanEnabled)
                            .accessibilityIdentifier("chat-plan-toggle")
                        Text("Adds the current prescription, programme summary and adherence to chat. "
                             + "The model may suggest changes; suggestions are never applied.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Toggle("Include cardio and VO₂max data", isOn: $model.chatHealthEnabled)
                            .disabled(model.chatModelChoice == .onDevice)
                            .accessibilityIdentifier("chat-health-toggle")
                        Text("Shares aerobic minutes, time-in-zone and your latest VO₂max with the "
                             + "model. On this iPhone nothing leaves the device, so no consent is needed.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if model.chatModelChoice == .deepSeek {
                            SecureField("DeepSeek API key", text: $deepSeekKeyInput)
                                .textContentType(.password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("deepseek-key-field")
                            HStack {
                                Button("Save key") {
                                    deepSeekStatus = model.saveDeepSeekKey(deepSeekKeyInput)
                                    if model.deepSeekKeyPresent { deepSeekKeyInput = "" }
                                }
                                .accessibilityIdentifier("deepseek-save-key")
                                Button("Test key") {
                                    Task {
                                        isTestingDeepSeek = true
                                        deepSeekStatus = await model.testDeepSeekKey(deepSeekKeyInput)
                                        isTestingDeepSeek = false
                                    }
                                }
                                .disabled(isTestingDeepSeek)
                                .accessibilityIdentifier("deepseek-test-key")
                                if model.deepSeekKeyPresent {
                                    Button("Remove", role: .destructive) {
                                        deepSeekStatus = model.removeDeepSeekKey()
                                    }
                                }
                            }
                            if isTestingDeepSeek {
                                ProgressView()
                            }
                            if model.deepSeekKeyPresent {
                                Text("A key is saved in this iPhone's Keychain.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let deepSeekStatus {
                                Text(deepSeekStatus)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Text("The selected model can write Chat replies, the Today summary, "
                                 + "workout critiques and Siri estimates. Weekly review and explanations "
                                 + "stay on-device. DeepSeek receives your question and training facts; "
                                 + "the key never leaves the Keychain.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            let availability = FoundationNarrativeGenerator().availability()
                            Text(availabilityText(availability))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("On-device conversation over your own data. Nothing is sent to a server "
                         + "and the conversation is not saved.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Intelligence") {
                    Toggle("Explain training on this iPhone", isOn: $model.narrativeEnabled)
                    if model.narrativeEnabled {
                        Picker("Detail", selection: $model.narrativeDetail) {
                            ForEach(NarrativeDetail.allCases, id: \.self) { detail in
                                Text(detail.title).tag(detail)
                            }
                        }
                        let availability = FoundationNarrativeGenerator().availability()
                        Text(availabilityText(availability))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("Uses Apple Intelligence on this iPhone. The facts stay on the device, "
                         + "nothing is sent to a server, and explanations are not saved.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Model estimates") {
                    Toggle("Show model estimates", isOn: $showModelEstimates)
                        .accessibilityIdentifier("model-estimates-toggle")
                    Text("The model may state its own number beside the plan's value. It is "
                         + "labelled, never applied, and turning this off hides the block.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Today summary") {
                    Toggle("Summary at the top of Today", isOn: $model.todaySummaryEnabled)
                        .accessibilityIdentifier("today-summary-toggle")
                    if model.todaySummaryEnabled {
                        Text(model.chatModelChoice == .deepSeek
                             ? "Uses DeepSeek, the model selected for Chat. When the card loads, "
                                + "your four-week facts are sent to DeepSeek; plan details are "
                                + "included only while \"Include plan and prescription data\" is on."
                             : "Uses Apple Intelligence on this iPhone. The facts stay on the device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Daily reminder") {
                    Toggle("Remind me to train", isOn: $model.reminderEnabled)
                        .accessibilityIdentifier("reminder-toggle")
                    if model.reminderEnabled {
                        DatePicker(
                            "Time",
                            selection: Binding(
                                get: { model.reminderTime },
                                set: { model.reminderTime = $0 }
                            ),
                            displayedComponents: .hourAndMinute
                        )
                        .accessibilityIdentifier("reminder-time")
                        if !model.notificationsAuthorized {
                            Text("Notifications are off for this app. Turn them on in iOS Settings "
                                 + "to receive the reminder.")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        Text(reminderMessageSource)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let outcome = model.lastReminderOutcome {
                            Text("Last reminder: \(outcome).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("reminder-last-outcome")
                        }
                    }
                    Text("One reminder a day. It is skipped when you have already trained. The "
                         + "coaching cue comes from your own server; nothing is sent to a third party.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    TextField(
                        "Shortcut when a workout starts",
                        text: $startShortcutName
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    TextField(
                        "Shortcut when a workout ends",
                        text: $endShortcutName
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    Button("Test start shortcut") {
                        testShortcut(startShortcutName, label: "Start shortcut")
                    }
                    .disabled(startShortcutName.trimmingCharacters(in: .whitespaces).isEmpty
                              || isTestingAutomation)
                    Button("Test end shortcut") {
                        testShortcut(endShortcutName, label: "End shortcut")
                    }
                    .disabled(endShortcutName.trimmingCharacters(in: .whitespaces).isEmpty
                              || isTestingAutomation)
                    automationTestFeedback
                } header: {
                    Text("Workout automation")
                } footer: {
                    Text("Leave a field empty to turn that channel off. The Shortcut runs with no "
                         + "input, and Shortcuts comes to the foreground briefly when a workout starts.")
                }

                Section {
                    Picker("Start scene", selection: $startSceneID) {
                        Text("None").tag("")
                        ForEach(scenes, id: \.sceneID) { scene in
                            Text(scene.label).tag(scene.sceneID)
                        }
                    }
                    Picker("End scene", selection: $endSceneID) {
                        Text("None").tag("")
                        ForEach(scenes, id: \.sceneID) { scene in
                            Text(scene.label).tag(scene.sceneID)
                        }
                    }
                    Button("Test start scene") {
                        if let scene = scenes.first(where: { $0.sceneID == startSceneID }) {
                            testScene(scene, label: "Start scene")
                        }
                    }
                    .disabled(startSceneID.isEmpty || isTestingAutomation)
                    Button("Test end scene") {
                        if let scene = scenes.first(where: { $0.sceneID == endSceneID }) {
                            testScene(scene, label: "End scene")
                        }
                    }
                    .disabled(endSceneID.isEmpty || isTestingAutomation)
                    Toggle("Confirm before running a scene", isOn: $confirmScenes)
                    automationTestFeedback
                    Button("Reload scenes") {
                        Task { await loadScenes() }
                    }
                } header: {
                    Text("Home scenes")
                } footer: {
                    Text("Scene first, then the Shortcut. With confirmation on, a scene asks before "
                         + "running at workout start or end; the workout starts or finishes without "
                         + "waiting, and the Shortcut runs after your choice. Home access is requested "
                         + "when scenes load. A missing home or scene is skipped.")
                }
                .task { await loadScenes() }
                .onChange(of: startSceneID) { _, newValue in
                    WorkoutAutomation.shared.startScene = scenes.first { $0.sceneID == newValue }
                    model.syncSceneMappingToWatch()
                }
                .onChange(of: endSceneID) { _, newValue in
                    WorkoutAutomation.shared.endScene = scenes.first { $0.sceneID == newValue }
                    model.syncSceneMappingToWatch()
                }
                .onChange(of: confirmScenes) { _, _ in
                    model.syncSceneMappingToWatch()
                }

                WatchSettingsSection(model: model)

                Section("This device") {
                    if let device = model.device {
                        LabeledContent("Label", value: device.label)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Device id")
                                .font(.subheadline)
                            Text(device.deviceID)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                        }
                    } else {
                        Text("No device details stored.")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("App version", value: model.appVersion)
                    LabeledContent(
                        "Live Activities",
                        value: liveActivitiesEnabled ? "On" : "Off"
                    )
                    if !liveActivitiesEnabled {
                        Text("The Lock Screen and Dynamic Island card cannot start while Live "
                             + "Activities are off for Strength in iOS Settings.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        Button("Open iOS Settings") {
                            guard let url = URL(
                                string: UIApplication.openSettingsURLString
                            ) else { return }
                            UIApplication.shared.open(url)
                        }
                    }
                }

                Section("Diagnostics") {
                    Button(diagnosticsCopied ? "Copied" : "Copy diagnostics") {
                        UIPasteboard.general.string = model.diagnosticsText
                        diagnosticsCopied = true
                    }
                    .accessibilityIdentifier("copy-diagnostics")
                    Text("Build stamps, server route, watch link, sync and HealthKit state as "
                         + "text for a bug report. No tokens, pairing codes or health values.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button("Forget this device", role: .destructive) {
                        confirmingForget = true
                    }
                    .accessibilityIdentifier("forget-device")
                } footer: {
                    Text("This deletes the token from this iPhone only. Captured offline work is kept for this server unless you discard it. To invalidate the token on the server, run strength-coach ios revoke DEVICE_ID.")
                }

                if model.phase != .paired || offline.isQuarantined {
                    Section("Pairing") {
                        if model.phase != .paired {
                            Button("Pair this device") {
                                model.showingPairingSheet = true
                            }
                        }
                        if offline.isQuarantined {
                            Text("Saved offline work belongs to a different server. Pair that server or discard the work.")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if model.hasUnsyncedOfflineWork {
                    Section("Offline work") {
                        Text("Saved work stays on this iPhone indefinitely until you pair the same server or discard it.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Discard offline work", role: .destructive) {
                            confirmingDiscardOfflineWork = true
                        }
                        .accessibilityIdentifier("discard-offline-work")
                    }
                }

                Section("Pair again") {
                    Text("Forget this device, then run strength-coach ios pair on the server and enter the new code, or pair from the button above. The server URL is kept so you only need the code.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                liveActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                liveActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
            }
            .onChange(of: model.homeServerText) { _, _ in serverSaveMessage = nil }
            .onChange(of: model.awayServerText) { _, _ in serverSaveMessage = nil }
            .onChange(of: model.preferHome) { _, _ in serverSaveMessage = nil }
            .confirmationDialog(
                "Forget this device?",
                isPresented: $confirmingForget,
                titleVisibility: .visible
            ) {
                Button("Forget this device", role: .destructive) {
                    model.forgetDevice()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(model.hasUnsyncedOfflineWork
                     ? "The token is deleted from this iPhone. Saved offline work is kept and can sync when you pair this server again; discard it separately if you do not want it kept."
                     : "The token is deleted from this iPhone. You will need a new pairing code to reconnect.")
            }
            .confirmationDialog(
                "Discard offline work?",
                isPresented: $confirmingDiscardOfflineWork,
                titleVisibility: .visible
            ) {
                Button("Discard offline work", role: .destructive) {
                    Task { _ = await model.discardAllOfflineCapture() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The saved workout, queued operations and pending mutations will be removed. Nothing unsent will reach the server.")
            }
        }
    }
}
