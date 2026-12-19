import Foundation

/// Carries a WatchConnectivity property-list dictionary across an actor boundary as `Data`.
///
/// `WCSessionDelegate` callbacks are nonisolated and receive `[String: Any]`, which Swift 6
/// cannot send to the main actor. Encoding the payload as a snapshot keeps the boundary
/// explicit without weakening the delegate conformance or the MainActor isolation.
public enum WatchPayloadCoding {
    /// Encodes one WatchConnectivity property-list dictionary.
    /// - Parameter payload: The dictionary received from or sent to `WCSession`.
    /// - Returns: Property-list data, or nil when the value is not property-list representable.
    public static func encode(_ payload: [String: Any]) -> Data? {
        try? PropertyListSerialization.data(
            fromPropertyList: payload, format: .binary, options: 0
        )
    }

    /// Decodes data previously produced by ``encode(_:)``.
    /// - Parameter data: The property-list data captured at the session boundary.
    /// - Returns: The decoded dictionary, or nil when the data is not a dictionary property list.
    public static func decode(_ data: Data) -> [String: Any]? {
        guard let propertyList = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) else { return nil }
        return propertyList as? [String: Any]
    }
}
