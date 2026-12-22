import StrengthCore
import StrengthIntents
import SwiftUI

/// The Apple Watch application entry point.
///
/// It connects session, Today, and execution controllers, then bridges live
/// state to watch intents and mirrors rest or status updates to the phone.
@main
struct StrengthWatchApp: App {
    @StateObject private var session: WatchSessionController
    @StateObject private var today: WatchTodayController
    @StateObject private var execution: WatchExecutionController
    @StateObject private var complication: WatchComplicationCoordinator

    init() {
#if DEBUG
        Self.seedSmokeCredentialIfRequested()
#endif
        let session = WatchSessionController()
        let execution = WatchExecutionController(
            relay: session,
            handoff: session,
            onCredentialsMissing: { session.markCredentialsMissing() }
        )
        let today = WatchTodayController(
            onCredentialsMissing: { session.markCredentialsMissing() }
        )
        let complication = WatchComplicationCoordinator()
        _session = StateObject(wrappedValue: session)
        _today = StateObject(wrappedValue: today)
        _execution = StateObject(wrappedValue: execution)
        _complication = StateObject(wrappedValue: complication)
        // The complication snapshot follows Today and the execution phase; it is never
        // polled and the extension never reads anything but the published snapshot.
        today.onStateChanged = { [weak today, weak execution] in
            guard let today, let execution else { return }
            complication.publish(today: today, execution: execution)
        }
        execution.onPhaseChanged = { [weak today, weak execution] in
            guard let today, let execution else { return }
            complication.publish(today: today, execution: execution)
        }
        execution.onPauseChanged = { [weak today, weak execution] in
            guard let today, let execution else { return }
            complication.publish(today: today, execution: execution)
        }
        // Intents run in this process: give them the live controllers and the read-only provider.
        WatchIntentBridge.today = today
        WatchIntentBridge.execution = execution
        IntentServices.register(WatchIntentDataProvider())
        // §7.8: a home-server change waits until the session is finished and the outbox empty.
        session.onExecutionPayload = { [weak execution] in
            execution?.applyRemotePayload($0)
        }
        session.onSessionEnd = { [weak execution] end in
            Task { await execution?.applyRemoteSessionEnd(end) }
        }
        session.onHandoffAck = { [weak execution] ack in
            Task { await execution?.applyHandoffAck(ack) }
        }
        session.onHandoffCapabilityChanged = { [weak execution] supported in
            execution?.handoffCapabilityChanged(supported: supported)
        }
        session.onHealthFallbackSaved = { [weak execution] workoutID in
            Task {
                await execution?.applyRemoteHealthFallbackSaved(workoutID: workoutID)
            }
        }
        session.onPlanCache = { [weak execution, weak today] cache in
            execution?.applyPlanCache(cache)
            today?.applyPlanCache(cache)
        }
        // A ready plan read from the watch's own server session is persisted and handed to the
        // execution engine immediately, so Start uses the local-first path in this launch too.
        today.onPlanCache = { [weak execution] cache in
            execution?.applyPlanCache(cache)
        }
        today.onPlanCacheCleared = { [weak execution] in
            execution?.clearPlanSnapshot()
        }
        execution.phoneReachable = { [weak session] in
            session?.isPhoneReachable ?? false
        }
        session.onPhoneReachable = { [weak execution] in
            Task { await execution?.phoneBecameReachable() }
        }
        session.onCredentialsAvailable = { [weak execution] in
            Task { await execution?.credentialsAvailable() }
        }
        execution.onStatusChanged = { [weak session] status in
            session?.sendStatus(status)
        }
        execution.onHealthUnsaved = { [weak session] report in
            session?.sendHealthUnsaved(report)
        }
        // A rest that starts on the wrist is mirrored on the phone as a Live Activity.
        execution.onRestChanged = { [weak session] snapshot in
            session?.sendRest(snapshot)
        }
        session.canApplyConfig = { [weak execution] in
            guard let execution else { return false }
            return execution.phase == .ready && execution.pendingCount == 0
        }
        execution.onPauseControlRequest = { [weak session] request in
            session?.sendPauseControlRequest(request)
        }
        session.onPauseControl = { [weak execution] request in
            execution?.handlePauseControl(request)
        }
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView(session: session, today: today, execution: execution)
        }
    }

#if DEBUG
    /// UI-test seam: the simulator smoke test seeds a credential instead of pairing a phone
    /// simulator. Launch arguments arrive as UserDefaults through XCUIApplication, and only a
    /// Debug build honours them.
    private static func seedSmokeCredentialIfRequested() {
        let defaults = UserDefaults.standard
        guard let url = defaults.string(forKey: "watchSmokeServerURL"),
              let token = defaults.string(forKey: "watchSmokeToken"),
              let device = defaults.string(forKey: "watchSmokeDeviceID"),
              !url.isEmpty, !token.isEmpty, !device.isEmpty else { return }
        defaults.set(true, forKey: "watchSmokeEnabled")
        // A session saved by an earlier run would launch straight into the execution view.
        try? FileManager.default.removeItem(at: WatchExecutionController.recordFileURL)
        let store = WatchCredentialStore()
        store.clear()
        let context = WatchCredentialContext(
            epoch: Int(Date().timeIntervalSince1970),
            configVersion: Int(Date().timeIntervalSince1970),
            homeBaseURL: url,
            deviceID: device,
            token: token,
            issuedAt: ServerClock.encodedISO(Date())
        )
        _ = try? store.apply(context)
    }
#endif
}
