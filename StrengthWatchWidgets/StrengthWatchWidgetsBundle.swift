import SwiftUI
import WidgetKit

/// Registers the Strength watch complications.
@main
struct StrengthWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        TodayComplication()
    }
}
