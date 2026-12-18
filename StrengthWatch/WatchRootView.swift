import StrengthCore
import SwiftUI

/// Chooses between Today (no session) and the running session, and funnels scene-phase events
/// into the controllers so the retry bursts and HealthKit liveness follow the app's life.
struct WatchRootView: View {
    @ObservedObject var session: WatchSessionController
    @ObservedObject var today: WatchTodayController
    @ObservedObject var execution: WatchExecutionController
    @ObservedObject private var scenes = WatchSceneAutomation.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if execution.phase == .ready {
                WatchTodayView(today: today, execution: execution, session: session)
            } else {
                WatchExecutionView(execution: execution)
            }
        }
        .task {
            session.start()
            execution.load()
            await today.refresh()
            // Ask for Home access while the owner is looking at the app, not mid-set.
            await WatchSceneAutomation.shared.preload()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                session.sceneBecameActive()
                Task { await execution.sceneBecameActive() }
                if case .ready = session.state, execution.phase == .ready {
                    Task { await today.refresh() }
                }
            } else {
                execution.sceneWillResign()
            }
        }
        .onChange(of: execution.phase) { _, phase in
            if phase == .ready || phase == .abandoned {
                Task { await today.refresh() }
            }
        }
        .onChange(of: session.state) { _, state in
            switch state {
            case .ready:
                Task { await today.refresh() }
            case .revoked:
                today.credentialsUnavailable()
            default:
                break
            }
        }
        // A Home scene asks before it runs; the session start or finish itself is never held.
        .alert(
            "Home scene",
            isPresented: Binding(
                get: { scenes.pending.first != nil },
                set: { _ in }
            ),
            presenting: scenes.pending.first
        ) { request in
            Button("Run") {
                Task { await scenes.confirm(request) }
            }
            Button("Skip", role: .cancel) {
                scenes.skip(request)
            }
        } message: { request in
            Text(request.prompt)
        }
    }
}
