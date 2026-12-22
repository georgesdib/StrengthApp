import Foundation

/// UserDefaults keys shared across the app's processes. Keep the strings stable: they are part
/// of the existing on-device state, not a new contract.
public enum SharedDefaultsKeys {
    /// JSON-encoded paired-watch metadata written by the app's `PairedStore.watchLink`.
    public static let watchLink = "ios.watch.link"

    /// The App Group shared by the app (`com.georgesdibpersonalteam.StrengthApp`) and the widget
    /// extension (`com.georgesdibpersonalteam.StrengthApp.widgets`). Both targets carry it in
    /// their entitlements; provisioning must enable it for both bundle ids.
    public static let appGroup = "group.com.georgesdibpersonalteam.StrengthApp"

    /// JSON-encoded `TodayWidgetSnapshot` in the App Group defaults, written by the app and read
    /// by the Home Screen Today widget. The payload carries its own schema version.
    public static let todayWidgetSnapshot = "ios.today.widget.snapshot"
}
