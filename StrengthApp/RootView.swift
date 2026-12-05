import SwiftUI
import StrengthCore

struct RootView: View {
    @StateObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = AppModel(watchConnectivity: LiveWatchConnectivitySession.shared)
        PhoneIntentBridge.model = model
        _model = StateObject(wrappedValue: model)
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
                PairingView(model: model)
            case .paired:
                MainTabView(model: model)
            }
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
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            WatchRestReceiver.shared.applicationBecameActive()
            Task { await model.appBecameActive() }
        }
    }
}

/// Hosts the native tabs and presents the Web tab without native tab-bar chrome.
struct MainTabView: View {
    @ObservedObject var model: AppModel
    /// Native tab restored when the full-screen web portal is dismissed.
    @State private var webPortalReturnTab: AppTab = .today
    /// Whether the Web tab's full-screen portal is presented.
    @State private var isWebPortalPresented = false

    var body: some View {
        TabView(selection: $model.selectedTab) {
            TodayView(model: model)
                .tabItem { Label("Today", systemImage: "sun.max") }
                .tag(AppTab.today)
            HistoryView(model: model)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.history)
            ProgressDashboardView(model: model)
                .tabItem { Label("Progress", systemImage: "chart.line.uptrend.xyaxis") }
                .tag(AppTab.progress)
            ExplainView(model: model)
                .tabItem { Label("Explain", systemImage: "doc.text.magnifyingglass") }
                .tag(AppTab.explain)
            Color.clear
                .tabItem { Label("Web", systemImage: "globe") }
                .tag(AppTab.web)
            SettingsView(model: model)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .onChange(of: model.selectedTab) { oldTab, newTab in
            guard newTab == .web else { return }
            webPortalReturnTab = oldTab
            model.selectedTab = oldTab
            isWebPortalPresented = true
        }
        .fullScreenCover(
            isPresented: $isWebPortalPresented,
            onDismiss: { model.selectedTab = webPortalReturnTab }
        ) {
            WebPortalView(model: model)
        }
        .sheet(isPresented: $model.showReadinessSheet) {
            NavigationStack {
                ReadinessFormView(model: model)
            }
        }
        .safeAreaInset(edge: .bottom) {
            RestTimerBar(timer: model.restTimer)
        }
    }
}
