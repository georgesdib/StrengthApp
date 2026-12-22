import SwiftUI
import WidgetKit

/// Registers the StrengthApp widgets and Live Activity controls.
@main
struct StrengthWidgetsBundle: WidgetBundle {
    var body: some Widget {
        TodayWidget()
        WorkoutLiveActivityWidget()
        RestControl()
        WorkoutCardControl()
    }
}
