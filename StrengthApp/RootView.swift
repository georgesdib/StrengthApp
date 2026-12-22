import SwiftUI
import StrengthCore

/// Root of the iPhone scene: owns the single `AppModel` and shows the loading, pairing, or tab
/// shell for the current phase.
struct RootView: View {
    @StateObject private var model: AppModel
    @ObservedObject private var offline: OfflineCaptureCoordinator
    /// Deep-link and notification-tap routes, held until the model can honour them.
    @ObservedObject private var router = DeepLinkRouter.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = AppModel(watchConnectivity: LiveWatchConnectivitySession.shared)
        PhoneIntentBridge.model = model
        _model = StateObject(wrappedValue: model)
        _offline = ObservedObject(wrappedValue: model.offline)
    }

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Connecting to your server…")
                        .foregroundStyle(.secondary)
                }
            case .pairing:
                if model.hasPreservedJournal || offline.hasCaptureWork {
                    MainTabView(model: model, router: router)
                } else {
                    PairingView(model: model)
                }
            case .paired:
                MainTabView(model: model, router: router)
            }
        }
        .sheet(isPresented: $model.showingPairingSheet) {
            PairingView(model: model)
        }
        // Selection is opt-in in SwiftUI. Applying it at the root makes the prose on the
        // ordinary screens selectable without touching every Text; controls keep their taps.
        .textSelection(.enabled)
        .task {
            // A notification tap can launch the app; consume it before the ordinary start path so
            // the rest card is requested while the scene is visible.
            WatchRestReceiver.shared.applicationBecameActive()
            model.startNetworkMonitoring()
            await model.onLaunch()
            // A tap or link that cold-launched the app has waited for pairing and the first
            // refresh; apply it now that both have settled.
            router.applyPending(to: model)
        }
        // Widget/complication and other strengthapp:// links. A malformed URL is ignored by
        // the router; a valid one is held until the model is paired and settled.
        .onOpenURL { url in
            router.request(url: url)
            router.applyPending(to: model)
        }
        // Whichever readiness change comes last applies a held route: the route arriving, the
        // model becoming paired, or a refresh finishing and revealing the active workout.
        .onChange(of: router.pendingRoute) { _, _ in
            router.applyPending(to: model)
        }
        .onChange(of: model.phase) { _, _ in
            router.applyPending(to: model)
        }
        .onChange(of: model.isRefreshing) { _, _ in
            router.applyPending(to: model)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            WatchRestReceiver.shared.applicationBecameActive()
            Task {
                await model.appBecameActive()
                router.applyPending(to: model)
            }
        }
        // A Home scene asks before it runs, while the workout transition itself is never
        // delayed. The Shortcut is held until this decision so scene-first ordering is kept.
        .sceneConfirmationAlert()
    }
}

/// Hosts the native tabs and embeds the Web portal without native tab-bar chrome.
struct MainTabView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: DeepLinkRouter

    var body: some View {
        TabView(selection: $model.selectedTab) {
            TodayView(model: model)
                .tabItem { Label("Today", systemImage: "sun.max") }
                .tag(AppTab.today)
            HistoryView(model: model, router: router)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.history)
            ProgressDashboardView(model: model)
                .tabItem { Label("Progress", systemImage: "chart.line.uptrend.xyaxis") }
                .tag(AppTab.progress)
            ExplainView(model: model)
                .tabItem { Label("Explain", systemImage: "doc.text.magnifyingglass") }
                .tag(AppTab.explain)
            WebPortalView(model: model)
                .tabItem { Label("Web", systemImage: "globe") }
                .tag(AppTab.web)
            SettingsView(model: model)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .toolbar(model.selectedTab == .web ? .hidden : .visible, for: .tabBar)
        .safeAreaInset(edge: .bottom) {
            if model.selectedTab != .web {
                RestTimerBar(timer: model.restTimer)
            }
        }
    }
}
