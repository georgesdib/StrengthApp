import SwiftUI

/// Presents a chosen Home scene's Run/Skip question.
///
/// The root owns the question for every pushed workout screen: attaching it to the workout view
/// too meant the alert was dismissed with that view when the start transition replaced Today,
/// leaving the request to re-appear after the first exercise. The report is a sheet, which a root
/// alert cannot cover, so that surface keeps its own presentation.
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
