import SwiftUI

/// Presents a chosen Home scene's Run/Skip question wherever the workout surface currently is.
/// The same pending queue is observed by the root and by the workout/report sheets, so the
/// question is not hidden behind a sheet; only the topmost presentation actually shows it.
struct SceneConfirmationAlert: ViewModifier {
    @ObservedObject private var automation = WorkoutAutomation.shared

    func body(content: Content) -> some View {
        content.alert(
            "Home scene",
            isPresented: Binding(
                get: { automation.pendingConfirmations.first != nil },
                set: { _ in }
            ),
            presenting: automation.pendingConfirmations.first
        ) { request in
            Button("Run scene") {
                Task { await automation.confirm(request) }
            }
            Button("Skip", role: .cancel) {
                Task { await automation.skip(request) }
            }
        } message: { request in
            Text(request.prompt)
        }
    }
}

extension View {
    /// Adds the scene Run/Skip question to a workout surface.
    func sceneConfirmationAlert() -> some View {
        modifier(SceneConfirmationAlert())
    }
}
